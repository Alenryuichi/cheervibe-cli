import CheerVibeAudio
import CheerVibeWire
import Foundation
import Testing

// MARK: - JSON Vector Models for `docs/sbc-vectors.json`

private struct SBCVectorsFile: Decodable {
    let schemaVersion: Int
    let singleFrameVectors: [SBCSingleVector]
    let multiframeStatefulSequence: SBCMultiframeSequence

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case singleFrameVectors = "single_frame_vectors"
        case multiframeStatefulSequence = "multiframe_stateful_sequence"
    }
}

private struct SBCSingleVector: Decodable {
    let id: String
    let inputLen: Int
    let inputHex: String
    let normalizedHex: String
    let scaleFactors: [Int]
    let allocatedBits: [Int]
    let pcmInt16: [Int16]
    let pcmMin: Int16
    let pcmMax: Int16

    enum CodingKeys: String, CodingKey {
        case id
        case inputLen = "input_len"
        case inputHex = "input_hex"
        case normalizedHex = "normalized_hex"
        case scaleFactors = "scale_factors"
        case allocatedBits = "allocated_bits"
        case pcmInt16 = "pcm_int16"
        case pcmMin = "pcm_min"
        case pcmMax = "pcm_max"
    }
}

private struct SBCMultiframeSequence: Decodable {
    let id: String
    let frames: [SBCMultiframeItem]
}

private struct SBCMultiframeItem: Decodable {
    let frameIndex: Int
    let inputLen: Int
    let inputHex: String
    let normalizedHex: String
    let scaleFactors: [Int]
    let allocatedBits: [Int]
    let pcmInt16: [Int16]
    let pcmMin: Int16
    let pcmMax: Int16
    let postOffset: [Int]

    enum CodingKeys: String, CodingKey {
        case frameIndex = "frame_index"
        case inputLen = "input_len"
        case inputHex = "input_hex"
        case normalizedHex = "normalized_hex"
        case scaleFactors = "scale_factors"
        case allocatedBits = "allocated_bits"
        case pcmInt16 = "pcm_int16"
        case pcmMin = "pcm_min"
        case pcmMax = "pcm_max"
        case postOffset = "post_offset"
    }
}

