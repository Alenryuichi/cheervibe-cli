#ifndef CCHEERVIBE_DSP_H
#define CCHEERVIBE_DSP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <dispatch/dispatch.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Telink-SBC Fixed-Point Decoder (Zero Heap Allocation)

enum {
    CV_SBC_SAMPLE_RATE_HZ     = 16000,
    CV_SBC_SUBBANDS           = 8,
    CV_SBC_BLOCKS_PER_FRAME   = 10,
    CV_SBC_SAMPLES_PER_FRAME  = 80,
    CV_SBC_BITPOOL            = 12,
    CV_SBC_RAW_PAYLOAD_BYTES  = 20,
    CV_SBC_FRAMED_BYTES       = 23,
    CV_SBC_V_BUFFER_LEN       = 170,
    CV_SBC_PENDING_CAP        = 64
};

/// Inline decoder state (< 1 KB, zero heap allocations).
typedef struct {
    int32_t v[CV_SBC_V_BUFFER_LEN];
    int32_t offset[16];
    uint8_t pending[CV_SBC_PENDING_CAP];
    uint8_t last_raw20[CV_SBC_RAW_PAYLOAD_BYTES];
    uint8_t pending_len;
    int8_t  mode; // -1 = undecided, 0 = framed (23B), 1 = bare (20B)
    bool    has_last_raw20;
    uint8_t _reserved;
} cv_sbc_state_t;

typedef void (*cv_sbc_frame_callback_t)(const int16_t pcm[_Nonnull CV_SBC_SAMPLES_PER_FRAME], void * _Nullable ctx);

/// Initializes decoder state (filterbank + framing state).
void cv_sbc_init(cv_sbc_state_t * _Nonnull state);

/// Resets synthesis V-buffer and offsets without clearing framing state.
void cv_sbc_reset_filter(cv_sbc_state_t * _Nonnull state);

/// Clears framing buffer, stream mode, dedup cache, and resets filterbank state.
void cv_sbc_drop_pending(cv_sbc_state_t * _Nonnull state);

/// Decodes one 20-byte bare payload or 23-byte framed Telink-SBC packet directly into `out_pcm[80]`.
/// Returns true on success, false if `input_len` or sync header is invalid.
bool cv_sbc_decode_frame(
    cv_sbc_state_t * _Nonnull state,
    const uint8_t * _Nonnull input,
    size_t input_len,
    int16_t out_pcm[_Nonnull CV_SBC_SAMPLES_PER_FRAME]
);

/// Feeds an arbitrary BLE audio notification chunk (20B bare incl. 0x9C byte0, 40B/60B coalesced,
/// or 23B `9C 00 00`/`9C 11 0C`/`9C 21 0C` framed) and writes up to `max_frames` decoded 80-sample
/// frames consecutively into `out_pcm` (`max_frames * 80` int16_t elements).
/// Returns number of decoded frames written.
size_t cv_sbc_feed_and_decode(
    cv_sbc_state_t * _Nonnull state,
    const uint8_t * _Nonnull chunk,
    size_t chunk_len,
    int16_t * _Nonnull out_pcm,
    size_t max_frames
);

/// Streaming callback variant: decodes each frame onto an internal 160B stack buffer and invokes `on_frame`.
/// Handles arbitrarily large coalesced chunks with zero heap allocations.
size_t cv_sbc_feed_callback(
    cv_sbc_state_t * _Nonnull state,
    const uint8_t * _Nonnull chunk,
    size_t chunk_len,
    cv_sbc_frame_callback_t _Nonnull on_frame,
    void * _Nullable ctx
);

// MARK: - Lock-Free SPSC Audio Ring Buffer (mmap/munmap Backed)

enum {
    CV_RING_DEFAULT_CAPACITY_FRAMES = 16384, // 16384 stereo Float32 frames = 128 KB (341 ms @ 48 kHz)
    CV_RING_CHANNELS                = 2,
    CV_RING_UPSAMPLE_FACTOR         = 3      // 16 kHz -> 48 kHz
};

/// Inline SPSC ring control block (uses mmap(MAP_ANON)/munmap for backing pages, zero malloc).
typedef struct {
    float   * _Nullable storage;
    size_t   storage_bytes;
    uint32_t capacity_frames;
    uint32_t mask;
    uint32_t write_pos;
    uint32_t read_pos;
    uint64_t dropped_frames;
    uint64_t underrun_callbacks;
    float    last_mono_sample;
    uint32_t _pad;
} cv_spsc_ring_t;

