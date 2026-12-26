import Foundation

public final class DiagnosticEngine: @unchecked Sendable {
    private let collector: NetworkCollecting

    public init(collector: NetworkCollecting = SystemNetworkCollector()) {
        self.collector = collector
    }

    public func diagnose(includeHosts: Bool = false, includeNetworkQuality: Bool = false) async -> DiagnosticReport {
        let started = Date()
        let snapshot = await collector.captureSnapshot(includeHosts: includeHosts)
        var results: [CheckResult] = []

        results.append(linkCheck(snapshot))
        results.append(ipCheck(snapshot))
        results.append(dhcpCheck(snapshot))
        results.append(dnsConfigurationCheck(snapshot))
        results.append(await collector.checkDNSResolution(domain: "apple.com", server: nil))
        results.append(await collector.checkDNSResolution(domain: "www.qq.com", server: nil))
        results.append(contentsOf: await proxyChecks(snapshot))
        results.append(await collector.checkHTTP(url: "https://www.apple.com", proxy: nil))
        results.append(await collector.checkHTTP(url: "https://www.qq.com", proxy: nil))
        results.append(await collector.checkOverseasConnectivity())
        results.append(collector.checkProxyEnvironment())
        results.append(vpnCheck(snapshot))
        if let gateway = snapshot.defaultRoute, !gateway.isEmpty {
            let gatewayPing = await collector.checkICMP(host: gateway, count: 2)
            if gatewayPing.status == .error {
                results.append(
                    CheckResult(
                        id: "gateway-\(gateway)",
                        title: "网关连通",
                        status: .info,
                        code: "gateway-icmp-filtered",
                        summary: "网关 \(gateway) 不响应 ICMP，但路由仍可用",
                        details: [
                            "ICMP 结果：\(gatewayPing.summary)",
                            "处置：ICMP 可能被路由器过滤；结合 DNS/HTTP 结果判断"
                        ],
                        evidence: gatewayPing.evidence
                    )
                )
            } else {
                results.append(gatewayPing)
            }
        }
        results.append(await collector.checkICMP(host: "223.5.5.5", count: 3))
        if includeHosts {
            results.append(hostsCheck(snapshot))
        }
        if includeNetworkQuality {
            results.append(await collector.checkNetworkQuality())
        }

        let finished = Date()
        let plan = buildRepairPlan(snapshot: snapshot, results: results)
        return DiagnosticReport(
            startedAt: started,
            finishedAt: finished,
            snapshot: snapshot,
            results: results,
            repairPlan: plan
        )
    }

