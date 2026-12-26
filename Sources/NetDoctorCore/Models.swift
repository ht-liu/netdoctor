import Foundation

public enum CheckStatus: String, Codable, CaseIterable, Sendable {
    case ok
    case warning
    case error
    case info
    case unknown
    case skipped
}

public enum RiskLevel: String, Codable, Comparable, Sendable {
    case readOnly
    case low
    case high

    private var rank: Int {
        switch self {
        case .readOnly: 0
        case .low: 1
        case .high: 2
        }
    }

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct Evidence: Codable, Hashable, Sendable {
    public var command: String?
    public var output: String?
    public var note: String?

    public init(command: String? = nil, output: String? = nil, note: String? = nil) {
        self.command = command
        self.output = output
        self.note = note
    }
}

public struct CheckResult: Codable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var status: CheckStatus
    public var code: String
    public var summary: String
    public var details: [String]
    public var evidence: [Evidence]
    public var measuredAt: Date
    public var durationMilliseconds: Int?

    public init(
        id: String,
        title: String,
        status: CheckStatus,
        code: String,
        summary: String,
        details: [String] = [],
        evidence: [Evidence] = [],
        measuredAt: Date = Date(),
        durationMilliseconds: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.code = code
        self.summary = summary
        self.details = details
        self.evidence = evidence
        self.measuredAt = measuredAt
        self.durationMilliseconds = durationMilliseconds
    }
}

public struct NetworkInterfaceInfo: Codable, Hashable, Sendable {
    public var device: String
    public var service: String?
    public var kind: String
    public var configMethod: String?
    public var dhcpState: String?
    public var ipv4: String?
    public var subnetMask: String?
    public var router: String?
    public var macAddress: String?
    public var isDefaultRoute: Bool

    public init(
        device: String,
        service: String? = nil,
        kind: String,
        configMethod: String? = nil,
        dhcpState: String? = nil,
        ipv4: String? = nil,
        subnetMask: String? = nil,
        router: String? = nil,
        macAddress: String? = nil,
        isDefaultRoute: Bool = false
    ) {
        self.device = device
        self.service = service
        self.kind = kind
        self.configMethod = configMethod
        self.dhcpState = dhcpState
        self.ipv4 = ipv4
        self.subnetMask = subnetMask
        self.router = router
        self.macAddress = macAddress
        self.isDefaultRoute = isDefaultRoute
    }
}

public extension NetworkInterfaceInfo {
    /// VPN、隧道类虚拟接口不支持 DHCP 续租，也不应作为用户网络概览里的活动网卡。
    static func isTunnelDevice(_ device: String) -> Bool {
        let prefixes = ["utun", "ipsec", "ppp", "tun", "tap", "feth", "gif", "stf"]
        return prefixes.contains { device.hasPrefix($0) }
    }
}

public struct DNSConfiguration: Codable, Hashable, Sendable {
    public var service: String?
    public var servers: [String]
    public var isAutomatic: Bool
    public var searchDomains: [String]

    public init(
        service: String? = nil,
        servers: [String] = [],
        isAutomatic: Bool = true,
        searchDomains: [String] = []
    ) {
        self.service = service
        self.servers = servers
        self.isAutomatic = isAutomatic
        self.searchDomains = searchDomains
    }
}

public struct DNSCandidate: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case currentAutomatic
        case currentManual
        case preset
    }

    public var id: String
    public var name: String
    public var primary: String
    public var secondary: String?
    public var kind: Kind
    public var note: String

    public init(
        id: String,
        name: String,
        primary: String,
        secondary: String? = nil,
        kind: Kind,
        note: String
    ) {
        self.id = id
        self.name = name
        self.primary = primary
        self.secondary = secondary
        self.kind = kind
        self.note = note
    }

    public var servers: [String] {
        [primary] + (secondary.map { [$0] } ?? [])
    }
}

