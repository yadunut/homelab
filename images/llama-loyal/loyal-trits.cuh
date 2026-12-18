#pragma once

// ---- TQ1_0 (ternary) ------------------------------------------------------------------------------------------------
// Element r of a block (dequantize_row_tq1_0 order): r < 160 -> qs[r % 32], trit r / 32; r < 240 -> qs[32 + (r-160) % 16],
// trit (r-160) / 16; else qh[(r-240) % 4], trit (r-240) / 4. Trit n of a byte b: q = (uint8_t)(b * 3^n), ((q*3) >> 8) - 1.
static __device__ __forceinline__ int tq1_0_trit(const uint8_t b, const int n) {
    const uint8_t pow3[6] = {1, 3, 9, 27, 81, 243};
    const uint8_t q = (uint8_t) (b * pow3[n]);
    return (int) (((uint16_t) q * 3) >> 8) - 1;
}

static __device__ __forceinline__ int tq1_0_trit_m(const uint8_t b, const uint8_t mul) {
    const uint8_t q = (uint8_t) (b * mul);
    return (int) (((uint16_t) q * 3) >> 8) - 1;
}

static __device__ __forceinline__ int tq1_0_get(const block_tq1_0 * x, const int r) {
    if (r < 160) {
        return tq1_0_trit(x->qs[r % 32], r / 32);
    }
    if (r < 240) {
        const int s = r - 160;
        return tq1_0_trit(x->qs[32 + s % 16], s / 16);
    }
    const int s = r - 240;
    return tq1_0_trit(x->qh[s % 4], s / 4);
}
