import Foundation

public enum AGYTranscriptFastScanner {
    /// Maximum idle gap (in seconds) between consecutive events in a single active turn.
    /// Gaps exceeding this threshold are treated as sleep / overnight waiting rather than active task time.
    public static let maxActiveGapSeconds: TimeInterval = 600

    public static func scan(url: URL, timeZone: TimeZone = .current) -> AGYFileSummary? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970
        return scan(data: data, timeZone: timeZone, fallbackTimestamp: mtime)
    }

    public static func scan(
        data: Data,
        timeZone: TimeZone = .current,
        fallbackTimestamp: TimeInterval? = nil
    ) -> AGYFileSummary {
        var dailyTokens: [String: Int64] = [:]
        var models: [String: AGYModelAccumulator] = [:]
        var totalInput: Int64 = 0
        var totalCacheRead: Int64 = 0
        var totalOutput: Int64 = 0

        var hasSegment = false
        var prevTs: TimeInterval = 0
        var segActive: TimeInterval = 0
        var maxTurnSec: TimeInterval = 0
        var lastValidTs: TimeInterval? = nil

        // Reusable offset cache to avoid repeated TimeZone lookups per line
        var lastDayIndex: Int64 = Int64.min
        var lastDayString: String = ""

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
                if lineLen > 2 {
                    let lineBuf = UnsafeBufferPointer(start: base + lineStart, count: lineLen)
                    var fields = TopLevelFields()
                    parseTopLevelLine(lineBuf, into: &fields)

                    let ts = fields.timestamp
                    if let ts {
                        lastValidTs = ts
                    }
                    if fields.isUserInput {
                        if hasSegment && segActive > maxTurnSec {
                            maxTurnSec = segActive
                        }
                        if let ts {
                            hasSegment = true
                            prevTs = ts
                            segActive = 0
                        } else {
                            hasSegment = false
                            segActive = 0
                        }
                    } else if let ts {
                        if !hasSegment {
                            hasSegment = true
                            prevTs = ts
                            segActive = 0
                        } else {
                            let gap = ts - prevTs
                            if gap >= 0 {
                                if gap <= maxActiveGapSeconds {
                                    segActive += gap
                                    if segActive > maxTurnSec {
                                        maxTurnSec = segActive
                                    }
                                } else {
                                    if segActive > maxTurnSec {
                                        maxTurnSec = segActive
                                    }
                                    segActive = 0
                                }
                                prevTs = ts
                            }
                        }
                    }

                    let inp = fields.inputTokens
                    let cr = fields.cacheReadTokens
                    let out = fields.outputTokens
                    let stepTotal = inp + cr + out
                    if stepTotal > 0 {
                        totalInput += inp
                        totalCacheRead += cr
                        totalOutput += out

                        if let effectiveTs = ts ?? lastValidTs ?? fallbackTimestamp {
                            let offset = TimeInterval(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: effectiveTs)))
                            let localDay = Int64(floor((effectiveTs + offset) / 86_400.0))
                            let dayKey: String
                            if localDay == lastDayIndex {
                                dayKey = lastDayString
                            } else {
                                dayKey = DateKeyHelper.dateString(fromDayNumber: localDay)
                                lastDayIndex = localDay
                                lastDayString = dayKey
                            }
                            dailyTokens[dayKey, default: 0] += stepTotal
                        }

                        if let modelRange = fields.modelRange, modelRange.count > 0 {
                            let modelBytes = UnsafeBufferPointer(
                                start: lineBuf.baseAddress! + modelRange.lowerBound,
                                count: modelRange.count
                            )
                            let modelName = String(decoding: modelBytes, as: UTF8.self)
                            var acc = models[modelName] ?? AGYModelAccumulator()
                            acc.tokens += stepTotal
                            acc.inputTokens += inp
                            acc.cacheReadTokens += cr
                            acc.outputTokens += out
                            acc.steps += 1
                            models[modelName] = acc
                        }
                    }
                }
                lineStart = lineEnd + 1
            }
        }

        if hasSegment && segActive > maxTurnSec {
            maxTurnSec = segActive
        }

        return AGYFileSummary(
            dailyTokens: dailyTokens,
            models: models,
            inputTokens: totalInput,
            cacheReadTokens: totalCacheRead,
            outputTokens: totalOutput,
            longestTurnSec: Int(maxTurnSec.rounded())
        )
    }

    // MARK: - Top-level JSON Byte Scanner

    private struct TopLevelFields {
        var isUserInput: Bool = false
        var timestamp: TimeInterval? = nil
        var modelRange: Range<Int>? = nil
        var inputTokens: Int64 = 0
        var cacheReadTokens: Int64 = 0
        var outputTokens: Int64 = 0
    }

    private enum FieldKey {
        case none
        case type
        case createdAt
        case model
        case inputTokens
        case cacheReadTokens
        case outputTokens
    }

    private static let keyType: [UInt8] = Array("type".utf8)
    private static let keyCreatedAt: [UInt8] = Array("created_at".utf8)
    private static let keyModel: [UInt8] = Array("model".utf8)
    private static let keyInputTokens: [UInt8] = Array("input_tokens".utf8)
    private static let keyCacheReadTokens: [UInt8] = Array("cache_read_tokens".utf8)
    private static let keyOutputTokens: [UInt8] = Array("output_tokens".utf8)
    private static let valUserInput: [UInt8] = Array("USER_INPUT".utf8)

    private static func parseTopLevelLine(_ bytes: UnsafeBufferPointer<UInt8>, into fields: inout TopLevelFields) {
        let count = bytes.count
        var i = 0

        // Skip leading whitespace / BOM
        while i < count && isWhitespace(bytes[i]) {
            i += 1
        }
        guard i < count, bytes[i] == 0x7B /* '{' */ else { return }
        i += 1

        while i < count {
            // Skip whitespace and commas
            while i < count && (isWhitespace(bytes[i]) || bytes[i] == 0x2C /* ',' */) {
                i += 1
            }
            if i >= count || bytes[i] == 0x7D /* '}' */ {
                break
            }
            guard bytes[i] == 0x22 /* '"' */ else {
                // Malformed line; abort line safely
                return
            }

            // Scan key string
            let keyStart = i + 1
            guard let keyEnd = skipStringContent(bytes, from: keyStart) else { return }
            let keyKind = matchKey(bytes, start: keyStart, end: keyEnd)
            i = keyEnd + 1

            // Skip whitespace and ':'
            while i < count && isWhitespace(bytes[i]) { i += 1 }
            guard i < count, bytes[i] == 0x3A /* ':' */ else { return }
            i += 1
            while i < count && isWhitespace(bytes[i]) { i += 1 }
            guard i < count else { return }

            let valStartByte = bytes[i]
            switch keyKind {
            case .type:
                if valStartByte == 0x22 {
                    let s = i + 1
                    guard let e = skipStringContent(bytes, from: s) else { return }
                    if equalsASCII(bytes, start: s, end: e, target: valUserInput) {
                        fields.isUserInput = true
                    }
                    i = e + 1
                } else {
                    guard let next = skipJSONValue(bytes, from: i) else { return }
                    i = next
                }

            case .createdAt:
                if valStartByte == 0x22 {
                    let s = i + 1
                    guard let e = skipStringContent(bytes, from: s) else { return }
                    let tsBuf = UnsafeBufferPointer(start: bytes.baseAddress! + s, count: e - s)
                    fields.timestamp = DateKeyHelper.parseRFC3339Seconds(utf8: tsBuf)
                    i = e + 1
                } else {
                    guard let next = skipJSONValue(bytes, from: i) else { return }
                    i = next
                }

            case .model:
                if valStartByte == 0x22 {
                    let s = i + 1
                    guard let e = skipStringContent(bytes, from: s) else { return }
                    fields.modelRange = s..<e
                    i = e + 1
                } else {
                    guard let next = skipJSONValue(bytes, from: i) else { return }
                    i = next
                }

            case .inputTokens:
                if let (val, next) = parseNonNegativeInt64(bytes, from: i) {
                    fields.inputTokens = val
                    i = next
                } else {
                    guard let next = skipJSONValue(bytes, from: i) else { return }
                    i = next
                }

            case .cacheReadTokens:
                if let (val, next) = parseNonNegativeInt64(bytes, from: i) {
                    fields.cacheReadTokens = val
                    i = next
                } else {
                    guard let next = skipJSONValue(bytes, from: i) else { return }
                    i = next
                }

            case .outputTokens:
                if let (val, next) = parseNonNegativeInt64(bytes, from: i) {
                    fields.outputTokens = val
                    i = next
                } else {
                    guard let next = skipJSONValue(bytes, from: i) else { return }
                    i = next
                }

            case .none:
                guard let next = skipJSONValue(bytes, from: i) else { return }
                i = next
            }
        }
    }

    @inline(__always)
    private static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A
    }

    @inline(__always)
    private static func skipStringContent(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let count = bytes.count
        var i = start
        while i < count {
            let b = bytes[i]
            if b == 0x5C /* '\\' */ {
                i += 2
                continue
            }
            if b == 0x22 /* '"' */ {
                return i
            }
            i += 1
        }
        return nil
    }

    @inline(__always)
    private static func skipJSONValue(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let count = bytes.count
        guard start < count else { return nil }
        let b = bytes[start]
        if b == 0x22 /* '"' */ {
            guard let end = skipStringContent(bytes, from: start + 1) else { return nil }
            return end + 1
        }
        if b == 0x7B /* '{' */ || b == 0x5B /* '[' */ {
            var depth = 1
            var i = start + 1
            while i < count {
                let c = bytes[i]
                if c == 0x22 /* '"' */ {
                    guard let end = skipStringContent(bytes, from: i + 1) else { return nil }
                    i = end + 1
                    continue
                }
                if c == 0x7B || c == 0x5B {
                    depth += 1
                } else if c == 0x7D || c == 0x5D {
                    depth -= 1
                    if depth == 0 {
                        return i + 1
                    }
                }
                i += 1
            }
            return nil
        }
        // Primitive: number, true, false, null
        var i = start
        while i < count {
            let c = bytes[i]
            if c == 0x2C || c == 0x7D || c == 0x5D || isWhitespace(c) {
                break
            }
            i += 1
        }
        return i
    }

    @inline(__always)
    private static func parseNonNegativeInt64(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> (Int64, Int)? {
        let count = bytes.count
        var i = start
        guard i < count, bytes[i] >= 0x30 && bytes[i] <= 0x39 else { return nil }
        var val: Int64 = 0
        while i < count {
            let c = bytes[i]
            if c >= 0x30 && c <= 0x39 {
                let digit = Int64(c - 0x30)
                if val > (Int64.max - digit) / 10 {
                    return nil
                }
                val = val * 10 + digit
                i += 1
            } else if c == 0x2E || c == 0x65 || c == 0x45 {
                // Float / exponent -> fall back to skip
                return nil
            } else {
                break
            }
        }
        return (val, i)
    }

    @inline(__always)
    private static func matchKey(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> FieldKey {
        let len = end - start
        switch len {
        case 4:
            return equalsASCII(bytes, start: start, end: end, target: keyType) ? .type : .none
        case 5:
            return equalsASCII(bytes, start: start, end: end, target: keyModel) ? .model : .none
        case 10:
            return equalsASCII(bytes, start: start, end: end, target: keyCreatedAt) ? .createdAt : .none
        case 12:
            return equalsASCII(bytes, start: start, end: end, target: keyInputTokens) ? .inputTokens : .none
        case 13:
            return equalsASCII(bytes, start: start, end: end, target: keyOutputTokens) ? .outputTokens : .none
        case 17:
            return equalsASCII(bytes, start: start, end: end, target: keyCacheReadTokens) ? .cacheReadTokens : .none
        default:
            return .none
        }
    }

    @inline(__always)
    private static func equalsASCII(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        target: [UInt8]
    ) -> Bool {
        if end - start != target.count { return false }
        for offset in 0..<target.count {
            if bytes[start + offset] != target[offset] {
                return false
            }
        }
        return true
    }
}
