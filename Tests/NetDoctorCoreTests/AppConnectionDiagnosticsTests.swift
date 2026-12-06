import XCTest
@testable import NetDoctorCore

private final class AppDiagnosticFixtureRunner: CommandRunning, @unchecked Sendable {
    var outputs: [String: CommandOutput] = [:]

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> CommandOutput {
        let key = ([executable] + arguments).joined(separator: " ")
        return outputs[key] ?? CommandOutput(stdout: "", stderr: "", exitCode: 0)
    }
}

final class AppConnectionDiagnosticsTests: XCTestCase {
    func testURLNormalizationAddsHTTPSAndRejectsInvalidInput() throws {
        XCTAssertEqual(
            try AppTargetURL.normalized("example.com", kind: .customDomain),
            "https://example.com"
        )
        XCTAssertThrowsError(try AppTargetURL.normalized("not a url", kind: .customDomain))
        XCTAssertEqual(
            try AppTargetURL.normalized("", kind: .git),
            "https://github.com"
        )
    }

    func testApplicationProxyTakesPriorityForGit() {
        let snapshot = NetworkSnapshot(
            proxies: [
                ProxyConfiguration(kind: .https, enabled: true, server: "127.0.0.1", port: 7890)
            ]
        )
        let route = AppProxyRouteResolver.resolve(
            kind: .git,
            snapshot: snapshot,
            environment: ["HTTPS_PROXY": "http://127.0.0.1:7891"]
        )
        XCTAssertEqual(route.source, "应用代理环境变量")
        XCTAssertEqual(route.proxy?.port, 7891)
        XCTAssertEqual(route.environment.first?.value, "http://127.0.0.1:7891")
    }

    func testBrowserUsesSystemProxyInsteadOfShellEnvironment() {
        let snapshot = NetworkSnapshot(
            proxies: [
                ProxyConfiguration(kind: .https, enabled: true, server: "127.0.0.1", port: 7890)
            ]
        )
        let route = AppProxyRouteResolver.resolve(
            kind: .browser,
            snapshot: snapshot,
            environment: ["HTTPS_PROXY": "http://127.0.0.1:7891"]
        )
        XCTAssertEqual(route.source, "系统代理")
        XCTAssertEqual(route.proxy?.port, 7890)
    }

    func testProxyEnvironmentCredentialsAreRedacted() {
        let snapshot = NetworkSnapshot()
        let route = AppProxyRouteResolver.resolve(
            kind: .docker,
            snapshot: snapshot,
            environment: ["HTTPS_PROXY": "http://user:secret@127.0.0.1:7890"]
        )
        XCTAssertFalse(route.environment.first?.value.contains("secret") ?? true)
    }

