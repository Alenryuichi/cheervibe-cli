#include "CCheerVibeDSP.h"

#include <math.h>
#include <string.h>
#include <sys/mman.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

_Static_assert(__atomic_always_lock_free(sizeof(uint32_t), 0), "uint32_t atomics must be lock-free");
_Static_assert(__atomic_always_lock_free(sizeof(uint64_t), 0), "uint64_t atomics must be lock-free");

static uint32_t next_power_of_two(uint32_t v) {
    if (v == 0) return CV_RING_DEFAULT_CAPACITY_FRAMES;
    if (v < 256) return 256;
    v--;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    return v + 1;
}

bool cv_ring_init(cv_spsc_ring_t *ring, uint32_t capacity_frames) {
    memset(ring, 0, sizeof(*ring));
    uint32_t cap = next_power_of_two(capacity_frames);
    size_t bytes = (size_t)cap * (size_t)CV_RING_CHANNELS * sizeof(float);

    void *mem = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) {
        return false;
    }

    ring->storage = (float *)mem;
    ring->storage_bytes = bytes;
    ring->capacity_frames = cap;
    ring->mask = cap - 1U;
    __atomic_store_n(&ring->write_pos, 0U, __ATOMIC_RELAXED);
    __atomic_store_n(&ring->read_pos, 0U, __ATOMIC_RELAXED);
    __atomic_store_n(&ring->dropped_frames, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&ring->underrun_callbacks, 0ULL, __ATOMIC_RELAXED);
    ring->last_mono_sample = 0.0f;
    return true;
}

void cv_ring_deinit(cv_spsc_ring_t *ring) {
    if (ring->storage != NULL && ring->storage_bytes > 0) {
        (void)munmap(ring->storage, ring->storage_bytes);
    }
    ring->storage = NULL;
    ring->storage_bytes = 0;
    ring->capacity_frames = 0;
    ring->mask = 0;
    __atomic_store_n(&ring->write_pos, 0U, __ATOMIC_RELAXED);
    __atomic_store_n(&ring->read_pos, 0U, __ATOMIC_RELAXED);
    ring->last_mono_sample = 0.0f;
}

bool cv_ring_is_allocated(const cv_spsc_ring_t *ring) {
    return ring->storage != NULL && ring->capacity_frames > 0;
}

void cv_ring_reset(cv_spsc_ring_t *ring) {
    __atomic_store_n(&ring->write_pos, 0U, __ATOMIC_RELAXED);
    __atomic_store_n(&ring->read_pos, 0U, __ATOMIC_RELAXED);
    ring->last_mono_sample = 0.0f;
}

