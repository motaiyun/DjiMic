import AppKit
import DjiMicCore
import SwiftUI

enum AppIconLoader {
    static func load() -> NSImage? {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if Bundle.main.bundlePath.hasSuffix(".app"),
           let named = NSImage(named: NSImage.applicationIconName) {
            return named
        }

        let fm = FileManager.default
        var candidates: [URL] = []
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("Resources/AppIcon.icns"))
        candidates.append(cwd.appendingPathComponent("Resources/AppIcon-1024.png"))

        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            var dir = exeDir
            for _ in 0..<5 {
                candidates.append(dir.appendingPathComponent("Resources/AppIcon.icns"))
                candidates.append(dir.appendingPathComponent("Resources/AppIcon-1024.png"))
                dir.deleteLastPathComponent()
            }
        }

        for url in candidates where fm.fileExists(atPath: url.path) {
            if let img = NSImage(contentsOf: url) {
                return img
            }
        }
        return nil
    }
}

struct RunningAppItem: Identifiable, Equatable {
    let candidate: RunningAppCandidate
    let selection: TargetAppSelection
    let displayName: String
    let icon: NSImage?

    var id: String {
        "\(candidate.processIdentifier)-\(candidate.bundleIdentifier ?? displayName)"
    }

    static func == (lhs: RunningAppItem, rhs: RunningAppItem) -> Bool {
        lhs.candidate == rhs.candidate && lhs.selection == rhs.selection && lhs.displayName == rhs.displayName
    }
}

struct AlertBannerItem: Identifiable, Equatable {
    enum Severity: Equatable {
        case warning
        case error
    }

    enum ActionKind: Equatable {
        case openAccessibility
        case openBluetooth
        case restartDoubao
        case setBlackHoleInput
        case restoreSpeakerOutput
        case none
    }

    let id: String
    let severity: Severity
    let icon: String
    let message: String
    let actionTitle: String?
    let action: ActionKind
}

/// MainActor-isolated observable view model bridging `AppController` into the minimal v1.0.0 SwiftUI popover.
@MainActor
final class DjiMicViewModel: ObservableObject {
    // Device / Live Status
    @Published var connectionState: DjiBluetoothLink.State = .waitingForDevice
    @Published var serialNumber: String?
    @Published var isPaused = false
    @Published var isSpeakingActive = false
    @Published var isDrainingTail = false
    @Published var framesPerSecond: Int = 0
    @Published var currentMTU: UInt16 = 0
    @Published var isDegradedBluetoothLink = false
    @Published var livePeakDB: Double = -96.0
    @Published var peakHoldDB: Double = -96.0
    @Published var lastGestureToast: String?

    // Audio & Health
    @Published var defaultInputName: String = "未知"
    @Published var defaultOutputName: String = "未知"
    @Published var isBridgeRunning: Bool = false
    @Published var audioBridgeError: String?
    @Published var isAccessibilityTrusted: Bool = false
    @Published var isBluetoothAuthorized: Bool = false
    @Published var doubaoHealth: DoubaoAudioHealth = .notRunning

    // User Controls
    @Published var targetApp: TargetAppSelection = .universal
    @Published var doubleClickAction: DoubleClickAction = .switchFocus
    @Published var tripleClickAction: TripleClickAction = .deleteQueuedOrUndo
    @Published var multiClickSpeed: MultiClickSpeed = .normal
    @Published var preRollEnabled: Bool = true
    @Published var hotkeyMode: HotkeyMode = .rightOptionHold
    @Published var triggerButton: TriggerButton = .noiseCancel
    @Published var autoReturnDelay: AutoReturnDelay = .normal
    @Published var audioGain: AudioGain = .x2
    @Published var runningExtraApps: [RunningAppItem] = []

    // Advanced disclosure (collapsed by default)
    @Published var showAdvanced: Bool = false

    let appVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    let appIconImage: NSImage? = AppIconLoader.load()

    private weak var controller: AppController?
    private var peakHoldUpdatedAt: Date = .distantPast
    private var iconCache: [String: NSImage] = [:]

    init(controller: AppController?) {
        self.controller = controller
        if controller != nil {
            syncFromController()
        }
    }

