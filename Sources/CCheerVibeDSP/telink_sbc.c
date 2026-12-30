#include "CCheerVibeDSP.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

_Static_assert(sizeof(cv_sbc_state_t) < 2048, "cv_sbc_state_t must stay compact (< 2 KB)");

// MARK: - Read-Only Constant Tables (__TEXT,__const)

static const int8_t SBC_OFFSET8[4][8] = {
    { -2, 0, 0, 0, 0, 0, 0, 1 },
    { -3, 0, 0, 0, 0, 0, 1, 2 },
    { -4, 0, 0, 0, 0, 0, 1, 2 },
    { -4, 0, 0, 0, 0, 0, 1, 2 },
};

static const int32_t INITIAL_OFFSETS[16] = {
    10, 20, 30, 40, 50, 60, 70, 80,
    90, 100, 110, 120, 130, 140, 150, 160,
};

/// Exact 64-bit reciprocal multipliers for `denom = (1 << b) - 1` (`b = 2..16`).
/// Proof: `RECIP64[b] * d = 2^64 + r` with `1 <= r < d <= 65535`; since `numer < 2^32`,
/// `numer * r < 2^48 << 2^64`, so `((__uint128_t)numer * RECIP64[b]) >> 64 == numer / d` bit-exact.
static const uint64_t RECIP64[17] = {
    0ULL,
    0ULL,
    (UINT64_MAX /     3ULL) + 1ULL,
    (UINT64_MAX /     7ULL) + 1ULL,
    (UINT64_MAX /    15ULL) + 1ULL,
    (UINT64_MAX /    31ULL) + 1ULL,
    (UINT64_MAX /    63ULL) + 1ULL,
    (UINT64_MAX /   127ULL) + 1ULL,
    (UINT64_MAX /   255ULL) + 1ULL,
    (UINT64_MAX /   511ULL) + 1ULL,
    (UINT64_MAX /  1023ULL) + 1ULL,
    (UINT64_MAX /  2047ULL) + 1ULL,
    (UINT64_MAX /  4095ULL) + 1ULL,
    (UINT64_MAX /  8191ULL) + 1ULL,
    (UINT64_MAX / 16383ULL) + 1ULL,
    (UINT64_MAX / 32767ULL) + 1ULL,
    (UINT64_MAX / 65535ULL) + 1ULL,
};

#if defined(__aarch64__)

/// Transposed column-major Q16 synthesis matrix for rows `{0,1,2,3, 5,6,7,8, 9,10,11,12}`.
/// Row 4 is identically 0; rows 13, 14, 15 are bit-identical to rows 11, 10, 9.
/// Iterating only over `active_count` non-zero subbands (typically 1..6 for bitpool=12)
/// eliminates all zero-subband multiplications AND all horizontal reductions with 0-bit difference.
static const int32_t SYN_COL12_Q16[8][12] __attribute__((aligned(16))) = {
    {  46340,  36409,  25079,  12785, -12786, -25080, -36410, -46341, -54492, -60548, -64277, -65536 },
    { -46341, -64277, -60548, -36410,  36409,  60547,  64276,  46340,  12785, -25080, -54492, -65536 },
    { -46341,  12785,  60547,  54491, -54492, -60548, -12786,  46340,  64276,  25079, -36410, -65536 },
    {  46340,  54491, -25080, -64277,  64276,  25079, -54492, -46341,  36409,  60547, -12786, -65536 },
    {  46340, -54492, -25080,  64276, -64277,  25079,  54491, -46341, -36410,  60547,  12785, -65536 },
    { -46341, -12786,  60547, -54492,  54491, -60548,  12785,  46340, -64277,  25079,  36409, -65536 },
    { -46341,  64276, -60548,  36409, -36410,  60547, -64277,  46340, -12786, -25080,  54491, -65536 },
    {  46340, -36410,  25079, -12786,  12785, -25080,  36409, -46341,  54491, -60548,  64276, -65536 },
};

/// Reordered 80-tap Q15 polyphase prototype filter for stride-2 NEON `vld2q_s32` dot products.
static const int32_t PROTO_EVEN_Q15[8][4] __attribute__((aligned(16))) = {
    {    0, -1484, -17826,  17825 },
    {  -42, -2105, -21754,  13942 },
    {  -90, -2742, -25579,  10243 },
    { -146, -3342, -29150,   6844 },
    { -216, -3842, -32314,   3837 },
    { -299, -4170, -34935,   1288 },
    { -388, -4253, -36898,   -767 },
    { -468, -4016, -38114,  -2322 },
};

