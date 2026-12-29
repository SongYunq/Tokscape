import CryptoKit
import Foundation

public enum AGYTranscriptFastScanner {
    /// Longer idle gaps represent sleep or waiting for confirmation.
    public static let maxActiveGapSeconds: TimeInterval = 600

    public static func scan(url: URL, timeZone: TimeZone = .current) -> AGYFileSummary? {
        scan(url: url, timeZone: timeZone, previous: nil)
    }

    static func scan(url: URL, timeZone: TimeZone, previous: AGYFileSummary?) -> AGYFileSummary? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return scan(data: data, timeZone: timeZone, fallbackTimestamp: mtime?.timeIntervalSince1970, previous: previous)
    }

    public static func scan(
        data: Data,
        timeZone: TimeZone = .current,
        fallbackTimestamp: TimeInterval? = nil
    ) -> AGYFileSummary {
        scan(data: data, timeZone: timeZone, fallbackTimestamp: fallbackTimestamp, previous: nil)
    }

    private static func scan(
        data: Data,
        timeZone: TimeZone,
        fallbackTimestamp: TimeInterval?,
        previous: AGYFileSummary?
    ) -> AGYFileSummary {
        // A legacy summary has totals but no identities. The first rescan establishes
        // the baseline. Subsequent scans add only occurrences absent from the ledger.
        var ledger = previous ?? AGYFileSummary()
        if ledger.eventCounts == nil { ledger = AGYFileSummary() }
        var counts = ledger.eventCounts ?? [:]
        ledger.eventCounts = nil
        var occurrences: [String: Int] = [:]
        let resolvingLegacy = (ledger.untrackedTokens ?? 0) > 0
        var live = AGYFileSummary()
        var turn = ActiveTurn()
        var lastValidTimestamp: TimeInterval?
        var lastDay: Int64?
        var lastDayKey = ""
        let decoder = JSONDecoder()

        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count {
                var end = start
                while end < bytes.count && bytes[end] != 0x0A { end += 1 }
                defer { start = end + 1 }
                guard end - start >= 2 else { continue }
                // Borrow the mapped line for the duration of decoding. No transcript
                // content or thinking fields are decoded into strings or persisted.
                let line = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + start),
                                count: end - start, deallocator: .none)
                guard let event = try? decoder.decode(Event.self, from: line) else { continue }

                let timestamp = event.createdAt.flatMap { DateKeyHelper.parseRFC3339Seconds($0) }
                if let timestamp { lastValidTimestamp = timestamp }
                turn.observe(timestamp, isUserInput: event.isUserInput)
                guard event.total > 0 else { continue }

                let (key, unique) = event.identity(line: line)
                let occurrence = unique ? 1 : (occurrences[key] ?? 0) + 1
                if resolvingLegacy && unique && occurrences[key] != nil { continue }
                if !unique || resolvingLegacy { occurrences[key] = occurrence }
                let isNew = occurrence > (counts[key] ?? 0)
                guard isNew || resolvingLegacy else { continue }

                var day: String?
                if let ts = lastValidTimestamp ?? fallbackTimestamp, (-62_167_219_200...253_402_300_799).contains(ts) {
                    let offset = Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: ts)))
                    let dayNumber = Int64(floor((ts + offset) / 86_400.0))
                    if dayNumber != lastDay {
                        lastDayKey = DateKeyHelper.dateString(fromDayNumber: dayNumber)
                        lastDay = dayNumber
                    }
                    day = lastDayKey
                }
                if resolvingLegacy { event.record(day: day, into: &live) }
                if isNew {
                    counts[key] = occurrence
                    event.record(day: day, into: &ledger)
                }
            }
        }

        if let previous, previous.eventCounts == nil, previous.totalTokens > ledger.totalTokens {
            // A file already shortened before the first upgrade has no recoverable
            // identifiers for the missing portion. Keep its original aggregate.
            let missing = previous.totalTokens - ledger.totalTokens
            ledger = previous
            ledger.untrackedTokens = missing
        } else if resolvingLegacy, let previous,
                  previous.dailyTokens.allSatisfy({ live.dailyTokens[$0.key, default: 0] >= $0.value }),
                  live.inputTokens >= previous.inputTokens,
                  live.cacheReadTokens >= previous.cacheReadTokens,
                  live.outputTokens >= previous.outputTokens {
            // A full restoration covers the retained legacy totals. Do not add the
            // restored records a second time. From here every record has an identity.
            ledger = live
        }
        ledger.eventCounts = counts
        ledger.longestTurnSec = max(previous?.longestTurnSec ?? 0, Int(turn.longest.rounded()))
        return ledger
    }

    private struct ActiveTurn {
        private var previous: TimeInterval?
        private var elapsed: TimeInterval = 0
        private(set) var longest: TimeInterval = 0

        mutating func observe(_ timestamp: TimeInterval?, isUserInput: Bool) {
            if isUserInput {
                previous = timestamp
                elapsed = 0
            } else if let timestamp {
                if let previous {
                    let gap = timestamp - previous
                    guard gap >= 0 else { return }
                    elapsed = gap <= maxActiveGapSeconds ? elapsed + gap : 0
                    longest = max(longest, elapsed)
                }
                previous = timestamp
            }
        }
    }

    private struct Event: Decodable {
        let isUserInput: Bool
        let createdAt: String?
        let model: String?
        let input: Int64
        let cached: Int64
        let output: Int64
        let total: Int64
        let stableID: String?

        private enum CodingKeys: String, CodingKey {
            case type, model
            case createdAt = "created_at"
            case input = "input_tokens"
            case cached = "cache_read_tokens"
            case output = "output_tokens"
            case responseID = "response_id"
            case eventID = "event_id"
            case stepID = "step_id"
            case stepIndex = "step_index"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            isUserInput = (try? fields.decode(String.self, forKey: .type)) == "USER_INPUT"
            createdAt = try? fields.decode(String.self, forKey: .createdAt)
            model = try? fields.decode(String.self, forKey: .model)
            input = try fields.decodeIfPresent(Int64.self, forKey: .input) ?? 0
            cached = try fields.decodeIfPresent(Int64.self, forKey: .cached) ?? 0
            output = try fields.decodeIfPresent(Int64.self, forKey: .output) ?? 0
            // Validate all three fields before touching any counter. Three safe
            // JSON integers fit in Int64, but the resulting step must also be valid.
            guard UsageMath.isValidCount(input), UsageMath.isValidCount(cached),
                  UsageMath.isValidCount(output), UsageMath.isValidCount(input + cached + output) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid token count"))
            }
            total = input + cached + output
            if total > 0 {
                for key in [CodingKeys.responseID, .eventID, .stepID] {
                    if let id = try? fields.decode(String.self, forKey: key), !id.isEmpty {
                        stableID = "\(key.rawValue):\(id)"
                        return
                    }
                }
                // A step index can be reused after truncation. Pair it with the
                // original timestamp, never the changing file modification date.
                if let createdAt, !createdAt.isEmpty,
                   let index = try? fields.decode(Int64.self, forKey: .stepIndex) {
                    stableID = "step:\(index):\(createdAt)"
                    return
                }
            }
            stableID = nil
        }

        func identity(line: Data) -> (String, Bool) {
            if let stableID { return (UsageIdentity.digest(stableID), true) }
            // Identical rows without IDs may be separate calls. Track multiplicity
            // per file so rescans and restores cannot replay the same occurrences.
            return (Data(SHA256.hash(data: line)).base64EncodedString(), false)
        }

        func record(day: String?, into summary: inout AGYFileSummary) {
            summary.inputTokens = UsageMath.add(summary.inputTokens, input)
            summary.cacheReadTokens = UsageMath.add(summary.cacheReadTokens, cached)
            summary.outputTokens = UsageMath.add(summary.outputTokens, output)
            if let day { summary.dailyTokens[day] = UsageMath.add(summary.dailyTokens[day] ?? 0, total) }
            if let model, !model.isEmpty {
                var acc = summary.models[model] ?? AGYModelAccumulator()
                acc.tokens = UsageMath.add(acc.tokens, total)
                acc.inputTokens = UsageMath.add(acc.inputTokens, input)
                acc.cacheReadTokens = UsageMath.add(acc.cacheReadTokens, cached)
                acc.outputTokens = UsageMath.add(acc.outputTokens, output)
                acc.steps = Int(UsageMath.add(Int64(acc.steps), 1))
                summary.models[model] = acc
            }
        }
    }
}
