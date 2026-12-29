import AudioToolbox
import CoreAudio
import Darwin
import DjiMicCore
import Foundation

/// Health check result comparing running DoubaoIme process age against coreaudiod.
/// If coreaudiod restarted more recently than DoubaoIme, DoubaoIme's cached CoreAudio HAL Mach port
/// for BlackHole 2ch becomes invalid (`MACH_SEND_INVALID_DEST`) until DoubaoIme restarts.
enum DoubaoAudioHealth: Equatable {
    case notRunning
    case healthy(doubaoPID: pid_t, coreaudiodPID: pid_t)
    case staleCoreAudioConnection(doubaoPID: pid_t, coreaudiodPID: pid_t)
}

/// CoreAudio HALOutput AudioUnit strictly pinned to BlackHole 2ch (never routes to physical speakers).
final class BlackHoleBridge {
    let targetName: String
    private let preRoll = PreRollAudioBuffer()
    private let ring = AudioRingBuffer()
    private var audioUnit: AudioComponentInstance?
    private var currentDeviceID: AudioDeviceID?
    private(set) var deviceName: String?
    private var runningFlag = false

    private static var preferredOutputID: AudioDeviceID?
    private static var preferredSystemOutputID: AudioDeviceID?

    init(targetName: String = "BlackHole 2ch") {
        self.targetName = targetName
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        guard runningFlag, let au = audioUnit else { return false }
        var isRun: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let err = AudioUnitGetProperty(au, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &isRun, &size)
        return err == noErr && isRun != 0 && isPinnedToTarget()
    }

    @discardableResult
    func pushSamples(_ pcm: [Float]) -> Float {
        preRoll.append(pcm)
        return ring.push(pcm)
    }

    func currentWrittenSample() -> Int64 {
        preRoll.currentWrittenSample()
    }

    func beginPreRollWarmup(sessionID: UInt64) {
        ring.beginPreRollWarmup(sessionID: sessionID)
    }

    func setPreRollWarmupMute(_ muted: Bool) {
        ring.setPreRollWarmupMute(muted)
    }

    /// Must be invoked on `decodeQueue` (same serial queue as `pushSamples`) so the pre-roll slice
    /// concatenates seamlessly with subsequent live LC3 frames (zero gap, zero double-echo).
    /// Returns `nil` if `expectedSessionID` was already aborted/superseded on `main`.
    func beginPreRollReplay(fromSample startSample: Int64, expectedSessionID: UInt64) -> PreRollSlice? {
        let slice = preRoll.snapshotSlice(fromSample: startSample)
        guard ring.beginPreRollReplay(
            samples: slice.samples,
            startingAtWrittenSample: slice.actualStartSample,
            expectedSessionID: expectedSessionID
        ) != nil else {
            return nil
        }
        return slice
    }

    func playedThroughWrittenSample() -> Int64? {
        ring.playedThroughWrittenSample()
    }

    func exitSpeakingMode() {
        ring.exitSpeakingMode()
    }

    func clearBuffer() {
        preRoll.clear()
        ring.clear()
    }

    func consumeStats() -> AudioRingStats {
        ring.consumeStats()
    }

    func ensureRunning() throws {
        if isRunning {
            if let devID = currentDeviceID {
                ensureSampleRate48k(devID: devID)
            }
            ensureUnmutedAndFullVolume()
            return
        }
        try rebuildAndStart()
    }

    func stop() {
        runningFlag = false
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        currentDeviceID = nil
        preRoll.clear()
        ring.clear()
    }

