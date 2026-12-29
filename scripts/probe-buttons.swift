#!/usr/bin/env swift
import Foundation
import IOBluetooth

setbuf(stdout, nil)

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

func crc8(_ bytes: ArraySlice<UInt8>) -> UInt8 {
    var crc: UInt8 = 0x77
    for b in bytes {
        crc ^= b
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8c : (crc >> 1)
        }
    }
    return crc
}

final class FullButtonProbe: NSObject, IOBluetoothRFCOMMChannelDelegate {
    let t0 = DispatchTime.now()
    var buf = [UInt8]()
    var statusBuf = [UInt8]()
    var lastValidStatus: [UInt8]?
    var lastExtraByTag = [String: [UInt8]]()
    var extraCounts = [String: Int]()
    var frameCount = 0
    var statusCount = 0

    func ms() -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000)
    }

    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status err: IOReturn) {
        print(String(format: "[%05dms] OPEN_COMPLETE status=0x%x mtu=%d", ms(), UInt32(bitPattern: err), ch.getMTU()))
    }

    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        print(String(format: "[%05dms] CLOSED frames=%d statuses=%d extras=%@", ms(), frameCount, statusCount, "\(extraCounts)"))
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data ptr: UnsafeMutableRawPointer!, length len: Int) {
        buf.append(contentsOf: UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: len))
        var c = 0
        while c < buf.count {
            if buf[c] != 0xaa { c += 1; continue }
            if buf.count - c < 3 { break }
            let word = Int(buf[c + 1]) * 256 + Int(buf[c + 2])
            let frames = word >> 10
            let extra = word & 0x3ff
            if frames > 8 { c += 1; continue }
            let term = c + 3 + 125 * frames + extra
            if term >= buf.count { break }
            if buf[term] != 0xa5 { c += 1; continue }

            if extra > 0 {
                let ex = Array(buf[(c + 3 + 125 * frames)..<term])
                let tag = ex.count >= 4 ? String(format: "%02x_%02x_%02x_%02x_len%d", ex[0], ex[1], ex[2], ex[3], ex.count) : "len\(ex.count)"
                extraCounts[tag] = (extraCounts[tag] ?? 0) + 1
                var norm = ex
                if norm.count >= 10 {
                    // Mask rolling 2-byte sequence (6..7) and trailing 2-byte CRC16
                    norm[6] = 0; norm[7] = 0
                    norm[norm.count - 2] = 0; norm[norm.count - 1] = 0
                }
                if let prev = lastExtraByTag[tag] {
                    if prev != norm {
                        let diffs = (0..<min(prev.count, norm.count)).compactMap { idx in
                            prev[idx] != norm[idx] ? String(format: "b[%d]:%02x->%02x", idx, prev[idx], norm[idx]) : nil
                        }.joined(separator: ", ")
                        print(String(format: "[%05dms] EXTRA_CHG %@ #%d (%@)", ms(), tag, extraCounts[tag] ?? 0, diffs))
                        lastExtraByTag[tag] = norm
                    }
                } else {
                    lastExtraByTag[tag] = norm
                    print(String(format: "[%05dms] EXTRA_INIT %@: %@", ms(), tag, hex(ex)))
                }
            }

            for i in 0..<frames {
                let base = c + 3 + 125 * i
                frameCount += 1
                if buf[base + 6] == 0x55 && buf[base + 10] == 0x10 {
                    feedStatus(buf[base + 11])
                }
            }
            c = term + 1
        }
        buf.removeFirst(c)
    }

    func feedStatus(_ b: UInt8) {
        if statusBuf.isEmpty {
            guard b == 0x55 else { return }
            statusBuf.append(b)
            return
        }
        statusBuf.append(b)
        if statusBuf.count == 2 {
            if (statusBuf[1] & 0x7f) != 22 {
                statusBuf.removeAll(keepingCapacity: true)
                if b == 0x55 { statusBuf.append(b) }
            }
            return
        }
        guard statusBuf.count == 22 else { return }
        let s = statusBuf
        statusBuf.removeAll(keepingCapacity: true)
        if s[7] == 0x01 && s[8] == 0x77 && crc8(s[10..<22]) == s[9] {
            statusCount += 1
            if lastValidStatus != s {
                var diff = "INITIAL"
                if let prev = lastValidStatus {
                    diff = (0..<22).compactMap { idx in
                        prev[idx] != s[idx] ? String(format: "b[%d]:%02x->%02x", idx, prev[idx], s[idx]) : nil
                    }.joined(separator: ", ")
                }
                lastValidStatus = s
                let nc = (s[11] & 0x80) != 0 ? "ON" : "OFF"
                let rec = (s[10] & 0x20) != 0 ? "ON" : "OFF"
                print(String(format: "[%05dms] STATUS #%04d [NC=%@ REC=%@ LINK=%d] (%@)", ms(), statusCount, nc, rec, s[12], diff))
            }
        } else if let idx = s.dropFirst().firstIndex(of: 0x55) {
            for x in s[idx...] { feedStatus(x) }
        }
    }
}

let secs = CommandLine.arguments.count > 1 ? (Double(CommandLine.arguments[1]) ?? 35.0) : 35.0
guard let devs = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice],
      let dev = devs.first(where: { $0.isConnected() && ($0.name ?? "").lowercased().contains("dji") }) else {
    print("ERROR: 未找到已连接的 DJI 蓝牙设备")
    exit(1)
}
let uuid = IOBluetoothSDPUUID(uuid16: UInt16(kBluetoothSDPUUID16ServiceClassSerialPort.rawValue))!
var port: BluetoothRFCOMMChannelID = 10
if let recs = dev.services as? [IOBluetoothSDPServiceRecord],
   let spp = recs.first(where: { $0.hasService(from: [uuid]) }) {
    spp.getRFCOMMChannelID(&port)
}
print("Probing \(dev.name ?? "") RFCOMM=\(port) for \(Int(secs))s...")
let probe = FullButtonProbe()
var ch: IOBluetoothRFCOMMChannel?
guard dev.openRFCOMMChannelAsync(&ch, withChannelID: port, delegate: probe) == kIOReturnSuccess else {
    print("ERROR: openRFCOMMChannelAsync failed")
    exit(1)
}
RunLoop.current.run(until: Date().addingTimeInterval(secs))
print(String(format: "[%05dms] DONE frames=%d statuses=%d extras=%@", probe.ms(), probe.frameCount, probe.statusCount, "\(probe.extraCounts)"))
_ = ch?.setDelegate(nil)
_ = ch?.close()