static const int32_t PROTO_ODD_Q15[8][4] __attribute__((aligned(16))) = {
    { -528, -3392, -38524, -3392 },
    { -552, -2322, -38114, -4016 },
    { -523,  -767, -36898, -4253 },
    { -424,  1288, -34935, -4170 },
    { -237,  3837, -32314, -3842 },
    {   46,  6844, -29150, -3342 },
    {  432, 10243, -25579, -2742 },
    {  916, 13942, -21754, -2105 },
};

static const int32_t PROTO_TAIL_Q15[8][2] __attribute__((aligned(8))) = {
    { 1483, -528 },
    {  916, -468 },
    {  432, -388 },
    {   46, -299 },
    { -237, -216 },
    { -424, -146 },
    { -523,  -90 },
    { -552,  -42 },
};

#else

/// Scalar 16x8 Q16 cosine synthesis matrix (exact values from `docs/sbc-vectors.json`).
static const int32_t SYN_16X8_Q16[128] = {
     46340, -46341, -46341,  46340,  46340, -46341, -46341,  46340,
     36409, -64277,  12785,  54491, -54492, -12786,  64276, -36410,
     25079, -60548,  60547, -25080, -25080,  60547, -60548,  25079,
     12785, -36410,  54491, -64277,  64276, -54492,  36409, -12786,
         0,      0,      0,      0,      0,      0,      0,      0,
    -12786,  36409, -54492,  64276, -64277,  54491, -36410,  12785,
    -25080,  60547, -60548,  25079,  25079, -60548,  60547, -25080,
    -36410,  64276, -12786, -54492,  54491,  12785, -64277,  36409,
    -46341,  46340,  46340, -46341, -46341,  46340,  46340, -46341,
    -54492,  12785,  64276,  36409, -36410, -64277, -12786,  54491,
    -60548, -25080,  25079,  60547,  60547,  25079, -25080, -60548,
    -64277, -54492, -36410, -12786,  12785,  36409,  54491,  64276,
    -65536, -65536, -65536, -65536, -65536, -65536, -65536, -65536,
    -64277, -54492, -36410, -12786,  12785,  36409,  54491,  64276,
    -60548, -25080,  25079,  60547,  60547,  25079, -25080, -60548,
    -54492,  12785,  64276,  36409, -36410, -64277, -12786,  54491,
};

/// Scalar 80-tap Q15 polyphase prototype filter window (exact values from `docs/sbc-vectors.json`).
static const int32_t PROTO_80_Q15[80] = {
         0,   -528,  -1484,  -3392, -17826, -38524,  17825,  -3392,   1483,   -528,
       -42,   -552,  -2105,  -2322, -21754, -38114,  13942,  -4016,    916,   -468,
       -90,   -523,  -2742,   -767, -25579, -36898,  10243,  -4253,    432,   -388,
      -146,   -424,  -3342,   1288, -29150, -34935,   6844,  -4170,     46,   -299,
      -216,   -237,  -3842,   3837, -32314, -32314,   3837,  -3842,   -237,   -216,
      -299,     46,  -4170,   6844, -34935, -29150,   1288,  -3342,   -424,   -146,
      -388,    432,  -4253,  10243, -36898, -25579,   -767,  -2742,   -523,    -90,
      -468,    916,  -4016,  13942, -38114, -21754,  -2322,  -2105,   -552,    -42,
};

#endif

// MARK: - State Management

void cv_sbc_reset_filter(cv_sbc_state_t *state) {
    memset(state->v, 0, sizeof(state->v));
    memcpy(state->offset, INITIAL_OFFSETS, sizeof(state->offset));
}

void cv_sbc_drop_pending(cv_sbc_state_t *state) {
    state->pending_len = 0;
    state->mode = -1;
    state->has_last_raw20 = false;
    cv_sbc_reset_filter(state);
}

void cv_sbc_init(cv_sbc_state_t *state) {
    memset(state, 0, sizeof(*state));
    state->mode = -1;
    memcpy(state->offset, INITIAL_OFFSETS, sizeof(state->offset));
}

// MARK: - Internal Helpers

