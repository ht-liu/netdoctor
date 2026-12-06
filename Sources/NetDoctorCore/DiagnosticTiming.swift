import Foundation

public enum DiagnosticTiming {
    public static func milliseconds(since start: Date, now: Date = Date()) -> Int {
        max(0, Int((now.timeIntervalSince(start) * 1_000).rounded()))
    }

    public static func format(milliseconds: Int?) -> String {
        guard let milliseconds else { return "-" }
        if milliseconds < 1_000 { return "\(milliseconds) ms" }
        if milliseconds < 10_000 { return String(format: "%.2f 秒", Double(milliseconds) / 1_000) }
        if milliseconds < 60_000 { return String(format: "%.1f 秒", Double(milliseconds) / 1_000) }
        let seconds = milliseconds / 1_000
        return "\(seconds / 60) 分 \(seconds % 60) 秒"
    }
}

public struct DiagnosticActivity: Identifiable, Sendable {
    public enum Stage: String, Sendable {
        case running
        case completed
        case failed
    }

    public var id: String
    public var title: String
    public var detail: String
    public var stage: Stage
    public var durationMilliseconds: Int?

    public var isComplete: Bool { stage != .running || durationMilliseconds != nil }

    public init(
        id: String,
        title: String,
        detail: String,
        stage: Stage,
        durationMilliseconds: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.stage = stage
        self.durationMilliseconds = durationMilliseconds
    }

    public var record: DiagnosticActivityRecord {
        DiagnosticActivityRecord(
            id: id,
            title: title,
            detail: detail,
            stage: DiagnosticActivityRecord.Stage(rawValue: stage.rawValue) ?? .completed,
            durationMilliseconds: durationMilliseconds
        )
    }
}

/// 可随诊断报告一起落盘的阶段记录，供历史页回放所选报告的检查过程。
public struct DiagnosticActivityRecord: Codable, Identifiable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case running
        case completed
        case failed
    }

    public var id: String
    public var title: String
    public var detail: String
    public var stage: Stage
    public var durationMilliseconds: Int?

    public init(
        id: String,
        title: String,
        detail: String,
        stage: Stage,
        durationMilliseconds: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.stage = stage
        self.durationMilliseconds = durationMilliseconds
    }

    public var activity: DiagnosticActivity {
        DiagnosticActivity(
            id: id,
            title: title,
            detail: detail,
            stage: stage == .running ? .running : (stage == .failed ? .failed : .completed),
            durationMilliseconds: durationMilliseconds
        )
    }
}
