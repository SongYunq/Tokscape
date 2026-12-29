import Foundation

public enum CodexTranscriptFastScanner {
    private static let sessionMetaNeedle: [UInt8] = Array("session_meta".utf8)
    private static let tokenUsageRecordNeedle: [UInt8] = Array("token_usage_record".utf8)
    private static let tokenCountNeedle: [UInt8] = Array("token_count".utf8)
    // Four-digit RFC 3339 years, also checked when reconstructing summaries from cached events.
    private static let timestampRange: Range<TimeInterval> = -62_167_219_200..<253_402_300_800

    public static func scan(url: URL, timeZone: TimeZone = .current) -> CodexFileSummary? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        return scan(data: data, timeZone: timeZone)
    }

    public static func scan(data: Data, timeZone: TimeZone = .current) -> CodexFileSummary {
        var scanner = Scanner()
        let decoder = JSONDecoder()

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var lineStart = 0
            while lineStart < rawBuf.count {
                var lineEnd = lineStart
                while lineEnd < rawBuf.count && base[lineEnd] != 0x0A {
                    lineEnd += 1
                }
                let line = UnsafeBufferPointer(start: base + lineStart, count: lineEnd - lineStart)
                if containsNeedle(line, needle: sessionMetaNeedle)
                    || containsNeedle(line, needle: tokenUsageRecordNeedle)
                    || containsNeedle(line, needle: tokenCountNeedle) {
                    let lineData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + lineStart),
                                        count: line.count,
                                        deallocator: .none)
                    if let event = try? decoder.decode(CodexLineEvent.self, from: lineData) {
                        scanner.consume(event)
                    }
                }
                lineStart = lineEnd + 1
            }
        }

        return summarize(events: scanner.events, modelProvider: scanner.modelProvider, timeZone: timeZone)
    }

    /// Rebuild every aggregate from the same retained events after rescanning or merging files.
    static func summarize(events: [CodexUsageEvent], modelProvider: String, timeZone: TimeZone) -> CodexFileSummary {
        var summary = CodexFileSummary(modelProvider: modelProvider)
        var lastUTCDay: Int64?
        var lastLocalDay: Int64?
        var splitKey = ""
        let valid = events.filter(\.isValid)
        for event in valid {
            let ts = event.timestamp
            let offset = TimeInterval(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: ts)))
            let utcDay = Int64(floor(ts / 86_400.0))
            let localDay = Int64(floor((ts + offset) / 86_400.0))
            if lastUTCDay != utcDay || lastLocalDay != localDay {
                let utc = DateKeyHelper.dateString(fromDayNumber: utcDay)
                let local = localDay == utcDay ? utc : DateKeyHelper.dateString(fromDayNumber: localDay)
                splitKey = "\(utc)|\(local)"
                lastUTCDay = utcDay
                lastLocalDay = localDay
            }

            summary.inputTokens = UsageMath.add(summary.inputTokens, event.input)
            summary.cachedInputTokens = UsageMath.add(summary.cachedInputTokens, event.cached)
            summary.outputTokens = UsageMath.add(summary.outputTokens, event.output)
            summary.totalTokens = UsageMath.add(summary.totalTokens, event.total)
            summary.splitDailyTokens[splitKey] = UsageMath.add(summary.splitDailyTokens[splitKey] ?? 0, event.total)
        }
        summary.events = valid
        return summary
    }

    private struct Scanner {
        var events: [CodexUsageEvent] = []
        var modelProvider = "openai"
        private var session: Attribution?
        private var seenResponses = Set<String>()
        private var occurrences: [String: Int] = [:]
        private var previousLegacy: (usage: CodexUsage, source: Attribution)?
        private var candidate: (legacy: Bool, counts: Counts, source: Attribution, explicitSource: Bool)?

        mutating func consume(_ line: CodexLineEvent) {
            guard let payload = line.payload else { return }
            if line.type == "session_meta" {
                let source = Attribution(payload: payload, session: nil)
                session = source
                modelProvider = source.provider
                previousLegacy = nil
                candidate = nil
                return
            }

            let legacy = line.type == "event_msg" && payload.type == "token_count"
            guard legacy || line.type == "token_usage_record" else { return }
            // A fork's first cumulative count may include its parent. Only a per-call delta is billable.
            let usage = legacy ? payload.info?.lastTokenUsage : payload.usage
            guard let usage, let counts = Counts(usage),
                  let timestamp = line.timestamp.flatMap(DateKeyHelper.parseRFC3339Seconds),
                  timestampRange.contains(timestamp) else { return }

            let source = Attribution(payload: payload, session: session)
            let response = clean(payload.responseId).map { "r:" + UsageIdentity.digest($0) }
            if legacy, let cumulative = payload.info?.totalTokenUsage, cumulative.hasCounts {
                if response == nil, let previousLegacy,
                   previousLegacy.usage == cumulative, previousLegacy.source == source { return }
                previousLegacy = (cumulative, source)
            }
            if let response, !seenResponses.insert(response).inserted {
                if events.last?.id == response, candidate?.legacy != legacy { candidate = nil }
                return
            }

            // A usage record and its token_count mirror can arrive in either order. Without a
            // common response ID, pair only adjacent matching records close in time, one to one.
            if let candidate, let previous = events.last, candidate.legacy != legacy,
               candidate.counts == counts, abs(previous.timestamp - timestamp) <= 2,
               response == nil || previous.id.hasPrefix("l:"),
               candidate.source == source || !candidate.explicitSource || !payload.hasSource {
                self.candidate = nil
                if previous.id.hasPrefix("r:") || (legacy && response == nil) { return }
                events.removeLast()
            } else {
                candidate = (legacy, counts, source, payload.hasSource)
            }

            let id: String
            if let response {
                id = response
            } else {
                // The collector scopes these IDs to their file. Time zone, account and provider
                // corrections must leave them stable when the same history is scanned again.
                let key = "\(timestamp.bitPattern)|\(counts.input)|\(counts.cached)|\(counts.output)|\(counts.total)"
                let index = occurrences[key, default: 0]
                occurrences[key] = index + 1
                id = "l:" + UsageIdentity.digest("\(key)|\(index)")
            }
            modelProvider = source.provider
            events.append(CodexUsageEvent(
                id: id, timestamp: timestamp, input: counts.input, cached: counts.cached,
                output: counts.output, total: counts.total, provider: source.provider,
                isAPI: source.isAPI, accountKey: source.accountKey
            ))
        }
    }

    private struct Counts: Equatable {
        let input: Int64
        let cached: Int64
        let output: Int64
        let total: Int64

        init?(_ usage: CodexUsage) {
            input = usage.inputTokens ?? 0
            cached = usage.cachedInputTokens ?? 0
            output = usage.outputTokens ?? 0
            guard UsageMath.isValidCount(input), UsageMath.isValidCount(cached),
                  UsageMath.isValidCount(output) else { return nil }
            total = usage.totalTokens ?? UsageMath.add(input, output)
            guard total > 0, UsageMath.isValidCount(total) else { return nil }
        }
    }

    private struct Attribution: Equatable {
        let provider: String
        let isAPI: Bool
        let accountKey: String?

        init(payload: CodexPayload, session: Attribution?) {
            provider = payload.provider ?? session?.provider ?? "openai"
            let inherited = provider == session?.provider ? session : nil
            if provider != "openai" {
                isAPI = true
            } else if let mode = clean(payload.authMode) {
                switch mode.lowercased().filter({ $0 != "_" && $0 != "-" }) {
                case "api", "apikey", "openaiapikey": isAPI = true
                default: isAPI = false
                }
            } else {
                isAPI = inherited?.isAPI ?? false
            }
            accountKey = UsageIdentity.account(payload.account) ?? (inherited?.isAPI == isAPI ? inherited?.accountKey : nil)
        }
    }

    private static func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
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
        let providerID: String?
        let authMode: String?
        let accountID: String?
        let chatGPTAccountID: String?

        var provider: String? { (clean(modelProvider) ?? clean(providerID))?.lowercased() }
        var account: String? { clean(accountID) ?? clean(chatGPTAccountID) }
        var hasSource: Bool { provider != nil || account != nil || clean(authMode) != nil }

        enum CodingKeys: String, CodingKey {
            case type
            case info
            case responseId = "response_id"
            case usage
            case modelProvider = "model_provider"
            case providerID = "provider_id"
            case authMode = "auth_mode"
            case accountID = "account_id"
            case chatGPTAccountID = "chatgpt_account_id"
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

    private struct CodexUsage: Decodable, Equatable {
        let inputTokens: Int64?
        let cachedInputTokens: Int64?
        let outputTokens: Int64?
        let totalTokens: Int64?

        var hasCounts: Bool {
            (totalTokens ?? 0) > 0 || (inputTokens ?? 0) > 0 || (outputTokens ?? 0) > 0
        }

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case cachedInputTokens = "cached_input_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
        }
    }
}