static inline bool is_known_sync_header(const uint8_t *p) {
    return p[0] == 0x9C
        && ((p[1] == 0x00 && p[2] == 0x00)
            || (p[1] == 0x11 && p[2] == 0x0C)
            || (p[1] == 0x21 && p[2] == 0x0C));
}

static int find_sync_header_index(const uint8_t *buf, size_t len) {
    if (len < 3) return -1;
    for (size_t i = 0; i <= len - 3; i++) {
        if (is_known_sync_header(buf + i)) {
            return (int)i;
        }
    }
    return -1;
}

static inline void allocate_bits_loudness_16k(const int sf[8], int bits[8]) {
    int bitneed[8];
    int max_bitneed = 0;

    for (int sb = 0; sb < 8; sb++) {
        int s = sf[sb];
        int bn;
        if (s == 0) {
            bn = -5;
        } else {
            int loudness = s - (int)SBC_OFFSET8[0][sb];
            bn = (loudness > 0) ? (loudness >> 1) : loudness;
        }
        bitneed[sb] = bn;
        if (bn > max_bitneed) {
            max_bitneed = bn;
        }
    }

    int bitcount = 0;
    int slicecount = 0;
    int bitslice = max_bitneed + 1;

    do {
        bitslice -= 1;
        bitcount += slicecount;
        slicecount = 0;
        const int bp1 = bitslice + 1;
        const int bp16 = bitslice + 16;
        for (int sb = 0; sb < 8; sb++) {
            int bn = bitneed[sb];
            if (bn > bp1 && bn < bp16) {
                slicecount += 1;
            } else if (bn == bp1) {
                slicecount += 2;
            }
        }
    } while (bitcount + slicecount < CV_SBC_BITPOOL);

    if (bitcount + slicecount == CV_SBC_BITPOOL) {
        bitcount += slicecount;
        bitslice -= 1;
    }

    const int bp2 = bitslice + 2;
    for (int sb = 0; sb < 8; sb++) {
        int bn = bitneed[sb];
        if (bn < bp2) {
            bits[sb] = 0;
        } else {
            int diff = bn - bitslice;
            bits[sb] = (diff < 16) ? diff : 16;
        }
    }

    if (__builtin_expect(bitcount < CV_SBC_BITPOOL, 1)) {
        const int bp1 = bitslice + 1;
        for (int sb = 0; bitcount < CV_SBC_BITPOOL && sb < 8; sb++) {
            if (bits[sb] >= 2 && bits[sb] < 16) {
                bits[sb] += 1;
                bitcount += 1;
            } else if (bitneed[sb] == bp1 && CV_SBC_BITPOOL > bitcount + 1) {
                bits[sb] = 2;
                bitcount += 2;
            }
        }
        for (int sb = 0; bitcount < CV_SBC_BITPOOL && sb < 8; sb++) {
            if (bits[sb] < 16) {
                bits[sb] += 1;
                bitcount += 1;
            }
        }
    }
}

#if defined(__aarch64__)

static inline int64x2_t neon_proto10_s32(
    const int32_t * restrict v,
    int32_t p0,
    int32_t p1,
    int idx
) {
    int32x4_t vp0 = vld2q_s32(v + p0).val[0];
    int32x4_t vp1 = vld2q_s32(v + p1).val[0];
    int32x4_t pe = vld1q_s32(PROTO_EVEN_Q15[idx]);
    int32x4_t po = vld1q_s32(PROTO_ODD_Q15[idx]);

    int64x2_t acc = vmull_s32(vget_low_s32(vp0), vget_low_s32(pe));
    acc = vmlal_high_s32(acc, vp0, pe);
    acc = vmlal_s32(acc, vget_low_s32(vp1), vget_low_s32(po));
    acc = vmlal_high_s32(acc, vp1, po);

    int32x2_t vt = vset_lane_s32(v[p1 + 8], vdup_n_s32(v[p0 + 8]), 1);
    int32x2_t pt = vld1_s32(PROTO_TAIL_Q15[idx]);
    return vmlal_s32(acc, vt, pt);
}

