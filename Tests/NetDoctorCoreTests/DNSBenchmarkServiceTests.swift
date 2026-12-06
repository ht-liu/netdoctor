import XCTest
@testable import NetDoctorCore

private final class DNSBenchmarkFixtureRunner: CommandRunning, @unchecked Sendable {
    private(set) var calls: [[String]] = []

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> CommandOutput {
        calls.append([executable] + arguments)
        return CommandOutput(
            stdout: ";; Query time: 17 msec\napple.com. 60 IN A 17.253.144.10",
            stderr: "",
            exitCode: 0
        )
    }
}

final class DNSBenchmarkServiceTests: XCTestCase {
    func testPresetsContainAtLeastFiveCandidates() {
        XCTAssertGreaterThanOrEqual(DNSBenchmarkService.presets.count, 5)
        XCTAssertTrue(DNSBenchmarkService.presets.contains(where: { $0.primary == "119.29.29.29" }))
        XCTAssertTrue(DNSBenchmarkService.presets.contains(where: { $0.primary == "8.8.8.8" }))
    }

    func testBenchmarkUsesThreeSamplesAndMedian() async {
        let runner = DNSBenchmarkFixtureRunner()
        let service = DNSBenchmarkService(runner: runner)
        let candidate = DNSBenchmarkService.presets[0]
        let result = await service.benchmark(candidate, samples: 3)
        XCTAssertEqual(result.successCount, 3)
        XCTAssertEqual(result.medianMilliseconds, 17)
        XCTAssertEqual(runner.calls.count, 3)
        XCTAssertNotNil(result.durationMilliseconds)
        XCTAssertTrue(runner.calls.allSatisfy { $0.contains("@119.29.29.29") })
    }

    func testDNSDurationFormattingIsConsistent() {
        XCTAssertEqual(DiagnosticTiming.format(milliseconds: 850), "850 ms")
        XCTAssertEqual(DiagnosticTiming.format(milliseconds: 1250), "1.25 秒")
        XCTAssertEqual(DiagnosticTiming.format(milliseconds: 61_200), "1 分 1 秒")
    }

    func testBenchmarkStreamEmitsEachResultWithoutSecondPass() async {
        let runner = DNSBenchmarkFixtureRunner()
        let service = DNSBenchmarkService(runner: runner)
        var resultCount = 0
        var runningCount = 0
        var activityIDs: [String] = []
        for await event in service.benchmarkStream([DNSBenchmarkService.presets[0]], samples: 3) {
            switch event {
            case .activity(let activity):
                if activity.stage == .running { runningCount += 1 }
                activityIDs.append(activity.id)
            case .result(let result):
                resultCount += 1
                XCTAssertNotNil(result.durationMilliseconds)
            case .completed(let message):
                XCTAssertNil(message)
            }
        }
        XCTAssertEqual(resultCount, 1)
        XCTAssertEqual(runningCount, 1)
        XCTAssertEqual(runner.calls.count, 3)
        // 开始与完成是两条活动，ID 必须不同，否则 ForEach 会重复 ID。
        XCTAssertEqual(Set(activityIDs).count, activityIDs.count)
    }

    func testDiagnosticEngineBuildsDNSPlanWithStructuredServers() {
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["192.168.0.1"], isAutomatic: true)
        )
        let benchmark = NetworkParsing.benchmarkRow(
            name: "腾讯 DNSPod",
            servers: ["119.29.29.29", "182.254.116.116"],
            kind: .preset,
            samples: [10, 12, 11]
        )
        let plan = DiagnosticEngine().buildDNSSwitchPlan(snapshot: snapshot, result: benchmark)
        XCTAssertEqual(plan?.actions.first?.id, "dns-set")
        XCTAssertEqual(plan?.actions.first?.dnsServers, ["119.29.29.29", "182.254.116.116"])
        XCTAssertEqual(plan?.actions.first?.risk, .low)
    }

    func testCurrentAutomaticCandidateIsFirst() {
        let configuration = DNSConfiguration(service: "Wi-Fi", servers: ["192.168.0.1"], isAutomatic: true)
        let candidates = DNSBenchmarkService().candidates(for: configuration)
        XCTAssertEqual(candidates.first?.kind, .currentAutomatic)
        XCTAssertEqual(candidates.first?.primary, "192.168.0.1")
        XCTAssertEqual(candidates.count, DNSBenchmarkService.presets.count + 1)
    }

    func testPresetDNSIsNotDuplicatedAsCurrentRow() {
        let configuration = DNSConfiguration(
            service: "Wi-Fi",
            servers: ["223.5.5.5", "223.6.6.6"],
            isAutomatic: false
        )
        let candidates = DNSBenchmarkService().candidates(for: configuration)
        XCTAssertEqual(candidates.count, DNSBenchmarkService.presets.count)
        XCTAssertEqual(candidates.filter { $0.servers == configuration.servers }.count, 1)
    }

    func testCurrentDNSIsMatchedByActualServersAndMovedFirst() {
        let configuration = DNSConfiguration(
            service: "Wi-Fi",
            servers: ["114.114.114.114", "114.114.115.115"],
            isAutomatic: false
        )
        let results = [
            NetworkParsing.benchmarkRow(
                name: "腾讯 DNSPod",
                servers: ["119.29.29.29", "182.254.116.116"],
                kind: .preset,
                samples: [10]
            ),
            NetworkParsing.benchmarkRow(
                name: "114 DNS",
                servers: ["114.114.115.115", "114.114.114.114"],
                kind: .preset,
                samples: [20]
            )
        ]
        let current = results[1]
        XCTAssertTrue(DNSBenchmarkService.isCurrent(current, configuration: configuration))
        let ordered = DNSBenchmarkService.currentFirst(results, configuration: configuration)
        XCTAssertEqual(ordered.first?.name, "114 DNS")
    }
}