    public func diagnoseStream(
        includeHosts: Bool = false,
        includeNetworkQuality: Bool = false
    ) -> AsyncStream<DiagnosticEvent> {
        AsyncStream { continuation in
            Task {
                let started = Date()
                var results: [CheckResult] = []
                var activities: [DiagnosticActivityRecord] = []

                func stage<T>(_ title: String, operation: () async -> T) async -> T {
                    let started = Date()
                    let running = DiagnosticActivity(id: "stage-\(title)-start", title: title, detail: "正在检查", stage: .running)
                    activities.append(running.record)
                    continuation.yield(.progress(stage: title, elapsedMilliseconds: 0))
                    let result = await operation()
                    let elapsed = DiagnosticTiming.milliseconds(since: started)
                    activities.append(
                        DiagnosticActivity(
                            id: "stage-\(title)-done",
                            title: title,
                            detail: "检查完成",
                            stage: .completed,
                            durationMilliseconds: elapsed
                        ).record
                    )
                    continuation.yield(.progress(stage: title, elapsedMilliseconds: elapsed))
                    return result
                }

                func emit(_ result: CheckResult) {
                    var result = result
                    if result.durationMilliseconds == nil {
                        result.durationMilliseconds = max(0, Int(Date().timeIntervalSince(result.measuredAt) * 1_000))
                    }
                    results.append(result)
                    continuation.yield(.result(result))
                }

                let snapshot = await collector.captureSnapshot(includeHosts: includeHosts)
                continuation.yield(.snapshot(snapshot))

                emit(await stage("网卡状态") { linkCheck(snapshot) })
                emit(await stage("本机 IP") { ipCheck(snapshot) })
                emit(await stage("DHCP 服务") { dhcpCheck(snapshot) })
                emit(await stage("DNS 配置") { dnsConfigurationCheck(snapshot) })
                emit(await stage("Apple DNS 解析") { await collector.checkDNSResolution(domain: "apple.com", server: nil) })
                emit(await stage("腾讯 DNS 解析") { await collector.checkDNSResolution(domain: "www.qq.com", server: nil) })
                for result in await stage("系统代理", operation: { await proxyChecks(snapshot) }) { emit(result) }
                emit(await stage("Apple HTTPS") { await collector.checkHTTP(url: "https://www.apple.com", proxy: nil) })
                emit(await stage("腾讯 HTTPS") { await collector.checkHTTP(url: "https://www.qq.com", proxy: nil) })
                emit(await stage("境外连通") { await collector.checkOverseasConnectivity() })
                emit(await stage("代理环境变量") { collector.checkProxyEnvironment() })
                emit(await stage("VPN 服务") { vpnCheck(snapshot) })
                if let gateway = snapshot.defaultRoute, !gateway.isEmpty {
                    let gatewayPing = await stage("默认网关") { await collector.checkICMP(host: gateway, count: 2) }
                    if gatewayPing.status == .error {
                        emit(
                            CheckResult(
                                id: "gateway-\(gateway)",
                                title: "网关连通",
                                status: .info,
                                code: "gateway-icmp-filtered",
                                summary: "网关 \(gateway) 不响应 ICMP，但路由仍可用",
                                details: [
                                    "ICMP 结果：\(gatewayPing.summary)",
                                    "处置：ICMP 可能被路由器过滤；结合 DNS/HTTP 结果判断"
                                ],
                                evidence: gatewayPing.evidence,
                                measuredAt: gatewayPing.measuredAt,
                                durationMilliseconds: gatewayPing.durationMilliseconds
                            )
                        )
                    } else {
                        emit(gatewayPing)
                    }
                }
                emit(await stage("公网丢包") { await collector.checkICMP(host: "223.5.5.5", count: 3) })
                if includeHosts { emit(await stage("hosts 配置") { hostsCheck(snapshot) }) }
                if includeNetworkQuality { emit(await stage("网络质量") { await collector.checkNetworkQuality() }) }

                let report = DiagnosticReport(
                    startedAt: started,
                    finishedAt: Date(),
                    snapshot: snapshot,
                    results: results,
                    repairPlan: buildRepairPlan(snapshot: snapshot, results: results),
                    activities: activities
                )
                continuation.yield(.finished(report))
                continuation.finish()
            }
        }
    }

    public func buildRepairPlan(snapshot: NetworkSnapshot, results: [CheckResult]) -> RepairPlan? {
        var actions: [RepairAction] = []
        let codes = Set(results.map(\.code))
        let service = snapshot.activeService

        if codes.contains("dns-resolution-failed") {
            actions.append(
                RepairAction(
                    id: "dns-flush",
                    title: "刷新 DNS 缓存",
                    reason: "系统 DNS 解析失败，先刷新缓存再复测。",
                    risk: .low,
                    commandPreview: ["dscacheutil -flushcache", "killall -HUP mDNSResponder"],
                    isSelectedByDefault: true,
                    diagnosticCodes: ["dns-resolution-failed"]
                )
            )
        }
        if codes.contains("proxy-configured-but-unreachable"), let service {
            let enabled = snapshot.proxies.filter { $0.enabled && $0.kind != .pac }
            if !enabled.isEmpty {
                actions.append(
                    RepairAction(
                        id: "disable-dead-proxy",
                        title: "关闭失效的系统代理",
                        reason: "代理已配置但无法完成 HTTPS 请求；原配置会先写入快照。",
                        risk: .low,
                        service: service,
                        commandPreview: enabled.flatMap { proxy -> [String] in
                            switch proxy.kind {
                            case .http: ["networksetup -setwebproxystate \"\(service)\" off"]
                            case .https: ["networksetup -setsecurewebproxystate \"\(service)\" off"]
                            case .socks: ["networksetup -setsocksfirewallproxystate \"\(service)\" off"]
                            case .pac: ["networksetup -setautoproxystate \"\(service)\" off"]
                            }
                        },
                        isSelectedByDefault: true,
                        diagnosticCodes: ["proxy-configured-but-unreachable"]
                    )
                )
            }
        }
        if codes.contains("dhcp-no-lease"),
           let service,
           let device = snapshot.primaryInterface?.device,
           !NetworkInterfaceInfo.isTunnelDevice(device),
           snapshot.primaryInterface?.configMethod == "DHCP" {
            actions.append(
                RepairAction(
                    id: "dhcp-renew",
                    title: "续租 DHCP",
                    reason: "当前服务配置为 DHCP，但没有有效租约。",
                    risk: .low,
                    service: service,
                    commandPreview: ["ipconfig renew \(device)"],
                    isSelectedByDefault: true,
                    diagnosticCodes: ["dhcp-no-lease"]
                )
            )
        }
        if codes.contains("hosts-suspicious"), snapshot.hostsContent != nil {
            actions.append(
                RepairAction(
                    id: "hosts-comment-suspicious",
                    title: "注释可疑 hosts 条目",
                    reason: "hosts 中存在精确命中的可疑本地重定向；修改前会备份并校验哈希。",
                    risk: .high,
                    commandPreview: ["备份 /etc/hosts", "注释本次确认的具体条目"],
                    requiresAdministrator: true,
                    diagnosticCodes: ["hosts-suspicious"]
                )
            )
        }
        if snapshot.wifiPowerOn == false,
           let service,
           let primary = snapshot.primaryInterface,
           primary.kind == "wifi" {
            actions.append(
                RepairAction(
                    id: "wifi-cycle",
                    title: "重新开启 Wi-Fi",
                    reason: "Wi-Fi 电源关闭。此动作会短暂中断网络，需单独确认。",
                    risk: .high,
                    service: service,
                    commandPreview: ["networksetup -setairportpower \(primary.device) on"],
                    requiresAdministrator: false,
                    diagnosticCodes: ["wifi-disabled"]
                )
            )
        }

        guard !actions.isEmpty else { return nil }
        let summary = actions.map(\.title).joined(separator: "；")
        return RepairPlan(snapshot: snapshot, actions: actions, summary: summary)
    }

