import CCheerVibeDSP
import CheerVibeWire
import Dispatch
import Foundation
import Testing

@Suite("CCheerVibeDSP (Telink-SBC ARM64 NEON, mmap SPSC Ring, IOKit Power & libproc)")
struct CCheerVibeDSPTests {
    private static let repoRoot: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }()

    private struct SBCVectorsFile: Decodable {
        struct SingleVector: Decodable {
            let id: String
            let input_hex: String
            let pcm_int16: [Int16]
        }
        struct StatefulFrame: Decodable {
            let frame_index: Int
            let input_hex: String
            let pcm_int16: [Int16]
            let post_offset: [Int32]
        }
        struct StatefulSequence: Decodable {
            let id: String
            let frames: [StatefulFrame]
        }
        let single_frame_vectors: [SingleVector]
        let multiframe_stateful_sequence: StatefulSequence
    }

    private func loadVectors() throws -> SBCVectorsFile {
        let url = Self.repoRoot.appendingPathComponent("docs/sbc-vectors.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SBCVectorsFile.self, from: data)
    }

    // MARK: - Telink-SBC Golden Vectors (880 / 880 samples, 0 LSB error)

    @Test("T01-T07 all 880/880 Int16 samples match docs/sbc-vectors.json with 0 LSB error")
    func sbcGoldenVectorsZeroLSBError() throws {
        #expect(MemoryLayout<cv_sbc_state_t>.size < 1024)

        let vectors = try loadVectors()
        var totalSamplesChecked = 0

        // T01-T06: 6 single-frame vectors (480 samples)
        for vec in vectors.single_frame_vectors {
            let input = try HexCodec.decode(vec.input_hex)
            var state = cv_sbc_state_t()
            cv_sbc_init(&state)

            var out = [Int16](repeating: 0, count: Int(CV_SBC_SAMPLES_PER_FRAME))
            let ok = input.withUnsafeBufferPointer { inBuf in
                out.withUnsafeMutableBufferPointer { outBuf in
                    cv_sbc_decode_frame(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!)
                }
            }
            #expect(ok, "Decode failed for \(vec.id)")
            #expect(out == vec.pcm_int16, "Mismatch on \(vec.id)")
            totalSamplesChecked += out.count
        }

        // T07: 5-frame stateful sequence (400 samples + post_offset)
        var stateful = cv_sbc_state_t()
        cv_sbc_init(&stateful)
        for frame in vectors.multiframe_stateful_sequence.frames {
            let input = try HexCodec.decode(frame.input_hex)
            var out = [Int16](repeating: 0, count: Int(CV_SBC_SAMPLES_PER_FRAME))
            let ok = input.withUnsafeBufferPointer { inBuf in
                out.withUnsafeMutableBufferPointer { outBuf in
                    cv_sbc_decode_frame(&stateful, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!)
                }
            }
            #expect(ok, "Stateful decode failed at frame \(frame.frame_index)")
            #expect(out == frame.pcm_int16, "Stateful PCM mismatch at frame \(frame.frame_index)")

            let actualOffsets = withUnsafeBytes(of: stateful.offset) { raw in
                Array(raw.bindMemory(to: Int32.self))
            }
            #expect(actualOffsets == frame.post_offset, "post_offset mismatch at frame \(frame.frame_index)")
            totalSamplesChecked += out.count
        }

        #expect(totalSamplesChecked == 880)
    }

    @Test("Streaming feed handles 20B bare packet starting with 0x9C, 40B/60B coalesced chunks, and 23B framed split")
    func sbcStreamingBare0x9CAndCoalesced() throws {
        let vectors = try loadVectors()
        let t02Bytes = try HexCodec.decode(vectors.single_frame_vectors[1].input_hex)
        let t02Expected = vectors.single_frame_vectors[1].pcm_int16

        // 1. Bare 20B packet whose reserved byte[0] is 0x9C (regression for #43!)
        var bare9C = t02Bytes
        bare9C[0] = 0x9C
        var state = cv_sbc_state_t()
        cv_sbc_init(&state)
        var out = [Int16](repeating: 0, count: 80)
        let n1 = bare9C.withUnsafeBufferPointer { inBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_feed_and_decode(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!, 1)
            }
        }
        #expect(n1 == 1)
        #expect(out == t02Expected)
        #expect(state.mode == 1)

        // Duplicate single 20B packet in bare mode is suppressed (hits bare fast path!)
        let nDup = bare9C.withUnsafeBufferPointer { inBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_feed_and_decode(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!, 1)
            }
        }
        #expect(nDup == 0)

        // 2. Coalesced 40B chunk (frame 0 = T02, frame 1 = T04 with byte[0]=0x9C) matches T07 stateful frames 0..1
        let f0 = try HexCodec.decode(vectors.multiframe_stateful_sequence.frames[0].input_hex)
        var f1 = try HexCodec.decode(vectors.multiframe_stateful_sequence.frames[1].input_hex)
        f1[0] = 0x9C
        let coalesced40 = f0 + f1
        cv_sbc_drop_pending(&state)
        var out2 = [Int16](repeating: 0, count: 160)
        let n2 = coalesced40.withUnsafeBufferPointer { inBuf in
            out2.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_feed_and_decode(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!, 2)
            }
        }
        #expect(n2 == 2)
        #expect(Array(out2[0..<80]) == vectors.multiframe_stateful_sequence.frames[0].pcm_int16)
        #expect(Array(out2[80..<160]) == vectors.multiframe_stateful_sequence.frames[1].pcm_int16)

        // 3. Coalesced 100B (5x20B) exceeds pending[64] and decodes all 5 T07 frames
        var all5: [UInt8] = []
        for frame in vectors.multiframe_stateful_sequence.frames {
            all5.append(contentsOf: try HexCodec.decode(frame.input_hex))
        }
        #expect(all5.count == 100)
        cv_sbc_drop_pending(&state)
        var out5 = [Int16](repeating: 0, count: 400)
        let n5 = all5.withUnsafeBufferPointer { inBuf in
            out5.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_feed_and_decode(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!, 5)
            }
        }
        #expect(n5 == 5)
        for (idx, frame) in vectors.multiframe_stateful_sequence.frames.enumerated() {
            #expect(Array(out5[(idx * 80)..<((idx + 1) * 80)]) == frame.pcm_int16)
        }

        // 4. 23B framed packet (`9C 00 00 ...`) split across chunk boundary with leading garbage
        let framed23 = try HexCodec.decode(vectors.single_frame_vectors[5].input_hex)
        let chunkA: [UInt8] = [0xAA, 0xBB] + Array(framed23[0..<10])
        let chunkB: [UInt8] = Array(framed23[10..<23])
        cv_sbc_drop_pending(&state)
        let nA = chunkA.withUnsafeBufferPointer { inBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_feed_and_decode(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!, 1)
            }
        }
        #expect(nA == 0)
        let nB = chunkB.withUnsafeBufferPointer { inBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_feed_and_decode(&state, inBuf.baseAddress!, inBuf.count, outBuf.baseAddress!, 1)
            }
        }
        #expect(nB == 1)
        #expect(out == vectors.single_frame_vectors[5].pcm_int16)
    }

    // MARK: - mmap Lock-Free SPSC Ring Buffer & NEON Resampler Precision

    @Test("SPSC ring mmap/munmap lifecycle, NEON 16k->48k 3x interpolation precision (<1e-6), wrap-around, and underrun")
    func spscRingLifecycleAndResampling() {
        var ring = cv_spsc_ring_t()
        #expect(cv_ring_is_allocated(&ring) == false)

        #expect(cv_ring_init(&ring, 0) == true)
        #expect(cv_ring_is_allocated(&ring) == true)
        #expect(ring.capacity_frames == 16384)
        #expect(ring.storage_bytes == 16384 * 2 * MemoryLayout<Float>.size)

        // Compare 80-sample sine wave + tail (83 samples -> 249 stereo frames) against exact scalar reference (< 1e-6)
        var mono83 = [Int16](repeating: 0, count: 83)
        for i in 0..<83 {
            let s = sin(Double(i) * 2.0 * Double.pi * 440.0 / 16000.0) * 28000.0
            mono83[i] = Int16(s.rounded())
        }
        var expectedStereo = [Float](repeating: 0, count: 83 * 3 * 2)
        var refPrev: Float = 0.0
        var refPeak: Float = 0.0
        let scale: Float = 1.0 / 32768.0
        for i in 0..<83 {
            let curr = max(-1.0, min(1.0, Float(mono83[i]) * scale))
            refPeak = max(refPeak, abs(curr))
            let diff = curr - refPrev
            let s0 = refPrev + diff * (1.0 / 3.0)
            let s1 = refPrev + diff * (2.0 / 3.0)
            let s2 = curr
            refPrev = curr
            let base = i * 6
            expectedStereo[base + 0] = s0; expectedStereo[base + 1] = s0
            expectedStereo[base + 2] = s1; expectedStereo[base + 3] = s1
            expectedStereo[base + 4] = s2; expectedStereo[base + 5] = s2
        }

        var written: Int = 0
        let peak = mono83.withUnsafeBufferPointer { buf in
            cv_ring_push_16k_mono_to_48k_stereo(&ring, buf.baseAddress!, buf.count, 100.0, &written)
        }
        #expect(written == 249)
        #expect(abs(peak - refPeak) < 1e-6)
        #expect(cv_ring_available_frames(&ring) == 249)

        var popped = [Float](repeating: -99.0, count: 256 * 2) // 249 available + 7 silence
        let readCount = popped.withUnsafeMutableBufferPointer { buf in
            cv_ring_pop_48k_stereo(&ring, buf.baseAddress!, 256)
        }
        #expect(readCount == 249)
        #expect(cv_ring_underrun_callbacks(&ring) == 1)

        var maxErr: Float = 0.0
        for j in 0..<(249 * 2) {
            let err = abs(popped[j] - expectedStereo[j])
            if err > maxErr { maxErr = err }
        }
        #expect(maxErr < 1e-6, "NEON vs scalar resample maxErr=\(maxErr)")
        // Shortfall frames 249..255 zero-filled
        for j in (249 * 2)..<(256 * 2) {
            #expect(popped[j] == 0.0)
        }

        // Deinit (munmap) & safe pop after deinit
        cv_ring_deinit(&ring)
        #expect(cv_ring_is_allocated(&ring) == false)
        var afterBuf = [Float](repeating: 1.0, count: 8)
        let afterDeinit = afterBuf.withUnsafeMutableBufferPointer { buf in
            cv_ring_pop_48k_stereo(&ring, buf.baseAddress!, 4)
        }
        #expect(afterDeinit == 0)
        #expect(afterBuf.allSatisfy { $0 == 0.0 })

        // Wrap-around across ring boundary (256-frame ring with 80-sample / 240-frame packets -> wraps every packet!)
        #expect(cv_ring_init(&ring, 256) == true)
        #expect(ring.capacity_frames == 256)
        var sink = [Float](repeating: 0, count: 240 * 2)
        var refWrapPrev: Float = 0.0
        for iter in 0..<250 { // 60,000 stereo frames across 234+ wraps
            let slice80 = Array(mono83[0..<80])
            _ = slice80.withUnsafeBufferPointer { buf in
                cv_ring_push_16k_mono_to_48k_stereo(&ring, buf.baseAddress!, buf.count, 100.0, &written)
            }
            #expect(written == 240)
            let got = sink.withUnsafeMutableBufferPointer { buf in
                cv_ring_pop_48k_stereo(&ring, buf.baseAddress!, 240)
            }
            #expect(got == 240)
            // Spot-check wrap continuity on every iteration
            var wrapMaxErr: Float = 0.0
            for i in 0..<80 {
                let curr = Float(slice80[i]) * scale
                let diff = curr - refWrapPrev
                let s0 = refWrapPrev + diff * (1.0 / 3.0)
                let s1 = refWrapPrev + diff * (2.0 / 3.0)
                let s2 = curr
                refWrapPrev = curr
                let base = i * 6
                wrapMaxErr = max(wrapMaxErr, abs(sink[base + 0] - s0))
                wrapMaxErr = max(wrapMaxErr, abs(sink[base + 1] - s0))
                wrapMaxErr = max(wrapMaxErr, abs(sink[base + 2] - s1))
                wrapMaxErr = max(wrapMaxErr, abs(sink[base + 3] - s1))
                wrapMaxErr = max(wrapMaxErr, abs(sink[base + 4] - s2))
                wrapMaxErr = max(wrapMaxErr, abs(sink[base + 5] - s2))
            }
            #expect(wrapMaxErr < 1e-6, "Wrap iteration \(iter) maxErr=\(wrapMaxErr)")
        }
        #expect(cv_ring_dropped_frames(&ring) == 0)

        // Overflow drop accounting
        let block80 = [Int16](repeating: 3276, count: 80)
        _ = block80.withUnsafeBufferPointer { buf in
            cv_ring_push_16k_mono_to_48k_stereo(&ring, buf.baseAddress!, buf.count, 100.0, &written)
        }
        #expect(written == 240)
        _ = block80.withUnsafeBufferPointer { buf in
            cv_ring_push_16k_mono_to_48k_stereo(&ring, buf.baseAddress!, buf.count, 100.0, &written)
        }
        #expect(written == 16)
        #expect(cv_ring_dropped_frames(&ring) == 224)
        cv_ring_deinit(&ring)
    }

    // MARK: - 100,000-Frame Nanosecond Benchmarks

    @Test("100,000-frame DSP hot-path benchmark: SBC decode, NEON 16k->48k push, and combined BLE packet")
    func dspThroughputBenchmark100k() throws {
        let vectors = try loadVectors()
        let frame = try HexCodec.decode(vectors.single_frame_vectors[1].input_hex)
        let iterations = 100_000

        // 1. Telink-SBC decode benchmark
        var state = cv_sbc_state_t()
        cv_sbc_init(&state)
        var pcm = [Int16](repeating: 0, count: 80)
        var checksum: Int64 = 0

        let t0 = DispatchTime.now().uptimeNanoseconds
        frame.withUnsafeBufferPointer { inBuf in
            pcm.withUnsafeMutableBufferPointer { outBuf in
                let inPtr = inBuf.baseAddress!
                let outPtr = outBuf.baseAddress!
                for _ in 0..<iterations {
                    _ = cv_sbc_decode_frame(&state, inPtr, 20, outPtr)
                    checksum &+= Int64(outPtr[0])
                }
            }
        }
        let sbcElapsedNs = DispatchTime.now().uptimeNanoseconds - t0
        let sbcNsPerFrame = Double(sbcElapsedNs) / Double(iterations)

        // 2. 16k->48k 3x NEON resample + push into mmap SPSC ring benchmark (drain periodically so ring never drops)
        var ring = cv_spsc_ring_t()
        #expect(cv_ring_init(&ring, 16384) == true)
        var drain = [Float](repeating: 0, count: 240 * 32 * 2)
        var peakSum: Float = 0.0
        var written: Int = 0

        let t1 = DispatchTime.now().uptimeNanoseconds
        pcm.withUnsafeBufferPointer { pcmBuf in
            drain.withUnsafeMutableBufferPointer { drainBuf in
                let pcmPtr = pcmBuf.baseAddress!
                let drainPtr = drainBuf.baseAddress!
                for i in 0..<iterations {
                    peakSum += cv_ring_push_16k_mono_to_48k_stereo(&ring, pcmPtr, 80, 100.0, &written)
                    if (i & 31) == 31 {
                        _ = cv_ring_pop_48k_stereo(&ring, drainPtr, 240 * 32)
                    }
                }
            }
        }
        let ringElapsedNs = DispatchTime.now().uptimeNanoseconds - t1
        let ringNsPerPacket = Double(ringElapsedNs) / Double(iterations)

        // Measure pure push without drain amortized (reset ring each 64 iterations outside timer)
        cv_ring_reset(&ring)
        var purePushNs: UInt64 = 0
        let batches = iterations / 64 // 1562 batches * 64 * 240 = 15360 frames < 16384!
        pcm.withUnsafeBufferPointer { pcmBuf in
            let pcmPtr = pcmBuf.baseAddress!
            for _ in 0..<batches {
                cv_ring_reset(&ring)
                let bStart = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<64 {
                    peakSum += cv_ring_push_16k_mono_to_48k_stereo(&ring, pcmPtr, 80, 100.0, &written)
                }
                purePushNs &+= DispatchTime.now().uptimeNanoseconds - bStart
            }
        }
        let purePushNsPerPacket = Double(purePushNs) / Double(batches * 64)

        // 3. Combined end-to-end BLE audio packet DSP hot path: decode 20B SBC -> 16k->48k NEON push
        cv_sbc_init(&state)
        cv_ring_reset(&ring)
        var combinedNs: UInt64 = 0
        frame.withUnsafeBufferPointer { inBuf in
            pcm.withUnsafeMutableBufferPointer { outBuf in
                let inPtr = inBuf.baseAddress!
                let outPtr = outBuf.baseAddress!
                for _ in 0..<batches {
                    cv_ring_reset(&ring)
                    let bStart = DispatchTime.now().uptimeNanoseconds
                    for _ in 0..<64 {
                        _ = cv_sbc_decode_frame(&state, inPtr, 20, outPtr)
                        peakSum += cv_ring_push_16k_mono_to_48k_stereo(&ring, outPtr, 80, 100.0, &written)
                    }
                    combinedNs &+= DispatchTime.now().uptimeNanoseconds - bStart
                }
            }
        }
        let combinedNsPerPacket = Double(combinedNs) / Double(batches * 64)
        cv_ring_deinit(&ring)

        print(String(
            format: "[CCheerVibeDSP 100k Benchmark] SBC decode: %.1f ns/frame | NEON 16k->48k push: %.1f ns/pkt (with pop: %.1f ns/pkt) | End-to-End BLE pkt: %.1f ns/pkt (chk=%lld, peak=%.1f)",
            sbcNsPerFrame, purePushNsPerPacket, ringNsPerPacket, combinedNsPerPacket, checksum, peakSum
        ))
        #expect(sbcNsPerFrame < 100_000.0)
        #expect(purePushNsPerPacket < 50_000.0)
    }

    // MARK: - IOKit Power, Zero-ICU ISO-8601 & libproc Official App Detection

    @Test("ISO-8601 UTC formatting, libproc path classifier, and IOKit power monitor lifecycle")
    func iokitPowerTimestampAndLibproc() {
        var buf = [CChar](repeating: 0, count: 32)
        let n0 = cv_format_iso8601_utc(0, 42, &buf, buf.count)
        #expect(n0 == 24)
        let s0 = String(decoding: buf.prefix(n0).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #expect(s0 == "1970-01-01T00:00:00.042Z")

        let nNow = cv_format_iso8601_utc_now(&buf, buf.count)
        #expect(nNow == 24)
        let sNow = String(decoding: buf.prefix(nNow).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #expect(sNow.hasSuffix("Z") && sNow.contains("T"))

        #expect(cv_is_official_cheervibe_exec_path("/Applications/CheerVibe.app/Contents/MacOS/CheerVibe") == true)
        #expect(cv_is_official_cheervibe_exec_path("/Users/example/.Trash/CheerVibe.app/Contents/MacOS/CheerVibe") == true)
        #expect(cv_is_official_cheervibe_exec_path("/Users/example/.local/bin/cv") == false)
        #expect(cv_is_official_cheervibe_exec_path("/Users/example/.local/bin/cvd") == false)
        #expect(cv_is_official_cheervibe_exec_path("/Users/example/src/cheervibe-cli/.build/release/cvd") == false)

        var pathBuf = [CChar](repeating: 0, count: 1024)
        let foundPID = cv_find_official_cheervibe_pid(&pathBuf, pathBuf.count)
        #expect(foundPID == 0)

        let queue = DispatchQueue(label: "com.cheervibe.test.power")
        let mon = cv_power_monitor_start(queue, { _ in }, nil)
        #expect(mon != nil)
        cv_power_monitor_stop(mon)
    }
}