public struct DNSBenchmarkResult: Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var servers: [String]
    public var kind: DNSCandidate.Kind
    public var samplesMilliseconds: [Double]
    public var medianMilliseconds: Double?
    public var successCount: Int
    public var failureCount: Int
    public var resolvedAddress: String?
    public var testedAt: Date
    public var durationMilliseconds: Int?

    public init(
        id: String,
        name: String,
        servers: [String],
        kind: DNSCandidate.Kind,
        samplesMilliseconds: [Double],
        medianMilliseconds: Double?,
        successCount: Int,
        failureCount: Int,
        resolvedAddress: String?,
        durationMilliseconds: Int? = nil,
        testedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.servers = servers
        self.kind = kind
        self.samplesMilliseconds = samplesMilliseconds
        self.medianMilliseconds = medianMilliseconds
        self.successCount = successCount
        self.failureCount = failureCount
        self.resolvedAddress = resolvedAddress
        self.durationMilliseconds = durationMilliseconds
        self.testedAt = testedAt
    }

    public var isUsable: Bool {
        successCount > 0
    }
}

public struct ProxyConfiguration: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case http
        case https
        case socks
        case pac
    }

    public var kind: Kind
    public var enabled: Bool
    public var server: String?
    public var port: Int?
    public var pacURL: String?
    public var authenticated: Bool

    public init(
        kind: Kind,
        enabled: Bool,
        server: String? = nil,
        port: Int? = nil,
        pacURL: String? = nil,
        authenticated: Bool = false
    ) {
        self.kind = kind
        self.enabled = enabled
        self.server = server
        self.port = port
        self.pacURL = pacURL
        self.authenticated = authenticated
    }

    public var endpoint: String? {
        guard let server, !server.isEmpty else { return nil }
        if let port { return "\(server):\(port)" }
        return server
    }
}

public struct VPNServiceInfo: Codable, Hashable, Sendable {
    public var name: String
    public var identifier: String?
    public var connected: Bool

    public init(name: String, identifier: String? = nil, connected: Bool) {
        self.name = name
        self.identifier = identifier
        self.connected = connected
    }
}

public struct TunnelRouteInfo: Codable, Hashable, Sendable {
    public var interfaces: [String]
    public var hasDefaultRoute: Bool
    public var hasSplitDefaultRoute: Bool
    public var hasPolicyRoutes: Bool
    public var hasIPv6DefaultRoute: Bool

    public init(
        interfaces: [String] = [],
        hasDefaultRoute: Bool = false,
        hasSplitDefaultRoute: Bool = false,
        hasPolicyRoutes: Bool = false,
        hasIPv6DefaultRoute: Bool = false
    ) {
        self.interfaces = interfaces
        self.hasDefaultRoute = hasDefaultRoute
        self.hasSplitDefaultRoute = hasSplitDefaultRoute
        self.hasPolicyRoutes = hasPolicyRoutes
        self.hasIPv6DefaultRoute = hasIPv6DefaultRoute
    }

    public var hasActiveTunnel: Bool { hasDefaultRoute || hasSplitDefaultRoute || hasPolicyRoutes }

    public var summary: String {
        var modes: [String] = []
        if hasDefaultRoute { modes.append("默认路由") }
        if hasSplitDefaultRoute { modes.append("分流默认路由") }
        if hasPolicyRoutes { modes.append("策略路由") }
        if !hasActiveTunnel && hasIPv6DefaultRoute { modes.append("仅系统 IPv6 隧道，不能证明 VPN 已连接") }
        guard !modes.isEmpty else { return "未发现活动 VPN 路由" }
        return "\(interfaces.joined(separator: "、")) · \(modes.joined(separator: "、"))"
    }
}

public struct VPNClientDiagnosis: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var installed: Bool
    public var running: Bool
    public var serviceRegistered: Bool
    public var vpnConnected: Bool
    public var tunnelRunning: Bool
    public var summary: String
    public var detail: String

    public init(
        id: String,
        name: String,
        installed: Bool,
        running: Bool,
        serviceRegistered: Bool,
        vpnConnected: Bool,
        tunnelRunning: Bool,
        summary: String,
        detail: String
    ) {
        self.id = id
        self.name = name
        self.installed = installed
        self.running = running
        self.serviceRegistered = serviceRegistered
        self.vpnConnected = vpnConnected
        self.tunnelRunning = tunnelRunning
        self.summary = summary
        self.detail = detail
    }
}

