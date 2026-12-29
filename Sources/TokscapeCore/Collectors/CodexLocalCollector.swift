import Foundation

public struct CodexLocalSummary: Sendable, Equatable {
    /// Key format: "YYYY-MM-DD|YYYY-MM-DD" representing "utcDay|localDay" (all local providers).
    public var splitDailyTokens: [String: Int64]
    /// Official `openai` provider UTC daily totals (reconciled via max against remote API).
    public var dailyTokensUTC: [String: Int64]
    /// Independently metered API calls, including direct API-key use with the OpenAI provider.
    public var thirdPartyDailyTokensUTC: [String: Int64]
    public var sessionCount: Int
    public var inputTokens: Int64
    public var cachedInputTokens: Int64
    public var outputTokens: Int64
    public var totalTokens: Int64
    public var thirdPartyTokens: Int64
    var accounts: [String: AccountUsage] = [:]
    var apiSessionCount = 0
    var cacheFailed = false

    public init(
        splitDailyTokens: [String: Int64] = [:],
        dailyTokensUTC: [String: Int64] = [:],
        thirdPartyDailyTokensUTC: [String: Int64] = [:],
        sessionCount: Int = 0,
        inputTokens: Int64 = 0,
        cachedInputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        totalTokens: Int64 = 0,
        thirdPartyTokens: Int64 = 0
    ) {
        self.splitDailyTokens = splitDailyTokens
        self.dailyTokensUTC = dailyTokensUTC
        self.thirdPartyDailyTokensUTC = thirdPartyDailyTokensUTC
        self.sessionCount = sessionCount
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.thirdPartyTokens = thirdPartyTokens
    }

    public static let empty = CodexLocalSummary()
}

public struct CodexLocalCollector: Sendable {
    public let codexHomeURL: URL
    public let timeZone: TimeZone

