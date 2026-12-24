import Foundation

public enum CodexTranscriptFastScanner {
    private static let tokenCountNeedle: [UInt8] = Array("token_count".utf8)
    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!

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

        var prevTotalKey: (Int64, Int64, Int64, Int64)? = nil
        let decoder = JSONDecoder()

        var lastUTCDayIdx: Int64 = Int64.min
        var lastUTCDayStr: String = ""
        var lastLocalDayIdx: Int64 = Int64.min
        var lastLocalDayStr: String = ""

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
                    if containsTokenCount(lineBuf) {
                        let lineData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + lineStart),
                                            count: lineLen,
                                            deallocator: .none)
                        if let event = try? decoder.decode(CodexLineEvent.self, from: lineData),
                           event.type == "event_msg",
                           let payload = event.payload,
                           payload.type == "token_count",
                           let info = payload.info,
                           let tsStr = event.timestamp,
                           let ts = DateKeyHelper.parseRFC3339Seconds(tsStr) {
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
                                let inp = max(0, last.inputTokens ?? 0)
                                let cached = max(0, last.cachedInputTokens ?? 0)
                                let out = max(0, last.outputTokens ?? 0)
                                let stepTotal = max(0, last.totalTokens ?? (inp + out))
                                if stepTotal > 0 {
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
            totalTokens: totalTokens
        )
    }

    @inline(__always)
    private static func containsTokenCount(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = bytes.count
        let m = tokenCountNeedle.count
        guard n >= m else { return false }
        let limit = n - m
        let first = tokenCountNeedle[0]
        var i = 0
        while i <= limit {
            if bytes[i] == first {
                var matched = true
                var j = 1
                while j < m {
                    if bytes[i + j] != tokenCountNeedle[j] {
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