    func syncFromController() {
        guard let c = controller else { return }
        connectionState = c.bluetooth.state
        serialNumber = c.serialNumber
        isPaused = c.isPaused
        isSpeakingActive = c.isSpeakingActive
        isDrainingTail = c.isDrainingTail
        framesPerSecond = Int((c.lastTelemetryFps ?? Double(c.framesLastSecond)).rounded())
        if case .live = c.bluetooth.state, c.framesLastSecond == 0 {
            framesPerSecond = 0
        }
        currentMTU = c.bluetooth.currentMTU
        isDegradedBluetoothLink = c.isDegradedBluetoothLink
        lastGestureToast = c.lastGestureToast
        updateMeter(db: c.isPaused ? -96.0 : c.currentLivePeakDB())

        defaultInputName = BlackHoleBridge.defaultDeviceName(isInput: true)
        defaultOutputName = BlackHoleBridge.defaultDeviceName(isInput: false)
        isBridgeRunning = c.audioBridge.isRunning
        audioBridgeError = c.audioBridgeError
        isAccessibilityTrusted = HotkeySender.isAccessibilityTrusted
        isBluetoothAuthorized = DjiBluetoothLink.isBluetoothAuthorized
        doubaoHealth = c.doubaoHealth

        targetApp = c.targetApp
        doubleClickAction = c.doubleClickAction
        tripleClickAction = c.tripleClickAction
        multiClickSpeed = c.multiClickSpeed
        preRollEnabled = c.preRollEnabled
        hotkeyMode = c.hotkeyMode
        triggerButton = c.triggerButton
        autoReturnDelay = c.autoReturnDelay
        audioGain = c.audioGain

        let inlinePresets: [TargetAppSelection] = [.universal, .antigravity, .codex]
        let candidates = c.runningRegularAppCandidates()
        var items: [RunningAppItem] = []
        for cand in candidates {
            let sel = TargetAppSelection.fromCandidate(cand)
            if inlinePresets.contains(sel) || sel == .orca { continue }
            let icon = NSRunningApplication(processIdentifier: cand.processIdentifier)?.icon
            items.append(RunningAppItem(
                candidate: cand,
                selection: sel,
                displayName: cand.localizedName ?? cand.bundleIdentifier ?? "App",
                icon: icon
            ))
        }
        runningExtraApps = items
    }

    func updateMeter(db: Double) {
        let clamped = max(-96.0, min(0.0, db.isFinite ? db : -96.0))
        livePeakDB = clamped
        let now = Date()
        if clamped >= peakHoldDB || now.timeIntervalSince(peakHoldUpdatedAt) > 0.9 {
            peakHoldDB = clamped
            peakHoldUpdatedAt = now
        } else {
            peakHoldDB = max(clamped, peakHoldDB - 1.2)
        }
    }

    // MARK: - Derived UI State

    var deviceDisplayName: String {
        switch connectionState {
        case .live(let name, _), .connecting(let name, _), .retrying(let name, _):
            return name
        case .waitingForDevice:
            return "等待 DJI Mic 2"
        case .needsBluetoothPermission:
            return "需要蓝牙权限"
        case .stopped:
            return "DjiMic 已停止"
        }
    }

    var isLive: Bool {
        if case .live = connectionState { return true }
        return false
    }

    var rateBadgeText: String {
        switch connectionState {
        case .live:
            return framesPerSecond > 0 ? "48kHz · \(framesPerSecond)fps" : "48kHz · 暂歇"
        case .connecting(_, let ch):
            return "CH\(ch) 连接中"
        case .retrying:
            return "重连中"
        case .waitingForDevice:
            return "未连接"
        case .needsBluetoothPermission:
            return "未授权"
        case .stopped:
            return "已停止"
        }
    }

    var isOtherTargetPinned: Bool {
        switch targetApp {
        case .orca, .custom: return true
        default: return false
        }
    }

    var dynamicGestureHint: String {
        let dblText: String
        switch doubleClickAction {
        case .off: dblText = "关"
        case .switchFocus: dblText = "切焦点"
        case .returnKey: dblText = "↩"
        case .cmdReturn: dblText = (targetApp == .antigravity) ? "↩" : "⌘↩"
        }
        let tplText: String
        switch tripleClickAction {
        case .off: tplText = "关"
        case .deleteQueuedOrUndo: tplText = "删排队/撤销"
        case .undo: tplText = "⌘Z"
        case .smartHardStop:
            switch targetApp {
            case .antigravity: tplText = "⌃C"
            case .codex: tplText = "Esc×2"
            default: tplText = "⌃C/Esc×2"
            }
        case .clearInput: tplText = "⌘A⌫"
        }
        return "单击说话 · 双击\(dblText) · 三击\(tplText) · 0.5s节奏"
    }

