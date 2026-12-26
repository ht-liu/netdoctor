import Foundation

public protocol NetworkCollecting: Sendable {
    func captureSnapshot(includeHosts: Bool) async -> NetworkSnapshot
    func captureDNSConfiguration() async -> DNSConfiguration?
    func checkProxyConnectivity(_ proxy: ProxyConfiguration, bypass: Bool) async -> CheckResult
    func checkDNSResolution(domain: String, server: String?) async -> CheckResult
    func checkHTTP(url: String, proxy: ProxyConfiguration?) async -> CheckResult
    func checkOverseasConnectivity() async -> CheckResult
    func checkProxyEnvironment() -> CheckResult
    func checkICMP(host: String, count: Int) async -> CheckResult
    func checkNetworkQuality() async -> CheckResult
}

public final class SystemNetworkCollector: NetworkCollecting, @unchecked Sendable {
    private let runner: CommandRunning
    private let networksetup = "/usr/sbin/networksetup"
    private let route = "/sbin/route"
    private let ifconfig = "/sbin/ifconfig"
    private let ipconfig = "/usr/sbin/ipconfig"
    private let scutil = "/usr/sbin/scutil"
    private let ping = "/sbin/ping"
    private let curl = "/usr/bin/curl"
    private let dig = "/usr/bin/dig"
    private let networkQuality = "/usr/bin/networkQuality"
    private let hostsPath = "/etc/hosts"

