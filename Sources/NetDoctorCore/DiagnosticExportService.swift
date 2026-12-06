import Foundation

public struct DiagnosticExportResult: Sendable {
    public var url: URL
    public var fileCount: Int
    public var bytes: UInt64

    public init(url: URL, fileCount: Int, bytes: UInt64) {
        self.url = url
        self.fileCount = fileCount
        self.bytes = bytes
    }
}

public final class DiagnosticExportService: @unchecked Sendable {
    private let runner: CommandRunning
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let fileManager: FileManager

    public init(
        runner: CommandRunning = ProcessCommandRunner(),
        fileManager: FileManager = .default
    ) {
        self.runner = runner
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func export(
        report: DiagnosticReport,
        destinationDirectory: URL
    ) async throws -> DiagnosticExportResult {
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let stamp = Self.fileStamp(report.finishedAt)
        let packageRoot = destinationDirectory
            .appendingPathComponent("NetDoctor-诊断包-\(stamp)", isDirectory: true)
        try fileManager.createDirectory(at: packageRoot, withIntermediateDirectories: true)

        let redacted = redactedReport(report)
        let reportData = try encoder.encode(redacted)
        try reportData.write(to: packageRoot.appendingPathComponent("diagnostic-report.json"), options: .atomic)

        let summary = summaryText(redacted)
        try summary.write(
            to: packageRoot.appendingPathComponent("README.txt"),
            atomically: true,
            encoding: .utf8
        )

        let manifest = [
            "NetDoctor diagnostic package",
            "created_at=\(ISO8601DateFormatter().string(from: Date()))",
            "report_id=\(redacted.id.uuidString)",
            "diagnostic_started_at=\(ISO8601DateFormatter().string(from: redacted.startedAt))",
            "diagnostic_finished_at=\(ISO8601DateFormatter().string(from: redacted.finishedAt))",
            "redaction=IP and MAC addresses, Wi-Fi SSID, DNS servers, gateway, proxy endpoints, PAC URL, bypass domains, VPN service names, hosts body, tokens and sensitive query values removed",
            "retained=network service names, interface names, configuration methods, check status and durations",
            "files=diagnostic-report.json,README.txt,manifest.txt"
        ].joined(separator: "\n")
        try manifest.write(
            to: packageRoot.appendingPathComponent("manifest.txt"),
            atomically: true,
            encoding: .utf8
        )

        let archive = destinationDirectory.appendingPathComponent("\(packageRoot.lastPathComponent).zip")
        let zip = await runner.run(
            "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", packageRoot.path, archive.path],
            timeout: 60
        )
        guard zip.succeeded else {
            throw ExportError.archiveFailed(zip.combined)
        }
        let size = (try? fileManager.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.uint64Value ?? 0
        return DiagnosticExportResult(url: archive, fileCount: 3, bytes: size)
    }

    public func redactedReport(_ report: DiagnosticReport) -> DiagnosticReport {
        var copy = report
        var snapshot = report.snapshot
        snapshot.hostsContent = nil
        snapshot.hostsSHA256 = nil
        snapshot.wifiSSID = snapshot.wifiSSID == nil ? nil : "[redacted-ssid]"
        snapshot.wifiSSIDSource = nil
        snapshot.defaultRoute = snapshot.defaultRoute.map(Self.redactAddress)
        snapshot.dns = DNSConfiguration(
            service: snapshot.dns.service,
            servers: snapshot.dns.servers.isEmpty ? [] : ["[redacted-dns]"],
            isAutomatic: snapshot.dns.isAutomatic,
            searchDomains: []
        )
        snapshot.proxyBypassDomains = snapshot.proxyBypassDomains.isEmpty ? [] : ["[redacted-bypass]"]
        snapshot.interfaces = snapshot.interfaces.map { interface in
            var redacted = interface
            redacted.ipv4 = interface.ipv4.map(Self.redactAddress)
            redacted.subnetMask = interface.subnetMask
            redacted.router = interface.router.map(Self.redactAddress)
            redacted.macAddress = interface.macAddress == nil ? nil : "[redacted-mac]"
            return redacted
        }
        snapshot.vpnServices = snapshot.vpnServices.map { service in
            VPNServiceInfo(name: "[redacted-vpn]", identifier: nil, connected: service.connected)
        }
        snapshot.proxies = snapshot.proxies.map { proxy in
            var redacted = proxy
            redacted.server = proxy.server.map(Self.redactHost)
            redacted.pacURL = proxy.pacURL == nil ? nil : "[redacted-pac-url]"
            return redacted
        }
        copy.snapshot = snapshot
        copy.results = copy.results.map { result in
            var redacted = result
            // 部分检查项的 id 会拼入地址（如 gateway-192.168.1.1），同样需要脱敏。
            redacted.id = Self.redactText(result.id)
            redacted.summary = Self.redactText(result.summary)
            redacted.details = result.details.map(Self.redactText)
            redacted.evidence = result.evidence.map { evidence in
                Evidence(
                    command: evidence.command.map(Self.redactText),
                    output: evidence.output.map(Self.redactText),
                    note: evidence.note.map(Self.redactText)
                )
            }
            return redacted
        }
        copy.repairPlan = copy.repairPlan.map { plan in
            var redacted = plan
            redacted.snapshot = copy.snapshot
            redacted.actions = plan.actions.map { action in
                var redactedAction = action
                redactedAction.reason = Self.redactText(action.reason)
                redactedAction.commandPreview = action.commandPreview.map(Self.redactText)
                redactedAction.dnsServers = action.dnsServers.isEmpty ? [] : ["[redacted-dns]"]
                return redactedAction
            }
            redacted.summary = Self.redactText(plan.summary)
            return redacted
        }
        copy.activities = copy.activities.map { activity in
            var redacted = activity
            redacted.detail = Self.redactText(activity.detail)
            return redacted
        }
        return copy
    }

    private func summaryText(_ report: DiagnosticReport) -> String {
        let counts = report.counts
        var lines = [
            "NetDoctor 诊断包",
            "",
            "诊断时间：\(report.startedAt.formatted(date: .abbreviated, time: .standard))",
            "活动服务：\(report.snapshot.activeService ?? "-")",
            "活动接口：\(report.snapshot.activeDevice ?? "-")",
            "Wi‑Fi 名称：\(report.snapshot.wifiSSID ?? "不可用")",
            "DNS：\(report.snapshot.dns.servers.isEmpty ? "自动" : report.snapshot.dns.servers.joined(separator: "、"))",
            "默认网关：\(report.snapshot.defaultRoute ?? "-")",
            "",
            "结果：正常 \(counts[.ok, default: 0]) / 警告 \(counts[.warning, default: 0]) / 错误 \(counts[.error, default: 0]) / 信息 \(counts[.info, default: 0])",
            "",
            "检查明细："
        ]
        for result in report.results {
            lines.append("- [\(result.status.rawValue)] \(result.title)：\(Self.redactText(result.summary)) (\(result.code))")
        }
        lines.append("")
        lines.append("已脱敏：IP 地址、MAC 地址、Wi‑Fi 名称、DNS 服务器、默认网关、代理服务器与 PAC 地址、代理绕过域名、VPN 服务名、hosts 正文、Token、Authorization、Cookie、URL 查询参数。")
        lines.append("仍然保留：网络服务名（如 Wi-Fi）、接口名（如 en0）、配置方式、各项检查的状态与耗时。")
        return lines.joined(separator: "\n")
    }

    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    private static func redactHost(_ value: String) -> String {
        if value == "127.0.0.1" || value == "localhost" { return value }
        return value.isEmpty ? value : "[redacted-host]"
    }

    private static func redactAddress(_ value: String) -> String {
        if value.isEmpty || Self.isNonPrivateLiteral(value) { return value }
        return "[redacted-ip]"
    }

    /// 回环、任意地址和链路本地地址不指向具体网络，保留它们才能判断“本机代理”这类问题。
    private static func isNonPrivateLiteral(_ value: String) -> Bool {
        value == "127.0.0.1" || value == "0.0.0.0" || value == "localhost" || value.hasPrefix("169.254.")
    }

    private static func redactText(_ text: String) -> String {
        var result = text
        let patterns = [
            #"(?i)(authorization\s*:\s*(?:bearer|basic)\s+)\S+"#,
            #"(?i)(password|passwd|token|authorization|cookie|secret|api[_-]?key)\s*[=:]\s*\S+"#,
            #"(?i)https?://[^\s/@:]+:[^\s/@]+@"#,
            #"(?i)([?&](?:token|key|secret|password|auth)=)[^&\s]+"#,
            #"(?<![0-9A-Fa-f:.])(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "[REDACTED]")
        }
        result = redactIPv4Addresses(in: result)
        return String(result.prefix(4_000))
    }

    private static func redactIPv4Addresses(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![0-9A-Za-z.])(?:\d{1,3}\.){3}\d{1,3}(?![0-9A-Za-z.])"#) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        var result = text
        for match in regex.matches(in: text, range: range).reversed() {
            guard let matchRange = Range(match.range, in: text) else { continue }
            let address = String(text[matchRange])
            guard !isNonPrivateLiteral(address) else { continue }
            result.replaceSubrange(matchRange, with: "[redacted-ip]")
        }
        return result
    }

    public enum ExportError: LocalizedError {
        case archiveFailed(String)

        public var errorDescription: String? {
            switch self {
            case .archiveFailed(let message): "创建 ZIP 失败：\(message)"
            }
        }
    }
}
