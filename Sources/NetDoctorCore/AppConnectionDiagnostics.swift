import Foundation
import Network

public enum AppDiagnosticError: LocalizedError {
    case invalidURL

    public var errorDescription: String? {
        switch self {
        case .invalidURL: "请输入有效的 HTTPS 域名或 URL"
        }
    }
}

public struct AppProxyRoute: Sendable {
    public var source: String
    public var proxy: ProxyConfiguration?
    public var environment: [AppProxyEnvironmentEntry]

    public init(
        source: String,
        proxy: ProxyConfiguration?,
        environment: [AppProxyEnvironmentEntry]
    ) {
        self.source = source
        self.proxy = proxy
        self.environment = environment
    }
}

public enum AppProxyRouteResolver {
    public static func resolve(
        kind: AppDiagnosticKind,
        snapshot: NetworkSnapshot,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppProxyRoute {
        let entries = kind.proxyEnvironmentKeys.compactMap { key -> AppProxyEnvironmentEntry? in
            guard let value = environment[key], !value.isEmpty else { return nil }
            return AppProxyEnvironmentEntry(key: key, value: redactProxy(value))
        }

        if let proxy = proxyFromEnvironment(kind: kind, entries: entries) {
            return AppProxyRoute(source: "应用代理环境变量", proxy: proxy, environment: entries)
        }
        if let proxy = snapshot.proxies.first(where: { $0.enabled && $0.kind != .pac }) {
            return AppProxyRoute(source: "系统代理", proxy: proxy, environment: entries)
        }
        if snapshot.proxies.contains(where: { $0.enabled && $0.kind == .pac }) {
            return AppProxyRoute(source: "系统 PAC", proxy: nil, environment: entries)
        }
        return AppProxyRoute(source: "直连", proxy: nil, environment: entries)
    }

    private static func proxyFromEnvironment(
        kind: AppDiagnosticKind,
        entries: [AppProxyEnvironmentEntry]
    ) -> ProxyConfiguration? {
        guard kind != .browser, kind != .wechat else { return nil }
        let keys = kind == .git
            ? ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
            : ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"]
        guard let entry = keys.compactMap({ key in entries.first(where: { $0.key == key }) }).first,
              let parsed = parseProxy(entry.value) else { return nil }
        return parsed
    }

    public static func parseProxy(_ value: String) -> ProxyConfiguration? {
        let raw = value.contains("://") ? value : "http://\(value)"
        guard let components = URLComponents(string: raw),
              let host = components.host,
              let port = components.port else { return nil }
        let kind: ProxyConfiguration.Kind = components.scheme?.hasPrefix("socks") == true ? .socks : .https
        return ProxyConfiguration(
            kind: kind,
            enabled: true,
            server: host,
            port: port,
            authenticated: components.user != nil
        )
    }

    private static func redactProxy(_ value: String) -> String {
        guard var components = URLComponents(string: value.contains("://") ? value : "http://\(value)") else {
            return "[已设置]"
        }
        components.user = nil
        components.password = nil
        return components.string ?? "[已设置]"
    }
}

public enum AppTargetURL {
    public static func normalized(_ raw: String, kind: AppDiagnosticKind) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if trimmed.isEmpty {
            candidate = kind.defaultURL
        } else if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "https://\(trimmed)"
        }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            throw AppDiagnosticError.invalidURL
        }
        return candidate
    }
}

public final class AppConnectionDiagnosticService: @unchecked Sendable {
    private let runner: CommandRunning
    private let curl = "/usr/bin/curl"

