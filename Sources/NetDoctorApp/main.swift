import AppKit
import SwiftUI
import CoreLocation
import UserNotifications
import Network
import ServiceManagement
import NetDoctorCore

@main
enum NetDoctorMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var locationManager: CLLocationManager?
    private var statusItem: NSStatusItem?
    private var monitorModel: AppModel?
    private var pathMonitor: NWPathMonitor?
    private var pathTracker = MonitorPathChangeTracker()
    private var observerTokens: [NSObjectProtocol] = []
    private var windowCloseObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        monitorModel = model
        let rootView = ContentView(model: model)
            .frame(minWidth: 980, minHeight: 680)
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "网络诊断与修复"
        window.setContentSize(NSSize(width: 1180, height: 780))
        window.minSize = NSSize(width: 980, height: 680)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        if !model.monitorSettings.menuBarOnly {
            window.makeKeyAndOrderFront(nil)
        }
        self.window = window
        observeSystemEvents()
        refreshStatusItem()
        requestLocationAuthorization()
        if !model.monitorSettings.menuBarOnly {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        let status = NSMenuItem(title: "网络状态：未知", action: nil, keyEquivalent: "")
        status.tag = 100
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "打开 NetDoctor", action: #selector(showWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "立即检查", action: #selector(runMonitorNow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "暂停 30 分钟", action: #selector(pauseThirtyMinutes), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "暂停 1 小时", action: #selector(pauseOneHour), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "恢复监测", action: #selector(resumeMonitoringNow), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "关闭监测", action: #selector(disableMonitoring), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q"))
        for item in menu.items { item.target = self }
        return menu
    }

    private func observeSystemEvents() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observerTokens.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleWake()
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.monitorModel?.refreshNotificationAuthorization()
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(
                forName: .netDoctorMonitorStateChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshStatusItem()
                }
            }
        )
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      monitorModel?.monitorSettings.menuBarOnly == true,
                      monitorModel?.monitorSettings.enabled == true else { return }
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    private func refreshStatusItem() {
        guard let model = monitorModel else { return }
        if model.monitorSettings.enabled, statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.menu = makeStatusMenu()
            statusItem = item
            startPathMonitor()
        }
        guard model.monitorSettings.enabled, let currentItem = statusItem else {
            pathMonitor?.cancel()
            pathMonitor = nil
            pathTracker = MonitorPathChangeTracker()
            if let currentItem = self.statusItem {
                NSStatusBar.system.removeStatusItem(currentItem)
                self.statusItem = nil
            }
            return
        }
        let description = "NetDoctor：\(model.monitorHealth.label)"
        currentItem.button?.image = NSImage(
            systemSymbolName: model.monitorHealth.systemImage,
            accessibilityDescription: description
        )
        currentItem.button?.toolTip = "\(description)\n\(model.monitorStatusText())"
        if let item = currentItem.menu?.item(withTag: 100) {
            item.title = "\(description) · \(model.monitorStatusText())"
        }
        if let pause30 = currentItem.menu?.item(withTitle: "暂停 30 分钟") {
            pause30.isEnabled = !model.isMonitorPaused
        }
        if let pause60 = currentItem.menu?.item(withTitle: "暂停 1 小时") {
            pause60.isEnabled = !model.isMonitorPaused
        }
        if let resume = currentItem.menu?.item(withTitle: "恢复监测") {
            resume.isEnabled = model.isMonitorPaused
        }
        if pathMonitor == nil { startPathMonitor() }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }
            let signature = MonitorPathSignature(
                status: String(describing: path.status),
                interfaces: interfaces,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained
            )
            Task { @MainActor [weak self] in
                guard let self, pathTracker.shouldTrigger(signature) else { return }
                monitorModel?.runMonitorForEvent(reason: "网络已切换")
            }
        }
        monitor.start(queue: DispatchQueue(label: "NetDoctor.PathMonitor"))
        pathMonitor = monitor
    }

    private func handleWake() {
        monitorModel?.runMonitorForEvent(reason: "Mac 已唤醒")
        refreshStatusItem()
    }

    @objc private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func runMonitorNow() {
        monitorModel?.runMonitoredCheck()
    }

    @objc private func pauseThirtyMinutes() {
        monitorModel?.pauseMonitoring(minutes: 30)
    }

    @objc private func pauseOneHour() {
        monitorModel?.pauseMonitoring(minutes: 60)
    }

    @objc private func resumeMonitoringNow() {
        guard let model = monitorModel else { return }
        model.resumeMonitoring()
    }

    @objc private func disableMonitoring() {
        monitorModel?.setMonitoringEnabled(false)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func requestLocationAuthorization() {
        let manager = CLLocationManager()
        manager.delegate = self
        locationManager = manager
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(monitorModel?.monitorSettings.enabled ?? false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        pathMonitor?.cancel()
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
        observerTokens.removeAll()
    }
}

extension AppDelegate: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager.authorizationStatus == .authorizedAlways
            || manager.authorizationStatus == .authorized else { return }
        Task { @MainActor in
            NotificationCenter.default.post(name: .netDoctorLocationAuthorizationChanged, object: nil)
        }
    }
}

extension Notification.Name {
    static let netDoctorLocationAuthorizationChanged = Notification.Name("NetDoctorLocationAuthorizationChanged")
    static let netDoctorMonitorStateChanged = Notification.Name("NetDoctorMonitorStateChanged")
}

@MainActor
final class AppModel: ObservableObject {
    @Published var report: DiagnosticReport?
    @Published var liveSnapshot: NetworkSnapshot?
    @Published var liveResults: [CheckResult] = []
    @Published var diagnosticProgressText: String?
    @Published var isDiagnosing = false
    @Published var isRepairing = false
    @Published var selectedActionIDs: Set<String> = []
    @Published var includeHosts = false
    @Published var includeNetworkQuality = false
    @Published var logLines: [LogLine] = []
    @Published var lastRun: RepairRun?
    @Published var errorMessage: String?
    @Published var dnsBenchmarkResults: [DNSBenchmarkResult] = []
    @Published var dnsBenchmarkElapsedMilliseconds: Int?
    @Published var isBenchmarkingDNS = false
    @Published var dnsBenchmarkMessage: String?
    @Published var lastDNSRun: RepairRun?
    @Published var dnsSwitchingID: String?
    @Published var locationAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var historyEntries: [DiagnosticHistoryEntry] = []
    @Published var historyTrend = HistoryTrendBuilder.build(entries: [])
    @Published var historyTrendRange = HistoryTrendRange.day
    @Published var historyChanges: [HistoryChangeSummary] = []
    @Published var historyExportMessage: String?
    @Published var historyRetention = HistoryRetentionPolicy.last100
    @Published var historyCleanupPreview: HistoryCleanupPreview?
    @Published var historyCleanupMessage: String?
    @Published var selectedHistoryID: UUID?
    @Published var comparisonBaselineID: UUID?
    @Published var comparisonDifferences: [ConfigurationDifference] = []
    @Published var isExportingDiagnostic = false
    @Published var exportMessage: String?
    @Published var monitorSettings = NetworkMonitorSettings()
    @Published var monitorLastCheckedAt: Date?
    @Published var monitorHealth: MonitorHealth = .unknown
    @Published var isMonitoringCheckRunning = false
    @Published var monitorPausedUntil: Date?
    @Published var notificationAuthorization: UNAuthorizationStatus = .notDetermined
    @Published var notificationMessage: String?
    @Published var launchAtLogin = false
    @Published var launchAtLoginMessage: String?
    @Published var appDiagnosticKind: AppDiagnosticKind = .browser
    @Published var appDiagnosticTarget = ""
    @Published var appConnectionDiagnosis: AppConnectionDiagnosis?
    @Published var isDiagnosingAppConnection = false
    @Published var appDiagnosticMessage: String?
    @Published var proxyNodeDiagnosis: ProxyNodeDiagnosis?
    @Published var isDiagnosingProxyNode = false
    @Published var proxyNodeMessage: String?
    @Published var diagnosticActivities: [DiagnosticActivity] = []
    @Published var dnsBenchmarkActivities: [DiagnosticActivity] = []
    @Published var appDiagnosticActivities: [DiagnosticActivity] = []
    @Published var appDiagnosticDurationMilliseconds: Int?
    @Published var proxyNodeActivities: [DiagnosticActivity] = []
    @Published var selectedHistoryIDs: Set<UUID> = []
    @Published var isDeletingHistory = false
    /// 当前界面展示的报告来源；监测检查完成时不会覆盖用户正在查看的历史报告。
    @Published var isViewingHistoryReport = false
    /// 历史页“检查过程”所用的活动记录，来自所选历史报告。
    @Published var selectedHistoryActivities: [DiagnosticActivity] = []

    private let engine = DiagnosticEngine()
    private let repairService = RepairService()
    private let dnsService = DNSBenchmarkService()
    private let snapshotStore = SnapshotStore()
    private let historyStore = DiagnosticHistoryStore()
    private let historySettingsStore = DiagnosticHistorySettingsStore()
    private let exportService = DiagnosticExportService()
    private let appConnectionService = AppConnectionDiagnosticService()
    private let proxyNodeService = ProxyNodeDiagnosticService()
    private let monitorStore = NetworkMonitorSettingsStore()
    private var monitorTimer: Timer?
    private var pauseTimer: Timer?

