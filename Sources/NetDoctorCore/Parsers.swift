import Foundation
import CryptoKit

public enum NetworkParsing {
    public static func effectiveDNSServers(_ output: String) -> [String] {
        var servers: [String] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("nameserver["),
                  let separator = line.range(of: ":") else { continue }
            let value = line[separator.upperBound...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty && !servers.contains(value) {
                servers.append(value)
            }
        }
        return servers
    }

    public static func digQueryMilliseconds(_ output: String) -> Double? {
        let pattern = #"Query time:\s*([0-9]+)\s*msec"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output),
              let value = Double(output[range]) else {
            return nil
        }
        return value
    }

    public static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    public static func benchmarkRow(
        name: String,
        servers: [String],
        kind: DNSCandidate.Kind,
        samples: [Double]
    ) -> DNSBenchmarkResult {
        DNSBenchmarkResult(
            id: servers.joined(separator: "-"),
            name: name,
            servers: servers,
            kind: kind,
            samplesMilliseconds: samples,
            medianMilliseconds: median(samples),
            successCount: samples.count,
            failureCount: 0,
            resolvedAddress: nil
        )
    }

    public static func classifyHTTP(
        commandSucceeded: Bool,
        statusCode: Int
    ) -> (status: CheckStatus, code: String, summary: String, isRepairTarget: Bool) {
        guard commandSucceeded, statusCode > 0 else {
            return (
                .error,
                "https-failed",
                "无法完成 HTTPS 请求",
                true
            )
        }
        if (200..<400).contains(statusCode) {
            return (
                .ok,
                "https-reachable",
                "HTTPS 请求成功",
                false
            )
        }
        return (
            .info,
            "https-server-rejected-request",
            "已到达服务器；服务器返回 HTTP \(statusCode)，不是本机网络故障",
            false
        )
    }