    var alerts: [AlertBannerItem] {
        var list: [AlertBannerItem] = []

        if !isAccessibilityTrusted {
            list.append(AlertBannerItem(
                id: "ax",
                severity: .warning,
                icon: "hand.raised.fill",
                message: "需授辅助功能权限发送右 Option",
                actionTitle: "去授权",
                action: .openAccessibility
            ))
        }
        if !isBluetoothAuthorized {
            list.append(AlertBannerItem(
                id: "bt",
                severity: .warning,
                icon: "antenna.radiowaves.left.and.right",
                message: "需授蓝牙权限直连 DJI Mic 2",
                actionTitle: "去授权",
                action: .openBluetooth
            ))
        }
        if case .staleCoreAudioConnection = doubaoHealth {
            list.append(AlertBannerItem(
                id: "doubao",
                severity: .warning,
                icon: "waveform.badge.exclamationmark",
                message: "豆包早于音频服务启动，可能无声",
                actionTitle: "重启豆包",
                action: .restartDoubao
            ))
        }
        if !defaultInputName.localizedCaseInsensitiveContains("BlackHole") {
            list.append(AlertBannerItem(
                id: "input",
                severity: .warning,
                icon: "mic.badge.xmark",
                message: "默认输入非 BlackHole 2ch",
                actionTitle: "切换",
                action: .setBlackHoleInput
            ))
        }
        if defaultOutputName.lowercased().contains("dji") {
            list.append(AlertBannerItem(
                id: "output",
                severity: .warning,
                icon: "speaker.slash.fill",
                message: "默认输出被 DJI HFP 占用",
                actionTitle: "恢复",
                action: .restoreSpeakerOutput
            ))
        }
        if let err = audioBridgeError {
            list.append(AlertBannerItem(
                id: "bridge",
                severity: .error,
                icon: "exclamationmark.triangle.fill",
                message: err,
                actionTitle: nil,
                action: .none
            ))
        }
        if isLive && isDegradedBluetoothLink {
            let mtuText = currentMTU > 0 ? "MTU \(currentMTU)" : "低帧率"
            list.append(AlertBannerItem(
                id: "degraded",
                severity: .warning,
                icon: "bolt.horizontal.circle.fill",
                message: "蓝牙降级 (\(framesPerSecond)fps · \(mtuText))，重启 Mic 2 恢复 200fps",
                actionTitle: nil,
                action: .none
            ))
        }
        return list
    }

    // MARK: - App Icon Resolution

    func icon(for selection: TargetAppSelection) -> NSImage? {
        let key = selection.storageValue
        if let cached = iconCache[key] { return cached }

        var resolved: NSImage?
        switch selection {
        case .universal:
            return nil
        case .antigravity:
            resolved = appIcon(bundleIDs: ["com.google.antigravity"], paths: ["/Applications/Antigravity.app"])
        case .codex:
            resolved = appIcon(bundleIDs: ["com.openai.codex", "com.openai.chat"], paths: ["/Applications/ChatGPT.app", "/Applications/Codex.app"])
        case .orca:
            resolved = appIcon(bundleIDs: ["com.stablyai.orca"], paths: ["/Applications/Orca.app"])
        case .custom(let bid, _):
            resolved = appIcon(bundleIDs: bid.isEmpty ? [] : [bid], paths: [])
        }
        if let resolved {
            iconCache[key] = resolved
        }
        return resolved
    }

