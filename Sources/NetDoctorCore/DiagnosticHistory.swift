import Foundation

public struct DiagnosticHistoryEntry: Codable, Identifiable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var finishedAt: Date
    public var activeService: String?
    public var activeDevice: String?
    public var dnsServers: [String]
    public var wifiSSID: String?
    public var proxySummary: String
    public var errorCount: Int
    public var warningCount: Int
    public var infoCount: Int
    public var reportFile: String

    public init(
        id: UUID,
        startedAt: Date,
        finishedAt: Date,
        activeService: String?,
        activeDevice: String?,
        dnsServers: [String],
        wifiSSID: String?,
        proxySummary: String,
        errorCount: Int,
        warningCount: Int,
        infoCount: Int,
        reportFile: String
    ) {
        self.id = id
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.activeService = activeService
        self.activeDevice = activeDevice
        self.dnsServers = dnsServers
        self.wifiSSID = wifiSSID
        self.proxySummary = proxySummary
        self.errorCount = errorCount
        self.warningCount = warningCount
        self.infoCount = infoCount
        self.reportFile = reportFile
    }
}

public extension DiagnosticHistoryEntry {
    var displayWiFiSSID: String? {
        guard let wifiSSID,
              WiFiSSIDReader.looksLikeSSID(wifiSSID) else { return nil }
        return wifiSSID
    }
}

public struct ConfigurationDifference: Codable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var before: String
    public var after: String

    public init(title: String, before: String, after: String) {
        self.id = title
        self.title = title
        self.before = before
        self.after = after
    }
}

public enum HistoryHealth: String, Codable, Sendable {
    case healthy
    case degraded
    case unhealthy
    case unknown

    public init(entry: DiagnosticHistoryEntry) {
        if entry.errorCount > 0 {
            self = .unhealthy
        } else if entry.warningCount > 0 {
            self = .degraded
        } else {
            self = .healthy
        }
    }

    public var label: String {
        switch self {
        case .healthy: "正常"
        case .degraded: "警告"
        case .unhealthy: "异常"
        case .unknown: "无记录"
        }
    }
}

public struct HistoryTrendPoint: Identifiable, Sendable {
    public var bucketStart: Date
    public var health: HistoryHealth
    public var checkCount: Int
    public var errorCount: Int
    public var warningCount: Int

    public var id: Date { bucketStart }
    public var hourStart: Date { bucketStart }

    public init(
        bucketStart: Date,
        health: HistoryHealth,
        checkCount: Int,
        errorCount: Int,
        warningCount: Int
    ) {
        self.bucketStart = bucketStart
        self.health = health
        self.checkCount = checkCount
        self.errorCount = errorCount
        self.warningCount = warningCount
    }
}

public enum HistoryTrendRange: String, Codable, CaseIterable, Identifiable, Sendable {
    case day
    case week

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .day: "24 小时"
        case .week: "7 天"
        }
    }

    public var bucketLabel: String {
        switch self {
        case .day: "每格 1 小时"
        case .week: "每格 1 天"
        }
    }
}

public struct HistoryTrend: Sendable {
    public var points: [HistoryTrendPoint]
    public var totalChecks: Int
    public var healthyChecks: Int
    public var degradedChecks: Int
    public var unhealthyChecks: Int

    public init(
        points: [HistoryTrendPoint],
        totalChecks: Int,
        healthyChecks: Int,
        degradedChecks: Int,
        unhealthyChecks: Int
    ) {
        self.points = points
        self.totalChecks = totalChecks
        self.healthyChecks = healthyChecks
        self.degradedChecks = degradedChecks
        self.unhealthyChecks = unhealthyChecks
    }
}