    public static func hardwarePorts(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        var port: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Hardware Port:") {
                port = value(after: "Hardware Port:", in: line)
            } else if line.hasPrefix("Device:"), let currentPort = port {
                let device = value(after: "Device:", in: line)
                if !device.isEmpty { result[device] = currentPort }
                port = nil
            }
        }
        return result
    }

    public static func serviceOrder(_ output: String) -> [(service: String, device: String?)] {
        var result: [(String, String?)] = []
        var service: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("(Hardware Port:"), let currentService = service {
                let device: String?
                if let range = line.range(of: "Device:") {
                    let raw = line[range.upperBound...].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ")")))
                    device = raw.isEmpty ? nil : raw
                } else {
                    device = nil
                }
                result.append((currentService, device))
                service = nil
            } else if line.hasPrefix("("), let close = line.firstIndex(of: ")") {
                let name = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
                service = name.isEmpty ? nil : name
            }
        }
        return result
    }

    public static func getInfo(_ output: String) -> (ip: String?, mask: String?, router: String?, ipv6: String?, mac: String?) {
        var ip: String?
        var mask: String?
        var router: String?
        var ipv6: String?
        var mac: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("IP address:") { ip = value(after: "IP address:", in: line) }
            if line.hasPrefix("Subnet mask:") { mask = value(after: "Subnet mask:", in: line) }
            if line.hasPrefix("Router:") { router = value(after: "Router:", in: line) }
            if line.hasPrefix("IPv6 IP address:") {
                let candidate = value(after: "IPv6 IP address:", in: line)
                if candidate != "none" { ipv6 = candidate }
            }
            if line.hasPrefix("Ethernet Address:") {
                let candidate = value(after: "Ethernet Address:", in: line)
                if !candidate.isEmpty && candidate != "(null)" { mac = candidate }
            }
        }
        return (ip, mask, router, ipv6, mac)
    }

    public static func interfaceMACAddress(_ output: String) -> String? {
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("ether ") else { continue }
            let value = line.dropFirst("ether ".count).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty && value != "(null)" { return value }
        }
        return nil
    }

    public static func configMethod(from summary: String) -> String? {
        for rawLine in summary.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("ConfigMethod :") {
                return value(after: "ConfigMethod :", in: line)
            }
        }
        return nil
    }

    public static func dhcpState(from summary: String) -> String? {
        for rawLine in summary.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("State :") {
                return value(after: "State :", in: line)
            }
        }
        return nil
    }

    public static func dnsServers(_ output: String) -> [String] {
        guard !output.lowercased().contains("there aren't any dns servers") else { return [] }
        return output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.lowercased().contains("error") }
    }

    public static func proxy(_ output: String) -> (enabled: Bool, server: String?, port: Int?, authenticated: Bool) {
        var enabled = false
        var server: String?
        var port: Int?
        var authenticated = false
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Enabled:") { enabled = value(after: "Enabled:", in: line).lowercased() == "yes" }
            if line.hasPrefix("Server:") {
                let candidate = value(after: "Server:", in: line)
                server = candidate.isEmpty ? nil : candidate
            }
            if line.hasPrefix("Port:") { port = Int(value(after: "Port:", in: line)) }
            if line.hasPrefix("Authenticated Proxy Enabled:") {
                authenticated = value(after: "Authenticated Proxy Enabled:", in: line) == "1"
            }
        }
        return (enabled, server, port, authenticated)
    }

    public static func pac(_ output: String) -> (enabled: Bool, url: String?) {
        var enabled = false
        var url: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Enabled:") { enabled = value(after: "Enabled:", in: line).lowercased() == "yes" }
            if line.hasPrefix("URL:") {
                let candidate = value(after: "URL:", in: line)
                if !candidate.isEmpty && candidate != "(null)" { url = candidate }
            }
        }
        return (enabled, url)
    }

    public static func bypassDomains(_ output: String) -> [String] {
        guard !output.lowercased().contains("there aren't any bypass domains") else { return [] }
        return output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.lowercased().contains("error") }
    }

    public static func defaultRoute(_ output: String) -> (gateway: String?, interface: String?) {
        var gateway: String?
        var interface: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("gateway:") { gateway = value(after: "gateway:", in: line) }
            if line.hasPrefix("interface:") { interface = value(after: "interface:", in: line) }
        }
        return (gateway, interface)
    }

    public static func vpnServices(_ output: String) -> [VPNServiceInfo] {
        var result: [VPNServiceInfo] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("VPN") else { continue }
            let connected = line.contains("(Connected)")
            let quoted = line.split(separator: "\"", omittingEmptySubsequences: true)
            let name = quoted.first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? line
            var identifier: String?
            if let range = line.range(of: "[VPN:") {
                identifier = String(line[range.upperBound...]).replacingOccurrences(of: "]", with: "")
            }
            result.append(VPNServiceInfo(name: name, identifier: identifier, connected: connected))
        }
        return result
    }

    public static func tunnelRoutes(_ output: String) -> TunnelRouteInfo {
        var interfaces: [String] = []
        var hasDefaultRoute = false
        var hasSplitDefaultRoute = false
        var hasPolicyRoutes = false
        var hasIPv6DefaultRoute = false
        var family = "inet"
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Internet6:") { family = "inet6"; continue }
            if line.hasPrefix("Internet:") { family = "inet"; continue }
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard let destination = columns.first, let device = columns.last else { continue }
            let interface = String(device)
            guard interface.hasPrefix("utun") || interface.hasPrefix("ipsec") || interface.hasPrefix("ppp") else { continue }
            if !interfaces.contains(interface) { interfaces.append(interface) }
            switch destination {
            case "default":
                if family == "inet6" { hasIPv6DefaultRoute = true } else { hasDefaultRoute = true }
            case "0/1", "0.0.0.0/1", "128.0/1", "128.0.0.0/1", "0.0.0.0/128.0.0.0", "128.0.0.0/128.0.0.0":
                hasSplitDefaultRoute = true
            default:
                if destination != "Internet:" && destination != "Internet6:" && !destination.hasPrefix("fe80") && !destination.hasPrefix("ff") {
                    hasPolicyRoutes = true
                }
            }
        }
        return TunnelRouteInfo(
            interfaces: interfaces.sorted(),
            hasDefaultRoute: hasDefaultRoute,
            hasSplitDefaultRoute: hasSplitDefaultRoute,
            hasPolicyRoutes: hasPolicyRoutes,
            hasIPv6DefaultRoute: hasIPv6DefaultRoute
        )
    }

    /// 从 `netstat -rn -f inet` 输出中找出 IPv4 默认路由经过的物理接口。
    /// VPN 开启时 `route -n get default` 可能只返回 utun，而路由表里仍保留
    /// 物理网卡的默认路由，用它来恢复正确的活动接口。
    public static func ipv4DefaultRouteInterfaces(_ output: String) -> [String] {
        var result: [String] = []
        var family = "inet"
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Internet6:") { family = "inet6"; continue }
            if line.hasPrefix("Internet:") { family = "inet"; continue }
            guard family == "inet" else { continue }
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 4, columns[0] == "default" else { continue }
            let interface = String(columns[3])
            guard !NetworkInterfaceInfo.isTunnelDevice(interface),
                  !result.contains(interface) else { continue }
            result.append(interface)
        }
        return result
    }

    public static func pingLoss(_ output: String) -> Double? {
        guard let range = output.range(of: #"([0-9]+(?:\.[0-9]+)?)% packet loss"#, options: .regularExpression) else {
            return nil
        }
        return Double(output[range].replacingOccurrences(of: "% packet loss", with: ""))
    }

    public static func pingAverage(_ output: String) -> Double? {
        guard let range = output.range(of: #"min/avg/max/(?:stddev|mdev) = [0-9.]+/([0-9.]+)/"#, options: .regularExpression) else {
            return nil
        }
        let matched = String(output[range])
        guard let valueRange = matched.range(of: #"/[0-9.]+/"#, options: .regularExpression) else { return nil }
        return Double(matched[valueRange].trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    public static func sha256(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func curlMetrics(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in output.components(separatedBy: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { result[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1] }
        }
        return result
    }

    private static func value(after marker: String, in line: String) -> String {
        String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
    }
}