    public func buildDNSSwitchPlan(
        snapshot: NetworkSnapshot,
        result: DNSBenchmarkResult
    ) -> RepairPlan? {
        guard let service = snapshot.activeService,
              result.isUsable,
              !result.servers.isEmpty else { return nil }
        let action = RepairAction(
            id: "dns-set",
            title: "切换到 \(result.name)",
            reason: "将 \(service) 的 DNS 设置为 \(result.servers.joined(separator: "、"))；切换前保存原配置。",
            risk: .low,
            service: service,
            commandPreview: [
                "networksetup -setdnsservers \"\(service)\" \(result.servers.joined(separator: " "))",
                "dscacheutil -flushcache",
                "killall -HUP mDNSResponder"
            ],
            requiresAdministrator: false,
            isSelectedByDefault: true,
            diagnosticCodes: ["dns-user-selected"],
            dnsServers: result.servers
        )
        return RepairPlan(snapshot: snapshot, actions: [action], summary: "切换 DNS：\(result.name)")
    }

    public func buildDNSAutomaticPlan(snapshot: NetworkSnapshot) -> RepairPlan? {
        guard let service = snapshot.activeService else { return nil }
        let action = RepairAction(
            id: "dns-auto",
            title: "恢复自动 DNS",
            reason: "清除 \(service) 的手动 DNS，恢复当前网络自动下发的 DNS；切换前保存原配置。",
            risk: .low,
            service: service,
            commandPreview: [
                "networksetup -setdnsservers \"\(service)\" Empty",
                "dscacheutil -flushcache",
                "killall -HUP mDNSResponder"
            ],
            isSelectedByDefault: true,
            diagnosticCodes: ["dns-user-selected-auto"]
        )
        return RepairPlan(snapshot: snapshot, actions: [action], summary: "恢复自动 DNS")
    }

    public func buildDNSRestorePlan(
        snapshot: NetworkSnapshot,
        previous: DNSConfiguration
    ) -> RepairPlan? {
        guard let service = snapshot.activeService else { return nil }
        let title = previous.isAutomatic ? "恢复切换前的自动 DNS" : "恢复切换前的 DNS"
        let commandPreview = previous.isAutomatic
            ? "networksetup -setdnsservers \"\(service)\" Empty"
            : "networksetup -setdnsservers \"\(service)\" \(previous.servers.joined(separator: " "))"
        let action = RepairAction(
            id: previous.isAutomatic ? "dns-auto" : "dns-set",
            title: title,
            reason: "将 \(service) 恢复为切换前配置：\(previous.isAutomatic ? "自动" : previous.servers.joined(separator: "、"))。",
            risk: .low,
            service: service,
            commandPreview: [
                commandPreview,
                "dscacheutil -flushcache",
                "killall -HUP mDNSResponder"
            ],
            isSelectedByDefault: true,
            diagnosticCodes: ["dns-user-selected-restore"],
            dnsServers: previous.isAutomatic ? [] : previous.servers
        )
        return RepairPlan(snapshot: snapshot, actions: [action], summary: title)
    }

