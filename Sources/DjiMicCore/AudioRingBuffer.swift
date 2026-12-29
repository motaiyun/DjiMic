import Foundation
import os.lock

/// Snapshot of real-time ring buffer health over the interval since the last `consumeStats()` call.
public struct AudioRingStats: Equatable, Sendable {
    public let pulled: Int
    public let underrunSamples: Int
    public let underrunEvents: Int
    public let trimmed: Int
    public let bufferedMs: Double

    public init(pulled: Int, underrunSamples: Int, underrunEvents: Int, trimmed: Int, bufferedMs: Double) {
        self.pulled = pulled
        self.underrunSamples = underrunSamples
        self.underrunEvents = underrunEvents
        self.trimmed = trimmed
        self.bufferedMs = bufferedMs
    }
}

/// Pure telemetry helpers for monotonic FPS calculation, degraded Bluetooth stream detection,
/// and sample-accurate pre-roll / tail-drain timeline math.
public enum AudioTelemetryMath {
    /// Compute true frames/sec using actual monotonic elapsed nanoseconds rather than assuming fixed timer ticks.
    public static func realFps(frames: Int, elapsedNs: UInt64) -> (fps: Double, elapsedSec: Double) {
        let elapsedSec = max(0.5, Double(elapsedNs) / 1_000_000_000.0)
        return (Double(frames) / elapsedSec, elapsedSec)
    }

    /// True when the RFCOMM stream is running in the degraded MTU=666 / ~120-135 fps burst state
    /// (excluding silent 0-10 fps HFP-paused states).
    public static func isDegradedStream(mtu: UInt16, fps: Double) -> Bool {
        if mtu > 0 && mtu < 667 {
            return true
        }
        return fps > 10.0 && fps < 175.0
    }

    /// Compute the pre-roll replay start sample (default `250ms` before the 1st click edge
    /// to absorb DJI Mic 2's 0–250ms status packet grid).
    public static func preClickAnchorSample(
        clickEdgeSample: Int64,
        sampleRateHz: Int = 48_000,
        preClickMs: Int = 250
    ) -> Int64 {
        let offset = Int64(max(0, preClickMs)) * Int64(max(1, sampleRateHz)) / 1_000
        return max(0, clickEdgeSample - offset)
    }

    /// Compute the tail-drain target written sample (default `+250ms` after the physical stop click
    /// to preserve the speaker's final syllable cleanly).
    public static func stopTargetSample(
        stopEdgeSample: Int64,
        sampleRateHz: Int = 48_000,
        tailCushionMs: Int = 250
    ) -> Int64 {
        let offset = Int64(max(0, tailCushionMs)) * Int64(max(1, sampleRateHz)) / 1_000
        return max(0, stopEdgeSample) + offset
    }

    /// Remaining samples that HAL still needs to play out before `targetSample` has been delivered.
    public static func remainingDrainSamples(playedThrough: Int64?, targetSample: Int64) -> Int64 {
        guard let playedThrough else { return 0 }
        return max(0, targetSample - playedThrough)
    }
}

/// Contiguous pre-roll PCM slice extracted from `PreRollAudioBuffer` with exact written-sample bounds.
public struct PreRollSlice: Equatable, Sendable {
    public let samples: [Float]
    public let actualStartSample: Int64
    public let endSample: Int64

    public init(samples: [Float], actualStartSample: Int64, endSample: Int64) {
        self.samples = samples
        self.actualStartSample = actualStartSample
        self.endSample = endSample
    }
}

/// Thread-safe rolling pre-roll audio buffer storing the last `3.5s` (168,000 samples @ 48kHz, ~672 KB)
/// of decoded mono Float32 PCM alongside a monotonically increasing `totalWrittenSamples` sample clock.
public final class PreRollAudioBuffer {
    private var lock = os_unfair_lock()
    private var storage: [Float]
    private let capacity: Int
    private let defaultMaxSliceSamples: Int
    private let defaultFadeInSamples: Int

    private var writeIndex = 0
    private var count = 0
    private var totalWritten: Int64 = 0

