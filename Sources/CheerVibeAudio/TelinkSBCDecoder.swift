import CCheerVibeDSP
import Foundation

/// Zero-allocation Telink-SBC decoder backed by C11 `CCheerVibeDSP` (`telink_sbc.c`).
///
/// Characteristics:
/// - Inline 832 B `cv_sbc_state_t` (0 heap allocations in streaming hot path)
/// - Lookup tables reside in read-only `__TEXT,__const`
/// - Bit-exact 0 LSB alignment across all 880 Int16 samples in `docs/sbc-vectors.json` (T01–T07)
/// - Supports 20B bare payloads (including reserved byte0 == `0x9C` and coalesced 40B/60B chunks)
///   and 23B `9C 00 00` / `9C 11 0C` / `9C 21 0C` framed streams
public final class TelinkSBCDecoder: @unchecked Sendable {
    public static let sampleRateHz = Int(CV_SBC_SAMPLE_RATE_HZ)
    public static let channels = 1
    public static let subbands = Int(CV_SBC_SUBBANDS)
    public static let blocksPerFrame = Int(CV_SBC_BLOCKS_PER_FRAME)
    public static let samplesPerFrame = Int(CV_SBC_SAMPLES_PER_FRAME)
    public static let bitpool = Int(CV_SBC_BITPOOL)
    public static let rawPayloadLength = Int(CV_SBC_RAW_PAYLOAD_BYTES)
    public static let framedLength = Int(CV_SBC_FRAMED_BYTES)
    public static let pseudoHeader: [UInt8] = [0x9C, 0x11, 0x0C]

    public static let sbcOffset8: [[Int]] = [
        [-2, 0, 0, 0, 0, 0, 0, 1],
        [-3, 0, 0, 0, 0, 0, 1, 2],
        [-4, 0, 0, 0, 0, 0, 1, 2],
        [-4, 0, 0, 0, 0, 0, 1, 2],
    ]

    private var state = cv_sbc_state_t()

    public init() {
        cv_sbc_init(&state)
    }

    /// Exposed for T07 `post_offset` verification tests.
    public var currentOffsets: [Int] {
        withUnsafeBytes(of: state.offset) { raw in
            let ptr = raw.bindMemory(to: Int32.self)
            return (0..<16).map { Int(ptr[$0]) }
        }
    }

    public func resetFilterState() {
        cv_sbc_reset_filter(&state)
    }

    public func dropPending() {
        cv_sbc_drop_pending(&state)
    }

    // MARK: - Static Inspection Helpers (used by Golden Vector tests)

    public static func normalizeFrame(_ input: [UInt8]) -> [UInt8]? {
        if input.count == framedLength {
            if input[0] == 0x9C && input[1] == 0x00 && input[2] == 0x00 {
                var out = pseudoHeader
                out.append(contentsOf: input[3..<framedLength])
                return out
            }
            if input[0] == 0x9C {
                return input
            }
            return nil
        }
        if input.count == rawPayloadLength {
            var out = pseudoHeader
            out.append(contentsOf: input)
            return out
        }
        return nil
    }

    public static func extractScaleFactors(fromNormalized23 frame: [UInt8]) -> [Int] {
        var sf = [Int](repeating: 0, count: subbands)
        for i in 0..<4 {
            let b = frame[4 + i]
            sf[i * 2] = Int((b >> 4) & 0x0F)
            sf[i * 2 + 1] = Int(b & 0x0F)
        }
        return sf
    }

