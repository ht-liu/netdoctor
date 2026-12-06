import XCTest
@testable import NetDoctorCore

final class NetworkMonitorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NetDoctorMonitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSettingsRoundTrip() throws {
        let store = NetworkMonitorSettingsStore(root: root)
        var state = NetworkMonitorState()
        state.settings.enabled = true
        state.settings.intervalSeconds = MonitorInterval.fifteenMinutes.rawValue
        state.settings.notifyOnRecovery = false
        state.settings.menuBarOnly = true
        state.lastHealth = .degraded
        state.lastCheckedAt = Date(timeIntervalSince1970: 123)
        state.pausedUntil = Date(timeIntervalSince1970: 456)
        try store.save(state)
        let loaded = store.load()
        XCTAssertTrue(loaded.settings.enabled)
        XCTAssertEqual(loaded.settings.intervalSeconds, 900)
        XCTAssertFalse(loaded.settings.notifyOnRecovery)
        XCTAssertTrue(loaded.settings.menuBarOnly)
        XCTAssertEqual(loaded.lastHealth, .degraded)
        XCTAssertEqual(loaded.pausedUntil, Date(timeIntervalSince1970: 456))
    }

    func testOldSettingsGainAutomaticTriggerDefaults() throws {
        let file = root.appendingPathComponent("monitor.json")
        let oldJSON = """
        {
          "settings": {
            "enabled": true,
            "intervalSeconds": 900,
            "notifyOnError": true,
            "notifyOnRecovery": false
          },
          "lastCheckedAt": "2026-11-23T04:53:27Z",
          "lastHealth": "healthy"
        }
        """
        try Data(oldJSON.utf8).write(to: file)
        let loaded = NetworkMonitorSettingsStore(root: root).load()
        XCTAssertTrue(loaded.settings.enabled)
        XCTAssertEqual(loaded.settings.intervalSeconds, 900)
        XCTAssertFalse(loaded.settings.notifyOnRecovery)
        XCTAssertTrue(loaded.settings.checkOnNetworkChange)
        XCTAssertTrue(loaded.settings.checkOnWake)
        XCTAssertFalse(loaded.settings.menuBarOnly)
        XCTAssertNil(loaded.pausedUntil)
    }

    func testHealthClassification() {
        let base = NetworkSnapshot(activeService: "Wi-Fi")
        let errorReport = DiagnosticReport(
            snapshot: base,
            results: [CheckResult(id: "e", title: "错误", status: .error, code: "error", summary: "错误")]
        )
        let warningReport = DiagnosticReport(
            snapshot: base,
            results: [CheckResult(id: "w", title: "警告", status: .warning, code: "warning", summary: "警告")]
        )
        let healthyReport = DiagnosticReport(
            snapshot: base,
            results: [CheckResult(id: "o", title: "正常", status: .ok, code: "ok", summary: "正常")]
        )
        XCTAssertEqual(MonitorHealth(report: errorReport), .unhealthy)
        XCTAssertEqual(MonitorHealth(report: warningReport), .degraded)
        XCTAssertEqual(MonitorHealth(report: healthyReport), .healthy)
    }

    func testOutcomeRequiresHealthTransitionForNotifications() {
        let base = NetworkSnapshot(activeService: "Wi-Fi")
        let errorReport = DiagnosticReport(
            snapshot: base,
            results: [CheckResult(id: "e", title: "错误", status: .error, code: "error", summary: "错误")]
        )
        let healthyReport = DiagnosticReport(
            snapshot: base,
            results: [CheckResult(id: "o", title: "正常", status: .ok, code: "ok", summary: "正常")]
        )
        let initialFailure = MonitorCheckOutcome(report: errorReport, previousHealth: .unknown)
        let repeatedFailure = MonitorCheckOutcome(report: errorReport, previousHealth: .unhealthy)
        let recovery = MonitorCheckOutcome(report: healthyReport, previousHealth: .unhealthy)

        XCTAssertTrue(initialFailure.shouldNotifyError)
        XCTAssertFalse(repeatedFailure.shouldNotifyError)
        XCTAssertTrue(recovery.shouldNotifyRecovery)
        XCTAssertFalse(recovery.shouldNotifyError)
    }

    func testRestoredMonitorOnlyRunsImmediatelyWhenCheckIsOverdue() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertFalse(
            MonitorTimerPolicy.shouldRunAfterLaunch(
                enabled: false,
                lastCheckedAt: nil,
                now: now,
                intervalSeconds: 300
            )
        )
        XCTAssertTrue(
            MonitorTimerPolicy.shouldRunAfterLaunch(
                enabled: true,
                lastCheckedAt: nil,
                now: now,
                intervalSeconds: 300
            )
        )
        XCTAssertFalse(
            MonitorTimerPolicy.shouldRunAfterLaunch(
                enabled: true,
                lastCheckedAt: now.addingTimeInterval(-120),
                now: now,
                intervalSeconds: 300
            )
        )
        XCTAssertTrue(
            MonitorTimerPolicy.shouldRunAfterLaunch(
                enabled: true,
                lastCheckedAt: now.addingTimeInterval(-301),
                now: now,
                intervalSeconds: 300
            )
        )
        XCTAssertEqual(MonitorTimerPolicy.interval(seconds: 1), 60)
    }

    func testPathChangeIgnoresFirstObservationAndTriggersOnRealChange() {
        var tracker = MonitorPathChangeTracker()
        let initial = MonitorPathSignature(
            status: "satisfied",
            interfaces: ["en0"],
            isExpensive: false,
            isConstrained: false
        )
        var movedToCellular = initial
        movedToCellular.interfaces = ["en5"]

        XCTAssertFalse(tracker.shouldTrigger(initial))
        XCTAssertFalse(tracker.shouldTrigger(initial))
        XCTAssertTrue(tracker.shouldTrigger(movedToCellular))
        XCTAssertFalse(tracker.shouldTrigger(movedToCellular))
    }

    func testEventTriggerDebouncesRapidChecks() {
        let now = Date(timeIntervalSince1970: 20_000)
        XCTAssertTrue(MonitorTimerPolicy.shouldRunForEvent(lastCheckedAt: nil, now: now))
        XCTAssertFalse(
            MonitorTimerPolicy.shouldRunForEvent(
                lastCheckedAt: now.addingTimeInterval(-10),
                now: now
            )
        )
        XCTAssertTrue(
            MonitorTimerPolicy.shouldRunForEvent(
                lastCheckedAt: now.addingTimeInterval(-31),
                now: now
            )
        )
    }

    func testHealthPresentationLabels() {
        XCTAssertEqual(MonitorHealth.healthy.label, "正常")
        XCTAssertEqual(MonitorHealth.degraded.label, "警告")
        XCTAssertEqual(MonitorHealth.unhealthy.label, "异常")
        XCTAssertEqual(MonitorHealth.unknown.systemImage, "questionmark.circle")
    }

    func testPausePolicyAndNextCheckSchedule() {
        let now = Date(timeIntervalSince1970: 30_000)
        XCTAssertTrue(
            MonitorPausePolicy.isPaused(
                until: now.addingTimeInterval(60),
                now: now
            )
        )
        XCTAssertFalse(
            MonitorPausePolicy.isPaused(
                until: now.addingTimeInterval(-1),
                now: now
            )
        )
        XCTAssertEqual(
            MonitorPausePolicy.resumeDate(now: now, minutes: 30),
            now.addingTimeInterval(1800)
        )
        XCTAssertEqual(
            MonitorSchedulePolicy.nextCheckDate(lastCheckedAt: now, intervalSeconds: 300),
            now.addingTimeInterval(300)
        )
        XCTAssertNil(MonitorSchedulePolicy.nextCheckDate(lastCheckedAt: nil, intervalSeconds: 300))
    }
}