public enum HistoryTrendBuilder {
    public static func build(
        entries: [DiagnosticHistoryEntry],
        range: HistoryTrendRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> HistoryTrend {
        let count = range == .day ? 24 : 7
        let component: Calendar.Component = range == .day ? .hour : .day
        let currentBucket = calendar.dateInterval(of: component, for: now)?.start ?? now
        let starts = (0..<count).reversed().compactMap {
            calendar.date(byAdding: component, value: -$0, to: currentBucket)
        }
        let startSet = Set(starts)
        let inWindowEntries = entries.filter { entry in
            guard let bucket = calendar.dateInterval(of: component, for: entry.finishedAt)?.start else {
                return false
            }
            return startSet.contains(bucket)
        }
        var buckets: [Date: (count: Int, errors: Int, warnings: Int)] = [:]
        for entry in inWindowEntries {
            guard let bucket = calendar.dateInterval(of: component, for: entry.finishedAt)?.start else {
                continue
            }
            var current = buckets[bucket, default: (0, 0, 0)]
            current.count += 1
            current.errors += entry.errorCount
            current.warnings += entry.warningCount
            buckets[bucket] = current
        }

        let points = starts.map { start -> HistoryTrendPoint in
            let bucket = buckets[start] ?? (0, 0, 0)
            let health: HistoryHealth
            if bucket.count == 0 {
                health = .unknown
            } else if bucket.errors > 0 {
                health = .unhealthy
            } else if bucket.warnings > 0 {
                health = .degraded
            } else {
                health = .healthy
            }
            return HistoryTrendPoint(
                bucketStart: start,
                health: health,
                checkCount: bucket.count,
                errorCount: bucket.errors,
                warningCount: bucket.warnings
            )
        }

        return HistoryTrend(
            points: points,
            totalChecks: inWindowEntries.count,
            healthyChecks: inWindowEntries.filter { $0.errorCount == 0 && $0.warningCount == 0 }.count,
            degradedChecks: inWindowEntries.filter { $0.errorCount == 0 && $0.warningCount > 0 }.count,
            unhealthyChecks: inWindowEntries.filter { $0.errorCount > 0 }.count
        )
    }

    public static func build(
        entries: [DiagnosticHistoryEntry],
        now: Date = Date(),
        hours: Int = 24,
        calendar: Calendar = .current
    ) -> HistoryTrend {
        _ = hours
        return build(entries: entries, range: .day, now: now, calendar: calendar)
    }
}

public struct HistoryChangeSummary: Identifiable, Sendable {
    public var id: String
    public var changedAt: Date
    public var title: String
    public var before: String
    public var after: String

    public init(changedAt: Date, title: String, before: String, after: String, id: String? = nil) {
        self.id = id ?? "\(changedAt.timeIntervalSince1970)-\(title)"
        self.changedAt = changedAt
        self.title = title
        self.before = before
        self.after = after
    }
}

public enum HistoryChangeBuilder {
    public static func build(
        entries: [DiagnosticHistoryEntry],
        limit: Int = 6
    ) -> [HistoryChangeSummary] {
        let sorted = entries.sorted { $0.finishedAt > $1.finishedAt }
        guard sorted.count > 1 else { return [] }
        var result: [HistoryChangeSummary] = []

        for index in 0..<(sorted.count - 1) {
            let newer = sorted[index]
            let older = sorted[index + 1]
            let changedAt = newer.finishedAt
            if let before = older.displayWiFiSSID, let after = newer.displayWiFiSSID {
                append("Wi‑Fi 名称", before, after, changedAt, &result)
            }
            append("活动服务", older.activeService ?? "-", newer.activeService ?? "-", changedAt, &result)
            append("活动接口", older.activeDevice ?? "-", newer.activeDevice ?? "-", changedAt, &result)
            append(
                "DNS",
                older.dnsServers.joined(separator: "、").ifEmpty("自动"),
                newer.dnsServers.joined(separator: "、").ifEmpty("自动"),
                changedAt,
                &result
            )
            append("系统代理", older.proxySummary, newer.proxySummary, changedAt, &result)
            let olderHealth = HistoryHealth(entry: older)
            let newerHealth = HistoryHealth(entry: newer)
            append("健康状态", olderHealth.label, newerHealth.label, changedAt, &result)
            if result.count >= limit { break }
        }
        return Array(result.prefix(limit))
    }

    private static func append(
        _ title: String,
        _ before: String,
        _ after: String,
        _ changedAt: Date,
        _ result: inout [HistoryChangeSummary]
    ) {
        guard before != after else { return }
        result.append(HistoryChangeSummary(changedAt: changedAt, title: title, before: before, after: after))
    }
}

public enum HistoryTrendCSVExporter {
    public static func makeCSV(trend: HistoryTrend) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var rows = ["bucket_start,health,check_count,error_count,warning_count"]
        rows += trend.points.map { point in
            [
                csvField(formatter.string(from: point.bucketStart)),
                csvField(point.health.label),
                String(point.checkCount),
                String(point.errorCount),
                String(point.warningCount)
            ].joined(separator: ",")
        }
        return "\u{FEFF}" + rows.joined(separator: "\n") + "\n"
    }