static inline void synthesize_block_neon_sparse(
    cv_sbc_state_t * restrict state,
    const int * restrict active_sb,
    const int32_t * restrict active_src,
    int active_count,
    int16_t * restrict dst
) {
    int32_t * restrict v = state->v;
    int32_t * restrict off = state->offset;

    // 1. Sparse column-wise Q16 synthesis matrixing over active subbands only (6 independent int64x2 pipes).
    int64x2_t a0, a1, a2, a3, a4, a5;
    if (__builtin_expect(active_count > 0, 1)) {
        const int32_t *col0 = SYN_COL12_Q16[active_sb[0]];
        const int32x4_t sv0 = vdupq_n_s32(active_src[0]);
        const int32x2_t sv0_lo = vget_low_s32(sv0);
        const int32x4_t c0 = vld1q_s32(col0 + 0);
        const int32x4_t c1 = vld1q_s32(col0 + 4);
        const int32x4_t c2 = vld1q_s32(col0 + 8);
        a0 = vmull_s32(vget_low_s32(c0), sv0_lo);
        a1 = vmull_high_s32(c0, sv0);
        a2 = vmull_s32(vget_low_s32(c1), sv0_lo);
        a3 = vmull_high_s32(c1, sv0);
        a4 = vmull_s32(vget_low_s32(c2), sv0_lo);
        a5 = vmull_high_s32(c2, sv0);

        for (int k = 1; k < active_count; k++) {
            const int32_t *col = SYN_COL12_Q16[active_sb[k]];
            const int32x4_t sv = vdupq_n_s32(active_src[k]);
            const int32x2_t sv_lo = vget_low_s32(sv);
            const int32x4_t k0 = vld1q_s32(col + 0);
            const int32x4_t k1 = vld1q_s32(col + 4);
            const int32x4_t k2 = vld1q_s32(col + 8);
            a0 = vmlal_s32(a0, vget_low_s32(k0), sv_lo);
            a1 = vmlal_high_s32(a1, k0, sv);
            a2 = vmlal_s32(a2, vget_low_s32(k1), sv_lo);
            a3 = vmlal_high_s32(a3, k1, sv);
            a4 = vmlal_s32(a4, vget_low_s32(k2), sv_lo);
            a5 = vmlal_high_s32(a5, k2, sv);
        }
    } else {
        a0 = a1 = a2 = a3 = a4 = a5 = vdupq_n_s64(0);
    }

    // Arithmetic right shift by 15 + narrow to int32x4_t in single-instruction `shrn`.
    const int32x4_t r0123 = vcombine_s32(vshrn_n_s64(a0, 15), vshrn_n_s64(a1, 15));
    const int32x4_t r5678 = vcombine_s32(vshrn_n_s64(a2, 15), vshrn_n_s64(a3, 15));
    const int32x4_t r9abc = vcombine_s32(vshrn_n_s64(a4, 15), vshrn_n_s64(a5, 15));

    const int32_t m9  = vgetq_lane_s32(r9abc, 0);
    const int32_t m10 = vgetq_lane_s32(r9abc, 1);
    const int32_t m11 = vgetq_lane_s32(r9abc, 2);
    const int32_t m12 = vgetq_lane_s32(r9abc, 3);

    // Zero-branch fast path for the 9/10 blocks where no offset hits 0.
    int32x4_t o0 = vld1q_s32(off + 0);
    int32x4_t o1 = vld1q_s32(off + 4);
    int32x4_t o2 = vld1q_s32(off + 8);
    int32x4_t o3 = vld1q_s32(off + 12);
    int32x4_t min_o = vminq_s32(vminq_s32(o0, o1), vminq_s32(o2, o3));

    if (__builtin_expect(vminvq_s32(min_o) != 0, 1)) {
        const int32x4_t ones = vdupq_n_s32(1);
        o0 = vsubq_s32(o0, ones);
        o1 = vsubq_s32(o1, ones);
        o2 = vsubq_s32(o2, ones);
        o3 = vsubq_s32(o3, ones);
        vst1q_s32(off + 0,  o0);
        vst1q_s32(off + 4,  o1);
        vst1q_s32(off + 8,  o2);
        vst1q_s32(off + 12, o3);

        v[off[ 0]] = vgetq_lane_s32(r0123, 0);
        v[off[ 1]] = vgetq_lane_s32(r0123, 1);
        v[off[ 2]] = vgetq_lane_s32(r0123, 2);
        v[off[ 3]] = vgetq_lane_s32(r0123, 3);
        v[off[ 4]] = 0;
        v[off[ 5]] = vgetq_lane_s32(r5678, 0);
        v[off[ 6]] = vgetq_lane_s32(r5678, 1);
        v[off[ 7]] = vgetq_lane_s32(r5678, 2);
        v[off[ 8]] = vgetq_lane_s32(r5678, 3);
        v[off[ 9]] = m9;
        v[off[10]] = m10;
        v[off[11]] = m11;
        v[off[12]] = m12;
        v[off[13]] = m11;
        v[off[14]] = m10;
        v[off[15]] = m9;
    } else {
        int32_t m[16] = {
            vgetq_lane_s32(r0123, 0), vgetq_lane_s32(r0123, 1),
            vgetq_lane_s32(r0123, 2), vgetq_lane_s32(r0123, 3),
            0,
            vgetq_lane_s32(r5678, 0), vgetq_lane_s32(r5678, 1),
            vgetq_lane_s32(r5678, 2), vgetq_lane_s32(r5678, 3),
            m9, m10, m11, m12, m11, m10, m9,
        };
        for (int i = 0; i < 16; i++) {
            if (__builtin_expect(off[i] == 0, 0)) {
                memcpy(&v[160], &v[0], 9 * sizeof(int32_t));
                off[i] = 160;
            }
            v[--off[i]] = m[i];
        }
    }

    // 2. 80-tap Q15 polyphase prototype filter (4 paired NEON pipelines -> single 128-bit store)
    int64x2_t p01 = vpaddq_s64(neon_proto10_s32(v, off[0], off[ 8] + 1, 0),
                               neon_proto10_s32(v, off[1], off[ 9] + 1, 1));
    int64x2_t p23 = vpaddq_s64(neon_proto10_s32(v, off[2], off[10] + 1, 2),
                               neon_proto10_s32(v, off[3], off[11] + 1, 3));
    int64x2_t p45 = vpaddq_s64(neon_proto10_s32(v, off[4], off[12] + 1, 4),
                               neon_proto10_s32(v, off[5], off[13] + 1, 5));
    int64x2_t p67 = vpaddq_s64(neon_proto10_s32(v, off[6], off[14] + 1, 6),
                               neon_proto10_s32(v, off[7], off[15] + 1, 7));

    const int32x4_t vmin = vdupq_n_s32(-32767);
    const int32x4_t vmax = vdupq_n_s32( 32767);

    int32x4_t q0 = vcombine_s32(vshrn_n_s64(p01, 15), vshrn_n_s64(p23, 15));
    int32x4_t q1 = vcombine_s32(vshrn_n_s64(p45, 15), vshrn_n_s64(p67, 15));
    q0 = vminq_s32(vmaxq_s32(q0, vmin), vmax);
    q1 = vminq_s32(vmaxq_s32(q1, vmin), vmax);

    vst1q_s16(dst, vcombine_s16(vmovn_s32(q0), vmovn_s32(q1)));
}