public struct NetworkSnapshot: Codable, Sendable {
    public var capturedAt: Date
    public var interfaces: [NetworkInterfaceInfo]
    public var activeDevice: String?
    public var activeService: String?
    public var defaultRoute: String?
    public var dns: DNSConfiguration
    public var proxies: [ProxyConfiguration]
    public var proxyBypassDomains: [String]
    public var vpnServices: [VPNServiceInfo]
    public var tunnelRoutes: TunnelRouteInfo?
    public var wifiPowerOn: Bool?
    public var wifiSSID: String?
    public var wifiSSIDSource: String?
    public var hostsSHA256: String?
    public var hostsContent: String?

    public init(
        capturedAt: Date = Date(),
        interfaces: [NetworkInterfaceInfo] = [],
        activeDevice: String? = nil,
        activeService: String? = nil,
        defaultRoute: String? = nil,
        dns: DNSConfiguration = DNSConfiguration(),
        proxies: [ProxyConfiguration] = [],
        proxyBypassDomains: [String] = [],
        vpnServices: [VPNServiceInfo] = [],
        tunnelRoutes: TunnelRouteInfo? = nil,
        wifiPowerOn: Bool? = nil,
        wifiSSID: String? = nil,
        wifiSSIDSource: String? = nil,
        hostsSHA256: String? = nil,
        hostsContent: String? = nil
    ) {
        self.capturedAt = capturedAt
        self.interfaces = interfaces
        self.activeDevice = activeDevice
        self.activeService = activeService
        self.defaultRoute = defaultRoute
        self.dns = dns
        self.proxies = proxies
        self.proxyBypassDomains = proxyBypassDomains
        self.vpnServices = vpnServices
        self.tunnelRoutes = tunnelRoutes
        self.wifiPowerOn = wifiPowerOn
        self.wifiSSID = wifiSSID
        self.wifiSSIDSource = wifiSSIDSource
        self.hostsSHA256 = hostsSHA256
        self.hostsContent = hostsContent
    }
}

public extension NetworkSnapshot {
    /// 用户实际使用的物理网络接口。VPN 开启时默认路由接口可能是 utun，
    /// 此时回退到 activeService 对应的物理接口，避免对隧道做链路、IP 和 DHCP 判断。
    var primaryInterface: NetworkInterfaceInfo? {
        if let activeDevice,
           !NetworkInterfaceInfo.isTunnelDevice(activeDevice),
           let direct = interfaces.first(where: { $0.device == activeDevice }) {
            return direct
        }
        if let activeService,
           let byService = interfaces.first(where: {
               $0.service == activeService && !NetworkInterfaceInfo.isTunnelDevice($0.device)
           }) {
            return byService
        }
        return interfaces.first(where: {
            $0.ipv4 != nil && !NetworkInterfaceInfo.isTunnelDevice($0.device)
        }) ?? interfaces.first(where: {
            !NetworkInterfaceInfo.isTunnelDevice($0.device)
        }) ?? interfaces.first
    }
}

public struct RepairAction: Codable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var reason: String
    public var risk: RiskLevel
    public var service: String?
    public var commandPreview: [String]
    public var requiresAdministrator: Bool
    public var isSelectedByDefault: Bool
    public var diagnosticCodes: [String]
    public var dnsServers: [String]

    public init(
        id: String,
        title: String,
        reason: String,
        risk: RiskLevel,
        service: String? = nil,
        commandPreview: [String] = [],
        requiresAdministrator: Bool = false,
        isSelectedByDefault: Bool = false,
        diagnosticCodes: [String] = [],
        dnsServers: [String] = []
    ) {
        self.id = id
        self.title = title
        self.reason = reason
        self.risk = risk
        self.service = service
        self.commandPreview = commandPreview
        self.requiresAdministrator = requiresAdministrator
        self.isSelectedByDefault = isSelectedByDefault
        self.diagnosticCodes = diagnosticCodes
        self.dnsServers = dnsServers
    }
}