    init() {
        lastDNSRun = try? snapshotStore.latestDNSRun()
        historyRetention = historySettingsStore.load().retention
        let monitorState = monitorStore.load()
        monitorSettings = monitorState.settings
        monitorLastCheckedAt = monitorState.lastCheckedAt
        monitorHealth = monitorState.lastHealth
        monitorPausedUntil = monitorState.pausedUntil
        reloadHistory()
        NotificationCenter.default.addObserver(
            forName: .netDoctorLocationAuthorizationChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.locationAuthorizationStatus = CLLocationManager().authorizationStatus
                self?.runDiagnosis(clearLog: false)
            }
        }
        scheduleMonitor()
        refreshLaunchAtLogin()
        refreshNotificationAuthorization()
        if monitorSettings.enabled {
            requestNotificationAuthorizationIfNeeded()
        }
        if !isMonitorPaused, MonitorTimerPolicy.shouldRunAfterLaunch(
            enabled: monitorSettings.enabled,
            lastCheckedAt: monitorLastCheckedAt,
            now: Date(),
            intervalSeconds: monitorSettings.intervalSeconds
        ) {
            runMonitoredCheck()
        }
        NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
    }

    func setMonitoringEnabled(_ enabled: Bool) {
        monitorSettings.enabled = enabled
        if !enabled {
            monitorPausedUntil = nil
        }
        saveMonitorSettings()
        scheduleMonitor()
        if enabled {
            requestNotificationAuthorizationIfNeeded()
            runMonitoredCheck()
        }
        NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
    }

    func monitorStatusText() -> String {
        if isMonitoringCheckRunning { return "正在检查…" }
        if !monitorSettings.enabled { return "监测已关闭" }
        if isMonitorPaused, let monitorPausedUntil {
            return "已暂停至 \(monitorPausedUntil.formatted(date: .omitted, time: .shortened))"
        }
        let time = monitorLastCheckedAt?.formatted(date: .omitted, time: .shortened) ?? "尚未检查"
        return "最近检查 \(time)"
    }

    var isMonitorPaused: Bool {
        MonitorPausePolicy.isPaused(until: monitorPausedUntil, now: Date())
    }

    var nextCheckText: String {
        guard monitorSettings.enabled else { return "未安排" }
        if isMonitorPaused, let monitorPausedUntil {
            return "暂停至 \(monitorPausedUntil.formatted(date: .omitted, time: .shortened))"
        }
        guard let next = MonitorSchedulePolicy.nextCheckDate(
            lastCheckedAt: monitorLastCheckedAt,
            intervalSeconds: monitorSettings.intervalSeconds
        ) else {
            return "即将检查"
        }
        return next.formatted(date: .abbreviated, time: .shortened)
    }

    func setMenuBarOnly(_ enabled: Bool) {
        monitorSettings.menuBarOnly = enabled
        saveMonitorSettings()
    }

    func refreshLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                launchAtLoginMessage = "已设置登录时启动"
            } else {
                try SMAppService.mainApp.unregister()
                launchAtLoginMessage = "已关闭登录时启动"
            }
        } catch {
            launchAtLoginMessage = "登录启动需要从 Applications 目录运行正式 App：\(error.localizedDescription)"
        }
        refreshLaunchAtLogin()
    }

    func persistMonitorSettings() {
        saveMonitorSettings()
    }

    func setMonitorInterval(_ interval: MonitorInterval) {
        monitorSettings.intervalSeconds = interval.rawValue
        saveMonitorSettings()
        scheduleMonitor()
    }

    func pauseMonitoring(minutes: Int) {
        monitorTimer?.invalidate()
        monitorTimer = nil
        pauseTimer?.invalidate()
        pauseTimer = nil
        setMonitorPauseDate(MonitorPausePolicy.resumeDate(now: Date(), minutes: minutes))
        schedulePauseResumeIfNeeded()
        saveMonitorSettings()
        NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
    }

    func resumeMonitoring() {
        clearPause()
    }

    func clearPauseForDiagnostics() {
        clearPause()
    }

    private func clearPause() {
        monitorPausedUntil = nil
        objectWillChange.send()
        persistMonitorSettings()
        NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
        scheduleMonitor()
    }

    private func setMonitorPauseDate(_ date: Date?) {
        monitorPausedUntil = date
        objectWillChange.send()
    }

    func runMonitorForEvent(reason: String) {
        guard monitorSettings.enabled,
              !isMonitorPaused,
              reason == "网络已切换" ? monitorSettings.checkOnNetworkChange : monitorSettings.checkOnWake,
              MonitorTimerPolicy.shouldRunForEvent(
                lastCheckedAt: monitorLastCheckedAt,
                now: Date()
              ) else { return }
        runMonitoredCheck(trigger: reason)
    }

    func runMonitoredCheck(trigger: String? = nil) {
        // 监测是后台任务：任何前台诊断或修复在跑时直接跳过本轮，不打断用户操作。
        guard !isMonitoringCheckRunning, !isDiagnosing, !isRepairing,
              !isDiagnosingAppConnection, !isDiagnosingProxyNode, !isBenchmarkingDNS else { return }
        guard !isMonitorPaused else { return }
        isMonitoringCheckRunning = true
        errorMessage = nil
        // 监测不打断用户正在看的内容：只有在用户没有查看历史报告时才刷新诊断页。
        let showsLiveResults = !isViewingHistoryReport
        if showsLiveResults {
            liveSnapshot = nil
            liveResults = []
            diagnosticActivities = []
        }
        monitorLastCheckedAt = Date()
        let prefix = trigger.map { "\($0)，" } ?? ""
        if showsLiveResults {
            diagnosticProgressText = "持续监测：\(prefix)正在读取网络配置…"
        }
        saveMonitorSettings()
        NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
        Task {
            var report: DiagnosticReport?
            for await event in engine.diagnoseStream(includeHosts: false, includeNetworkQuality: false) {
                switch event {
                case .progress(let stage, let elapsed):
                let activity = DiagnosticActivity(id: "monitor-\(stage)-\(elapsed > 0 ? "done" : "start")", title: stage, detail: elapsed > 0 ? "检查完成" : "正在检查", stage: elapsed > 0 ? .completed : .running, durationMilliseconds: elapsed)
                if showsLiveResults { diagnosticActivities.append(activity) }
                case .snapshot(let snapshot):
                    if showsLiveResults {
                        liveSnapshot = snapshot
                        diagnosticProgressText = "持续监测：\(prefix)配置已读取，正在逐项检测…"
                    }
                case .result(let result):
                    if showsLiveResults {
                        liveResults.append(result)
                        diagnosticProgressText = "持续监测：\(prefix)已完成 \(liveResults.count) 项：\(result.title)"
                    }
                case .finished(let finished):
                    report = finished
                case .failed(let message):
                    errorMessage = message
                    diagnosticProgressText = nil
                    isMonitoringCheckRunning = false
                    NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
                    return
                }
            }

            guard let report else {
                diagnosticProgressText = nil
                isMonitoringCheckRunning = false
                return
            }
            if showsLiveResults {
                liveSnapshot = report.snapshot
                liveResults = report.results
                self.report = report
                selectedActionIDs = Set(report.repairPlan?.actions.filter(\.isSelectedByDefault).map(\.id) ?? [])
            }
            let outcome = MonitorCheckOutcome(report: report, previousHealth: monitorHealth)
            monitorHealth = outcome.health
            monitorLastCheckedAt = report.finishedAt
            saveMonitorSettings()
            if let entry = try? historyStore.save(report) {
                historyEntries.insert(entry, at: 0)
                rebuildHistoryInsights()
                refreshHistoryCleanupPreview()
            }
            notifyIfNeeded(outcome)
            diagnosticProgressText = nil
            isMonitoringCheckRunning = false
            NotificationCenter.default.post(name: .netDoctorMonitorStateChanged, object: nil)
        }
    }

    private func scheduleMonitor() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        guard monitorSettings.enabled, !isMonitorPaused else {
            schedulePauseResumeIfNeeded()
            return
        }
        pauseTimer?.invalidate()
        pauseTimer = nil
        setMonitorPauseDate(nil)
        monitorTimer = Timer.scheduledTimer(
            withTimeInterval: MonitorTimerPolicy.interval(seconds: monitorSettings.intervalSeconds),
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.runMonitoredCheck()
            }
        }
        RunLoop.main.add(monitorTimer!, forMode: .common)
    }

    private func schedulePauseResumeIfNeeded() {
        guard monitorSettings.enabled,
              let monitorPausedUntil,
              monitorPausedUntil > Date() else { return }
        let delay = monitorPausedUntil.timeIntervalSinceNow
        pauseTimer?.invalidate()
        pauseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resumeMonitoring()
            }
        }
        if let pauseTimer {
            RunLoop.main.add(pauseTimer, forMode: .common)
        }
    }

    private func saveMonitorSettings() {
        try? monitorStore.save(
            NetworkMonitorState(
                settings: monitorSettings,
                lastCheckedAt: monitorLastCheckedAt,
                lastHealth: monitorHealth,
                pausedUntil: monitorPausedUntil
            )
        )
    }

    private func notifyIfNeeded(_ outcome: MonitorCheckOutcome) {
        if monitorSettings.notifyOnError, outcome.shouldNotifyError {
            postNotification(
                title: "网络异常",
                body: outcome.health == .unhealthy ? "检测到网络错误，请打开 NetDoctor 查看。" : "检测到网络警告，请打开 NetDoctor 查看。"
            )
        }
        if monitorSettings.notifyOnRecovery, outcome.shouldNotifyRecovery {
            postNotification(title: "网络已恢复", body: "NetDoctor 检测到网络已恢复正常。")
        }
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    func refreshNotificationAuthorization() {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationAuthorization = settings.authorizationStatus
        }
    }

    func requestNotificationAuthorizationIfNeeded() {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            notificationAuthorization = settings.authorizationStatus
            guard settings.authorizationStatus == .notDetermined else { return }
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                notificationAuthorization = granted ? .authorized : .denied
                notificationMessage = granted ? "通知权限已开启" : "通知权限未开启"
            } catch {
                let latest = await center.notificationSettings()
                notificationAuthorization = latest.authorizationStatus
                if latest.authorizationStatus == .denied {
                    notificationMessage = "通知权限已关闭，请到系统设置中开启"
                } else {
                    notificationMessage = "当前运行环境未注册通知服务；请从 Finder 或 Applications 启动 App 后重试。"
                }
            }
        }
    }

    func sendTestNotification() {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationAuthorization = settings.authorizationStatus
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                postNotification(
                    title: "NetDoctor 测试通知",
                    body: "通知已配置成功；网络异常与恢复提醒会出现在这里。"
                )
                notificationMessage = "测试通知已发送"
            case .denied:
                notificationMessage = "通知权限已关闭，请到系统设置中开启"
            case .notDetermined:
                requestNotificationAuthorizationIfNeeded()
                notificationMessage = "请先允许通知，再发送测试通知"
            @unknown default:
                notificationMessage = "当前系统无法确认通知权限"
            }
        }
    }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
            NSWorkspace.shared.open(url)
        }
    }

    var notificationPermissionText: String {
        switch notificationAuthorization {
        case .authorized: "已允许"
        case .provisional: "临时允许"
        case .denied: "已关闭"
        case .ephemeral: "临时授权"
        case .notDetermined: "尚未询问"
        @unknown default: "未知"
        }
    }

    var plan: RepairPlan? { report?.repairPlan }

    var statusCounts: (ok: Int, warning: Int, error: Int, info: Int, unknown: Int) {
        let results = report?.results ?? []
        return (
            results.filter { $0.status == .ok }.count,
            results.filter { $0.status == .warning }.count,
            results.filter { $0.status == .error }.count,
            results.filter { $0.status == .info }.count,
            results.filter { $0.status == .unknown }.count
        )
    }

    func diagnose() {
        runDiagnosis(clearLog: true)
    }

    func runAppConnectionDiagnosis() {
        guard !isDiagnosingAppConnection else { return }
        // 与主诊断/监测/代理检测共用系统采集，并发会互相拖慢并可能读到不同时间点的状态。
        guard !isDiagnosing, !isMonitoringCheckRunning, !isDiagnosingProxyNode, !isRepairing else {
            appDiagnosticMessage = "主诊断、监测或代理检测正在运行，请等待完成后再试。"
            return
        }
        isDiagnosingAppConnection = true
        appDiagnosticMessage = "正在解析应用代理与直连路径…"
        appDiagnosticActivities = []
        let started = Date()
        appDiagnosticActivities.append(DiagnosticActivity(id: "app-snapshot", title: "实时网络状态", detail: "正在读取系统代理、VPN 与 DNS", stage: .running))
        let kind = appDiagnosticKind
        let target = appDiagnosticTarget
        Task {
                let snapshot = await SystemNetworkCollector().captureSnapshot(includeHosts: false)
                appDiagnosticActivities.append(DiagnosticActivity(id: "app-snapshot-done", title: "实时网络状态", detail: "读取完成", stage: .completed, durationMilliseconds: DiagnosticTiming.milliseconds(since: started)))
                var diagnosis: AppConnectionDiagnosis?
                for await event in appConnectionService.diagnoseStream(kind: kind, rawTarget: target, snapshot: snapshot) {
                    switch event {
                    case .activity(let activity):
                        appDiagnosticActivities.append(activity)
                    case .finished(let result):
                        diagnosis = result
                    case .failed(let message):
                        appDiagnosticMessage = message
                        appDiagnosticDurationMilliseconds = DiagnosticTiming.milliseconds(since: started)
                        isDiagnosingAppConnection = false
                        return
                    }
                }
                guard let diagnosis else {
                    appDiagnosticMessage = "诊断失败：目标地址无效或没有返回结果"
                    appDiagnosticDurationMilliseconds = DiagnosticTiming.milliseconds(since: started)
                    isDiagnosingAppConnection = false
                    return
                }
                appConnectionDiagnosis = diagnosis
                appDiagnosticMessage = diagnosis.verdict
                appDiagnosticDurationMilliseconds = DiagnosticTiming.milliseconds(since: started)
                appDiagnosticActivities.append(DiagnosticActivity(id: "app-finished", title: "应用路径诊断", detail: diagnosis.verdict, stage: .completed, durationMilliseconds: DiagnosticTiming.milliseconds(since: started)))
            isDiagnosingAppConnection = false
        }
    }

    func runProxyNodeDiagnosis() {
        guard !isDiagnosingProxyNode else { return }
        guard !isDiagnosing, !isMonitoringCheckRunning, !isDiagnosingAppConnection, !isRepairing else {
            proxyNodeMessage = "主诊断、监测或应用诊断正在运行，请等待完成后再试。"
            return
        }
        isDiagnosingProxyNode = true
        proxyNodeMessage = "正在检查代理端口、出口 IP、DNS 与隧道…"
        proxyNodeActivities = []
        Task {
            let started = Date()
            let snapshot = await SystemNetworkCollector().captureSnapshot(includeHosts: false)
            let stream = proxyNodeService.diagnoseStream(snapshot: snapshot)
            var diagnosis: ProxyNodeDiagnosis?
            for await event in stream {
                switch event {
                case .activity(let activity):
                    proxyNodeActivities.append(activity)
                    appendLog("[代理/VPN \(activity.stage == .running ? "开始" : "完成")] \(activity.title)：\(activity.detail) \(DiagnosticTiming.format(milliseconds: activity.durationMilliseconds))", kind: .info)
                case .finished(let result):
                    diagnosis = result
                case .failed(let message):
                    proxyNodeMessage = message
                    appendLog(message, kind: .status(.error))
                    isDiagnosingProxyNode = false
                    return
                }
            }
            guard let diagnosis else {
                proxyNodeMessage = "检测失败：未返回结果"
                isDiagnosingProxyNode = false
                return
            }
            proxyNodeDiagnosis = diagnosis
            proxyNodeMessage = "\(diagnosis.verdict) · 总耗时 \(DiagnosticTiming.format(milliseconds: DiagnosticTiming.milliseconds(since: started)))"
            isDiagnosingProxyNode = false
        }
    }

    private func runDiagnosis(clearLog: Bool) {
        guard !isDiagnosing, !isRepairing else { return }
        // 与应用诊断、代理/VPN 检测共用系统采集，并发会互相拖慢并读到不同时间点的状态。
        guard !isDiagnosingAppConnection, !isDiagnosingProxyNode else {
            errorMessage = "应用诊断或代理/VPN 检测正在运行，请等待完成后再开始诊断。"
            return
        }
        isDiagnosing = true
        errorMessage = nil
        isViewingHistoryReport = false
        selectedHistoryActivities = []
        if clearLog {
            logLines = []
            diagnosticActivities = []
            appendLog("开始只读网络诊断", kind: .info)
        }
        let includeHosts = includeHosts
        let includeNetworkQuality = includeNetworkQuality
        Task {
            liveSnapshot = nil
            liveResults = []
            diagnosticProgressText = "正在读取网络配置…"
            for await event in engine.diagnoseStream(includeHosts: includeHosts, includeNetworkQuality: includeNetworkQuality) {
                switch event {
                case .progress(let stage, let elapsed):
                    let completed = elapsed > 0
                    diagnosticActivities.append(DiagnosticActivity(id: "main-\(stage)-\(completed ? "done" : "start")", title: stage, detail: completed ? "检查完成" : "正在检查", stage: completed ? .completed : .running, durationMilliseconds: elapsed))
                case .snapshot(let snapshot):
                    liveSnapshot = snapshot
                    diagnosticProgressText = "配置已读取，正在逐项检测…"
                case .result(let result):
                    liveResults.append(result)
                    diagnosticProgressText = "已完成 \(liveResults.count) 项：\(result.title)"
                    appendLog("[\(result.status.rawValue)] \(result.title)：\(result.summary)（\(DiagnosticTiming.format(milliseconds: result.durationMilliseconds))）", kind: .status(result.status))
                case .finished(let report):
                    self.report = report
                    liveSnapshot = report.snapshot
                    liveResults = report.results
                    diagnosticProgressText = nil
                    selectedActionIDs = Set(report.repairPlan?.actions.filter(\.isSelectedByDefault).map(\.id) ?? [])
                    if let entry = try? historyStore.save(report) {
                        historyEntries.insert(entry, at: 0)
                        rebuildHistoryInsights()
                        refreshHistoryCleanupPreview()
                    }
                    if let plan = report.repairPlan {
                        appendLog("发现 \(plan.actions.count) 个可修复项，请检查风险和命令预览。", kind: .status(.warning))
                    } else {
                        appendLog("没有生成自动修复计划。", kind: .status(.ok))
                    }
                case .failed(let message):
                    errorMessage = message
                    diagnosticProgressText = nil
                    appendLog(message, kind: .status(.error))
                }
            }
            isDiagnosing = false
        }
    }

    func toggleAction(_ id: String) {
        if selectedActionIDs.contains(id) {
            selectedActionIDs.remove(id)
        } else {
            selectedActionIDs.insert(id)
        }
    }

    func repair() {
        guard let plan, !selectedActionIDs.isEmpty, !isRepairing, !isDiagnosing else { return }
        guard !isViewingHistoryReport else {
            errorMessage = "正在查看历史报告，不能按历史快照执行修复；请先开始新诊断。"
            return
        }
        let highRisk = plan.actions.filter { selectedActionIDs.contains($0.id) && $0.risk == .high }
        if !highRisk.isEmpty {
            let alert = NSAlert()
            alert.messageText = "确认执行高风险网络修复？"
            alert.informativeText = highRisk.map { "\($0.title)：\($0.reason)" }.joined(separator: "\n") + "\n\n执行前会保存配置快照，但仍可能短暂中断网络。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "执行")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        isRepairing = true
        errorMessage = nil
        appendLog("开始执行修复计划", kind: .status(.warning))
        Task {
            var run = await repairService.execute(plan: plan, selectedActionIDs: selectedActionIDs)
            appendLog("修复步骤已执行，开始复检", kind: .info)
            run.verification = await engine.verify(snapshotBefore: plan.snapshot)
            lastRun = run
            for step in run.steps {
                appendLog("[\(step.succeeded ? "成功" : "失败")] \(step.title)：\(step.output)", kind: .status(step.succeeded ? .ok : .error))
            }
            for check in run.verification {
                appendLog("[复检 \(check.status.rawValue)] \(check.title)：\(check.summary)", kind: .status(check.status))
            }
            appendLog(run.state == .completed ? "修复与复检完成" : "修复未完全成功，请查看失败项", kind: .status(run.state == .completed ? .ok : .error))
            isRepairing = false
            // 修复后自动重新诊断：已解决的问题会从修复区消失，未解决的问题继续保留。
            runDiagnosis(clearLog: false)
        }
    }

    func rollback() {
        guard let run = lastRun, !isRepairing else { return }
        guard run.steps.contains(where: \.succeeded) else {
            errorMessage = "本次修复没有成功的步骤，无需回滚。"
            return
        }
        let alert = NSAlert()
        alert.messageText = "回滚本次修复？"
        alert.informativeText = "将使用 \(run.plan.createdAt.formatted(date: .abbreviated, time: .shortened)) 保存的配置快照恢复可逆项。执行前会再次保存当前配置。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "回滚")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isRepairing = true
        Task {
            let rolled = await repairService.rollback(run: run)
            lastRun = rolled
            for step in rolled.rollbackSteps {
                appendLog("[回滚 \(step.succeeded ? "成功" : "失败")] \(step.title)：\(step.output)", kind: .status(step.succeeded ? .ok : .error))
            }
            isRepairing = false
            runDiagnosis(clearLog: false)
        }
    }

    func copyReport() {
        guard let report else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) else {
            errorMessage = "报告编码失败"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appendLog("诊断报告已复制到剪贴板", kind: .info)
    }

    func reloadHistory() {
        historyEntries = (try? historyStore.entries()) ?? []
        selectedHistoryIDs.formIntersection(Set(historyEntries.map(\.id)))
        rebuildHistoryInsights()
        if selectedHistoryID == nil { selectedHistoryID = historyEntries.first?.id }
        if comparisonBaselineID == nil { comparisonBaselineID = historyEntries.dropFirst().first?.id }
        compareHistory()
        refreshHistoryCleanupPreview()
    }

    func toggleHistorySelection(_ id: UUID) {
        if selectedHistoryIDs.contains(id) {
            selectedHistoryIDs.remove(id)
        } else {
            selectedHistoryIDs.insert(id)
        }
    }

    func toggleAllHistorySelection() {
        // 用集合相等判断，而不是数量比较：监测新增记录后数量可能相同但内容不同，
        // 按数量判断会出现“显示全选、点了却变成清空”。
        let allIDs = Set(historyEntries.map(\.id))
        selectedHistoryIDs = selectedHistoryIDs == allIDs ? [] : allIDs
    }

    func deleteSelectedHistory() {
        guard !selectedHistoryIDs.isEmpty, !isDeletingHistory else { return }
        let selected = historyEntries.filter { selectedHistoryIDs.contains($0.id) }
        guard !selected.isEmpty else {
            selectedHistoryIDs = []
            return
        }
        let alert = NSAlert()
        alert.messageText = "删除选中的 \(selected.count) 条历史记录？"
        alert.informativeText = "选中的报告将移到废纸篓，未选中的记录不受影响。此操作不会删除当前网络配置。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isDeletingHistory = true
        do {
            let result = try historyStore.deleteEntries(ids: selectedHistoryIDs)
            historyCleanupMessage = "已删除 \(result.entryCount) 条记录，共 \(result.fileCount) 个文件，约 \(Self.formatBytes(result.byteCount))；可从废纸篓恢复。"
            selectedHistoryIDs = []
            reloadHistory()
            if let selectedHistoryID, !historyEntries.contains(where: { $0.id == selectedHistoryID }) {
                self.selectedHistoryID = historyEntries.first?.id
            }
            if let comparisonBaselineID, !historyEntries.contains(where: { $0.id == comparisonBaselineID }) {
                self.comparisonBaselineID = historyEntries.dropFirst().first?.id
            }
        } catch {
            // 部分失败时索引已经更新过，必须刷新列表，否则界面会继续显示已删除项。
            selectedHistoryIDs = []
            reloadHistory()
            if let selectedHistoryID, !historyEntries.contains(where: { $0.id == selectedHistoryID }) {
                self.selectedHistoryID = historyEntries.first?.id
            }
            if let comparisonBaselineID, !historyEntries.contains(where: { $0.id == comparisonBaselineID }) {
                self.comparisonBaselineID = historyEntries.dropFirst().first?.id
            }
            historyCleanupMessage = "批量删除失败：\(error.localizedDescription)"
        }
        isDeletingHistory = false
    }

    func setHistoryTrendRange(_ range: HistoryTrendRange) {
        historyTrendRange = range
        rebuildHistoryInsights()
    }

    private func rebuildHistoryInsights() {
        historyTrend = HistoryTrendBuilder.build(
            entries: historyEntries,
            range: historyTrendRange
        )
        historyChanges = HistoryChangeBuilder.build(entries: historyEntries)
    }

    func exportHistoryTrendCSV() {
        let csv = HistoryTrendCSVExporter.makeCSV(trend: historyTrend)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let filename = "NetDoctor-history-\(historyTrendRange.rawValue)-\(formatter.string(from: Date())).csv"
        let destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
            .appendingPathComponent(filename)
        do {
            try Data(csv.utf8).write(to: destination, options: .atomic)
            historyExportMessage = "已导出：\(filename)"
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            historyExportMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    func setHistoryRetention(_ retention: HistoryRetentionPolicy) {
        historyRetention = retention
        do {
            try historySettingsStore.save(DiagnosticHistorySettings(retention: retention))
            historyCleanupMessage = "保留策略已保存：\(retention.label)"
        } catch {
            historyCleanupMessage = "保存保留策略失败：\(error.localizedDescription)"
        }
        refreshHistoryCleanupPreview()
    }

    func refreshHistoryCleanupPreview() {
        do {
            historyCleanupPreview = try historyStore.previewCleanup(retention: historyRetention)
        } catch {
            historyCleanupPreview = nil
            historyCleanupMessage = "读取清理范围失败：\(error.localizedDescription)"
        }
    }

    func applyHistoryRetention() {
        guard let preview = historyCleanupPreview, preview.fileCount > 0 else { return }
        let alert = NSAlert()
        alert.messageText = "清理历史诊断记录？"
        alert.informativeText = "将按“\(historyRetention.label)”清理 \(preview.entryCount) 条记录、\(preview.fileCount) 个报告文件，约 \(Self.formatBytes(preview.byteCount))。\n\n文件会移到废纸篓，索引中保留策略允许的记录。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let result = try historyStore.applyRetention(retention: historyRetention)
            historyCleanupMessage = "已清理 \(result.entryCount) 条记录，释放约 \(Self.formatBytes(result.byteCount))"
            reloadHistory()
        } catch {
            historyCleanupMessage = "清理失败：\(error.localizedDescription)"
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func compareHistory() {
        guard let selectedHistoryID else {
            comparisonDifferences = []
            selectedHistoryActivities = []
            return
        }
        do {
            guard let newer = try historyStore.report(id: selectedHistoryID) else {
                comparisonDifferences = []
                selectedHistoryActivities = []
                return
            }
            // 历史页“检查过程”必须来自所选报告，而不是最近一次运行。
            selectedHistoryActivities = newer.activities.map(\.activity)
            // 只有一条记录时没有基线，此时只展示过程，不计算差异。
            guard let comparisonBaselineID,
                  let older = try historyStore.report(id: comparisonBaselineID) else {
                comparisonDifferences = []
                return
            }
            comparisonDifferences = historyStore.differences(from: older, to: newer)
        } catch {
            errorMessage = "读取历史报告失败：\(error.localizedDescription)"
        }
    }

    func exportDiagnosticPackage() {
        guard let report, !isExportingDiagnostic else { return }
        isExportingDiagnostic = true
        exportMessage = "正在生成脱敏诊断包…"
        Task {
            do {
                let destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
                let result = try await exportService.export(report: report, destinationDirectory: destination)
                exportMessage = "已导出：\(result.url.lastPathComponent)"
                NSWorkspace.shared.activateFileViewerSelecting([result.url])
            } catch {
                exportMessage = "导出失败：\(error.localizedDescription)"
            }
            isExportingDiagnostic = false
        }
    }

    func openHistoryReport(_ entry: DiagnosticHistoryEntry) {
        guard let saved = try? historyStore.report(for: entry) else { return }
        report = saved
        liveSnapshot = saved.snapshot
        liveResults = saved.results
        diagnosticActivities = saved.activities.map(\.activity)
        selectedHistoryActivities = saved.activities.map(\.activity)
        isViewingHistoryReport = true
        selectedActionIDs = Set(saved.repairPlan?.actions.filter(\.isSelectedByDefault).map(\.id) ?? [])
    }

    var dnsCandidates: [DNSCandidate] {
        guard let configuration = report?.snapshot.dns else { return DNSBenchmarkService.presets }
        return dnsService.candidates(for: configuration)
    }

    func benchmarkDNS() {
        guard let snapshot = report?.snapshot, !isBenchmarkingDNS else { return }
        guard !isViewingHistoryReport else {
            errorMessage = "正在查看历史报告，不能用历史 DNS 配置测速；请先开始新诊断。"
            return
        }
        guard !isDiagnosing, !isMonitoringCheckRunning, !isRepairing else {
            errorMessage = "诊断、监测或修复正在运行，请等待完成后再测速。"
            return
        }
        isBenchmarkingDNS = true
        dnsBenchmarkResults = []
        dnsBenchmarkActivities = []
        let started = Date()
        dnsBenchmarkElapsedMilliseconds = nil
        dnsBenchmarkMessage = "正在测试 \(dnsCandidates.count) 个 DNS，每个进行 3 次解析…"
        Task {
            let candidates = dnsCandidates
            var results: [DNSBenchmarkResult] = []
            for await event in dnsService.benchmarkStream(candidates, samples: 3) {
                switch event {
                case .activity(let activity):
                    dnsBenchmarkActivities.append(activity)
                    appendLog("[DNS \(activity.stage == .running ? "开始" : "完成")] \(activity.title)：\(activity.detail) \(DiagnosticTiming.format(milliseconds: activity.durationMilliseconds))", kind: .info)
                case .result(let result):
                    results.append(result)
                    dnsBenchmarkResults = (results + dnsBenchmarkResults.filter { $0.id != result.id })
                        .sorted { ($0.medianMilliseconds ?? .infinity) < ($1.medianMilliseconds ?? .infinity) }
                case .completed(let message):
                    if let message {
                        dnsBenchmarkMessage = message
                        errorMessage = message
                        isBenchmarkingDNS = false
                        return
                    }
                }
            }
            dnsBenchmarkResults = results.sorted { ($0.medianMilliseconds ?? .infinity) < ($1.medianMilliseconds ?? .infinity) }
            dnsBenchmarkElapsedMilliseconds = DiagnosticTiming.milliseconds(since: started)
            let usable = results.filter(\.isUsable).count
            dnsBenchmarkMessage = "测试完成：\(usable)/\(results.count) 个可用"
            for result in results {
                appendLog(
                    "[DNS] \(result.name)：\(result.medianMilliseconds.map { String(format: "%.1f ms", $0) } ?? "不可用")",
                    kind: .info
                )
            }
            _ = snapshot
            isBenchmarkingDNS = false
        }
    }

    func switchDNS(to result: DNSBenchmarkResult) {
        guard let snapshot = report?.snapshot, !isRepairing else { return }
        guard !isViewingHistoryReport else {
            errorMessage = "正在查看历史报告，不能按历史配置切换 DNS；请先开始新诊断。"
            return
        }
        guard result.kind != .currentAutomatic && result.kind != .currentManual else {
            errorMessage = "这是当前正在使用的 DNS，无需切换。"
            return
        }
        guard let plan = engine.buildDNSSwitchPlan(snapshot: snapshot, result: result) else {
            errorMessage = "该 DNS 测速不可用，不能切换。"
            return
        }
        executeDNSPlan(plan, targetID: result.id)
    }

    func restoreAutomaticDNS() {
        guard let snapshot = report?.snapshot, !isRepairing else { return }
        guard !isViewingHistoryReport else {
            errorMessage = "正在查看历史报告，不能按历史配置切换 DNS；请先开始新诊断。"
            return
        }
        guard let plan = engine.buildDNSAutomaticPlan(snapshot: snapshot) else {
            errorMessage = "没有活动网络服务，无法切换 DNS。"
            return
        }
        executeDNSPlan(plan, targetID: nil)
    }

    func restorePreviousDNS() {
        guard let run = lastDNSRun, !isRepairing else { return }
        guard !isViewingHistoryReport else {
            errorMessage = "正在查看历史报告，不能在此恢复 DNS；请先开始新诊断。"
            return
        }
        let previous = run.plan.snapshot.dns
        let previousText = previous.isAutomatic
            ? "自动 DNS（\(previous.servers.joined(separator: "、"))）"
            : previous.servers.joined(separator: "、")
        let alert = NSAlert()
        alert.messageText = "恢复切换前 DNS？"
        alert.informativeText = "将把 \(run.plan.snapshot.activeService ?? "当前服务") 恢复为：\(previousText)\n\n执行前会再次保存当前配置。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "恢复")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isRepairing = true
        Task {
            let rolled = await repairService.rollback(run: run)
            lastRun = rolled
            for step in rolled.rollbackSteps {
                appendLog(
                    "[DNS 恢复 \(step.succeeded ? "成功" : "失败")] \(step.title)：\(step.output)",
                    kind: .status(step.succeeded ? .ok : .error)
                )
            }
            let restored = await engine.refreshDNSConfiguration()
            // 自动 DNS 恢复后服务器地址由网络下发，逐个比对地址会误判失败，
            // 所以自动模式只要求“回到自动获取”。
            let restoredMatches = restored.map { current in
                previous.isAutomatic
                    ? current.isAutomatic
                    : Set(current.servers) == Set(previous.servers)
            } ?? false
            if rolled.state == .rolledBack, restoredMatches {
                lastDNSRun = nil
                try? snapshotStore.clearLatestDNSRun()
                appendLog("已恢复切换前 DNS", kind: .status(.ok))
            } else {
                errorMessage = "DNS 恢复未生效，当前 DNS 与切换前不一致；请查看执行日志。"
            }
            isRepairing = false
            await refreshDNSAfterSwitch()
        }
    }

    private func executeDNSPlan(_ plan: RepairPlan, targetID: String?) {
        let alert = NSAlert()
        alert.messageText = plan.summary
        alert.informativeText = "将执行：\n" + plan.actions.flatMap(\.commandPreview).joined(separator: "\n") + "\n\n原 DNS 会先写入配置快照。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "切换")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isRepairing = true
        dnsSwitchingID = targetID
        appendLog("开始切换 DNS：\(plan.summary)", kind: .info)
        Task {
            // 不再人为设 20 秒超时：networksetup 在独立进程里执行，超时也取消不掉，
            // 会出现“界面显示失败、DNS 却已在后台被改掉”的错位。改为等待真实结果。
            var run = await repairService.execute(
                plan: plan,
                selectedActionIDs: Set(plan.actions.map(\.id))
            )
            if run.state != .completed {
                run.verification = []
            }
            lastRun = run
            let dnsChanged = plan.actions.contains(where: { $0.id == "dns-set" || $0.id == "dns-auto" })
            // 只有真正切换成功才保留“恢复切换前 DNS”入口，失败时按钮不出现，
            // 避免用户点进去拿到一个没有可回滚步骤的空记录。
            if dnsChanged, run.state == .completed {
                lastDNSRun = run
                try? snapshotStore.saveLatestDNSRun(run)
            } else if dnsChanged {
                lastDNSRun = nil
                try? snapshotStore.clearLatestDNSRun()
                errorMessage = "DNS 切换未成功，当前 DNS 未变更；可查看执行日志确认失败原因。"
            }
            for step in run.steps {
                appendLog("[DNS \(step.succeeded ? "成功" : "失败")] \(step.title)：\(step.output)", kind: .status(step.succeeded ? .ok : .error))
            }
            isRepairing = false
            dnsSwitchingID = nil
            await refreshDNSAfterSwitch()
        }
    }

    private func refreshDNSAfterSwitch() async {
        guard let configuration = await engine.refreshDNSConfiguration() else {
            dnsBenchmarkMessage = "DNS 已切换，但读取当前 DNS 失败；请重新诊断。"
            return
        }
        if var report {
            report.snapshot.dns = configuration
            self.report = report
        }
        dnsBenchmarkMessage = "DNS 已切换为 \(configuration.servers.joined(separator: "、"))，正在重新测速…"
        let candidates = dnsService.candidates(for: configuration)
        let results = await dnsService.benchmarkAll(candidates, samples: 3)
        dnsBenchmarkResults = DNSBenchmarkService.currentFirst(results, configuration: configuration)
        dnsBenchmarkMessage = "当前 DNS：\(configuration.servers.joined(separator: "、"))"
    }

    func isCurrentDNS(_ result: DNSBenchmarkResult) -> Bool {
        guard let configuration = report?.snapshot.dns else { return false }
        return DNSBenchmarkService.isCurrent(result, configuration: configuration)
    }

    func revealSnapshotFolder() {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("NetDoctor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func openLocationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    private func appendLog(_ text: String, kind: LogKind) {
        logLines.append(LogLine(text: text, kind: kind))
    }
}

enum LogKind {
    case info
    case status(CheckStatus)
}

struct LogLine: Identifiable {
    let id = UUID()
    let text: String
    let kind: LogKind
}

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case diagnosis = "诊断"
    case proxy = "代理链路"
    case history = "历史"
    case dns = "DNS"
    case repair = "修复"
    case log = "执行日志"
    var id: String { rawValue }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var activeTab: WorkspaceTab = .diagnosis

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 260)
        } detail: {
            VStack(spacing: 0) {
                HeaderView(model: model)
                Divider()
                TabView(selection: $activeTab) {
                    DiagnosisView(model: model)
                        .tabItem { Label("诊断", systemImage: "stethoscope") }
                        .tag(WorkspaceTab.diagnosis)
                    ProxyDiagnosticsView(model: model)
                        .tabItem { Label("代理链路", systemImage: "point.3.connected.trianglepath.dotted") }
                        .tag(WorkspaceTab.proxy)
                    HistoryView(model: model)
                        .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }
                        .tag(WorkspaceTab.history)
                    DNSView(model: model)
                        .tabItem { Label("DNS", systemImage: "network") }
                        .tag(WorkspaceTab.dns)
                    RepairView(model: model)
                        .tabItem { Label("修复", systemImage: "wrench.and.screwdriver") }
                        .tag(WorkspaceTab.repair)
                    LogView(model: model)
                        .tabItem { Label("执行日志", systemImage: "terminal") }
                        .tag(WorkspaceTab.log)
                }
                .padding(24)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: model.copyReport) {
                    Label("复制报告", systemImage: "doc.on.doc")
                }
                .disabled(model.report == nil)
                Button(action: model.exportDiagnosticPackage) {
                    Label(model.isExportingDiagnostic ? "导出中" : "导出诊断包", systemImage: "square.and.arrow.down")
                }
                .disabled(model.report == nil || model.isExportingDiagnostic)
                Button(action: model.revealSnapshotFolder) {
                    Label("快照目录", systemImage: "externaldrive")
                }
            }
        }
        .alert("操作失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct SidebarView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            Section("网络") {
                if let snapshot = model.report?.snapshot {
                    Label(snapshot.activeService ?? "未识别服务", systemImage: snapshot.activeDevice?.hasPrefix("en0") == true ? "wifi" : "network")
                    Label(snapshot.wifiSSID ?? "SSID 未授权", systemImage: "antenna.radiowaves.left.and.right")
                        .foregroundStyle(snapshot.wifiSSID == nil ? .secondary : .primary)
                    Label(snapshot.defaultRoute ?? "无默认路由", systemImage: "arrow.triangle.branch")
                } else {
                    Label("尚未诊断", systemImage: "questionmark.circle")
                }
            }
            Section("状态") {
                StatusCountRow(label: "正常", count: model.statusCounts.ok, color: .green)
                StatusCountRow(label: "警告", count: model.statusCounts.warning, color: .orange)
                StatusCountRow(label: "错误", count: model.statusCounts.error, color: .red)
                StatusCountRow(label: "信息", count: model.statusCounts.info, color: .blue)
                StatusCountRow(label: "未知", count: model.statusCounts.unknown, color: .secondary)
            }
            Section("设置") {
                Toggle("检查 hosts 文件", isOn: $model.includeHosts)
                Toggle("运行系统质量测试", isOn: $model.includeNetworkQuality)
                Toggle("登录时自动启动", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
                Toggle("启动时只驻留菜单栏", isOn: Binding(
                    get: { model.monitorSettings.menuBarOnly },
                    set: { model.setMenuBarOnly($0) }
                ))
                if let message = model.launchAtLoginMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Section("持续监测") {
                HStack(spacing: 8) {
                    Image(systemName: model.monitorHealth.systemImage)
                        .foregroundStyle(monitorHealthColor(model.monitorHealth))
                    Text(model.monitorHealth.label)
                        .font(.callout.weight(.medium))
                    Spacer()
                    if model.isMonitoringCheckRunning {
                        ProgressView().controlSize(.mini)
                    }
                }
                Toggle("开启菜单栏监测", isOn: Binding(
                    get: { model.monitorSettings.enabled },
                    set: { model.setMonitoringEnabled($0) }
                ))
                Picker("检查间隔", selection: Binding(
                    get: { MonitorInterval(rawValue: model.monitorSettings.intervalSeconds) ?? .fiveMinutes },
                    set: { model.setMonitorInterval($0) }
                )) {
                    ForEach(MonitorInterval.allCases) { interval in
                        Text(interval.label).tag(interval)
                    }
                }
                .disabled(!model.monitorSettings.enabled)
                Toggle("网络切换后检查", isOn: Binding(
                    get: { model.monitorSettings.checkOnNetworkChange },
                    set: { model.monitorSettings.checkOnNetworkChange = $0; model.persistMonitorSettings() }
                ))
                .disabled(!model.monitorSettings.enabled)
                Toggle("Mac 唤醒后检查", isOn: Binding(
                    get: { model.monitorSettings.checkOnWake },
                    set: { model.monitorSettings.checkOnWake = $0; model.persistMonitorSettings() }
                ))
                .disabled(!model.monitorSettings.enabled)
                Toggle("异常时通知", isOn: Binding(
                    get: { model.monitorSettings.notifyOnError },
                    set: { model.monitorSettings.notifyOnError = $0; model.persistMonitorSettings() }
                ))
                Toggle("恢复时通知", isOn: Binding(
                    get: { model.monitorSettings.notifyOnRecovery },
                    set: { model.monitorSettings.notifyOnRecovery = $0; model.persistMonitorSettings() }
                ))
                Text(model.monitorStatusText())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text("下次检查")
                    Spacer()
                    Text(model.nextCheckText)
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                HStack(spacing: 8) {
                    Button("暂停 30 分") { model.pauseMonitoring(minutes: 30) }
                    Button("暂停 1 小时") { model.pauseMonitoring(minutes: 60) }
                }
                .disabled(!model.monitorSettings.enabled)
                if model.isMonitorPaused {
                    Button("立即恢复监测") {
                        model.resumeMonitoring()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.monitorSettings.enabled)
                }
                Button("立即检查") { model.runMonitoredCheck() }
                    .disabled(!model.monitorSettings.enabled || model.isMonitoringCheckRunning)
                Divider()
                HStack {
                    Text("通知权限")
                    Spacer()
                    Text(model.notificationPermissionText)
                        .foregroundStyle(model.notificationAuthorization == .authorized ? Color.green : Color.secondary)
                }
                .font(.caption)
                HStack(spacing: 8) {
                    Button("发送测试通知") { model.sendTestNotification() }
                    Button {
                        model.refreshNotificationAuthorization()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("刷新通知权限")
                }
                if model.notificationAuthorization == .denied {
                    Button("打开通知设置") { model.openNotificationSettings() }
                }
                if let message = model.notificationMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func monitorHealthColor(_ health: MonitorHealth) -> Color {
        switch health {
        case .healthy: .green
        case .degraded: .orange
        case .unhealthy: .red
        case .unknown: .secondary
        }
    }
}

struct StatusCountRow: View {
    let label: String
    let count: Int
    let color: Color
    var body: some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
            Spacer()
            Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

struct HeaderView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 3) {
                Text("网络诊断与修复").font(.title2.weight(.semibold))
                Text(model.isDiagnosing || model.isMonitoringCheckRunning ? (model.diagnosticProgressText ?? "正在采集网络证据…") : model.isRepairing ? "正在执行修复…" : "本地诊断、可解释修复、快照回滚")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: model.diagnose) {
                Label(model.isDiagnosing ? "诊断中" : "诊断", systemImage: "stethoscope")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isDiagnosing || model.isRepairing || model.isMonitoringCheckRunning)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .background(.regularMaterial)
    }
}

struct DiagnosisView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if model.isViewingHistoryReport {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.blue)
                        Text("正在查看历史报告：\(model.report?.finishedAt.formatted(date: .abbreviated, time: .shortened) ?? "-")")
                            .font(.callout)
                        Spacer()
                        Button("开始新诊断") { model.diagnose() }
                            .controlSize(.small)
                    }
                    .padding(12)
                    .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                if let snapshot = model.liveSnapshot {
                    NetworkOverviewCard(snapshot: snapshot, startedAt: model.report?.startedAt ?? Date(), finishedAt: model.report?.finishedAt)
                    if shouldShowRepairSection {
                        repairSection
                    }
                    ForEach(model.liveResults) { result in
                        ResultCard(result: result)
                    }
                    if model.isDiagnosing || model.isMonitoringCheckRunning {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(model.diagnosticProgressText ?? "正在检测…").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                } else if let report = model.report {
                    NetworkOverviewCard(snapshot: report.snapshot, startedAt: report.startedAt, finishedAt: report.finishedAt)
                    if shouldShowRepairSection {
                        repairSection
                    }
                    ForEach(report.results) { result in
                        ResultCard(result: result)
                    }
                } else {
                    EmptyStateView(
                        title: "尚未开始网络诊断",
                        message: "检查链路、IP、DNS、代理、VPN、境外连通性、HTTP/TLS 与网络质量。",
                        systemImage: "stethoscope",
                        actionTitle: "开始诊断",
                        action: model.diagnose
                    )
                }
            }
            .frame(maxWidth: 900, alignment: .leading)
        }
    }

    private var shouldShowRepairSection: Bool {
        !model.isDiagnosing
            && !model.isMonitoringCheckRunning
            && !model.isViewingHistoryReport
            && model.report != nil
    }

    @ViewBuilder
    private var repairSection: some View {
        if let plan = model.plan {
            RepairPlanPanel(
                model: model,
                title: "发现 \(plan.actions.count) 个可修复问题",
                subtitle: "已默认勾选 \(plan.actions.filter(\.isSelectedByDefault).count) 个安全修复项；执行后会自动复检。",
                actionTitle: "一键修复",
                repairAction: model.repair,
                showRunDetails: true
            )
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("未发现可自动修复的本机配置问题").font(.callout.weight(.medium))
                        Text("请查看下方诊断结果；环境限制或需要人工处理的提示不会被自动修复。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if let run = model.lastRun {
                    RepairRunSummary(model: model, run: run)
                }
            }
            .padding(14)
            .background(.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.green.opacity(0.25)))
        }
    }
}