#else

static inline void synthesize_block_scalar(
    cv_sbc_state_t * restrict state,
    const int32_t src[8],
    int16_t * restrict dst
) {
    int32_t *v = state->v;
    int32_t *off = state->offset;

    for (int i = 0; i < 16; i++) {
        if (__builtin_expect(off[i] == 0, 0)) {
            memcpy(&v[160], &v[0], 9 * sizeof(int32_t));
            off[i] = 160;
        }
        int32_t pos = --off[i];
        const int32_t *row = &SYN_16X8_Q16[i * 8];
        int64_t acc =
            (int64_t)row[0] * src[0] +
            (int64_t)row[1] * src[1] +
            (int64_t)row[2] * src[2] +
            (int64_t)row[3] * src[3] +
            (int64_t)row[4] * src[4] +
            (int64_t)row[5] * src[5] +
            (int64_t)row[6] * src[6] +
            (int64_t)row[7] * src[7];
        v[pos] = (int32_t)(acc >> 15);
    }

    for (int i = 0; i < 8; i++) {
        int32_t p0 = off[i];
        int32_t p1 = off[(i + 8) & 15] + 1;
        const int32_t *proto = &PROTO_80_Q15[i * 10];

        int64_t acc =
            (int64_t)v[p0 + 0] * (int64_t)proto[0] +
            (int64_t)v[p1 + 0] * (int64_t)proto[1] +
            (int64_t)v[p0 + 2] * (int64_t)proto[2] +
            (int64_t)v[p1 + 2] * (int64_t)proto[3] +
            (int64_t)v[p0 + 4] * (int64_t)proto[4] +
            (int64_t)v[p1 + 4] * (int64_t)proto[5] +
            (int64_t)v[p0 + 6] * (int64_t)proto[6] +
            (int64_t)v[p1 + 6] * (int64_t)proto[7] +
            (int64_t)v[p0 + 8] * (int64_t)proto[8] +
            (int64_t)v[p1 + 8] * (int64_t)proto[9];

        int64_t sample = acc >> 15;
        if (sample > 32767) sample = 32767;
        else if (sample < -32767) sample = -32767;
        dst[i] = (int16_t)sample;
    }
}

