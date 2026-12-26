import Foundation

public protocol RepairExecuting: Sendable {
    func execute(plan: RepairPlan, selectedActionIDs: Set<String>) async -> RepairRun
    func rollback(run: RepairRun) async -> RepairRun
}

public final class RepairService: RepairExecuting, @unchecked Sendable {
    private let runner: CommandRunning
    private let store: SnapshotStore
    private let networksetup = "/usr/sbin/networksetup"
    private let ipconfig = "/usr/sbin/ipconfig"
    private let dscacheutil = "/usr/bin/dscacheutil"
    private let killall = "/usr/bin/killall"
    private let osascript = "/usr/bin/osascript"
    private let hostsPath = "/etc/hosts"

    public init(
        runner: CommandRunning = ProcessCommandRunner(),
        store: SnapshotStore = SnapshotStore()
    ) {
        self.runner = runner
        self.store = store
    }

    public func execute(plan: RepairPlan, selectedActionIDs: Set<String>) async -> RepairRun {
        var run = RepairRun(plan: plan)
        do {
            try store.save(plan: plan)
        } catch {
            run.steps.append(
                RepairStepResult(
                    actionID: "snapshot",
                    title: "保存修复快照",
                    exitCode: 1,
                    output: error.localizedDescription,
                    succeeded: false
                )
            )
            run.state = .failed
            run.finishedAt = Date()
            return run
        }

        let actions = plan.actions.filter { selectedActionIDs.contains($0.id) }
        for action in actions {
            var result = await execute(action: action, snapshot: plan.snapshot)
            if result.succeeded, action.id == "dns-set" || action.id == "dns-auto" {
                result = await verifyDNS(action: action, initial: result)
            }
            run.steps.append(result)
            if !result.succeeded {
                run.state = .failed
                break
            }
        }
        run.finishedAt = Date()
        if run.state != .failed {
            run.state = run.steps.allSatisfy(\.succeeded) ? .completed : .partiallyCompleted
        }
        return run
    }

    private func verifyDNS(action: RepairAction, initial: RepairStepResult) async -> RepairStepResult {
        guard let service = action.service else { return initial }
        let readback = await runner.run(networksetup, arguments: ["-getdnsservers", service], timeout: 10)
        let actual = NetworkParsing.dnsServers(readback.stdout)
        let expected = action.id == "dns-auto" ? [] : action.dnsServers
        let matches = readback.succeeded && Set(actual) == Set(expected)
        return RepairStepResult(
            actionID: initial.actionID,
            title: initial.title,
            startedAt: initial.startedAt,
            finishedAt: Date(),
            exitCode: matches ? 0 : 1,
            output: [
                initial.output,
                "切换后实际 DNS：\(actual.isEmpty ? "自动获取" : actual.joined(separator: "、"))",
                "预期 DNS：\(expected.isEmpty ? "自动获取" : expected.joined(separator: "、"))"
            ].filter { !$0.isEmpty }.joined(separator: "\n"),
            succeeded: matches
        )
    }

    public func rollback(run: RepairRun) async -> RepairRun {
        var rolledBack = run
        guard run.steps.contains(where: \.succeeded) else {
            rolledBack.rollbackSteps.append(
                RepairStepResult(
                    actionID: "rollback",
                    title: "回滚本次修复",
                    exitCode: 0,
                    output: "本次运行没有成功的修复步骤，无需回滚。",
                    succeeded: true
                )
            )
            rolledBack.finishedAt = Date()
            rolledBack.state = run.state
            return rolledBack
        }
        if run.steps.contains(where: { $0.succeeded }) {
            let currentSnapshot = await SystemNetworkCollector(runner: runner).captureSnapshot(includeHosts: true)
            let preRollbackPlan = RepairPlan(
                snapshot: currentSnapshot,
                actions: [],
                summary: "回滚 \(run.plan.id.uuidString) 前的当前配置"
            )
            do {
                try store.save(plan: preRollbackPlan)
            } catch {
                rolledBack.rollbackSteps.append(
                    RepairStepResult(
                        actionID: "pre-rollback-snapshot",
                        title: "保存回滚前快照",
                        exitCode: 1,
                        output: error.localizedDescription,
                        succeeded: false
                    )
                )
                rolledBack.finishedAt = Date()
                rolledBack.state = .failed
                return rolledBack
            }
        }
        let actions = run.plan.actions.filter { action in
            run.steps.contains(where: { $0.actionID == action.id && $0.succeeded })
        }.reversed()
        for action in actions {
            let step: RepairStepResult
            switch action.id {
            case "disable-dead-proxy":
                step = await rollbackProxy(snapshot: run.plan.snapshot, action: action)
            case "dns-set":
                step = await rollbackDNS(snapshot: run.plan.snapshot, action: action)
            case "dns-auto":
                step = await rollbackDNS(snapshot: run.plan.snapshot, action: action)
            case "dns-flush":
                step = RepairStepResult(
                    actionID: action.id,
                    title: "回滚 DNS 缓存刷新",
                    exitCode: 0,
                    output: "缓存刷新无持久配置变化，无需恢复。",
                    succeeded: true
                )
            case "dhcp-renew":
                step = RepairStepResult(
                    actionID: action.id,
                    title: "回滚 DHCP 续租",
                    exitCode: 0,
                    output: "租约变化由 DHCP 服务管理；未修改持久配置。",
                    succeeded: true
                )
            case "hosts-comment-suspicious":
                step = await rollbackHosts(snapshot: run.plan.snapshot)
            default:
                step = RepairStepResult(
                    actionID: action.id,
                    title: "回滚 \(action.title)",
                    exitCode: 1,
                    output: "此动作没有可逆持久配置，需人工复核。",
                    succeeded: false
                )
            }
            rolledBack.rollbackSteps.append(step)
        }
        rolledBack.finishedAt = Date()
        rolledBack.state = rolledBack.rollbackSteps.allSatisfy(\.succeeded) ? .rolledBack : .partiallyCompleted
        return rolledBack
    }

