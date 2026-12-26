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

    func testVPNTunnelDefaultRouteStillDiagnosesPhysicalInterface() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(
                    device: "en0",
                    service: "Wi-Fi",
                    kind: "wifi",
                    configMethod: "DHCP",
                    dhcpState: "BOUND",
                    ipv4: "192.168.1.27",
                    subnetMask: "255.255.255.0",
                    router: "192.168.1.1"
                )
            ],
            activeDevice: "utun6",
            activeService: "Wi-Fi",
            defaultRoute: "192.168.1.1",
            vpnServices: [VPNServiceInfo(name: "Shadowrocket", identifier: "com.liguangming.Shadowrocket", connected: true)],
            tunnelRoutes: TunnelRouteInfo(interfaces: ["utun6"], hasDefaultRoute: true),
            wifiPowerOn: true
        )
        let report = await DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnose()
        XCTAssertEqual(report.results.first(where: { $0.id == "link" })?.code, "link-ok")
        XCTAssertEqual(report.results.first(where: { $0.id == "ip" })?.code, "ipv4-address-present")
        XCTAssertEqual(report.results.first(where: { $0.id == "dhcp" })?.code, "dhcp-bound")
        XCTAssertEqual(report.results.first(where: { $0.id == "vpn" })?.code, "vpn-active-tunnel")
        XCTAssertFalse(report.repairPlan?.actions.contains(where: { $0.id == "dhcp-renew" }) ?? false)
    }

    func testPhysicalDHCPNoLeasePlansRenewOnPhysicalDeviceNotTunnel() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(
                    device: "en0",
                    service: "Wi-Fi",
                    kind: "wifi",
                    configMethod: "DHCP",
                    dhcpState: "INIT",
                    ipv4: nil,
                    router: "192.168.1.1"
                )
            ],
            activeDevice: "utun6",
            activeService: "Wi-Fi",
            vpnServices: [VPNServiceInfo(name: "Shadowrocket", connected: true)],
            tunnelRoutes: TunnelRouteInfo(interfaces: ["utun6"], hasDefaultRoute: true),
            wifiPowerOn: true
        )
        let report = await DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnose()
        XCTAssertEqual(report.results.first(where: { $0.id == "dhcp" })?.code, "dhcp-no-lease")
        let action = report.repairPlan?.actions.first(where: { $0.id == "dhcp-renew" })
        XCTAssertEqual(action?.commandPreview, ["ipconfig renew en0"])
        XCTAssertFalse(action?.commandPreview.contains(where: { $0.contains("utun") }) ?? true)
    }

    func testCollectorSelectsPhysicalDefaultRouteWhenVPNOwnsRouteGetDefault() {
        let routes = """
        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            link#21            UCSg                utun6
        default            192.168.1.1        UGScIg                en0
        """
        let interfaces = [
            NetworkInterfaceInfo(device: "en7", service: "AX88179A", kind: "wired"),
            NetworkInterfaceInfo(
                device: "en0",
                service: "Wi-Fi",
                kind: "wifi",
                configMethod: "DHCP",
                dhcpState: "BOUND",
                ipv4: "192.168.1.27",
                router: "192.168.1.1"
            )
        ]
        let selected = SystemNetworkCollector.selectActiveInterface(
            routeInterface: "utun6",
            netstatIPv4Routes: routes,
            interfaces: interfaces
        )
        XCTAssertEqual(selected?.device, "en0")
        XCTAssertEqual(selected?.service, "Wi-Fi")
    }

    func testEthernetActiveWithWiFiPoweredOffIsNotReportedAsWiFiDisabled() async {
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(
                    device: "en7",
                    service: "AX88179A",
                    kind: "wired",
                    configMethod: "DHCP",
                    dhcpState: "BOUND",
                    ipv4: "10.88.123.62",
                    subnetMask: "255.255.255.0",
                    router: "10.88.123.254"
                )
            ],
            activeDevice: "en7",
            activeService: "AX88179A",
            defaultRoute: "10.88.123.254",
            wifiPowerOn: false
        )
        let report = await DiagnosticEngine(collector: FixtureCollector(snapshot: snapshot)).diagnose()
        XCTAssertEqual(report.results.first(where: { $0.id == "link" })?.code, "link-ok")
    }
}