struct HistoryView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("网络变化历史").font(.title3.weight(.semibold))
                        Text("每次诊断自动保存；选择基线和当前报告查看配置变化。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: model.reloadHistory) {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }

                if model.historyEntries.isEmpty {
                    EmptyStateView(
                        title: "暂无历史记录",
                        message: "完成一次网络诊断后，报告会自动保存在这里。",
                        systemImage: "clock.arrow.circlepath",
                        actionTitle: "开始诊断",
                        action: model.diagnose
                    )
                } else {
                    trendPanel
                    if model.selectedHistoryActivities.isEmpty {
                        Text("所选报告没有保存检查过程（该报告由旧版本 NetDoctor 生成）。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(.background, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
                    } else {
                        DiagnosticActivityList(title: "所选报告检查过程", activities: model.selectedHistoryActivities)
                    }
                    changeSummaryPanel
                    HStack(alignment: .top, spacing: 20) {
                        historyList
                        comparisonPanel
                    }
                    if !model.comparisonDifferences.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("配置差异").font(.headline)
                            ForEach(model.comparisonDifferences) { difference in
                                HStack(alignment: .top, spacing: 14) {
                                    Text(difference.title)
                                        .font(.callout.weight(.medium))
                                        .frame(width: 100, alignment: .leading)
                                    Text(difference.before)
                                        .font(.system(.callout, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                                    Text(difference.after)
                                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                                }
                                .padding(12)
                                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    } else if model.selectedHistoryID != nil && model.comparisonBaselineID != nil {
                        Text("两份报告没有检测到配置变化。")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 900, alignment: .leading)
        }
    }

    private var trendPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("历史健康趋势").font(.headline)
                Picker("趋势范围", selection: Binding(
                    get: { model.historyTrendRange },
                    set: { model.setHistoryTrendRange($0) }
                )) {
                    ForEach(HistoryTrendRange.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                Spacer()
                Text("\(model.historyTrend.totalChecks) 次检查")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    model.exportHistoryTrendCSV()
                } label: {
                    Label("导出 CSV", systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)
            }
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(model.historyTrend.points) { point in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(historyColor(point.health))
                        .frame(maxWidth: .infinity)
                        .frame(height: point.health == .unknown ? 12 : min(36, 14 + CGFloat(point.checkCount) * 5))
                        .help(trendHelp(point))
                }
            }
            .frame(height: 42, alignment: .bottom)
            HStack(spacing: 14) {
                trendLegend("正常", color: .green, count: model.historyTrend.healthyChecks)
                trendLegend("警告", color: .orange, count: model.historyTrend.degradedChecks)
                trendLegend("异常", color: .red, count: model.historyTrend.unhealthyChecks)
                Spacer()
                Text(model.historyTrendRange.bucketLabel)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if let message = model.historyExportMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
    }

    private func trendLegend(_ label: String, color: Color, count: Int) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(label) \(count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func historyColor(_ health: HistoryHealth) -> Color {
        switch health {
        case .healthy: .green
        case .degraded: .orange
        case .unhealthy: .red
        case .unknown: Color.secondary.opacity(0.15)
        }
    }

    private func trendHelp(_ point: HistoryTrendPoint) -> String {
        let time = model.historyTrendRange == .day
            ? point.bucketStart.formatted(date: .omitted, time: .shortened)
            : point.bucketStart.formatted(date: .abbreviated, time: .omitted)
        return "\(time) · \(point.health.label) · \(point.checkCount) 次检查 · \(point.errorCount) 错误 · \(point.warningCount) 警告"
    }

    private var changeSummaryPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最近网络变化").font(.headline)
            if model.historyChanges.isEmpty {
                Text("最近两次记录没有配置变化。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.historyChanges) { change in
                    HStack(alignment: .top, spacing: 12) {
                        Text(change.changedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(width: 135, alignment: .leading)
                        Text(change.title)
                            .font(.callout.weight(.medium))
                            .frame(width: 80, alignment: .leading)
                        Text(change.before)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right")
                            .foregroundStyle(.tertiary)
                        Text(change.after)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                    }
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
    }

    private var historyList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("报告记录").font(.headline)
                Spacer()
                Button("全选") { model.toggleAllHistorySelection() }.controlSize(.small)
                Button("清空选择") { model.selectedHistoryIDs = [] }
                    .controlSize(.small)
                    .disabled(model.selectedHistoryIDs.isEmpty)
            }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(model.historyEntries) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Toggle("选择报告", isOn: Binding(
                            get: { model.selectedHistoryIDs.contains(entry.id) },
                            set: { _ in model.toggleHistorySelection(entry.id) }
                        ))
                        .toggleStyle(.checkbox).labelsHidden().padding(.top, 12)
                        Button {
                            model.selectedHistoryID = entry.id
                            model.compareHistory()
                        } label: {
                            HistoryEntryRow(entry: entry, isSelected: model.selectedHistoryID == entry.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button {
                model.deleteSelectedHistory()
            } label: {
                Label(model.isDeletingHistory ? "正在删除" : "删除所选 \(model.selectedHistoryIDs.count) 条", systemImage: "trash")
            }
            .buttonStyle(.bordered).tint(.red)
            .disabled(model.selectedHistoryIDs.isEmpty || model.isDeletingHistory)
            if let message = model.historyCleanupMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: 390, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
    }

    private var comparisonPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("与基线比较").font(.headline)
            Picker("当前报告", selection: $model.selectedHistoryID) {
                ForEach(model.historyEntries) { entry in
                    Text(entry.finishedAt.formatted(date: .abbreviated, time: .shortened)).tag(Optional(entry.id))
                }
            }
            .onChange(of: model.selectedHistoryID) { _, _ in model.compareHistory() }
            Picker("基线报告", selection: $model.comparisonBaselineID) {
                ForEach(model.historyEntries) { entry in
                    Text(entry.finishedAt.formatted(date: .abbreviated, time: .shortened)).tag(Optional(entry.id))
                }
            }
            .onChange(of: model.comparisonBaselineID) { _, _ in model.compareHistory() }
            Button("比较配置") { model.compareHistory() }
                .buttonStyle(.borderedProminent)
                .disabled(model.selectedHistoryID == nil || model.comparisonBaselineID == nil)
            if let selected = model.historyEntries.first(where: { $0.id == model.selectedHistoryID }) {
                Button("查看此报告") { model.openHistoryReport(selected) }
                    .buttonStyle(.bordered)
            }
            Divider()
            Text("记录保留").font(.headline)
            Picker("保留策略", selection: Binding(
                get: { model.historyRetention },
                set: { model.setHistoryRetention($0) }
            )) {
                ForEach(HistoryRetentionPolicy.allCases) { policy in
                    Text(policy.label).tag(policy)
                }
            }
            .pickerStyle(.menu)
            if let preview = model.historyCleanupPreview {
                Text("可清理 \(preview.entryCount) 条，共 \(preview.fileCount) 个文件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("清理旧记录到废纸篓") { model.applyHistoryRetention() }
                .buttonStyle(.bordered)
                .disabled((model.historyCleanupPreview?.fileCount ?? 0) == 0)
            if let message = model.historyCleanupMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
    }
}

struct ProxyDiagnosticsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                appDiagnosisPanel
                nodeDiagnosisPanel
            }
            .frame(maxWidth: 900, alignment: .leading)
        }
    }

    private var appDiagnosisPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("应用级代理 / 连接诊断").font(.title3.weight(.semibold))
                    Text("分别检查应用代理、系统代理与直连路径，判断问题属于哪一层。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.runAppConnectionDiagnosis()
                } label: {
                    Label(model.isDiagnosingAppConnection ? "诊断中" : "开始诊断", systemImage: "stethoscope")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isDiagnosingAppConnection)
            }

            HStack(spacing: 10) {
                Picker("应用", selection: $model.appDiagnosticKind) {
                    ForEach(AppDiagnosticKind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 135)
                TextField("域名或 URL（留空使用默认目标）", text: $model.appDiagnosticTarget)
                    .textFieldStyle(.roundedBorder)
            }

            if let message = model.appDiagnosticMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let duration = model.appDiagnosticDurationMilliseconds {
                Text("应用诊断总耗时：\(DiagnosticTiming.format(milliseconds: duration))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            DiagnosticActivityList(title: "应用检测过程", activities: model.appDiagnosticActivities)

            if let diagnosis = model.appConnectionDiagnosis {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(diagnosis.verdict).font(.headline)
                        Text(diagnosis.explanation)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
                .background(.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    detailRow("目标", diagnosis.targetURL)
                    detailRow("应用代理来源", diagnosis.appProxyEntries.isEmpty ? "未设置应用代理" : diagnosis.appProxyEntries.map(\.key).joined(separator: "、"))
                    detailRow("系统代理", diagnosis.systemProxySummary)
                    detailRow("VPN", diagnosis.vpnSummary)
                    detailRow("代理路径", probeText(code: diagnosis.proxyHTTPCode, seconds: diagnosis.proxyTotalSeconds, error: diagnosis.proxyError))
                    detailRow("直连路径", probeText(code: diagnosis.directHTTPCode, seconds: diagnosis.directTotalSeconds, error: diagnosis.directError))
                    if !diagnosis.dnsAddresses.isEmpty {
                        detailRow("DNS", diagnosis.dnsAddresses.joined(separator: "、"))
                    }
                }
                if !diagnosis.appProxyEntries.isEmpty {
                    Text("应用代理环境变量")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(diagnosis.appProxyEntries) { entry in
                        Text("\(entry.key)=\(entry.value)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                ForEach(Array(diagnosis.evidence.enumerated()), id: \.offset) { _, evidence in
                    if let command = evidence.command {
                        Text(command).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    if let output = evidence.output {
                        Text(output).font(.caption.monospaced()).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.5)))
    }

    private var nodeDiagnosisPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("代理 / VPN 节点专项检测").font(.title3.weight(.semibold))
                    Text("分别核对客户端、VPN 服务、隧道路由和真实出口；每次检测使用实时状态。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.runProxyNodeDiagnosis()
                } label: {
                    Label(model.isDiagnosingProxyNode ? "检测中" : "开始检测", systemImage: "network.badge.shield.half.filled")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isDiagnosingProxyNode)
            }
            if let message = model.proxyNodeMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            DiagnosticActivityList(title: "代理 / VPN 检测过程", activities: model.proxyNodeActivities)
            if let diagnosis = model.proxyNodeDiagnosis {
                VStack(alignment: .leading, spacing: 6) {
                    Text(diagnosis.verdict).font(.headline)
                    Text(diagnosis.explanation).foregroundStyle(.secondary)
                    Text("总耗时：\(DiagnosticTiming.format(milliseconds: diagnosis.durationMilliseconds))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    detailRow("VPN", diagnosis.vpnSummary)
                    detailRow("VPN 路由", diagnosis.tunnelSummary)
                    detailRow("境外节点", diagnosis.overseasReachable ? "可到达目标服务器" : "未连通")
                    detailRow("出口 IP", diagnosis.exitInfo.ip ?? diagnosis.exitInfo.error ?? "不可用")
                    detailRow("出口地区", diagnosis.exitInfo.country ?? "-")
                    detailRow("出口网络", diagnosis.exitInfo.provider ?? "-")
                    detailRow("经代理出口", diagnosis.proxiedExitInfo.ip ?? diagnosis.proxiedExitInfo.error ?? "不可用")
                    detailRow("代理境外", diagnosis.proxiedOverseasReachable ? "可到达" : "未连通或未检测")
                    detailRow("DNS", diagnosis.dnsLeak.resolverAddresses.joined(separator: "、").ifEmpty("-"))
                    detailRow("DNS 泄漏风险", diagnosis.dnsLeak.possibleLeak ? "需要检查" : "未发现明显泄漏")
                }
                Text(diagnosis.dnsLeak.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(diagnosis.overseasSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("VPN / 代理客户端")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(diagnosis.vpnClients.filter { $0.installed || $0.running || $0.vpnConnected }) { client in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(client.vpnConnected ? Color.green : (client.running ? Color.orange : Color.secondary.opacity(0.35)))
                            .frame(width: 7, height: 7)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(client.name)：\(client.summary)")
                                .font(.caption.weight(.medium))
                            Text(client.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Text("代理端口")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(diagnosis.portChecks) { check in
                    HStack {
                        Circle()
                            .fill(check.reachable ? Color.green : Color.secondary.opacity(0.35))
                            .frame(width: 7, height: 7)
                        Text("\(check.label)  \(check.host):\(check.port)")
                            .font(.caption.monospaced())
                        Spacer()
                        Text(check.reachable ? "\(check.latencyMilliseconds ?? 0) ms" : (check.error ?? "不可达"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(diagnosis.stageDurations.sorted(by: { $0.key < $1.key }), id: \.key) { stage, duration in
                    Text("\(stage)：\(DiagnosticTiming.format(milliseconds: duration))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if !diagnosis.ruleHits.isEmpty {
                    Text("规则与路径证据")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(Array(diagnosis.ruleHits.enumerated()), id: \.offset) { _, hit in
                        Text("• \(hit)").font(.caption)
                    }
                }
            }
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.5)))
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    private func probeText(code: Int?, seconds: Double?, error: String?) -> String {
        if let code {
            return "HTTP \(code)\(seconds.map { String(format: " · %.2f 秒", $0) } ?? "")"
        }
        return error ?? "失败"
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}

struct HistoryEntryRow: View {
    let entry: DiagnosticHistoryEntry
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.blue : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.finishedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout.weight(.medium))
                Text(networkText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(10)
        .background(backgroundColor, in: RoundedRectangle(cornerRadius: 7))
    }

    private var networkText: String {
        let name = entry.displayWiFiSSID ?? entry.activeService ?? "-"
        let dns = entry.dnsServers.isEmpty ? "自动" : entry.dnsServers.joined(separator: ",")
        return "\(name) · DNS \(dns)"
    }

    private var statusText: String {
        let errors = entry.errorCount == 0 ? "无错误" : "\(entry.errorCount) 错误"
        return "\(errors) · \(entry.infoCount) 信息"
    }

    private var backgroundColor: Color {
        isSelected ? Color.blue.opacity(0.08) : Color(nsColor: .controlBackgroundColor)
    }
}

struct DNSView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let snapshot = model.report?.snapshot {
                    if model.isViewingHistoryReport {
                        Text("以下 DNS 来自 \(model.report?.finishedAt.formatted(date: .abbreviated, time: .shortened) ?? "-") 的历史报告；切换前请先运行新诊断。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if model.isDiagnosing || model.isMonitoringCheckRunning {
                        Text("正在诊断中，测速将使用最新读取的 DNS 配置。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("当前 DNS").font(.headline)
                            Text(snapshot.dns.servers.isEmpty ? "系统自动（未取得地址）" : snapshot.dns.servers.joined(separator: "  ·  "))
                                .font(.system(.title3, design: .monospaced).weight(.medium))
                                .textSelection(.enabled)
                            Text(snapshot.dns.isAutomatic ? "自动获取，来自当前网络" : "手动配置")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            model.benchmarkDNS()
                        } label: {
                            Label(model.isBenchmarkingDNS ? "测速中" : "开始 DNS 测速", systemImage: "speedometer")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(model.isBenchmarkingDNS || model.isRepairing)
                    }
                    .padding(18)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.5)))

                    if let message = model.dnsBenchmarkMessage {
                        Text(message).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if model.isBenchmarkingDNS || model.dnsBenchmarkElapsedMilliseconds != nil {
                        Text("DNS 测速总耗时：\(model.dnsBenchmarkElapsedMilliseconds.map { DiagnosticTiming.format(milliseconds: $0) } ?? "进行中")")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if model.dnsBenchmarkResults.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("候选 DNS").font(.headline)
                            Text("将测速当前 DNS 与 \(DNSBenchmarkService.presets.count) 个公共 DNS。每个地址执行 3 次真实解析，按中位数排序。")
                                .font(.subheadline).foregroundStyle(.secondary)
                            ForEach(model.dnsCandidates) { candidate in
                                HStack {
                                    Text(candidate.name).font(.callout.weight(.medium))
                                    Text(candidate.servers.joined(separator: ", "))
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                            }
                        }
                        .padding(18)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.5)))
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("测速结果").font(.headline)
                                Spacer()
                                if model.lastDNSRun != nil {
                                    Button("恢复切换前 DNS", action: model.restorePreviousDNS)
                                        .buttonStyle(.bordered)
                                        .disabled(model.isRepairing)
                                }
                            }
                            Text("按中位延迟从低到高排列。切换会修改当前活动网络服务的 DNS，并保留回滚快照。")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        ForEach(Array(model.dnsBenchmarkResults.enumerated()), id: \.element.id) { index, result in
                            DNSBenchmarkRow(
                                rank: index + 1,
                                result: result,
                                isCurrent: model.isCurrentDNS(result),
                                isSwitching: model.dnsSwitchingID == result.id
                            ) {
                                if result.kind == .currentAutomatic && !model.isCurrentDNS(result) {
                                    model.restoreAutomaticDNS()
                                } else {
                                    model.switchDNS(to: result)
                                }
                            }
                            .disabled(model.isRepairing)
                        }
                    }
                } else {
                    EmptyStateView(
                        title: "DNS 尚未加载",
                        message: "先运行一次网络诊断，读取当前 DNS 后再测速、切换或恢复。",
                        systemImage: "network",
                        actionTitle: "开始诊断",
                        action: model.diagnose
                    )
                }
            }
            DiagnosticActivityList(title: "DNS 测速过程", activities: model.dnsBenchmarkActivities)
            .frame(maxWidth: 900, alignment: .leading)
        }
    }
}

struct DiagnosticActivityList: View {
    let title: String
    let activities: [DiagnosticActivity]

    var body: some View {
        if !activities.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                ForEach(activities) { activity in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: icon(activity.stage))
                            .foregroundStyle(color(activity.stage))
                            .frame(width: 15)
                        Text(activity.title).font(.caption.weight(.medium))
                        Text(activity.detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(activity.isComplete ? DiagnosticTiming.format(milliseconds: activity.durationMilliseconds) : "进行中")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
        }
    }

    private func icon(_ stage: DiagnosticActivity.Stage) -> String {
        switch stage {
        case .running: "clock"
        case .completed: "checkmark.circle.fill"
        case .failed: "xmark.circle"
        }
    }

    private func color(_ stage: DiagnosticActivity.Stage) -> Color {
        switch stage {
        case .running: .blue
        case .completed: .green
        case .failed: .orange
        }
    }
}

struct DNSBenchmarkRow: View {
    let rank: Int
    let result: DNSBenchmarkResult
    let isCurrent: Bool
    let isSwitching: Bool
    let switchAction: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Text("\(rank)").font(.headline.monospacedDigit()).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(result.name).font(.headline)
                    if isCurrent {
                        Text("当前").font(.caption.weight(.medium)).foregroundStyle(.blue)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.blue.opacity(0.1), in: Capsule())
                    }
                }
                Text(result.servers.joined(separator: "  ·  "))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                if result.failureCount > 0 {
                    Text("\(result.failureCount) 次解析失败").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(result.medianMilliseconds.map { String(format: "%.1f ms", $0) } ?? "不可用")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(result.isUsable ? Color.primary : Color.secondary)
                if result.isUsable {
                    Text("中位延迟").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if isCurrent {
                Button("当前") {}
                    .buttonStyle(.bordered)
                    .disabled(true)
            } else {
                Button(isSwitching ? "切换中" : (result.isUsable ? "切换" : "不可用"), action: switchAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!result.isUsable || isSwitching)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isCurrent ? Color.blue.opacity(0.4) : Color.secondary.opacity(0.2)))
    }
}

struct NetworkOverviewCard: View {
    let snapshot: NetworkSnapshot
    let startedAt: Date
    let finishedAt: Date?

    var body: some View {
        let interface = snapshot.primaryInterface
        let networkName = snapshot.wifiSSID ?? "Wi-Fi 名称不可用"

        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    Image(systemName: interface?.device.hasPrefix("en") == true ? "wifi" : "network")
                        .font(.system(size: 44, weight: .medium))
                        .foregroundStyle(.blue)
                        .frame(width: 58, height: 58)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("当前网络")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(networkName)
                            .font(.system(size: 28, weight: .bold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .textSelection(.enabled)
                        if snapshot.wifiSSID == nil && interface?.kind == "wifi" {
                            HStack(spacing: 8) {
                                Text("需要定位权限才能读取 Wi-Fi 名称")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Link("打开定位设置", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                                    .font(.caption)
                            }
                        }
                        Text([interface?.device, snapshot.activeService].compactMap { $0 }.joined(separator: "  ·  "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Text(finishedAt.map { "诊断耗时 \(DiagnosticTiming.format(milliseconds: Int($0.timeIntervalSince(startedAt) * 1000)))" } ?? "诊断进行中")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 16) {
                GridRow {
                    OverviewValue(title: "DNS", value: snapshot.dns.servers.isEmpty ? "自动" : snapshot.dns.servers.joined(separator: ", "))
                    OverviewValue(title: "网关", value: interface?.router ?? snapshot.defaultRoute ?? "-")
                }
                GridRow {
                    OverviewValue(title: "MAC 地址", value: interface?.macAddress ?? "-")
                    OverviewValue(title: "接口", value: snapshot.activeDevice ?? "-")
                }
                GridRow {
                    OverviewValue(title: "IP 地址", value: interface?.ipv4 ?? "-")
                    OverviewValue(title: "子网掩码", value: interface?.subnetMask ?? "-")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(22)
        .frame(minHeight: 210)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.5)))
    }
}

struct OverviewValue: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.72)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ResultCard: View {
    let result: CheckResult
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon).foregroundStyle(color).font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(result.title).font(.headline)
                        Spacer()
                        Text(DiagnosticTiming.format(milliseconds: result.durationMilliseconds))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(result.code).font(.caption.monospaced()).foregroundStyle(.tertiary)
                    }
                    Text(result.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !result.details.isEmpty || !result.evidence.isEmpty {
                    Button {
                        expanded.toggle()
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.plain)
                }
            }
            if expanded {
                Divider()
                ForEach(Array(result.details.enumerated()), id: \.offset) { _, detail in
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                ForEach(Array(result.evidence.enumerated()), id: \.offset) { _, evidence in
                    if let command = evidence.command {
                        Text(command).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    if let output = evidence.output, !output.isEmpty {
                        Text(output).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(12).textSelection(.enabled)
                    }
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.5)))
    }

    private var icon: String {
        switch result.status {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.circle.fill"
        case .info: "info.circle.fill"
        case .unknown: "questionmark.circle.fill"
        case .skipped: "minus.circle"
        }
    }

    private var color: Color {
        switch result.status {
        case .ok: .green
        case .warning: .orange
        case .error: .red
        case .info: .blue
        case .unknown: .secondary
        case .skipped: .secondary
        }
    }
}

struct EmptyStateView: View {
    let title: String
    let message: String
    let systemImage: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.medium))
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
    }
}