float cv_ring_push_16k_mono_to_48k_stereo(
    cv_spsc_ring_t * restrict ring,
    const int16_t * restrict mono_samples,
    size_t sample_count,
    float gain_percent,
    size_t * restrict out_written_frames
) {
    if (out_written_frames != NULL) {
        *out_written_frames = 0;
    }
    float * restrict storage = ring->storage;
    if (__builtin_expect(storage == NULL || sample_count == 0, 0)) {
        return 0.0f;
    }

    const uint32_t cap = ring->capacity_frames;
    const uint32_t mask = ring->mask;

    uint32_t w = __atomic_load_n(&ring->write_pos, __ATOMIC_RELAXED);
    const uint32_t r = __atomic_load_n(&ring->read_pos, __ATOMIC_ACQUIRE);
    uint32_t free_frames = cap - (w - r);

    const float scale = (gain_percent / 100.0f) * (1.0f / 32768.0f);
    const float one_third = 1.0f / 3.0f;
    const float two_thirds = 2.0f / 3.0f;

    float prev = ring->last_mono_sample;
    float peak = 0.0f;
    size_t written = 0;
    uint64_t dropped = 0;
    size_t i = 0;

#if defined(__aarch64__)
    const float32x4_t v_scale      = vdupq_n_f32(scale);
    const float32x4_t v_neg_one    = vdupq_n_f32(-1.0f);
    const float32x4_t v_pos_one    = vdupq_n_f32( 1.0f);
    const float32x4_t v_one_third  = vdupq_n_f32(one_third);
    const float32x4_t v_two_thirds = vdupq_n_f32(two_thirds);
    float32x4_t v_peak             = vdupq_n_f32(0.0f);
    float32x4_t v_prev_holder      = vdupq_n_f32(prev);

    // NEON 4-mono-sample -> 12-stereo-frame (24 floats) vectorized loop.
    // Runs without wrap checks for the entire contiguous span before the ring end,
    // and can execute a second contiguous segment immediately after wrapping.
    while (i + 4 <= sample_count && free_frames >= 12U) {
        uint32_t w_idx = w & mask;
        uint32_t contig_frames = cap - w_idx;
        uint32_t max_frames = contig_frames < free_frames ? contig_frames : free_frames;
        size_t max_quads = (size_t)(max_frames / 12U);
        size_t rem_quads = (sample_count - i) >> 2;
        size_t quads = max_quads < rem_quads ? max_quads : rem_quads;

        if (__builtin_expect(quads == 0, 0)) {
            // Crossing the ring end boundary: handle 1..3 mono samples via scalar wrap below, then resume NEON!
            break;
        }

        uint64_t * restrict dst64 = (uint64_t *)(storage + (size_t)w_idx * 2U);

        for (size_t q = 0; q < quads; q++) {
            int16x4_t raw16 = vld1_s16(mono_samples + i);
            float32x4_t curr = vmulq_f32(vcvtq_f32_s32(vmovl_s16(raw16)), v_scale);
            curr = vminq_f32(vmaxq_f32(curr, v_neg_one), v_pos_one);
            v_peak = vmaxq_f32(v_peak, vabsq_f32(curr));

            float32x4_t prev_v = vextq_f32(v_prev_holder, curr, 3);
            v_prev_holder = curr;

            float32x4_t diff = vsubq_f32(curr, prev_v);
            float32x4_t s0 = vfmaq_f32(prev_v, diff, v_one_third);
            float32x4_t s1 = vfmaq_f32(prev_v, diff, v_two_thirds);

            // Duplicate each mono sample into a 64-bit stereo (L, R) frame, then interleave [s0, s1, curr]
            // directly in time order with two single-instruction `st3.2d` stores!
            uint64x2x3_t lo_frames;
            lo_frames.val[0] = vreinterpretq_u64_f32(vzip1q_f32(s0, s0));
            lo_frames.val[1] = vreinterpretq_u64_f32(vzip1q_f32(s1, s1));
            lo_frames.val[2] = vreinterpretq_u64_f32(vzip1q_f32(curr, curr));
            vst3q_u64(dst64, lo_frames);

            uint64x2x3_t hi_frames;
            hi_frames.val[0] = vreinterpretq_u64_f32(vzip2q_f32(s0, s0));
            hi_frames.val[1] = vreinterpretq_u64_f32(vzip2q_f32(s1, s1));
            hi_frames.val[2] = vreinterpretq_u64_f32(vzip2q_f32(curr, curr));
            vst3q_u64(dst64 + 6, hi_frames);

            dst64 += 12;
            i += 4;
        }

        uint32_t frames_pushed = (uint32_t)(quads * 12U);
        w += frames_pushed;
        free_frames -= frames_pushed;
        written += (size_t)frames_pushed;

        // If we stopped solely because we approached the wrap boundary (contig < 12), bridge the wrap
        // with <= 4 scalar samples so the next iteration resumes the NEON loop on the wrapped segment!
        if (__builtin_expect(i + 4 <= sample_count && free_frames >= 12U && (cap - (w & mask)) < 12U, 0)) {
            prev = vgetq_lane_f32(v_prev_holder, 3);
            while (i < sample_count && (cap - (w & mask)) < 12U && free_frames >= 3U) {
                float curr_s = (float)mono_samples[i++] * scale;
                if (curr_s > 1.0f) curr_s = 1.0f;
                else if (curr_s < -1.0f) curr_s = -1.0f;
                float a = fabsf(curr_s);
                if (a > peak) peak = a;

                const float d = curr_s - prev;
                const float f0 = prev + d * one_third;
                const float f1 = prev + d * two_thirds;
                const float f2 = curr_s;
                prev = curr_s;

                size_t idx0 = (size_t)(w & mask) * 2U;
                storage[idx0] = f0; storage[idx0 + 1] = f0; w++;
                size_t idx1 = (size_t)(w & mask) * 2U;
                storage[idx1] = f1; storage[idx1 + 1] = f1; w++;
                size_t idx2 = (size_t)(w & mask) * 2U;
                storage[idx2] = f2; storage[idx2 + 1] = f2; w++;
                free_frames -= 3U;
                written += 3U;
            }
            v_prev_holder = vdupq_n_f32(prev);
        }
    }

    float neon_peak = vmaxvq_f32(v_peak);
    if (neon_peak > peak) peak = neon_peak;
    prev = vgetq_lane_f32(v_prev_holder, 3);
#endif

    // Scalar tail for remaining <4 samples, wrap edge, or near-full overflow handling.
    for (; i < sample_count; i++) {
        float curr = (float)mono_samples[i] * scale;
        if (curr > 1.0f) curr = 1.0f;
        else if (curr < -1.0f) curr = -1.0f;

        float abs_curr = fabsf(curr);
        if (abs_curr > peak) peak = abs_curr;

        const float diff = curr - prev;
        const float s0 = prev + diff * one_third;
        const float s1 = prev + diff * two_thirds;
        const float s2 = curr;
        prev = curr;

        if (__builtin_expect(free_frames >= 3U, 1)) {
            size_t idx0 = (size_t)(w & mask) * 2U;
            storage[idx0]     = s0;
            storage[idx0 + 1] = s0;
            w++;

            size_t idx1 = (size_t)(w & mask) * 2U;
            storage[idx1]     = s1;
            storage[idx1 + 1] = s1;
            w++;

            size_t idx2 = (size_t)(w & mask) * 2U;
            storage[idx2]     = s2;
            storage[idx2 + 1] = s2;
            w++;

            free_frames -= 3U;
            written += 3U;
        } else {
            const float vals[3] = { s0, s1, s2 };
            for (int k = 0; k < 3; k++) {
                if (free_frames > 0U) {
                    size_t idx = (size_t)(w & mask) * 2U;
                    storage[idx]     = vals[k];
                    storage[idx + 1] = vals[k];
                    w++;
                    free_frames -= 1U;
                    written += 1U;
                } else {
                    dropped += 1ULL;
                }
            }
        }
    }

    ring->last_mono_sample = prev;
    __atomic_store_n(&ring->write_pos, w, __ATOMIC_RELEASE);
    if (__builtin_expect(dropped > 0ULL, 0)) {
        (void)__atomic_fetch_add(&ring->dropped_frames, dropped, __ATOMIC_RELAXED);
    }
    if (out_written_frames != NULL) {
        *out_written_frames = written;
    }
    return peak;
}