    func testDNSLeakFlagsPrivateResolver() async {
        let service = ProxyNodeDiagnosticService(runner: AppDiagnosticFixtureRunner())
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            dns: DNSConfiguration(servers: ["192.168.1.1"]),
            vpnServices: [VPNServiceInfo(name: "Test VPN", connected: true)]
        )
        let diagnosis = await service.diagnose(snapshot: snapshot)
        XCTAssertTrue(diagnosis.dnsLeak.possibleLeak, "\(diagnosis.dnsLeak.detail) VPN=\(diagnosis.vpnSummary)")
        XCTAssertEqual(diagnosis.vpnSummary, "Test VPN")
        XCTAssertEqual(diagnosis.dnsLeak.resolverAddresses, ["192.168.1.1"])
    }

    func testNoPrivateDNSIsNotReportedAsLeak() async {
        let service = ProxyNodeDiagnosticService(runner: AppDiagnosticFixtureRunner())
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            dns: DNSConfiguration(servers: ["1.1.1.1"])
        )
        let diagnosis = await service.diagnose(snapshot: snapshot)
        XCTAssertFalse(diagnosis.dnsLeak.possibleLeak)
    }

    func testProxyNodeReportsListeningPortsWithoutClaimingTrafficWorks() async {
        let runner = AppDiagnosticFixtureRunner()
        let service = ProxyNodeDiagnosticService(runner: runner)
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            dns: DNSConfiguration(servers: ["1.1.1.1"])
        )
        let diagnosis = await service.diagnose(snapshot: snapshot)
        XCTAssertFalse(diagnosis.verdict.contains("代理可用"))
        XCTAssertNotNil(diagnosis.proxiedExitInfo.error)
    }

    func testShadowrocketRunningWithoutConnectedServiceIsExplicit() async {
        let runner = AppDiagnosticFixtureRunner()
        runner.outputs["/bin/ps -ax -o pid=,comm="] = CommandOutput(
            stdout: "1234 /Applications/Shadowrocket.app/Contents/MacOS/Shadowrocket\n",
            stderr: "",
            exitCode: 0
        )
        let service = ProxyNodeDiagnosticService(runner: runner)
        let snapshot = NetworkSnapshot(
            vpnServices: [
                VPNServiceInfo(
                    name: "Shadowrocket",
                    identifier: "com.liguangming.Shadowrocket",
                    connected: false
                )
            ]
        )
        let diagnosis = await service.diagnose(snapshot: snapshot)
        XCTAssertTrue(diagnosis.shadowrocketRunning)
        XCTAssertFalse(diagnosis.shadowrocketVPNConnected)
        XCTAssertEqual(diagnosis.shadowrocketStatus, "运行中，但 VPN 服务未连接")
    }

    func testVPNParserDoesNotTreatConnectingOrDisconnectingAsConnected() {
        let services = NetworkParsing.vpnServices("""
        * (Connecting) AAA VPN (com.example.connecting) "Connecting VPN" [VPN:com.example.connecting]
        * (Disconnecting) BBB VPN (com.example.disconnecting) "Disconnecting VPN" [VPN:com.example.disconnecting]
        * (Connected) CCC VPN (com.example.connected) "Connected VPN" [VPN:com.example.connected]
        """)
        XCTAssertEqual(services.map(\.connected), [false, false, true])
    }

    func testSplitTunnelRoutesAreRecognizedWithoutDefaultUTunnel() {
        let routes = NetworkParsing.tunnelRoutes("""
        default 192.168.1.1 UGScg en0
        0/1 198.18.0.1 UGSc utun4
        128.0/1 198.18.0.1 UGSc utun4
        10.0.0.0/8 100.100.100.100 UGSc utun2
        """)
        XCTAssertTrue(routes.hasActiveTunnel)
        XCTAssertTrue(routes.hasSplitDefaultRoute)
        XCTAssertTrue(routes.hasPolicyRoutes)
        XCTAssertEqual(routes.interfaces, ["utun2", "utun4"])
    }

    func testSystemIPv6UTunnelAloneDoesNotProveVPNConnection() {
        let routes = NetworkParsing.tunnelRoutes("""
        Routing tables

        Internet:
        Destination Gateway Flags Netif
        default 192.168.1.1 UGScg en0

        Internet6:
        Destination Gateway Flags Netif
        default fe80::%utun0 UGcIg utun0
        default fe80::%utun1 UGcIg utun1
        fe80::%utun0/64 fe80::1 UcI utun0
        ff00::/8 fe80::1 UmCI utun0
        """)
        XCTAssertFalse(routes.hasActiveTunnel)
        XCTAssertTrue(routes.hasIPv6DefaultRoute)
        XCTAssertTrue(routes.summary.contains("不能证明 VPN 已连接"))
    }

    func testRunningPacketTunnelIdentifiesActiveShadowrocketWithoutLegacyService() async {
        let runner = AppDiagnosticFixtureRunner()
        runner.outputs["/bin/ps -ax -o pid=,comm="] = CommandOutput(
            stdout: """
            1234 /Applications/Shadowrocket.app/Contents/MacOS/Shadowrocket
            1235 /Applications/Shadowrocket.app/Contents/PlugIns/MacPacketTunnel.appex/Contents/MacOS/MacPacketTunnel
            """,
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/usr/bin/curl -sS -m 8 --connect-timeout 4 --noproxy * https://ipinfo.io/json"] = CommandOutput(
            stdout: #"{"ip":"198.51.100.8","country":"US","org":"Example"}"#,
            stderr: "",
            exitCode: 0
        )
        let diagnosis = await ProxyNodeDiagnosticService(runner: runner).diagnose(snapshot: NetworkSnapshot())
        XCTAssertTrue(diagnosis.shadowrocketRunning)
        XCTAssertTrue(diagnosis.shadowrocketVPNConnected)
        XCTAssertEqual(diagnosis.shadowrocketStatus, "VPN 隧道已连接")
    }

    func testInstalledVPNClientsAreDiscoveredFromRealProcessPaths() async {
        let runner = AppDiagnosticFixtureRunner()
        runner.outputs["/bin/ps -ax -o pid=,comm="] = CommandOutput(
            stdout: """
            1234 /Applications/Shadowrocket.app/Contents/MacOS/Shadowrocket
            1235 /Applications/Shadowrocket.app/Contents/PlugIns/MacPacketTunnel.appex/Contents/MacOS/MacPacketTunnel
            2345 /Applications/Surge.app/Contents/MacOS/Surge
            3456 /Applications/Neko Route.app/Contents/MacOS/sing-box
            """,
            stderr: "",
            exitCode: 0
        )
        let clients = await ProxyNodeDiagnosticService(runner: runner).detectClients(
            snapshot: NetworkSnapshot()
        )
        let byName = Dictionary(uniqueKeysWithValues: clients.map { ($0.name, $0) })
        XCTAssertEqual(byName["Shadowrocket"]?.running, true)
        XCTAssertEqual(byName["Surge"]?.running, true)
        XCTAssertEqual(byName["Neko Route"]?.running, true)
        XCTAssertEqual(byName["Tailscale"]?.running, false)
        XCTAssertEqual(byName["Neko Route"]?.tunnelRunning, true)
    }

    func testPrivateDNSDoesNotAutomaticallyMeanLeakWhenVPNIsDisconnected() {
        let check = ProxyNodeDiagnosticService.evaluateDNSLeak(
            snapshot: NetworkSnapshot(dns: DNSConfiguration(servers: ["192.168.1.1"])),
            anyVPNConnected: false,
            hasWorkingLocalProxy: false
        )
        XCTAssertFalse(check.possibleLeak)
        XCTAssertTrue(check.detail.contains("未连接"))
    }

    func testPACIsNotMisreportedAsDirectRoute() {
        let snapshot = NetworkSnapshot(
            proxies: [ProxyConfiguration(kind: .pac, enabled: true, pacURL: "http://127.0.0.1/proxy.pac")]
        )
        let route = AppProxyRouteResolver.resolve(kind: .browser, snapshot: snapshot)
        XCTAssertEqual(route.source, "系统 PAC")
        XCTAssertNil(route.proxy)
    }

    func testUnknownConnectedSystemVPNContributesToSummaryAndDNSCheck() async {
        let snapshot = NetworkSnapshot(
            dns: DNSConfiguration(servers: ["192.168.1.1"]),
            vpnServices: [VPNServiceInfo(name: "Corporate VPN", connected: true)]
        )
        let diagnosis = await ProxyNodeDiagnosticService(runner: AppDiagnosticFixtureRunner()).diagnose(snapshot: snapshot)
        XCTAssertEqual(diagnosis.vpnSummary, "Corporate VPN")
        XCTAssertTrue(diagnosis.dnsLeak.possibleLeak)
    }

    func testTunnelCoreWithoutMainClientDoesNotProveVPNConnection() {
        let clients = VPNClientStatusBuilder.detect(
            processList: "999 /opt/homebrew/bin/sing-box",
            services: [],
            installedApplications: ["Neko Route"]
        )
        let client = clients.first { $0.name == "Neko Route" }
        XCTAssertEqual(client?.running, false)
        XCTAssertEqual(client?.tunnelRunning, false)
        XCTAssertEqual(client?.vpnConnected, false)
    }

    func testProxyDiagnosisAndPortsExposeDurations() async {
        let runner = AppDiagnosticFixtureRunner()
        let diagnosis = await ProxyNodeDiagnosticService(runner: runner).diagnose(snapshot: NetworkSnapshot())
        XCTAssertNotNil(diagnosis.durationMilliseconds)
        XCTAssertEqual(diagnosis.portChecks.count, 10)
        XCTAssertTrue(diagnosis.portChecks.allSatisfy { $0.durationMilliseconds != nil })
        XCTAssertNotNil(diagnosis.stageDurations["代理端口"])
        XCTAssertNotNil(diagnosis.stageDurations["VPN 客户端"])
        XCTAssertNotNil(diagnosis.stageDurations["境外连通"])
    }

    func testApplicationStreamEmitsRouteAndProbeStagesBeforeResult() async {
        let service = AppConnectionDiagnosticService(runner: AppDiagnosticFixtureRunner())
        var stages: [String] = []
        var activityIDs: [String] = []
        var result: AppConnectionDiagnosis?
        for await event in service.diagnoseStream(kind: .browser, rawTarget: "example.com", snapshot: NetworkSnapshot()) {
            switch event {
            case .activity(let activity):
                stages.append(activity.title)
                activityIDs.append(activity.id)
            case .finished(let diagnosis): result = diagnosis
            case .failed(let message): XCTFail("应用诊断流不应失败：\(message)")
            }
        }
        XCTAssertEqual(stages.first, "代理路径解析")
        XCTAssertTrue(stages.contains("应用代理路径"))
        XCTAssertTrue(stages.contains("直连路径"))
        XCTAssertEqual(result?.targetURL, "https://example.com")
        XCTAssertEqual(Set(activityIDs).count, activityIDs.count)
    }
}