    private func appIcon(bundleIDs: [String], paths: [String]) -> NSImage? {
        for bid in bundleIDs {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first,
               let icon = running.icon {
                return icon
            }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        for path in paths where FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        return nil
    }

    // MARK: - User Actions

    func selectTargetApp(_ sel: TargetAppSelection) {
        targetApp = sel
        controller?.targetApp = sel
    }

    func selectDoubleClickAction(_ action: DoubleClickAction) {
        doubleClickAction = action
        controller?.doubleClickAction = action
    }

    func selectTripleClickAction(_ action: TripleClickAction) {
        tripleClickAction = action
        controller?.tripleClickAction = action
    }

    func selectMultiClickSpeed(_ speed: MultiClickSpeed) {
        multiClickSpeed = speed
        controller?.multiClickSpeed = speed
    }

    func setPreRollEnabled(_ enabled: Bool) {
        preRollEnabled = enabled
        controller?.preRollEnabled = enabled
    }

    func selectHotkeyMode(_ mode: HotkeyMode) {
        hotkeyMode = mode
        controller?.hotkeyMode = mode
    }

    func selectTriggerButton(_ btn: TriggerButton) {
        triggerButton = btn
        controller?.triggerButton = btn
    }

    func selectAutoReturn(_ delay: AutoReturnDelay) {
        autoReturnDelay = delay
        controller?.autoReturnDelay = delay
    }

    func selectAudioGain(_ gain: AudioGain) {
        audioGain = gain
        controller?.audioGain = gain
    }

    func runAlertAction(_ kind: AlertBannerItem.ActionKind) {
        switch kind {
        case .openAccessibility:
            HotkeySender.openAccessibilitySettings()
        case .openBluetooth:
            controller?.bluetooth.requestBluetoothPermission()
            DjiBluetoothLink.openBluetoothSettings()
        case .restartDoubao:
            controller?.restartDoubaoIme()
        case .setBlackHoleInput:
            _ = BlackHoleBridge.setDefaultInput(named: "BlackHole 2ch")
            syncFromController()
        case .restoreSpeakerOutput:
            _ = BlackHoleBridge.restoreNonDjiDefaultOutput()
            syncFromController()
        case .none:
            break
        }
    }

    func togglePause() {
        controller?.togglePause()
        syncFromController()
    }

    func reconnectBluetooth() {
        controller?.bluetooth.reconnectNow()
        syncFromController()
    }

    func testHotkey() {
        controller?.testTriggerAfterDelay()
    }

    func openLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([Log.logFileURL])
    }

    func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Preview Fixtures (Zero Hardware / Zero Side Effects)

    static func previewSample(showAdvanced: Bool = false, speaking: Bool = false, toast: String? = nil) -> DjiMicViewModel {
        let vm = DjiMicViewModel(controller: nil)
        vm.showAdvanced = showAdvanced
        vm.connectionState = .live(name: "DJI-MIC2-DEMO01", channel: 10)
        vm.serialNumber = "DEMO0000000000"
        vm.isPaused = false
        vm.isSpeakingActive = speaking
        vm.framesPerSecond = 200
        vm.currentMTU = 667
        vm.isDegradedBluetoothLink = false
        vm.livePeakDB = speaking ? -14.2 : -36.0
        vm.peakHoldDB = speaking ? -9.5 : -29.0
        vm.lastGestureToast = toast
        vm.defaultInputName = "BlackHole 2ch"
        vm.defaultOutputName = "Built-in Speakers"
        vm.isBridgeRunning = true
        vm.audioBridgeError = nil
        vm.isAccessibilityTrusted = true
        vm.isBluetoothAuthorized = true
        vm.doubaoHealth = .healthy(doubaoPID: 10001, coreaudiodPID: 1000)
        vm.targetApp = .universal
        vm.doubleClickAction = .switchFocus
        vm.tripleClickAction = .deleteQueuedOrUndo
        vm.multiClickSpeed = .normal
        vm.hotkeyMode = .rightOptionHold
        vm.triggerButton = .noiseCancel
        vm.autoReturnDelay = .normal
        vm.audioGain = .x4
        return vm
    }
}

// MARK: - Minimal Single-View SwiftUI Popover (~320pt, v1.0.0)

struct DjiMicPopoverView: View {
    @ObservedObject var vm: DjiMicViewModel
    @State private var pulseActive = false

    private let coreAutoReturns: [AutoReturnDelay] = [.off, .fast, .normal]
    private let coreGains: [AudioGain] = [.x2, .x4, .x6]