    public func verify(snapshotBefore: NetworkSnapshot, includeNetworkQuality: Bool = false) async -> [CheckResult] {
        let after = await collector.captureSnapshot(includeHosts: true)
        var results: [CheckResult] = [
            snapshotComparison(title: "DNS 配置", before: snapshotBefore.dns.servers.joined(separator: ","), after: after.dns.servers.joined(separator: ","), code: "verify-dns"),
            snapshotComparison(title: "系统代理", before: proxySummary(snapshotBefore), after: proxySummary(after), code: "verify-proxy"),
            snapshotComparison(title: "IP 配置", before: snapshotBefore.primaryInterface?.ipv4 ?? "-", after: after.primaryInterface?.ipv4 ?? "-", code: "verify-ip")
        ]
        results.append(await collector.checkDNSResolution(domain: "apple.com", server: nil))
        results.append(await collector.checkHTTP(url: "https://www.apple.com", proxy: nil))
        if includeNetworkQuality { results.append(await collector.checkNetworkQuality()) }
        return results
    }

    public func refreshDNSConfiguration() async -> DNSConfiguration? {
        await collector.captureDNSConfiguration()
    }

    private func linkCheck(_ snapshot: NetworkSnapshot) -> CheckResult {
        guard let info = snapshot.primaryInterface else {
            return CheckResult(id: "link", title: "活动链路", status: .error, code: "no-active-interface", summary: "没有活动网络接口")
        }
        let device = info.device
        if snapshot.wifiPowerOn == false, info.kind == "wifi" {
            return CheckResult(id: "link", title: "活动链路", status: .error, code: "wifi-disabled", summary: "Wi-Fi 已关闭")
        }
        guard let ip = info.ipv4, !ip.isEmpty else {
            return CheckResult(id: "link", title: "活动链路", status: .error, code: "no-ipv4-address", summary: "\(device) 没有 IPv4 地址")
        }
        if ip.hasPrefix("169.254.") {
            return CheckResult(id: "link", title: "活动链路", status: .error, code: "link-local-address", summary: "\(device) 仅有链路本地地址 \(ip)")
        }
        let ssidText = snapshot.wifiSSID.map { "，网络 \($0)" } ?? ""
        return CheckResult(
            id: "link",
            title: "活动链路",
            status: .ok,
            code: "link-ok",
            summary: "\(device) 已连接\(ssidText)",
            details: ["服务：\(snapshot.activeService ?? "-")", "地址：\(ip)", "网关：\(snapshot.defaultRoute ?? "-")"]
        )
    }

    private func ipCheck(_ snapshot: NetworkSnapshot) -> CheckResult {
        guard let info = snapshot.primaryInterface,
              let ip = info.ipv4, !ip.isEmpty else {
            return CheckResult(id: "ip", title: "本机地址", status: .error, code: "no-ipv4-address", summary: "未获取 IPv4 地址")
        }
        return CheckResult(
            id: "ip",
            title: "本机地址",
            status: .ok,
            code: "ipv4-address-present",
            summary: "\(ip)/\(info.subnetMask ?? "-")",
            details: ["接口：\(info.device)", "路由：\(snapshot.defaultRoute ?? "-")"]
        )
    }

    private func dhcpCheck(_ snapshot: NetworkSnapshot) -> CheckResult {
        guard let info = snapshot.primaryInterface,
              !NetworkInterfaceInfo.isTunnelDevice(info.device) else {
            return CheckResult(id: "dhcp", title: "DHCP", status: .unknown, code: "dhcp-no-physical-interface", summary: "没有可用于 DHCP 的物理网络接口")
        }
        guard let ip = info.ipv4, !ip.isEmpty else {
            return CheckResult(id: "dhcp", title: "DHCP", status: .error, code: "dhcp-no-lease", summary: "\(info.device) 未获取到 DHCP 地址")
        }
        if info.configMethod == "Manual" {
            return CheckResult(
                id: "dhcp",
                title: "IP 配置",
                status: .ok,
                code: "ip-config-manual",
                summary: "当前使用静态 IP \(ip)，未通过 DHCP 获取",
                details: ["配置方式：Manual", "地址：\(ip)", "网关：\(info.router ?? "-")"]
            )
        }
        if info.configMethod == "DHCP", info.dhcpState == "BOUND" {
            return CheckResult(
                id: "dhcp",
                title: "DHCP",
                status: .ok,
                code: "dhcp-bound",
                summary: "已获得 DHCP 租约 \(ip)",
                details: ["配置方式：DHCP", "租约状态：BOUND"]
            )
        }
        if info.configMethod == "DHCP" {
            return CheckResult(
                id: "dhcp",
                title: "DHCP",
                status: .error,
                code: "dhcp-no-lease",
                summary: "DHCP 已启用，但租约状态为 \(info.dhcpState ?? "unknown")",
                details: ["地址：\(ip)", "配置方式：DHCP", "租约状态：\(info.dhcpState ?? "unknown")"]
            )
        }
        return CheckResult(
            id: "dhcp",
            title: "IP 配置",
            status: .unknown,
            code: "ip-config-unknown",
            summary: info.configMethod.map { "配置方式为 \($0)，未推断为故障" } ?? "无法读取配置方式",
            details: ["地址：\(ip)"]
        )
    }

