import CCheerVibeDSP
import Darwin
import Foundation

/// Wait-free SPSC stereo Float32 ring buffer backed by C11 `CCheerVibeDSP` (`mmap(MAP_ANON)` / `munmap()`).
///
/// Key memory & real-time guarantees:
/// - Backing buffer (`16384` stereo frames = 128 KB by default) is allocated via `mmap(MAP_ANON)` on demand
///   and immediately returned to kernel VM via `munmap()` when `deallocate()` is called (0 KB idle footprint,
///   zero `DefaultMallocZone` fragmentation).
/// - CoreAudio IOProc reads via wait-free `cv_ring_pop_48k_stereo` (zero locks, zero allocations, zero ObjC).
/// - 16 kHz Mono `Int16` -> 48 kHz Stereo `Float32` 3x linear interpolation writes directly into the ring buffer.
public final class AudioRingBuffer: @unchecked Sendable {
    public static let defaultCapacityFrames = Int(CV_RING_DEFAULT_CAPACITY_FRAMES) // 16384 frames = 128 KB
    public static let channels = Int(CV_RING_CHANNELS)
    public static let upsampleFactor = Int(CV_RING_UPSAMPLE_FACTOR)

    public let capacityFrames: Int
    private let ringPtr: UnsafeMutablePointer<cv_spsc_ring_t>

    public init(
        capacityFrames: Int = AudioRingBuffer.defaultCapacityFrames,
        allocateImmediately: Bool = true
    ) {
        precondition(capacityFrames > 0, "capacityFrames must be positive")
        self.capacityFrames = capacityFrames
        self.ringPtr = UnsafeMutablePointer<cv_spsc_ring_t>.allocate(capacity: 1)
        self.ringPtr.initialize(to: cv_spsc_ring_t())
        if allocateImmediately {
            _ = cv_ring_init(ringPtr, UInt32(capacityFrames))
        }
    }

    deinit {
        cv_ring_deinit(ringPtr)
        ringPtr.deinitialize(count: 1)
        ringPtr.deallocate()
    }

    /// Raw pointer to `cv_spsc_ring_t` for zero-overhead CoreAudio C IOProc callbacks.
    public var rawRingPointer: UnsafeMutablePointer<cv_spsc_ring_t> {
        ringPtr
    }

    public var isAllocated: Bool {
        cv_ring_is_allocated(ringPtr)
    }

    /// Allocates backing pages via `mmap(MAP_ANON)` if not already mapped.
    /// Does not mutate consumer `read_pos` when already allocated (safe for live IOProc in holdMode).
    @discardableResult
    public func allocate() -> Bool {
        if cv_ring_is_allocated(ringPtr) {
            return true
        }
        return cv_ring_init(ringPtr, UInt32(capacityFrames))
    }

    /// Immediately unmaps backing pages via `munmap()` (returns physical pages to macOS VM).
    public func deallocate() {
        cv_ring_deinit(ringPtr)
    }

    public func reset() {
        cv_ring_reset(ringPtr)
    }

    public var availableFrames: Int {
        Int(cv_ring_available_frames(ringPtr))
    }

    public var droppedFrames: UInt64 {
        cv_ring_dropped_frames(ringPtr)
    }

    public var underrunCallbacks: UInt64 {
        cv_ring_underrun_callbacks(ringPtr)
    }

    /// Zero-allocation 16 kHz Mono `Int16` -> 48 kHz Stereo `Float32` 3x linear-interpolation direct push.
    /// Returns `(writtenFrames, peakAmplitude)` with `peakAmplitude` in `[0.0, 1.0]`.
    @discardableResult
    public func writeMono16k(
        _ samples: UnsafePointer<Int16>,
        count: Int,
        gainPercent: Float = 100.0
    ) -> (writtenFrames: Int, peak: Float) {
        var written: Int = 0
        let peak = cv_ring_push_16k_mono_to_48k_stereo(ringPtr, samples, count, gainPercent, &written)
        return (written, peak)
    }

    @discardableResult
    public func writeMono16k(_ samples: [Int16], gainPercent: Float = 100.0) -> Int {
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress, !buf.isEmpty else { return 0 }
            var written: Int = 0
            _ = cv_ring_push_16k_mono_to_48k_stereo(ringPtr, base, buf.count, gainPercent, &written)
            return written
        }
    }

    @discardableResult
    public func writeStereo48k(_ frames: [Float]) -> Int {
        let frameCount = frames.count / Self.channels
        guard frameCount > 0 else { return 0 }
        return frames.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return Int(cv_ring_push_48k_stereo(ringPtr, base, frameCount))
        }
    }

    /// Real-time-safe wait-free read for CoreAudio IOProc callback (zero locks, zero allocations).
    @discardableResult
    public func readStereo48k(
        into output: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        Int(cv_ring_pop_48k_stereo(ringPtr, output, frameCount))
    }
}
