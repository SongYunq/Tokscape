import Foundation

public struct CodexLocalSummary: Sendable, Equatable {
    /// Key format: "YYYY-MM-DD|YYYY-MM-DD" representing "utcDay|localDay".
    public var splitDailyTokens: [String: Int64]
    public var dailyTokensUTC: [String: Int64]
    public var sessionCount: Int
    public var inputTokens: Int64
    public var cachedInputTokens: Int64
    public var outputTokens: Int64
    public var totalTokens: Int64

    public init(
        splitDailyTokens: [String: Int64] = [:],
        dailyTokensUTC: [String: Int64] = [:],
        sessionCount: Int = 0,
        inputTokens: Int64 = 0,
        cachedInputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        totalTokens: Int64 = 0
    ) {
        self.splitDailyTokens = splitDailyTokens
        self.dailyTokensUTC = dailyTokensUTC
        self.sessionCount = sessionCount
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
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

    private struct DiscoveredFile: Sendable {
        let fileKey: String
        let url: URL
        let mtimeMs: Int64
        let fileSize: Int64
    }

    public func collect(cache: UsageCacheStore) async -> CodexLocalSummary {
        let discovered = discoverSessionFiles()
        if discovered.isEmpty {
            await cache.pruneCodexEntries(keeping: [])
            return .empty
        }

        let cachedEntries = await cache.loadCodexFileEntries()
        let tzID = timeZone.identifier

        var resolvedSummaries: [CodexFileSummary] = []
        resolvedSummaries.reserveCapacity(discovered.count)

        var toParse: [DiscoveredFile] = []
        for file in discovered {
            if let hit = cachedEntries[file.fileKey],
               hit.mtimeMs == file.mtimeMs,
               hit.fileSize == file.fileSize,
               hit.timeZoneID == tzID {
                resolvedSummaries.append(hit.summary)
            } else {
                toParse.append(file)
            }
        }

        if !toParse.isEmpty {
            let tz = self.timeZone
            let maxConcurrency = max(2, ProcessInfo.processInfo.activeProcessorCount)
            var newlyParsed: [CodexCacheEntry] = []
            newlyParsed.reserveCapacity(toParse.count)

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
                        newlyParsed.append(entry)
                        resolvedSummaries.append(entry.summary)
                    }
                    enqueueNext()
                }
            }

            if !newlyParsed.isEmpty {
                await cache.upsertCodexFileEntries(newlyParsed)
            }
        }

        let activeKeys = Set(discovered.map(\.fileKey))
        await cache.pruneCodexEntries(keeping: activeKeys)

        var splitDaily: [String: Int64] = [:]
        var dailyUTC: [String: Int64] = [:]
        var totalInput: Int64 = 0
        var totalCached: Int64 = 0
        var totalOutput: Int64 = 0
        var totalTokens: Int64 = 0

        for summary in resolvedSummaries {
            totalInput += summary.inputTokens
            totalCached += summary.cachedInputTokens
            totalOutput += summary.outputTokens
            totalTokens += summary.totalTokens
            for (splitKey, tokens) in summary.splitDailyTokens where tokens > 0 {
                splitDaily[splitKey, default: 0] += tokens
                if let sep = splitKey.firstIndex(of: "|") {
                    let utcDay = String(splitKey[..<sep])
                    dailyUTC[utcDay, default: 0] += tokens
                }
            }
        }

        return CodexLocalSummary(
            splitDailyTokens: splitDaily,
            dailyTokensUTC: dailyUTC,
            sessionCount: discovered.count,
            inputTokens: totalInput,
            cachedInputTokens: totalCached,
            outputTokens: totalOutput,
            totalTokens: totalTokens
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
                let key = fileURL.standardizedFileURL.path
                byKey[key] = DiscoveredFile(
                    fileKey: key,
                    url: fileURL,
                    mtimeMs: mtimeMs,
                    fileSize: fileSize
                )
            }
        }

        return Array(byKey.values)
    }
}