    var body: some View {
        VStack(spacing: 11) {
            statusCard

            if !vm.alerts.isEmpty {
                alertStack
            }

            coreControlsCard

            if vm.showAdvanced {
                advancedSection
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            footerBar
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 13)
        .frame(width: 320)
        .background(.regularMaterial)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulseActive = true
            }
        }
    }

    // MARK: - 1. Top Status Card

    /// Strictly reflects `isSpeakingActive` (NOT raw hardware `noiseCancelEnabled`) so odd triple-clicks
    /// while idle never cause a false "说话中" glow.
    private var isSpeakingGlow: Bool {
        !vm.isPaused && vm.isSpeakingActive
    }

    private var ledColor: Color {
        if vm.isPaused { return .gray }
        if isSpeakingGlow { return .orange }
        if vm.isLive { return Color(red: 0.22, green: 0.58, blue: 1.0) }
        return .gray.opacity(0.55)
    }

    private var statusCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                ZStack {
                    if let icon = vm.appIconImage {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 44, height: 44)
                            .opacity(vm.isPaused ? 0.55 : (vm.isLive ? 1.0 : 0.72))
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(white: 0.27), Color(white: 0.14)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
                            )
                            .frame(width: 36, height: 36)

                        Image(systemName: vm.isPaused ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(vm.isLive ? 0.95 : 0.45))
                    }

                    ZStack {
                        if isSpeakingGlow {
                            Circle()
                                .fill(ledColor.opacity(pulseActive ? 0.52 : 0.18))
                                .frame(width: pulseActive ? 15 : 10, height: pulseActive ? 15 : 10)
                        }
                        Circle()
                            .fill(ledColor)
                            .frame(width: 8.5, height: 8.5)
                            .overlay(Circle().strokeBorder(Color.black.opacity(0.45), lineWidth: 0.8))
                            .shadow(color: ledColor.opacity(vm.isLive ? 0.92 : 0.0), radius: 3.5)
                    }
                    .offset(x: 13.5, y: 13.5)
                }
                .frame(width: 42, height: 42)

                VStack(alignment: .leading, spacing: 4) {
                    Text(vm.deviceDisplayName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        if let toast = vm.lastGestureToast {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 9.5, weight: .bold))
                                Text(toast)
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .foregroundStyle(Color.accentColor)
                            Spacer(minLength: 0)
                        } else {
                            Text(isSpeakingGlow ? "正在说话" : (vm.isDrainingTail ? "尾音收尾…" : (vm.isPaused ? "已暂停" : (vm.isLive ? "待机就绪" : "未连接"))))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isSpeakingGlow ? Color.orange : (vm.isDrainingTail ? Color.accentColor : Color.secondary))
                                .fixedSize(horizontal: true, vertical: false)

                            Spacer(minLength: 4)

                            Text(vm.rateBadgeText)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(vm.isDegradedBluetoothLink ? Color.orange : Color.secondary)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(
                                    (vm.isDegradedBluetoothLink ? Color.orange.opacity(0.15) : Color.primary.opacity(0.075)),
                                    in: Capsule()
                                )
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
            }

            vuMeterRow
        }
        .padding(12)
        .background(cardSurface(cornerRadius: 14, tint: isSpeakingGlow ? Color.orange.opacity(0.07) : nil))
    }

    private var normalizedLevel: Double {
        guard vm.isLive && !vm.isPaused && vm.framesPerSecond > 0 else { return 0 }
        return max(0.0, min(1.0, (vm.livePeakDB + 60.0) / 60.0))
    }

    private var normalizedPeakHold: Double {
        guard vm.isLive && !vm.isPaused && vm.framesPerSecond > 0 else { return 0 }
        return max(0.0, min(1.0, (vm.peakHoldDB + 60.0) / 60.0))
    }

    private var dbReadout: String {
        guard vm.isLive && !vm.isPaused && vm.framesPerSecond > 0 && vm.livePeakDB > -90.0 else {
            return "— dB"
        }
        return String(format: "%.0f dB", vm.livePeakDB)
    }

    private var vuMeterRow: some View {
        HStack(alignment: .center, spacing: 8) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let fillW = w * normalizedLevel
                let holdX = w * normalizedPeakHold

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))

                    Capsule()
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color(red: 0.19, green: 0.84, blue: 0.36), location: 0.0),
                                    .init(color: Color(red: 0.99, green: 0.80, blue: 0.09), location: 0.72),
                                    .init(color: Color(red: 1.0, green: 0.28, blue: 0.23), location: 1.0),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(fillW > 0 ? 4 : 0, fillW))
                        .animation(.linear(duration: 0.055), value: normalizedLevel)

                    if normalizedPeakHold > 0.05 {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.primary.opacity(0.65))
                            .frame(width: 2, height: 6)
                            .offset(x: min(w - 2, max(0, holdX - 1)))
                            .animation(.easeOut(duration: 0.12), value: normalizedPeakHold)
                    }
                }
            }
            .frame(height: 6)

            Text(dbReadout)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: 44, alignment: .trailing)
        }
        .frame(height: 14)
    }

    // MARK: - Conditional 1-Line Alert Banner(s) (Completely Hidden When Healthy)

    private var alertStack: some View {
        VStack(spacing: 6) {
            ForEach(vm.alerts) { alert in
                let tint: Color = (alert.severity == .error) ? .red : .orange
                HStack(spacing: 7) {
                    Image(systemName: alert.icon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(tint)

                    Text(alert.message)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if let actionTitle = alert.actionTitle {
                        Button(actionTitle) {
                            vm.runAlertAction(alert.action)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(tint)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(tint.opacity(0.32), lineWidth: 0.7)
                        )
                )
            }
        }
    }

    // MARK: - 2. Core Controls Card (Target App 3-Pill + Multi-Click Gestures + Auto-Return + Gain)

    private var coreControlsCard: some View {
        VStack(spacing: 11) {
            // Row 1: 目标应用 (clean 3-pill row: 通用 · Antigravity · Codex; other apps live in 高级 ⚙)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("目标应用")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if vm.isOtherTargetPinned {
                        HStack(spacing: 4) {
                            Text("已固定：\(vm.targetApp.label)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Button {
                                vm.selectTargetApp(.universal)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack(spacing: 6) {
                    appPill(.universal, title: "通用")
                    appPill(.antigravity, title: "Antigravity")
                    appPill(.codex, title: "Codex")
                }
            }

            Divider().opacity(0.45)

            // Row 2: 按键手势 (compact inline 双击 + 三击 + 1-line dynamic hint)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text("双击")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker("", selection: Binding(
                            get: { vm.doubleClickAction },
                            set: { vm.selectDoubleClickAction($0) }
                        )) {
                            ForEach(DoubleClickAction.allCases, id: \.self) { act in
                                Text(act.shortLabel).tag(act)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 4) {
                        Text("三击")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker("", selection: Binding(
                            get: { vm.tripleClickAction },
                            set: { vm.selectTripleClickAction($0) }
                        )) {
                            ForEach(TripleClickAction.allCases, id: \.self) { act in
                                Text(act.shortLabel).tag(act)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }

                Text(vm.dynamicGestureHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Divider().opacity(0.45)

            // Row 3: 自动回车
            HStack(spacing: 10) {
                Text("自动回车")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer()

                segmentedPillBar(
                    options: coreAutoReturns,
                    selected: vm.autoReturnDelay,
                    label: { $0.shortLabel },
                    onSelect: { vm.selectAutoReturn($0) }
                )
                .frame(width: 164)
            }

            Divider().opacity(0.45)

            // Row 4: 音量增益
            HStack(spacing: 10) {
                Text("音量增益")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer()

                segmentedPillBar(
                    options: coreGains,
                    selected: vm.audioGain,
                    label: { $0.shortLabel },
                    onSelect: { vm.selectAudioGain($0) }
                )
                .frame(width: 164)
            }
        }
        .padding(12)
        .background(cardSurface(cornerRadius: 14))
    }

    private func appPill(_ sel: TargetAppSelection, title: String) -> some View {
        let selected = (vm.targetApp == sel)
        return Button {
            vm.selectTargetApp(sel)
        } label: {
            HStack(spacing: 4.5) {
                if let img = vm.icon(for: sel) {
                    Image(nsImage: resizedIcon(img, size: 14))
                        .frame(width: 14, height: 14)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6.5)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(selected ? Color.accentColor : Color.primary.opacity(0.065))
            )
        }
        .buttonStyle(.plain)
    }

    private func segmentedPillBar<T: Equatable & Hashable>(
        options: [T],
        selected: T,
        label: @escaping (T) -> String,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { opt in
                let isSel = (opt == selected)
                Button {
                    onSelect(opt)
                } label: {
                    Text(label(opt))
                        .font(.system(size: 11, weight: isSel ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(isSel ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .fill(isSel ? Color.accentColor : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(Color.primary.opacity(0.065))
        )
    }

    // MARK: - Collapsible Advanced Drawer (Hidden by Default)

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Multi-click speed + rhythmic tap tip
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("连击窗口")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    segmentedPillBar(
                        options: MultiClickSpeed.allCases,
                        selected: vm.multiClickSpeed,
                        label: { $0.shortLabel },
                        onSelect: { vm.selectMultiClickSpeed($0) }
                    )
                    .frame(width: 196)
                }
                Text("Mic 2 实测 750–985ms 间隔，建议 ~0.5s 节奏轻按（哒-哒）")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                HStack {
                    Text("防吞字预录缓冲（默认开）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { vm.preRollEnabled },
                        set: { vm.setPreRollEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
            }

            Divider().opacity(0.45)

            // Other Target Apps + Hotkey + Physical Trigger Button
            VStack(spacing: 7) {
                HStack {
                    Text("其他应用")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Button {
                            vm.selectTargetApp(.orca)
                        } label: {
                            HStack {
                                if let img = vm.icon(for: .orca) {
                                    Image(nsImage: resizedIcon(img, size: 14))
                                }
                                Text(vm.targetApp == .orca ? "✓ Orca" : "Orca")
                            }
                        }
                        if !vm.runningExtraApps.isEmpty {
                            Divider()
                            ForEach(vm.runningExtraApps) { app in
                                Button {
                                    vm.selectTargetApp(app.selection)
                                } label: {
                                    HStack {
                                        if let img = app.icon {
                                            Image(nsImage: resizedIcon(img, size: 14))
                                        }
                                        Text(vm.targetApp == app.selection ? "✓ \(app.displayName)" : app.displayName)
                                    }
                                }
                            }
                        }
                    } label: {
                        Text(vm.isOtherTargetPinned ? vm.targetApp.label : "选择 Orca / 运行中应用 ▾")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                }

                HStack {
                    Text("快捷键")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { vm.hotkeyMode },
                        set: { vm.selectHotkeyMode($0) }
                    )) {
                        ForEach(HotkeyMode.allCases, id: \.self) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: 196, alignment: .trailing)
                }

                HStack {
                    Text("触发键")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { vm.triggerButton },
                        set: { vm.selectTriggerButton($0) }
                    )) {
                        ForEach(TriggerButton.allCases, id: \.self) { btn in
                            Text(shortTriggerLabel(btn)).tag(btn)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: 196, alignment: .trailing)
                }
            }

            Divider().opacity(0.45)

            // Audio Route & Permissions Summary
            VStack(spacing: 5.5) {
                statusRow(
                    icon: "mic.fill",
                    title: "音频输入",
                    value: vm.defaultInputName,
                    ok: vm.defaultInputName.localizedCaseInsensitiveContains("BlackHole"),
                    actionTitle: "切换",
                    action: { vm.runAlertAction(.setBlackHoleInput) }
                )
                statusRow(
                    icon: "speaker.wave.2.fill",
                    title: "音频输出",
                    value: vm.defaultOutputName,
                    ok: !vm.defaultOutputName.lowercased().contains("dji"),
                    actionTitle: "恢复",
                    action: { vm.runAlertAction(.restoreSpeakerOutput) }
                )
                statusRow(
                    icon: "antenna.radiowaves.left.and.right",
                    title: "蓝牙权限",
                    value: vm.isBluetoothAuthorized ? "已授权" : "未授权",
                    ok: vm.isBluetoothAuthorized,
                    actionTitle: "去设置",
                    action: { vm.runAlertAction(.openBluetooth) }
                )
                statusRow(
                    icon: "hand.raised.fill",
                    title: "辅助功能",
                    value: vm.isAccessibilityTrusted ? "已授权" : "未授权",
                    ok: vm.isAccessibilityTrusted,
                    actionTitle: "去设置",
                    action: { vm.runAlertAction(.openAccessibility) }
                )
                doubaoRow
            }

            Divider().opacity(0.45)

            // Utility actions
            HStack(spacing: 6) {
                utilityPill(title: "3秒测键", icon: "keyboard") { vm.testHotkey() }
                utilityPill(title: "查看日志", icon: "doc.text") { vm.openLogs() }
                utilityPill(title: "重连蓝牙", icon: "arrow.clockwise") { vm.reconnectBluetooth() }
            }
        }
        .padding(11)
        .background(cardSurface(cornerRadius: 12))
    }

    private func shortTriggerLabel(_ btn: TriggerButton) -> String {
        switch btn {
        case .noiseCancel: return "降噪键（推荐 · 零内录）"
        case .record: return "录制键（红点键）"
        case .linkPulse: return "对频键（Mic Mini）"
        }
    }

    private func statusRow(icon: String, title: String, value: String, ok: Bool, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 5.5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 13, alignment: .center)

            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)

            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(ok ? Color.green : Color.orange)

            Text(value)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if !ok {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
    }

    private var doubaoRow: some View {
        HStack(spacing: 5.5) {
            Image(systemName: "waveform")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 13, alignment: .center)

            Text("豆包音频")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)

            switch vm.doubaoHealth {
            case .healthy(let pid, _):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
                Text("正常 (PID \(String(pid)))")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
            case .notRunning:
                Image(systemName: "minus.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("未运行")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            case .staleCoreAudioConnection:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                Text("通道失效")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Button("重启豆包") {
                    vm.runAlertAction(.restartDoubao)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)
            }
        }
    }

    private func utilityPill(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5.5)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. Minimal Footer Bar

    private var footerBar: some View {
        HStack(spacing: 7) {
            Button {
                vm.togglePause()
            } label: {
                HStack(spacing: 4.5) {
                    Image(systemName: vm.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(vm.isPaused ? "恢复" : "暂停")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    (vm.isPaused ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.075)),
                    in: Capsule()
                )
                .foregroundStyle(vm.isPaused ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.plain)

            Spacer()

            Text("v\(vm.appVersion)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    vm.showAdvanced.toggle()
                }
            } label: {
                HStack(spacing: 3.5) {
                    Text("高级")
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "gearshape")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    (vm.showAdvanced ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)),
                    in: Capsule()
                )
                .foregroundStyle(vm.showAdvanced ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)

            Button("退出") {
                vm.quitApp()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
    }

    // MARK: - Helpers

    private func cardSurface(cornerRadius: CGFloat, tint: Color? = nil) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(tint ?? Color.primary.opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.095), lineWidth: 0.65)
            )
    }

    private func resizedIcon(_ image: NSImage, size: CGFloat) -> NSImage {
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(width: size, height: size)
        return copy
    }
}

