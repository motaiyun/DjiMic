import AppKit
import CoreBluetooth
import DjiMicCore
import Foundation
import IOBluetooth
import os.lock

/// Manages Classic Bluetooth SPP connection to DJI Mic 2 (RFCOMM 10) or DJI Mic Mini (RFCOMM 12).
/// Strictly opens ONLY the official SDP Serial Port Profile (UUID 0x1101) read-only.
final class DjiBluetoothLink: NSObject, IOBluetoothRFCOMMChannelDelegate, CBCentralManagerDelegate {
    enum State: Equatable {
        case stopped
        case needsBluetoothPermission
        case waitingForDevice
        case connecting(name: String, channel: UInt8)
        case live(name: String, channel: UInt8)
        case retrying(name: String, reason: String)
    }

    var onStateChange: ((State) -> Void)?
    var onAudioFrame: ((UInt8, [UInt8]) -> Void)?
    var onStatus: ((DjiStatusReport) -> Void)?
    var onSerialNumber: ((String) -> Void)?
    var onBluetoothActivity: (() -> Void)?
    /// Optional predicate indicating DJI HFP SLC is up in CoreAudio so RFCOMM ch 10 multiplexes at MTU=667 (200fps).
    var isHfpReadyCheck: (() -> Bool)?

    private(set) var currentMTU: BluetoothRFCOMMMTU = 0