struct RepairView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.plan != nil {
                    RepairPlanPanel(
                        model: model,
                        title: "修复计划",
                        subtitle: "先保存快照，再按风险级别执行；高风险项会再次确认。",
                        actionTitle: "执行所选修复",
                        repairAction: model.repair,
                        showRunDetails: true
                    )
                } else if let run = model.lastRun {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("当前没有可修复项").font(.title3.weight(.semibold))
                        Text("最近一次修复已完成或复检通过。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        RepairRunSummary(model: model, run: run)
                    }
                    .padding(18)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.4)))
                } else {
                    EmptyStateView(
                        title: "暂无可修复项",
                        message: "先运行网络诊断；只有可验证的本机配置故障才会生成修复计划。",
                        systemImage: "wrench.and.screwdriver",
                        actionTitle: "开始诊断",
                        action: model.diagnose
                    )
                }
            }
            .frame(maxWidth: 900, alignment: .leading)
        }
    }
}

struct RepairPlanPanel: View {
    @ObservedObject var model: AppModel
    let title: String
    let subtitle: String
    let actionTitle: String
    let repairAction: () -> Void
    let showRunDetails: Bool

    var body: some View {
        if let plan = model.plan {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: repairAction) {
                        Label(model.isRepairing ? "修复中…" : actionTitle, systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.selectedActionIDs.isEmpty || model.isRepairing || model.isViewingHistoryReport)
                }
                ForEach(plan.actions) { action in
                    ActionRow(action: action, selected: model.selectedActionIDs.contains(action.id)) {
                        model.toggleAction(action.id)
                    }
                }
                if showRunDetails, let run = model.lastRun {
                    RepairRunSummary(model: model, run: run)
                }
            }
            .padding(18)
            .background(Color.orange.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.35)))
        }
    }
}

