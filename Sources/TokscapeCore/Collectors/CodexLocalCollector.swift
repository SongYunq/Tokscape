import Foundation

public struct CodexLocalSummary: Sendable, Equatable {
    /// Key format: "YYYY-MM-DD|YYYY-MM-DD" representing "utcDay|localDay" (all local providers).
    public var splitDailyTokens: [String: Int64]
    /// Official `openai` provider UTC daily totals (reconciled via max against remote API).
    public var dailyTokensUTC: [String: Int64]
    /// Non-`openai` third-party API provider UTC daily totals (added on top of official max).
    public var thirdPartyDailyTokensUTC: [String: Int64]
    public var sessionCount: Int
    public var inputTokens: Int64
    public var cachedInputTokens: Int64
    public var outputTokens: Int64
    public var totalTokens: Int64
    public var thirdPartyTokens: Int64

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
        let cachedEntries = await cache.loadCodexFileEntries()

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
               hit.mtimeMs == file.mtimeMs,
               hit.fileSize == file.fileSize,
               hit.timeZoneID == tzID {
                continue
            }
            toParse.append(file)
        }

        if !toParse.isEmpty {
            let tz = self.timeZone
            let maxConcurrency = max(2, ProcessInfo.processInfo.activeProcessorCount)
            var toUpsert: [CodexCacheEntry] = []
            toUpsert.reserveCapacity(toParse.count)

            await withTaskGroup(of: CodexCacheEntry?.self) { group in
                var iterator = toParse.makeIterator()

                func enqueueNext() {
                    if let next = iterator.next() {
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
                                summary: summary
                            )
                        }
                    }
                }

                for _ in 0..<min(maxConcurrency, toParse.count) {
                    enqueueNext()
                }

                for await entry in group {
                    if let entry {
                        if let existing = cachedEntries[entry.fileKey],
                           entry.summary.totalTokens < existing.summary.totalTokens {
                            // Keep high-watermark summary while advancing metadata to avoid re-scanning truncated files.
                            var preserved = existing.summary
                            if preserved.modelProvider == "openai" && entry.summary.isThirdPartyProvider {
                                preserved.modelProvider = entry.summary.modelProvider
                            }
                            toUpsert.append(CodexCacheEntry(
                                fileKey: entry.fileKey,
                                path: entry.path,
                                mtimeMs: entry.mtimeMs,
                                fileSize: entry.fileSize,
                                timeZoneID: existing.timeZoneID,
                                summary: preserved
                            ))
                            summariesByKey[entry.fileKey] = preserved
                        } else {
                            toUpsert.append(entry)
                            summariesByKey[entry.fileKey] = entry.summary
                        }
                    }
                    enqueueNext()
                }
            }

            if !toUpsert.isEmpty {
                await cache.upsertCodexFileEntries(toUpsert)
            }
        }

        var splitDaily: [String: Int64] = [:]
        var dailyUTC: [String: Int64] = [:]
        var thirdPartyDailyUTC: [String: Int64] = [:]
        var totalInput: Int64 = 0
        var totalCached: Int64 = 0
        var totalOutput: Int64 = 0
        var totalTokens: Int64 = 0
        var thirdPartyTokens: Int64 = 0

        for summary in summariesByKey.values {
            let isThirdParty = summary.isThirdPartyProvider
            totalInput += summary.inputTokens
            totalCached += summary.cachedInputTokens
            totalOutput += summary.outputTokens
            totalTokens += summary.totalTokens
            if isThirdParty {
                thirdPartyTokens += summary.totalTokens
            }
            for (splitKey, tokens) in summary.splitDailyTokens where tokens > 0 {
                splitDaily[splitKey, default: 0] += tokens
                if let sep = splitKey.firstIndex(of: "|") {
                    let utcDay = String(splitKey[..<sep])
                    if isThirdParty {
                        thirdPartyDailyUTC[utcDay, default: 0] += tokens
                    } else {
                        dailyUTC[utcDay, default: 0] += tokens
                    }
                }
            }
        }

        return CodexLocalSummary(
            splitDailyTokens: splitDaily,
            dailyTokensUTC: dailyUTC,
            thirdPartyDailyTokensUTC: thirdPartyDailyUTC,
            sessionCount: summariesByKey.count,
            inputTokens: totalInput,
            cachedInputTokens: totalCached,
            outputTokens: totalOutput,
            totalTokens: totalTokens,
            thirdPartyTokens: thirdPartyTokens
        )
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
