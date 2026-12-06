import Foundation

public enum MonitorInterval: Int, Codable, CaseIterable, Identifiable, Sendable {
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1800

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .oneMinute: "1 分钟"
        case .fiveMinutes: "5 分钟"
        case .fifteenMinutes: "15 分钟"
        case .thirtyMinutes: "30 分钟"
        }
    }
}

public struct NetworkMonitorSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var intervalSeconds: Int
    public var notifyOnError: Bool
    public var notifyOnRecovery: Bool
    public var checkOnNetworkChange: Bool
    public var checkOnWake: Bool
    public var menuBarOnly: Bool

    public init(
        enabled: Bool = false,
        intervalSeconds: Int = MonitorInterval.fiveMinutes.rawValue,
        notifyOnError: Bool = true,
        notifyOnRecovery: Bool = true,
        checkOnNetworkChange: Bool = true,
        checkOnWake: Bool = true,
        menuBarOnly: Bool = false
    ) {
        self.enabled = enabled
        self.intervalSeconds = intervalSeconds
        self.notifyOnError = notifyOnError
        self.notifyOnRecovery = notifyOnRecovery
        self.checkOnNetworkChange = checkOnNetworkChange
        self.checkOnWake = checkOnWake
        self.menuBarOnly = menuBarOnly
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case intervalSeconds
        case notifyOnError
        case notifyOnRecovery
        case checkOnNetworkChange
        case checkOnWake
        case menuBarOnly
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        intervalSeconds = try container.decodeIfPresent(Int.self, forKey: .intervalSeconds)
            ?? MonitorInterval.fiveMinutes.rawValue
        notifyOnError = try container.decodeIfPresent(Bool.self, forKey: .notifyOnError) ?? true
        notifyOnRecovery = try container.decodeIfPresent(Bool.self, forKey: .notifyOnRecovery) ?? true
        checkOnNetworkChange = try container.decodeIfPresent(Bool.self, forKey: .checkOnNetworkChange) ?? true
        checkOnWake = try container.decodeIfPresent(Bool.self, forKey: .checkOnWake) ?? true
        menuBarOnly = try container.decodeIfPresent(Bool.self, forKey: .menuBarOnly) ?? false
    }
}

public enum MonitorHealth: String, Codable, Sendable {
    case healthy
    case degraded
    case unhealthy
    case unknown

    public init(report: DiagnosticReport) {
        let counts = report.counts
        if counts[.error, default: 0] > 0 {
            self = .unhealthy
        } else if counts[.warning, default: 0] > 0 {
            self = .degraded
        } else if counts[.ok, default: 0] > 0 {
            self = .healthy
        } else {
            self = .unknown
        }
    }
}

public extension MonitorHealth {
    var label: String {
        switch self {
        case .healthy: "正常"
        case .degraded: "警告"
        case .unhealthy: "异常"
        case .unknown: "未知"
        }
    }

    var systemImage: String {
        switch self {
        case .healthy: "network"
        case .degraded: "exclamationmark.triangle.fill"
        case .unhealthy: "xmark.octagon.fill"
        case .unknown: "questionmark.circle"
        }
    }
}

public struct NetworkMonitorState: Codable, Equatable, Sendable {
    public var settings: NetworkMonitorSettings
    public var lastCheckedAt: Date?
    public var lastHealth: MonitorHealth
    public var pausedUntil: Date?

    public init(
        settings: NetworkMonitorSettings = NetworkMonitorSettings(),
        lastCheckedAt: Date? = nil,
        lastHealth: MonitorHealth = .unknown,
        pausedUntil: Date? = nil
    ) {
        self.settings = settings
        self.lastCheckedAt = lastCheckedAt
        self.lastHealth = lastHealth
        self.pausedUntil = pausedUntil
    }
}

public final class NetworkMonitorSettingsStore: @unchecked Sendable {
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let fileURL: URL

    public init(fileManager: FileManager = .default, root: URL? = nil) {
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = root ?? support.appendingPathComponent("NetDoctor", isDirectory: true)
        self.fileURL = directory.appendingPathComponent("monitor.json")
    }

    public func load() -> NetworkMonitorState {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let state = try? decoder.decode(NetworkMonitorState.self, from: data) else {
            return NetworkMonitorState(settings: NetworkMonitorSettings(enabled: false))
        }
        return state
    }

    public func save(_ state: NetworkMonitorState) throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(state).write(to: fileURL, options: .atomic)
    }
}

public enum MonitorTimerPolicy {
    public static func interval(seconds: Int) -> TimeInterval {
        TimeInterval(max(60, seconds))
    }

    public static func shouldRunAfterLaunch(enabled: Bool, lastCheckedAt: Date?, now: Date, intervalSeconds: Int) -> Bool {
        guard enabled else { return false }
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= interval(seconds: intervalSeconds)
    }

    public static func shouldRunForEvent(lastCheckedAt: Date?, now: Date, minimumGap: TimeInterval = 30) -> Bool {
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= minimumGap
    }
}

public enum MonitorPausePolicy {
    public static func isPaused(until: Date?, now: Date) -> Bool {
        guard let until else { return false }
        return until > now
    }

    public static func resumeDate(now: Date, minutes: Int) -> Date {
        now.addingTimeInterval(TimeInterval(max(1, minutes) * 60))
    }
}

public enum MonitorSchedulePolicy {
    public static func nextCheckDate(lastCheckedAt: Date?, intervalSeconds: Int) -> Date? {
        guard let lastCheckedAt else { return nil }
        return lastCheckedAt.addingTimeInterval(MonitorTimerPolicy.interval(seconds: intervalSeconds))
    }
}

public struct MonitorPathSignature: Equatable, Sendable {
    public var status: String
    public var interfaces: [String]
    public var isExpensive: Bool
    public var isConstrained: Bool

    public init(status: String, interfaces: [String], isExpensive: Bool, isConstrained: Bool) {
        self.status = status
        self.interfaces = interfaces.sorted()
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

public struct MonitorPathChangeTracker: Sendable {
    private var previousSignature: MonitorPathSignature?

    public init() {}

    public mutating func shouldTrigger(_ signature: MonitorPathSignature) -> Bool {
        defer { previousSignature = signature }
        guard let previousSignature else { return false }
        return previousSignature != signature
    }
}

public struct MonitorCheckOutcome: Sendable {
    public var report: DiagnosticReport
    public var previousHealth: MonitorHealth
    public var health: MonitorHealth

    public init(report: DiagnosticReport, previousHealth: MonitorHealth) {
        self.report = report
        self.previousHealth = previousHealth
        self.health = MonitorHealth(report: report)
    }

    public var shouldNotifyError: Bool {
        previousHealth != health && (health == .unhealthy || health == .degraded)
    }

    public var shouldNotifyRecovery: Bool {
        health == .healthy && (previousHealth == .unhealthy || previousHealth == .degraded)
    }
}