    private(set) var state: State = .stopped {
        didSet {
            if oldValue != state {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.onStateChange?(self.state)
                }
            }
        }
    }

    private let streamQueue = DispatchQueue(label: "com.laomo.djimic.spp", qos: .userInteractive)
    private var parser = DjiSppParser()
    private var permissionManager: CBCentralManager?
    private var connectNotification: IOBluetoothUserNotification?
    private var channel: IOBluetoothRFCOMMChannel?
    private var activeAddress: String?
    private var activeName: String = "DJI Mic"
    private var activeChannelID: UInt8 = 10
    private var isEnabled = false
    private var retryCount = 0
    private var retryWorkItem: DispatchWorkItem?
    private var healthTimer: Timer?
    private var lastPacketAt: Date?
    private var openedAt: Date?
    private var aclFirstSeenAt: Date?
    private var loggedWaitingForHfp = false
    private var degradedReopenAttempts = 0
    private var lastDegradedReopenAt: Date?
    private var loggedStallWarning = false
    private var lastLoggedBtAuth: Bool?

    private var genLock = os_unfair_lock()
    private var connectionGeneration: UInt64 = 0

    static var isBluetoothAuthorized: Bool {
        CBManager.authorization == .allowedAlways
    }

    static func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url)
            Log.write("已打开系统设置 → 隐私与安全性 → 蓝牙")
        }
    }

    static func matchesDjiDeviceName(_ name: String) -> Bool {
        let lower = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["dji-mic2", "dji mic 2", "djimic2", "dji mic mini", "djimicmini", "dji-mic"]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private func bumpGeneration() -> UInt64 {
        os_unfair_lock_lock(&genLock)
        connectionGeneration &+= 1
        let gen = connectionGeneration
        os_unfair_lock_unlock(&genLock)
        return gen
    }

    private func currentGeneration() -> UInt64 {
        os_unfair_lock_lock(&genLock)
        let gen = connectionGeneration
        os_unfair_lock_unlock(&genLock)
        return gen
    }

    func requestBluetoothPermission() {
        permissionManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let authNow = Self.isBluetoothAuthorized
        if lastLoggedBtAuth != authNow {
            lastLoggedBtAuth = authNow
            Log.write("蓝牙权限状态更新：bt=\(authNow), cbState=\(central.state.rawValue)")
        }
        if authNow && isEnabled {
            refreshConnection()
        }
    }

    func start() {
        isEnabled = true
        retryCount = 0
        lastLoggedBtAuth = Self.isBluetoothAuthorized
        if !Self.isBluetoothAuthorized {
            state = .needsBluetoothPermission
            requestBluetoothPermission()
        }

        if connectNotification == nil {
            connectNotification = IOBluetoothDevice.register(
                forConnectNotifications: self,
                selector: #selector(handleBluetoothConnect(_:device:))
            )
        }

        startHealthTimer()
        refreshConnection()
    }

    func stop() {
        isEnabled = false
        retryWorkItem?.cancel()
        retryWorkItem = nil
        healthTimer?.invalidate()
        healthTimer = nil
        connectNotification?.unregister()
        connectNotification = nil
        closeChannel()
        state = .stopped
    }

    func reconnectNow() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        retryCount = 0
        degradedReopenAttempts = 0
        aclFirstSeenAt = nil
        loggedWaitingForHfp = false
        closeChannel()
        if isEnabled {
            refreshConnection()
        }
    }

    /// Controlled, single RFCOMM reopen when the stream is wedged in degraded MTU=666 / ~130fps mode
    /// after HFP SLC has become ready. Capped at 1 attempt per device session so we never cause repeated
    /// 5s disconnect blips when DJI Mic 2 firmware requires a physical power cycle.
    func requestDegradedLinkRecovery(reason: String) {
        guard isEnabled, channel != nil else { return }
        if let hfpCheck = isHfpReadyCheck, !hfpCheck() {
            return
        }
        guard degradedReopenAttempts < 1 else { return }
        if let last = lastDegradedReopenAt, Date().timeIntervalSince(last) < 15.0 {
            return
        }
        degradedReopenAttempts += 1
        lastDegradedReopenAt = Date()
        Log.write("检测到 RFCOMM 降级状态（\(reason)），执行单次受控重开以尝试恢复 MTU=667 / 200fps")
        closeChannel()
        retryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.retryWorkItem = nil
            self?.refreshConnection()
        }
        retryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    @objc private func handleBluetoothConnect(_ token: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard let name = device.name, Self.matchesDjiDeviceName(name) else { return }
        // Secondary profile (e.g. HFP) connects can hijack macOS default audio; notify controller immediately.
        onBluetoothActivity?()

        if let ch = channel, ch.isOpen() {
            Log.write("收到重复蓝牙连接通知（SPP 通道 \(activeChannelID) 已在线，跳过重连）：\(name) (\(device.addressString ?? "-"))")
            return
        }

        Log.write("系统通知蓝牙已连接：\(name) (\(device.addressString ?? "-"))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshConnection()
        }
    }

    private func startHealthTimer() {
        healthTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    private func checkHealth() {
        guard isEnabled else { return }
        guard let ch = channel else {
            if retryWorkItem == nil {
                refreshConnection()
            }
            return
        }

        let now = Date()
        if let last = lastPacketAt {
            let isOpen = ch.isOpen()
            let devConnected = ch.getDevice()?.isConnected() ?? false
            if !isOpen || !devConnected {
                Log.write("检测到 SPP 底层连接已关闭 (isOpen=\(isOpen), connected=\(devConnected))，触发重连")
                scheduleRetry(reason: "底层链路已断开")
                return
            }

            let silent = now.timeIntervalSince(last)
            if silent > 3.5 && !loggedStallWarning {
                loggedStallWarning = true
                Log.write(String(format: "SPP 通道已静默 %.1fs（可能受 HFP 抢占，保持通道等待恢复）", silent))
                onBluetoothActivity?()
            }
            if silent > 10.0 {
                Log.write("SPP 通道超过 10.0 秒未收到新数据包，触发重连")
                scheduleRetry(reason: "数据流超时")
            }
        } else if let opened = openedAt, now.timeIntervalSince(opened) > 6.0 {
            Log.write("SPP 通道打开后 6.0 秒未收到首包，触发重连")
            scheduleRetry(reason: "握手超时")
        }
    }

    func refreshConnection() {
        guard isEnabled else { return }
        guard Self.isBluetoothAuthorized else {
            state = .needsBluetoothPermission
            return
        }
        guard channel == nil else { return }

        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            state = .waitingForDevice
            return
        }

        guard let device = paired.first(where: {
            $0.isConnected() && ($0.name.map(Self.matchesDjiDeviceName) ?? false)
        }) else {
            aclFirstSeenAt = nil
            loggedWaitingForHfp = false
            degradedReopenAttempts = 0
            state = .waitingForDevice
            return
        }

        let devName = device.name ?? "DJI Mic"
        let devAddr = device.addressString ?? ""

        // Prevent the host-initiated RFCOMM L2CAP MUX race (MTU=666 / 130fps permanent stall):
        // Wait up to 12s after ACL appears for DJI Mic 2 to bring up HFP SLC first so ch 10
        // multiplexes onto Mic 2's RFCOMM session (MTU=667 / flawless 200fps).
        if let hfpCheck = isHfpReadyCheck, !hfpCheck() {
            let now = Date()
            if aclFirstSeenAt == nil {
                aclFirstSeenAt = now
            }
            let waited = now.timeIntervalSince(aclFirstSeenAt ?? now)
            if waited < 12.0 {
                if !loggedWaitingForHfp {
                    loggedWaitingForHfp = true
                    Log.write("检测到 \(devName) ACL 已连上，等待 HFP SLC 就绪后再开 SPP（避免 MTU=666 降级）...")
                }
                state = .connecting(name: devName, channel: activeChannelID)
                return
            }
            Log.write("等待 HFP SLC 已达 12s，继续打开 \(devName) 官方 SPP 通道")
        }
        loggedWaitingForHfp = false

        // Strictly look up Standard Serial Port Profile (UUID 0x1101) from SDP records.
        // Never probe undocumented private RFCOMM channels.
        guard let port = discoverOfficialSppChannel(for: device) else {
            activeName = devName
            activeAddress = devAddr
            Log.write("设备 \(devName) 未发现标准 SPP (0x1101) 服务记录，退避等待重检")
            scheduleRetry(reason: "未找到 SPP 服务")
            return
        }

        retryWorkItem?.cancel()
        retryWorkItem = nil

        _ = bumpGeneration()
        activeName = devName
        activeAddress = devAddr
        activeChannelID = port
        lastPacketAt = nil
        openedAt = Date()
        loggedStallWarning = false
        streamQueue.sync {
            parser.reset()
        }

        state = .connecting(name: devName, channel: port)
        Log.write("正在打开 \(devName) (\(devAddr)) 官方 SPP RFCOMM 通道 \(port)...")

        var pending: IOBluetoothRFCOMMChannel?
        let ret = device.openRFCOMMChannelAsync(&pending, withChannelID: port, delegate: self)
        if ret != kIOReturnSuccess || pending == nil {
            Log.write(String(format: "openRFCOMMChannelAsync 失败: 0x%x", UInt32(bitPattern: ret)))
            scheduleRetry(reason: String(format: "打开失败 0x%x", UInt32(bitPattern: ret)))
            return
        }
        channel = pending
    }

    private func discoverOfficialSppChannel(for device: IOBluetoothDevice) -> UInt8? {
        guard let uuid = IOBluetoothSDPUUID(uuid16: UInt16(kBluetoothSDPUUID16ServiceClassSerialPort.rawValue)),
              let records = device.services as? [IOBluetoothSDPServiceRecord] else {
            return nil
        }
        for rec in records where rec.hasService(from: [uuid]) {
            var ch: BluetoothRFCOMMChannelID = 0
            if rec.getRFCOMMChannelID(&ch) == kIOReturnSuccess && ch > 0 {
                return ch
            }
        }
        return nil
    }

    private func closeChannel() {
        _ = bumpGeneration()
        if let ch = channel {
            _ = ch.setDelegate(nil)
            _ = ch.close()
        }
        channel = nil
        currentMTU = 0
        lastPacketAt = nil
        openedAt = nil
        loggedStallWarning = false
    }

    private func scheduleRetry(reason: String) {
        closeChannel()
        guard isEnabled else { return }
        retryCount += 1
        let delays: [TimeInterval] = [1.0, 2.0, 4.0, 8.0]
        let delay = delays[min(retryCount - 1, delays.count - 1)]
        state = .retrying(name: activeName, reason: reason)
        Log.write("将在 \(delay)s 后重试连接 \(activeName)（原因：\(reason)）")

        retryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.retryWorkItem = nil
            self?.refreshConnection()
        }
        retryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - IOBluetoothRFCOMMChannelDelegate

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        guard rfcommChannel === channel else { return }
        if error != kIOReturnSuccess {
            Log.write(String(format: "SPP 打开回调失败: 0x%x", UInt32(bitPattern: error)))
            scheduleRetry(reason: String(format: "通道错误 0x%x", UInt32(bitPattern: error)))
            return
        }
        retryCount = 0
        openedAt = Date()
        loggedStallWarning = false
        let mtu = rfcommChannel.getMTU()
        currentMTU = mtu
        if mtu >= 667 {
            degradedReopenAttempts = 0
        }
        Log.write("SPP 通道 \(activeChannelID) 已连通 (MTU=\(mtu))")
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        guard rfcommChannel === channel else { return }
        Log.write("SPP 通道已关闭")
        if isEnabled {
            scheduleRetry(reason: "连接已断开")
        }
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard rfcommChannel === channel, dataLength > 0 else { return }
        let copy = Data(bytes: dataPointer, count: dataLength)
        let devName = activeName
        let chID = activeChannelID
        let gen = currentGeneration()

        streamQueue.async { [weak self] in
            guard let self, self.currentGeneration() == gen else { return }
            var gotPacket = false
            let prevSN = self.parser.serialNumber

            self.parser.ingest(
                copy,
                onAudioFrame: { seq, slice in
                    guard self.currentGeneration() == gen else { return }
                    gotPacket = true
                    self.onAudioFrame?(seq, Array(slice))
                },
                onStatus: { status in
                    guard self.currentGeneration() == gen else { return }
                    gotPacket = true
                    self.onStatus?(status)
                },
                onExtraPacket: { _ in
                    gotPacket = true
                }
            )

            if let sn = self.parser.serialNumber, sn != prevSN {
                DispatchQueue.main.async {
                    guard self.isEnabled, self.currentGeneration() == gen else { return }
                    self.onSerialNumber?(sn)
                }
            }

            if gotPacket {
                DispatchQueue.main.async {
                    guard self.isEnabled,
                          self.currentGeneration() == gen,
                          self.channel === rfcommChannel else { return }
                    self.lastPacketAt = Date()
                    self.loggedStallWarning = false
                    if self.state != .live(name: devName, channel: chID) {
                        self.state = .live(name: devName, channel: chID)
                    }
                }
            }
        }
    }
}