    private func dnsConfigurationCheck(_ snapshot: NetworkSnapshot) -> CheckResult {
        let servers = snapshot.dns.servers
        let summary = servers.isEmpty ? "使用系统自动 DNS" : servers.joined(separator: ", ")
        return CheckResult(id: "dns-config", title: "DNS 配置", status: .ok, code: "dns-configured", summary: summary, details: ["服务：\(snapshot.dns.service ?? "-")"])
    }

    private func proxyChecks(_ snapshot: NetworkSnapshot) async -> [CheckResult] {
        var checks: [CheckResult] = []
        for proxy in snapshot.proxies where proxy.enabled {
            checks.append(await collector.checkProxyConnectivity(proxy, bypass: false))
        }
        if checks.isEmpty {
            checks.append(CheckResult(id: "proxy", title: "系统代理", status: .ok, code: "proxy-not-configured", summary: "未启用系统代理"))
        }
        return checks
    }

    private func vpnCheck(_ snapshot: NetworkSnapshot) -> CheckResult {
        let connected = snapshot.vpnServices.filter(\.connected)
        if connected.isEmpty {
            return CheckResult(id: "vpn", title: "VPN", status: .ok, code: "vpn-disconnected", summary: "VPN 未连接")
        }
        let names = connected.map(\.name).joined(separator: ", ")
        let tunnelRoute = snapshot.tunnelRoutes?.hasActiveTunnel == true
            || snapshot.activeDevice.map(NetworkInterfaceInfo.isTunnelDevice) == true
        return CheckResult(
            id: "vpn",
            title: "VPN",
            status: tunnelRoute ? .ok : .warning,
            code: tunnelRoute ? "vpn-active-tunnel" : "vpn-connected-no-default-route",
            summary: "\(names) 已连接，默认路由\(tunnelRoute ? "经过隧道" : "未经过隧道")"
        )
    }

    private func hostsCheck(_ snapshot: NetworkSnapshot) -> CheckResult {
        guard let content = snapshot.hostsContent else {
            return CheckResult(id: "hosts", title: "hosts 文件", status: .unknown, code: "hosts-unreadable", summary: "无法读取 /etc/hosts")
        }
        let suspicious = content.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#") else { return false }
            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { return false }
            let ip = String(parts[0])
            let host = String(parts[1]).lowercased()
            let safeHosts = ["localhost", "broadcasthost", "ip6-localhost", "ip6-loopback"]
            return (ip == "127.0.0.1" || ip == "0.0.0.0") && !safeHosts.contains(host)
        }
        if suspicious.isEmpty {
            return CheckResult(id: "hosts", title: "hosts 文件", status: .ok, code: "hosts-clean", summary: "未发现可疑本地屏蔽条目")
        }
        return CheckResult(id: "hosts", title: "hosts 文件", status: .warning, code: "hosts-suspicious", summary: "发现 \(suspicious.count) 条可疑本地屏蔽条目", details: Array(suspicious.prefix(8)))
    }

    private func snapshotComparison(title: String, before: String, after: String, code: String) -> CheckResult {
        CheckResult(
            id: code,
            title: title,
            status: before == after ? .ok : .warning,
            code: code,
            summary: before == after ? "未变化" : "\(before) → \(after)",
            details: ["修复前：\(before)", "修复后：\(after)"]
        )
    }

    private func proxySummary(_ snapshot: NetworkSnapshot) -> String {
        let enabled = snapshot.proxies.filter(\.enabled)
        return enabled.isEmpty ? "未启用" : enabled.map { "\($0.kind.rawValue):\($0.endpoint ?? "-")" }.joined(separator: ", ")
    }
}
