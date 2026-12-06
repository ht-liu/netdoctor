import Foundation
import NetDoctorCore

@main
struct NetDoctorCLI {
    static func main() async {
        let arguments = CommandLine.arguments
        let diagnoseOnly = arguments.contains("--diagnose-only") || arguments.count == 1
        let includeHosts = arguments.contains("--hosts")
        let includeNetworkQuality = arguments.contains("--network-quality")
        let benchmarkDNS = arguments.contains("--dns-benchmark")
        let proxyDiagnostics = arguments.contains("--proxy-diagnostics")
        let streamDiagnostics = arguments.contains("--stream")
        if !diagnoseOnly {
            print("NetDoctor CLI 只支持只读诊断：--diagnose-only [--hosts] [--network-quality] [--proxy-diagnostics] [--dns-benchmark]")
            exit(64)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            if streamDiagnostics {
                for await event in DiagnosticEngine().diagnoseStream(includeHosts: includeHosts, includeNetworkQuality: includeNetworkQuality) {
                    switch event {
                    case .progress(let stage, let elapsed):
                        print("[阶段] \(stage) \(elapsed > 0 ? DiagnosticTiming.format(milliseconds: elapsed) : "进行中")")
                    case .snapshot:
                        print("[快照] 网络配置读取完成")
                    case .result(let result):
                        print("[\(result.status.rawValue)] \(result.title)：\(result.summary)（\(DiagnosticTiming.format(milliseconds: result.durationMilliseconds))）")
                    case .finished(let report):
                        print("[完成] \(report.results.count) 项检查")
                    case .failed(let message):
                        fputs("\(message)\n", stderr)
                        exit(1)
                    }
                }
                return
            }
            // 只有非流式分支才需要完整报告；流式分支之前会先白跑一遍完整诊断。
            let report = await DiagnosticEngine().diagnose(
                includeHosts: includeHosts,
                includeNetworkQuality: includeNetworkQuality
            )
            if proxyDiagnostics {
                let diagnosis = await ProxyNodeDiagnosticService().diagnose(snapshot: report.snapshot)
                print(String(data: try encoder.encode(diagnosis), encoding: .utf8)!)
            } else if benchmarkDNS {
                let candidates = DNSBenchmarkService().candidates(for: report.snapshot.dns)
                let results = await DNSBenchmarkService().benchmarkAll(candidates, samples: 3)
                let payload: [String: Any] = [
                    "currentDNS": report.snapshot.dns.servers,
                    "isAutomatic": report.snapshot.dns.isAutomatic,
                    "results": results.map { result in
                        [
                            "name": result.name,
                            "servers": result.servers,
                            "kind": result.kind.rawValue,
                            "medianMilliseconds": result.medianMilliseconds as Any,
                            "successCount": result.successCount,
                            "failureCount": result.failureCount
                        ] as [String: Any]
                    }
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
                print(String(data: data, encoding: .utf8)!)
            } else {
                print(String(data: try encoder.encode(report), encoding: .utf8)!)
            }
        } catch {
            fputs("报告编码失败：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