public struct RepairPlan: Codable, Identifiable, Sendable {
    public var id: UUID
    public var createdAt: Date
    public var snapshot: NetworkSnapshot
    public var actions: [RepairAction]
    public var summary: String

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        snapshot: NetworkSnapshot,
        actions: [RepairAction],
        summary: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.snapshot = snapshot
        self.actions = actions
        self.summary = summary
    }
}

public struct RepairStepResult: Codable, Sendable {
    public var actionID: String
    public var title: String
    public var startedAt: Date
    public var finishedAt: Date
    public var exitCode: Int
    public var output: String
    public var succeeded: Bool
    public var skippedReason: String?

    public init(
        actionID: String,
        title: String,
        startedAt: Date = Date(),
        finishedAt: Date = Date(),
        exitCode: Int,
        output: String,
        succeeded: Bool,
        skippedReason: String? = nil
    ) {
        self.actionID = actionID
        self.title = title
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.exitCode = exitCode
        self.output = output
        self.succeeded = succeeded
        self.skippedReason = skippedReason
    }
}

public enum RepairRunState: String, Codable, Sendable {
    case completed
    case partiallyCompleted
    case failed
    case cancelled
    case rolledBack
}

public struct RepairRun: Codable, Identifiable, Sendable {
    public var id: UUID
    public var plan: RepairPlan
    public var startedAt: Date
    public var finishedAt: Date?
    public var state: RepairRunState
    public var steps: [RepairStepResult]
    public var verification: [CheckResult]
    public var rollbackSteps: [RepairStepResult]

    public init(
        id: UUID = UUID(),
        plan: RepairPlan,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        state: RepairRunState = .partiallyCompleted,
        steps: [RepairStepResult] = [],
        verification: [CheckResult] = [],
        rollbackSteps: [RepairStepResult] = []
    ) {
        self.id = id
        self.plan = plan
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.state = state
        self.steps = steps
        self.verification = verification
        self.rollbackSteps = rollbackSteps
    }
}

public struct DiagnosticReport: Codable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var finishedAt: Date
    public var snapshot: NetworkSnapshot
    public var results: [CheckResult]
    public var repairPlan: RepairPlan?
    /// 本次诊断各阶段的开始/完成记录，随报告一起保存，历史页据此回放所选报告的检查过程。
    public var activities: [DiagnosticActivityRecord]

    public init(
        id: UUID = UUID(),
        startedAt: Date = Date(),
        finishedAt: Date = Date(),
        snapshot: NetworkSnapshot,
        results: [CheckResult],
        repairPlan: RepairPlan? = nil,
        activities: [DiagnosticActivityRecord] = []
    ) {
        self.id = id
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.snapshot = snapshot
        self.results = results
        self.repairPlan = repairPlan
        self.activities = activities
    }

    /// 手工解码：`activities` 是后加字段，旧版本存下的历史报告没有这个键，
    /// 用默认解码会让所有旧报告读取失败，所以缺失时按空数组处理。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        finishedAt = try container.decode(Date.self, forKey: .finishedAt)
        snapshot = try container.decode(NetworkSnapshot.self, forKey: .snapshot)
        results = try container.decode([CheckResult].self, forKey: .results)
        repairPlan = try container.decodeIfPresent(RepairPlan.self, forKey: .repairPlan)
        activities = try container.decodeIfPresent([DiagnosticActivityRecord].self, forKey: .activities) ?? []
    }

    public var counts: [CheckStatus: Int] {
        Dictionary(grouping: results, by: \.status).mapValues(\.count)
    }
}

