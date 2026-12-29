import DjiMicCore
import Foundation
import XCTest

final class DjiMicCoreTests: XCTestCase {
    // Real status packets captured from a DJI Mic 2 over RFCOMM channel 10
    private let idleStatus: [UInt8] = [
        0x55, 0x16, 0x05, 0x23, 0x19, 0x00, 0x00, 0x01, 0x77, 0xab,
        0x0a, 0x09, 0x00, 0x03, 0x0c, 0x00, 0xc0, 0x1b, 0x1f, 0x02, 0x05, 0x04,
    ]
    private let ncOnStatus: [UInt8] = [
        0x55, 0x16, 0x05, 0x04, 0x19, 0x00, 0x00, 0x01, 0x77, 0xcc,
        0x0a, 0x89, 0x00, 0x03, 0x0c, 0x00, 0xc0, 0x1b, 0x1f, 0x02, 0x05, 0x04,
    ]
    private let recOnStatus: [UInt8] = [
        0x55, 0x16, 0x05, 0x36, 0x19, 0x00, 0x00, 0x01, 0x77, 0x1e,
        0x2a, 0x09, 0x00, 0x03, 0x0c, 0x00, 0xc0, 0x1b, 0x1f, 0x02, 0x05, 0x04,
    ]

    private func makeSppPackets(statusBytes: [UInt8], extraBytes: [UInt8] = []) -> Data {
        var out = Data()
        var seq: UInt8 = 0
        var idx = 0
        while idx < statusBytes.count {
            let chunk = Array(statusBytes[idx..<min(idx + 5, statusBytes.count)])
            let extra = (idx == 0) ? extraBytes : []
            let word = (chunk.count << 10) | (extra.count & 0x3ff)
            out.append(0xaa)
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
            for b in chunk {
                var frame = [UInt8](repeating: 0, count: 125)
                frame[6] = 0x55
                frame[7] = 0x77
                frame[8] = 0x05
                frame[9] = 0x20
                frame[10] = 0x10
                frame[11] = b
                frame[12] = seq
                seq &+= 1
                out.append(contentsOf: frame)
            }
            out.append(contentsOf: extra)
            out.append(0xa5)
            idx += chunk.count
        }
        return out
    }

    func testCrc8MatchesRealMic2Packets() {
        XCTAssertEqual(DjiSppParser.crc8(idleStatus[10..<22]), idleStatus[9])
        XCTAssertEqual(DjiSppParser.crc8(ncOnStatus[10..<22]), ncOnStatus[9])
        XCTAssertEqual(DjiSppParser.crc8(recOnStatus[10..<22]), recOnStatus[9])
    }

    func testParserDemuxesSplitChunksAndExtractsSerial() {
        var streamBytes: [UInt8] = [0x04, 0x04, 0x04]
        streamBytes.append(contentsOf: idleStatus)
        streamBytes.append(contentsOf: [0x04, 0x04])
        streamBytes.append(contentsOf: ncOnStatus)
        streamBytes.append(contentsOf: [0x04, 0x04])
        streamBytes.append(contentsOf: recOnStatus)

        let extraSn: [UInt8] = [
            0x55, 0x1d, 0x04, 0xdf, 0x3a, 0x02, 0xfb, 0x00, 0x00, 0x00, 0x32, 0x13, 0x0e,
            0x44, 0x45, 0x4d, 0x4f, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x31,
            0x12, 0x47,
        ]
        let raw = makeSppPackets(statusBytes: streamBytes, extraBytes: extraSn)

        var parser = DjiSppParser()
        var decodedStatuses = [DjiStatusReport]()
        var audioFrames = 0

        // Feed in odd 37-byte chunks to verify arbitrary fragmentation handling
        var pos = 0
        while pos < raw.count {
            let end = min(pos + 37, raw.count)
            parser.ingest(
                raw.subdata(in: pos..<end),
                onAudioFrame: { _, payload in
                    XCTAssertEqual(payload.count, 111)
                    audioFrames += 1
                },
                onStatus: { st in
                    decodedStatuses.append(st)
                }
            )
            pos = end
        }

        XCTAssertEqual(audioFrames, streamBytes.count)
        XCTAssertEqual(decodedStatuses.count, 3)
        XCTAssertFalse(decodedStatuses[0].noiseCancelEnabled)
        XCTAssertTrue(decodedStatuses[1].noiseCancelEnabled)
        XCTAssertFalse(decodedStatuses[1].recordingEnabled)
        XCTAssertTrue(decodedStatuses[2].recordingEnabled)
        XCTAssertEqual(parser.serialNumber, "DEMO0000000001")
    }

    func testParserRecoversAfterDroppedFrameCorruption() {
        // Simulate a corrupted packet (6 bytes dropped in middle) immediately followed by a valid NC ON packet
        var bytes: [UInt8] = []
        bytes.append(contentsOf: idleStatus[0..<9])
        bytes.append(contentsOf: idleStatus[15..<22]) // truncated 16 bytes
        bytes.append(contentsOf: ncOnStatus)          // valid packet immediately after
        let raw = makeSppPackets(statusBytes: bytes)

        var parser = DjiSppParser()
        var statuses = [DjiStatusReport]()
        parser.ingest(raw, onStatus: { statuses.append($0) })

        XCTAssertEqual(statuses.count, 1)
        XCTAssertTrue(statuses[0].noiseCancelEnabled)
        XCTAssertGreaterThanOrEqual(parser.crcFailures, 1)
    }

    func testNoiseCancelTriggerEngineLifecycle() {
        var engine = ButtonTriggerEngine(button: .noiseCancel, debounceMs: 150)

        // Initial report must sync silently (no spurious hotkey on startup!)
        XCTAssertNil(engine.consume(DjiStatusReport(raw: idleStatus), atMs: 100))
        // Repeated idle status must not fire
        XCTAssertNil(engine.consume(DjiStatusReport(raw: idleStatus), atMs: 700))
        // NC ON -> startSpeaking
        XCTAssertEqual(engine.consume(DjiStatusReport(raw: ncOnStatus), atMs: 1300), .startSpeaking)
        // Repeated NC ON -> no duplicate trigger
        XCTAssertNil(engine.consume(DjiStatusReport(raw: ncOnStatus), atMs: 1900))
        // NC OFF -> stopSpeaking
        XCTAssertEqual(engine.consume(DjiStatusReport(raw: idleStatus), atMs: 3500), .stopSpeaking)
    }