    private static func csvField(_ value: String) -> String {
        guard value.contains(",") || value.contains("\"") || value.contains("\n") else {
            return value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

public enum HistoryRetentionPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case last10
    case last30
    case last100
    case last365Days
    case unlimited

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .last10: "最近 10 条"
        case .last30: "最近 30 条"
        case .last100: "最近 100 条"
        case .last365Days: "最近 365 天"
        case .unlimited: "不自动清理（手动管理）"
        }
    }

    public func keptEntries(_ entries: [DiagnosticHistoryEntry], now: Date) -> [DiagnosticHistoryEntry] {
        let sorted = entries.sorted { $0.finishedAt > $1.finishedAt }
        switch self {
        case .last10:
            return Array(sorted.prefix(10))
        case .last30:
            return Array(sorted.prefix(30))
        case .last100:
            return Array(sorted.prefix(100))
        case .last365Days:
            let cutoff = now.addingTimeInterval(-365 * 24 * 60 * 60)
            return sorted.filter { $0.finishedAt >= cutoff }
        case .unlimited:
            return sorted
        }
    }
}

public struct DiagnosticHistorySettings: Codable, Equatable, Sendable {
    public var retention: HistoryRetentionPolicy

    public init(retention: HistoryRetentionPolicy = .last10) {
        self.retention = retention
    }
}

public final class DiagnosticHistorySettingsStore: @unchecked Sendable {
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let fileURL: URL

    public init(fileManager: FileManager = .default, root: URL? = nil) {
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.decoder = JSONDecoder()
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = root ?? support
            .appendingPathComponent("NetDoctor", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        self.fileURL = directory.appendingPathComponent("settings.json")
    }

    public func load() -> DiagnosticHistorySettings {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let settings = try? decoder.decode(DiagnosticHistorySettings.self, from: data) else {
            return DiagnosticHistorySettings()
        }
        return settings
    }

    public func save(_ settings: DiagnosticHistorySettings) throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(settings).write(to: fileURL, options: .atomic)
    }
}

public struct HistoryCleanupPreview: Sendable {
    public var entryCount: Int
    public var fileCount: Int
    public var byteCount: Int64

    public init(entryCount: Int, fileCount: Int, byteCount: Int64) {
        self.entryCount = entryCount
        self.fileCount = fileCount
        self.byteCount = byteCount
    }
}

/// 批量删除中部分文件失败：已成功的记录已从索引摘除，失败项仍保留在索引里。
public enum HistoryDeletionError: LocalizedError {
    case partial(failures: [String], removedCount: Int)

    public var errorDescription: String? {
        switch self {
        case .partial(let failures, let removedCount):
            return "已删除 \(removedCount) 条，另有 \(failures.count) 项失败：\(failures.joined(separator: "；"))"
        }
    }
}

public struct HistoryCleanupResult: Sendable {
    public var entryCount: Int
    public var fileCount: Int
    public var byteCount: Int64

    public init(entryCount: Int, fileCount: Int, byteCount: Int64) {
        self.entryCount = entryCount
        self.fileCount = fileCount
        self.byteCount = byteCount
    }
}

public final class DiagnosticHistoryStore: @unchecked Sendable {
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let root: URL

