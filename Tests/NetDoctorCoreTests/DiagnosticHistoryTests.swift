import XCTest
@testable import NetDoctorCore

private final class ExportFixtureRunner: CommandRunning, @unchecked Sendable {
    private(set) var calls: [[String]] = []

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> CommandOutput {
        calls.append([executable] + arguments)
        if executable == "/usr/bin/ditto" {
            if let source = arguments.first(where: { $0.hasSuffix(".app") == false && !$0.hasPrefix("-") }),
               let archive = arguments.last,
               FileManager.default.fileExists(atPath: source) {
                try? Data("zip-placeholder".utf8).write(to: URL(fileURLWithPath: archive))
            }
            return CommandOutput(stdout: "", stderr: "", exitCode: 0)
        }
        return CommandOutput(stdout: "", stderr: "", exitCode: 0)
    }
}

final class DiagnosticHistoryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NetDoctorHistory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSaveAndLoadHistory() throws {
        let store = DiagnosticHistoryStore(root: root)
        let report = makeReport(service: "Wi-Fi", dns: ["114.114.114.114"], finishedAt: Date())
        let entry = try store.save(report)
        let loaded = try store.entries()
        XCTAssertEqual(loaded.first?.id, entry.id)
        XCTAssertEqual(try store.report(for: entry).snapshot.dns.servers, ["114.114.114.114"])
    }

    func testConfigurationDifferences() throws {
        let store = DiagnosticHistoryStore(root: root)
        let older = makeReport(service: "Wi-Fi", dns: ["114.114.114.114"], finishedAt: Date(timeIntervalSince1970: 1))
        let newer = makeReport(service: "Ethernet", dns: ["223.5.5.5", "223.6.6.6"], finishedAt: Date(timeIntervalSince1970: 2))
        let differences = store.differences(from: older, to: newer)
        XCTAssertTrue(differences.contains { $0.title == "DNS" && $0.after.contains("223.5.5.5") })
        XCTAssertTrue(differences.contains { $0.title == "活动服务" })
    }

    func testTrendBuildsFixed24HourWindow() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let hourStart = Calendar.current.dateInterval(of: .hour, for: now)!.start
        let entries = [
            historyEntry(finishedAt: hourStart.addingTimeInterval(60), errors: 0, warnings: 0),
            historyEntry(finishedAt: hourStart.addingTimeInterval(120), errors: 1, warnings: 0),
            historyEntry(finishedAt: hourStart.addingTimeInterval(-2 * 3600), errors: 0, warnings: 2),
            historyEntry(finishedAt: hourStart.addingTimeInterval(-30 * 3600), errors: 0, warnings: 0)
        ]
        let trend = HistoryTrendBuilder.build(entries: entries, now: now, hours: 24)
        XCTAssertEqual(trend.points.count, 24)
        XCTAssertEqual(trend.totalChecks, 3)
        XCTAssertEqual(trend.unhealthyChecks, 1)
        XCTAssertEqual(trend.degradedChecks, 1)
        XCTAssertEqual(trend.healthyChecks, 1)
        XCTAssertEqual(trend.points.last?.health, .unhealthy)
    }

    func testTrendBuildsSevenDayWindow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let dayStart = Calendar.current.dateInterval(of: .day, for: now)!.start
        let entries = [
            historyEntry(finishedAt: dayStart.addingTimeInterval(60), errors: 0, warnings: 0),
            historyEntry(finishedAt: dayStart.addingTimeInterval(-24 * 3600), errors: 1, warnings: 0),
            historyEntry(finishedAt: dayStart.addingTimeInterval(-8 * 24 * 3600), errors: 0, warnings: 1)
        ]
        let trend = HistoryTrendBuilder.build(entries: entries, range: .week, now: now)
        XCTAssertEqual(trend.points.count, 7)
        XCTAssertEqual(trend.totalChecks, 2)
        XCTAssertEqual(trend.healthyChecks, 1)
        XCTAssertEqual(trend.unhealthyChecks, 1)
    }

    func testHistoryChangeSummaryUsesAdjacentEntries() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var older = historyEntry(finishedAt: now.addingTimeInterval(-60), errors: 0, warnings: 0)
        older.dnsServers = ["1.1.1.1"]
        older.wifiSSID = "Old"
        var newer = historyEntry(finishedAt: now, errors: 1, warnings: 0)
        newer.dnsServers = ["8.8.8.8"]
        newer.wifiSSID = "New"
        let changes = HistoryChangeBuilder.build(entries: [newer, older])
        XCTAssertTrue(changes.contains { $0.title == "DNS" && $0.after == "8.8.8.8" })
        XCTAssertTrue(changes.contains { $0.title == "Wi‑Fi 名称" && $0.after == "New" })
        XCTAssertTrue(changes.contains { $0.title == "健康状态" && $0.after == "异常" })
    }

    func testHistoryChangeSummarySkipsInvalidSSIDNoise() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var older = historyEntry(finishedAt: now.addingTimeInterval(-60), errors: 0, warnings: 0)
        older.wifiSSID = "https://example.com"
        var newer = historyEntry(finishedAt: now, errors: 0, warnings: 0)
        newer.wifiSSID = "Light-5G"
        let changes = HistoryChangeBuilder.build(entries: [newer, older])
        XCTAssertFalse(changes.contains { $0.title == "Wi‑Fi 名称" })
    }

    func testTrendCSVIncludesHeaderAndBOM() {
        let trend = HistoryTrendBuilder.build(entries: [], range: .day)
        let csv = HistoryTrendCSVExporter.makeCSV(trend: trend)
        XCTAssertTrue(csv.hasPrefix("\u{FEFF}bucket_start,health,check_count,error_count,warning_count"))
        XCTAssertEqual(csv.components(separatedBy: "\n").count, 26)
    }

    func testRetentionPoliciesKeepExpectedRecords() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = (0..<120).map {
            historyEntry(
                finishedAt: now.addingTimeInterval(-Double($0 * 7 * 24 * 3600)),
                errors: 0,
                warnings: 0
            )
        }
        XCTAssertEqual(HistoryRetentionPolicy.last10.keptEntries(entries, now: now).count, 10)
        XCTAssertEqual(HistoryRetentionPolicy.last30.keptEntries(entries, now: now).count, 30)
        XCTAssertEqual(HistoryRetentionPolicy.last100.keptEntries(entries, now: now).count, 100)
        XCTAssertEqual(HistoryRetentionPolicy.last365Days.keptEntries(entries, now: now).count, 53)
        XCTAssertEqual(HistoryRetentionPolicy.unlimited.keptEntries(entries, now: now).count, 120)
    }

    func testDefaultRetentionIsLast10() {
        XCTAssertEqual(DiagnosticHistorySettings().retention, .last10)
    }

    func testSaveAutomaticallyPrunesBeyondRetentionLimit() throws {
        let store = DiagnosticHistoryStore(root: root)
        let now = Date()
        var saved: [DiagnosticHistoryEntry] = []
        for index in 0..<15 {
            let report = makeReport(
                service: "Wi-Fi",
                dns: ["1.1.1.1"],
                finishedAt: now.addingTimeInterval(Double(index))
            )
            saved.append(try store.save(report, retention: .last10, useTrash: false))
        }
        let entries = try store.entries()
        XCTAssertEqual(entries.count, 10)
        XCTAssertEqual(entries.first?.id, saved.last?.id)
        for entry in saved.prefix(5) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.reportFile).path))
        }
        for entry in saved.suffix(10) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.reportFile).path))
        }
    }

    func testCleanupPreviewAndApplyRetention() throws {
        let store = DiagnosticHistoryStore(root: root)
        let now = Date()
        for index in 0..<5 {
            let report = makeReport(
                service: "Wi-Fi",
                dns: ["1.1.1.1"],
                finishedAt: now.addingTimeInterval(Double(index) * 60)
            )
            _ = try store.save(report)
        }
        let preview = try store.previewCleanup(retention: .last30, now: now.addingTimeInterval(3600))
        XCTAssertEqual(preview.entryCount, 0)
        let result = try store.applyRetention(
            retention: .last30,
            now: now.addingTimeInterval(3600),
            useTrash: false
        )
        XCTAssertEqual(result.entryCount, 0)
        XCTAssertEqual(try store.entries().count, 5)
    }

    func testDeleteSelectedEntriesKeepsUnselectedReportsAndReturnsSize() throws {
        let store = DiagnosticHistoryStore(root: root)
        var saved: [DiagnosticHistoryEntry] = []
        for index in 0..<5 {
            saved.append(try store.save(makeReport(
                service: "Wi-Fi",
                dns: ["1.1.1.1"],
                finishedAt: Date().addingTimeInterval(Double(index))
            )))
        }
        let removedIDs = Set([saved[0].id, saved[2].id, saved[4].id])
        let result = try store.deleteEntries(ids: removedIDs, useTrash: false)
        XCTAssertEqual(result.entryCount, 3)
        XCTAssertEqual(result.fileCount, 3)
        XCTAssertGreaterThan(result.byteCount, 0)
        XCTAssertEqual(Set(try store.entries().map(\.id)), Set([saved[1].id, saved[3].id]))
        for entry in saved {
            let exists = FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.reportFile).path)
            XCTAssertEqual(exists, !removedIDs.contains(entry.id))
        }
    }

    func testDeleteSelectedIgnoresUnknownIDsAndDoesNotDeleteUnrelatedFiles() throws {
        let store = DiagnosticHistoryStore(root: root)
        let entry = try store.save(makeReport(service: "Wi-Fi", dns: ["1.1.1.1"], finishedAt: Date()))
        let result = try store.deleteEntries(ids: [entry.id, UUID()], useTrash: false)
        XCTAssertEqual(result.entryCount, 1)
        XCTAssertEqual(result.fileCount, 1)
        XCTAssertTrue(try store.entries().isEmpty)
    }

    func testExportRedactsSensitiveData() async throws {
        let runner = ExportFixtureRunner()
        let service = DiagnosticExportService(runner: runner)
        var report = makeReport(service: "Wi-Fi", dns: ["114.114.114.114"], finishedAt: Date())
        report.snapshot.hostsContent = "127.0.0.1 secret.example"
        report.snapshot.hostsSHA256 = "deadbeef"
        report.snapshot.interfaces = [
            NetworkInterfaceInfo(
                device: "en0",
                service: "Wi-Fi",
                kind: "wifi",
                configMethod: "DHCP",
                dhcpState: "BOUND",
                ipv4: "192.168.1.23",
                subnetMask: "255.255.255.0",
                router: "192.168.1.1",
                macAddress: "aa:bb:cc:dd:ee:ff"
            )
        ]
        report.snapshot.vpnServices = [VPNServiceInfo(name: "公司 VPN", identifier: "com.example.vpn", connected: false)]
        report.snapshot.proxyBypassDomains = ["internal.example.com"]
        report.snapshot.proxies = [
            ProxyConfiguration(kind: .http, enabled: true, server: "10.0.0.8", port: 7890),
            ProxyConfiguration(kind: .pac, enabled: true, pacURL: "http://proxy.example.com/a.pac")
        ]
        report.results[0].summary = "本机地址 192.168.1.23，网关 192.168.1.1，本机代理 127.0.0.1:7890"
        // 网关检查项的 id 会拼入网关地址，导出时同样必须脱敏。
        report.results[0].id = "gateway-192.168.1.1"
        report.results[0].evidence = [
            Evidence(command: "curl --header 'Authorization: Bearer secret-token'", output: "password=abc123")
        ]
        let result = try await service.export(report: report, destinationDirectory: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path))
        let redacted = service.redactedReport(report)
        XCTAssertNil(redacted.snapshot.hostsContent)
        XCTAssertNil(redacted.snapshot.hostsSHA256)
        XCTAssertEqual(redacted.snapshot.proxies.first?.server, "[redacted-host]")
        XCTAssertEqual(redacted.snapshot.proxies.last?.pacURL, "[redacted-pac-url]")
        XCTAssertFalse(redacted.results[0].evidence[0].command?.contains("secret-token") ?? false)
        XCTAssertFalse(redacted.results[0].evidence[0].output?.contains("abc123") ?? false)

        let encoded = try JSONEncoder().encode(redacted)
        let text = String(data: encoded, encoding: .utf8) ?? ""
        for secret in ["192.168.1.23", "192.168.1.1", "aa:bb:cc:dd:ee:ff", "Light-5G", "114.114.114.114", "公司 VPN", "internal.example.com", "proxy.example.com", "deadbeef"] {
            XCTAssertFalse(text.contains(secret), "导出包不应包含：\(secret)")
        }
        // 回环地址不是隐私，保留它才能判断“本机代理”类问题。
        XCTAssertTrue(text.contains("127.0.0.1"))
        // 排查所需的非隐私信息必须保留。
        XCTAssertEqual(redacted.snapshot.interfaces.first?.device, "en0")
        XCTAssertEqual(redacted.snapshot.interfaces.first?.configMethod, "DHCP")
        XCTAssertEqual(redacted.snapshot.interfaces.first?.subnetMask, "255.255.255.0")
        XCTAssertEqual(redacted.snapshot.activeService, "Wi-Fi")
    }

    func testIndexKeepsAllEntriesBeyondOneHundred() throws {
        let store = DiagnosticHistoryStore(root: root)
        let now = Date()
        for index in 0..<120 {
            _ = try store.save(makeReport(
                service: "Wi-Fi",
                dns: ["1.1.1.1"],
                finishedAt: now.addingTimeInterval(Double(index))
            ))
        }
        // 保留策略选“不自动限制”时，第 101 条起也必须能查到，否则趋势和批量删除都看不到它们。
        XCTAssertEqual(try store.entries().count, 120)
        let preview = try store.previewCleanup(retention: .unlimited, now: now.addingTimeInterval(1_000))
        XCTAssertEqual(preview.fileCount, 0)
    }

    func testSavedReportKeepsActivityRecordsForHistoryReplay() throws {
        let store = DiagnosticHistoryStore(root: root)
        var report = makeReport(service: "Wi-Fi", dns: ["1.1.1.1"], finishedAt: Date())
        report.activities = [
            DiagnosticActivityRecord(id: "stage-网卡状态-start", title: "网卡状态", detail: "正在检查", stage: .running),
            DiagnosticActivityRecord(id: "stage-网卡状态-done", title: "网卡状态", detail: "检查完成", stage: .completed, durationMilliseconds: 12)
        ]
        let entry = try store.save(report)
        let loaded = try store.report(for: entry)
        XCTAssertEqual(loaded.activities.count, 2)
        XCTAssertEqual(loaded.activities.last?.durationMilliseconds, 12)
        XCTAssertEqual(loaded.activities.map(\.activity).last?.stage, .completed)
    }

    func testOldReportWithoutActivitiesStillDecodes() throws {
        let store = DiagnosticHistoryStore(root: root)
        let report = makeReport(service: "Wi-Fi", dns: ["1.1.1.1"], finishedAt: Date())
        let entry = try store.save(report)
        // 模拟 1.14.0 及更早存下的报告：没有 activities 键。
        let url = root.appendingPathComponent(entry.reportFile)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        json.removeValue(forKey: "activities")
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let loaded = try store.report(for: entry)
        XCTAssertTrue(loaded.activities.isEmpty)
        XCTAssertEqual(loaded.results.count, report.results.count)
    }

    func testDeletingCorruptedIndexEntryKeepsIndexConsistent() throws {
        let store = DiagnosticHistoryStore(root: root)
        let entry = try store.save(makeReport(service: "Wi-Fi", dns: ["1.1.1.1"], finishedAt: Date()))
        let indexURL = root.appendingPathComponent("index.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as! [[String: Any]]
        json[0]["reportFile"] = "report-not-a-uuid.json"
        try JSONSerialization.data(withJSONObject: json).write(to: indexURL)

        // 文件名与 ID 对不上：不删文件，但必须把坏记录从索引里摘掉。
        XCTAssertThrowsError(try store.deleteEntries(ids: [entry.id], useTrash: false))
        XCTAssertTrue(try store.entries().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.reportFile).path))
    }

    private func makeReport(service: String, dns: [String], finishedAt: Date) -> DiagnosticReport {
        DiagnosticReport(
            startedAt: finishedAt.addingTimeInterval(-1),
            finishedAt: finishedAt,
            snapshot: NetworkSnapshot(
                activeDevice: "en0",
                activeService: service,
                defaultRoute: "192.168.1.1",
                dns: DNSConfiguration(service: service, servers: dns, isAutomatic: false),
                wifiSSID: "Light-5G"
            ),
            results: [
                CheckResult(
                    id: "test",
                    title: "测试",
                    status: .ok,
                    code: "test-ok",
                    summary: "正常"
                )
            ]
        )
    }

    private func historyEntry(
        finishedAt: Date,
        errors: Int,
        warnings: Int
    ) -> DiagnosticHistoryEntry {
        DiagnosticHistoryEntry(
            id: UUID(),
            startedAt: finishedAt.addingTimeInterval(-1),
            finishedAt: finishedAt,
            activeService: "Wi-Fi",
            activeDevice: "en0",
            dnsServers: ["1.1.1.1"],
            wifiSSID: "Test",
            proxySummary: "未启用",
            errorCount: errors,
            warningCount: warnings,
            infoCount: 0,
            reportFile: "report-\(UUID().uuidString).json"
        )
    }
}