// MARK: - Offline Preview PNG Renderer via Real Offscreen NSHostingView (Zero Side Effects)

@MainActor
enum PopoverPreviewRenderer {
    /// Renders a pixel-accurate Retina 2x PNG of the v1.0.0 default view (left) and expanded `高级 ⚙` state (right).
    static func renderToPNG(path: String) -> Bool {
        let minimalVM = DjiMicViewModel.previewSample(showAdvanced: false, speaking: false, toast: "双击 · 切焦点 → Codex")
        let advancedVM = DjiMicViewModel.previewSample(showAdvanced: true, speaking: true, toast: nil)

        let composite = HStack(alignment: .top, spacing: 20) {
            VStack(spacing: 8) {
                Text("v1.0.0 默认视图（含手势反馈）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                DjiMicPopoverView(vm: minimalVM)
                    .background(Color(red: 0.15, green: 0.16, blue: 0.19))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
            }

            VStack(spacing: 8) {
                Text("v1.0.0 展开「高级 ⚙」（说话态）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                DjiMicPopoverView(vm: advancedVM)
                    .background(Color(red: 0.15, green: 0.16, blue: 0.19))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
            }
        }
        .padding(24)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.10, green: 0.12, blue: 0.18),
                    Color(red: 0.07, green: 0.09, blue: 0.13),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .environment(\.colorScheme, .dark)

        let hosting = NSHostingView(rootView: composite)
        hosting.appearance = NSAppearance(named: .darkAqua)
        let fitting = hosting.fittingSize
        let bounds = NSRect(origin: .zero, size: fitting)
        hosting.frame = bounds

        let window = NSWindow(
            contentRect: bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return true
        } catch {
            return false
        }
    }
}
