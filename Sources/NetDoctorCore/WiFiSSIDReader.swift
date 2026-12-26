import Foundation
import CoreWLAN

public enum WiFiSSIDReader {
    public static func isValidSSIDForTesting(_ value: String) -> Bool {
        looksLikeSSID(value)
    }

    public static func currentSSID(interfaceName: String? = nil) -> String? {
        if let ssid = coreWLANSSID(interfaceName: interfaceName), looksLikeSSID(ssid) {
            return ssid
        }
        if let ssid = systemProfilerSSID(), looksLikeSSID(ssid) {
            return ssid
        }
        if let interfaceName, let ssid = summarySSID(interfaceName: interfaceName), looksLikeSSID(ssid) {
            return ssid
        }
        return nil
    }

    public static func currentSSIDWithSource(interfaceName: String? = nil) -> (ssid: String?, source: String?) {
        if let ssid = coreWLANSSID(interfaceName: interfaceName), looksLikeSSID(ssid) {
            return (ssid, "CoreWLAN")
        }
        if let ssid = systemProfilerSSID(), looksLikeSSID(ssid) {
            return (ssid, "system_profiler")
        }
        if let interfaceName, let ssid = summarySSID(interfaceName: interfaceName), looksLikeSSID(ssid) {
            return (ssid, "ipconfig")
        }
        return (nil, nil)
    }

    private static func coreWLANSSID(interfaceName: String?) -> String? {
        let client = CWWiFiClient.shared()
        if let interfaceName,
           let interface = client.interface(withName: interfaceName),
           let ssid = interface.ssid(),
           !ssid.isEmpty {
            return ssid
        }
        if let ssid = client.interface()?.ssid(), !ssid.isEmpty {
            return ssid
        }
        for interface in client.interfaces() ?? [] {
            if let ssid = interface.ssid(), !ssid.isEmpty {
                return ssid
            }
        }
        return nil
    }

    private static func systemProfilerSSID() -> String? {
        guard let data = run(
            "/usr/sbin/system_profiler",
            arguments: ["SPAirPortDataType", "-json"],
            timeout: 8
        ), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return findSSID(in: object)
    }

    private static func findSSID(in value: Any) -> String? {
        if let dictionary = value as? [String: Any] {
            if let ssid = dictionary["_name"] as? String, looksLikeSSID(ssid) {
                return ssid
            }
            if let ssid = dictionary["SSID"] as? String, looksLikeSSID(ssid) {
                return ssid
            }
            for child in dictionary.values {
                if let ssid = findSSID(in: child) {
                    return ssid
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let ssid = findSSID(in: child) {
                    return ssid
                }
            }
        }
        return nil
    }

    public static func looksLikeSSID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 64,
              trimmed != "Wi-Fi",
              trimmed != "Current Network Information",
              trimmed != "<redacted>",
              !trimmed.contains("http://"),
              !trimmed.contains("https://"),
              !trimmed.contains("/") else { return false }
        // system_profiler 的接口节点也使用 _name，值为 en0、awdl0 等接口名，不能当作 SSID。
        if trimmed.range(
            of: #"^(?:en|awdl|llw|utun|bridge|ap|p2p|lo)\d+$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return false
        }
        return true
    }

    private static func summarySSID(interfaceName: String) -> String? {
        guard let data = run("/usr/sbin/ipconfig", arguments: ["getsummary", interfaceName], timeout: 5),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("SSID :") else { continue }
            let value = String(line.dropFirst("SSID :".count)).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty && value != "<redacted>" && looksLikeSSID(value) { return value }
        }
        return nil
    }

    private static func run(_ executable: String, arguments: [String], timeout: TimeInterval) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        return pipe.fileHandleForReading.readDataToEndOfFile()
    }
}