    public static func defaultCodexHomeURL() -> URL {
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !codexHome.isEmpty {
            return URL(fileURLWithPath: codexHome, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    }

    public init(
        codexHomeURL: URL = CodexLocalCollector.defaultCodexHomeURL(),
        timeZone: TimeZone = .current
    ) {
        self.codexHomeURL = codexHomeURL
        self.timeZone = timeZone
    }

    public static func canonicalFileKey(for url: URL) -> String {
        canonicalFileKey(forPath: url.path)
    }

    public static func canonicalFileKey(forPath path: String) -> String {
        let filename: String
        if let slash = path.lastIndex(of: "/") {
            filename = String(path[path.index(after: slash)...])
        } else {
            filename = path
        }

        let stem: String
        if filename.lowercased().hasSuffix(".jsonl") {
            stem = String(filename.dropLast(6))
        } else {
            stem = filename
        }

        let bytes = Array(stem.utf8)
        if bytes.count >= 36 {
            let uuidStart = bytes.count - 36
            let hasValidBoundary = uuidStart == 0 ||
                bytes[uuidStart - 1] == 0x2D || // '-'
                bytes[uuidStart - 1] == 0x5F || // '_'
                bytes[uuidStart - 1] == 0x2E    // '.'
            if hasValidBoundary && isUUIDASCII(bytes, startingAt: uuidStart) {
                return String(decoding: bytes[uuidStart...], as: UTF8.self).lowercased()
            }
        }

        return filename
    }

    @inline(__always)
    private static func isUUIDASCII(_ bytes: [UInt8], startingAt start: Int) -> Bool {
        // Canonical 8-4-4-4-12 layout (36 bytes total)
        for offset in 0..<36 {
            let b = bytes[start + offset]
            if offset == 8 || offset == 13 || offset == 18 || offset == 23 {
                if b != 0x2D { return false } // '-'
            } else {
                let isHex = (b >= 0x30 && b <= 0x39) || // 0-9
                    (b >= 0x41 && b <= 0x46) ||         // A-F
                    (b >= 0x61 && b <= 0x66)            // a-f
                if !isHex { return false }
            }
        }
        return true
    }

    private struct DiscoveredFile: Sendable {
        let fileKey: String
        let url: URL
        let mtimeMs: Int64
        let fileSize: Int64
    }

    public func collect(cache: UsageCacheStore) async -> CodexLocalSummary {
        let discovered = discoverSessionFiles()
        guard let cachedEntries = await cache.checkedCodexFileEntries() else {
            var failed = CodexLocalSummary()
            failed.cacheFailed = true
            return failed
        }

        if discovered.isEmpty && cachedEntries.isEmpty {
            return .empty
        }

        let tzID = timeZone.identifier

        var summariesByKey: [String: CodexFileSummary] = [:]
        summariesByKey.reserveCapacity(max(discovered.count, cachedEntries.count))
        for (key, entry) in cachedEntries {
            summariesByKey[key] = entry.summary
        }

        var toParse: [DiscoveredFile] = []
        for file in discovered {
            if let hit = cachedEntries[file.fileKey],
               hit.summary.events != nil,
               hit.mtimeMs == file.mtimeMs,
               hit.fileSize == file.fileSize,
               hit.timeZoneID == tzID {
                continue
            }
            toParse.append(file)
        }

        var cacheFailed = false
        if !toParse.isEmpty {
            let tz = self.timeZone
            let maxConcurrency = max(2, ProcessInfo.processInfo.activeProcessorCount)
            var toUpsert: [CodexCacheEntry] = []
            toUpsert.reserveCapacity(toParse.count)

            await withTaskGroup(of: CodexCacheEntry?.self) { group in
                var iterator = toParse.makeIterator()

                func enqueueNext() {
                    if let next = iterator.next() {
                        let previous = cachedEntries[next.fileKey]?.summary
                        group.addTask {
                            guard let summary = CodexTranscriptFastScanner.scan(url: next.url, timeZone: tz) else {
                                return nil
                            }
                            return CodexCacheEntry(
                                fileKey: next.fileKey,
                                path: next.url.path,
                                mtimeMs: next.mtimeMs,
                                fileSize: next.fileSize,
                                timeZoneID: tzID,
                                summary: previous.map { Self.retainHistory($0, in: summary, timeZone: tz) } ?? summary
                            )
                        }
                    }
                }

                for _ in 0..<min(maxConcurrency, toParse.count) {
                    enqueueNext()
                }

                for await entry in group {
                    if let entry {
                        toUpsert.append(entry)
                        summariesByKey[entry.fileKey] = entry.summary
                    }
                    enqueueNext()
                }
            }

            if !toUpsert.isEmpty {
                cacheFailed = !(await cache.upsertCodexFileEntries(toUpsert))
            }
        }

        var result = Self.combine(summariesByKey, timeZone: timeZone)
        result.cacheFailed = cacheFailed
        return result
    }

    /// A truncated log may contain both previously seen records and new billable calls.
    /// Keep the union, with the fresh attribution winning for the same response.
    private static func retainHistory(_ old: CodexFileSummary, in fresh: CodexFileSummary,
                                      timeZone: TimeZone) -> CodexFileSummary {
        guard let previous = old.events else {
            return preservingUnindexedDays(from: old, in: fresh)
        }
        var events = fresh.events ?? []
        let ids = Set(events.map(\.id))
        let previousIDs = Set(previous.map(\.id))
        // A legacy tail can acquire an ID when the next scan sees its modern mirror.
        var newResponses = events.filter { $0.id.hasPrefix("r:") && !previousIDs.contains($0.id) }
        for prior in previous where !ids.contains(prior.id) {
            if prior.id.hasPrefix("l:"), let match = newResponses.firstIndex(where: {
                abs($0.timestamp - prior.timestamp) <= 2 && $0.total == prior.total &&
                $0.input == prior.input && $0.output == prior.output && $0.cached == prior.cached
            }) {
                newResponses.remove(at: match)
                continue
            }
            events.append(prior)
        }
        let provider = events.isEmpty ? old.modelProvider : fresh.modelProvider
        let result = CodexTranscriptFastScanner.summarize(events: events, modelProvider: provider, timeZone: timeZone)
        let indexed = previous.reduce(Int64(0)) { UsageMath.add($0, $1.total) }
        return old.totalTokens > indexed ? preservingUnindexedDays(from: old, in: result) : result
    }

    /// File summaries written before v4 may cover records that were subsequently removed.
    /// Compare on UTC dates only. A change of local time zone is not another charge.
    private static func preservingUnindexedDays(from old: CodexFileSummary,
                                                in fresh: CodexFileSummary) -> CodexFileSummary {
        var result = fresh
        var available: [Substring: Int64] = [:]
        for (split, count) in fresh.splitDailyTokens {
            let day = split.prefix(10)
            available[day] = UsageMath.add(available[day] ?? 0, count)
        }
        for (split, count) in old.splitDailyTokens.sorted(by: { $0.key < $1.key }) where count > 0 {
            let day = split.prefix(10)
            let represented = min(available[day] ?? 0, count)
            available[day, default: 0] -= represented
            let missing = count - represented
            guard missing > 0 else { continue }
            result.splitDailyTokens[split] = UsageMath.add(result.splitDailyTokens[split] ?? 0, missing)
            result.totalTokens = UsageMath.add(result.totalTokens, missing)
        }
        if fresh.totalTokens == 0 { result.modelProvider = old.modelProvider }
        return result
    }

    private static func combine(_ files: [String: CodexFileSummary], timeZone: TimeZone) -> CodexLocalSummary {
        var result = CodexLocalSummary(sessionCount: files.count)
        var seen = Set<String>()
        var dates: [Int64: String] = [:]
        func date(_ day: Int64) -> String {
            if let key = dates[day] { return key }
            let key = DateKeyHelper.dateString(fromDayNumber: day)
            dates[day] = key
            return key
        }
        func add(_ amount: Int64, utc: String, split: String, api: Bool, account: String?) {
            result.totalTokens = UsageMath.add(result.totalTokens, amount)
            result.splitDailyTokens[split] = UsageMath.add(result.splitDailyTokens[split] ?? 0, amount)
            if api {
                result.thirdPartyTokens = UsageMath.add(result.thirdPartyTokens, amount)
                result.thirdPartyDailyTokensUTC[utc] = UsageMath.add(result.thirdPartyDailyTokensUTC[utc] ?? 0, amount)
            } else {
                result.dailyTokensUTC[utc] = UsageMath.add(result.dailyTokensUTC[utc] ?? 0, amount)
                if let account {
                    let old = result.accounts[account]?.daily[utc] ?? 0
                    result.accounts[account, default: AccountUsage()].daily[utc] = UsageMath.add(old, amount)
                }
            }
        }

        for key in files.keys.sorted() {
            guard let file = files[key] else { continue }
            let events = file.events ?? []
            let official = events.first { !$0.isAPI }
            let apiOnly = events.isEmpty ? file.isThirdPartyProvider : official == nil
            if apiOnly {
                result.apiSessionCount += 1
            } else if let account = official?.accountKey {
                result.accounts[account, default: AccountUsage()].threads += 1
            }
            var covered: [String: Int64] = [:]
            var coveredTotal: Int64 = 0
            for event in events {
                guard event.isValid else { continue }
                let ts = event.timestamp
                let offset = Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: ts)))
                let utc = date(Int64(floor(ts / 86_400)))
                let local = date(Int64(floor((ts + offset) / 86_400)))
                let split = "\(utc)|\(local)"
                coveredTotal = UsageMath.add(coveredTotal, event.total)
                covered[split] = UsageMath.add(covered[split] ?? 0, event.total)
                // Response IDs are stable across copied histories. Locally generated IDs
                // without a response ID are only meaningful within their own session.
                if event.id.hasPrefix("r:"), !seen.insert(event.id).inserted { continue }
                result.inputTokens = UsageMath.add(result.inputTokens, event.input)
                result.cachedInputTokens = UsageMath.add(result.cachedInputTokens, event.cached)
                result.outputTokens = UsageMath.add(result.outputTokens, event.output)
                add(event.total, utc: utc, split: split, api: event.isAPI, account: event.accountKey)
            }
            if file.events == nil {
                result.inputTokens = UsageMath.add(result.inputTokens, file.inputTokens)
                result.cachedInputTokens = UsageMath.add(result.cachedInputTokens, file.cachedInputTokens)
                result.outputTokens = UsageMath.add(result.outputTokens, file.outputTokens)
            }
            // Old deleted files only have aggregate counts, as can a partial first rescan.
            guard file.totalTokens > coveredTotal else { continue }
            var remaining = file.totalTokens - coveredTotal
            for (split, amount) in file.splitDailyTokens.sorted(by: { $0.key < $1.key }) where amount > (covered[split] ?? 0) {
                guard let separator = split.firstIndex(of: "|") else { continue }
                guard remaining > 0 else { break }
                let delta = min(remaining, amount - (covered[split] ?? 0))
                remaining -= delta
                add(delta, utc: String(split[..<separator]), split: split,
                    api: file.isThirdPartyProvider, account: nil)
            }
        }
        return result
    }

    private func discoverSessionFiles() -> [DiscoveredFile] {
        let fm = FileManager.default
        let roots = [
            codexHomeURL.appendingPathComponent("sessions", isDirectory: true),
            codexHomeURL.appendingPathComponent("archived_sessions", isDirectory: true)
        ]

        var byKey: [String: DiscoveredFile] = [:]
        for root in roots {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension == "jsonl" else { continue }
                guard let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
                ), values.isRegularFile == true else {
                    continue
                }

                let mtimeMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0)
                let fileSize = Int64(values.fileSize ?? 0)
                let key = Self.canonicalFileKey(for: fileURL)
                let candidate = DiscoveredFile(
                    fileKey: key,
                    url: fileURL,
                    mtimeMs: mtimeMs,
                    fileSize: fileSize
                )

                if let existing = byKey[key] {
                    if candidate.fileSize > existing.fileSize ||
                        (candidate.fileSize == existing.fileSize && candidate.mtimeMs > existing.mtimeMs) {
                        byKey[key] = candidate
                    }
                } else {
                    byKey[key] = candidate
                }
            }
        }

        return Array(byKey.values)
    }
}