public enum AppDiagnosticKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case browser
    case wechat
    case git
    case docker
    case customDomain

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .browser: "浏览器"
        case .wechat: "微信"
        case .git: "Git"
        case .docker: "Docker"
        case .customDomain: "指定域名"
        }
    }

    public var defaultURL: String {
        switch self {
        case .browser: "https://www.apple.com"
        case .wechat: "https://www.qq.com"
        case .git: "https://github.com"
        case .docker: "https://registry-1.docker.io/v2/"
        case .customDomain: ""
        }
    }

    public var proxyEnvironmentKeys: [String] {
        switch self {
        case .browser, .wechat:
            []
        case .git:
            ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
             "https_proxy", "http_proxy", "all_proxy", "no_proxy"]
        case .docker:
            ["DOCKER_CONFIG", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
             "http_proxy", "https_proxy", "no_proxy"]
        case .customDomain:
            ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
             "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
        }
    }
}

public struct AppProxyEnvironmentEntry: Codable, Hashable, Identifiable, Sendable {
    public var key: String
    public var value: String

    public var id: String { key }

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct AppConnectionDiagnosis: Codable, Identifiable, Sendable {
    public var id: UUID
    public var kind: AppDiagnosticKind
    public var targetURL: String
    public var testedAt: Date
    public var appProxyEntries: [AppProxyEnvironmentEntry]
    public var systemProxySummary: String
    public var vpnSummary: String
    public var dnsAddresses: [String]
    public var proxyHTTPCode: Int?
    public var proxyTotalSeconds: Double?
    public var directHTTPCode: Int?
    public var directTotalSeconds: Double?
    public var proxyError: String?
    public var directError: String?
    public var verdict: String
    public var explanation: String
    public var evidence: [Evidence]

    public init(
        id: UUID = UUID(),
        kind: AppDiagnosticKind,
        targetURL: String,
        testedAt: Date = Date(),
        appProxyEntries: [AppProxyEnvironmentEntry] = [],
        systemProxySummary: String,
        vpnSummary: String,
        dnsAddresses: [String] = [],
        proxyHTTPCode: Int? = nil,
        proxyTotalSeconds: Double? = nil,
        directHTTPCode: Int? = nil,
        directTotalSeconds: Double? = nil,
        proxyError: String? = nil,
        directError: String? = nil,
        verdict: String,
        explanation: String,
        evidence: [Evidence] = []
    ) {
        self.id = id
        self.kind = kind
        self.targetURL = targetURL
        self.testedAt = testedAt
        self.appProxyEntries = appProxyEntries
        self.systemProxySummary = systemProxySummary
        self.vpnSummary = vpnSummary
        self.dnsAddresses = dnsAddresses
        self.proxyHTTPCode = proxyHTTPCode
        self.proxyTotalSeconds = proxyTotalSeconds
        self.directHTTPCode = directHTTPCode
        self.directTotalSeconds = directTotalSeconds
        self.proxyError = proxyError
        self.directError = directError
        self.verdict = verdict
        self.explanation = explanation
        self.evidence = evidence
    }
}

public struct ProxyPortCheck: Codable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var host: String
    public var port: Int
    public var reachable: Bool
    public var latencyMilliseconds: Int?
    public var error: String?
    public var durationMilliseconds: Int?

    public init(
        id: String,
        label: String,
        host: String,
        port: Int,
        reachable: Bool,
        latencyMilliseconds: Int? = nil,
        error: String? = nil,
        durationMilliseconds: Int? = nil
    ) {
        self.id = id
        self.label = label
        self.host = host
        self.port = port
        self.reachable = reachable
        self.latencyMilliseconds = latencyMilliseconds
        self.error = error
        self.durationMilliseconds = durationMilliseconds
    }
}

public struct ProxyExitInfo: Codable, Sendable {
    public var ip: String?
    public var country: String?
    public var provider: String?
    public var error: String?

    public init(ip: String? = nil, country: String? = nil, provider: String? = nil, error: String? = nil) {
        self.ip = ip
        self.country = country
        self.provider = provider
        self.error = error
    }
}

public struct DNSLeakCheck: Codable, Sendable {
    public var resolverAddresses: [String]
    public var possibleLeak: Bool
    public var detail: String

