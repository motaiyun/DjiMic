import Foundation

/// Parsed 22-byte telemetry/status frame interleaved inside the DJI SPP audio stream.
public struct DjiStatusReport: Equatable, Sendable {
    public let raw: [UInt8]

    /// Byte 11 bit 7 (0x80): DJI Mic 2 intelligent noise cancellation toggle (0x09 OFF <-> 0x89 ON).
    public var noiseCancelEnabled: Bool {
        guard raw.count >= 13 else { return false }
        return (raw[11] & 0x80) != 0
    }

    /// Byte 10 bit 5 (0x20): DJI Mic 2 internal recording toggle (0x0A OFF <-> 0x2A ON).
    public var recordingEnabled: Bool {
        guard raw.count >= 13 else { return false }
        return (raw[10] & 0x20) != 0
    }

    /// Byte 12: DJI Mic Mini pairing/link button momentary pulse (0 -> 1 -> 0).
    public var linkButtonPressed: Bool {
        guard raw.count >= 13 else { return false }
        return raw[12] == 1
    }

    public init(raw: [UInt8]) {
        self.raw = raw
    }

    public var hexString: String {
        raw.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

/// Incremental SPP demultiplexer for DJI Mic 2 (RFCOMM 10) and DJI Mic Mini (RFCOMM 12).
/// Outer packet: 0xAA + 2B BE word (hi 6 bits = frame count 0..8, lo 10 bits = extra control len)
///               + 125 * frames + extra + 0xA5.
/// Each 125-byte frame:
///   [6]  = 0x55, [10] = 0x10 -> [11] carries interleaved 22-byte status stream
///   [12] = rolling frame sequence number (UInt8)
///   [13..<124] = 111-byte 48kHz / 5ms LC3 frame
public struct DjiSppParser: Sendable {
    public private(set) var parsedPackets: Int = 0
    public private(set) var parsedFrames: Int = 0
    public private(set) var validStatuses: Int = 0
    public private(set) var crcFailures: Int = 0
    public private(set) var serialNumber: String?

    private var buffer: [UInt8] = []
    private var statusBuf: [UInt8] = []

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        statusBuf.removeAll(keepingCapacity: true)
    }

    /// CRC-8 used by DJI Mic 2 / Mic Mini status packets (init 0x77, reflected poly 0x8C).
    public static func crc8(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        var crc: UInt8 = 0x77
        for b in bytes {
            crc ^= b
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8c : (crc >> 1)
            }
        }
        return crc
    }

    public mutating func ingest(
        _ data: Data,
        onAudioFrame: (_ sequence: UInt8, _ payload: ArraySlice<UInt8>) -> Void = { _, _ in },
        onStatus: (_ status: DjiStatusReport) -> Void = { _ in },
        onExtraPacket: (_ extra: ArraySlice<UInt8>) -> Void = { _ in }
    ) {
        buffer.append(contentsOf: data)
        var cursor = 0
        defer {
            if cursor > 0 {
                buffer.removeFirst(cursor)
            }
            // Prevent unbounded growth on corrupt streams
            if buffer.count > 16_384 {
                buffer.removeFirst(buffer.count - 4_096)
            }
        }

        while cursor < buffer.count {
            guard buffer[cursor] == 0xaa else {
                cursor += 1
                continue
            }
            guard buffer.count - cursor >= 3 else { return }

            let word = (Int(buffer[cursor + 1]) << 8) | Int(buffer[cursor + 2])
            let frameCount = word >> 10
            let extraLen = word & 0x3ff
            guard frameCount <= 8 else {
                cursor += 1
                continue
            }

            let terminator = cursor + 3 + 125 * frameCount + extraLen
            guard terminator < buffer.count else { return }
            guard buffer[terminator] == 0xa5 else {
                cursor += 1
                continue
            }

            parsedPackets += 1

            let extraStart = cursor + 3 + 125 * frameCount
            if extraLen > 0 {
                let extraSlice = buffer[extraStart..<terminator]
                onExtraPacket(extraSlice)

                // Optional serial number extraction from trailing DUML 29-byte heartbeat (55 1d 04 ...)
                if serialNumber == nil, extraLen == 29,
                   buffer[extraStart] == 0x55 && buffer[extraStart + 1] == 0x1d && buffer[extraStart + 10] == 0x32 {
                    let snBytes = buffer[(extraStart + 13)..<(extraStart + 27)]
                    if let sn = String(bytes: snBytes, encoding: .ascii),
                       sn.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                        serialNumber = sn
                    }
                }
            }

            for idx in 0..<frameCount {
                let base = cursor + 3 + 125 * idx
                parsedFrames += 1
                let seq = buffer[base + 12]
                onAudioFrame(seq, buffer[(base + 13)..<(base + 124)])

                if buffer[base + 6] == 0x55 && buffer[base + 10] == 0x10 {
                    feedStatusByte(buffer[base + 11], onStatus: onStatus)
                }
            }

            cursor = terminator + 1
        }
    }

    private mutating func feedStatusByte(_ byte: UInt8, onStatus: (DjiStatusReport) -> Void) {
        if statusBuf.isEmpty {
            guard byte == 0x55 else { return }
            statusBuf.append(byte)
            return
        }

        statusBuf.append(byte)

        if statusBuf.count == 2 {
            if (statusBuf[1] & 0x7f) != 22 {
                statusBuf.removeAll(keepingCapacity: true)
                if byte == 0x55 {
                    statusBuf.append(byte)
                }
            }
            return
        }

        guard statusBuf.count == 22 else { return }

        let packet = statusBuf
        statusBuf.removeAll(keepingCapacity: true)

        if packet[7] == 0x01 && packet[8] == 0x77 && Self.crc8(packet[10..<22]) == packet[9] {
            validStatuses += 1
            onStatus(DjiStatusReport(raw: packet))
        } else {
            crcFailures += 1
            // Resync cleanly if another 0x55 started inside the corrupted 22-byte window
            if let nextSync = packet.dropFirst().firstIndex(of: 0x55) {
                let tail = Array(packet[nextSync...])
                for b in tail {
                    feedStatusByte(b, onStatus: onStatus)
                }
            }
        }
    }
}
