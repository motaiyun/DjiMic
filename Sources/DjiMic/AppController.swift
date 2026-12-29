import AppKit
import DjiMicCore
import Foundation
import os.lock

/// Central coordinator connecting DJI Bluetooth SPP, LC3 decoding, BlackHole 2ch audio,
/// multi-click gesture recognition, target-app focus routing, and Right-Option hotkeys.
final class AppController {
    private enum PrefKey {
        static let hotkeyMode = "djimic.hotkeyMode"
        static let hotkeyMigratedV2 = "djimic.hotkeyMigratedV2"
        static let triggerButton = "djimic.triggerButton"
        static let autoReturn = "djimic.autoReturn"
        static let audioGain = "djimic.audioGain"
        static let targetApp = "djimic.targetApp"
        static let doubleClickAction = "djimic.doubleClickAction"
        static let tripleClickAction = "djimic.tripleClickAction"
        static let multiClickSpeed = "djimic.multiClickSpeed"
        static let multiClickSpeedMigratedV3 = "djimic.multiClickSpeedMigratedV3"
        static let preRollEnabled = "djimic.preRollEnabled"
    }

    /// Calibrated from 13/13 live `Right Option Down -> coreaudiod BlackHole2ch StartIO` correlations
    /// (min 138ms, median 168ms, P90 251ms, max 317ms): 350ms guarantees 100% StartIO readiness + 33ms margin.
    static let preRollInjectDelayMs = 350
    static let preRollTailDrainTimeoutSec: TimeInterval = 2.2

    private enum PreRollSessionState {
        case idle
        case warmingUp(startSample: Int64, sessionGen: UInt64)
        case replaying(sessionGen: UInt64)
    }

    var onUIUpdate: (() -> Void)?
    var onLiveMeterTick: ((Double) -> Void)?

    let bluetooth = DjiBluetoothLink()
    let audioBridge = BlackHoleBridge(targetName: "BlackHole 2ch")
    let hotkey = HotkeySender()

    private let decodeQueue = DispatchQueue(label: "com.laomo.djimic.decode", qos: .userInteractive)
    private let decoder = Lc3AudioDecoder()
    private var gestureEngine = ButtonGestureEngine(
        button: .noiseCancel,
        debounceMs: 70,
        multiClickWindowMs: MultiClickSpeed.normal.rawValue,
        doubleClickEnabled: true,
        tripleClickEnabled: true
    )
    private var pcmScratch = [Float]()

    // Decode-queue-only state (strictly accessed on `decodeQueue` to avoid cross-thread data races)
    private var decodePaused = false
    private var decodeGain: Float = AudioGain.x2.rawValue
    private var frameCounter = 0
    private var frameRateWindowStartNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var smoothedPeakDB: Double = -96.0
    private var windowFrames = 0
    private var telemetryWindowStartNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var windowPeakLinear: Float = 0
    private var prevDecodedFrames = 0
    private var prevConcealedFrames = 0
    private var prevDecodeErrors = 0
    private var prevGapResets = 0
    private var prevEdgeNC: Bool?
    private var prevEdgeRec: Bool?
    private var prevEdgeLink: Bool?
    private var lastEdgeLoggedAtMs: Int?
    private var pendingFirstClickEdgeSample: Int64?

    // Main-thread UI & lifecycle state
    private(set) var isPaused = false
    private(set) var serialNumber: String?
    private(set) var lastStatus: DjiStatusReport?
    private(set) var isSpeakingActive = false
    private(set) var isDrainingTail = false
    private(set) var latestPeakDB: Double = -96.0
    private(set) var audioBridgeError: String?
    private(set) var framesLastSecond: Int = 0
    private(set) var lastTelemetryFps: Double?
    private(set) var isDegradedBluetoothLink = false
    private(set) var doubaoHealth: DoubaoAudioHealth = .notRunning
    private(set) var lastGestureToast: String?

    private var activeTargetPID: pid_t?
    private var speechStartedAtNs: UInt64?
    private var speechBaselineText: String?
    private var speechSessionGeneration: UInt64 = 0
    private var appFocusCycle = AppFocusCycle()
    private var pendingActivationWork: DispatchWorkItem?
    private var pendingComposerFocusWork: DispatchWorkItem?
    private var preRollState: PreRollSessionState = .idle
    private var preRollInjectWork: DispatchWorkItem?
    private var pendingRestartAfterDrainWork: DispatchWorkItem?
    private var tailDrainTimer: Timer?
    private var tailDrainGeneration: UInt64 = 0
    private var gestureFlushTimer: Timer?
    private var toastClearWork: DispatchWorkItem?
    private var gestureGeneration: UInt64 = 0
    private var loggedFirstStatus = false
    private var lastAxTrusted = false
    private var loggedDoubaoStale = false
    private var livePeakLock = os_unfair_lock()
    private var livePeakDBAtomic: Double = -96.0
    private var meterTimer: Timer?
    private var statsTick = 0
    private var liveTelemetryTicks = 0
    private var statsTimer: Timer?
    private var appNapActivity: NSObjectProtocol?
    private let startTimeNs = DispatchTime.now().uptimeNanoseconds