    public init(
        capacity: Int = 168_000,
        maxSliceSamples: Int = 144_000,
        fadeInSamples: Int = 240
    ) {
        let safeCap = max(256, capacity)
        self.capacity = safeCap
        self.defaultMaxSliceSamples = min(max(1, maxSliceSamples), safeCap)
        self.defaultFadeInSamples = max(0, fadeInSamples)
        self.storage = [Float](repeating: 0, count: safeCap)
    }

    public var totalWrittenSamples: Int64 {
        os_unfair_lock_lock(&lock)
        let v = totalWritten
        os_unfair_lock_unlock(&lock)
        return v
    }

    public func currentWrittenSample() -> Int64 {
        totalWrittenSamples
    }

    /// Clear buffered history while keeping `totalWrittenSamples` strictly monotonic
    /// so stale pre-disconnect sample anchors can never alias new audio.
    public func clear() {
        os_unfair_lock_lock(&lock)
        writeIndex = 0
        count = 0
        os_unfair_lock_unlock(&lock)
    }

    @discardableResult
    public func append(_ samples: [Float]) -> Int64 {
        guard !samples.isEmpty else { return totalWrittenSamples }
        os_unfair_lock_lock(&lock)
        for raw in samples {
            let clamped = raw.isFinite ? max(-1.0, min(1.0, raw)) : 0
            storage[writeIndex] = clamped
            writeIndex = (writeIndex + 1) % capacity
            if count < capacity {
                count += 1
            }
        }
        totalWritten += Int64(samples.count)
        let after = totalWritten
        os_unfair_lock_unlock(&lock)
        return after
    }

    /// Snapshot the exact contiguous PCM range `[max(oldestAvailable, startSample) ..< totalWrittenSamples]`
    /// (capped to `maxSamples`, default `3.0s`), applying a short linear fade-in (`5ms` = 240 samples)
    /// so replay into `BlackHole 2ch` never pops or clicks.
    public func snapshotSlice(
        fromSample startSample: Int64,
        maxSamples: Int? = nil,
        fadeInSamples: Int? = nil
    ) -> PreRollSlice {
        os_unfair_lock_lock(&lock)
        let end = totalWritten
        let oldest = totalWritten - Int64(count)
        let cap = min(max(1, maxSamples ?? defaultMaxSliceSamples), capacity)
        let effectiveStart = max(oldest, max(startSample, end - Int64(cap)))

        guard effectiveStart < end else {
            os_unfair_lock_unlock(&lock)
            return PreRollSlice(samples: [], actualStartSample: end, endSample: end)
        }

        let sliceLen = Int(end - effectiveStart)
        var out = [Float](repeating: 0, count: sliceLen)
        let startIdx = ((writeIndex - sliceLen) % capacity + capacity) % capacity
        let firstPart = min(sliceLen, capacity - startIdx)
        for i in 0..<firstPart {
            out[i] = storage[startIdx + i]
        }
        let secondPart = sliceLen - firstPart
        if secondPart > 0 {
            for i in 0..<secondPart {
                out[firstPart + i] = storage[i]
            }
        }
        os_unfair_lock_unlock(&lock)

        let fadeLen = min(max(0, fadeInSamples ?? defaultFadeInSamples), sliceLen)
        if fadeLen > 0 {
            let denom = Float(fadeLen)
            for i in 0..<fadeLen {
                out[i] *= Float(i) / denom
            }
        }
        return PreRollSlice(samples: out, actualStartSample: effectiveStart, endSample: end)
    }
}

/// Low-latency real-time mono Float32 ring buffer (zero heap allocation inside CoreAudio render callback).
/// Supports two pre-allocated runtime modes without reallocating memory:
/// - **Idle mode** (default, low latency): 600ms capacity / 400ms high-water / 120ms trim target / 50ms priming.
/// - **Speaking pre-roll mode**: 4.5s (216,000 samples) capacity with trimming disabled below 4.0s, atomic
///   pre-roll replay loading, warmup output mute gate (zero double-echo), and exact `playedThroughWrittenSample`
///   tracking for click-free tail drain.
public final class AudioRingBuffer {
    private var lock = os_unfair_lock()
    private var storage: [Float]
    private let storageCapacity: Int
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0