    public static func allocateBits(scaleFactors sf: [Int], rateIndex: Int = 0, bitpool: Int = TelinkSBCDecoder.bitpool) -> [Int] {
        let offsets = sbcOffset8[min(max(rateIndex, 0), sbcOffset8.count - 1)]
        var bitneed = [Int](repeating: 0, count: subbands)
        var maxBitneed = 0

        for sb in 0..<subbands {
            if sf[sb] == 0 {
                bitneed[sb] = -5
            } else {
                let loudness = sf[sb] - offsets[sb]
                bitneed[sb] = loudness > 0 ? (loudness >> 1) : loudness
            }
            if bitneed[sb] > maxBitneed {
                maxBitneed = bitneed[sb]
            }
        }

        var bitcount = 0
        var slicecount = 0
        var bitslice = maxBitneed + 1
        repeat {
            bitslice -= 1
            bitcount += slicecount
            slicecount = 0
            for sb in 0..<subbands {
                if bitneed[sb] > bitslice + 1 && bitneed[sb] < bitslice + 16 {
                    slicecount += 1
                } else if bitneed[sb] == bitslice + 1 {
                    slicecount += 2
                }
            }
        } while bitcount + slicecount < bitpool

        if bitcount + slicecount == bitpool {
            bitcount += slicecount
            bitslice -= 1
        }

        var bits = [Int](repeating: 0, count: subbands)
        for sb in 0..<subbands {
            if bitneed[sb] < bitslice + 2 {
                bits[sb] = 0
            } else {
                bits[sb] = min(bitneed[sb] - bitslice, 16)
            }
        }

        var sb = 0
        while bitcount < bitpool && sb < subbands {
            if bits[sb] >= 2 && bits[sb] < 16 {
                bits[sb] += 1
                bitcount += 1
            } else if bitneed[sb] == bitslice + 1 && bitpool > bitcount + 1 {
                bits[sb] = 2
                bitcount += 2
            }
            sb += 1
        }

        sb = 0
        while bitcount < bitpool && sb < subbands {
            if bits[sb] < 16 {
                bits[sb] += 1
                bitcount += 1
            }
            sb += 1
        }

        return bits
    }

    // MARK: - Zero-Allocation Hot Path

    /// Feeds raw BLE notification bytes and invokes `onFrame` with a pointer to 80 stack-allocated `Int16` PCM samples
    /// per decoded frame. Performs ZERO heap allocations.
    @discardableResult
    public func feedZeroAlloc(
        _ chunk: UnsafeRawBufferPointer,
        onFrame: (UnsafePointer<Int16>) -> Void
    ) -> Int {
        guard let base = chunk.baseAddress, chunk.count > 0 else { return 0 }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        return withoutActuallyEscaping(onFrame) { escapingCallback in
            var closureBox = escapingCallback
            return withUnsafeMutablePointer(to: &closureBox) { boxPtr in
                let count = cv_sbc_feed_callback(
                    &state,
                    ptr,
                    chunk.count,
                    { pcmPtr, rawCtx in
                        guard let rawCtx else { return }
                        let cb = rawCtx.assumingMemoryBound(to: ((UnsafePointer<Int16>) -> Void).self).pointee
                        cb(pcmPtr)
                    },
                    boxPtr
                )
                return Int(count)
            }
        }
    }

    // MARK: - Convenience Array APIs (for unit tests)

    public func decodeFrame(_ input: [UInt8]) -> [Int16]? {
        var out = [Int16](repeating: 0, count: Self.samplesPerFrame)
        let ok = input.withUnsafeBufferPointer { inBuf -> Bool in
            guard let base = inBuf.baseAddress else { return false }
            return out.withUnsafeMutableBufferPointer { outBuf in
                cv_sbc_decode_frame(&state, base, inBuf.count, outBuf.baseAddress!)
            }
        }
        return ok ? out : nil
    }

    public func decodeFrame(_ data: Data) -> [Int16]? {
        decodeFrame([UInt8](data))
    }

    public func feed(_ chunk: [UInt8]) -> [[Int16]] {
        var results: [[Int16]] = []
        chunk.withUnsafeBytes { raw in
            _ = feedZeroAlloc(raw) { pcmPtr in
                let buf = UnsafeBufferPointer(start: pcmPtr, count: Self.samplesPerFrame)
                results.append(Array(buf))
            }
        }
        return results
    }

    public func feed(_ data: Data) -> [[Int16]] {
        var results: [[Int16]] = []
        data.withUnsafeBytes { raw in
            _ = feedZeroAlloc(raw) { pcmPtr in
                let buf = UnsafeBufferPointer(start: pcmPtr, count: Self.samplesPerFrame)
                results.append(Array(buf))
            }
        }
        return results
    }
}