    private func execute(action: RepairAction, snapshot: NetworkSnapshot) async -> RepairStepResult {
        let started = Date()
        let output: CommandOutput
        switch action.id {
        case "dns-flush":
            let first = await runner.run(dscacheutil, arguments: ["-flushcache"], timeout: 8)
            let second = await runner.run(killall, arguments: ["-HUP", "mDNSResponder"], timeout: 8)
            output = merge([first, second])
        case "disable-dead-proxy":
            guard let service = action.service else {
                return skipped(action, reason: "没有活动网络服务")
            }
            output = await disableProxies(service: service)
        case "dns-set":
            guard let service = action.service else {
                return skipped(action, reason: "没有活动网络服务")
            }
            let servers = action.dnsServers
            guard !servers.isEmpty else {
                return skipped(action, reason: "DNS 服务器地址为空")
            }
            let first = await runner.run(networksetup, arguments: ["-setdnsservers", service] + servers, timeout: 10)
            let second = await runner.run(dscacheutil, arguments: ["-flushcache"], timeout: 8)
            let third = await runner.run(killall, arguments: ["-HUP", "mDNSResponder"], timeout: 8)
            output = merge([first, second, third])
        case "dns-auto":
            guard let service = action.service else {
                return skipped(action, reason: "没有活动网络服务")
            }
            let first = await runner.run(networksetup, arguments: ["-setdnsservers", service, "Empty"], timeout: 10)
            let second = await runner.run(dscacheutil, arguments: ["-flushcache"], timeout: 8)
            let third = await runner.run(killall, arguments: ["-HUP", "mDNSResponder"], timeout: 8)
            output = merge([first, second, third])
        case "dhcp-renew":
            guard let device = snapshot.primaryInterface?.device,
                  !NetworkInterfaceInfo.isTunnelDevice(device) else {
                return skipped(action, reason: "没有可续租的物理网络接口（VPN 隧道不支持 DHCP 续租）")
            }
            output = await runner.run(ipconfig, arguments: ["renew", device], timeout: 20)
        case "hosts-comment-suspicious":
            guard let original = snapshot.hostsContent else {
                return skipped(action, reason: "没有可用的 hosts 快照")
            }
            output = await updateHosts(original: original)
        case "wifi-cycle":
            guard let primary = snapshot.primaryInterface,
                  primary.kind == "wifi",
                  !NetworkInterfaceInfo.isTunnelDevice(primary.device) else {
                return skipped(action, reason: "没有 Wi-Fi 设备")
            }
            output = await runner.run(networksetup, arguments: ["-setairportpower", primary.device, "on"], timeout: 12)
        default:
            return skipped(action, reason: "尚未实现该动作")
        }
        return RepairStepResult(
            actionID: action.id,
            title: action.title,
            startedAt: started,
            finishedAt: Date(),
            exitCode: Int(output.exitCode),
            output: redact(output.combined),
            succeeded: output.succeeded
        )
    }

    private func disableProxies(service: String) async -> CommandOutput {
        let commands: [[String]] = [
            ["-setwebproxystate", service, "off"],
            ["-setsecurewebproxystate", service, "off"],
            ["-setsocksfirewallproxystate", service, "off"],
            ["-setautoproxystate", service, "off"]
        ]
        var outputs: [CommandOutput] = []
        for arguments in commands {
            outputs.append(await runner.run(networksetup, arguments: arguments, timeout: 10))
        }
        return merge(outputs)
    }