    private let idleCapacity: Int
    private let idleHighWaterMark: Int
    private let idleTrimTarget: Int
    private let speakingCapacity: Int
    private let speakingHighWaterMark: Int
    private let speakingTrimTarget: Int
    private let prebufferSamples: Int
    private let sampleRateHz: Double

    private var isSpeakingMode = false
    private var isMutedForPreRollWarmup = false
    private var activePreRollSessionID: UInt64 = 0
    private var hasActiveReplayTimeline = false
    private var replayTimelineBaseSample: Int64 = 0
    private var replayPoppedBase: Int64 = 0

    private var isPriming = true
    private var consecutiveEmptyPops = 0
    private var lastOutputSample: Float = 0

    private var totalPopped: Int64 = 0
    private var pulledSamples = 0
    private var underrunSamples = 0
    private var underrunEvents = 0
    private var trimmedSamples = 0

    /// Default 48 kHz mono parameters:
    /// - Idle: capacity 600ms (28,800), highWaterMark 400ms (19,200), trimTarget 120ms (5,760), prebuffer 50ms (2,400)
    /// - Speaking pre-roll: capacity 4.5s (216,000), highWaterMark 4.0s (192,000), trimTarget 3.5s (168,000)
    public init(
        capacity: Int = 28_800,
        highWaterMark: Int = 19_200,
        trimTarget: Int = 5_760,
        prebufferSamples: Int = 2_400,
        speakingCapacity: Int = 216_000,
        speakingHighWaterMark: Int = 192_000,
        speakingTrimTarget: Int = 168_000,
        sampleRateHz: Double = 48_000.0
    ) {
        let safeIdleCap = max(256, capacity)
        self.idleCapacity = safeIdleCap
        self.idleHighWaterMark = min(max(128, highWaterMark), safeIdleCap)
        self.idleTrimTarget = min(max(0, trimTarget), self.idleHighWaterMark)
        self.prebufferSamples = min(max(0, prebufferSamples), self.idleHighWaterMark)

        let safeSpeakCap = max(safeIdleCap, speakingCapacity)
        self.speakingCapacity = safeSpeakCap
        self.speakingHighWaterMark = min(max(self.idleHighWaterMark, speakingHighWaterMark), safeSpeakCap)
        self.speakingTrimTarget = min(max(0, speakingTrimTarget), self.speakingHighWaterMark)

        self.storageCapacity = safeSpeakCap
        self.sampleRateHz = max(1.0, sampleRateHz)
        self.storage = [Float](repeating: 0, count: safeSpeakCap)
        self.isPriming = self.prebufferSamples > 0
    }

    /// Monotonically increasing total count of real (non-underrun, non-muted) samples pulled by CoreAudio HAL.
    public var totalPoppedSamples: Int64 {
        os_unfair_lock_lock(&lock)
        let v = totalPopped
        os_unfair_lock_unlock(&lock)
        return v
    }

    public var isInSpeakingMode: Bool {
        os_unfair_lock_lock(&lock)
        let v = isSpeakingMode
        os_unfair_lock_unlock(&lock)
        return v
    }

    public var isWarmupMuted: Bool {
        os_unfair_lock_lock(&lock)
        let v = isMutedForPreRollWarmup
        os_unfair_lock_unlock(&lock)
        return v
    }