#endif

// MARK: - Single-Frame Decode

bool cv_sbc_decode_frame(
    cv_sbc_state_t *state,
    const uint8_t *input,
    size_t input_len,
    int16_t out_pcm[CV_SBC_SAMPLES_PER_FRAME]
) {
    const uint8_t *payload; // points at byte 3 (reserved/CRC byte) of normalized 23B frame
    if (__builtin_expect(input_len == CV_SBC_RAW_PAYLOAD_BYTES, 1)) {
        payload = input;
    } else if (input_len == CV_SBC_FRAMED_BYTES && input[0] == 0x9C) {
        payload = input + 3;
    } else {
        return false;
    }

    // payload[0] == normalized frame[3] (CRC / reserved byte, skipped)
    // payload[1..4] == normalized frame[4..7] (8 x 4-bit scale factors)
    // payload[5..19] == normalized frame[8..22] (15 bytes = 120 audio bits)
    int sf[8];
    sf[0] = (payload[1] >> 4) & 0x0F; sf[1] = payload[1] & 0x0F;
    sf[2] = (payload[2] >> 4) & 0x0F; sf[3] = payload[2] & 0x0F;
    sf[4] = (payload[3] >> 4) & 0x0F; sf[5] = payload[3] & 0x0F;
    sf[6] = (payload[4] >> 4) & 0x0F; sf[7] = payload[4] & 0x0F;

    int bits[8];
    allocate_bits_loudness_16k(sf, bits);

    // Compact active subband table (at most 6 active subbands for bitpool=12)
    int active_sb[8];
    int active_bits[8];
    int active_sf[8];
    uint64_t active_recip[8];
    int32_t active_bias[8];
    int active_count = 0;

    for (int sb = 0; sb < 8; sb++) {
        int b = bits[sb];
        if (b > 0) {
            active_sb[active_count] = sb;
            active_bits[active_count] = b;
            active_sf[active_count] = sf[sb];
            active_recip[active_count] = RECIP64[b];
            active_bias[active_count] = (int32_t)(1 << sf[sb]);
            active_count++;
        }
    }

    // Load 15 audio bytes (120 bits) into two 64-bit shift registers (branchless MSB reader).
    const uint8_t *audio = payload + 5;
    uint64_t hi64;
    memcpy(&hi64, audio, 8);
    hi64 = __builtin_bswap64(hi64);

    uint64_t lo64 =
        ((uint64_t)audio[8]  << 56) | ((uint64_t)audio[9]  << 48) |
        ((uint64_t)audio[10] << 40) | ((uint64_t)audio[11] << 32) |
        ((uint64_t)audio[12] << 24) | ((uint64_t)audio[13] << 16) |
        ((uint64_t)audio[14] << 8);

#if defined(__aarch64__)
    int32_t active_src[8];
    for (int blk = 0; blk < CV_SBC_BLOCKS_PER_FRAME; blk++) {
        for (int k = 0; k < active_count; k++) {
            const int b = active_bits[k];
            const int shift = 64 - b;
            const uint32_t code = (uint32_t)(hi64 >> shift);
            hi64 = (hi64 << b) | (lo64 >> shift);
            lo64 <<= b;

            const uint64_t numer = ((uint64_t)code * 2ULL + 1ULL) << active_sf[k];
            const uint64_t recip = active_recip[k];
            const uint64_t q = __builtin_expect(recip != 0ULL, 1)
                ? (uint64_t)(((__uint128_t)numer * (__uint128_t)recip) >> 64)
                : numer;
            active_src[k] = (int32_t)q - active_bias[k];
        }
        synthesize_block_neon_sparse(state, active_sb, active_src, active_count, out_pcm + blk * 8);
    }
#else
    int32_t src[8] = { 0, 0, 0, 0, 0, 0, 0, 0 };
    for (int blk = 0; blk < CV_SBC_BLOCKS_PER_FRAME; blk++) {
        for (int k = 0; k < active_count; k++) {
            const int b = active_bits[k];
            const int shift = 64 - b;
            const uint32_t code = (uint32_t)(hi64 >> shift);
            hi64 = (hi64 << b) | (lo64 >> shift);
            lo64 <<= b;

            const uint64_t numer = ((uint64_t)code * 2ULL + 1ULL) << active_sf[k];
            const uint64_t recip = active_recip[k];
            const uint64_t q = __builtin_expect(recip != 0ULL, 1)
                ? (uint64_t)(((__uint128_t)numer * (__uint128_t)recip) >> 64)
                : numer;
            src[active_sb[k]] = (int32_t)q - active_bias[k];
        }
        synthesize_block_scalar(state, src, out_pcm + blk * 8);
    }
#endif

    return true;
}