    private func rollbackProxy(snapshot: NetworkSnapshot, action: RepairAction) async -> RepairStepResult {
        guard let service = action.service else {
            return RepairStepResult(actionID: action.id, title: "恢复系统代理", exitCode: 1, output: "缺少网络服务", succeeded: false)
        }
        let enabled = snapshot.proxies.filter(\.enabled)
        guard !enabled.isEmpty else {
            return RepairStepResult(
                actionID: action.id,
                title: "恢复系统代理",
                exitCode: 0,
                output: "快照中没有已启用的系统代理，无需恢复。",
                succeeded: true
            )
        }

        // 关闭动作只改了 state，没有擦除服务器、端口和认证凭据，所以回滚只需把
        // state 重新打开。用 -set...proxy 重写参数会丢失凭据，且参数数量不对时
        // networksetup 会直接返回 "The parameters were not valid"。
        var outputs: [CommandOutput] = []
        var failures: [String] = []
        for proxy in enabled {
            let stateFlag: String
            let readbackFlag: String
            switch proxy.kind {
            case .http:
                stateFlag = "-setwebproxystate"
                readbackFlag = "-getwebproxy"
            case .https:
                stateFlag = "-setsecurewebproxystate"
                readbackFlag = "-getsecurewebproxy"
            case .socks:
                stateFlag = "-setsocksfirewallproxystate"
                readbackFlag = "-getsocksfirewallproxy"
            case .pac:
                stateFlag = "-setautoproxystate"
                readbackFlag = "-getautoproxyurl"
            }
            let output = await runner.run(networksetup, arguments: [stateFlag, service, "on"], timeout: 10)
            outputs.append(output)
            guard output.succeeded else {
                failures.append("\(stateFlag) 失败：\(redact(output.combined))")
                continue
            }
            let readback = await runner.run(networksetup, arguments: [readbackFlag, service], timeout: 10)
            let isEnabled = proxy.kind == .pac
                ? NetworkParsing.pac(readback.stdout).enabled
                : NetworkParsing.proxy(readback.stdout).enabled
            if !readback.succeeded || !isEnabled {
                failures.append("\(proxy.kind.rawValue) 代理回读未处于启用状态：\(redact(readback.combined))")
            }
        }
        let combined = merge(outputs)
        let succeeded = combined.succeeded && failures.isEmpty
        let detail = ([combined.combined] + failures)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return RepairStepResult(
            actionID: action.id,
            title: "恢复系统代理",
            exitCode: succeeded ? 0 : (Int(combined.exitCode) == 0 ? 1 : Int(combined.exitCode)),
            output: redact(detail),
            succeeded: succeeded
        )
    }

    private func rollbackDNS(snapshot: NetworkSnapshot, action: RepairAction) async -> RepairStepResult {
        guard let service = action.service ?? snapshot.activeService else {
            return RepairStepResult(actionID: action.id, title: "恢复 DNS", exitCode: 1, output: "缺少网络服务", succeeded: false)
        }
        let arguments: [String]
        if snapshot.dns.isAutomatic {
            arguments = ["-setdnsservers", service, "Empty"]
        } else {
            arguments = ["-setdnsservers", service] + snapshot.dns.servers
        }
        let first = await runner.run(networksetup, arguments: arguments, timeout: 10)
        let second = await runner.run(dscacheutil, arguments: ["-flushcache"], timeout: 8)
        let third = await runner.run(killall, arguments: ["-HUP", "mDNSResponder"], timeout: 8)
        let combined = merge([first, second, third])
        return RepairStepResult(
            actionID: action.id,
            title: "恢复 DNS 配置",
            exitCode: Int(combined.exitCode),
            output: redact(combined.combined),
            succeeded: combined.succeeded
        )
    }

