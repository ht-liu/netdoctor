import XCTest
@testable import NetDoctorCore

private final class FixtureCollector: NetworkCollecting, @unchecked Sendable {
    var snapshot: NetworkSnapshot
    var dnsResults: [CheckResult]
    var proxyResult: CheckResult?

    init(snapshot: NetworkSnapshot, dnsResults: [CheckResult] = [], proxyResult: CheckResult? = nil) {
        self.snapshot = snapshot
        self.dnsResults = dnsResults
        self.proxyResult = proxyResult
    }

    func captureSnapshot(includeHosts: Bool) async -> NetworkSnapshot { snapshot }
    func captureDNSConfiguration() async -> DNSConfiguration? { snapshot.dns }
    func checkProxyConnectivity(_ proxy: ProxyConfiguration, bypass: Bool) async -> CheckResult {
        proxyResult ?? CheckResult(id: "proxy", title: "代理", status: .ok, code: "proxy-reachable", summary: "ok")
    }
    func checkDNSResolution(domain: String, server: String?) async -> CheckResult {
        dnsResults.first ?? CheckResult(id: "dns", title: "DNS", status: .ok, code: "dns-resolution-ok", summary: "ok")
    }
    func checkHTTP(url: String, proxy: ProxyConfiguration?) async -> CheckResult {
        CheckResult(id: url, title: "HTTPS", status: .ok, code: "https-reachable", summary: "ok")
    }
    func checkOverseasConnectivity() async -> CheckResult {
        CheckResult(id: "overseas-connectivity", title: "境外连通性", status: .info, code: "overseas-unavailable", summary: "环境状态")
    }
    func checkProxyEnvironment() -> CheckResult {
        CheckResult(id: "proxy-environment", title: "代理环境变量", status: .ok, code: "proxy-env-clear", summary: "未设置")
    }
    func checkICMP(host: String, count: Int) async -> CheckResult {
        CheckResult(id: host, title: "ICMP", status: .ok, code: "icmp-ok", summary: "ok")
    }
    func checkNetworkQuality() async -> CheckResult {
        CheckResult(id: "quality", title: "质量", status: .ok, code: "network-quality-ok", summary: "ok")
    }
}

final class DiagnosticEngineTests: XCTestCase {
    func testManualIPIsNotReportedAsDHCPFailure() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "Manual", ipv4: "192.168.1.20", subnetMask: "255.255.255.0", router: "192.168.1.1", isDefaultRoute: true)
            ],
            activeDevice: "en0",
            activeService: "Wi-Fi",
            defaultRoute: "192.168.1.1",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["192.168.1.1"], isAutomatic: false),
            wifiPowerOn: true
        )
        let report = await DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnose()
        let dhcp = report.results.first(where: { $0.id == "dhcp" })
        XCTAssertEqual(dhcp?.code, "ip-config-manual")
        XCTAssertNotEqual(dhcp?.status, .error)
    }

    func testFailedDNSBuildsSafeRepairPlan() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "DHCP", dhcpState: "BOUND", ipv4: "192.168.1.20", isDefaultRoute: true)
            ],
            activeDevice: "en0",
            activeService: "Wi-Fi",
            defaultRoute: "192.168.1.1",
            wifiPowerOn: true
        )
        let dnsFailure = CheckResult(id: "dns", title: "DNS", status: .error, code: "dns-resolution-failed", summary: "failed")
        let report = await DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot, dnsResults: [dnsFailure])).diagnose()
        XCTAssertEqual(report.repairPlan?.actions.first?.id, "dns-flush")
        XCTAssertEqual(report.repairPlan?.actions.first?.risk, .low)
        XCTAssertEqual(report.repairPlan?.actions.first?.isSelectedByDefault, true)
    }

    func testNoPlanWhenEverythingIsHealthy() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "DHCP", dhcpState: "BOUND", ipv4: "192.168.1.20", isDefaultRoute: true)
            ],
            activeDevice: "en0",
            activeService: "Wi-Fi",
            defaultRoute: "192.168.1.1",
            wifiPowerOn: true
        )
        let report = await DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnose()
        XCTAssertNil(report.repairPlan)
    }

    func testDiagnoseStreamEmitsSnapshotResultsAndFinishedReport() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "DHCP", dhcpState: "BOUND", ipv4: "192.168.1.20", isDefaultRoute: true)
            ],
            activeDevice: "en0",
            activeService: "Wi-Fi",
            defaultRoute: "192.168.1.1",
            wifiPowerOn: true
        )
        var eventKinds: [String] = []
        var resultCount = 0
        var finishedReport: DiagnosticReport?
        for await event in DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnoseStream() {
            switch event {
            case .progress(let stage, let elapsedMilliseconds):
                eventKinds.append("progress:\(stage)")
                XCTAssertGreaterThanOrEqual(elapsedMilliseconds, 0)
            case .snapshot:
                eventKinds.append("snapshot")
            case .result:
                eventKinds.append("result")
                resultCount += 1
            case .finished(let report):
                eventKinds.append("finished")
                finishedReport = report
            case .failed(let message):
                XCTFail("诊断流不应失败：\(message)")
            }
        }
        XCTAssertEqual(eventKinds.first, "snapshot")
        XCTAssertEqual(eventKinds.last, "finished")
        XCTAssertTrue(eventKinds.contains(where: { $0.hasPrefix("progress:") }))
        XCTAssertGreaterThan(resultCount, 1)
        XCTAssertEqual(finishedReport?.results.count, resultCount)
    }

    func testStreamReportKeepsUniqueStageActivities() async {
        let snapshot = NetworkSnapshot(
            interfaces: [NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "DHCP", dhcpState: "BOUND", ipv4: "192.168.0.2")],
            activeDevice: "en0",
            activeService: "Wi-Fi",
            defaultRoute: "192.168.1.1",
            wifiPowerOn: true
        )
        var finished: DiagnosticReport?
        for await event in DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnoseStream() {
            if case .finished(let report) = event { finished = report }
        }
        let activities = finished?.activities ?? []
        XCTAssertFalse(activities.isEmpty)
        // 每条活动 ID 必须唯一：重复 ID 会让 SwiftUI 的 ForEach 丢行或错乱。
        XCTAssertEqual(Set(activities.map(\.id)).count, activities.count)
        XCTAssertTrue(activities.contains { $0.stage == .completed && $0.durationMilliseconds != nil })
    }
}