size_t cv_ring_push_48k_stereo(
    cv_spsc_ring_t * restrict ring,
    const float * restrict stereo_frames,
    size_t frame_count
) {
    if (__builtin_expect(ring->storage == NULL || frame_count == 0, 0)) {
        return 0;
    }

    const uint32_t cap = ring->capacity_frames;
    const uint32_t mask = ring->mask;
    uint32_t w = __atomic_load_n(&ring->write_pos, __ATOMIC_RELAXED);
    const uint32_t r = __atomic_load_n(&ring->read_pos, __ATOMIC_ACQUIRE);
    const uint32_t free_frames = cap - (w - r);

    const size_t to_write = frame_count < (size_t)free_frames ? frame_count : (size_t)free_frames;
    const uint64_t dropped = (uint64_t)(frame_count - to_write);

    const uint32_t w_idx = w & mask;
    const size_t first = (size_t)(cap - w_idx);
    if (__builtin_expect(to_write <= first, 1)) {
        memcpy(
            ring->storage + (size_t)w_idx * CV_RING_CHANNELS,
            stereo_frames,
            to_write * CV_RING_CHANNELS * sizeof(float)
        );
    } else {
        memcpy(
            ring->storage + (size_t)w_idx * CV_RING_CHANNELS,
            stereo_frames,
            first * CV_RING_CHANNELS * sizeof(float)
        );
        memcpy(
            ring->storage,
            stereo_frames + first * CV_RING_CHANNELS,
            (to_write - first) * CV_RING_CHANNELS * sizeof(float)
        );
    }

    __atomic_store_n(&ring->write_pos, w + (uint32_t)to_write, __ATOMIC_RELEASE);
    if (__builtin_expect(dropped > 0ULL, 0)) {
        (void)__atomic_fetch_add(&ring->dropped_frames, dropped, __ATOMIC_RELAXED);
    }
    return to_write;
}