/// Allocates backing pages via `mmap(MAP_ANON)`. `capacity_frames == 0` uses 16384 (128 KB).
/// Non-power-of-two values are rounded up to the next power of two. Returns true on success.
bool cv_ring_init(cv_spsc_ring_t * _Nonnull ring, uint32_t capacity_frames);

/// Releases backing pages immediately to kernel VM via `munmap()` and nulls `storage`.
void cv_ring_deinit(cv_spsc_ring_t * _Nonnull ring);

/// Returns true if `storage` is currently mapped.
bool cv_ring_is_allocated(const cv_spsc_ring_t * _Nonnull ring);

/// Resets indices and interpolation state (call only when IOProc consumer is stopped).
void cv_ring_reset(cv_spsc_ring_t * _Nonnull ring);

/// Wait-free 16 kHz Mono Int16 -> 48 kHz Stereo Interleaved Float32 3x linear-interpolation direct push.
/// Writes directly into the mmap ring buffer with zero intermediate allocations.
/// Returns the peak absolute amplitude in `[0.0, 1.0]` of the pushed mono samples.
/// If `out_written_frames` is non-NULL, receives the number of stereo frames actually written.
float cv_ring_push_16k_mono_to_48k_stereo(
    cv_spsc_ring_t * _Nonnull ring,
    const int16_t * _Nonnull mono_samples,
    size_t sample_count,
    float gain_percent,
    size_t * _Nullable out_written_frames
);

/// Direct interleaved 48 kHz stereo Float32 push (`frame_count * 2` floats). Returns frames written.
size_t cv_ring_push_48k_stereo(
    cv_spsc_ring_t * _Nonnull ring,
    const float * _Nonnull stereo_frames,
    size_t frame_count
);

/// CoreAudio IOProc real-time-safe wait-free read (zero locks, zero allocations, zero syscalls).
/// Copies up to `frame_count` stereo frames into `out_stereo` and zero-fills any shortfall.
/// Returns the number of non-silent frames copied.
size_t cv_ring_pop_48k_stereo(
    cv_spsc_ring_t * _Nonnull ring,
    float * _Nonnull out_stereo,
    size_t frame_count
);

uint32_t cv_ring_available_frames(const cv_spsc_ring_t * _Nonnull ring);
uint64_t cv_ring_dropped_frames(const cv_spsc_ring_t * _Nonnull ring);
uint64_t cv_ring_underrun_callbacks(const cv_spsc_ring_t * _Nonnull ring);

// MARK: - Pure-C IOKit Power Monitor, Zero-ICU Timestamps & libproc App Check

typedef struct cv_power_monitor cv_power_monitor_t;
typedef void (*cv_power_wake_callback_t)(void * _Nullable context);

/// Registers an IOKit system sleep/wake monitor on `queue` (replaces AppKit/NSWorkspace).
/// Automatically acknowledges `kIOMessageCanSystemSleep` / `kIOMessageSystemWillSleep`
/// and invokes `on_wake` on `kIOMessageSystemHasPoweredOn`.
cv_power_monitor_t * _Nullable cv_power_monitor_start(
    dispatch_queue_t _Nonnull queue,
    cv_power_wake_callback_t _Nonnull on_wake,
    void * _Nullable context
);

/// Deregisters and destroys the IOKit power monitor.
void cv_power_monitor_stop(cv_power_monitor_t * _Nullable monitor);

/// Formats current UTC time as `YYYY-MM-DDTHH:MM:SS.mmmZ` (24 chars + NUL) via `gmtime_r` + `snprintf`.
/// Zero heap allocations, zero ICU initialization. `buf_size` must be >= 25.
size_t cv_format_iso8601_utc_now(char * _Nonnull buf, size_t buf_size);

/// Deterministic variant formatting an explicit Unix epoch timestamp (seconds + milliseconds).
size_t cv_format_iso8601_utc(int64_t epoch_sec, int32_t millis, char * _Nonnull buf, size_t buf_size);

/// Scans running macOS processes via `libproc` (`proc_listallpids` + `proc_pidpath`) to detect
/// official `CheerVibe.app` while excluding `cv`, `cvd`, and the current PID.
/// Returns matching PID (> 0) if running, or 0 if not found.
int32_t cv_find_official_cheervibe_pid(char * _Nullable out_path, size_t out_path_size);

/// Pure path classifier used by `cv_find_official_cheervibe_pid` (exposed for unit tests).
bool cv_is_official_cheervibe_exec_path(const char * _Nullable path);

#ifdef __cplusplus
}
#endif

#endif // CCHEERVIBE_DSP_H