struct RepairRunSummary: View {
    @ObservedObject var model: AppModel
    let run: RepairRun

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("最近一次运行：\(run.state.rawValue)").foregroundStyle(.secondary)
                Spacer()
                if run.steps.contains(where: \.succeeded) {
                    Button("回滚本次修复", action: model.rollback).buttonStyle(.bordered)
                }
            }
            ForEach(Array(run.steps.enumerated()), id: \.offset) { _, step in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: step.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(step.succeeded ? Color.green : Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title).font(.callout.weight(.medium))
                        Text(step.output.isEmpty ? (step.skippedReason ?? "无输出") : step.output)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                }
            }
            if !run.verification.isEmpty {
                Text("复检：" + run.verification.map { "\($0.title) \($0.status.rawValue)" }.joined(separator: "、"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct ActionRow: View {
    let action: RepairAction
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: toggle) {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(selected ? .blue : .secondary)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(action.title).font(.headline)
                    RiskBadge(risk: action.risk)
                    Spacer()
                    if action.requiresAdministrator {
                        Label("管理员", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(action.reason).font(.callout).foregroundStyle(.secondary)
                ForEach(action.commandPreview, id: \.self) { command in
                    Text(command).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.blue.opacity(0.5) : Color.secondary.opacity(0.2)))
    }
}

struct RiskBadge: View {
    let risk: RiskLevel
    var body: some View {
        Text(risk.rawValue)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .foregroundStyle(color)
    }
    private var color: Color {
        switch risk {
        case .readOnly: .secondary
        case .low: .blue
        case .high: .orange
        }
    }
}

struct LogView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                if model.logLines.isEmpty {
                    Text("尚未执行操作").foregroundStyle(.secondary)
                }
                ForEach(model.logLines) { line in
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(color(for: line.kind)).frame(width: 7, height: 7).padding(.top, 5)
                        Text(line.text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: 900, alignment: .leading)
        }
    }

    private func color(for kind: LogKind) -> Color {
        switch kind {
        case .info:
            return .secondary
        case .status(let status):
            return color(for: status)
        }
    }

    private func color(for status: CheckStatus) -> Color {
        switch status {
        case .ok: .green
        case .warning: .orange
        case .error: .red
        case .info: .blue
        case .unknown: .secondary
        case .skipped: .secondary
        }
    }
}