size_t cv_ring_pop_48k_stereo(
    cv_spsc_ring_t * restrict ring,
    float * restrict out_stereo,
    size_t frame_count
) {
    if (__builtin_expect(frame_count == 0, 0)) return 0;

    float * restrict storage = ring->storage;
    if (__builtin_expect(storage == NULL || ring->capacity_frames == 0, 0)) {
        memset(out_stereo, 0, frame_count * CV_RING_CHANNELS * sizeof(float));
        return 0;
    }

    const uint32_t cap = ring->capacity_frames;
    const uint32_t mask = ring->mask;
    const uint32_t r = __atomic_load_n(&ring->read_pos, __ATOMIC_RELAXED);
    const uint32_t w = __atomic_load_n(&ring->write_pos, __ATOMIC_ACQUIRE);
    const uint32_t avail = w - r;

    if (__builtin_expect(avail == 0U, 0)) {
        memset(out_stereo, 0, frame_count * CV_RING_CHANNELS * sizeof(float));
        (void)__atomic_fetch_add(&ring->underrun_callbacks, 1ULL, __ATOMIC_RELAXED);
        return 0;
    }

    const size_t to_read = frame_count < (size_t)avail ? frame_count : (size_t)avail;
    const uint32_t r_idx = r & mask;
    const size_t first = (size_t)(cap - r_idx);

    if (__builtin_expect(to_read <= first, 1)) {
        memcpy(
            out_stereo,
            storage + (size_t)r_idx * CV_RING_CHANNELS,
            to_read * CV_RING_CHANNELS * sizeof(float)
        );
    } else {
        memcpy(
            out_stereo,
            storage + (size_t)r_idx * CV_RING_CHANNELS,
            first * CV_RING_CHANNELS * sizeof(float)
        );
        memcpy(
            out_stereo + first * CV_RING_CHANNELS,
            storage,
            (to_read - first) * CV_RING_CHANNELS * sizeof(float)
        );
    }

    __atomic_store_n(&ring->read_pos, r + (uint32_t)to_read, __ATOMIC_RELEASE);

    if (__builtin_expect(to_read < frame_count, 0)) {
        memset(
            out_stereo + to_read * CV_RING_CHANNELS,
            0,
            (frame_count - to_read) * CV_RING_CHANNELS * sizeof(float)
        );
        (void)__atomic_fetch_add(&ring->underrun_callbacks, 1ULL, __ATOMIC_RELAXED);
    }

    return to_read;
}

uint32_t cv_ring_available_frames(const cv_spsc_ring_t *ring) {
    if (ring->storage == NULL) return 0;
    uint32_t w = __atomic_load_n(&ring->write_pos, __ATOMIC_ACQUIRE);
    uint32_t r = __atomic_load_n(&ring->read_pos, __ATOMIC_ACQUIRE);
    return w - r;
}

uint64_t cv_ring_dropped_frames(const cv_spsc_ring_t *ring) {
    return __atomic_load_n(&ring->dropped_frames, __ATOMIC_RELAXED);
}

uint64_t cv_ring_underrun_callbacks(const cv_spsc_ring_t *ring) {
    return __atomic_load_n(&ring->underrun_callbacks, __ATOMIC_RELAXED);
}