    public init(runner: CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func diagnose(
        kind: AppDiagnosticKind,
        rawTarget: String,
        snapshot: NetworkSnapshot,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> AppConnectionDiagnosis {
        let target = try AppTargetURL.normalized(rawTarget, kind: kind)
        let route = AppProxyRouteResolver.resolve(kind: kind, snapshot: snapshot, environment: environment)
        let pacEnabled = route.proxy == nil && snapshot.proxies.contains { $0.enabled && $0.kind == .pac }
        let proxyProbe = pacEnabled ? ProbeResult(error: "PAC 已启用，无法由单个代理端点代表；请参考直连路径和系统代理摘要。") : await probe(target: target, proxy: route.proxy)
        let directProbe = route.proxy == nil && !pacEnabled ? proxyProbe : await probe(target: target, proxy: nil)
        let verdict = classify(
            route: route,
            proxyProbe: proxyProbe,
            directProbe: directProbe
        )
        return AppConnectionDiagnosis(
            kind: kind,
            targetURL: target,
            appProxyEntries: route.environment,
            systemProxySummary: systemProxySummary(snapshot, route: route),
            vpnSummary: vpnSummary(snapshot),
            dnsAddresses: snapshot.dns.servers,
            proxyHTTPCode: proxyProbe.httpCode,
            proxyTotalSeconds: proxyProbe.totalSeconds,
            directHTTPCode: directProbe.httpCode,
            directTotalSeconds: directProbe.totalSeconds,
            proxyError: proxyProbe.error,
            directError: directProbe.error,
            verdict: verdict.title,
            explanation: verdict.explanation,
            evidence: [
                Evidence(
                    command: route.proxy.map { "curl --proxy \($0.endpoint ?? "-") \(target)" } ?? "curl \(target)",
                    output: "代理路径：HTTP \(proxyProbe.httpCode.map(String.init) ?? "-") \(proxyProbe.error ?? "")"
                ),
                Evidence(
                    command: "curl \(target)",
                    output: "直连路径：HTTP \(directProbe.httpCode.map(String.init) ?? "-") \(directProbe.error ?? "")"
                )
            ]
        )
    }

    public func diagnoseStream(
        kind: AppDiagnosticKind,
        rawTarget: String,
        snapshot: NetworkSnapshot,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AsyncStream<AppConnectionDiagnosticEvent> {
        AsyncStream { continuation in
            Task {
                do {
                    let target = try AppTargetURL.normalized(rawTarget, kind: kind)
                    let route = AppProxyRouteResolver.resolve(kind: kind, snapshot: snapshot, environment: environment)
                    let pacEnabled = route.proxy == nil && snapshot.proxies.contains { $0.enabled && $0.kind == .pac }
                    continuation.yield(.activity(DiagnosticActivity(id: "route-done", title: "代理路径解析", detail: route.source, stage: .completed, durationMilliseconds: 0)))
                    let proxyStarted = Date()
                    continuation.yield(.activity(DiagnosticActivity(id: "proxy-start", title: "应用代理路径", detail: pacEnabled ? "PAC 已启用，不能由单个代理端点代表" : "正在请求 \(target)", stage: .running)))
                    let proxyProbe = pacEnabled ? ProbeResult(error: "PAC 已启用，无法由单个代理端点代表；请参考直连路径和系统代理摘要。") : await probe(target: target, proxy: route.proxy)
                    let proxyElapsed = DiagnosticTiming.milliseconds(since: proxyStarted)
                    continuation.yield(.activity(DiagnosticActivity(id: "proxy-done", title: "应用代理路径", detail: "HTTP \(proxyProbe.httpCode.map(String.init) ?? "-") \(proxyProbe.error ?? "")", stage: proxyProbe.isServerReached ? .completed : .failed, durationMilliseconds: proxyElapsed)))
                    let directStarted = Date()
                    continuation.yield(.activity(DiagnosticActivity(id: "direct-start", title: "直连路径", detail: route.proxy == nil && !pacEnabled ? "复用同一直连请求" : "正在绕过代理请求目标", stage: .running)))
                    let directProbe = route.proxy == nil && !pacEnabled ? proxyProbe : await probe(target: target, proxy: nil)
                    let directElapsed = DiagnosticTiming.milliseconds(since: directStarted)
                    continuation.yield(.activity(DiagnosticActivity(id: "direct-done", title: "直连路径", detail: "HTTP \(directProbe.httpCode.map(String.init) ?? "-") \(directProbe.error ?? "")", stage: directProbe.isServerReached ? .completed : .failed, durationMilliseconds: directElapsed)))
                    let verdict = classify(route: route, proxyProbe: proxyProbe, directProbe: directProbe)
                    continuation.yield(.finished(AppConnectionDiagnosis(
                        kind: kind,
                        targetURL: target,
                        appProxyEntries: route.environment,
                        systemProxySummary: systemProxySummary(snapshot, route: route),
                        vpnSummary: vpnSummary(snapshot),
                        dnsAddresses: snapshot.dns.servers,
                        proxyHTTPCode: proxyProbe.httpCode,
                        proxyTotalSeconds: proxyProbe.totalSeconds,
                        directHTTPCode: directProbe.httpCode,
                        directTotalSeconds: directProbe.totalSeconds,
                        proxyError: proxyProbe.error,
                        directError: directProbe.error,
                        verdict: verdict.title,
                        explanation: verdict.explanation
                    )))
                } catch {
                    continuation.yield(.activity(DiagnosticActivity(id: "error", title: "输入或目标无效", detail: error.localizedDescription, stage: .failed)))
                    continuation.yield(.failed("应用诊断失败：\(error.localizedDescription)"))
                }
                continuation.finish()
            }
        }
    }

    private func probe(target: String, proxy: ProxyConfiguration?) async -> ProbeResult {
        var args = [
            "-L", "-sS", "-m", "10", "--connect-timeout", "5",
            "-o", "/dev/null", "--range", "0-1024",
            "-w", "http=%{http_code};connect=%{time_connect};total=%{time_total}"
        ]
        if let proxy, proxy.enabled, let endpoint = proxy.endpoint {
            let scheme = proxy.kind == .socks ? "socks5h" : "http"
            args += ["--proxy", "\(scheme)://\(endpoint)"]
        }
        args.append(target)
        let output = await runner.run(curl, arguments: args, timeout: 14)
        let metrics = NetworkParsing.curlMetrics(output.stdout)
        let code = Int(metrics["http"] ?? "") ?? 0
        let error = output.succeeded || code > 0
            ? nil
            : redactError(output.combined)
        return ProbeResult(
            httpCode: code > 0 ? code : nil,
            totalSeconds: Double(metrics["total"] ?? ""),
            error: error
        )
    }

    private func classify(route: AppProxyRoute, proxyProbe: ProbeResult, directProbe: ProbeResult) -> (title: String, explanation: String) {
        let proxyOK = proxyProbe.isServerReached
        let directOK = directProbe.isServerReached
        if route.source == "系统 PAC" {
            return directOK
                ? ("直连路径可达，PAC 路径需浏览器复核", "PAC 可能按目标选择不同代理；当前命令无法代表浏览器的 PAC 决策，不能据此判定 PAC 正常。")
                : ("直连路径失败，PAC 路径需浏览器复核", "直连请求失败；PAC 可能选择其他代理，需在目标浏览器或应用中复核。")
        }
        if route.proxy == nil {
            return directOK
                ? ("目标服务可达", "应用按直连路径访问；请求已到达目标服务器。")
                : ("目标服务或直连链路失败", "未检测到应用/系统代理，直连请求失败；优先检查目标域名、服务状态或本机链路。")
        }
        if proxyOK {
            return ("应用代理链路可用", "请求经 \(route.source) 到达目标服务器。")
        }
        if directOK {
            return ("应用代理或代理节点问题", "代理路径失败，但直连可达；问题集中在 \(route.source) 或其代理节点，不是目标服务。")
        }
        return ("代理链路与目标均不可达", "代理路径和直连路径都失败；先检查代理节点/系统代理，再检查目标服务。")
    }

    private func systemProxySummary(_ snapshot: NetworkSnapshot, route: AppProxyRoute) -> String {
        let enabled = snapshot.proxies.filter(\.enabled)
        let summary = enabled.isEmpty ? "未启用" : enabled.map { proxy in
            proxy.kind == .pac ? "PAC:\(proxy.pacURL ?? "-")" : "\(proxy.kind.rawValue):\(proxy.endpoint ?? "-")"
        }.joined(separator: "、")
        return route.source == "系统 PAC" ? "\(summary)；本次已单独测试直连路径" : summary
    }

    private func vpnSummary(_ snapshot: NetworkSnapshot) -> String {
        var connected = snapshot.vpnServices.filter(\.connected).map(\.name)
        if snapshot.tunnelRoutes?.hasActiveTunnel == true { connected.append("活动隧道") }
        return connected.isEmpty ? "未连接" : connected.joined(separator: "、")
    }

    private func redactError(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(400))
    }

    private struct ProbeResult {
        var httpCode: Int?
        var totalSeconds: Double?
        var error: String?

        var isServerReached: Bool {
            httpCode != nil
        }
    }
}

public final class ProxyNodeDiagnosticService: @unchecked Sendable {
    private let runner: CommandRunning
    private let curl = "/usr/bin/curl"
    private let ps = "/bin/ps"

    public init(runner: CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func diagnose(snapshot: NetworkSnapshot) async -> ProxyNodeDiagnosis {
        let started = Date()
        var stageDurations: [String: Int] = [:]
        let portStarted = Date()
        let ports = await checkPorts(snapshot: snapshot)
        stageDurations["代理端口"] = DiagnosticTiming.milliseconds(since: portStarted)
        let clientStarted = Date()
        let clients = await detectClients(snapshot: snapshot)
        stageDurations["VPN 客户端"] = DiagnosticTiming.milliseconds(since: clientStarted)
        let exitStarted = Date()
        let exitInfo = await exitInfo()
        stageDurations["直连出口"] = DiagnosticTiming.milliseconds(since: exitStarted)
        let proxyExitStarted = Date()
        let proxiedExitInfo = await proxiedExitInfo(ports: ports)
        stageDurations["代理出口"] = DiagnosticTiming.milliseconds(since: proxyExitStarted)
        let overseasStarted = Date()
        let overseas = await checkOverseasConnectivity()
        stageDurations["境外连通"] = DiagnosticTiming.milliseconds(since: overseasStarted)
        let proxiedOverseasStarted = Date()
        let proxiedOverseasReachable = proxiedExitInfo.ip == nil ? false : await checkOverseasViaWorkingProxy(ports: ports)
        stageDurations["代理境外连通"] = DiagnosticTiming.milliseconds(since: proxiedOverseasStarted)
        let connectedClients = clients.filter(\.vpnConnected)
        let connectedServiceNames = Set(snapshot.vpnServices.filter(\.connected).map(\.name))
        let anyVPNConnected = !connectedClients.isEmpty || !connectedServiceNames.isEmpty
        let connectedNames = connectedServiceNames.union(connectedClients.map(\.name))
        let tunnelInfo = snapshot.tunnelRoutes ?? TunnelRouteInfo(
            interfaces: snapshot.activeDevice?.hasPrefix("utun") == true ? [snapshot.activeDevice!] : [],
            hasDefaultRoute: snapshot.activeDevice?.hasPrefix("utun") == true
        )
        let tunnelActive = tunnelInfo.hasActiveTunnel
        let dnsLeak = Self.evaluateDNSLeak(
            snapshot: snapshot,
            anyVPNConnected: anyVPNConnected,
            hasWorkingLocalProxy: proxiedExitInfo.ip != nil
        )
        let vpn = vpnSummary(snapshot, clients: clients)
        let shadowrocket = clients.first { $0.name == "Shadowrocket" } ?? VPNClientDiagnosis(
            id: "Shadowrocket", name: "Shadowrocket", installed: false, running: false,
            serviceRegistered: false, vpnConnected: false, tunnelRunning: false,
            summary: "未安装或未发现", detail: ""
        )
        let ruleHits = ruleHits(snapshot: snapshot, ports: ports, clients: clients, tunnelInfo: tunnelInfo)
        let verdict: String
        let explanation: String
        let reachable = ports.filter(\.reachable)
        if anyVPNConnected || tunnelActive {
            let names = connectedNames.sorted().joined(separator: "、")
            verdict = "检测到 VPN 连接：\(names.isEmpty ? "系统隧道" : names)"
            explanation = "VPN 服务和路由是独立证据；节点是否可用仍需查看境外站点探测。主程序运行本身不代表 VPN 已连接。"
        } else if proxiedExitInfo.ip != nil {
            verdict = "本地代理可用，未检测到 VPN 隧道"
            explanation = proxiedOverseasReachable
                ? "已有本地代理完成境外 HTTPS 请求；它与系统 VPN 是两种不同的连接方式。"
                : "本地代理可以转发请求，但境外目标仍不可达；可能是内网转发或节点不可用，不等于翻墙节点正常。"
        } else if !reachable.isEmpty {
            verdict = "代理端口监听，但真实代理请求失败"
            explanation = "端口可达不等于代理可用；请检查该端口的协议、客户端节点和代理规则。"
        } else {
            let running = clients.filter { $0.running || $0.tunnelRunning }.map(\.name)
            verdict = running.isEmpty ? "未发现运行中的 VPN 或可用代理" : "客户端运行中，但 VPN 未连接"
            explanation = running.isEmpty
                ? "未发现常见代理端口、已连接 VPN 服务或活动隧道路由。"
                : "\(running.joined(separator: "、")) 仅主程序或相关扩展在运行；没有已连接 VPN 的证据，请到客户端中开启 VPN 并检查节点。"
        }
        return ProxyNodeDiagnosis(
            portChecks: ports,
            exitInfo: exitInfo,
            proxiedExitInfo: proxiedExitInfo,
            dnsLeak: dnsLeak,
            vpnSummary: vpn,
            tunnelActive: tunnelActive,
            tunnelSummary: tunnelInfo.summary,
            vpnClients: clients,
            overseasSummary: overseas.summary,
            overseasReachable: overseas.reachable,
            proxiedOverseasReachable: proxiedOverseasReachable,
            durationMilliseconds: DiagnosticTiming.milliseconds(since: started),
            stageDurations: stageDurations,
            shadowrocketStatus: shadowrocket.summary,
            shadowrocketRunning: shadowrocket.running,
            shadowrocketInstalled: shadowrocket.installed,
            shadowrocketVPNConnected: shadowrocket.vpnConnected,
            ruleHits: ruleHits,
            verdict: verdict,
            explanation: explanation,
            evidence: [
                Evidence(command: "nc -z 127.0.0.1 <port>", output: ports.map { "\($0.host):\($0.port) \($0.reachable ? "可达" : "不可达")" }.joined(separator: "\n")),
                Evidence(command: "scutil --nc list + netstat -rn", output: "\(vpn)；\(tunnelInfo.summary)"),
                Evidence(command: "curl --noproxy '*' ipinfo.io/json", output: exitInfo.ip ?? exitInfo.error ?? "-"),
                Evidence(command: "curl --proxy <reachable-port> ipinfo.io/json", output: proxiedExitInfo.ip ?? proxiedExitInfo.error ?? "-"),
                Evidence(command: "ps -ax -o pid=,comm=", output: clients.filter { $0.installed || $0.running }.map { "\($0.name)：\($0.summary)" }.joined(separator: "\n"))
            ]
        )
    }

    public func diagnoseStream(snapshot: NetworkSnapshot) -> AsyncStream<ProxyNodeDiagnosticEvent> {
        AsyncStream { continuation in
            Task {
                let started = Date()
                var durations: [String: Int] = [:]
                func measure<T>(_ title: String, operation: () async -> T) async -> T {
                    continuation.yield(.activity(DiagnosticActivity(id: "\(title)-start", title: title, detail: "正在检查", stage: .running)))
                    let stageStarted = Date()
                    let result = await operation()
                    let elapsed = DiagnosticTiming.milliseconds(since: stageStarted)
                    durations[title] = elapsed
                    continuation.yield(.activity(DiagnosticActivity(id: "\(title)-done", title: title, detail: "检查完成", stage: .completed, durationMilliseconds: elapsed)))
                    return result
                }
                let ports = await measure("代理端口") { await self.checkPorts(snapshot: snapshot) }
                    for port in ports {
                        continuation.yield(.activity(DiagnosticActivity(id: "port-\(port.id)", title: "\(port.label) \(port.host):\(port.port)", detail: port.reachable ? "端口可达" : "端口不可达", stage: port.reachable ? .completed : .failed, durationMilliseconds: port.durationMilliseconds)))
                    }
                    let clients = await measure("VPN 客户端") { await self.detectClients(snapshot: snapshot) }
                    for client in clients where client.installed || client.running || client.vpnConnected {
                        continuation.yield(.activity(DiagnosticActivity(id: "client-\(client.id)", title: client.name, detail: client.summary, stage: client.vpnConnected ? .completed : .running, durationMilliseconds: durations["VPN 客户端"])))
                    }
                    let exitInfo = await measure("直连出口") { await self.exitInfo() }
                    continuation.yield(.activity(DiagnosticActivity(id: "direct-exit", title: "直连出口", detail: exitInfo.ip ?? exitInfo.error ?? "不可用", stage: exitInfo.ip == nil ? .failed : .completed, durationMilliseconds: durations["直连出口"])))
                    let proxiedExitInfo = await measure("代理出口") { await self.proxiedExitInfo(ports: ports) }
                    continuation.yield(.activity(DiagnosticActivity(id: "proxy-exit", title: "代理出口", detail: proxiedExitInfo.ip ?? proxiedExitInfo.error ?? "不可用", stage: proxiedExitInfo.ip == nil ? .failed : .completed, durationMilliseconds: durations["代理出口"])))
                    let overseas = await measure("境外连通") { await self.checkOverseasConnectivity() }
                    continuation.yield(.activity(DiagnosticActivity(id: "overseas", title: "境外连通", detail: overseas.summary, stage: overseas.reachable ? .completed : .failed, durationMilliseconds: durations["境外连通"])))
                    let proxiedOverseasReachable = await measure("代理境外连通") { proxiedExitInfo.ip == nil ? false : await self.checkOverseasViaWorkingProxy(ports: ports) }
                    continuation.yield(.activity(DiagnosticActivity(id: "proxy-overseas", title: "代理境外连通", detail: proxiedOverseasReachable ? "可到达" : "未连通或未检测", stage: proxiedOverseasReachable ? .completed : .failed, durationMilliseconds: durations["代理境外连通"])))
                    let connectedClients = clients.filter(\.vpnConnected)
                    let connectedServiceNames = Set(snapshot.vpnServices.filter(\.connected).map(\.name))
                    let anyVPNConnected = !connectedClients.isEmpty || !connectedServiceNames.isEmpty
                    let connectedNames = connectedServiceNames.union(connectedClients.map(\.name))
                    let tunnelInfo = snapshot.tunnelRoutes ?? TunnelRouteInfo()
                    let dnsLeak = Self.evaluateDNSLeak(snapshot: snapshot, anyVPNConnected: anyVPNConnected, hasWorkingLocalProxy: proxiedExitInfo.ip != nil)
                    let shadowrocket = clients.first { $0.name == "Shadowrocket" } ?? VPNClientDiagnosis(id: "Shadowrocket", name: "Shadowrocket", installed: false, running: false, serviceRegistered: false, vpnConnected: false, tunnelRunning: false, summary: "未安装或未发现", detail: "")
                    let reachable = ports.filter(\.reachable)
                    let verdict: String
                    let explanation: String
                    if anyVPNConnected || tunnelInfo.hasActiveTunnel {
                        verdict = "检测到 VPN 连接：\(connectedNames.isEmpty ? "系统隧道" : connectedNames.sorted().joined(separator: "、"))"
                        explanation = "VPN 服务和路由是独立证据；节点是否可用仍需查看境外站点探测。"
                    } else if proxiedExitInfo.ip != nil {
                        verdict = "本地代理可用，未检测到 VPN 隧道"
                        explanation = proxiedOverseasReachable ? "已有本地代理完成境外 HTTPS 请求。" : "本地代理可以转发请求，但境外目标仍不可达；可能是内网转发或节点不可用。"
                    } else if !reachable.isEmpty {
                        verdict = "代理端口监听，但真实代理请求失败"
                        explanation = "端口可达不等于代理可用；请检查协议、客户端节点和代理规则。"
                    } else {
                        let running = clients.filter { $0.running || $0.tunnelRunning }.map(\.name)
                        verdict = running.isEmpty ? "未发现运行中的 VPN 或可用代理" : "客户端运行中，但 VPN 未连接"
                        explanation = running.isEmpty ? "未发现常见代理端口、已连接 VPN 服务或活动隧道路由。" : "\(running.joined(separator: "、")) 仅程序或扩展运行；请开启 VPN 并检查节点。"
                    }
                    let diagnosis = ProxyNodeDiagnosis(
                        portChecks: ports,
                        exitInfo: exitInfo,
                        proxiedExitInfo: proxiedExitInfo,
                        dnsLeak: dnsLeak,
                        vpnSummary: vpnSummary(snapshot, clients: clients),
                        tunnelActive: tunnelInfo.hasActiveTunnel,
                        tunnelSummary: tunnelInfo.summary,
                        vpnClients: clients,
                        overseasSummary: overseas.summary,
                        overseasReachable: overseas.reachable,
                        proxiedOverseasReachable: proxiedOverseasReachable,
                        durationMilliseconds: DiagnosticTiming.milliseconds(since: started),
                        stageDurations: durations,
                        shadowrocketStatus: shadowrocket.summary,
                        shadowrocketRunning: shadowrocket.running,
                        shadowrocketInstalled: shadowrocket.installed,
                        shadowrocketVPNConnected: shadowrocket.vpnConnected,
                        ruleHits: ruleHits(snapshot: snapshot, ports: ports, clients: clients, tunnelInfo: tunnelInfo),
                        verdict: verdict,
                        explanation: explanation
                    )
                    continuation.yield(.finished(diagnosis))
                continuation.finish()
            }
        }
    }

    public func detectClients(snapshot: NetworkSnapshot) async -> [VPNClientDiagnosis] {
        let processes = await runner.run(ps, arguments: ["-ax", "-o", "pid=,comm="], timeout: 3)
        let installed = Set(VPNClientCatalog.profiles.flatMap(\.appNames).filter { name in
            FileManager.default.fileExists(atPath: "/Applications/\(name).app")
                || FileManager.default.fileExists(atPath: "\(NSHomeDirectory())/Applications/\(name).app")
        })
        return VPNClientStatusBuilder.detect(
            processList: processes.stdout,
            services: snapshot.vpnServices,
            installedApplications: installed
        )
    }

    private func checkOverseasConnectivity() async -> (reachable: Bool, summary: String) {
        var results: [String] = []
        for target in ["https://www.google.com", "https://github.com"] {
            let output = await runner.run(
                curl,
                arguments: [
                    "-L", "-sS", "-m", "8", "--connect-timeout", "4", "-o", "/dev/null",
                    "-w", "http=%{http_code};total=%{time_total}", target
                ],
                timeout: 10
            )
            let metrics = NetworkParsing.curlMetrics(output.stdout)
            let code = Int(metrics["http"] ?? "") ?? 0
            let reachable = output.succeeded && code > 0
            results.append("\(target)：\(reachable ? "HTTP \(code)" : "连接失败")")
            if reachable { return (true, results.joined(separator: "；")) }
        }
        return (false, results.joined(separator: "；") + "。VPN 未连接或节点不可用时会出现此结果，不能仅据此判断网卡故障。")
    }

    private func checkOverseasViaWorkingProxy(ports: [ProxyPortCheck]) async -> Bool {
        for check in ports where check.reachable {
            let schemes = check.label.lowercased().contains("socks") ? ["socks5h"] : ["http", "socks5h"]
            for scheme in schemes {
                let output = await runner.run(
                    curl,
                    arguments: [
                        "-L", "-sS", "-m", "6", "--connect-timeout", "3", "--noproxy", "",
                        "--proxy", "\(scheme)://\(check.host):\(check.port)", "-o", "/dev/null",
                        "-w", "http=%{http_code}", "https://www.google.com"
                    ],
                    timeout: 8
                )
                if output.succeeded, Int(NetworkParsing.curlMetrics(output.stdout)["http"] ?? "") ?? 0 > 0 {
                    return true
                }
            }
        }
        return false
    }

    private func checkPorts(snapshot: NetworkSnapshot) async -> [ProxyPortCheck] {
        var candidates: [(String, String, Int)] = [
            ("Clash HTTP", "127.0.0.1", 7890),
            ("Clash SOCKS", "127.0.0.1", 7891),
            ("通用 SOCKS", "127.0.0.1", 1080),
            ("Surge HTTP", "127.0.0.1", 6152),
            ("Surge SOCKS", "127.0.0.1", 6153),
            ("Surge Web", "127.0.0.1", 8888),
            ("V2Ray HTTP", "127.0.0.1", 1087),
            ("V2Ray SOCKS", "127.0.0.1", 1086),
            ("Shadowrocket", "127.0.0.1", 1082),
            ("frpc SOCKS", "127.0.0.1", 12080)
        ]
        for proxy in snapshot.proxies where proxy.enabled {
            guard let server = proxy.server, let port = proxy.port,
                  !candidates.contains(where: { $0.1 == server && $0.2 == port }) else { continue }
            candidates.append((proxy.kind.rawValue, server, port))
        }
        return await withTaskGroup(of: ProxyPortCheck.self, returning: [ProxyPortCheck].self) { group in
            for (label, host, port) in candidates {
                group.addTask {
                    let result = await self.probePort(host: host, port: port)
                    return ProxyPortCheck(
                        id: "\(host):\(port)",
                        label: label,
                        host: host,
                        port: port,
                        reachable: result.reachable,
                        latencyMilliseconds: result.latency,
                        error: result.error,
                        durationMilliseconds: result.duration
                    )
                }
            }
            var checks: [ProxyPortCheck] = []
            for await check in group { checks.append(check) }
            return candidates.compactMap { candidate in
                checks.first { $0.host == candidate.1 && $0.port == candidate.2 }
            }
        }
    }

    private func probePort(host: String, port: Int) async -> (reachable: Bool, latency: Int?, error: String?, duration: Int) {
        let started = Date()
        let host = NWEndpoint.Host(host)
        let connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        let queue = DispatchQueue(label: "NetDoctor.ProxyPort.\(port)")
        return await withCheckedContinuation { continuation in
            let gate = PortProbeGate(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.resume((true, DiagnosticTiming.milliseconds(since: started), nil, DiagnosticTiming.milliseconds(since: started)))
                    connection.cancel()
                case .failed(let error):
                    gate.resume((false, nil, error.localizedDescription, DiagnosticTiming.milliseconds(since: started)))
                    connection.cancel()
                case .waiting(let error):
                    gate.resume((false, nil, error.localizedDescription, DiagnosticTiming.milliseconds(since: started)))
                    connection.cancel()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1.5) {
                gate.resume((false, nil, "连接超时", DiagnosticTiming.milliseconds(since: started)))
                connection.cancel()
            }
        }
    }

    private func proxiedExitInfo(ports: [ProxyPortCheck]) async -> ProxyExitInfo {
        for check in ports where check.reachable {
            let label = check.label.lowercased()
            let schemes = label.contains("socks") ? ["socks5h"] : ["http", "socks5h"]
            for scheme in schemes {
                let output = await runner.run(
                    curl,
                    arguments: [
                        "-sS", "-m", "8", "--connect-timeout", "4", "--noproxy", "",
                        "--proxy", "\(scheme)://\(check.host):\(check.port)", "https://ipinfo.io/json"
                    ],
                    timeout: 10
                )
                guard output.succeeded,
                      let data = output.stdout.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["ip"] is String else { continue }
                return ProxyExitInfo(
                    ip: object["ip"] as? String,
                    country: object["country"] as? String,
                    provider: "\(object["org"] as? String ?? "-") · \(check.label) · \(scheme)"
                )
            }
        }
        return ProxyExitInfo(error: ports.contains(where: \.reachable) ? "监听端口均未通过 HTTP/SOCKS 真实请求" : "没有可完成 HTTPS 请求的本地代理端口")
    }

    private func exitInfo() async -> ProxyExitInfo {
        let output = await runner.run(
            curl,
            arguments: ["-sS", "-m", "8", "--connect-timeout", "4", "--noproxy", "*", "https://ipinfo.io/json"],
            timeout: 10
        )
        guard output.succeeded,
              let data = output.stdout.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ProxyExitInfo(error: String(output.combined.prefix(300)))
        }
        return ProxyExitInfo(
            ip: object["ip"] as? String,
            country: object["country"] as? String,
            provider: object["org"] as? String
        )
    }

    public static func evaluateDNSLeak(
        snapshot: NetworkSnapshot,
        anyVPNConnected: Bool,
        hasWorkingLocalProxy: Bool
    ) -> DNSLeakCheck {
        let addresses = snapshot.dns.servers
        let local = addresses.filter { address in
            guard let ip = IPv4Address(address) else { return false }
            let bytes = Array(ip.rawValue)
            guard bytes.count == 4 else { return false }
            return bytes[0] == 10 || bytes[0] == 127
                || (bytes[0] == 192 && bytes[1] == 168)
                || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 169 && bytes[1] == 254)
        }
        if !anyVPNConnected && !hasWorkingLocalProxy {
            return DNSLeakCheck(
                resolverAddresses: addresses,
                possibleLeak: false,
                detail: "VPN/代理未连接，当前是直连 DNS；局域网 DNS 属于常见配置，不按 DNS 泄漏处理。"
            )
        }
        if local.isEmpty {
            return DNSLeakCheck(
                resolverAddresses: addresses,
                possibleLeak: false,
                detail: "系统 DNS 未发现明显局域网地址；公共 DNS 不等于无泄漏，仍需结合客户端 DNS 规则确认。"
            )
        }
        return DNSLeakCheck(
            resolverAddresses: addresses,
            possibleLeak: true,
            detail: "检测到局域网 DNS \(local.joined(separator: "、"))；如果代理应接管 DNS，这可能是泄漏风险。"
        )
    }

    private func vpnSummary(_ snapshot: NetworkSnapshot, clients: [VPNClientDiagnosis]) -> String {
        var connected = Set(snapshot.vpnServices.filter(\.connected).map(\.name))
        connected.formUnion(clients.filter(\.vpnConnected).map(\.name))
        return connected.isEmpty ? "未连接" : connected.sorted().joined(separator: "、")
    }

    private func ruleHits(
        snapshot: NetworkSnapshot,
        ports: [ProxyPortCheck],
        clients: [VPNClientDiagnosis],
        tunnelInfo: TunnelRouteInfo
    ) -> [String] {
        var hits: [String] = []
        for client in clients where client.installed || client.running || client.vpnConnected {
            hits.append("\(client.name)：\(client.summary)")
        }
        hits.append("VPN 路由：\(tunnelInfo.summary)")
        for port in ports where port.reachable {
            hits.append("本地代理：\(port.host):\(port.port)")
        }
        if snapshot.proxyBypassDomains.isEmpty {
            hits.append("系统代理绕过列表：空")
        } else {
            hits.append("系统代理绕过：\(snapshot.proxyBypassDomains.prefix(4).joined(separator: "、"))")
        }
        return hits
    }
}

private final class PortProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<(reachable: Bool, latency: Int?, error: String?, duration: Int), Never>

    init(_ continuation: CheckedContinuation<(reachable: Bool, latency: Int?, error: String?, duration: Int), Never>) {
        self.continuation = continuation
    }

    func resume(_ result: (reachable: Bool, latency: Int?, error: String?, duration: Int)) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(returning: result)
    }
}
