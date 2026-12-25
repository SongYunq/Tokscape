import Foundation

public enum CodexTranscriptFastScanner {
    private static let sessionMetaNeedle: [UInt8] = Array("session_meta".utf8)
    private static let tokenUsageRecordNeedle: [UInt8] = Array("token_usage_record".utf8)
    private static let tokenCountNeedle: [UInt8] = Array("token_count".utf8)

    public static func scan(url: URL, timeZone: TimeZone = .current) -> CodexFileSummary? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        return scan(data: data, timeZone: timeZone)
    }

    public static func scan(data: Data, timeZone: TimeZone = .current) -> CodexFileSummary {
        var splitDaily: [String: Int64] = [:]
        var totalInput: Int64 = 0
        var totalCached: Int64 = 0
        var totalOutput: Int64 = 0
        var totalTokens: Int64 = 0
        var modelProvider = "openai"

        var prevTotalKey: (Int64, Int64, Int64, Int64)? = nil
        var seenTokenUsageRecord = false
        var seenResponseIDs: Set<String> = []
        let decoder = JSONDecoder()

        var lastUTCDayIdx: Int64 = Int64.min
        var lastUTCDayStr: String = ""
        var lastLocalDayIdx: Int64 = Int64.min
        var lastLocalDayStr: String = ""

        func recordStep(usage: CodexUsage, ts: TimeInterval) {
            let inp = max(0, usage.inputTokens ?? 0)
            let cached = max(0, usage.cachedInputTokens ?? 0)
            let out = max(0, usage.outputTokens ?? 0)
            let stepTotal = max(0, usage.totalTokens ?? (inp + out))
            guard stepTotal > 0 else { return }

            totalInput += inp
            totalCached += cached
            totalOutput += out
            totalTokens += stepTotal

            let utcDayIdx = Int64(floor(ts / 86_400.0))
            let utcStr: String
            if utcDayIdx == lastUTCDayIdx {
                utcStr = lastUTCDayStr
            } else {
                utcStr = DateKeyHelper.dateString(fromDayNumber: utcDayIdx)
                lastUTCDayIdx = utcDayIdx
                lastUTCDayStr = utcStr
            }

            let offset = TimeInterval(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: ts)))
            let localDayIdx = Int64(floor((ts + offset) / 86_400.0))
            let localStr: String
            if localDayIdx == lastLocalDayIdx {
                localStr = lastLocalDayStr
            } else {
                localStr = DateKeyHelper.dateString(fromDayNumber: localDayIdx)
                lastLocalDayIdx = localDayIdx
                lastLocalDayStr = localStr
            }

            let key = "\(utcStr)|\(localStr)"
            splitDaily[key, default: 0] += stepTotal
        }

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var lineStart = 0

            while lineStart < count {
                var lineEnd = lineStart
                while lineEnd < count && base[lineEnd] != 0x0A {
                    lineEnd += 1
                }
                let lineLen = lineEnd - lineStart
                if lineLen > 24 {
                    let lineBuf = UnsafeBufferPointer(start: base + lineStart, count: lineLen)
                    let mayBeSessionMeta = containsNeedle(lineBuf, needle: sessionMetaNeedle)
                    let mayBeUsageRecord = !mayBeSessionMeta && containsNeedle(lineBuf, needle: tokenUsageRecordNeedle)
                    let mayBeTokenCount = !mayBeSessionMeta && !mayBeUsageRecord && containsNeedle(lineBuf, needle: tokenCountNeedle)
                    if mayBeSessionMeta || mayBeUsageRecord || mayBeTokenCount {
                        let lineData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + lineStart),
                                            count: lineLen,
                                            deallocator: .none)
                        if let event = try? decoder.decode(CodexLineEvent.self, from: lineData),
                           let payload = event.payload {
                            if event.type == "session_meta" {
                                if let provider = payload.modelProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !provider.isEmpty {
                                    modelProvider = provider.lowercased()
                                }
                            } else if let tsStr = event.timestamp,
                                      let ts = DateKeyHelper.parseRFC3339Seconds(tsStr) {
                                if event.type == "token_usage_record", let usage = payload.usage {
                                    if let rid = payload.responseId, !rid.isEmpty {
                                        if !seenResponseIDs.insert(rid).inserted {
                                            lineStart = lineEnd + 1
                                            continue
                                        }
                                    }
                                    seenTokenUsageRecord = true
                                    recordStep(usage: usage, ts: ts)
                                } else if !seenTokenUsageRecord,
                                          event.type == "event_msg",
                                          payload.type == "token_count",
                                          let info = payload.info {
                                    let ttu = info.totalTokenUsage
                                    let curKey = (
                                        ttu?.inputTokens ?? 0,
                                        ttu?.cachedInputTokens ?? 0,
                                        ttu?.outputTokens ?? 0,
                                        ttu?.totalTokens ?? 0
                                    )
                                    // Skip consecutive duplicate token_count events (same cumulative tuple).
                                    if let prev = prevTotalKey, prev == curKey {
                                        lineStart = lineEnd + 1
                                        continue
                                    }
                                    prevTotalKey = curKey

                                    // Always accumulate last_token_usage (never first total_token_usage)
                                    // so forked sessions do not double-count inherited parent history.
                                    if let last = info.lastTokenUsage {
                                        recordStep(usage: last, ts: ts)
                                    }
                                }
                            }
                        }
                    }
                }
                lineStart = lineEnd + 1
            }
        }

        return CodexFileSummary(
            splitDailyTokens: splitDaily,
            inputTokens: totalInput,
            cachedInputTokens: totalCached,
            outputTokens: totalOutput,
            totalTokens: totalTokens,
            modelProvider: modelProvider
        )
    }

    @inline(__always)
    private static func containsNeedle(_ bytes: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> Bool {
        let n = bytes.count
        let m = needle.count
        guard n >= m else { return false }
        let limit = n - m
        let first = needle[0]
        var i = 0
        while i <= limit {
            if bytes[i] == first {
                var matched = true
                var j = 1
                while j < m {
                    if bytes[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return true }
            }
            i += 1
        }
        return false
    }

    private struct CodexLineEvent: Decodable {
        let timestamp: String?
        let type: String?
        let payload: CodexPayload?
    }

    private struct CodexPayload: Decodable {
        let type: String?
        let info: CodexTokenInfo?
        let responseId: String?
        let usage: CodexUsage?
        let modelProvider: String?

        enum CodingKeys: String, CodingKey {
            case type
            case info
            case responseId = "response_id"
            case usage
            case modelProvider = "model_provider"
        }
    }

    private struct CodexTokenInfo: Decodable {
        let totalTokenUsage: CodexUsage?
        let lastTokenUsage: CodexUsage?

        enum CodingKeys: String, CodingKey {
            case totalTokenUsage = "total_token_usage"
            case lastTokenUsage = "last_token_usage"
        }
    }

    private struct CodexUsage: Decodable {
        let inputTokens: Int64?
        let cachedInputTokens: Int64?
        let outputTokens: Int64?
        let totalTokens: Int64?

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case cachedInputTokens = "cached_input_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
        }
    }
}