    public init(resolverAddresses: [String], possibleLeak: Bool, detail: String) {
        self.resolverAddresses = resolverAddresses
        self.possibleLeak = possibleLeak
        self.detail = detail
    }
}

public struct ProxyNodeDiagnosis: Codable, Sendable {
    public var testedAt: Date
    public var portChecks: [ProxyPortCheck]
    public var exitInfo: ProxyExitInfo
    public var proxiedExitInfo: ProxyExitInfo
    public var dnsLeak: DNSLeakCheck
    public var vpnSummary: String
    public var tunnelActive: Bool
    public var tunnelSummary: String
    public var vpnClients: [VPNClientDiagnosis]
    public var overseasSummary: String
    public var overseasReachable: Bool
    public var proxiedOverseasReachable: Bool
    public var durationMilliseconds: Int?
    public var stageDurations: [String: Int]
    public var shadowrocketStatus: String
    public var shadowrocketRunning: Bool
    public var shadowrocketInstalled: Bool
    public var shadowrocketVPNConnected: Bool
    public var ruleHits: [String]
    public var verdict: String
    public var explanation: String
    public var evidence: [Evidence]

    public init(
        testedAt: Date = Date(),
        portChecks: [ProxyPortCheck] = [],
        exitInfo: ProxyExitInfo = ProxyExitInfo(),
        proxiedExitInfo: ProxyExitInfo = ProxyExitInfo(),
        dnsLeak: DNSLeakCheck,
        vpnSummary: String,
        tunnelActive: Bool,
        tunnelSummary: String = "未检测",
        vpnClients: [VPNClientDiagnosis] = [],
        overseasSummary: String = "未检测",
        overseasReachable: Bool = false,
        proxiedOverseasReachable: Bool = false,
        durationMilliseconds: Int? = nil,
        stageDurations: [String: Int] = [:],
        shadowrocketStatus: String = "未安装或未发现",
        shadowrocketRunning: Bool = false,
        shadowrocketInstalled: Bool = false,
        shadowrocketVPNConnected: Bool = false,
        ruleHits: [String] = [],
        verdict: String,
        explanation: String,
        evidence: [Evidence] = []
    ) {
        self.testedAt = testedAt
        self.portChecks = portChecks
        self.exitInfo = exitInfo
        self.proxiedExitInfo = proxiedExitInfo
        self.dnsLeak = dnsLeak
        self.vpnSummary = vpnSummary
        self.tunnelActive = tunnelActive
        self.tunnelSummary = tunnelSummary
        self.vpnClients = vpnClients
        self.overseasSummary = overseasSummary
        self.overseasReachable = overseasReachable
        self.proxiedOverseasReachable = proxiedOverseasReachable
        self.durationMilliseconds = durationMilliseconds
        self.stageDurations = stageDurations
        self.shadowrocketStatus = shadowrocketStatus
        self.shadowrocketRunning = shadowrocketRunning
        self.shadowrocketInstalled = shadowrocketInstalled
        self.shadowrocketVPNConnected = shadowrocketVPNConnected
        self.ruleHits = ruleHits
        self.verdict = verdict
        self.explanation = explanation
        self.evidence = evidence
    }
}

public enum DiagnosticEvent: Sendable {
    case progress(stage: String, elapsedMilliseconds: Int)
    case snapshot(NetworkSnapshot)
    case result(CheckResult)
    case finished(DiagnosticReport)
    /// 诊断过程出现未预期错误；界面据此结束“诊断中”状态并给出原因，不再卡死。
    case failed(String)
}

public enum DNSBenchmarkEvent: Sendable {
    case activity(DiagnosticActivity)
    case result(DNSBenchmarkResult)
    /// 流正常结束；`message` 为 nil，异常时带原因。
    case completed(String?)
}

public enum AppConnectionDiagnosticEvent: Sendable {
    case activity(DiagnosticActivity)
    case finished(AppConnectionDiagnosis)
    case failed(String)
}

public enum ProxyNodeDiagnosticEvent: Sendable {
    case activity(DiagnosticActivity)
    case finished(ProxyNodeDiagnosis)
    case failed(String)
}
