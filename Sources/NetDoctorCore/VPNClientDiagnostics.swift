import Foundation

struct VPNClientProfile: Sendable {
    var name: String
    var appNames: [String]
    var bundleIdentifiers: [String]
    var processNames: [String]
    var tunnelProcessNames: [String]
    var requiresMainProcessForTunnel: Bool = false
    var tunnelProcessImpliesConnection: Bool = false
}

enum VPNClientCatalog {
    static let profiles = [
        VPNClientProfile(
            name: "Shadowrocket",
            appNames: ["Shadowrocket"],
            bundleIdentifiers: ["com.liguangming.Shadowrocket"],
            processNames: ["shadowrocket"],
            tunnelProcessNames: ["macpackettunnel", "shadowrocket.packettunnel"],
            tunnelProcessImpliesConnection: true
        ),
        VPNClientProfile(
            name: "Surge",
            appNames: ["Surge"],
            bundleIdentifiers: ["com.nssurge.surge-mac"],
            processNames: ["surge", "surge mac"],
            tunnelProcessNames: ["surge-mac.ne"]
        ),
        VPNClientProfile(
            name: "ClashMac",
            appNames: ["ClashMac"],
            bundleIdentifiers: ["lv.llv.ClashMac"],
            processNames: ["clashmac"],
            tunnelProcessNames: ["clashmac.packettunnel", "mihomo", "clash"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "Neko Route",
            appNames: ["Neko Route"],
            bundleIdentifiers: ["dev.neko.route"],
            processNames: ["neko route", "nekoroute", "sing-box"],
            tunnelProcessNames: ["neko route", "nekoroute", "sing-box"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "Tailscale",
            appNames: ["Tailscale"],
            bundleIdentifiers: ["io.tailscale.ipn.macsys"],
            processNames: ["tailscale", "ipn"],
            tunnelProcessNames: ["tailscaled", "ipn.macsys.network-extension"]
        ),
        VPNClientProfile(
            name: "Cloudflare WARP",
            appNames: ["Warp", "Cloudflare WARP"],
            bundleIdentifiers: ["com.cloudflare.1dot1dot1dot1.macos", "dev.warp.Warp-Stable"],
            processNames: ["warp", "cloudflare warp"],
            tunnelProcessNames: ["warp-svc", "warp-dex"]
        ),
        VPNClientProfile(
            name: "Proxifier",
            appNames: ["Proxifier"],
            bundleIdentifiers: ["com.initex.proxifier.v3.macos"],
            processNames: ["proxifier"],
            tunnelProcessNames: ["proxifierextension"]
        ),
        VPNClientProfile(
            name: "WireGuard",
            appNames: ["WireGuard"],
            bundleIdentifiers: ["com.wireguard.macos"],
            processNames: ["wireguard"],
            tunnelProcessNames: ["wireguard"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "OpenVPN",
            appNames: ["OpenVPN Connect", "Tunnelblick"],
            bundleIdentifiers: ["net.openvpn.connect.app", "net.tunnelblick.tunnelblick"],
            processNames: ["openvpn connect", "openvpn", "tunnelblick"],
            tunnelProcessNames: ["openvpn"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "Clash Verge",
            appNames: ["Clash Verge", "Clash Verge Rev"],
            bundleIdentifiers: ["io.github.clash-verge-rev.clash-verge-rev"],
            processNames: ["clash verge", "clash-verge", "verge-mihomo"],
            tunnelProcessNames: ["verge-mihomo"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "Stash",
            appNames: ["Stash"],
            bundleIdentifiers: ["com.stashmac.Stash"],
            processNames: ["stash"],
            tunnelProcessNames: ["stash.packettunnel"],
            tunnelProcessImpliesConnection: true
        ),
        VPNClientProfile(
            name: "Quantumult X",
            appNames: ["Quantumult X"],
            bundleIdentifiers: ["com.quantumult.x.mac"],
            processNames: ["quantumult x", "quantumult-x"],
            tunnelProcessNames: ["quantumult"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "Loon",
            appNames: ["Loon"],
            bundleIdentifiers: ["com.loon.mac"],
            processNames: ["loon"],
            tunnelProcessNames: ["loon.packettunnel"],
            tunnelProcessImpliesConnection: true
        ),
        VPNClientProfile(
            name: "Hiddify",
            appNames: ["Hiddify"],
            bundleIdentifiers: ["app.hiddify.com"],
            processNames: ["hiddify"],
            tunnelProcessNames: ["sing-box"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "Outline",
            appNames: ["Outline"],
            bundleIdentifiers: ["org.outline.macos.client"],
            processNames: ["outline"],
            tunnelProcessNames: ["outline"],
            requiresMainProcessForTunnel: true
        ),
        VPNClientProfile(
            name: "ZeroTier",
            appNames: ["ZeroTier One"],
            bundleIdentifiers: ["com.zerotier.ZeroTier-One"],
            processNames: ["zerotier one", "zerotier-one"],
            tunnelProcessNames: ["zerotier-one"],
            requiresMainProcessForTunnel: true
        )
    ]
}

public enum VPNClientStatusBuilder {
    public static func detect(
        processList: String,
        services: [VPNServiceInfo],
        installedApplications: Set<String>
    ) -> [VPNClientDiagnosis] {
        let executablePaths = processList.components(separatedBy: .newlines).compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " ") else { return nil }
            let path = trimmed[space...].trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : path.lowercased()
        }
        return VPNClientCatalog.profiles.map { profile in
            let installed = profile.appNames.contains { installedApplications.contains($0) }
            let running = executablePaths.contains { path in
                profile.processNames.contains { name in process(path, matches: name, appNames: profile.appNames) }
            }
            let tunnelRunning = executablePaths.contains { path in
                profile.tunnelProcessNames.contains { name in
                    path.contains(name) && (path.contains(".appex/") || path.contains(".systemextension/") || name == "tailscaled" || name == "warp-svc" || (profile.requiresMainProcessForTunnel && running))
                }
            }
            let service = services.first { service in
                profile.bundleIdentifiers.contains { identifier in
                    service.identifier?.localizedCaseInsensitiveContains(identifier) == true
                } || profile.appNames.contains { service.name.localizedCaseInsensitiveContains($0) }
            }
            let serviceConnected = service?.connected == true
            let connected = serviceConnected || (tunnelRunning && profile.tunnelProcessImpliesConnection)
            let summary: String
            let detail: String
            if connected {
                summary = tunnelRunning ? "VPN 隧道已连接" : "VPN 服务已连接"
                detail = tunnelRunning
                    ? "检测到 \(profile.name) 的隧道扩展进程；仍需通过路由和出口确认流量路径。"
                    : "macOS VPN 服务报告 Connected；仍需通过路由和出口确认节点可用。"
            } else if running {
                summary = "运行中，但 VPN 服务未连接"
                detail = service == nil
                    ? "仅检测到主程序，未发现已连接的 VPN 服务或隧道扩展。"
                    : "主程序正在运行，但 macOS VPN 服务未连接，未检测到隧道扩展。请打开客户端开启 VPN，并选择可用节点后重新检测。"
            } else if tunnelRunning {
                summary = "代理核心或扩展运行中，VPN 未确认连接"
                detail = "检测到相关核心或系统扩展，但它也可能在 VPN 断开时常驻；未据此误报 VPN 已连接。"
            } else if installed {
                summary = "已安装，当前未运行"
                detail = "未发现主程序、已连接 VPN 服务或隧道扩展。"
            } else {
                summary = "未安装或未发现"
                detail = "未在标准应用目录发现该客户端。"
            }
            return VPNClientDiagnosis(
                id: profile.name,
                name: profile.name,
                installed: installed,
                running: running,
                serviceRegistered: service != nil,
                vpnConnected: connected,
                tunnelRunning: tunnelRunning,
                summary: summary,
                detail: detail
            )
        }
    }

    private static func process(_ path: String, matches name: String, appNames: [String]) -> Bool {
        guard path.contains("/contents/macos/") else { return false }
        guard !path.contains(".appex/"), !path.contains(".framework/"), !path.contains(" helper") else { return false }
        if path.hasSuffix("/\(name)") { return true }
        return appNames.contains { path.contains("/\($0.lowercased()).app/contents/macos/") }
    }
}