    private func monotonicNowMs() -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - startTimeNs) / 1_000_000)
    }

    private func storeLivePeakDB(_ db: Double) {
        os_unfair_lock_lock(&livePeakLock)
        livePeakDBAtomic = db
        os_unfair_lock_unlock(&livePeakLock)
    }

    func currentLivePeakDB() -> Double {
        os_unfair_lock_lock(&livePeakLock)
        let db = livePeakDBAtomic
        os_unfair_lock_unlock(&livePeakLock)
        return db
    }

    /// Enable smooth ~18 Hz VU meter polling ONLY while the popover is visible (zero idle CPU when closed).
    func setPopoverOpen(_ isOpen: Bool) {
        meterTimer?.invalidate()
        meterTimer = nil
        if isOpen {
            refreshDoubaoHealth()
            notifyUI()
            let timer = Timer(timeInterval: 0.055, repeats: true) { [weak self] _ in
                guard let self else { return }
                let db = self.isPaused ? -96.0 : self.currentLivePeakDB()
                self.onLiveMeterTick?(db)
            }
            RunLoop.main.add(timer, forMode: .common)
            meterTimer = timer
        }
    }

    var hotkeyMode: HotkeyMode {
        didSet {
            UserDefaults.standard.set(hotkeyMode.rawValue, forKey: PrefKey.hotkeyMode)
            UserDefaults.standard.set(true, forKey: PrefKey.hotkeyMigratedV2)
            cancelPendingGesturesAndResetSpeaking()
            Log.write("切换快捷键模式 → \(hotkeyMode.rawValue)")
            notifyUI()
        }
    }

    var triggerButton: TriggerButton {
        didSet {
            UserDefaults.standard.set(triggerButton.rawValue, forKey: PrefKey.triggerButton)
            let newButton = triggerButton
            invalidateGestureFlushTimer()
            decodeQueue.async { [weak self] in
                guard let self else { return }
                self.gestureEngine.button = newButton
                self.gestureEngine.reset()
            }
            cancelPendingGesturesAndResetSpeaking()
            Log.write("切换触发按键 → \(triggerButton.rawValue)")
            notifyUI()
        }
    }

    var autoReturnDelay: AutoReturnDelay {
        didSet {
            UserDefaults.standard.set(autoReturnDelay.rawValue, forKey: PrefKey.autoReturn)
            Log.write("切换自动回车延时 → \(autoReturnDelay.rawValue)s")
            notifyUI()
        }
    }

    var audioGain: AudioGain {
        didSet {
            UserDefaults.standard.set(Double(audioGain.rawValue), forKey: PrefKey.audioGain)
            let newGain = audioGain.rawValue
            decodeQueue.async { [weak self] in
                self?.decodeGain = newGain
            }
            Log.write("切换麦克风增益 → \(audioGain.shortLabel)")
            notifyUI()
        }
    }

    var targetApp: TargetAppSelection {
        didSet {
            UserDefaults.standard.set(targetApp.storageValue, forKey: PrefKey.targetApp)
            Log.write("切换目标应用 → \(targetApp.label) (\(targetApp.storageValue))")
            notifyUI()
        }
    }

    var doubleClickAction: DoubleClickAction {
        didSet {
            UserDefaults.standard.set(doubleClickAction.rawValue, forKey: PrefKey.doubleClickAction)
            syncGestureConfigToDecodeQueue()
            Log.write("切换双击动作 → \(doubleClickAction.rawValue)")
            notifyUI()
        }
    }

    var tripleClickAction: TripleClickAction {
        didSet {
            UserDefaults.standard.set(tripleClickAction.rawValue, forKey: PrefKey.tripleClickAction)
            syncGestureConfigToDecodeQueue()
            Log.write("切换三击动作 → \(tripleClickAction.rawValue)")
            notifyUI()
        }
    }

    var multiClickSpeed: MultiClickSpeed {
        didSet {
            UserDefaults.standard.set(multiClickSpeed.rawValue, forKey: PrefKey.multiClickSpeed)
            UserDefaults.standard.set(true, forKey: PrefKey.multiClickSpeedMigratedV3)
            syncGestureConfigToDecodeQueue()
            Log.write("切换连击判定窗口 → \(multiClickSpeed.rawValue)ms")
            notifyUI()
        }
    }

    var preRollEnabled: Bool {
        didSet {
            UserDefaults.standard.set(preRollEnabled, forKey: PrefKey.preRollEnabled)
            if !preRollEnabled {
                abortPreRollAndTailDrain(releaseHotkey: isDrainingTail)
            }
            Log.write("切换防吞字预录缓冲 → \(preRollEnabled ? "开" : "关")")
            notifyUI()
        }
    }

    init() {
        let defaults = UserDefaults.standard

        // Migrate legacy v0.1 default `right_option_tap` -> `right_option_hold` once
        // (DoubaoIme long-press-only shortcut requires >= 150ms hold).
        let storedHotkeyRaw = defaults.string(forKey: PrefKey.hotkeyMode)
        let migratedV2 = defaults.bool(forKey: PrefKey.hotkeyMigratedV2)
        if !migratedV2 && (storedHotkeyRaw == nil || storedHotkeyRaw == HotkeyMode.rightOptionTap.rawValue) {
            hotkeyMode = .rightOptionHold
            defaults.set(HotkeyMode.rightOptionHold.rawValue, forKey: PrefKey.hotkeyMode)
            defaults.set(true, forKey: PrefKey.hotkeyMigratedV2)
            if storedHotkeyRaw == HotkeyMode.rightOptionTap.rawValue {
                Log.write("已自动迁移快捷键默认模式：right_option_tap → right_option_hold（适配豆包长按右 Option）")
            }
        } else {
            hotkeyMode = HotkeyMode(rawValue: storedHotkeyRaw ?? "") ?? .rightOptionHold
            if !migratedV2 {
                defaults.set(true, forKey: PrefKey.hotkeyMigratedV2)
            }
        }

        triggerButton = TriggerButton(rawValue: defaults.string(forKey: PrefKey.triggerButton) ?? "") ?? .noiseCancel
        let savedAuto = defaults.object(forKey: PrefKey.autoReturn) as? Double ?? AutoReturnDelay.normal.rawValue
        autoReturnDelay = AutoReturnDelay(rawValue: savedAuto) ?? .normal
        let savedGain = Float(defaults.object(forKey: PrefKey.audioGain) as? Double ?? Double(AudioGain.x2.rawValue))
        audioGain = AudioGain(rawValue: savedGain) ?? .x2
        targetApp = TargetAppSelection.fromStorage(defaults.string(forKey: PrefKey.targetApp))

        doubleClickAction = DoubleClickAction(rawValue: defaults.string(forKey: PrefKey.doubleClickAction) ?? "") ?? .switchFocus
        tripleClickAction = TripleClickAction(rawValue: defaults.string(forKey: PrefKey.tripleClickAction) ?? "") ?? .deleteQueuedOrUndo

        // One-time calibration migration (V3): upgrade legacy 550/650/850/950ms windows to 1100ms default
        // after empirical Mic 2 double-click intervals measured at 749ms (3 slots) & 985ms (4 slots).
        let storedWindow = defaults.object(forKey: PrefKey.multiClickSpeed) as? Int
        let speedMigratedV3 = defaults.bool(forKey: PrefKey.multiClickSpeedMigratedV3)
        if !speedMigratedV3 {
            multiClickSpeed = .normal
            defaults.set(MultiClickSpeed.normal.rawValue, forKey: PrefKey.multiClickSpeed)
            defaults.set(true, forKey: PrefKey.multiClickSpeedMigratedV3)
            if let old = storedWindow, old != MultiClickSpeed.normal.rawValue {
                Log.write("已自动校准连击判定窗口：\(old)ms → \(MultiClickSpeed.normal.rawValue)ms（适配 Mic 2 实测 749ms/985ms 3–4 槽间隔）")
            }
        } else {
            multiClickSpeed = MultiClickSpeed(rawValue: storedWindow ?? MultiClickSpeed.normal.rawValue) ?? .normal
        }

        if defaults.object(forKey: PrefKey.preRollEnabled) == nil {
            preRollEnabled = true
        } else {
            preRollEnabled = defaults.bool(forKey: PrefKey.preRollEnabled)
        }

        decodeGain = audioGain.rawValue
        gestureEngine.button = triggerButton
        gestureEngine.multiClickWindowMs = multiClickSpeed.rawValue
        gestureEngine.doubleClickEnabled = (doubleClickAction != .off)
        gestureEngine.tripleClickEnabled = (tripleClickAction != .off)
        wireCallbacks()
    }

    private func syncGestureConfigToDecodeQueue() {
        let dblEnabled = (doubleClickAction != .off)
        let tplEnabled = (tripleClickAction != .off)
        let windowMs = multiClickSpeed.rawValue
        invalidateGestureFlushTimer()
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.gestureEngine.doubleClickEnabled = dblEnabled
            self.gestureEngine.tripleClickEnabled = tplEnabled
            self.gestureEngine.multiClickWindowMs = windowMs
            self.gestureEngine.cancelPending()
            self.pendingFirstClickEdgeSample = nil
        }
    }

    private func invalidateGestureFlushTimer() {
        gestureGeneration &+= 1
        gestureFlushTimer?.invalidate()
        gestureFlushTimer = nil
    }

    private func abortPreRollAndTailDrain(releaseHotkey: Bool = false) {
        let wasDraining = isDrainingTail
        preRollInjectWork?.cancel()
        preRollInjectWork = nil
        pendingRestartAfterDrainWork?.cancel()
        pendingRestartAfterDrainWork = nil
        tailDrainGeneration &+= 1
        tailDrainTimer?.invalidate()
        tailDrainTimer = nil
        isDrainingTail = false
        preRollState = .idle
        audioBridge.exitSpeakingMode()
        if releaseHotkey && wasDraining {
            let expectedPID = activeTargetPID
            activeTargetPID = nil
            speechStartedAtNs = nil
            speechBaselineText = nil
            hotkey.handleStopSpeaking(mode: hotkeyMode, autoReturn: .off, expectedFrontmostPID: expectedPID)
        }
    }

    private func cancelPendingGesturesAndResetSpeaking() {
        invalidateGestureFlushTimer()
        cancelPendingActivation()
        abortPreRollAndTailDrain(releaseHotkey: false)
        hotkey.releaseAllSafety()
        isSpeakingActive = false
        activeTargetPID = nil
        speechStartedAtNs = nil
        speechBaselineText = nil
        decodeQueue.async { [weak self] in
            self?.gestureEngine.cancelPending()
            self?.pendingFirstClickEdgeSample = nil
        }
    }

    private func scheduleGestureFlush(deadlineMs: Int) {
        gestureFlushTimer?.invalidate()
        gestureFlushTimer = nil
        let gen = gestureGeneration
        let delayMs = max(10, deadlineMs - monotonicNowMs())
        let timer = Timer(timeInterval: Double(delayMs) / 1000.0, repeats: false) { [weak self] _ in
            guard let self, self.gestureGeneration == gen else { return }
            self.gestureFlushTimer = nil
            self.decodeQueue.async { [weak self] in
                guard let self, !self.decodePaused else { return }
                let nowMs = self.monotonicNowMs()
                let edgeSample = self.pendingFirstClickEdgeSample
                if let flushed = self.gestureEngine.flush(atMs: nowMs) {
                    self.pendingFirstClickEdgeSample = nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.gestureGeneration == gen, !self.isPaused else { return }
                        self.handleGesture(flushed, status: self.lastStatus, firstClickEdgeSample: edgeSample)
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        gestureFlushTimer = timer
    }

    private func showGestureToast(_ text: String) {
        toastClearWork?.cancel()
        lastGestureToast = text
        notifyUI()
        let work = DispatchWorkItem { [weak self] in
            self?.toastClearWork = nil
            self?.lastGestureToast = nil
            self?.notifyUI()
        }
        toastClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func wireCallbacks() {
        bluetooth.isHfpReadyCheck = {
            BlackHoleBridge.hasDjiCoreAudioDevice()
        }

        bluetooth.onBluetoothActivity = { [weak self] in
            guard let self else { return }
            BlackHoleBridge.guardAgainstDjiAudioHijack(allowInputRestore: !self.isPaused)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                BlackHoleBridge.guardAgainstDjiAudioHijack(allowInputRestore: !self.isPaused)
            }
        }

        bluetooth.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .live(let name, let ch):
                Log.write("蓝牙链路就绪：\(name) (RFCOMM \(ch))")
                self.liveTelemetryTicks = 0
                self.isDegradedBluetoothLink = (self.bluetooth.currentMTU > 0 && self.bluetooth.currentMTU < 667)
                BlackHoleBridge.guardAgainstDjiAudioHijack(allowInputRestore: !self.isPaused)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self else { return }
                    BlackHoleBridge.guardAgainstDjiAudioHijack(allowInputRestore: !self.isPaused)
                }
                self.ensureAudioBridge()
                self.decodeQueue.async {
                    self.resetTelemetryWindowOnDecodeQueue()
                }
            case .stopped, .waitingForDevice, .retrying, .needsBluetoothPermission:
                self.invalidateGestureFlushTimer()
                self.decodeQueue.async {
                    self.decoder?.reset()
                    self.gestureEngine.reset()
                    self.prevEdgeNC = nil
                    self.prevEdgeRec = nil
                    self.prevEdgeLink = nil
                    self.lastEdgeLoggedAtMs = nil
                    self.pendingFirstClickEdgeSample = nil
                    self.frameCounter = 0
                    self.smoothedPeakDB = -96.0
                    self.storeLivePeakDB(-96.0)
                    self.resetTelemetryWindowOnDecodeQueue()
                }
                self.cancelPendingActivation()
                self.abortPreRollAndTailDrain(releaseHotkey: false)
                self.loggedFirstStatus = false
                self.liveTelemetryTicks = 0
                self.audioBridge.clearBuffer()
                self.hotkey.releaseAllSafety()
                self.isSpeakingActive = false
                self.activeTargetPID = nil
                self.speechStartedAtNs = nil
                self.speechBaselineText = nil
                self.latestPeakDB = -96.0
                self.framesLastSecond = 0
                self.lastTelemetryFps = nil
                self.isDegradedBluetoothLink = false
            case .connecting:
                break
            }
            self.notifyUI()
        }

        bluetooth.onSerialNumber = { [weak self] sn in
            self?.serialNumber = sn
            Log.write("识别发射器序列号：\(sn)")
            self?.notifyUI()
        }

        bluetooth.onAudioFrame = { [weak self] seq, payload in
            guard let self else { return }
            self.decodeQueue.async {
                guard !self.decodePaused, let dec = self.decoder else { return }
                self.pcmScratch.removeAll(keepingCapacity: true)
                dec.decode(sequence: seq, payload: payload[...], gain: self.decodeGain, into: &self.pcmScratch)
                let peak = self.audioBridge.pushSamples(self.pcmScratch)
                self.frameCounter += 1
                self.windowFrames += 1
                if peak > self.windowPeakLinear {
                    self.windowPeakLinear = peak
                }
                let db = peak > 1e-6 ? 20.0 * log10(Double(peak)) : -96.0
                self.smoothedPeakDB = max(db, self.smoothedPeakDB * 0.85 + db * 0.15)
                self.storeLivePeakDB(self.smoothedPeakDB)
            }
        }

        bluetooth.onStatus = { [weak self] status in
            guard let self else { return }
            self.decodeQueue.async {
                guard !self.decodePaused else { return }
                let nowMs = self.monotonicNowMs()
                let prevNC = self.prevEdgeNC
                let prevRec = self.prevEdgeRec
                let prevLink = self.prevEdgeLink
                let prevPending = self.gestureEngine.pendingClicks
                let prevAnchor = self.pendingFirstClickEdgeSample
                let currentSample = self.audioBridge.currentWrittenSample()

                let step = self.gestureEngine.consume(status, atMs: nowMs)
                let pendingAfter = self.gestureEngine.pendingClicks

                // Sample-accurate 1st-click anchor capture (zero main-thread lag):
                // - Flushed/immediate events get prevAnchor (if pending existed) else currentSample.
                // - Newly opened 1st-click window captures currentSample.
                let eventEdgeSample: Int64?
                if !step.events.isEmpty {
                    eventEdgeSample = (prevPending > 0 ? prevAnchor : nil) ?? currentSample
                } else {
                    eventEdgeSample = nil
                }

                if pendingAfter == 1 && (prevPending == 0 || !step.events.isEmpty) {
                    self.pendingFirstClickEdgeSample = currentSample
                } else if pendingAfter == 0 {
                    self.pendingFirstClickEdgeSample = nil
                }

                if let pNC = prevNC, let pRec = prevRec, let pLink = prevLink,
                   (pNC != status.noiseCancelEnabled || pRec != status.recordingEnabled || pLink != status.linkButtonPressed) {
                    let dtMs = self.lastEdgeLoggedAtMs.map { nowMs - $0 } ?? 0
                    self.lastEdgeLoggedAtMs = nowMs
                    Log.write("按键边沿：NC=\(pNC)->\(status.noiseCancelEnabled) Rec=\(pRec)->\(status.recordingEnabled) Link=\(pLink)->\(status.linkButtonPressed) dt=\(dtMs)ms pending=\(pendingAfter)")
                }
                self.prevEdgeNC = status.noiseCancelEnabled
                self.prevEdgeRec = status.recordingEnabled
                self.prevEdgeLink = status.linkButtonPressed

                DispatchQueue.main.async {
                    guard !self.isPaused else { return }
                    let changed = self.lastStatus != status
                    if !self.loggedFirstStatus {
                        self.loggedFirstStatus = true
                        Log.write("首次收到状态包：NC=\(status.noiseCancelEnabled) Rec=\(status.recordingEnabled) Link=\(status.linkButtonPressed) raw=\(status.hexString)")
                    }
                    self.lastStatus = status

                    if let deadlineMs = step.nextDeadlineMs {
                        self.scheduleGestureFlush(deadlineMs: deadlineMs)
                    } else if !step.events.isEmpty {
                        self.gestureFlushTimer?.invalidate()
                        self.gestureFlushTimer = nil
                    }

                    for ev in step.events {
                        self.handleGesture(ev, status: status, firstClickEdgeSample: eventEdgeSample)
                    }
                    if step.events.isEmpty && changed {
                        self.notifyUI()
                    }
                }
            }
        }
    }

    private func resetTelemetryWindowOnDecodeQueue() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        frameRateWindowStartNs = nowNs
        telemetryWindowStartNs = nowNs
        windowFrames = 0
        windowPeakLinear = 0
        if let dec = decoder {
            prevDecodedFrames = dec.decodedFrames
            prevConcealedFrames = dec.concealedFrames
            prevDecodeErrors = dec.decodeErrors
            prevGapResets = dec.gapResets
        }
    }

    private func cancelPendingActivation() {
        pendingActivationWork?.cancel()
        pendingActivationWork = nil
        cancelPendingComposerFocus()
    }

    private func cancelPendingComposerFocus() {
        pendingComposerFocusWork?.cancel()
        pendingComposerFocusWork = nil
    }

    func currentFrontmostCandidate() -> RunningAppCandidate? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        return RunningAppCandidate(
            bundleIdentifier: front.bundleIdentifier,
            localizedName: front.localizedName,
            processIdentifier: front.processIdentifier
        )
    }

    func effectiveAppProfile() -> EffectiveAppProfile {
        EffectiveAppProfile.resolve(targetApp: targetApp, frontmost: currentFrontmostCandidate())
    }

    /// Running regular desktop apps suitable for Target App pinning (excluding DjiMic itself).
    func runningRegularAppCandidates() -> [RunningAppCandidate] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        var seenKeys = Set<String>()
        var results: [RunningAppCandidate] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  app.processIdentifier != myPID else { continue }
            let bid = app.bundleIdentifier
            let name = app.localizedName
            let dedupeKey = (bid?.lowercased() ?? "") + "|" + (name?.lowercased() ?? "")
            guard seenKeys.insert(dedupeKey).inserted else { continue }
            results.append(RunningAppCandidate(
                bundleIdentifier: bid,
                localizedName: name,
                processIdentifier: app.processIdentifier
            ))
        }
        return results.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    private func resolveAndActivateTargetApp(
        resetSpeakingOnFail: Bool = true,
        then action: @escaping (_ expectedPID: pid_t?) -> Void
    ) {
        cancelPendingActivation()

        if targetApp == .universal {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            action(pid)
            return
        }

        let candidates = runningRegularAppCandidates()
        guard let matched = targetApp.match(in: candidates),
              let runningApp = NSRunningApplication(processIdentifier: matched.processIdentifier),
              !runningApp.isTerminated else {
            Log.write("目标应用「\(targetApp.label)」当前未运行，已跳过快捷键触发（避免误发到其他窗口）")
            showGestureToast("目标应用未运行：\(targetApp.label)")
            if resetSpeakingOnFail {
                abortPreRollAndTailDrain(releaseHotkey: false)
                isSpeakingActive = false
                activeTargetPID = nil
                speechStartedAtNs = nil
                speechBaselineText = nil
            }
            notifyUI()
            return
        }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontPID == runningApp.processIdentifier {
            Log.write("目标应用「\(runningApp.localizedName ?? targetApp.label)」已处于前台 (pid=\(runningApp.processIdentifier))")
            action(runningApp.processIdentifier)
            return
        }

        if runningApp.isHidden {
            _ = runningApp.unhide()
        }
        let activated = runningApp.activate()
        if let appURL = runningApp.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, _ in }
        }
        let targetPID = runningApp.processIdentifier
        let targetLabel = runningApp.localizedName ?? targetApp.label
        Log.write("已激活目标应用：\(targetLabel) (pid=\(targetPID), activate=\(activated))，等待窗口与输入法聚焦后发送快捷键")

        // Poll up to ~280ms for cooperative macOS activation to settle, then allow 50ms for InputMethodKit.
        // If macOS refuses/delays activation past deadline and another app is still frontmost, skip safely
        // instead of firing the hotkey into the wrong window.
        let deadline = DispatchTime.now() + 0.28
        func pollFrontmost() {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isPaused else { return }
                let frontNow = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if frontNow == targetPID {
                    let settleWork = DispatchWorkItem { [weak self] in
                        guard let self, !self.isPaused else { return }
                        self.pendingActivationWork = nil
                        action(targetPID)
                    }
                    self.pendingActivationWork = settleWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: settleWork)
                } else if DispatchTime.now() >= deadline {
                    self.pendingActivationWork = nil
                    let frontName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知"
                    Log.write("目标应用「\(targetLabel)」(pid=\(targetPID)) 未能在时限内切到前台（当前前台：\(frontName)），已跳过发送快捷键防误发")
                    if resetSpeakingOnFail {
                        self.abortPreRollAndTailDrain(releaseHotkey: false)
                        self.isSpeakingActive = false
                        self.activeTargetPID = nil
                        self.speechStartedAtNs = nil
                        self.speechBaselineText = nil
                    }
                    self.notifyUI()
                } else {
                    pollFrontmost()
                }
            }
            self.pendingActivationWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
        }
        let initialWork = DispatchWorkItem { [weak self] in
            guard let self, !self.isPaused else { return }
            let frontNow = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if frontNow == targetPID {
                let settleWork = DispatchWorkItem { [weak self] in
                    guard let self, !self.isPaused else { return }
                    self.pendingActivationWork = nil
                    action(targetPID)
                }
                self.pendingActivationWork = settleWork
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: settleWork)
            } else {
                pollFrontmost()
            }
        }
        pendingActivationWork = initialWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: initialWork)
    }

    // MARK: - Multi-Click Gesture Handling

    private func handleGesture(_ gesture: GestureEvent, status: DjiStatusReport?, firstClickEdgeSample: Int64? = nil) {
        let nc = status?.noiseCancelEnabled ?? false
        let rec = status?.recordingEnabled ?? false
        let link = status?.linkButtonPressed ?? false
        Log.write("手势识别：\(gesture) | speaking=\(isSpeakingActive) draining=\(isDrainingTail) NC=\(nc) Rec=\(rec) Link=\(link) target=\(targetApp.label)")

        switch gesture {
        case .singleClick:
            handleSingleClickToggle(firstClickEdgeSample: firstClickEdgeSample)
        case .doubleClick:
            handleDoubleClick()
        case .tripleClick:
            handleTripleClick()
        }
    }

    private func handleSingleClickToggle(firstClickEdgeSample: Int64?) {
        if pendingActivationWork != nil {
            cancelPendingActivation()
            abortPreRollAndTailDrain(releaseHotkey: false)
            isSpeakingActive = false
            activeTargetPID = nil
            speechStartedAtNs = nil
            speechBaselineText = nil
            Log.write("单击早于目标应用聚焦完成，已取消待发开始快捷键")
            showGestureToast("已取消说话触发")
            notifyUI()
            return
        }

        // If user clicks again while a short tail-drain is still finishing, never lock them out:
        // release Right Option immediately (no stray auto-return) and start the new speaking session cleanly.
        if isDrainingTail {
            Log.write("尾音排空期间收到新单击，立即结束上轮并开启新说话会话")
            abortPreRollAndTailDrain(releaseHotkey: true)
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isPaused else { return }
                self.pendingRestartAfterDrainWork = nil
                self.startSpeakingSession(firstClickEdgeSample: firstClickEdgeSample)
            }
            pendingRestartAfterDrainWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
            notifyUI()
            return
        }

        if !isSpeakingActive {
            startSpeakingSession(firstClickEdgeSample: firstClickEdgeSample)
        } else {
            stopSpeakingSession(stopClickEdgeSample: firstClickEdgeSample)
        }
    }

    private func startSpeakingSession(firstClickEdgeSample: Int64?) {
        pendingRestartAfterDrainWork?.cancel()
        pendingRestartAfterDrainWork = nil
        isSpeakingActive = true
        isDrainingTail = false
        speechSessionGeneration &+= 1
        let sessionGen = speechSessionGeneration
        speechStartedAtNs = DispatchTime.now().uptimeNanoseconds
        speechBaselineText = nil

        let usePreRoll = preRollEnabled && hotkeyMode != .none && (firstClickEdgeSample != nil)
        if usePreRoll, let anchorEdge = firstClickEdgeSample {
            let startSample = AudioTelemetryMath.preClickAnchorSample(clickEdgeSample: anchorEdge)
            preRollState = .warmingUp(startSample: startSample, sessionGen: sessionGen)
            audioBridge.beginPreRollWarmup(sessionID: sessionGen)
        } else {
            preRollState = .idle
            audioBridge.exitSpeakingMode()
        }

        notifyUI()
        resolveAndActivateTargetApp(resetSpeakingOnFail: true) { [weak self] expectedPID in
            guard let self, self.isSpeakingActive, !self.isPaused, self.speechSessionGeneration == sessionGen else { return }
            self.activeTargetPID = expectedPID
            self.speechStartedAtNs = DispatchTime.now().uptimeNanoseconds
            if let pid = expectedPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier {
                QueuedMessageCanceller.probeFocusedTextAsync(pid: pid) { [weak self] probe in
                    guard let self, self.speechSessionGeneration == sessionGen else { return }
                    self.speechBaselineText = probe.text
                }
            }
            self.hotkey.handleStartSpeaking(mode: self.hotkeyMode)

            if case .warmingUp(let startSample, let gen) = self.preRollState, gen == sessionGen {
                self.schedulePreRollInjection(startSample: startSample, sessionGen: sessionGen)
            }
            self.notifyUI()
        }
    }

    private func schedulePreRollInjection(startSample: Int64, sessionGen: UInt64) {
        preRollInjectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPaused, self.speechSessionGeneration == sessionGen else { return }
            self.preRollInjectWork = nil
            self.decodeQueue.async { [weak self] in
                guard let self, !self.decodePaused else { return }
                guard let slice = self.audioBridge.beginPreRollReplay(
                    fromSample: startSample,
                    expectedSessionID: sessionGen
                ) else {
                    return
                }
                let sec = Double(slice.samples.count) / 48_000.0
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isPaused, self.speechSessionGeneration == sessionGen else {
                        self?.audioBridge.exitSpeakingMode()
                        return
                    }
                    self.preRollState = .replaying(sessionGen: sessionGen)
                    Log.write(String(
                        format: "已注入防吞字预录缓冲：%.2fs（含点击前0.25s + 连击窗 + 启动缓冲 %dms）",
                        sec, Self.preRollInjectDelayMs
                    ))
                }
            }
        }
        preRollInjectWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(Self.preRollInjectDelayMs) / 1_000.0,
            execute: work
        )
    }

    private func stopSpeakingSession(stopClickEdgeSample: Int64?) {
        let sessionGen = speechSessionGeneration
        let expectedPID = activeTargetPID
        let startedAt = speechStartedAtNs
        let baseline = speechBaselineText

        let hasActivePreRoll: Bool = {
            guard preRollEnabled, hotkeyMode != .none else { return false }
            switch preRollState {
            case .warmingUp(_, let gen), .replaying(let gen):
                return gen == sessionGen
            case .idle:
                return false
            }
        }()

        guard hasActivePreRoll else {
            isSpeakingActive = false
            activeTargetPID = nil
            speechStartedAtNs = nil
            speechBaselineText = nil
            abortPreRollAndTailDrain(releaseHotkey: false)
            let durationSec = startedAt.map { Double(DispatchTime.now().uptimeNanoseconds - $0) / 1_000_000_000.0 } ?? 0
            hotkey.handleStopSpeaking(
                mode: hotkeyMode,
                autoReturn: autoReturnDelay,
                expectedFrontmostPID: expectedPID,
                speechDurationSec: durationSec,
                baselineTextSnapshot: baseline
            )
            notifyUI()
            return
        }

        // Pre-roll speaking mode: hold Right Option briefly while HAL plays out the remaining ~0.5–0.8s tail
        // up to stopClickEdgeSample + 250ms (bounded by 2.2s safety cap; handles ultra-short speech cleanly).
        let stopEdge = stopClickEdgeSample ?? audioBridge.currentWrittenSample()
        let stopTargetSample = AudioTelemetryMath.stopTargetSample(stopEdgeSample: stopEdge)
        isSpeakingActive = false
        isDrainingTail = true
        tailDrainGeneration &+= 1
        let drainGen = tailDrainGeneration
        let drainStartNs = DispatchTime.now().uptimeNanoseconds

        func evaluateDrain(controller: AppController) -> Bool {
            guard !controller.isPaused,
                  controller.tailDrainGeneration == drainGen,
                  controller.speechSessionGeneration == sessionGen else {
                return true
            }
            let elapsedDrainSec = Double(DispatchTime.now().uptimeNanoseconds - drainStartNs) / 1_000_000_000.0
            let isInjected: Bool = {
                if case .replaying(let g) = controller.preRollState, g == sessionGen { return true }
                return false
            }()
            let playedThrough = controller.audioBridge.playedThroughWrittenSample()
            let reachedTarget = isInjected && (playedThrough.map { $0 >= stopTargetSample } ?? true)
            let timedOut = elapsedDrainSec >= Self.preRollTailDrainTimeoutSec

            guard reachedTarget || timedOut else { return false }

            controller.tailDrainTimer?.invalidate()
            controller.tailDrainTimer = nil
            controller.preRollInjectWork?.cancel()
            controller.preRollInjectWork = nil
            controller.isDrainingTail = false
            controller.preRollState = .idle
            controller.activeTargetPID = nil
            controller.speechStartedAtNs = nil
            controller.speechBaselineText = nil
            controller.audioBridge.exitSpeakingMode()

            let durationSec = startedAt.map { Double(DispatchTime.now().uptimeNanoseconds - $0) / 1_000_000_000.0 } ?? 0
            let suffix = (timedOut && !reachedTarget) ? " · 达到上限" : ""
            Log.write(String(format: "预录尾音排空完成（%.2fs%@）→ 松开右 Option", elapsedDrainSec, suffix))

            controller.hotkey.handleStopSpeaking(
                mode: controller.hotkeyMode,
                autoReturn: controller.autoReturnDelay,
                expectedFrontmostPID: expectedPID,
                speechDurationSec: durationSec,
                baselineTextSnapshot: baseline
            )
            controller.notifyUI()
            return true
        }

        if evaluateDrain(controller: self) {
            return
        }

        tailDrainTimer?.invalidate()
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self else { return }
            _ = evaluateDrain(controller: self)
        }
        RunLoop.main.add(timer, forMode: .common)
        tailDrainTimer = timer
        notifyUI()
    }

    private func handleDoubleClick() {
        guard doubleClickAction != .off else {
            Log.write("双击动作已关闭，忽略双击")
            return
        }

        let wasWaitingForStart = (pendingActivationWork != nil)
        let wasHoldingKey = (isSpeakingActive && !wasWaitingForStart) || isDrainingTail
        cancelPendingActivation()
        abortPreRollAndTailDrain(releaseHotkey: false)
        hotkey.cancelPendingReturn()

        if doubleClickAction == .switchFocus {
            if wasHoldingKey {
                // Release Right Option cleanly first (zero stuck key, zero misfired Return into the new app)
                isSpeakingActive = false
                let expectedPID = activeTargetPID
                activeTargetPID = nil
                speechStartedAtNs = nil
                speechBaselineText = nil
                hotkey.handleStopSpeaking(mode: hotkeyMode, autoReturn: .off, expectedFrontmostPID: expectedPID)
            } else {
                isSpeakingActive = false
                activeTargetPID = nil
                speechStartedAtNs = nil
                speechBaselineText = nil
            }
            performFocusSwitchAntigravityCodex()
            notifyUI()
            return
        }

        if wasHoldingKey {
            // Speaking / draining -> stop Right Option immediately (cancel regular autoReturn), then schedule guarded double-click send
            isSpeakingActive = false
            let expectedPID = activeTargetPID
            activeTargetPID = nil
            speechStartedAtNs = nil
            speechBaselineText = nil
            hotkey.handleStopSpeaking(mode: hotkeyMode, autoReturn: .off, expectedFrontmostPID: expectedPID)

            let profile = effectiveAppProfile()
            guard let resolved = doubleClickAction.resolve(for: profile) else {
                notifyUI()
                return
            }
            let settleDelay = (autoReturnDelay != .off) ? autoReturnDelay.rawValue : 1.0
            showGestureToast("双击 · 停讲并\(resolved.toastLabel)")
            hotkey.scheduleGuardedAction(
                delay: settleDelay,
                expectedFrontmostPID: expectedPID,
                label: "双击\(resolved.toastLabel)"
            ) { [weak self] in
                guard let self, !self.isPaused else { return }
                let liveProfile = self.effectiveAppProfile()
                if let liveKey = self.doubleClickAction.resolve(for: liveProfile) {
                    self.hotkey.executeGestureKeystroke(liveKey, context: "停讲双击/\(liveProfile.displayName)")
                }
            }
            notifyUI()
            return
        }

        // Idle (or start hadn't fired yet) -> NEVER touch Right Option! Focus targetApp if pinned and send immediately.
        isSpeakingActive = false
        activeTargetPID = nil
        speechStartedAtNs = nil
        speechBaselineText = nil
        resolveAndActivateTargetApp(resetSpeakingOnFail: false) { [weak self] _ in
            guard let self, !self.isPaused else { return }
            let profile = self.effectiveAppProfile()
            guard let resolved = self.doubleClickAction.resolve(for: profile) else { return }
            self.hotkey.executeGestureKeystroke(resolved, context: "双击/\(profile.displayName)")
            self.showGestureToast("双击 · \(resolved.toastLabel) (\(profile.displayName))")
        }
    }

    private func performFocusSwitchAntigravityCodex() {
        let front = currentFrontmostCandidate()
        let running = runningRegularAppCandidates()
        guard let decision = appFocusCycle.nextTarget(frontmost: front, runningCandidates: running),
              let runningApp = NSRunningApplication(processIdentifier: decision.candidate.processIdentifier),
              !runningApp.isTerminated else {
            Log.write("双击切焦点：Antigravity 与 Codex 均未运行，跳过")
            showGestureToast("Antigravity / Codex 未运行")
            return
        }

        if runningApp.isHidden {
            _ = runningApp.unhide()
        }
        let activated = runningApp.activate()
        if let appURL = runningApp.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, _ in }
        }

        // Keep `.universal` intact; if pinned to Antigravity or Codex, follow the newly focused app
        // so the next voice dictation doesn't snap focus back.
        if targetApp == .antigravity || targetApp == .codex {
            targetApp = decision.target.targetSelection
        }

        let label = decision.target.displayName
        let targetPID = runningApp.processIdentifier
        let profile: EffectiveAppProfile = (decision.target == .antigravity) ? .antigravity : .codex
        Log.write("双击切焦点 → \(label) (pid=\(targetPID), activate=\(activated), mode=\(targetApp.storageValue))")
        showGestureToast("双击 · 切焦点 → \(label)")
        scheduleComposerAutoFocus(targetPID: targetPID, label: label, profile: profile, delaySec: 0.12, allowRetry: true)
    }

    private func scheduleComposerAutoFocus(
        targetPID: pid_t,
        label: String,
        profile: EffectiveAppProfile,
        delaySec: TimeInterval,
        allowRetry: Bool
    ) {
        cancelPendingComposerFocus()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPaused else { return }
            self.pendingComposerFocusWork = nil
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard frontPID == targetPID else {
                if allowRetry {
                    self.scheduleComposerAutoFocus(targetPID: targetPID, label: label, profile: profile, delaySec: 0.14, allowRetry: false)
                } else {
                    let frontName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知"
                    Log.write("切焦点后目标应用「\(label)」(pid=\(targetPID)) 未成为前台（当前：\(frontName)），跳过自动聚焦输入框")
                }
                return
            }

            QueuedMessageCanceller.ensureComposerFocusedAsync(pid: targetPID, profile: profile) { [weak self] result in
                guard let self, !self.isPaused else { return }
                switch result {
                case .alreadyFocused(let role):
                    Log.write("切焦点后已确认输入框已聚焦 (\(label), role=\(role))")
                case .focusedViaAttribute(let role, let matched, let visited):
                    Log.write("切焦点后已自动聚焦输入框 (\(label), role=\(role), method=AXFocused, candidates=\(matched), visited=\(visited))")
                case .focusedViaPress(let role, let matched, let visited):
                    Log.write("切焦点后已自动聚焦输入框 (\(label), role=\(role), method=AXPress, candidates=\(matched), visited=\(visited))")
                case .notFound(let sawWebArea, let visited):
                    Log.write("切焦点后未找到可聚焦输入框 (\(label), webArea=\(sawWebArea), visited=\(visited))")
                case .notAuthorized:
                    Log.write("切焦点后跳过自动聚焦输入框 (\(label), ax=false)")
                }
            }
        }
        pendingComposerFocusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: work)
    }

    private func executeTripleClickAction(profile: EffectiveAppProfile, resolved: ResolvedGestureKeystroke, context: String) {
        guard resolved == .deleteQueuedOrUndo else {
            hotkey.executeGestureKeystroke(resolved, context: "\(context)/\(profile.displayName)")
            showGestureToast("三击 · \(resolved.toastLabel) (\(profile.displayName))")
            return
        }

        guard let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            hotkey.executeGestureKeystroke(.undo, context: "\(context)回退/\(profile.displayName)")
            showGestureToast("三击 · 已撤销 ⌘Z")
            return
        }

        QueuedMessageCanceller.tryDeleteLatestQueuedMessage(pid: frontPID, profile: profile) { [weak self] result in
            guard let self, !self.isPaused else { return }
            switch result {
            case .deleted:
                self.showGestureToast("三击 · 已删排队消息")
            case .noneFound:
                self.hotkey.executeGestureKeystroke(.undo, context: "\(context)回退/\(profile.displayName)")
                self.showGestureToast("三击 · 已撤销 ⌘Z")
            case .notAuthorized:
                Log.write("辅助功能未授权 (ax=false)，无法执行三击撤回排队消息")
            }
        }
    }

    private func handleTripleClick() {
        guard tripleClickAction != .off else {
            Log.write("三击动作已关闭，忽略三击")
            return
        }

        let wasWaitingForStart = (pendingActivationWork != nil)
        let wasHoldingKey = (isSpeakingActive && !wasWaitingForStart) || isDrainingTail
        cancelPendingActivation()
        abortPreRollAndTailDrain(releaseHotkey: false)
        hotkey.cancelPendingReturn()

        if wasHoldingKey {
            // Immediately release Right Option, cancel auto-return, then run triple-click action cleanly
            isSpeakingActive = false
            let expectedPID = activeTargetPID
            activeTargetPID = nil
            speechStartedAtNs = nil
            speechBaselineText = nil
            hotkey.handleStopSpeaking(mode: hotkeyMode, autoReturn: .off, expectedFrontmostPID: expectedPID)

            let profile = effectiveAppProfile()
            guard let resolved = tripleClickAction.resolve(for: profile) else {
                notifyUI()
                return
            }
            hotkey.scheduleFollowUp(after: 0.06) { [weak self] in
                guard let self, !self.isPaused else { return }
                self.executeTripleClickAction(profile: profile, resolved: resolved, context: "停讲三击")
            }
            notifyUI()
            return
        }

        // Idle -> NEVER touch Right Option! Focus targetApp if pinned and execute immediately.
        isSpeakingActive = false
        activeTargetPID = nil
        speechStartedAtNs = nil
        speechBaselineText = nil
        resolveAndActivateTargetApp(resetSpeakingOnFail: false) { [weak self] _ in
            guard let self, !self.isPaused else { return }
            let profile = self.effectiveAppProfile()
            guard let resolved = self.tripleClickAction.resolve(for: profile) else { return }
            self.executeTripleClickAction(profile: profile, resolved: resolved, context: "三击")
        }
    }

    private func ensureAudioBridge() {
        do {
            try audioBridge.ensureRunning()
            audioBridgeError = nil
        } catch {
            audioBridgeError = error.localizedDescription
            Log.write("启动音频桥接失败：\(error.localizedDescription)")
        }
    }

    private func refreshDoubaoHealth() {
        let health = BlackHoleBridge.checkDoubaoAudioHealth()
        doubaoHealth = health
        switch health {
        case .staleCoreAudioConnection(let dPid, let cPid):
            if !loggedDoubaoStale {
                loggedDoubaoStale = true
                Log.write("⚠️ 检测到豆包输入法 (pid=\(dPid)) 启动早于 coreaudiod (pid=\(cPid))，BlackHole 2ch 收音可能无声 — 可在菜单栏一键重启豆包输入法")
            }
        case .healthy, .notRunning:
            if loggedDoubaoStale {
                loggedDoubaoStale = false
                Log.write("豆包输入法音频进程状态已恢复正常")
            }
        }
    }

    func restartDoubaoIme() {
        _ = BlackHoleBridge.restartDoubaoIme()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.refreshDoubaoHealth()
            self?.notifyUI()
        }
    }

    private func emitAudioHealthTelemetry() {
        let ringStats = audioBridge.consumeStats()
        let mtu = bluetooth.currentMTU
        decodeQueue.async { [weak self] in
            guard let self, let dec = self.decoder else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let elapsedNs = nowNs >= self.telemetryWindowStartNs ? (nowNs - self.telemetryWindowStartNs) : 10_000_000_000
            self.telemetryWindowStartNs = nowNs

            let frames = self.windowFrames
            let peakLin = self.windowPeakLinear
            let gainVal = self.decodeGain

            let decodedDelta = dec.decodedFrames - self.prevDecodedFrames
            let plcDelta = dec.concealedFrames - self.prevConcealedFrames
            let errDelta = dec.decodeErrors - self.prevDecodeErrors
            let resetDelta = dec.gapResets - self.prevGapResets

            self.windowFrames = 0
            self.windowPeakLinear = 0
            self.prevDecodedFrames = dec.decodedFrames
            self.prevConcealedFrames = dec.concealedFrames
            self.prevDecodeErrors = dec.decodeErrors
            self.prevGapResets = dec.gapResets

            let (fps, elapsedSec) = AudioTelemetryMath.realFps(frames: frames, elapsedNs: elapsedNs)
            let peakDB = peakLin > 1e-6 ? 20.0 * log10(Double(peakLin)) : -96.0
            let isDegraded = AudioTelemetryMath.isDegradedStream(mtu: mtu, fps: fps)
            let lowFpsNote = isDegraded ? " ⚠️降级(MTU/fps异常，重启Mic2电源可恢复200fps)" : ""
            Log.write(String(
                format: "音频健康(%.1fs): mtu=%u fps=%.1f decoded=%d plc=%d errors=%d resets=%d peakDB=%.1f gain=%.0fx pulled=%d underruns=%d(%dev) trimmed=%d bufferedMs=%.1f%@",
                elapsedSec, mtu, fps, decodedDelta, plcDelta, errDelta, resetDelta, peakDB, gainVal,
                ringStats.pulled, ringStats.underrunSamples, ringStats.underrunEvents,
                ringStats.trimmed, ringStats.bufferedMs, lowFpsNote
            ))

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lastTelemetryFps = fps
                self.isDegradedBluetoothLink = isDegraded
                self.notifyUI()
                if isDegraded && fps > 10.0 && fps < 175.0 && !self.isSpeakingActive && !self.isDrainingTail {
                    self.bluetooth.requestDegradedLinkRecovery(reason: String(format: "mtu=%u, fps=%.1f", mtu, fps))
                }
            }
        }
    }

    func start() {
        if appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "DjiMic real-time 48kHz Bluetooth audio streaming"
            )
        }
        lastAxTrusted = HotkeySender.isAccessibilityTrusted
        Log.write("DjiMic v1.0.0 启动 (hotkey=\(hotkeyMode.rawValue), button=\(triggerButton.rawValue), dbl=\(doubleClickAction.rawValue), tpl=\(tripleClickAction.rawValue), win=\(multiClickSpeed.rawValue)ms, preRoll=\(preRollEnabled ? "on/\(Self.preRollInjectDelayMs)ms" : "off"), gain=\(audioGain.shortLabel), target=\(targetApp.storageValue), ax=\(lastAxTrusted), bt=\(DjiBluetoothLink.isBluetoothAuthorized))")
        BlackHoleBridge.guardAgainstDjiAudioHijack(allowInputRestore: true)
        refreshDoubaoHealth()
        ensureAudioBridge()
        bluetooth.start()

        statsTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.decodeQueue.async {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let elapsedNs = nowNs >= self.frameRateWindowStartNs ? (nowNs - self.frameRateWindowStartNs) : 1_000_000_000
                self.frameRateWindowStartNs = nowNs
                let count = self.frameCounter
                self.frameCounter = 0
                if count == 0 {
                    self.smoothedPeakDB = -96.0
                    self.storeLivePeakDB(-96.0)
                }
                let (instantFps, _) = AudioTelemetryMath.realFps(frames: count, elapsedNs: elapsedNs)
                let roundedFps = count == 0 ? 0 : Int(instantFps.rounded())
                let peakSnap = self.smoothedPeakDB
                DispatchQueue.main.async {
                    self.statsTick += 1
                    self.framesLastSecond = roundedFps
                    self.latestPeakDB = peakSnap

                    let axNow = HotkeySender.isAccessibilityTrusted
                    if axNow != self.lastAxTrusted {
                        self.lastAxTrusted = axNow
                        Log.write("辅助功能权限状态变更：ax=\(axNow)")
                    }

                    BlackHoleBridge.guardAgainstDjiAudioHijack(allowInputRestore: !self.isPaused)

                    if case .live = self.bluetooth.state, !self.isPaused {
                        if !self.audioBridge.isRunning {
                            self.ensureAudioBridge()
                        } else if self.statsTick % 2 == 0 {
                            self.audioBridge.ensureUnmutedAndFullVolume()
                        }
                        self.liveTelemetryTicks += 1
                        if self.liveTelemetryTicks >= 10 {
                            self.liveTelemetryTicks = 0
                            self.emitAudioHealthTelemetry()
                        }
                    } else {
                        self.liveTelemetryTicks = 0
                    }

                    if self.statsTick % 10 == 0 {
                        self.refreshDoubaoHealth()
                    }
                    self.notifyUI()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        statsTimer = timer
    }

    func shutdown() {
        Log.write("DjiMic 退出清理")
        meterTimer?.invalidate()
        meterTimer = nil
        statsTimer?.invalidate()
        statsTimer = nil
        toastClearWork?.cancel()
        toastClearWork = nil
        invalidateGestureFlushTimer()
        cancelPendingActivation()
        abortPreRollAndTailDrain(releaseHotkey: false)
        hotkey.releaseAllSafety()
        bluetooth.stop()
        audioBridge.stop()
        if let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivity = nil
        }
    }

    func togglePause() {
        isPaused.toggle()
        let pausedNow = isPaused
        invalidateGestureFlushTimer()
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.decodePaused = pausedNow
            if !pausedNow {
                self.gestureEngine.reset()
                self.prevEdgeNC = nil
                self.prevEdgeRec = nil
                self.prevEdgeLink = nil
                self.lastEdgeLoggedAtMs = nil
                self.pendingFirstClickEdgeSample = nil
                self.resetTelemetryWindowOnDecodeQueue()
            } else {
                self.gestureEngine.cancelPending()
                self.pendingFirstClickEdgeSample = nil
                self.smoothedPeakDB = -96.0
                self.storeLivePeakDB(-96.0)
            }
        }
        if pausedNow {
            cancelPendingActivation()
            abortPreRollAndTailDrain(releaseHotkey: false)
            hotkey.releaseAllSafety()
            isSpeakingActive = false
            activeTargetPID = nil
            speechStartedAtNs = nil
            speechBaselineText = nil
            latestPeakDB = -96.0
            audioBridge.clearBuffer()
            Log.write("已暂停监听")
        } else {
            ensureAudioBridge()
            Log.write("已恢复监听")
        }
        notifyUI()
    }

    func testTriggerAfterDelay() {
        Log.write("用户请求 3 秒后测试发送当前快捷键：\(hotkeyMode.rawValue) (target=\(targetApp.label))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, !self.isPaused else { return }
            self.resolveAndActivateTargetApp(resetSpeakingOnFail: false) { [weak self] _ in
                guard let self else { return }
                if self.hotkeyMode == .rightOptionHold {
                    // Hold 350ms (>150ms DoubaoIme threshold) then release cleanly for a complete test
                    self.hotkey.handleStartSpeaking(mode: .rightOptionHold)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        self?.hotkey.handleStopSpeaking(mode: .rightOptionHold, autoReturn: .off)
                    }
                } else {
                    self.hotkey.handleToggleSpeaking(mode: self.hotkeyMode)
                }
            }
        }
    }

    private func notifyUI() {
        DispatchQueue.main.async { [weak self] in
            self?.onUIUpdate?()
        }
    }
}