private func loadSBCVectorsFile() throws -> SBCVectorsFile {
    // Navigate from `Tests/CheerVibeAudioTests/TelinkSBCDecoderTests.swift` -> repo root -> `docs/sbc-vectors.json`
    let thisFile = URL(fileURLWithPath: #filePath)
    let repoRoot = thisFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let vectorsURL = repoRoot.appendingPathComponent("docs/sbc-vectors.json")
    let data = try Data(contentsOf: vectorsURL)
    return try JSONDecoder().decode(SBCVectorsFile.self, from: data)
}

@Suite("Telink-SBC Golden Vector Bit-Exact Verification (T01-T07, 880 Samples)")
struct TelinkSBCDecoderTests {

    @Test("T01-T06 single-frame vectors match 480/480 Int16 samples with 0 LSB error")
    func singleFrameGoldenVectors() throws {
        let vectors = try loadSBCVectorsFile()
        #expect(vectors.singleFrameVectors.count == 6)

        var totalSamplesChecked = 0
        for vec in vectors.singleFrameVectors {
            let inputBytes = try HexCodec.decode(vec.inputHex)
            let expectedNorm = try HexCodec.decode(vec.normalizedHex)
            #expect(inputBytes.count == vec.inputLen, "Length mismatch for \(vec.id)")

            let normalized = try #require(TelinkSBCDecoder.normalizeFrame(inputBytes), "normalizeFrame failed for \(vec.id)")
            #expect(normalized == expectedNorm, "Normalized frame mismatch for \(vec.id)")

            let sf = TelinkSBCDecoder.extractScaleFactors(fromNormalized23: normalized)
            #expect(sf == vec.scaleFactors, "Scale factors mismatch for \(vec.id)")

            let bits = TelinkSBCDecoder.allocateBits(scaleFactors: sf)
            #expect(bits == vec.allocatedBits, "Allocated bits mismatch for \(vec.id)")

            let decoder = TelinkSBCDecoder()
            let pcm = try #require(decoder.decodeFrame(inputBytes), "decodeFrame failed for \(vec.id)")
            #expect(pcm.count == 80, "Expected 80 samples for \(vec.id)")
            #expect(pcm == vec.pcmInt16, "Bit-exact PCM mismatch for \(vec.id)")
            #expect(pcm.min() == vec.pcmMin, "pcm_min mismatch for \(vec.id)")
            #expect(pcm.max() == vec.pcmMax, "pcm_max mismatch for \(vec.id)")

            totalSamplesChecked += pcm.count
        }
        #expect(totalSamplesChecked == 480)
    }

    @Test("T07 5-frame stateful sequence matches 400/400 Int16 samples and ring-buffer offsets with 0 LSB error")
    func multiframeStatefulSequence() throws {
        let vectors = try loadSBCVectorsFile()
        let seq = vectors.multiframeStatefulSequence
        #expect(seq.frames.count == 5)

        let decoder = TelinkSBCDecoder()
        var totalSamplesChecked = 0

        for item in seq.frames {
            let inputBytes = try HexCodec.decode(item.inputHex)
            let pcm = try #require(decoder.decodeFrame(inputBytes), "T07 frame \(item.frameIndex) decode failed")
            #expect(pcm.count == 80)
            #expect(pcm == item.pcmInt16, "T07 frame \(item.frameIndex) PCM mismatch")
            #expect(pcm.min() == item.pcmMin, "T07 frame \(item.frameIndex) pcm_min mismatch")
            #expect(pcm.max() == item.pcmMax, "T07 frame \(item.frameIndex) pcm_max mismatch")
            #expect(decoder.currentOffsets == item.postOffset, "T07 frame \(item.frameIndex) post_offset mismatch")
            totalSamplesChecked += pcm.count
        }
        #expect(totalSamplesChecked == 400)
    }

    @Test("Stream deframer handles 20B dedup, fragmented/coalesced 23B 9C0000 frames, and dropPending()")
    func streamDeframerBehavior() throws {
        let vectors = try loadSBCVectorsFile()
        let t02 = try #require(vectors.singleFrameVectors.first { $0.id == "T02_typical_voice_20b" })
        let t06 = try #require(vectors.singleFrameVectors.first { $0.id == "T06_framed_23b_9c0000_header" })

        let raw20 = try HexCodec.decode(t02.inputHex)
        let framed23 = try HexCodec.decode(t06.inputHex)

        // 1. Bare 20B packet + consecutive duplicate suppression
        let decoder = TelinkSBCDecoder()
        let first = decoder.feed(raw20)
        #expect(first.count == 1)
        #expect(first[0] == t02.pcmInt16)

        let duplicate = decoder.feed(raw20)
        #expect(duplicate.isEmpty, "Consecutive identical 20B BLE retransmission should be suppressed")

        // 2. dropPending() resets synthesis state & dedup cache so next T06 produces identical first-frame PCM
        decoder.dropPending()

        // Feed fragmented 23B packet split into 10B + 13B with 2 junk leading bytes
        var part1: [UInt8] = [0xAA, 0xBB]
        part1.append(contentsOf: framed23[0..<10])
        let part2 = Array(framed23[10..<23])

        #expect(decoder.feed(part1).isEmpty)
        let reassembled = decoder.feed(part2)
        #expect(reassembled.count == 1)
        #expect(reassembled[0] == t06.pcmInt16)

        // 3. Coalesced two 23B packets in one notification
        decoder.dropPending()
        let coalesced = framed23 + framed23
        let twoFrames = decoder.feed(coalesced)
        #expect(twoFrames.count == 2)
        #expect(twoFrames[0] == t06.pcmInt16)

        // 4. Bare 20B stream MUST NOT stall when reserved byte 0 happens to be 0x9C or when BLE coalesces 40B (2x20B)!
        decoder.dropPending()
        var raw20StartingWith9C = raw20
        raw20StartingWith9C[0] = 0x9C
        let normalFirst = decoder.feed(raw20)
        #expect(normalFirst.count == 1)
        let with9C = decoder.feed(raw20StartingWith9C)
        #expect(with9C.count == 1, "Bare 20B frame with byte[0]==0x9C must decode cleanly without poisoning stream")
        let after9C = decoder.feed(raw20)
        #expect(after9C.count == 1, "Subsequent bare 20B frame after 0x9C byte[0] must still decode")
        let coalescedBare40 = raw20 + raw20StartingWith9C
        #expect(decoder.feed(coalescedBare40).count == 2, "Coalesced 40B bare notification must slice into 2 frames")
    }
}
