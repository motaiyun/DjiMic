import CLibLC3
import Foundation

/// User-selectable microphone digital gain presets (applied after DC blocking, before soft-knee limiting).
public enum AudioGain: Float, CaseIterable, Codable, Sendable {
    case x1 = 1.0
    case x2 = 2.0
    case x4 = 4.0
    case x6 = 6.0

    public var shortLabel: String {
        switch self {
        case .x1: return "1x"
        case .x2: return "2x"
        case .x4: return "4x"
        case .x6: return "6x"
        }
    }

    public var label: String {
        switch self {
        case .x1: return "1x（0 dB · 原始电平）"
        case .x2: return "2x（+6 dB · 默认推荐）"
        case .x4: return "4x（+12 dB · 轻声增强）"
        case .x6: return "6x（+15.6 dB · 远讲高增益）"
        }
    }
}

/// First-order DC-blocking high-pass filter: y[n] = x[n] - x[n-1] + R * y[n-1].
/// At 48 kHz with R = 0.997, -3 dB cutoff is ~23 Hz: strips hardware DC offset completely
/// without attenuating human voice (80 Hz - 20 kHz).
public struct DcBlocker: Sendable {
    public let pole: Float
    private var prevIn: Float = 0
    private var prevOut: Float = 0

    public init(pole: Float = 0.997) {
        self.pole = pole
    }

    public mutating func reset() {
        prevIn = 0
        prevOut = 0
    }

    public mutating func process(_ x: Float) -> Float {
        guard x.isFinite else {
            reset()
            return 0
        }
        let y = (x - prevIn) + pole * prevOut
        prevIn = x
        prevOut = y.isFinite ? y : 0
        return prevOut
    }
}

/// Stateful 48 kHz / 5 ms (240 samples/frame) LC3 audio decoder for DJI Mic 2 / Mic Mini.
/// Uses bounded packet-loss concealment (PLC up to 16 missing frames / 80 ms),
/// a first-order DC-blocker HPF, and a C1-smooth soft-knee limiter to prevent clipping.
public final class Lc3AudioDecoder {
    public static let sampleRate: Int = Int(DJIMIC_LC3_SR_HZ)
    public static let samplesPerFrame: Int = Int(DJIMIC_LC3_SAMPLES)
    public static let expectedPayloadBytes: Int = Int(DJIMIC_LC3_FRAME_LEN)
    /// Maximum consecutive dropped frames concealed via liblc3 native PLC (16 * 5ms = 80ms),
    /// comfortably covering DJI Mic 2's occasional 6-frame bursts without wiping MDCT state.
    public static let maxPlcFrames: Int = 16

    private let state: OpaquePointer
    private var previousSeq: UInt8?
    private var scratch = [Float](repeating: 0, count: Int(DJIMIC_LC3_SAMPLES))
    private var dcBlocker = DcBlocker(pole: 0.997)

    public private(set) var decodedFrames: Int = 0
    public private(set) var concealedFrames: Int = 0
    public private(set) var decodeErrors: Int = 0
    public private(set) var gapResets: Int = 0

    public init?() {
        guard let s = dji_lc3_create() else { return nil }
        self.state = s
    }

    deinit {
        dji_lc3_destroy(state)
    }

    public func reset() {
        previousSeq = nil
        dcBlocker.reset()
        dji_lc3_reset(state)
    }

    /// C1-continuous soft-knee limiter keeping output strictly inside (-1.0, 1.0).
    public static func applySoftKneeLimit(_ boosted: Float) -> Float {
        guard boosted.isFinite else { return 0 }
        let mag = abs(boosted)
        if mag <= 0.75 {
            return boosted
        }
        let excess = mag - 0.75
        let limited = 1.0 - 0.25 / (1.0 + 4.0 * excess)
        return boosted < 0 ? -limited : limited
    }

    /// Decodes one 111-byte LC3 frame and appends 240 Float32 PCM samples (or more with PLC) into `output`.
    public func decode(sequence: UInt8, payload: ArraySlice<UInt8>, gain: Float = AudioGain.x2.rawValue, into output: inout [Float]) {
        guard payload.count == Self.expectedPayloadBytes else { return }

        if let prev = previousSeq {
            let stride = Int(sequence &- prev)
            if stride == 0 {
                return
            }
            let missing = stride - 1
            if missing > Self.maxPlcFrames {
                // Large discontinuity (>80ms, e.g. after HFP pause): reset codec state cleanly
                dji_lc3_reset(state)
                dcBlocker.reset()
                gapResets += 1
            } else if missing > 0 {
                for _ in 0..<missing {
                    decodeRaw(nil, count: 0, gain: gain, into: &output)
                }
            }
        }
        previousSeq = sequence

        payload.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
            decodeRaw(ptr, count: Int32(payload.count), gain: gain, into: &output)
        }
    }

    private func decodeRaw(_ bytes: UnsafePointer<UInt8>?, count: Int32, gain: Float, into output: inout [Float]) {
        let rc = dji_lc3_decode_float(state, bytes, count, &scratch)
        if rc == 0 {
            decodedFrames += 1
        } else if rc == 1 {
            concealedFrames += 1
        } else {
            decodeErrors += 1
        }

        output.reserveCapacity(output.count + scratch.count)
        for sample in scratch {
            guard rc >= 0, sample.isFinite else {
                output.append(0)
                continue
            }
            let dcRemoved = dcBlocker.process(sample)
            let boosted = dcRemoved * gain
            output.append(Self.applySoftKneeLimit(boosted))
        }
    }
}