    private func updateHosts(original: String) async -> CommandOutput {
        let timestamp = Int(Date().timeIntervalSince1970)
        let backup = "/etc/hosts.netdoctor-backup-\(timestamp)"
        let temporary = "/tmp/netdoctor-hosts-\(UUID().uuidString)"
        let filtered = original.components(separatedBy: .newlines).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#") else { return line }
            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { return line }
            let ip = String(parts[0])
            let host = String(parts[1]).lowercased()
            let safe = ["localhost", "broadcasthost", "ip6-localhost", "ip6-loopback"]
            if (ip == "127.0.0.1" || ip == "0.0.0.0") && !safe.contains(host) {
                return "# netdoctor-removed " + line
            }
            return line
        }.joined(separator: "\n")
        do {
            try filtered.write(toFile: temporary, atomically: true, encoding: .utf8)
        } catch {
            return CommandOutput(stdout: "", stderr: "写入临时 hosts 失败：\(error.localizedDescription)", exitCode: 1)
        }
        let command = [
            "set -e",
            "cp \(shellQuote(hostsPath)) \(shellQuote(backup))",
            "cp \(shellQuote(temporary)) \(shellQuote(hostsPath))",
            "chmod 644 \(shellQuote(hostsPath))",
            "rm -f \(shellQuote(temporary))"
        ].joined(separator: "; ")
        let output = await runPrivileged(command)
        if !output.succeeded {
            _ = try? FileManager.default.removeItem(atPath: temporary)
        }
        return output
    }

    private func rollbackHosts(snapshot: NetworkSnapshot) async -> RepairStepResult {
        guard let original = snapshot.hostsContent else {
            return RepairStepResult(actionID: "hosts-comment-suspicious", title: "恢复 hosts", exitCode: 1, output: "快照没有 hosts 原文", succeeded: false)
        }
        let temporary = "/tmp/netdoctor-hosts-rollback-\(UUID().uuidString)"
        do {
            try original.write(toFile: temporary, atomically: true, encoding: .utf8)
        } catch {
            return RepairStepResult(actionID: "hosts-comment-suspicious", title: "恢复 hosts", exitCode: 1, output: error.localizedDescription, succeeded: false)
        }
        let command = [
            "set -e",
            "cp \(shellQuote(hostsPath)) \(shellQuote(hostsPath + ".netdoctor-before-rollback"))",
            "cp \(shellQuote(temporary)) \(shellQuote(hostsPath))",
            "chmod 644 \(shellQuote(hostsPath))",
            "rm -f \(shellQuote(temporary))"
        ].joined(separator: "; ")
        let output = await runPrivileged(command)
        return RepairStepResult(
            actionID: "hosts-comment-suspicious",
            title: "恢复 hosts",
            exitCode: Int(output.exitCode),
            output: redact(output.combined),
            succeeded: output.succeeded
        )
    }

    private func runPrivileged(_ command: String) async -> CommandOutput {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        return await runner.run(osascript, arguments: ["-e", script], timeout: 30)
    }

    private func merge(_ outputs: [CommandOutput]) -> CommandOutput {
        CommandOutput(
            stdout: outputs.map(\.stdout).joined(separator: "\n"),
            stderr: outputs.map(\.stderr).joined(separator: "\n"),
            exitCode: outputs.first(where: { !$0.succeeded })?.exitCode ?? 0,
            timedOut: outputs.contains(where: \.timedOut),
            durationMilliseconds: outputs.reduce(0) { $0 + $1.durationMilliseconds }
        )
    }

    private func skipped(_ action: RepairAction, reason: String) -> RepairStepResult {
        RepairStepResult(
            actionID: action.id,
            title: action.title,
            exitCode: 1,
            output: "",
            succeeded: false,
            skippedReason: reason
        )
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func redact(_ text: String) -> String {
        var result = text
        for pattern in [#"(?i)(password|token|authorization|cookie)\s*[=:]\s*\S+"#, #"(?i)https?://[^\s/@:]+:[^\s/@]+@"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "[REDACTED]")
            }
        }
        return String(result.prefix(3_000))
    }
}

public final class SnapshotStore: @unchecked Sendable {
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let root: URL

    public init(fileManager: FileManager = .default, root: URL? = nil) {
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.root = root ?? applicationSupport.appendingPathComponent("NetDoctor", isDirectory: true)
    }

    public func save(plan: RepairPlan) throws {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("repair-\(plan.id.uuidString).json")
        try encoder.encode(plan).write(to: file, options: .atomic)
        try prune()
    }

    public func saveLatestDNSRun(_ run: RepairRun) throws {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("latest-dns-run.json")
        try encoder.encode(run).write(to: file, options: .atomic)
    }

    public func clearLatestDNSRun() throws {
        let file = root.appendingPathComponent("latest-dns-run.json")
        guard fileManager.fileExists(atPath: file.path) else { return }
        try fileManager.removeItem(at: file)
    }

    public func latestDNSRun() throws -> RepairRun? {
        let file = root.appendingPathComponent("latest-dns-run.json")
        guard fileManager.fileExists(atPath: file.path) else { return nil }
        return try decoder.decode(RepairRun.self, from: Data(contentsOf: file))
    }

    public func loadAll() throws -> [RepairPlan] {
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        return try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("repair-") && $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(RepairPlan.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func latest() throws -> RepairPlan? {
        try loadAll().first
    }

    private func prune() throws {
        let files = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
            .filter { $0.lastPathComponent.hasPrefix("repair-") && $0.pathExtension == "json" }
            .sorted {
                let left = try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate
                let right = try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate
                return (left ?? .distantPast) > (right ?? .distantPast)
            }
        for file in files.dropFirst(10) {
            try? fileManager.removeItem(at: file)
        }
    }
}
