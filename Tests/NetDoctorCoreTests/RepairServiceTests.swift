import XCTest
@testable import NetDoctorCore

private final class RepairFixtureRunner: CommandRunning, @unchecked Sendable {
    private(set) var commands: [[String]] = []
    var outputs: [String: CommandOutput] = [:]

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> CommandOutput {
        commands.append([executable] + arguments)
        let key = ([executable] + arguments).joined(separator: " ")
        return outputs[key] ?? CommandOutput(stdout: "", stderr: "", exitCode: 0)
    }
}

final class RepairServiceTests: XCTestCase {
    private var temporaryRoot: URL!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NetDoctorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    func testSnapshotStoreWritesAndLoadsPlan() throws {
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            interfaces: [NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "DHCP", dhcpState: "BOUND", ipv4: "192.168.0.2")],
            activeDevice: "en0",
            activeService: "Wi-Fi"
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [RepairAction(id: "dns-flush", title: "刷新 DNS", reason: "测试", risk: .low)],
            summary: "测试计划"
        )
        try store.save(plan: plan)
        let loaded = try store.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.id, plan.id)
        XCTAssertEqual(loaded.first?.snapshot.activeService, "Wi-Fi")
    }

    func testLowRiskRepairExecutesAndRollsBack() async throws {
        let runner = RepairFixtureRunner()
        runner.outputs["/usr/sbin/networksetup -getwebproxy Wi-Fi"] = CommandOutput(
            stdout: "Enabled: Yes\nServer: 127.0.0.1\nPort: 7890\nAuthenticated Proxy Enabled: 0\n",
            stderr: "",
            exitCode: 0
        )
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            interfaces: [NetworkInterfaceInfo(device: "en0", service: "Wi-Fi", kind: "wifi", configMethod: "DHCP", dhcpState: "BOUND", ipv4: "192.168.0.2")],
            activeDevice: "en0",
            activeService: "Wi-Fi",
            proxies: [
                ProxyConfiguration(kind: .http, enabled: true, server: "127.0.0.1", port: 7890)
            ]
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(id: "dns-flush", title: "刷新 DNS", reason: "测试", risk: .low),
                RepairAction(id: "disable-dead-proxy", title: "关闭代理", reason: "测试", risk: .low, service: "Wi-Fi")
            ],
            summary: "测试计划"
        )
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["dns-flush", "disable-dead-proxy"])
        XCTAssertEqual(run.state, .completed)
        XCTAssertEqual(run.steps.count, 2)
        XCTAssertTrue(run.steps.allSatisfy(\.succeeded))
        XCTAssertTrue(runner.commands.contains(where: { $0.contains("-setwebproxystate") }))
        XCTAssertTrue(runner.commands.contains(where: { $0.contains("-setsecurewebproxystate") }))
        XCTAssertTrue(runner.commands.contains(where: { $0.contains("-setsocksfirewallproxystate") }))

        let rolled = await service.rollback(run: run)
        XCTAssertEqual(rolled.state, .rolledBack)
        // 回滚只重新打开 state，不重写代理参数（重写会丢凭据，且参数数量不对会直接报错）。
        XCTAssertTrue(runner.commands.contains(where: { $0.contains("-setwebproxystate") && $0.last == "on" }))
        XCTAssertFalse(runner.commands.contains(where: { $0.contains("-setwebproxy") && !$0.contains("-setwebproxystate") }))
        XCTAssertTrue(runner.commands.contains(where: { $0.contains("-getwebproxy") }))
    }

    func testFailedSnapshotPreventsRepairExecution() async throws {
        let file = temporaryRoot.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: file)
        let store = SnapshotStore(root: file)
        let plan = RepairPlan(
            snapshot: NetworkSnapshot(activeService: "Wi-Fi"),
            actions: [RepairAction(id: "dns-flush", title: "刷新 DNS", reason: "测试", risk: .low)],
            summary: "测试计划"
        )
        let runner = RepairFixtureRunner()
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["dns-flush"])
        XCTAssertEqual(run.state, .failed)
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testDNSSwitchAndRollbackUseStructuredServers() async throws {
        let runner = RepairFixtureRunner()
        runner.outputs["/usr/sbin/networksetup -getdnsservers Wi-Fi"] = CommandOutput(
            stdout: "119.29.29.29\n182.254.116.116\n",
            stderr: "",
            exitCode: 0
        )
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["192.168.0.1"], isAutomatic: true)
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(
                    id: "dns-set",
                    title: "切换到腾讯",
                    reason: "测试",
                    risk: .low,
                    service: "Wi-Fi",
                    isSelectedByDefault: true,
                    dnsServers: ["119.29.29.29", "182.254.116.116"]
                )
            ],
            summary: "测试 DNS"
        )
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["dns-set"])
        XCTAssertEqual(run.state, .completed)
        XCTAssertTrue(
            runner.commands.contains {
                $0.contains("-setdnsservers")
                    && $0.contains("119.29.29.29")
                    && $0.contains("182.254.116.116")
            }
        )
        let rolled = await service.rollback(run: run)
        XCTAssertEqual(rolled.state, .rolledBack)
        XCTAssertTrue(runner.commands.contains { $0.contains("-setdnsservers") && $0.contains("Empty") })
    }

    func testLatestDNSRunPersistsAcrossStoreInstances() async throws {
        let runner = RepairFixtureRunner()
        runner.outputs["/usr/sbin/networksetup -getdnsservers Wi-Fi"] = CommandOutput(
            stdout: "119.29.29.29\n",
            stderr: "",
            exitCode: 0
        )
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["192.168.0.1"], isAutomatic: true)
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(
                    id: "dns-set",
                    title: "切换到腾讯",
                    reason: "测试",
                    risk: .low,
                    service: "Wi-Fi",
                    isSelectedByDefault: true,
                    dnsServers: ["119.29.29.29"]
                )
            ],
            summary: "测试 DNS"
        )
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["dns-set"])
        XCTAssertEqual(run.state, .completed)
        try store.saveLatestDNSRun(run)

        let reloaded = SnapshotStore(root: temporaryRoot)
        XCTAssertEqual(try reloaded.latestDNSRun()?.id, run.id)
        XCTAssertEqual(try reloaded.latestDNSRun()?.plan.snapshot.dns.servers, ["192.168.0.1"])
    }

    func testDNSRestorePlanUsesPreviousServers() {
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["119.29.29.29"], isAutomatic: false)
        )
        let previous = DNSConfiguration(
            service: "Wi-Fi",
            servers: ["192.168.0.1"],
            isAutomatic: true
        )
        let plan = DiagnosticEngine().buildDNSRestorePlan(snapshot: snapshot, previous: previous)
        XCTAssertEqual(plan?.actions.first?.id, "dns-auto")
        XCTAssertEqual(plan?.actions.first?.dnsServers, [])
        XCTAssertEqual(plan?.summary, "恢复切换前的自动 DNS")
    }

    func testDNSRestorePlanPreservesPreviousManualServers() {
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["8.8.8.8"], isAutomatic: false)
        )
        let previous = DNSConfiguration(
            service: "Wi-Fi",
            servers: ["119.29.29.29", "182.254.116.116"],
            isAutomatic: false
        )
        let plan = DiagnosticEngine().buildDNSRestorePlan(snapshot: snapshot, previous: previous)
        XCTAssertEqual(plan?.actions.first?.id, "dns-set")
        XCTAssertEqual(plan?.actions.first?.dnsServers, ["119.29.29.29", "182.254.116.116"])
    }

    func testDNSSwitchRequiresReadbackToMatchTarget() async throws {
        let runner = RepairFixtureRunner()
        runner.outputs["/usr/sbin/networksetup -getdnsservers Wi-Fi"] = CommandOutput(
            stdout: "192.168.0.1\n",
            stderr: "",
            exitCode: 0
        )
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            dns: DNSConfiguration(service: "Wi-Fi", servers: ["192.168.0.1"], isAutomatic: true)
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(
                    id: "dns-set",
                    title: "切换到 114 DNS",
                    reason: "测试",
                    risk: .low,
                    service: "Wi-Fi",
                    isSelectedByDefault: true,
                    dnsServers: ["114.114.114.114", "114.114.115.115"]
                )
            ],
            summary: "测试 DNS"
        )
        let run = await RepairService(runner: runner, store: store)
            .execute(plan: plan, selectedActionIDs: ["dns-set"])
        XCTAssertEqual(run.state, .failed)
        XCTAssertFalse(run.steps.first?.succeeded ?? true)
        XCTAssertTrue(run.steps.first?.output.contains("切换后实际 DNS") == true)
    }

    func testProxyRollbackFailsWhenReadbackStillDisabled() async throws {
        let runner = RepairFixtureRunner()
        // 回滚后读回仍是关闭状态：必须报失败，不能假装恢复成功。
        runner.outputs["/usr/sbin/networksetup -getwebproxy Wi-Fi"] = CommandOutput(
            stdout: "Enabled: No\nServer: 127.0.0.1\nPort: 7890\nAuthenticated Proxy Enabled: 0\n",
            stderr: "",
            exitCode: 0
        )
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            activeDevice: "en0",
            activeService: "Wi-Fi",
            proxies: [ProxyConfiguration(kind: .http, enabled: true, server: "127.0.0.1", port: 7890)]
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [RepairAction(id: "disable-dead-proxy", title: "关闭代理", reason: "测试", risk: .low, service: "Wi-Fi")],
            summary: "测试"
        )
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["disable-dead-proxy"])
        let rolled = await service.rollback(run: run)
        XCTAssertNotEqual(rolled.state, .rolledBack)
        XCTAssertTrue(rolled.rollbackSteps.contains { !$0.succeeded })
    }

    func testProxyRollbackWithoutEnabledProxiesIsNoOp() async throws {
        let runner = RepairFixtureRunner()
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(activeDevice: "en0", activeService: "Wi-Fi")
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [RepairAction(id: "disable-dead-proxy", title: "关闭代理", reason: "测试", risk: .low, service: "Wi-Fi")],
            summary: "测试"
        )
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["disable-dead-proxy"])
        let rolled = await service.rollback(run: run)
        XCTAssertEqual(rolled.state, .rolledBack)
        XCTAssertTrue(rolled.rollbackSteps.allSatisfy(\.succeeded))
    }

    func testClearingLatestDNSRunRemovesRestoreEntry() throws {
        let store = SnapshotStore(root: temporaryRoot)
        let run = RepairRun(
            plan: RepairPlan(snapshot: NetworkSnapshot(activeService: "Wi-Fi"), actions: [], summary: "测试"),
            state: .completed
        )
        try store.saveLatestDNSRun(run)
        XCTAssertNotNil(try store.latestDNSRun())
        try store.clearLatestDNSRun()
        XCTAssertNil(try store.latestDNSRun())
    }

    func testDHCPRenewUsesPhysicalInterfaceWhenVPNOwnsDefaultRoute() async throws {
        let runner = RepairFixtureRunner()
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(
                    device: "en0",
                    service: "Wi-Fi",
                    kind: "wifi",
                    configMethod: "DHCP",
                    dhcpState: "INIT"
                )
            ],
            activeDevice: "utun6",
            activeService: "Wi-Fi",
            tunnelRoutes: TunnelRouteInfo(interfaces: ["utun6"], hasDefaultRoute: true)
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(
                    id: "dhcp-renew",
                    title: "续租 DHCP",
                    reason: "测试",
                    risk: .low,
                    service: "Wi-Fi"
                )
            ],
            summary: "续租 DHCP"
        )
        let run = await RepairService(runner: runner, store: store)
            .execute(plan: plan, selectedActionIDs: ["dhcp-renew"])
        XCTAssertEqual(run.state, .completed)
        XCTAssertTrue(runner.commands.contains(["/usr/sbin/ipconfig", "renew", "en0"]))
        XCTAssertFalse(runner.commands.contains(where: { $0.contains("utun6") }))
    }

    func testDHCPRenewWithoutPhysicalInterfaceIsSkipped() async throws {
        let runner = RepairFixtureRunner()
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            activeDevice: "utun6",
            activeService: "Wi-Fi",
            tunnelRoutes: TunnelRouteInfo(interfaces: ["utun6"], hasDefaultRoute: true)
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(
                    id: "dhcp-renew",
                    title: "续租 DHCP",
                    reason: "测试",
                    risk: .low,
                    service: "Wi-Fi"
                )
            ],
            summary: "续租 DHCP"
        )
        let run = await RepairService(runner: runner, store: store)
            .execute(plan: plan, selectedActionIDs: ["dhcp-renew"])
        XCTAssertEqual(run.state, .failed)
        XCTAssertTrue(runner.commands.isEmpty)
        XCTAssertTrue(run.steps.first?.skippedReason?.contains("物理网络接口") == true)
    }

    func testRollbackOfFailedRunDoesNotClaimRolledBack() async throws {
        let runner = RepairFixtureRunner()
        runner.outputs["/usr/sbin/ipconfig renew en0"] = CommandOutput(
            stdout: "",
            stderr: "renew failed",
            exitCode: 1
        )
        let store = SnapshotStore(root: temporaryRoot)
        let snapshot = NetworkSnapshot(
            interfaces: [
                NetworkInterfaceInfo(
                    device: "en0",
                    service: "Wi-Fi",
                    kind: "wifi",
                    configMethod: "DHCP",
                    dhcpState: "INIT"
                )
            ],
            activeDevice: "en0",
            activeService: "Wi-Fi"
        )
        let plan = RepairPlan(
            snapshot: snapshot,
            actions: [
                RepairAction(
                    id: "dhcp-renew",
                    title: "续租 DHCP",
                    reason: "测试",
                    risk: .low,
                    service: "Wi-Fi"
                )
            ],
            summary: "续租 DHCP"
        )
        let service = RepairService(runner: runner, store: store)
        let run = await service.execute(plan: plan, selectedActionIDs: ["dhcp-renew"])
        XCTAssertEqual(run.state, .failed)
        let rolled = await service.rollback(run: run)
        XCTAssertEqual(rolled.state, .failed)
        XCTAssertTrue(rolled.rollbackSteps.first?.output.contains("无需回滚") == true)
    }
}