// MARK: - Streaming Deframer + Decoder (Zero Heap Allocation)

size_t cv_sbc_feed_callback(
    cv_sbc_state_t *state,
    const uint8_t *chunk,
    size_t chunk_len,
    cv_sbc_frame_callback_t on_frame,
    void *ctx
) {
    if (__builtin_expect(chunk_len == 0, 0)) return 0;

    // Fast path: already locked into bare 20B mode with empty pending buffer and exact 20B/40B/60B chunk.
    if (__builtin_expect(state->mode == 1 && state->pending_len == 0 && (chunk_len % CV_SBC_RAW_PAYLOAD_BYTES) == 0, 1)) {
        int16_t pcm[CV_SBC_SAMPLES_PER_FRAME];
        if (chunk_len == CV_SBC_RAW_PAYLOAD_BYTES) {
            if (state->has_last_raw20 && memcmp(state->last_raw20, chunk, CV_SBC_RAW_PAYLOAD_BYTES) == 0) {
                return 0;
            }
            memcpy(state->last_raw20, chunk, CV_SBC_RAW_PAYLOAD_BYTES);
            state->has_last_raw20 = true;
            if (cv_sbc_decode_frame(state, chunk, CV_SBC_RAW_PAYLOAD_BYTES, pcm)) {
                on_frame(pcm, ctx);
                return 1;
            }
            return 0;
        }
        state->has_last_raw20 = false;
        size_t decoded_count = 0;
        for (size_t off = 0; off < chunk_len; off += CV_SBC_RAW_PAYLOAD_BYTES) {
            if (cv_sbc_decode_frame(state, chunk + off, CV_SBC_RAW_PAYLOAD_BYTES, pcm)) {
                on_frame(pcm, ctx);
                decoded_count += 1;
            }
        }
        return decoded_count;
    }

    const bool bare_single_packet = (state->pending_len == 0 && chunk_len == CV_SBC_RAW_PAYLOAD_BYTES);
    size_t consumed = 0;
    size_t decoded_count = 0;
    int16_t pcm[CV_SBC_SAMPLES_PER_FRAME];

    while (consumed < chunk_len || state->pending_len > 0) {
        if (consumed < chunk_len && state->pending_len < CV_SBC_PENDING_CAP) {
            size_t space = (size_t)CV_SBC_PENDING_CAP - (size_t)state->pending_len;
            size_t avail = chunk_len - consumed;
            size_t to_copy = avail < space ? avail : space;
            memcpy(state->pending + state->pending_len, chunk + consumed, to_copy);
            state->pending_len += (uint8_t)to_copy;
            consumed += to_copy;
        }

        bool made_progress = false;

        while (state->pending_len > 0) {
            if (state->mode < 0) {
                if (state->pending_len < 3) break;
                size_t total_n = (size_t)state->pending_len + (chunk_len - consumed);
                uint8_t b0 = state->pending[0];
                if (is_known_sync_header(state->pending)) {
                    state->mode = 0;
                } else if (b0 == 0x9C && (total_n % CV_SBC_FRAMED_BYTES == 0)) {
                    state->mode = 0;
                } else if (total_n % CV_SBC_RAW_PAYLOAD_BYTES == 0) {
                    state->mode = 1;
                } else {
                    int sync_idx = find_sync_header_index(state->pending, state->pending_len);
                    if (sync_idx >= 0) {
                        if (sync_idx > 0) {
                            state->pending_len -= (uint8_t)sync_idx;
                            memmove(state->pending, state->pending + sync_idx, state->pending_len);
                        }
                        state->mode = 0;
                    } else {
                        state->mode = (b0 != 0x9C) ? 1 : 0;
                    }
                }
            }

            if (state->mode == 1) {
                if (state->pending_len < CV_SBC_RAW_PAYLOAD_BYTES) break;
                uint8_t frame[CV_SBC_RAW_PAYLOAD_BYTES];
                memcpy(frame, state->pending, CV_SBC_RAW_PAYLOAD_BYTES);
                state->pending_len -= CV_SBC_RAW_PAYLOAD_BYTES;
                if (state->pending_len > 0) {
                    memmove(state->pending, state->pending + CV_SBC_RAW_PAYLOAD_BYTES, state->pending_len);
                }
                made_progress = true;

                if (bare_single_packet) {
                    if (state->has_last_raw20 && memcmp(state->last_raw20, frame, CV_SBC_RAW_PAYLOAD_BYTES) == 0) {
                        continue;
                    }
                    memcpy(state->last_raw20, frame, CV_SBC_RAW_PAYLOAD_BYTES);
                    state->has_last_raw20 = true;
                } else {
                    state->has_last_raw20 = false;
                }

                if (cv_sbc_decode_frame(state, frame, CV_SBC_RAW_PAYLOAD_BYTES, pcm)) {
                    on_frame(pcm, ctx);
                    decoded_count += 1;
                }
            } else {
                if (state->pending_len < CV_SBC_FRAMED_BYTES) break;
                int sync_idx = find_sync_header_index(state->pending, state->pending_len);
                if (sync_idx >= 0) {
                    if (sync_idx > 0) {
                        state->pending_len -= (uint8_t)sync_idx;
                        memmove(state->pending, state->pending + sync_idx, state->pending_len);
                        made_progress = true;
                    }
                    if (state->pending_len < CV_SBC_FRAMED_BYTES) break;
                    uint8_t frame[CV_SBC_FRAMED_BYTES];
                    memcpy(frame, state->pending, CV_SBC_FRAMED_BYTES);
                    state->pending_len -= CV_SBC_FRAMED_BYTES;
                    if (state->pending_len > 0) {
                        memmove(state->pending, state->pending + CV_SBC_FRAMED_BYTES, state->pending_len);
                    }
                    state->has_last_raw20 = false;
                    made_progress = true;

                    if (cv_sbc_decode_frame(state, frame, CV_SBC_FRAMED_BYTES, pcm)) {
                        on_frame(pcm, ctx);
                        decoded_count += 1;
                    }
                } else {
                    if (state->pending_len > 2) {
                        uint8_t drop = (uint8_t)(state->pending_len - 2);
                        memmove(state->pending, state->pending + drop, 2);
                        state->pending_len = 2;
                        made_progress = true;
                    }
                    break;
                }
            }
        }

        if (consumed >= chunk_len && !made_progress) {
            break;
        }
    }

    return decoded_count;
}

typedef struct {
    int16_t *out_pcm;
    size_t   max_frames;
    size_t   written;
} feed_copy_ctx_t;

static void copy_frame_cb(const int16_t pcm[CV_SBC_SAMPLES_PER_FRAME], void *raw_ctx) {
    feed_copy_ctx_t *ctx = (feed_copy_ctx_t *)raw_ctx;
    if (ctx->written < ctx->max_frames) {
        memcpy(
            ctx->out_pcm + ctx->written * CV_SBC_SAMPLES_PER_FRAME,
            pcm,
            CV_SBC_SAMPLES_PER_FRAME * sizeof(int16_t)
        );
        ctx->written += 1;
    }
}

size_t cv_sbc_feed_and_decode(
    cv_sbc_state_t *state,
    const uint8_t *chunk,
    size_t chunk_len,
    int16_t *out_pcm,
    size_t max_frames
) {
    feed_copy_ctx_t ctx = {
        .out_pcm = out_pcm,
        .max_frames = max_frames,
        .written = 0,
    };
    (void)cv_sbc_feed_callback(state, chunk, chunk_len, copy_frame_cb, &ctx);
    return ctx.written;
}