    public func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        isSpeakingMode = false
        isMutedForPreRollWarmup = false
        activePreRollSessionID = 0
        hasActiveReplayTimeline = false
        replayTimelineBaseSample = 0
        replayPoppedBase = 0
        isPriming = prebufferSamples > 0
        consecutiveEmptyPops = 0
        lastOutputSample = 0
        pulledSamples = 0
        underrunSamples = 0
        underrunEvents = 0
        trimmedSamples = 0
        os_unfair_lock_unlock(&lock)
    }

    /// Mute HAL output to clean silence (`0.0`) during the ~350ms DoubaoIme `StartIO` warmup window
    /// while tagging the active pre-roll session ID so stale async injections can never race with aborts.
    public func beginPreRollWarmup(sessionID: UInt64) {
        os_unfair_lock_lock(&lock)
        activePreRollSessionID = sessionID
        isMutedForPreRollWarmup = true
        os_unfair_lock_unlock(&lock)
    }

    public func setPreRollWarmupMute(_ muted: Bool) {
        os_unfair_lock_lock(&lock)
        isMutedForPreRollWarmup = muted
        os_unfair_lock_unlock(&lock)
    }

    /// Atomically clear stale idle samples, switch into expanded 4.5s speaking capacity mode,
    /// load `samples` with zero priming delay, unmute HAL output, and anchor the replay sample clock.
    /// When `expectedSessionID != nil`, aborts atomically (returns `nil`) if the session was cancelled/superseded.
    @discardableResult
    public func beginPreRollReplay(
        samples: [Float],
        startingAtWrittenSample startSample: Int64,
        expectedSessionID: UInt64? = nil
    ) -> Int? {
        os_unfair_lock_lock(&lock)
        if let expected = expectedSessionID, activePreRollSessionID != expected {
            os_unfair_lock_unlock(&lock)
            return nil
        }

        isSpeakingMode = true
        isMutedForPreRollWarmup = false
        readIndex = 0
        writeIndex = 0
        count = 0
        isPriming = false
        consecutiveEmptyPops = 0
        lastOutputSample = 0

        let overflow = max(0, samples.count - speakingCapacity)
        let loadStart = overflow
        let loadCount = samples.count - overflow
        for i in 0..<loadCount {
            let raw = samples[loadStart + i]
            storage[i] = raw.isFinite ? max(-1.0, min(1.0, raw)) : 0
        }
        writeIndex = loadCount % storageCapacity
        count = loadCount

        replayTimelineBaseSample = startSample + Int64(overflow)
        replayPoppedBase = totalPopped
        hasActiveReplayTimeline = true
        os_unfair_lock_unlock(&lock)
        return loadCount
    }

    /// Exact written-sample position that the CoreAudio HAL render callback has already played out
    /// during an active pre-roll speaking session, or `nil` when not replaying.
    public func playedThroughWrittenSample() -> Int64? {
        os_unfair_lock_lock(&lock)
        guard hasActiveReplayTimeline else {
            os_unfair_lock_unlock(&lock)
            return nil
        }
        let pos = replayTimelineBaseSample + (totalPopped - replayPoppedBase)
        os_unfair_lock_unlock(&lock)
        return pos
    }

    /// Smoothly exit speaking pre-roll mode (unmuting if still in warmup) and return to low-latency idle bounds.
    public func exitSpeakingMode() {
        os_unfair_lock_lock(&lock)
        activePreRollSessionID = 0
        isSpeakingMode = false
        isMutedForPreRollWarmup = false
        hasActiveReplayTimeline = false
        replayTimelineBaseSample = 0
        replayPoppedBase = 0
        if count > idleHighWaterMark {
            let drop = count - idleTrimTarget
            readIndex = (readIndex + drop) % storageCapacity
            count = idleTrimTarget
            lastOutputSample = 0
        }
        os_unfair_lock_unlock(&lock)
    }

    /// Push mono Float32 samples into the ring buffer, clamping to [-1, 1], and return the chunk peak amplitude.
    /// While `isMutedForPreRollWarmup` is active, still computes and returns `peak` (for live VU metering)
    /// without churning stale idle samples into the playout buffer.
    @discardableResult
    public func push(_ samples: [Float]) -> Float {
        var peak: Float = 0
        os_unfair_lock_lock(&lock)
        if isMutedForPreRollWarmup {
            os_unfair_lock_unlock(&lock)
            for raw in samples {
                let clamped = raw.isFinite ? max(-1.0, min(1.0, raw)) : 0
                let a = abs(clamped)
                if a > peak { peak = a }
            }
            return peak
        }

        let activeCap = isSpeakingMode ? speakingCapacity : idleCapacity
        let activeHighWater = isSpeakingMode ? speakingHighWaterMark : idleHighWaterMark
        let activeTrim = isSpeakingMode ? speakingTrimTarget : idleTrimTarget

        for raw in samples {
            let clamped = raw.isFinite ? max(-1.0, min(1.0, raw)) : 0
            let a = abs(clamped)
            if a > peak { peak = a }
            if count == activeCap {
                readIndex = (readIndex + 1) % storageCapacity
                count -= 1
                trimmedSamples += 1
                if hasActiveReplayTimeline {
                    replayTimelineBaseSample += 1
                }
            }
            storage[writeIndex] = clamped
            writeIndex = (writeIndex + 1) % storageCapacity
            count += 1
        }
        if count > activeHighWater {
            let drop = count - activeTrim
            readIndex = (readIndex + drop) % storageCapacity
            count = activeTrim
            trimmedSamples += drop
            if hasActiveReplayTimeline {
                replayTimelineBaseSample += Int64(drop)
            }
        }
        if isPriming && count >= prebufferSamples {
            isPriming = false
            consecutiveEmptyPops = 0
        }
        os_unfair_lock_unlock(&lock)
        return peak
    }

    /// Consume interval stats and reset interval counters.
    public func consumeStats() -> AudioRingStats {
        os_unfair_lock_lock(&lock)
        let stats = AudioRingStats(
            pulled: pulledSamples,
            underrunSamples: underrunSamples,
            underrunEvents: underrunEvents,
            trimmed: trimmedSamples,
            bufferedMs: Double(count) * 1000.0 / sampleRateHz
        )
        pulledSamples = 0
        underrunSamples = 0
        underrunEvents = 0
        trimmedSamples = 0
        os_unfair_lock_unlock(&lock)
        return stats
    }

    /// Real-time safe pop into a caller-provided Float32 buffer of `frameCount` samples.
    /// Zero heap allocations. Returns the number of real samples popped (excluding silence fill).
    @discardableResult
    public func pop(into destination: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }

        os_unfair_lock_lock(&lock)
        if isMutedForPreRollWarmup {
            let fadeStart = lastOutputSample
            lastOutputSample = 0
            os_unfair_lock_unlock(&lock)
            let fadeLen = (fadeStart != 0) ? min(16, frameCount) : 0
            for i in 0..<fadeLen {
                let scale = Float(fadeLen - 1 - i) / Float(fadeLen)
                destination[i] = fadeStart * scale
            }
            for i in fadeLen..<frameCount {
                destination[i] = 0
            }
            return 0
        }

        if isPriming {
            os_unfair_lock_unlock(&lock)
            for i in 0..<frameCount {
                destination[i] = 0
            }
            return 0
        }

        let available = min(frameCount, count)
        for i in 0..<available {
            let s = storage[readIndex]
            destination[i] = s
            readIndex = (readIndex + 1) % storageCapacity
        }
        if available > 0 {
            lastOutputSample = destination[available - 1]
            consecutiveEmptyPops = 0
        }
        count -= available
        pulledSamples += available
        totalPopped += Int64(available)

        let tailStartSample = lastOutputSample
        let missing = frameCount - available
        if missing > 0 {
            underrunSamples += missing
            underrunEvents += 1
            lastOutputSample = 0
            if available == 0 {
                consecutiveEmptyPops += 1
                if !isSpeakingMode && prebufferSamples > 0 && consecutiveEmptyPops >= 3 {
                    isPriming = true
                }
            }
        }
        os_unfair_lock_unlock(&lock)

        if missing > 0 {
            // Smooth 16-sample fade-out from last sample to avoid hard DC/waveform step clicks
            let fadeLen = (tailStartSample != 0) ? min(16, missing) : 0
            for i in 0..<fadeLen {
                let scale = Float(fadeLen - 1 - i) / Float(fadeLen)
                destination[available + i] = tailStartSample * scale
            }
            for i in (available + fadeLen)..<frameCount {
                destination[i] = 0
            }
        }

        return available
    }
}