    func testLc3DecoderProducesValidFiniteAudioAndHandlesPlc() throws {
        let dec = try XCTUnwrap(Lc3AudioDecoder())
        let zeroFrame = [UInt8](repeating: 0, count: 111)
        var pcm = [Float]()

        dec.decode(sequence: 1, payload: zeroFrame[...], into: &pcm)
        XCTAssertEqual(pcm.count, 240)
        XCTAssertEqual(dec.decodedFrames, 1)

        // Sequence jump by 3 -> 2 PLC frames + 1 normal frame = 3 * 240 = 720 additional samples
        dec.decode(sequence: 4, payload: zeroFrame[...], into: &pcm)
        XCTAssertEqual(pcm.count, 240 * 4)
        XCTAssertEqual(dec.concealedFrames, 2)
        XCTAssertTrue(pcm.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
    }

    func testLc3DecoderConcealsSixFrameBurstWithoutReset() throws {
        let dec = try XCTUnwrap(Lc3AudioDecoder())
        let zeroFrame = [UInt8](repeating: 0, count: 111)
        var pcm = [Float]()

        dec.decode(sequence: 10, payload: zeroFrame[...], into: &pcm)
        // 6 dropped frames (typical DJI Mic 2 burst drop): seq 10 -> seq 17 (stride=7, missing=6)
        dec.decode(sequence: 17, payload: zeroFrame[...], into: &pcm)

        XCTAssertEqual(dec.gapResets, 0, "6-frame burst must use native liblc3 PLC rather than wiping MDCT state")
        XCTAssertEqual(dec.concealedFrames, 6)
        XCTAssertEqual(dec.decodedFrames, 2)
        XCTAssertEqual(pcm.count, 240 * 8)
        XCTAssertTrue(pcm.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
    }

    func testLc3DecoderResetsOnHugeGapWithoutBurstingPlc() throws {
        let dec = try XCTUnwrap(Lc3AudioDecoder())
        let zeroFrame = [UInt8](repeating: 0, count: 111)
        var pcm = [Float]()

        dec.decode(sequence: 1, payload: zeroFrame[...], into: &pcm)
        // 30 dropped frames (150ms gap > maxPlcFrames=16): reset cleanly rather than injecting 30 fake PLC frames
        dec.decode(sequence: 32, payload: zeroFrame[...], into: &pcm)

        XCTAssertEqual(dec.gapResets, 1)
        XCTAssertEqual(dec.concealedFrames, 0)
        XCTAssertEqual(dec.decodedFrames, 2)
        XCTAssertEqual(pcm.count, 240 * 2)
    }

    func testDcBlockerStripsHardwareOffsetAndPreservesSpeechTone() {
        var blocker = DcBlocker(pole: 0.997)
        let dcOffset: Float = -0.0049
        let freqHz: Float = 440.0
        let sr: Float = 48_000.0
        let totalSamples = 48_000 // 1 second

        var tailOut: [Float] = []
        tailOut.reserveCapacity(12_000)

        for n in 0..<totalSamples {
            let tone = 0.25 * sin(2.0 * Float.pi * freqHz * Float(n) / sr)
            let y = blocker.process(dcOffset + tone)
            if n >= totalSamples - 12_000 {
                tailOut.append(y)
            }
        }

        let mean = tailOut.reduce(0, +) / Float(tailOut.count)
        let peak = tailOut.map { abs($0) }.max() ?? 0
        XCTAssertLessThan(abs(mean), 0.0002, "DC offset should be attenuated to near zero")
        XCTAssertGreaterThan(peak, 0.24, "440 Hz speech-band tone should pass with negligible loss")
        XCTAssertLessThan(peak, 0.26)
    }

    func testAudioGainPresetsAndSoftKneeLimiter() {
        XCTAssertEqual(AudioGain.allCases.map(\.rawValue), [1.0, 2.0, 4.0, 6.0])
        // Linear region (<= 0.75) passes untouched
        XCTAssertEqual(Lc3AudioDecoder.applySoftKneeLimit(0.5), 0.5, accuracy: 1e-6)
        XCTAssertEqual(Lc3AudioDecoder.applySoftKneeLimit(-0.75), -0.75, accuracy: 1e-6)
        // High-gain extreme input stays strictly bounded inside (-1, 1)
        let loud = Lc3AudioDecoder.applySoftKneeLimit(6.0)
        XCTAssertGreaterThan(loud, 0.95)
        XCTAssertLessThan(loud, 1.0)
        XCTAssertEqual(Lc3AudioDecoder.applySoftKneeLimit(-6.0), -loud, accuracy: 1e-6)
        XCTAssertEqual(Lc3AudioDecoder.applySoftKneeLimit(.nan), 0)
    }

    func testAudioRingBufferPrimingBurstUnderrunAndTrim() {
        let rb = AudioRingBuffer(
            capacity: 4_800,
            highWaterMark: 3_600,
            trimTarget: 1_200,
            prebufferSamples: 1_440,
            sampleRateHz: 48_000.0
        )

        var out = [Float](repeating: 99, count: 512)

        // Push 480 samples (< 1440 prebuffer) -> priming outputs silence without draining or counting underrun
        rb.push([Float](repeating: 0.25, count: 480))
        let poppedWhilePriming = out.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 512) }
        XCTAssertEqual(poppedWhilePriming, 0)
        XCTAssertTrue(out.allSatisfy { $0 == 0 })
        XCTAssertEqual(rb.consumeStats().underrunEvents, 0)

        // Push 960 more -> total 1440 reaches prebuffer threshold; next 2 pops of 512 succeed with 0 underruns
        rb.push([Float](repeating: 0.5, count: 960))
        let p1 = out.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 512) }
        XCTAssertEqual(p1, 512)
        XCTAssertEqual(out[0], 0.25, accuracy: 1e-6)
        XCTAssertEqual(out[511], 0.5, accuracy: 1e-6)

        let p2 = out.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 512) }
        XCTAssertEqual(p2, 512)

        // 416 samples remain -> popping 512 triggers partial underrun with smooth fade-out tail (no hard click)
        let p3 = out.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 512) }
        XCTAssertEqual(p3, 416)
        XCTAssertGreaterThan(out[416], 0.0, "Fade-out tail starts smoothly below last sample")
        XCTAssertLessThan(out[416], 0.5)
        XCTAssertEqual(out[511], 0.0)

        let st1 = rb.consumeStats()
        XCTAssertEqual(st1.pulled, 1_440)
        XCTAssertEqual(st1.underrunSamples, 96)
        XCTAssertEqual(st1.underrunEvents, 1)

        // Pushing beyond highWaterMark (3600) trims cleanly down to trimTarget (1200)
        rb.push([Float](repeating: 0.1, count: 4_000))
        let st2 = rb.consumeStats()
        XCTAssertEqual(st2.trimmed, 2_800)
        XCTAssertEqual(st2.bufferedMs, 25.0, accuracy: 0.1)
    }

    func testTargetAppSelectionMatchingAndStorageRoundTrip() {
        let candidates: [RunningAppCandidate] = [
            RunningAppCandidate(bundleIdentifier: "com.google.antigravity", localizedName: "Antigravity", processIdentifier: 101),
            RunningAppCandidate(bundleIdentifier: "com.openai.codex", localizedName: "ChatGPT", processIdentifier: 202),
            RunningAppCandidate(bundleIdentifier: "com.example.orcalink", localizedName: "OrcaLink", processIdentifier: 300),
            RunningAppCandidate(bundleIdentifier: "com.stablyai.orca", localizedName: "Orca", processIdentifier: 303),
            RunningAppCandidate(bundleIdentifier: "com.tencent.xinWeChat", localizedName: "WeChat", processIdentifier: 404),
        ]

        XCTAssertNil(TargetAppSelection.universal.match(in: candidates))
        XCTAssertEqual(TargetAppSelection.antigravity.match(in: candidates)?.processIdentifier, 101)
        XCTAssertEqual(TargetAppSelection.codex.match(in: candidates)?.processIdentifier, 202)
        // Must match exact Orca (com.stablyai.orca) and NOT OrcaLink (com.example.orcalink)
        XCTAssertEqual(TargetAppSelection.orca.match(in: candidates)?.processIdentifier, 303)
        XCTAssertNil(TargetAppSelection.orca.match(in: [candidates[2]]))

        // Custom app pinning + storage round-trip
        let wechat = TargetAppSelection.fromCandidate(candidates[4])
        XCTAssertEqual(wechat, .custom(bundleID: "com.tencent.xinWeChat", displayName: "WeChat"))
        XCTAssertEqual(TargetAppSelection.fromStorage(wechat.storageValue), wechat)
        XCTAssertEqual(wechat.match(in: candidates)?.processIdentifier, 404)

        // Picking a running preset app normalizes to the preset case
        XCTAssertEqual(TargetAppSelection.fromCandidate(candidates[0]), .antigravity)
        XCTAssertEqual(TargetAppSelection.fromCandidate(candidates[1]), .codex)
        XCTAssertEqual(TargetAppSelection.fromCandidate(candidates[3]), .orca)

        // Missing target app returns nil (so caller safely skips hotkey dispatch)
        let missing = TargetAppSelection.custom(bundleID: "com.example.missing", displayName: "Missing")
        XCTAssertNil(missing.match(in: candidates))
    }

    func testTelemetryMonotonicFpsAndDegradedDetection() {
        // Reproduces menu-open freeze: 1880 frames over 15.17s must report ~123.9 fps, NOT 188.0 fps
        let (fps1, sec1) = AudioTelemetryMath.realFps(frames: 1880, elapsedNs: 15_170_000_000)
        XCTAssertEqual(sec1, 15.17, accuracy: 0.01)
        XCTAssertEqual(fps1, 123.93, accuracy: 0.1)
        XCTAssertTrue(AudioTelemetryMath.isDegradedStream(mtu: 666, fps: fps1))

        // Healthy 200fps at MTU=667
        let (fps2, sec2) = AudioTelemetryMath.realFps(frames: 2000, elapsedNs: 10_000_000_000)
        XCTAssertEqual(sec2, 10.0, accuracy: 0.01)
        XCTAssertEqual(fps2, 200.0, accuracy: 0.1)
        XCTAssertFalse(AudioTelemetryMath.isDegradedStream(mtu: 667, fps: fps2))

        // Silent HFP-paused 0 fps at MTU=667 should NOT be misclassified as MTU=666 degraded burst
        XCTAssertFalse(AudioTelemetryMath.isDegradedStream(mtu: 667, fps: 0.0))
        // MTU=666 is always flagged degraded even before fps drops
        XCTAssertTrue(AudioTelemetryMath.isDegradedStream(mtu: 666, fps: 200.0))
    }

    func testButtonGestureEngineSingleDoubleTripleAndParityIndependence() {
        XCTAssertEqual(MultiClickSpeed.allCases.map(\.rawValue), [850, 1100, 1400])
        XCTAssertEqual(MultiClickSpeed.normal.rawValue, 1100)
        var engine = ButtonGestureEngine(
            button: .noiseCancel,
            debounceMs: 70,
            multiClickWindowMs: MultiClickSpeed.normal.rawValue,
            doubleClickEnabled: true,
            tripleClickEnabled: true
        )
        let off = DjiStatusReport(raw: idleStatus)
        let on = DjiStatusReport(raw: ncOnStatus)

        // Baseline sync must be silent
        XCTAssertEqual(engine.consume(off, atMs: 100), GestureStep(events: [], nextDeadlineMs: nil))

        // 1) Single click on 250ms grid -> waits 1100ms, then flushes .singleClick (well below shortest 2513ms speech!)
        let s1 = engine.consume(on, atMs: 1000)
        XCTAssertTrue(s1.events.isEmpty)
        XCTAssertEqual(s1.nextDeadlineMs, 2100)
        XCTAssertNil(engine.flush(atMs: 2099))
        XCTAssertEqual(engine.flush(atMs: 2100), .singleClick)

        // 2) Real observed Mic 2 3-slot double click (749ms apart: 13:03:56.395 -> 13:03:57.145)
        let d1 = engine.consume(off, atMs: 3000)
        XCTAssertTrue(d1.events.isEmpty)
        XCTAssertEqual(d1.nextDeadlineMs, 4100)
        let d2 = engine.consume(on, atMs: 3749)
        XCTAssertTrue(d2.events.isEmpty)
        XCTAssertEqual(d2.nextDeadlineMs, 4849)
        XCTAssertEqual(engine.flush(atMs: 4849), .doubleClick)

        // 3) Real observed Mic 2 4-slot double click (985ms apart: 13:06:28.179 -> 13:06:29.164)
        let f1 = engine.consume(off, atMs: 6000)
        XCTAssertEqual(f1.nextDeadlineMs, 7100)
        let f2 = engine.consume(on, atMs: 6985)
        XCTAssertTrue(f2.events.isEmpty)
        XCTAssertEqual(f2.nextDeadlineMs, 8085)
        XCTAssertEqual(engine.flush(atMs: 8085), .doubleClick)

        // 4) Triple click on 985ms 4-slot inter-click gaps -> FIRES IMMEDIATELY on 3rd click (0ms tail!)
        let t1 = engine.consume(off, atMs: 10000)
        XCTAssertEqual(t1.nextDeadlineMs, 11100)
        let t2 = engine.consume(on, atMs: 10985)
        XCTAssertEqual(t2.nextDeadlineMs, 12085)
        let t3 = engine.consume(off, atMs: 11970)
        XCTAssertEqual(t3, GestureStep(events: [.tripleClick], nextDeadlineMs: nil))

        // 5) Odd triple-click flipped hardware NC parity, yet next single click STILL emits .singleClick cleanly
        let afterOdd = engine.consume(on, atMs: 15000)
        XCTAssertTrue(afterOdd.events.isEmpty)
        XCTAssertEqual(engine.flush(atMs: 16100), .singleClick)

        // 6) Short natural speech (start -> stop at 2513ms) stays two clean single-clicks, never double-click
        _ = engine.consume(off, atMs: 20000)
        XCTAssertEqual(engine.flush(atMs: 21100), .singleClick)
        _ = engine.consume(on, atMs: 22513)
        XCTAssertEqual(engine.flush(atMs: 23613), .singleClick)
    }

    func testButtonGestureEngineZeroLatencyWhenMultiClickDisabledAndDebounce() {
        var engine = ButtonGestureEngine(
            button: .noiseCancel,
            debounceMs: 70,
            multiClickWindowMs: 1100,
            doubleClickEnabled: false,
            tripleClickEnabled: false
        )
        let off = DjiStatusReport(raw: idleStatus)
        let on = DjiStatusReport(raw: ncOnStatus)

        _ = engine.consume(off, atMs: 0)
        // Immediate 0ms .singleClick when both double and triple are disabled
        XCTAssertEqual(engine.consume(on, atMs: 250), GestureStep(events: [.singleClick], nextDeadlineMs: nil))
        // Within 70ms debounce -> swallowed
        XCTAssertEqual(engine.consume(off, atMs: 300), GestureStep(events: [], nextDeadlineMs: nil))
        // At >= 70ms (e.g. 92ms BT burst minimum) -> accepted!
        XCTAssertEqual(engine.consume(on, atMs: 342), GestureStep(events: [.singleClick], nextDeadlineMs: nil))

        // Double-click enabled, triple-click disabled -> fires .doubleClick IMMEDIATELY on 2nd click (even at 985ms!)
        engine.doubleClickEnabled = true
        let c1 = engine.consume(off, atMs: 2000)
        XCTAssertEqual(c1, GestureStep(events: [], nextDeadlineMs: 3100))
        let c2 = engine.consume(on, atMs: 2985)
        XCTAssertEqual(c2, GestureStep(events: [.doubleClick], nextDeadlineMs: nil))
    }

    func testButtonGestureEngineFlushesExpiredClickWhenNewClickArrivesLate() {
        var engine = ButtonGestureEngine(button: .noiseCancel, debounceMs: 70, multiClickWindowMs: 1100)
        let off = DjiStatusReport(raw: idleStatus)
        let on = DjiStatusReport(raw: ncOnStatus)

        _ = engine.consume(off, atMs: 0)
        _ = engine.consume(on, atMs: 1000) // deadline = 2100
        // Suppose timer jitter delayed flush until a brand new click arrives at 2200 (>2100):
        let step = engine.consume(off, atMs: 2200)
        XCTAssertEqual(step.events, [.singleClick])
        XCTAssertEqual(step.nextDeadlineMs, 3300)
        XCTAssertEqual(engine.flush(atMs: 3300), .singleClick)
    }

    func testEffectiveAppProfileAndGestureKeystrokeResolution() {
        let ag = RunningAppCandidate(bundleIdentifier: "com.google.antigravity", localizedName: "Antigravity", processIdentifier: 10)
        let codex = RunningAppCandidate(bundleIdentifier: "com.openai.codex", localizedName: "ChatGPT", processIdentifier: 20)
        let safari = RunningAppCandidate(bundleIdentifier: "com.apple.Safari", localizedName: "Safari", processIdentifier: 30)

        // Universal adapts dynamically to live frontmost app
        XCTAssertEqual(EffectiveAppProfile.resolve(targetApp: .universal, frontmost: ag), .antigravity)
        XCTAssertEqual(EffectiveAppProfile.resolve(targetApp: .universal, frontmost: codex), .codex)
        XCTAssertEqual(EffectiveAppProfile.resolve(targetApp: .universal, frontmost: safari), .generic)

        // Pinned targetApp overrides frontmost
        XCTAssertEqual(EffectiveAppProfile.resolve(targetApp: .antigravity, frontmost: codex), .antigravity)
        XCTAssertEqual(EffectiveAppProfile.resolve(targetApp: .codex, frontmost: ag), .codex)

        // Verified DoubleClickAction resolution (#44)
        XCTAssertEqual(DoubleClickAction.switchFocus.resolve(for: .antigravity), .switchFocus)
        XCTAssertEqual(DoubleClickAction.switchFocus.resolve(for: .codex), .switchFocus)
        XCTAssertEqual(DoubleClickAction.switchFocus.resolve(for: .generic), .switchFocus)
        XCTAssertEqual(DoubleClickAction.returnKey.resolve(for: .antigravity), .returnKey)
        XCTAssertEqual(DoubleClickAction.returnKey.resolve(for: .codex), .returnKey)
        XCTAssertEqual(DoubleClickAction.cmdReturn.resolve(for: .codex), .cmdReturn)
        XCTAssertEqual(DoubleClickAction.cmdReturn.resolve(for: .antigravity), .returnKey, "Antigravity falls back safely to Return instead of no-op ⌘↩")
        XCTAssertEqual(DoubleClickAction.cmdReturn.resolve(for: .generic), .cmdReturn)
        XCTAssertNil(DoubleClickAction.off.resolve(for: .codex))

        // Verified TripleClickAction keystroke resolution (#39 + #43)
        XCTAssertEqual(TripleClickAction.deleteQueuedOrUndo.resolve(for: .antigravity), .deleteQueuedOrUndo)
        XCTAssertEqual(TripleClickAction.deleteQueuedOrUndo.resolve(for: .codex), .deleteQueuedOrUndo)
        XCTAssertEqual(TripleClickAction.deleteQueuedOrUndo.resolve(for: .generic), .undo)
        XCTAssertEqual(TripleClickAction.undo.resolve(for: .antigravity), .undo)
        XCTAssertEqual(TripleClickAction.undo.resolve(for: .codex), .undo)
        XCTAssertEqual(TripleClickAction.smartHardStop.resolve(for: .antigravity), .controlC)
        XCTAssertEqual(TripleClickAction.smartHardStop.resolve(for: .codex), .doubleEscape)
        XCTAssertEqual(TripleClickAction.smartHardStop.resolve(for: .generic), .singleEscape)
        XCTAssertEqual(TripleClickAction.clearInput.resolve(for: .codex), .clearInput)
        XCTAssertNil(TripleClickAction.off.resolve(for: .antigravity))
    }

    func testQueuedMessageMatcherPositiveAndZeroFalsePositiveGuards() {
        // Codex positive matches (EN, zh-CN, zh-TW)
        XCTAssertTrue(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXButton", description: "Delete queued message 1", title: nil))
        XCTAssertTrue(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXButton", description: "删除队列中第 2 条消息", title: nil))
        XCTAssertTrue(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXButton", description: "刪除佇列中的第 1 則訊息", title: nil))
        // Codex negative guards (MUST NEVER match Delete Chat / Thread / Close!)
        XCTAssertFalse(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXButton", description: "Delete chat", title: nil))
        XCTAssertFalse(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXButton", description: "删除对话", title: nil))
        XCTAssertFalse(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXButton", description: "Delete", title: nil))
        XCTAssertFalse(QueuedMessageMatcher.isCodexDeleteQueuedButton(role: "AXGroup", description: "Delete queued message 1", title: nil))

        // Antigravity landmark container detection (EN, zh-CN, zh-TW)
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityQueuedContainer(role: "AXGroup", description: "Queued messages", title: nil))
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityQueuedContainer(role: "AXGroup", description: "排队消息", title: nil))
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityQueuedContainer(role: "AXGroup", description: nil, title: "佇列訊息"))
        XCTAssertFalse(QueuedMessageMatcher.isAntigravityQueuedContainer(role: "AXButton", description: "Queued messages", title: nil))

        // Antigravity Path 1: STRICTLY requires insideQueuedContainer
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityPath1DeleteButton(
            role: "AXButton", description: "Delete: hello", title: nil,
            insideQueuedContainer: true, hasQueuedSiblingAction: false
        ))
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityPath1DeleteButton(
            role: "AXButton", description: "删除：测试消息", title: nil,
            insideQueuedContainer: true, hasQueuedSiblingAction: false
        ))
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityPath1DeleteButton(
            role: "AXButton", description: "删除", title: nil,
            insideQueuedContainer: true, hasQueuedSiblingAction: true
        ))
        // Bare "Delete" / "删除" OUTSIDE queued container or without sibling guard MUST be rejected!
        XCTAssertFalse(QueuedMessageMatcher.isAntigravityPath1DeleteButton(
            role: "AXButton", description: "Delete", title: nil,
            insideQueuedContainer: false, hasQueuedSiblingAction: true
        ))
        XCTAssertFalse(QueuedMessageMatcher.isAntigravityPath1DeleteButton(
            role: "AXButton", description: "删除", title: nil,
            insideQueuedContainer: true, hasQueuedSiblingAction: false
        ))
        XCTAssertFalse(QueuedMessageMatcher.isAntigravityPath1DeleteButton(
            role: "AXButton", description: "Delete Thread", title: nil,
            insideQueuedContainer: true, hasQueuedSiblingAction: true
        ))

        // Antigravity Path 2: globally unambiguous inline cancel button
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityPath2CancelButton(role: "AXButton", description: "Cancel sending message: fix bug", title: nil))
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityPath2CancelButton(role: "AXButton", description: "取消发送消息：测试", title: nil))
        XCTAssertTrue(QueuedMessageMatcher.isAntigravityPath2CancelButton(role: "AXButton", description: "取消傳送訊息", title: nil))
        XCTAssertFalse(QueuedMessageMatcher.isAntigravityPath2CancelButton(role: "AXButton", description: "Cancel", title: nil))
        XCTAssertFalse(QueuedMessageMatcher.isAntigravityPath2CancelButton(role: "AXButton", description: "关闭窗口", title: nil))
    }

    func testSmartAutoReturnShortLongStreamingTimeoutAndFallback() {
        // 1) Short utterance lands before minDelay (400ms), fires cleanly at minDelay (1200ms)
        var shortSM = SmartAutoReturnStateMachine(minDelayMs: 1_200, maxWaitMs: 6_500, stabilityMs: 250, speechDurationMs: 4_000, baselineText: "")
        XCTAssertEqual(shortSM.evaluate(elapsedMs: 400, currentAXText: "一二三"), .wait)
        XCTAssertEqual(shortSM.evaluate(elapsedMs: 1_050, currentAXText: "一二三"), .wait)
        XCTAssertEqual(shortSM.evaluate(elapsedMs: 1_200, currentAXText: "一二三"), .fireReturn(reason: "ax_stable"))

        // 2) Long 47s utterance lands late at 3.1s -> MUST NOT misfire at 1.2s; waits 250ms stability then fires
        var longSM = SmartAutoReturnStateMachine(minDelayMs: 1_200, maxWaitMs: 6_500, stabilityMs: 250, speechDurationMs: 47_000, baselineText: "")
        XCTAssertEqual(longSM.evaluate(elapsedMs: 1_200, currentAXText: ""), .wait)
        XCTAssertEqual(longSM.evaluate(elapsedMs: 2_800, currentAXText: "   "), .wait)
        XCTAssertEqual(longSM.evaluate(elapsedMs: 3_100, currentAXText: "请帮我查一下日志"), .wait)
        XCTAssertEqual(longSM.evaluate(elapsedMs: 3_250, currentAXText: "请帮我查一下日志"), .wait)
        XCTAssertEqual(longSM.evaluate(elapsedMs: 3_350, currentAXText: "请帮我查一下日志"), .fireReturn(reason: "ax_stable"))

        // 3) Streaming/growing text waits until 250ms after final change
        var streamSM = SmartAutoReturnStateMachine(minDelayMs: 1_200, maxWaitMs: 6_500, stabilityMs: 250, speechDurationMs: 15_000, baselineText: "旧草稿")
        XCTAssertEqual(streamSM.evaluate(elapsedMs: 1_200, currentAXText: "旧草稿"), .wait)
        XCTAssertEqual(streamSM.evaluate(elapsedMs: 1_500, currentAXText: "旧草稿 新增第一句"), .wait)
        XCTAssertEqual(streamSM.evaluate(elapsedMs: 1_650, currentAXText: "旧草稿 新增第一句 第二句"), .wait)
        XCTAssertEqual(streamSM.evaluate(elapsedMs: 1_800, currentAXText: "旧草稿 新增第一句 第二句"), .wait)
        XCTAssertEqual(streamSM.evaluate(elapsedMs: 1_900, currentAXText: "旧草稿 新增第一句 第二句"), .fireReturn(reason: "ax_stable"))

        // 4) Timeout (6.5s) skips firing a stray Return when box remains empty/unchanged
        var emptySM = SmartAutoReturnStateMachine(minDelayMs: 1_200, maxWaitMs: 6_500, stabilityMs: 250, speechDurationMs: 30_000, baselineText: "")
        XCTAssertEqual(emptySM.evaluate(elapsedMs: 6_300, currentAXText: ""), .wait)
        XCTAssertEqual(emptySM.evaluate(elapsedMs: 6_500, currentAXText: ""), .skipTimeout)

        // 5) AX unavailable falls back cleanly (with 2.5s adaptive cushion for >=18s utterances)
        var fbShort = SmartAutoReturnStateMachine(minDelayMs: 1_200, maxWaitMs: 6_500, stabilityMs: 250, speechDurationMs: 5_000, baselineText: nil)
        XCTAssertEqual(fbShort.evaluate(elapsedMs: 1_100, currentAXText: nil), .wait)
        XCTAssertEqual(fbShort.evaluate(elapsedMs: 1_200, currentAXText: nil), .fireReturn(reason: "ax_fallback"))

        var fbLong = SmartAutoReturnStateMachine(minDelayMs: 1_200, maxWaitMs: 6_500, stabilityMs: 250, speechDurationMs: 26_000, baselineText: nil)
        XCTAssertEqual(fbLong.evaluate(elapsedMs: 1_200, currentAXText: nil), .wait)
        XCTAssertEqual(fbLong.evaluate(elapsedMs: 2_400, currentAXText: nil), .wait)
        XCTAssertEqual(fbLong.evaluate(elapsedMs: 2_500, currentAXText: nil), .fireReturn(reason: "ax_fallback"))
    }

    func testAXTextExtractionCodexProseMirrorAndNonTextGuards() {
        // 1) Non-text element (AXWebArea / container AXGroup) returning AXValue == "" MUST yield nil (NOT "")
        let webArea = AXTextExtraction.resolve(
            role: "AXWebArea", axValue: "", placeholderValue: nil,
            numberOfCharacters: nil, stringForRange: nil, childStaticTexts: [],
            hasSelectedTextRange: false, hasEditableAncestor: false
        )
        XCTAssertNil(webArea.text)
        XCTAssertEqual(webArea.source, "unreadableRole")

        let plainGroup = AXTextExtraction.resolve(
            role: "AXGroup", axValue: "", placeholderValue: nil,
            numberOfCharacters: nil, stringForRange: nil, childStaticTexts: [],
            hasSelectedTextRange: false, hasEditableAncestor: false
        )
        XCTAssertNil(plainGroup.text)
        XCTAssertEqual(plainGroup.source, "unreadableRole")

        // 2) ProseMirror contenteditable AXTextArea returning AXValue == "" with text in child AXStaticText!
        let proseMirror = AXTextExtraction.resolve(
            role: "AXTextArea", axValue: "", placeholderValue: nil,
            numberOfCharacters: nil, stringForRange: nil, childStaticTexts: ["请帮我检查", "第二行"],
            hasSelectedTextRange: true, hasEditableAncestor: true
        )
        XCTAssertEqual(proseMirror.text, "请帮我检查\n第二行")
        XCTAssertEqual(proseMirror.source, "childStaticText")

        // 3) AXValue == "" but AXNumberOfCharacters > 0 + AXStringForRange yields real text
        let byRange = AXTextExtraction.resolve(
            role: "AXTextArea", axValue: "", placeholderValue: nil,
            numberOfCharacters: 5, stringForRange: "测试消息!", childStaticTexts: [],
            hasSelectedTextRange: true, hasEditableAncestor: false
        )
        XCTAssertEqual(byRange.text, "测试消息!")
        XCTAssertEqual(byRange.source, "stringForRange")

        // 4) Placeholder echo when numberOfCharacters == 0 must be treated as confirmed empty ("")
        let placeholderEcho = AXTextExtraction.resolve(
            role: "AXTextArea", axValue: "Ask anything", placeholderValue: "Ask anything",
            numberOfCharacters: 0, stringForRange: nil, childStaticTexts: [],
            hasSelectedTextRange: true, hasEditableAncestor: false
        )
        XCTAssertEqual(placeholderEcho.text, "")
        XCTAssertEqual(placeholderEcho.source, "emptyConfirmed")

        // 5) Unreadable AXTextArea (no charCount, no selectedRange, empty children) -> nil so ax_fallback rescues
        let unreadable = AXTextExtraction.resolve(
            role: "AXTextArea", axValue: "", placeholderValue: nil,
            numberOfCharacters: nil, stringForRange: nil, childStaticTexts: [],
            hasSelectedTextRange: false, hasEditableAncestor: false
        )
        XCTAssertNil(unreadable.text)
        XCTAssertEqual(unreadable.source, "unreadableEmpty")
    }

    func testAppFocusCycleToggleAndSingleAppFallback() {
        let ag = RunningAppCandidate(bundleIdentifier: "com.google.antigravity", localizedName: "Antigravity", processIdentifier: 10)
        let codex = RunningAppCandidate(bundleIdentifier: "com.openai.codex", localizedName: "ChatGPT", processIdentifier: 20)
        let safari = RunningAppCandidate(bundleIdentifier: "com.apple.Safari", localizedName: "Safari", processIdentifier: 30)

        var cycle = AppFocusCycle()

        // Both running, neither frontmost -> 1st defaults to Antigravity, 2nd -> Codex, 3rd -> Antigravity
        XCTAssertEqual(cycle.nextTarget(frontmost: safari, runningCandidates: [ag, codex, safari])?.target, .antigravity)
        XCTAssertEqual(cycle.nextTarget(frontmost: safari, runningCandidates: [ag, codex, safari])?.target, .codex)
        XCTAssertEqual(cycle.nextTarget(frontmost: safari, runningCandidates: [ag, codex, safari])?.target, .antigravity)

        // Frontmost == Antigravity -> Codex; Frontmost == Codex -> Antigravity
        XCTAssertEqual(cycle.nextTarget(frontmost: ag, runningCandidates: [ag, codex])?.target, .codex)
        XCTAssertEqual(cycle.nextTarget(frontmost: codex, runningCandidates: [ag, codex])?.target, .antigravity)

        // Single-app-running fallback: only Codex running -> activates Codex even from Safari or Codex
        XCTAssertEqual(cycle.nextTarget(frontmost: safari, runningCandidates: [codex, safari])?.target, .codex)
        XCTAssertEqual(cycle.nextTarget(frontmost: codex, runningCandidates: [codex])?.target, .codex)

        // Neither running -> nil
        XCTAssertNil(cycle.nextTarget(frontmost: safari, runningCandidates: [safari]))
    }

    func testAXComposerSelectorPicksLastValidTextAreaAndRejectsButtonsAndShims() {
        let candidates: [AXComposerCandidate] = [
            // Outside AXWebArea -> rejected
            AXComposerCandidate(index: 0, role: "AXTextArea", insideWebArea: false, width: 300, height: 60),
            // Button inside AXWebArea -> MUST NEVER be selected
            AXComposerCandidate(index: 1, role: "AXButton", insideWebArea: true, width: 80, height: 32),
            // Earlier valid editor/textarea in AXWebArea (e.g. code pane or top input)
            AXComposerCandidate(index: 2, role: "AXTextArea", insideWebArea: true, width: 500, height: 120),
            // Bottom chat composer AXTextArea -> expected winner!
            AXComposerCandidate(index: 3, role: "AXTextArea", insideWebArea: true, width: 420, height: 48),
            // Trailing hidden 1x1 xterm/clipboard shim textarea -> rejected
            AXComposerCandidate(index: 4, role: "AXTextArea", insideWebArea: true, width: 1, height: 1),
            // Trailing disabled textarea -> rejected
            AXComposerCandidate(index: 5, role: "AXTextArea", insideWebArea: true, isEnabled: false, width: 420, height: 48),
            // Trailing AXHidden textarea -> rejected
            AXComposerCandidate(index: 6, role: "AXTextArea", insideWebArea: true, isHidden: true, width: 420, height: 48),
            // Trailing AXButton -> rejected
            AXComposerCandidate(index: 7, role: "AXButton", insideWebArea: true, width: 100, height: 36),
        ]

        XCTAssertEqual(AXComposerSelector.selectComposerIndex(from: candidates), 3)

        // Nil size (when an AX node omits kAXSizeAttribute) is still eligible if enabled & non-hidden
        let noSize = [
            AXComposerCandidate(index: 0, role: "AXTextArea", insideWebArea: true, width: nil, height: nil),
        ]
        XCTAssertEqual(AXComposerSelector.selectComposerIndex(from: noSize), 0)

        // Only buttons / non-webArea -> nil
        let none = [
            AXComposerCandidate(index: 0, role: "AXButton", insideWebArea: true),
            AXComposerCandidate(index: 1, role: "AXTextArea", insideWebArea: false),
        ]
        XCTAssertNil(AXComposerSelector.selectComposerIndex(from: none))
    }

    func testPreRollAudioBufferWrapAroundAnchorFadeInAndMaxSliceCap() {
        // Use compact capacity (2000 samples) to exercise circular wrap-around thoroughly
        let preRoll = PreRollAudioBuffer(capacity: 2_000, maxSliceSamples: 1_500, fadeInSamples: 240)

        // Append 3,200 monotonic samples (wraps circular buffer by 1,200)
        var block1 = [Float](repeating: 0, count: 1_600)
        var block2 = [Float](repeating: 0, count: 1_600)
        for i in 0..<1_600 {
            block1[i] = Float(i + 1) / 4_000.0
            block2[i] = Float(1_600 + i + 1) / 4_000.0
        }
        XCTAssertEqual(preRoll.append(block1), 1_600)
        XCTAssertEqual(preRoll.append(block2), 3_200)

        // 1) Request anchor 250ms before click edge (e.g. clickEdge=2400 -> anchor=2200 -> 1000 samples)
        let slice = preRoll.snapshotSlice(fromSample: 2_200)
        XCTAssertEqual(slice.actualStartSample, 2_200)
        XCTAssertEqual(slice.endSample, 3_200)
        XCTAssertEqual(slice.samples.count, 1_000)
        // First sample must start smoothly at 0.0 (5ms linear fade-in), ramping linearly up to index 240
        XCTAssertEqual(slice.samples[0], 0.0, accuracy: 1e-6)
        let midExpected = (Float(2_200 + 120 + 1) / 4_000.0) * 0.5
        XCTAssertEqual(slice.samples[120], midExpected, accuracy: 1e-5)
        // Past fade-in (index >= 240), waveform must be completely untouched
        XCTAssertEqual(slice.samples[240], Float(2_200 + 240 + 1) / 4_000.0, accuracy: 1e-6)
        XCTAssertEqual(slice.samples[999], Float(3_200) / 4_000.0, accuracy: 1e-6)

        // 2) Request older than maxSliceSamples (1500) -> safely capped at end - 1500 = 1700
        let capped = preRoll.snapshotSlice(fromSample: 100)
        XCTAssertEqual(capped.actualStartSample, 1_700)
        XCTAssertEqual(capped.endSample, 3_200)
        XCTAssertEqual(capped.samples.count, 1_500)

        // 3) clear() wipes buffered audio while preserving monotonic totalWrittenSamples
        preRoll.clear()
        XCTAssertEqual(preRoll.totalWrittenSamples, 3_200)
        let afterClear = preRoll.snapshotSlice(fromSample: 2_200)
        XCTAssertTrue(afterClear.samples.isEmpty)
        XCTAssertEqual(afterClear.actualStartSample, 3_200)

        // 4) Pure anchor/stop math helpers at 48kHz
        XCTAssertEqual(AudioTelemetryMath.preClickAnchorSample(clickEdgeSample: 20_000), 8_000)
        XCTAssertEqual(AudioTelemetryMath.preClickAnchorSample(clickEdgeSample: 5_000), 0)
        XCTAssertEqual(AudioTelemetryMath.stopTargetSample(stopEdgeSample: 100_000), 112_000)
        XCTAssertEqual(AudioTelemetryMath.remainingDrainSamples(playedThrough: 100_000, targetSample: 112_000), 12_000)
        XCTAssertEqual(AudioTelemetryMath.remainingDrainSamples(playedThrough: 115_000, targetSample: 112_000), 0)
    }

    func testAudioRingBufferPreRollWarmupReplayZeroGapContinuationAndTailDrain() {
        let rb = AudioRingBuffer(
            capacity: 28_800,
            highWaterMark: 19_200,
            trimTarget: 5_760,
            prebufferSamples: 2_400,
            speakingCapacity: 216_000,
            speakingHighWaterMark: 192_000,
            speakingTrimTarget: 168_000,
            sampleRateHz: 48_000.0
        )

        // 1) Warmup mute gate: HAL pulls clean 0.0 (no underruns, totalPopped unchanged), push still reports peak
        rb.beginPreRollWarmup(sessionID: 42)
        XCTAssertTrue(rb.isWarmupMuted)
        let peakDuringWarmup = rb.push([Float](repeating: 0.6, count: 480))
        XCTAssertEqual(peakDuringWarmup, 0.6, accuracy: 1e-6)
        var out = [Float](repeating: 1.0, count: 512)
        let mutedPop = out.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 512) }
        XCTAssertEqual(mutedPop, 0)
        XCTAssertTrue(out.allSatisfy { $0 == 0 })
        XCTAssertEqual(rb.totalPoppedSamples, 0)
        XCTAssertEqual(rb.consumeStats().underrunEvents, 0)

        // 2) Stale session ID must be rejected atomically
        XCTAssertNil(rb.beginPreRollReplay(samples: [0.1, 0.2], startingAtWrittenSample: 10_000, expectedSessionID: 99))
        XCTAssertTrue(rb.isWarmupMuted)

        // 3) Matching session loads 1.7s pre-roll slice (81,600 samples) -> speaking mode (no premature trim!), unmutes
        var preRollSlice = [Float](repeating: 0, count: 81_600)
        for i in 0..<81_600 {
            preRollSlice[i] = Float(i) / 200_000.0
        }
        let loaded = rb.beginPreRollReplay(samples: preRollSlice, startingAtWrittenSample: 10_000, expectedSessionID: 42)
        XCTAssertEqual(loaded, 81_600)
        XCTAssertTrue(rb.isInSpeakingMode)
        XCTAssertFalse(rb.isWarmupMuted)
        XCTAssertEqual(rb.playedThroughWrittenSample(), 10_000)

        // 4) Push another 2.0s (96,000 samples) live continuation -> total 3.7s (< 4.0s high-water) -> ZERO trim!
        var liveTail = [Float](repeating: 0, count: 96_000)
        for i in 0..<96_000 {
            liveTail[i] = Float(81_600 + i) / 200_000.0
        }
        _ = rb.push(liveTail)
        let midStats = rb.consumeStats()
        XCTAssertEqual(midStats.trimmed, 0, "Speaking mode must hold up to 4.0s without premature trim")
        XCTAssertEqual(midStats.bufferedMs, 3_700.0, accuracy: 0.5)

        // 5) Pop across exact boundary from pre-roll -> live continuation: verify ZERO gap and exact sample clock
        var chunk = [Float](repeating: 0, count: 1_000)
        var expectedIdx = 0
        for _ in 0..<83 {
            let popped = chunk.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 1_000) }
            XCTAssertEqual(popped, 1_000)
            XCTAssertEqual(chunk[0], Float(expectedIdx) / 200_000.0, accuracy: 1e-6)
            XCTAssertEqual(chunk[999], Float(expectedIdx + 999) / 200_000.0, accuracy: 1e-6)
            expectedIdx += 1_000
        }
        // Played 83,000 samples (crossed the 81,600 pre-roll -> live boundary seamlessly!)
        XCTAssertEqual(rb.totalPoppedSamples, 83_000)
        XCTAssertEqual(rb.playedThroughWrittenSample(), 93_000)

        // 6) Tail drain target (e.g. stopEdge=95_000 -> target=107_000 -> needs 14,000 more samples)
        let stopTarget = AudioTelemetryMath.stopTargetSample(stopEdgeSample: 95_000)
        XCTAssertEqual(stopTarget, 107_000)
        XCTAssertEqual(AudioTelemetryMath.remainingDrainSamples(playedThrough: rb.playedThroughWrittenSample(), targetSample: stopTarget), 14_000)
        for _ in 0..<14 {
            _ = chunk.withUnsafeMutableBufferPointer { rb.pop(into: $0.baseAddress!, frameCount: 1_000) }
        }
        XCTAssertEqual(rb.playedThroughWrittenSample(), 107_000)
        XCTAssertEqual(AudioTelemetryMath.remainingDrainSamples(playedThrough: rb.playedThroughWrittenSample(), targetSample: stopTarget), 0)

        // 7) Exiting speaking mode returns smoothly to low-latency idle bounds without inflating error trim stats
        rb.exitSpeakingMode()
        XCTAssertFalse(rb.isInSpeakingMode)
        XCTAssertNil(rb.playedThroughWrittenSample())
        let idleStats = rb.consumeStats()
        XCTAssertEqual(idleStats.trimmed, 0)
        XCTAssertEqual(idleStats.bufferedMs, 120.0, accuracy: 0.5)
    }
}