    private func isPinnedToTarget() -> Bool {
        guard let au = audioUnit else { return false }
        var actualID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actualID, &size)
        guard err == noErr, let name = Self.deviceName(for: actualID) else { return false }
        return name.localizedCaseInsensitiveContains(targetName)
    }

    private func ensureSampleRate48k(devID: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(devID, &addr) else { return }
        var currentSR: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &currentSR) == noErr else { return }
        guard abs(currentSR - 48_000.0) > 1.0 else { return }

        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(devID, &addr, &settable) == noErr, settable.boolValue else { return }
        var targetSR: Float64 = 48_000.0
        let st = AudioObjectSetPropertyData(devID, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &targetSR)
        Log.write("校正 \(targetName) 采样率：\(Int(currentSR))Hz → 48000Hz (status=\(st))")
    }

    /// Ensure BOTH Output and Input scopes of BlackHole 2ch (main + ch1/ch2) are unmuted at full 1.0 volume,
    /// avoiding redundant CoreAudio property notifications when already at target values.
    func ensureUnmutedAndFullVolume() {
        guard let devID = currentDeviceID,
              let name = Self.deviceName(for: devID),
              name.localizedCaseInsensitiveContains(targetName) else { return }

        let scopes: [AudioObjectPropertyScope] = [
            kAudioObjectPropertyScopeOutput,
            kAudioObjectPropertyScopeInput,
        ]
        let elements: [AudioObjectPropertyElement] = [
            kAudioObjectPropertyElementMain,
            1,
            2,
        ]

        for scope in scopes {
            for element in elements {
                var mAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: scope,
                    mElement: element
                )
                if AudioObjectHasProperty(devID, &mAddr) {
                    var curMute: UInt32 = 0
                    var mSize = UInt32(MemoryLayout<UInt32>.size)
                    var settable: DarwinBoolean = false
                    if AudioObjectGetPropertyData(devID, &mAddr, 0, nil, &mSize, &curMute) == noErr,
                       curMute != 0,
                       AudioObjectIsPropertySettable(devID, &mAddr, &settable) == noErr,
                       settable.boolValue {
                        var mute: UInt32 = 0
                        let st = AudioObjectSetPropertyData(devID, &mAddr, 0, nil, mSize, &mute)
                        let scopeTag = (scope == kAudioObjectPropertyScopeInput) ? "IN" : "OUT"
                        Log.write("已自动取消 \(name) 静音 (\(scopeTag) el=\(element), status=\(st))")
                    }
                }

                var vAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyVolumeScalar,
                    mScope: scope,
                    mElement: element
                )
                if AudioObjectHasProperty(devID, &vAddr) {
                    var curVol: Float32 = 1.0
                    var vSize = UInt32(MemoryLayout<Float32>.size)
                    var settable: DarwinBoolean = false
                    if AudioObjectGetPropertyData(devID, &vAddr, 0, nil, &vSize, &curVol) == noErr,
                       curVol < 0.999,
                       AudioObjectIsPropertySettable(devID, &vAddr, &settable) == noErr,
                       settable.boolValue {
                        var vol: Float32 = 1.0
                        let st = AudioObjectSetPropertyData(devID, &vAddr, 0, nil, vSize, &vol)
                        let scopeTag = (scope == kAudioObjectPropertyScopeInput) ? "IN" : "OUT"
                        Log.write(String(format: "已恢复 %@ 满音量 (%@ el=%u: %.2f → 1.00, status=%d)", name, scopeTag, element, curVol, st))
                    }
                }
            }
        }
    }

    private func rebuildAndStart() throws {
        stop()

        guard let found = Self.findDevice(named: targetName, scope: kAudioObjectPropertyScopeOutput) else {
            throw NSError(domain: "DjiMic.BlackHoleBridge", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "未找到虚拟声卡 \(targetName)，请先安装 BlackHole 2ch"])
        }

        ensureSampleRate48k(devID: found.id)

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "DjiMic.BlackHoleBridge", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "系统未找到 HALOutput 组件"])
        }

        var auOpt: AudioComponentInstance?
        var err = AudioComponentInstanceNew(comp, &auOpt)
        guard err == noErr, let au = auOpt else {
            throw NSError(domain: "DjiMic.BlackHoleBridge", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "创建 HALOutput 失败 (\(err))"])
        }

        func fail(_ step: String, _ status: OSStatus) -> NSError {
            AudioComponentInstanceDispose(au)
            return NSError(domain: "DjiMic.BlackHoleBridge", code: Int(status),
                           userInfo: [NSLocalizedDescriptionKey: "\(step) 失败 (OSStatus \(status))"])
        }

        var enableOut: UInt32 = 1
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                   &enableOut, UInt32(MemoryLayout<UInt32>.size))
        guard err == noErr else { throw fail("EnableIO(out)", err) }

        var enableIn: UInt32 = 0
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                   &enableIn, UInt32(MemoryLayout<UInt32>.size))
        guard err == noErr else { throw fail("EnableIO(in)", err) }

        var devID = found.id
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { throw fail("SetCurrentDevice", err) }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        err = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                   &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard err == noErr else { throw fail("SetStreamFormat", err) }

        let refcon = Unmanaged.passUnretained(ring).toOpaque()
        var cb = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                guard let ioData else { return noErr }
                let abl = UnsafeMutableAudioBufferListPointer(ioData)
                guard !abl.isEmpty,
                      let firstData = abl[0].mData?.assumingMemoryBound(to: Float.self) else {
                    return noErr
                }
                let frameCount = Int(inNumberFrames)
                let rb = Unmanaged<AudioRingBuffer>.fromOpaque(inRefCon).takeUnretainedValue()
                rb.pop(into: firstData, frameCount: frameCount)
                for ch in 1..<abl.count {
                    if let chData = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                        memcpy(chData, firstData, frameCount * MemoryLayout<Float>.size)
                    }
                }
                return noErr
            },
            inputProcRefCon: refcon
        )
        err = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard err == noErr else { throw fail("SetRenderCallback", err) }

        err = AudioUnitInitialize(au)
        guard err == noErr else { throw fail("Initialize", err) }

        err = AudioOutputUnitStart(au)
        guard err == noErr else {
            AudioUnitUninitialize(au)
            throw fail("Start", err)
        }

        audioUnit = au
        currentDeviceID = devID
        deviceName = found.name
        runningFlag = true
        ensureUnmutedAndFullVolume()
        Log.write("HAL 音频桥接已启动 → \(found.name) (id=\(devID), 48kHz Float32 2ch)")
    }

    // MARK: - CoreAudio System Device Helpers

    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    static func deviceName(for id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return status == noErr ? (name as String) : nil
    }

    static func channelCount(for id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func findDevice(named target: String, scope: AudioObjectPropertyScope) -> (id: AudioDeviceID, name: String)? {
        for id in allDeviceIDs() {
            guard let name = deviceName(for: id),
                  name.localizedCaseInsensitiveContains(target),
                  channelCount(for: id, scope: scope) > 0 else { continue }
            return (id, name)
        }
        return nil
    }

    /// Returns true once macOS CoreAudio exposes a DJI HFP audio endpoint, which indicates DJI Mic 2 has
    /// already established the Classic BT HFP SLC / RFCOMM L2CAP MUX (preventing the host-initiated MTU=666 race).
    static func hasDjiCoreAudioDevice() -> Bool {
        for id in allDeviceIDs() {
            guard let name = deviceName(for: id) else { continue }
            let lower = name.lowercased()
            if lower.contains("dji-mic") || lower.contains("dji mic") {
                return true
            }
        }
        return false
    }

    static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != 0 else {
            return nil
        }
        return devID
    }

    static func defaultDeviceName(isInput: Bool) -> String {
        defaultDeviceName(selector: isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
    }

    static func defaultDeviceName(selector: AudioObjectPropertySelector) -> String {
        guard let devID = defaultDeviceID(selector: selector) else { return "未知" }
        return deviceName(for: devID) ?? "未知"
    }

    @discardableResult
    static func setDefaultInput(named target: String) -> Bool {
        guard let found = findDevice(named: target, scope: kAudioObjectPropertyScopeInput) else { return false }
        var devID = found.id
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let st = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                            UInt32(MemoryLayout<AudioDeviceID>.size), &devID)
        Log.write("切换系统默认输入 → \(found.name) (status=\(st))")
        return st == noErr
    }

    private static func pickSafeOutput(preferring preferredID: AudioDeviceID?) -> (id: AudioDeviceID, name: String)? {
        let candidates = allDeviceIDs().compactMap { id -> (AudioDeviceID, String)? in
            guard let name = deviceName(for: id),
                  channelCount(for: id, scope: kAudioObjectPropertyScopeOutput) > 0 else { return nil }
            let lower = name.lowercased()
            if lower.contains("dji") || lower.contains("blackhole") { return nil }
            return (id, name)
        }
        if let pref = preferredID, let matched = candidates.first(where: { $0.0 == pref }) {
            return matched
        }
        return candidates.first(where: { $0.1.contains("扬声器") || $0.1.lowercased().contains("speaker") })
            ?? candidates.first
    }

    private static func setDefaultDevice(selector: AudioObjectPropertySelector, id: AudioDeviceID) -> OSStatus {
        var devID = id
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &devID)
    }

    /// Manually restore both default output and system alert output off DJI HFP.
    @discardableResult
    static func restoreNonDjiDefaultOutput() -> String? {
        guard let target = pickSafeOutput(preferring: preferredOutputID) else { return nil }
        let stOut = setDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice, id: target.id)
        let stSys = setDefaultDevice(selector: kAudioHardwarePropertyDefaultSystemOutputDevice, id: target.id)
        Log.write("恢复系统默认输出与提示音输出 → \(target.name) (dOut=\(stOut), sOut=\(stSys))")
        return stOut == noErr ? target.name : nil
    }

    static func guardAgainstDjiOutputHijack() {
        guardAgainstDjiAudioHijack(allowInputRestore: true)
    }

    /// Guard default output, system alert output, and (optionally) default input against DJI HFP hijack,
    /// restoring only the hijacked route(s) while preserving the user's preferred non-DJI devices.
    static func guardAgainstDjiAudioHijack(allowInputRestore: Bool) {
        if let outID = defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice),
           let outName = deviceName(for: outID) {
            let lower = outName.lowercased()
            if lower.contains("dji") {
                if let target = pickSafeOutput(preferring: preferredOutputID) {
                    let st = setDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice, id: target.id)
                    Log.write("拦截 DJI HFP 抢占默认输出 → 恢复为 \(target.name) (status=\(st))")
                }
            } else if !lower.contains("blackhole") {
                preferredOutputID = outID
            }
        }

        if let sysID = defaultDeviceID(selector: kAudioHardwarePropertyDefaultSystemOutputDevice),
           let sysName = deviceName(for: sysID) {
            let lower = sysName.lowercased()
            if lower.contains("dji") {
                if let target = pickSafeOutput(preferring: preferredSystemOutputID ?? preferredOutputID) {
                    let st = setDefaultDevice(selector: kAudioHardwarePropertyDefaultSystemOutputDevice, id: target.id)
                    Log.write("拦截 DJI HFP 抢占提示音输出 → 恢复为 \(target.name) (status=\(st))")
                }
            } else if !lower.contains("blackhole") {
                preferredSystemOutputID = sysID
            }
        }

        if allowInputRestore,
           let inID = defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice),
           let inName = deviceName(for: inID),
           inName.lowercased().contains("dji") {
            _ = setDefaultInput(named: "BlackHole 2ch")
        }
    }

    // MARK: - DoubaoIme vs coreaudiod Stale-Mach-Port Detection (Read-Only)

    private static func listProcessStartTimes(matching names: Set<String>) -> [String: (pid: pid_t, startSec: Double)] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        let stride = MemoryLayout<kinfo_proc>.stride
        let count = size / stride + 16
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        var actualSize = count * stride
        guard sysctl(&mib, 3, &procs, &actualSize, nil, 0) == 0 else { return [:] }
        let actualCount = actualSize / stride

        var found: [String: (pid: pid_t, startSec: Double)] = [:]
        for idx in 0..<actualCount {
            var p = procs[idx].kp_proc
            let comm = withUnsafeBytes(of: &p.p_comm) { raw -> String in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                return String(cString: ptr)
            }
            guard names.contains(comm) else { continue }
            let tv = p.p_starttime
            let startSec = Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0
            if let existing = found[comm] {
                if startSec > existing.startSec {
                    found[comm] = (p.p_pid, startSec)
                }
            } else {
                found[comm] = (p.p_pid, startSec)
            }
        }
        return found
    }

    static func checkDoubaoAudioHealth() -> DoubaoAudioHealth {
        let info = listProcessStartTimes(matching: ["DoubaoIme", "coreaudiod"])
        guard let doubao = info["DoubaoIme"] else { return .notRunning }
        guard let coreaudio = info["coreaudiod"] else {
            return .healthy(doubaoPID: doubao.pid, coreaudiodPID: 0)
        }
        if doubao.startSec + 1.0 < coreaudio.startSec {
            return .staleCoreAudioConnection(doubaoPID: doubao.pid, coreaudiodPID: coreaudio.pid)
        }
        return .healthy(doubaoPID: doubao.pid, coreaudiodPID: coreaudio.pid)
    }

    /// User-initiated 1-click restart of DoubaoIme (InputMethodKit auto-relaunches it cleanly
    /// so it obtains fresh coreaudiod HAL Mach ports).
    @discardableResult
    static func restartDoubaoIme() -> Bool {
        let info = listProcessStartTimes(matching: ["DoubaoIme"])
        guard let doubao = info["DoubaoIme"] else {
            Log.write("未检测到运行中的 DoubaoIme 进程，无需重启")
            return false
        }
        let rc = Darwin.kill(doubao.pid, SIGTERM)
        Log.write("用户触发重启 DoubaoIme (pid=\(doubao.pid), kill_rc=\(rc)) — 系统将自动重新拉起输入法")
        return rc == 0
    }
}