    public init(runner: CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    /// 选出用户实际使用的物理网络接口。默认路由落在 VPN 隧道时，
    /// 继续从 IPv4 路由表寻找物理网卡的默认路由，而不是把 utun 当成活动网卡。
    static func selectActiveInterface(
        routeInterface: String?,
        netstatIPv4Routes: String,
        interfaces: [NetworkInterfaceInfo]
    ) -> NetworkInterfaceInfo? {
        if let routeInterface,
           !NetworkInterfaceInfo.isTunnelDevice(routeInterface),
           let direct = interfaces.first(where: { $0.device == routeInterface }) {
            return direct
        }
        for device in NetworkParsing.ipv4DefaultRouteInterfaces(netstatIPv4Routes) {
            if let candidate = interfaces.first(where: { $0.device == device && $0.ipv4 != nil }) {
                return candidate
            }
        }
        if let wifi = interfaces.first(where: { $0.ipv4 != nil && $0.kind == "wifi" }) {
            return wifi
        }
        if let any = interfaces.first(where: {
            $0.ipv4 != nil && !NetworkInterfaceInfo.isTunnelDevice($0.device)
        }) {
            return any
        }
        if let wifi = interfaces.first(where: {
            $0.kind == "wifi" && !NetworkInterfaceInfo.isTunnelDevice($0.device)
        }) {
            return wifi
        }
        return interfaces.first(where: { !NetworkInterfaceInfo.isTunnelDevice($0.device) }) ?? interfaces.first
    }

    public func captureSnapshot(includeHosts: Bool = false) async -> NetworkSnapshot {
        let serviceOrderOutput = await command(networksetup, ["-listnetworkserviceorder"])
        let hardwareOutput = await command(networksetup, ["-listallhardwareports"])
        let routeOutput = await command(route, ["-n", "get", "default"])
        let routeInfo = NetworkParsing.defaultRoute(routeOutput.stdout)
        let ports = NetworkParsing.hardwarePorts(hardwareOutput.stdout)
        let services = NetworkParsing.serviceOrder(serviceOrderOutput.stdout)
        let ipv4Routes = await command("/usr/sbin/netstat", ["-rn", "-f", "inet"]).stdout
        let ipv6Routes = await command("/usr/sbin/netstat", ["-rn", "-f", "inet6"]).stdout
        let tunnelRoutes = NetworkParsing.tunnelRoutes(ipv4Routes + "\n" + ipv6Routes)

        var interfaces: [NetworkInterfaceInfo] = []
        for item in services {
            guard let device = item.device else { continue }
            let info = await command(networksetup, ["-getinfo", item.service])
            let parsed = NetworkParsing.getInfo(info.stdout)
            let summary = await command(ipconfig, ["getsummary", device])
            let interfaceOutput = await command(ifconfig, [device]).stdout
            let mac = parsed.mac ?? NetworkParsing.interfaceMACAddress(interfaceOutput)
            let kind = ports[device]?.lowercased().contains("wi-fi") == true ? "wifi" : "wired"
            interfaces.append(
                NetworkInterfaceInfo(
                    device: device,
                    service: item.service,
                    kind: kind,
                    configMethod: NetworkParsing.configMethod(from: summary.stdout),
                    dhcpState: NetworkParsing.dhcpState(from: summary.stdout),
                    ipv4: parsed.ip,
                    subnetMask: parsed.mask,
                    router: parsed.router,
                    macAddress: mac,
                    isDefaultRoute: device == routeInfo.interface
                )
            )
        }

        let active = Self.selectActiveInterface(
            routeInterface: routeInfo.interface,
            netstatIPv4Routes: ipv4Routes,
            interfaces: interfaces
        )
        let activeDevice = active?.device
        let activeService = active?.service
        interfaces = interfaces.map { item in
            var updated = item
            updated.isDefaultRoute = item.device == activeDevice
            return updated
        }
        let underlyingDevice = activeDevice
        let defaultRoute: String?
        if let routeInterface = routeInfo.interface, NetworkInterfaceInfo.isTunnelDevice(routeInterface) {
            // VPN 的默认路由通常没有网关，展示并探测承载 VPN 的物理网络网关。
            defaultRoute = active?.router ?? routeInfo.gateway
        } else {
            defaultRoute = routeInfo.gateway ?? active?.router
        }
        var dnsServers: [String] = []
        if let activeService {
            dnsServers = NetworkParsing.dnsServers(await command(networksetup, ["-getdnsservers", activeService]).stdout)
        }

        let scutilDNS = await command(scutil, ["--dns"])
        let effectiveDNS = NetworkParsing.effectiveDNSServers(scutilDNS.stdout)
        let dns = DNSConfiguration(
            service: activeService,
            servers: dnsServers.isEmpty ? effectiveDNS : dnsServers,
            isAutomatic: dnsServers.isEmpty,
            searchDomains: parseSearchDomains(scutilDNS.stdout)
        )

        var proxies: [ProxyConfiguration] = []
        if let activeService {
            let web = NetworkParsing.proxy(await command(networksetup, ["-getwebproxy", activeService]).stdout)
            let secure = NetworkParsing.proxy(await command(networksetup, ["-getsecurewebproxy", activeService]).stdout)
            let socks = NetworkParsing.proxy(await command(networksetup, ["-getsocksfirewallproxy", activeService]).stdout)
            let pac = NetworkParsing.pac(await command(networksetup, ["-getautoproxyurl", activeService]).stdout)
            proxies = [
                ProxyConfiguration(kind: .http, enabled: web.enabled, server: web.server, port: web.port, authenticated: web.authenticated),
                ProxyConfiguration(kind: .https, enabled: secure.enabled, server: secure.server, port: secure.port, authenticated: secure.authenticated),
                ProxyConfiguration(kind: .socks, enabled: socks.enabled, server: socks.server, port: socks.port, authenticated: socks.authenticated),
                ProxyConfiguration(kind: .pac, enabled: pac.enabled, pacURL: pac.url)
            ]
        }

        let bypass: [String]
        if let activeService {
            bypass = NetworkParsing.bypassDomains(
                await command(networksetup, ["-getproxybypassdomains", activeService]).stdout
            )
        } else {
            bypass = []
        }

        let vpnServices = NetworkParsing.vpnServices(await command(scutil, ["--nc", "list"]).stdout)
        let wifiPower: Bool?
        if let underlyingDevice, active?.kind == "wifi" {
            wifiPower = await command(networksetup, ["-getairportpower", underlyingDevice])
                .stdout
                .lowercased()
                .contains("on")
        } else {
            wifiPower = nil
        }
        let ssidInfo = underlyingDevice.map { WiFiSSIDReader.currentSSIDWithSource(interfaceName: $0) }
        let ssid = ssidInfo?.ssid
        let ssidSource = ssidInfo?.source

        let hostsContent = includeHosts ? readHosts() : nil
        let hostsHash = hostsContent.map(NetworkParsing.sha256)

        return NetworkSnapshot(
            interfaces: interfaces,
            activeDevice: activeDevice,
            activeService: activeService,
            defaultRoute: defaultRoute,
            dns: dns,
            proxies: proxies,
            proxyBypassDomains: bypass,
            vpnServices: vpnServices,
            tunnelRoutes: tunnelRoutes,
            wifiPowerOn: wifiPower,
            wifiSSID: ssid,
            wifiSSIDSource: ssidSource,
            hostsSHA256: hostsHash,
            hostsContent: hostsContent
        )
    }

    public func captureDNSConfiguration() async -> DNSConfiguration? {
        let serviceOrderOutput = await command(networksetup, ["-listnetworkserviceorder"])
        let routeOutput = await command(route, ["-n", "get", "default"])
        let routeInfo = NetworkParsing.defaultRoute(routeOutput.stdout)
        let services = NetworkParsing.serviceOrder(serviceOrderOutput.stdout)
        let activeService: String?
        if let routeInterface = routeInfo.interface,
           !NetworkInterfaceInfo.isTunnelDevice(routeInterface),
           let direct = services.first(where: { $0.device == routeInterface })?.service {
            activeService = direct
        } else {
            let ipv4Routes = await command("/usr/sbin/netstat", ["-rn", "-f", "inet"]).stdout
            var interfaces: [NetworkInterfaceInfo] = []
            for item in services {
                guard let device = item.device else { continue }
                let info = await command(networksetup, ["-getinfo", item.service])
                let parsed = NetworkParsing.getInfo(info.stdout)
                interfaces.append(
                    NetworkInterfaceInfo(
                        device: device,
                        service: item.service,
                        kind: "wired",
                        ipv4: parsed.ip
                    )
                )
            }
            activeService = Self.selectActiveInterface(
                routeInterface: routeInfo.interface,
                netstatIPv4Routes: ipv4Routes,
                interfaces: interfaces
            )?.service
        }
        guard let activeService else { return nil }
        let configured = NetworkParsing.dnsServers(
            await command(networksetup, ["-getdnsservers", activeService]).stdout
        )
        let scutilOutput = await command(scutil, ["--dns"]).stdout
        let effective = NetworkParsing.effectiveDNSServers(scutilOutput)
        return DNSConfiguration(
            service: activeService,
            servers: configured.isEmpty ? effective : configured,
            isAutomatic: configured.isEmpty,
            searchDomains: parseSearchDomains(scutilOutput)
        )
    }

    public func checkProxyConnectivity(_ proxy: ProxyConfiguration, bypass: Bool) async -> CheckResult {
        let start = Date()
        guard proxy.enabled, let endpoint = proxy.endpoint else {
            return result(
                id: "proxy-\(proxy.kind.rawValue)",
                title: "\(proxy.kind.rawValue.uppercased()) 代理",
                status: .ok,
                code: "proxy-not-configured",
                summary: "未启用",
                start: start
            )
        }
        let scheme: String
        switch proxy.kind {
        case .socks: scheme = "socks5"
        case .http: scheme = "http"
        case .https: scheme = "http"
        case .pac: return result(id: "proxy-pac", title: "PAC 代理", status: .unknown, code: "proxy-pac-not-probed", summary: "PAC 已启用，需通过系统路径验证", start: start)
        }
        let args = [
            "-sS", "-m", "8", "--connect-timeout", "4", "-o", "/dev/null",
            "-w", "http=%{http_code};connect=%{time_connect};total=%{time_total}",
            "--proxy", "\(scheme)://\(endpoint)",
            "https://www.apple.com/library/test/success.html"
        ]
        let output = await command(curl, args)
        let metrics = NetworkParsing.curlMetrics(output.stdout)
        let httpCode = Int(metrics["http"] ?? "") ?? 0
        let success = output.succeeded && (200..<400).contains(httpCode)
        let status: CheckStatus = success ? .ok : .error
        let details = [
            "代理端点：\(endpoint)",
            "HTTP 状态：\(httpCode)",
            "连接耗时：\(metrics["connect"] ?? "-") 秒",
            "总耗时：\(metrics["total"] ?? "-") 秒"
        ]
        return result(
            id: "proxy-\(proxy.kind.rawValue)",
            title: "\(proxy.kind.rawValue.uppercased()) 代理",
            status: status,
            code: success ? "proxy-reachable" : "proxy-configured-but-unreachable",
            summary: success ? "代理可带出流量" : "代理已配置但无法完成 HTTPS 请求",
            details: details,
            evidence: [Evidence(command: "curl --proxy \(scheme)://\(endpoint) ...", output: redact(output.combined), note: bypass ? "本次测试显式绕过系统代理" : nil)],
            start: start
        )
    }

    public func checkDNSResolution(domain: String = "apple.com", server: String? = nil) async -> CheckResult {
        let start = Date()
        var args = ["+time=3", "+tries=1", "+short"]
        if let server { args.append("@\(server)") }
        args.append(domain)
        let output = await command(dig, args)
        let answers = output.stdout.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let success = output.succeeded && !answers.isEmpty
        return result(
            id: "dns-resolution-\(domain)",
            title: "DNS 解析",
            status: success ? .ok : .error,
            code: success ? "dns-resolution-ok" : "dns-resolution-failed",
            summary: success ? "\(domain) 解析成功" : "\(domain) 解析失败",
            details: ["解析服务器：\(server ?? "系统默认")", "返回地址：\(answers.prefix(3).joined(separator: ", "))"],
            evidence: [Evidence(command: "dig \(args.joined(separator: " "))", output: redact(output.combined))],
            start: start
        )
    }

    public func checkHTTP(url: String, proxy: ProxyConfiguration? = nil) async -> CheckResult {
        let start = Date()
        var args = [
            "-L", "-sS", "-m", "10", "--connect-timeout", "5",
            "-o", "/dev/null", "--range", "0-1024",
            "-w", "http=%{http_code};dns=%{time_namelookup};connect=%{time_connect};tls=%{time_appconnect};total=%{time_total};redirect=%{redirect_url}"
        ]
        if let proxy, proxy.enabled, let endpoint = proxy.endpoint {
            let scheme = proxy.kind == .socks ? "socks5" : "http"
            args += ["--proxy", "\(scheme)://\(endpoint)"]
        }
        args.append(url)
        let output = await command(curl, args)
        let metrics = NetworkParsing.curlMetrics(output.stdout)
        let httpCode = Int(metrics["http"] ?? "") ?? 0
        let classification = NetworkParsing.classifyHTTP(
            commandSucceeded: output.succeeded,
            statusCode: httpCode
        )
        let summary = "\(url) \(classification.summary)"
        return result(
            id: "http-\(url)",
            title: "HTTPS 连通性",
            status: classification.status,
            code: classification.code,
            summary: summary,
            details: [
                "HTTP 状态：\(httpCode)",
                "DNS：\(metrics["dns"] ?? "-") 秒",
                "连接：\(metrics["connect"] ?? "-") 秒",
                "TLS：\(metrics["tls"] ?? "-") 秒",
                "总耗时：\(metrics["total"] ?? "-") 秒",
                classification.isRepairTarget
                    ? "处置：检查链路、代理或目标服务"
                    : "处置：无需修复"
            ],
            evidence: [Evidence(command: "curl \(args.joined(separator: " "))", output: redact(output.combined))],
            start: start
        )
    }

    public func checkOverseasConnectivity() async -> CheckResult {
        let start = Date()
        let targets = [
            "https://www.google.com",
            "https://github.com"
        ]
        var details: [String] = []
        var successfulURL: String?
        for target in targets {
            let output = await command(
                curl,
                [
                    "-L", "-sS", "-m", "8", "--connect-timeout", "4",
                    "-o", "/dev/null",
                    "-w", "http=%{http_code};total=%{time_total}",
                    target
                ],
                timeout: 10
            )
            let metrics = NetworkParsing.curlMetrics(output.stdout)
            let statusCode = Int(metrics["http"] ?? "") ?? 0
            details.append("\(target)：HTTP \(statusCode)，耗时 \(metrics["total"] ?? "-") 秒")
            if output.succeeded, statusCode > 0 {
                successfulURL = target
                break
            }
        }

        let status: CheckStatus = successfulURL == nil ? .info : .ok
        return result(
            id: "overseas-connectivity",
            title: "境外连通性",
            status: status,
            code: successfulURL == nil ? "overseas-unavailable" : "overseas-reachable",
            summary: successfulURL == nil
                ? "Google/GitHub 均未连通；这是环境状态，不等于本机网络故障"
                : "境外站点可访问：\(successfulURL ?? "-")",
            details: details + [
                successfulURL == nil
                    ? "处置：如需访问境外站点，检查代理/VPN 节点；无需修改 DNS 或网卡"
                    : "处置：无需修复"
            ],
            evidence: [
                Evidence(
                    command: "curl Google/GitHub",
                    output: details.joined(separator: "\n")
                )
            ],
            start: start
        )
    }

    public func checkProxyEnvironment() -> CheckResult {
        let keys = [
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
            "http_proxy", "https_proxy", "all_proxy"
        ]
        let found = keys.compactMap { key -> String? in
            guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else {
                return nil
            }
            return "\(key)=\(redactProxyURL(value))"
        }
        return CheckResult(
            id: "proxy-environment",
            title: "代理环境变量",
            status: found.isEmpty ? .ok : .info,
            code: found.isEmpty ? "proxy-env-clear" : "proxy-env-present",
            summary: found.isEmpty ? "未设置 HTTP_PROXY / HTTPS_PROXY 等代理环境变量" : "检测到 \(found.count) 个代理环境变量",
            details: found
        )
    }

    public func checkICMP(host: String = "223.5.5.5", count: Int = 3) async -> CheckResult {
        let start = Date()
        let output = await command(ping, ["-c", "\(count)", "-W", "1000", "-q", host])
        let loss = NetworkParsing.pingLoss(output.combined) ?? 100
        let average = NetworkParsing.pingAverage(output.combined)
        let status: CheckStatus = loss >= 100 ? .error : (loss > 0 ? .warning : .ok)
        return result(
            id: "icmp-\(host)",
            title: "网络质量",
            status: status,
            code: status == .ok ? "icmp-ok" : "icmp-packet-loss",
            summary: "丢包 \(String(format: "%.1f", loss))%\(average.map { "，平均 \(String(format: "%.1f", $0)) ms" } ?? "")",
            details: ["目标：\(host)", "丢包：\(loss)%", "平均延迟：\(average.map { "\($0) ms" } ?? "不可用")"],
            evidence: [Evidence(command: "ping -c \(count) -W 1000 -q \(host)", output: redact(output.combined))],
            start: start
        )
    }

    public func checkNetworkQuality() async -> CheckResult {
        let start = Date()
        let output = await command(networkQuality, ["-s", "-M", "45"], timeout: 55)
        let hasMeasurements = output.combined.contains("Uplink capacity:")
            || output.combined.contains("Downlink capacity:")
            || output.combined.contains("Idle Latency:")
        let success = hasMeasurements
        let summary = output.stdout.components(separatedBy: .newlines)
            .filter { $0.contains("capacity") || $0.contains("Latency") || $0.contains("Responsiveness") }
            .prefix(8)
            .joined(separator: " ")
        return result(
            id: "network-quality",
            title: "网络质量测试",
            status: success ? .ok : .warning,
            code: success ? "network-quality-ok" : "network-quality-unavailable",
            summary: success ? "已完成系统 networkQuality 测试" : "系统测速未完成",
            details: summary.isEmpty ? ["未获得可读摘要"] : [summary],
            evidence: [Evidence(command: "networkQuality -s -M 45", output: redact(output.combined), note: "退出码 \(output.exitCode)，有测量摘要即视为完成")],
            start: start
        )
    }

    private func command(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10) async -> CommandOutput {
        await runner.run(executable, arguments: arguments, timeout: timeout)
    }

    private func result(
        id: String,
        title: String,
        status: CheckStatus,
        code: String,
        summary: String,
        details: [String] = [],
        evidence: [Evidence] = [],
        start: Date
    ) -> CheckResult {
        CheckResult(
            id: id,
            title: title,
            status: status,
            code: code,
            summary: summary,
            details: details,
            evidence: evidence,
            durationMilliseconds: Int(Date().timeIntervalSince(start) * 1_000)
        )
    }

    private func parseSearchDomains(_ output: String) -> [String] {
        output.components(separatedBy: .newlines)
            .filter { $0.contains("search domain") || $0.trimmingCharacters(in: .whitespaces).hasPrefix("domain") }
            .map { $0.components(separatedBy: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func parseSSID(_ output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.lowercased().contains("not associated"),
              !trimmed.lowercased().contains("error"),
              let separator = trimmed.range(of: ":") else { return nil }
        let candidate = trimmed[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? nil : candidate
    }

    private func readHosts() -> String? {
        try? String(contentsOfFile: hostsPath, encoding: .utf8)
    }

    private func redact(_ text: String) -> String {
        var redacted = text
        let patterns = [
            #"(?i)(password|passwd|token|authorization|cookie)\s*[=:]\s*\S+"#,
            #"(?i)https?://[^\s/@:]+:[^\s/@]+@"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(redacted.startIndex..., in: redacted)
                redacted = regex.stringByReplacingMatches(in: redacted, range: range, withTemplate: "[REDACTED]")
            }
        }
        return String(redacted.prefix(2_000))
    }

    private func redactProxyURL(_ value: String) -> String {
        guard var components = URLComponents(string: value) else { return "[已设置]" }
        components.user = nil
        components.password = nil
        return components.string ?? "[已设置]"
    }
}
