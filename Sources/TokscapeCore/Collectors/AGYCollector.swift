import Foundation

public struct AGYCollector: Sendable {
    public let brainRoots: [URL]
    public let timeZone: TimeZone

    public static func defaultBrainRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini", isDirectory: true)
        return [
            home.appendingPathComponent("antigravity/brain", isDirectory: true),
            home.appendingPathComponent("antigravity-cli/brain", isDirectory: true),
            home.appendingPathComponent("antigravity-ide/brain", isDirectory: true)
        ]
    }

    public init(
        brainRoots: [URL] = AGYCollector.defaultBrainRoots(),
        timeZone: TimeZone = .current
    ) {
        self.brainRoots = brainRoots
        self.timeZone = timeZone
    }

    private struct DiscoveredFile: Sendable {
        let convID: String
        let url: URL
        let mtimeMs: Int64
        let fileSize: Int64
    }

    public func collect(
        cache: UsageCacheStore,
        referenceDate: Date = Date()
    ) async -> ProviderSnapshot {
        let discovered = discoverTranscriptFiles()
        let cachedEntries = await cache.loadAGYFileEntries()

        if discovered.isEmpty && cachedEntries.isEmpty {
            let note = "未在本地找到 Antigravity 会话日志"
            let empty = ProviderSnapshot.empty(source: .agy, statusNote: note)
            await cache.saveSnapshot(empty)
            return empty
        }

        var summariesByID: [String: AGYFileSummary] = [:]
        summariesByID.reserveCapacity(max(discovered.count, cachedEntries.count))
        for (convID, entry) in cachedEntries {
            summariesByID[convID] = entry.summary
        }

        let activeIDs = Set(discovered.map(\.convID))
        let retainedCount = cachedEntries.keys.filter { !activeIDs.contains($0) }.count

        var toParse: [DiscoveredFile] = []
        for file in discovered {
            if let hit = cachedEntries[file.convID],
               hit.mtimeMs == file.mtimeMs,
               hit.fileSize == file.fileSize {
                continue
            }
            toParse.append(file)
        }

        if !toParse.isEmpty {
            let tz = self.timeZone
            let maxConcurrency = max(2, ProcessInfo.processInfo.activeProcessorCount)
            var toUpsert: [AGYCacheEntry] = []
            toUpsert.reserveCapacity(toParse.count)

            await withTaskGroup(of: AGYCacheEntry?.self) { group in
                var iterator = toParse.makeIterator()

                func enqueueNext() {
                    if let next = iterator.next() {
                        group.addTask {
                            guard let summary = AGYTranscriptFastScanner.scan(url: next.url, timeZone: tz) else {
                                return nil
                            }
                            return AGYCacheEntry(
                                convID: next.convID,
                                path: next.url.path,
                                mtimeMs: next.mtimeMs,
                                fileSize: next.fileSize,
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
                        if let existing = cachedEntries[entry.convID],
                           entry.summary.totalTokens < existing.summary.totalTokens {
                            // Keep high-watermark summary while advancing metadata to avoid re-scanning truncated files.
                            toUpsert.append(AGYCacheEntry(
                                convID: entry.convID,
                                path: entry.path,
                                mtimeMs: entry.mtimeMs,
                                fileSize: entry.fileSize,
                                summary: existing.summary
                            ))
                            summariesByID[entry.convID] = existing.summary
                        } else {
                            toUpsert.append(entry)
                            summariesByID[entry.convID] = entry.summary
                        }
                    }
                    enqueueNext()
                }
            }

            if !toUpsert.isEmpty {
                await cache.upsertAGYFileEntries(toUpsert)
            }
        }

        var dailyMap: [String: Int64] = [:]
        var modelsMap: [String: AGYModelAccumulator] = [:]
        var totalInput: Int64 = 0
        var totalCacheRead: Int64 = 0
        var totalOutput: Int64 = 0
        var longestTurnSec = 0

        for summary in summariesByID.values {
            totalInput += summary.inputTokens
            totalCacheRead += summary.cacheReadTokens
            totalOutput += summary.outputTokens
            if summary.longestTurnSec > longestTurnSec {
                longestTurnSec = summary.longestTurnSec
            }
            for (day, tokens) in summary.dailyTokens {
                dailyMap[day, default: 0] += tokens
            }
            for (model, acc) in summary.models {
                var target = modelsMap[model] ?? AGYModelAccumulator()
                target.tokens += acc.tokens
                target.inputTokens += acc.inputTokens
                target.cacheReadTokens += acc.cacheReadTokens
                target.outputTokens += acc.outputTokens
                target.steps += acc.steps
                modelsMap[model] = target
            }
        }

        let topModels = modelsMap
            .map { name, acc in
                ModelBreakdown(
                    model: name,
                    tokens: acc.tokens,
                    inputTokens: acc.inputTokens,
                    cacheReadTokens: acc.cacheReadTokens,
                    outputTokens: acc.outputTokens,
                    steps: acc.steps
                )
            }
            .sorted { lhs, rhs in
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                return lhs.steps > rhs.steps
            }

        let statusNote: String?
        if !toParse.isEmpty && retainedCount > 0 {
            statusNote = "已增量更新 \(toParse.count) 个会话 · 账本保留 \(retainedCount) 个已删会话"
        } else if !toParse.isEmpty {
            statusNote = "已增量更新 \(toParse.count) 个会话"
        } else if retainedCount > 0 {
            statusNote = "账本已保留 \(retainedCount) 个已删会话"
        } else {
            statusNote = nil
        }

        let lifetimeTokens = totalInput + totalCacheRead + totalOutput
        let snapshot = Aggregator.buildSingleSourceSnapshot(
            source: .agy,
            lifetimeTokens: lifetimeTokens,
            dailyMap: dailyMap,
            longestRunningTurnSec: longestTurnSec,
            totalThreads: summariesByID.count,
            inputTokens: totalInput,
            cacheReadTokens: totalCacheRead,
            outputTokens: totalOutput,
            topModels: topModels,
            fetchedAt: referenceDate,
            referenceDate: referenceDate,
            timeZone: timeZone,
            statusNote: statusNote
        )

        await cache.saveSnapshot(snapshot)
        return snapshot
    }

    private func discoverTranscriptFiles() -> [DiscoveredFile] {
        let fm = FileManager.default
        var byConvID: [String: DiscoveredFile] = [:]

        for root in brainRoots {
            guard let children = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for dir in children {
                let convID = dir.lastPathComponent
                let transcriptURL = dir
                    .appendingPathComponent(".system_generated", isDirectory: true)
                    .appendingPathComponent("logs", isDirectory: true)
                    .appendingPathComponent("transcript.jsonl", isDirectory: false)

                guard let values = try? transcriptURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
                ), values.isRegularFile == true else {
                    continue
                }

                let mtimeMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0)
                let fileSize = Int64(values.fileSize ?? 0)
                let candidate = DiscoveredFile(
                    convID: convID,
                    url: transcriptURL,
                    mtimeMs: mtimeMs,
                    fileSize: fileSize
                )

                if let existing = byConvID[convID] {
                    if candidate.fileSize > existing.fileSize ||
                        (candidate.fileSize == existing.fileSize && candidate.mtimeMs > existing.mtimeMs) {
                        byConvID[convID] = candidate
                    }
                } else {
                    byConvID[convID] = candidate
                }
            }
        }

        return Array(byConvID.values)
    }
}