    public init(fileManager: FileManager = .default, root: URL? = nil) {
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.root = root ?? support
            .appendingPathComponent("NetDoctor", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
    }

    public func save(
        _ report: DiagnosticReport,
        retention: HistoryRetentionPolicy? = nil,
        useTrash: Bool = true
    ) throws -> DiagnosticHistoryEntry {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let filename = "report-\(report.id.uuidString).json"
        let reportURL = root.appendingPathComponent(filename)
        try encoder.encode(report).write(to: reportURL, options: .atomic)
        let counts = report.counts
        let entry = DiagnosticHistoryEntry(
            id: report.id,
            startedAt: report.startedAt,
            finishedAt: report.finishedAt,
            activeService: report.snapshot.activeService,
            activeDevice: report.snapshot.activeDevice,
            dnsServers: report.snapshot.dns.servers,
            wifiSSID: report.snapshot.wifiSSID,
            proxySummary: Self.proxySummary(report.snapshot),
            errorCount: counts[.error, default: 0],
            warningCount: counts[.warning, default: 0],
            infoCount: counts[.info, default: 0],
            reportFile: filename
        )
        try saveIndex(adding: entry)
        if let retention {
            // 保存后立即按保留策略裁剪，避免历史在用户不手动点“清理”时无限增长。
            _ = try? applyRetention(retention: retention, now: report.finishedAt, useTrash: useTrash)
        }
        return entry
    }

    public func entries() throws -> [DiagnosticHistoryEntry] {
        guard fileManager.fileExists(atPath: indexURL.path) else { return [] }
        return try decoder.decode([DiagnosticHistoryEntry].self, from: Data(contentsOf: indexURL))
            .sorted { $0.finishedAt > $1.finishedAt }
    }

    public func report(for entry: DiagnosticHistoryEntry) throws -> DiagnosticReport {
        let url = root.appendingPathComponent(entry.reportFile)
        return try decoder.decode(DiagnosticReport.self, from: Data(contentsOf: url))
    }

    public func report(id: UUID) throws -> DiagnosticReport? {
        guard let entry = try entries().first(where: { $0.id == id }) else { return nil }
        return try report(for: entry)
    }

    @discardableResult
    public func deleteEntries(ids: Set<UUID>, useTrash: Bool = true) throws -> HistoryCleanupResult {
        guard !ids.isEmpty else { return HistoryCleanupResult(entryCount: 0, fileCount: 0, byteCount: 0) }
        let existing = try entries()
        let selected = existing.filter { ids.contains($0.id) }
        var bytes: Int64 = 0
        var deletedFiles = 0
        var removedIDs: Set<UUID> = []
        var failures: [String] = []
        for entry in selected {
            guard reportID(from: entry.reportFile) == entry.id else {
                // 索引记录的文件名与自身 ID 对不上，说明索引已损坏：不删文件，
                // 但仍把这条无效记录从索引里摘掉，避免它反复出现在列表中。
                removedIDs.insert(entry.id)
                failures.append("索引记录 \(entry.id) 的文件名无效，已从列表移除但未删除文件。")
                continue
            }
            let url = root.appendingPathComponent(entry.reportFile)
            guard fileManager.fileExists(atPath: url.path) else {
                removedIDs.insert(entry.id)
                continue
            }
            bytes += (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            do {
                if useTrash {
                    try fileManager.trashItem(at: url, resultingItemURL: nil)
                } else {
                    try fileManager.removeItem(at: url)
                }
                deletedFiles += 1
                removedIDs.insert(entry.id)
            } catch {
                // 单个文件失败不中断整批：其余继续删，最后统一从索引摘除已成功项。
                failures.append("\(entry.reportFile)：\(error.localizedDescription)")
            }
        }
        let kept = existing.filter { !removedIDs.contains($0.id) }
        try encoder.encode(kept).write(to: indexURL, options: .atomic)
        if !failures.isEmpty {
            throw HistoryDeletionError.partial(failures: failures, removedCount: removedIDs.count)
        }
        return HistoryCleanupResult(entryCount: removedIDs.count, fileCount: deletedFiles, byteCount: bytes)
    }

    public func previewCleanup(
        retention: HistoryRetentionPolicy,
        now: Date = Date()
    ) throws -> HistoryCleanupPreview {
        let entries = try entries()
        let keptIDs = Set(retention.keptEntries(entries, now: now).map(\.id))
        let reportFiles = try reportFiles()
        let candidates = reportFiles.filter { url in
            guard let id = reportID(from: url.lastPathComponent) else { return true }
            return !keptIDs.contains(id)
        }
        let bytes = candidates.reduce(Int64(0)) { result, url in
            result + ((try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return HistoryCleanupPreview(
            entryCount: entries.filter { !keptIDs.contains($0.id) }.count,
            fileCount: candidates.count,
            byteCount: bytes
        )
    }

    @discardableResult
    public func applyRetention(
        retention: HistoryRetentionPolicy,
        now: Date = Date(),
        useTrash: Bool = true
    ) throws -> HistoryCleanupResult {
        let entries = try entries()
        let kept = retention.keptEntries(entries, now: now)
        let keptIDs = Set(kept.map(\.id))
        let candidates = try reportFiles().filter { url in
            guard let id = reportID(from: url.lastPathComponent) else { return true }
            return !keptIDs.contains(id)
        }
        var bytes: Int64 = 0
        for url in candidates {
            bytes += (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            if useTrash {
                try fileManager.trashItem(at: url, resultingItemURL: nil)
            } else {
                try fileManager.removeItem(at: url)
            }
        }
        try encoder.encode(kept).write(to: indexURL, options: .atomic)
        return HistoryCleanupResult(
            entryCount: entries.count - kept.count,
            fileCount: candidates.count,
            byteCount: bytes
        )
    }

    public func differences(
        from older: DiagnosticReport,
        to newer: DiagnosticReport
    ) -> [ConfigurationDifference] {
        var result: [ConfigurationDifference] = []
        appendDifference("活动服务", older.snapshot.activeService ?? "-", newer.snapshot.activeService ?? "-", to: &result)
        appendDifference("活动接口", older.snapshot.activeDevice ?? "-", newer.snapshot.activeDevice ?? "-", to: &result)
        appendDifference(
            "Wi‑Fi 名称",
            older.snapshot.wifiSSID.flatMap { WiFiSSIDReader.looksLikeSSID($0) ? $0 : nil } ?? "不可用",
            newer.snapshot.wifiSSID.flatMap { WiFiSSIDReader.looksLikeSSID($0) ? $0 : nil } ?? "不可用",
            to: &result
        )
        appendDifference(
            "DNS",
            older.snapshot.dns.servers.joined(separator: "、").ifEmpty("自动"),
            newer.snapshot.dns.servers.joined(separator: "、").ifEmpty("自动"),
            to: &result
        )
        appendDifference("默认网关", older.snapshot.defaultRoute ?? "-", newer.snapshot.defaultRoute ?? "-", to: &result)
        appendDifference("系统代理", Self.proxySummary(older.snapshot), Self.proxySummary(newer.snapshot), to: &result)
        let oldIP = older.snapshot.primaryInterface?.ipv4 ?? "-"
        let newIP = newer.snapshot.primaryInterface?.ipv4 ?? "-"
        appendDifference("IP 地址", oldIP, newIP, to: &result)
        appendDifference("检查结果", Self.resultSummary(older), Self.resultSummary(newer), to: &result)
        return result
    }

    private var indexURL: URL {
        root.appendingPathComponent("index.json")
    }

    private func saveIndex(adding entry: DiagnosticHistoryEntry) throws {
        var all = try entries()
        all.removeAll { $0.id == entry.id }
        all.insert(entry, at: 0)
        // 不再硬编码 100 条上限：是否裁剪完全交给保留策略，否则选了“最近 365 天”
        // 或“不自动限制”后，第 101 条起会只剩文件、索引里查不到。
        try encoder.encode(all).write(to: indexURL, options: .atomic)
    }

    private func reportFiles() throws -> [URL] {
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        return try fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent.hasPrefix("report-") && $0.pathExtension == "json"
        }
    }

    private func reportID(from filename: String) -> UUID? {
        guard filename.hasPrefix("report-"), filename.hasSuffix(".json") else { return nil }
        let value = String(filename.dropFirst("report-".count).dropLast(".json".count))
        return UUID(uuidString: value)
    }

    private func appendDifference(
        _ title: String,
        _ before: String,
        _ after: String,
        to result: inout [ConfigurationDifference]
    ) {
        if before != after {
            result.append(ConfigurationDifference(title: title, before: before, after: after))
        }
    }

    private static func proxySummary(_ snapshot: NetworkSnapshot) -> String {
        let enabled = snapshot.proxies.filter(\.enabled)
        return enabled.isEmpty
            ? "未启用"
            : enabled.map { "\($0.kind.rawValue):\($0.endpoint ?? "-")" }.joined(separator: "、")
    }

    private static func resultSummary(_ report: DiagnosticReport) -> String {
        let counts = report.counts
        return "正常 \(counts[.ok, default: 0])、警告 \(counts[.warning, default: 0])、错误 \(counts[.error, default: 0])、信息 \(counts[.info, default: 0])"
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
