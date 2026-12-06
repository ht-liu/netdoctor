import Foundation

public final class DNSBenchmarkService: @unchecked Sendable {
    private let runner: CommandRunning
    private let dig = "/usr/bin/dig"

    public init(runner: CommandRunning = ProcessCommandRunner()) {
        self.runner = runner
    }

    public func candidates(for configuration: DNSConfiguration) -> [DNSCandidate] {
        let presets = Self.presets
        let presetServers = Set(presets.flatMap(\.servers))
        let matchesPreset = configuration.servers.contains(where: presetServers.contains)
        var result: [DNSCandidate] = []
        if !matchesPreset {
            if configuration.isAutomatic, let first = configuration.servers.first {
                result.append(
                    DNSCandidate(
                        id: "current-automatic",
                        name: "当前自动 DNS",
                        primary: first,
                        kind: .currentAutomatic,
                        note: "由当前网络/DHCP 自动提供，作为测速基准。"
                    )
                )
            } else if !configuration.isAutomatic, let first = configuration.servers.first {
                result.append(
                    DNSCandidate(
                        id: "current-manual",
                        name: "当前手动 DNS",
                        primary: first,
                        secondary: configuration.servers.dropFirst().first,
                        kind: .currentManual,
                        note: "当前系统已配置，作为测速基准。"
                    )
                )
            }
        }
        result.append(contentsOf: presets)
        return result
    }

    public static let presets: [DNSCandidate] = [
        DNSCandidate(
            id: "tencent",
            name: "腾讯 DNSPod",
            primary: "119.29.29.29",
            secondary: "182.254.116.116",
            kind: .preset,
            note: "国内常用，适合国内网站与低延迟场景。"
        ),
        DNSCandidate(
            id: "aliyun",
            name: "阿里公共 DNS",
            primary: "223.5.5.5",
            secondary: "223.6.6.6",
            kind: .preset,
            note: "国内常用，兼顾解析速度与稳定性。"
        ),
        DNSCandidate(
            id: "cn114",
            name: "114 DNS",
            primary: "114.114.114.114",
            secondary: "114.114.115.115",
            kind: .preset,
            note: "国内老牌公共 DNS，兼容性广。"
        ),
        DNSCandidate(
            id: "google",
            name: "Google DNS",
            primary: "8.8.8.8",
            secondary: "8.8.4.4",
            kind: .preset,
            note: "全球公共 DNS，国内网络可用性可能受线路影响。"
        ),
        DNSCandidate(
            id: "cloudflare",
            name: "Cloudflare DNS",
            primary: "1.1.1.1",
            secondary: "1.0.0.1",
            kind: .preset,
            note: "全球公共 DNS，注重隐私与低延迟。"
        ),
        DNSCandidate(
            id: "quad9",
            name: "Quad9 DNS",
            primary: "9.9.9.9",
            secondary: "149.112.112.112",
            kind: .preset,
            note: "带恶意域名拦截的全球公共 DNS。"
        )
    ]

    public func benchmark(_ candidate: DNSCandidate, samples: Int = 3) async -> DNSBenchmarkResult {
        let started = Date()
        var times: [Double] = []
        var successes = 0
        var failures = 0
        var address: String?

        for _ in 0..<max(1, samples) {
            let output = await runner.run(
                dig,
                arguments: [
                    "+time=2", "+tries=1",
                    "@\(candidate.primary)", "apple.com", "A"
                ],
                timeout: 5
            )
            if let value = NetworkParsing.digQueryMilliseconds(output.combined) {
                times.append(value)
                successes += 1
            } else {
                failures += 1
            }
            if address == nil {
                address = output.stdout
                    .components(separatedBy: .whitespacesAndNewlines)
                    .last(where: { $0.contains(".") && $0 != "A" })
            }
        }

        return DNSBenchmarkResult(
            id: candidate.id,
            name: candidate.name,
            servers: candidate.servers,
            kind: candidate.kind,
            samplesMilliseconds: times,
            medianMilliseconds: NetworkParsing.median(times),
            successCount: successes,
            failureCount: failures,
            resolvedAddress: address,
            durationMilliseconds: DiagnosticTiming.milliseconds(since: started)
        )
    }

    public func benchmarkStream(
        _ candidates: [DNSCandidate],
        samples: Int = 3
    ) -> AsyncStream<DNSBenchmarkEvent> {
        AsyncStream { continuation in
            Task {
                for candidate in candidates {
                    continuation.yield(.activity(DiagnosticActivity(id: "\(candidate.id)-start", title: candidate.name, detail: "正在进行 \(samples) 次真实解析", stage: .running)))
                    let result = await benchmark(candidate, samples: samples)
                    let detail = result.medianMilliseconds.map { "中位延迟 \(String(format: "%.1f", $0)) ms，成功 \(result.successCount) 次" } ?? "\(result.failureCount) 次解析失败"
                    continuation.yield(.activity(DiagnosticActivity(id: "\(candidate.id)-done", title: candidate.name, detail: detail, stage: result.isUsable ? .completed : .failed, durationMilliseconds: result.durationMilliseconds)))
                    continuation.yield(.result(result))
                }
                // 明确发出结束事件：调用方据此复位“测速中”状态，不会因为流异常中断而卡死。
                continuation.yield(.completed(nil))
                continuation.finish()
            }
        }
    }

    public func benchmarkAll(_ candidates: [DNSCandidate], samples: Int = 3) async -> [DNSBenchmarkResult] {
        var results: [DNSBenchmarkResult] = []
        for candidate in candidates {
            results.append(await benchmark(candidate, samples: samples))
        }
        return results.sorted { left, right in
            switch (left.medianMilliseconds, right.medianMilliseconds) {
            case let (l?, r?): l < r
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): left.name < right.name
            }
        }
    }

    public static func isCurrent(
        _ result: DNSBenchmarkResult,
        configuration: DNSConfiguration
    ) -> Bool {
        !configuration.servers.isEmpty
            && Set(result.servers) == Set(configuration.servers)
    }

    public static func currentFirst(
        _ results: [DNSBenchmarkResult],
        configuration: DNSConfiguration
    ) -> [DNSBenchmarkResult] {
        guard let current = results.first(where: { isCurrent($0, configuration: configuration) }) else {
            return results
        }
        return [current] + results.filter { $0.id != current.id }
    }
}
