// CUDA projection kernels for the explicit-post Loyal 6GB checkpoint.
#include "convert.cuh"
#include "loyal-trits.cuh"
#include "loyal.cuh"

#include <algorithm>
#include <cstring>

namespace loyal {

// The CTA visits 64 rows at the same K offset. Store those 64 blocks
// together so its loads of both codes and scales are contiguous.
__device__ __forceinline__ int packed_index(int row, int ib, int nb) {
    return ((row / 64) * nb + ib) * 64 + row % 64;
}

// Each contiguous pair of codes corresponds to lanes i and i+1 of
// the original TQ1_0 warp. Transpose digits, never round a weight.
static __global__ void pack(const block_tq1_0 * __restrict__ src,
                            uint16_t * __restrict__ q,
                            half * __restrict__ d,
                            int nb) {
    const int ib   = blockIdx.x * 4 + threadIdx.x / 32;
    const int i    = blockIdx.y * nb + ib;
    const int b    = packed_index(blockIdx.y, ib, nb);
    const int lane = threadIdx.x % 32;
    unsigned  bits = 0;
#pragma unroll
    for (int j = 0; j < 8; j++) {
        bits |= uint32_t(tq1_0_get(src + i, 32 * j + lane) + 1) << (2 * j);
    }
    q[b * 32 + lane] = bits;
    if (!lane) {
        d[b] = src[i].d;
    }
}

void set_weights(void * dst, const void * src, int nb, int nr) {
    GGML_ASSERT(nb > 0 && nb % 4 == 0 && nr > 0 && nr % 64 == 0);
    const size_t  blocks = size_t(nb) * nr;
    auto *        q      = (uint16_t *) dst;
    auto *        d      = (half *) (q + blocks * 32);
    block_tq1_0 * tmp;
    cudaStream_t  stream = cudaStreamPerThread;
    CUDA_CHECK(cudaMalloc(&tmp, blocks * sizeof(block_tq1_0)));
    CUDA_CHECK(cudaMemcpyAsync(tmp, src, blocks * sizeof(block_tq1_0), cudaMemcpyHostToDevice, stream));
    pack<<<dim3(nb / 4, nr), 128, 0, stream>>>(tmp, q, d, nb);
    CUDA_CHECK(cudaGetLastError());
    CUDA_CHECK(cudaStreamSynchronize(stream));
    CUDA_CHECK(cudaFree(tmp));
}

static __global__ void unpack(const uint16_t * __restrict__ q,
                              const half * __restrict__ d,
                              block_tq1_0 * __restrict__ src,
                              int nb) {
    const int ib    = blockIdx.x * 2 + threadIdx.x / 64;
    const int block = blockIdx.y * nb + ib;
    const int b     = packed_index(blockIdx.y, ib, nb);
    const int i     = threadIdx.x % 64;
    if (i >= 52) {
        return;
    }
    int      pos  = i < 32 ? i : i < 48 ? 160 + i - 32 : 240 + i - 48;
    int      step = i < 32 ? 32 : i < 48 ? 16 : 4;
    uint32_t a    = 0;
#pragma unroll
    for (int j = 0; j < 5; ++j, pos += step) {
        // The last four bytes contain only four trits, followed by a base-3 zero.
        a *= 3;
        if (pos < 256) {
            a += (q[b * 32 + pos % 32] >> (pos / 32 * 2)) & 3;
        }
    }
    ((uint8_t *) (src + block))[i] = (a * 256 + 242) / 243;
    if (!i) {
        src[block].d = d[b];
    }
}

void read_weights(void * dst, const void * src, int nb, int nr, size_t offset, size_t size) {
    GGML_ASSERT(nb > 0 && nb % 4 == 0 && nr > 0 && nr % 64 == 0);
    const size_t  blocks = size_t(nb) * nr;
    auto *        q      = (const uint16_t *) src;
    auto *        d      = (const half *) (q + blocks * 32);
    block_tq1_0 * tmp;
    cudaStream_t  stream = cudaStreamPerThread;
    CUDA_CHECK(cudaMalloc(&tmp, blocks * sizeof(block_tq1_0)));
    unpack<<<dim3(nb / 2, nr), 128, 0, stream>>>(q, d, tmp, nb);
    CUDA_CHECK(cudaGetLastError());
    CUDA_CHECK(cudaMemcpyAsync(dst, ((const char *) tmp) + offset, size, cudaMemcpyDeviceToHost, stream));
    CUDA_CHECK(cudaStreamSynchronize(stream));
    CUDA_CHECK(cudaFree(tmp));
}

template <typename T>
static __global__ void expand_kernel(const uint16_t * __restrict__ q,
                                     const half * __restrict__ d,
                                     T * __restrict__ dst,
                                     int nb) {
    const int      ib     = blockIdx.x * 4 + threadIdx.x / 32;
    const int      i      = blockIdx.y * nb + ib;
    const int      b      = packed_index(blockIdx.y, ib, nb);
    const int      l      = threadIdx.x % 32;
    const uint32_t digits = q[b * 32 + l];
    const float    scale  = __half2float(d[b]);
#pragma unroll
    for (int j = 0; j < 8; j++) {
        dst[i * 256 + j * 32 + l] = ggml_cuda_cast<T>(scale * float(int((digits >> (2 * j)) & 3) - 1));
    }
}

#define LOYAL_EXPAND(T)                                                                                            \
    void expand(const ggml_tensor * w, T * dst, cudaStream_t stream) {                                             \
        const auto * q      = (const uint16_t *) w->data;                                                          \
        const int    blocks = ggml_nelements(w) / 256;                                                             \
        expand_kernel<T><<<dim3(w->ne[0] / 1024, w->ne[1]), 128, 0, stream>>>(q, (const half *) (q + blocks * 32), \
                                                                              dst, w->ne[0] / 256);                \
        CUDA_CHECK(cudaGetLastError());                                                                            \
    }
LOYAL_EXPAND(float)
LOYAL_EXPAND(half)
LOYAL_EXPAND(nv_bfloat16)
#undef LOYAL_EXPAND

// Retain the original lane mapping, summation order and FP32 accumulation.
template <int NC, int R, int U>
static __global__ void exact_mv(const uint16_t * __restrict__ w,
                                const half * __restrict__ d,
                                const float * __restrict__ y,
                                float * __restrict__ out,
                                int nb,
                                int nr) {
    const int lane       = threadIdx.x;
    const int row        = (blockIdx.x * blockDim.y + threadIdx.y) * R;
    float     sum[R][NC] = {};
#pragma unroll U
    for (int i = 0; i < nb; i++) {
        float a[NC][8];
#pragma unroll
        for (int c = 0; c < NC; c++) {
#pragma unroll
            for (int j = 0; j < 8; j++) {
                a[c][j] = y[(c * nb + i) * 256 + j * 32 + lane];
            }
        }
#pragma unroll
        for (int r = 0; r < R; r++) {
            const int      b       = packed_index(row + r, i, nb);
            const uint32_t digits  = w[b * 32 + lane];
            float          acc[NC] = {};
#pragma unroll
            for (int j = 0; j < 8; j++) {
                // Encode 0,1,2 in the mantissa of 2^23 (ULP = 1), then
                // subtract the midpoint. All three results are exact.
                const float value = __uint_as_float(((digits >> (2 * j)) & 3u) | 0x4b000000u) - 8388609.f;
#pragma unroll
                for (int c = 0; c < NC; c++) {
                    acc[c] += a[c][j] * value;
                }
            }
#pragma unroll
            for (int c = 0; c < NC; c++) {
                sum[r][c] += acc[c] * __half2float(d[b]);
            }
        }
    }
#pragma unroll
    for (int r = 0; r < R; r++) {
#pragma unroll
        for (int c = 0; c < NC; c++) {
#pragma unroll
            for (int off = 16; off > 0; off >>= 1) {
                sum[r][c] += __shfl_xor_sync(0xffffffffu, sum[r][c], off);
            }
            if (!lane) {
                out[c * nr + row + r] = sum[r][c];
            }
        }
    }
}

__device__ __forceinline__ uint as_bits(half2 x) {
    uint y;
    memcpy(&y, &x, 4);
    return y;
}

__device__ __forceinline__ half2 halves(uint x) {
    half2 y;
    memcpy(&y, &x, 4);
    return y;
}

// Two trits occupy equal bit positions in the two halves. Insert them
// into the mantissas of 1024.0h, then undo the shift and bias with a
// half2 FMA. The resulting values are exactly -1, 0 or 1.
template <int J> __device__ __forceinline__ uint unpack_pair(uint x) {
    constexpr int      shift = J * 2;
    constexpr unsigned mask  = 0x00030003u << shift;
    uint               q     = (x & mask) | 0x64006400u;
    return as_bits(
        __hfma2(halves(q), __float2half2_rn(1.0f / (1 << shift)), __float2half2_rn(-1.f - 1024.0f / (1 << shift))));
}

__device__ __forceinline__ void mma_f16(float * c, uint a0, uint a1, uint a2, uint a3, uint b0, uint b1) {
#if defined(__CUDA_ARCH__) && __CUDA_ARCH__ >= 800
    asm("mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 "
        "{%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
        : "+f"(c[0]), "+f"(c[1]), "+f"(c[2]), "+f"(c[3])
        : "r"(a0), "r"(a1), "r"(a2), "r"(a3), "r"(b0), "r"(b1));
#else
    NO_DEVICE_CODE;
#endif
}

// One CTA permutes 8 columns x 256 activations into the B operand order.
// Use a shared power of two per tile so converting to FP16 neither clips
// activation outliers nor burns mantissa bits on a non-power-of-two scale.
template <int NC, bool residual, bool match_bf16>
static __global__ void pack_activations(const float * __restrict__ y,
                                        uint4 * __restrict__ v,
                                        float * __restrict__ scales,
                                        int nb,
                                        int nc) {
    const int  tile = blockIdx.y * nb + blockIdx.x;
    const int  lane = threadIdx.x % 32;
    const int  warp = threadIdx.x / 32;
    int        col  = lane / 4 + 8 * blockIdx.y;
    const bool low  = residual && col >= 4 * NC;
    if (low) {
        col -= 4 * NC;
    }
    float2 a[8] = {};
    float  peak = 0.f;
    if (col < nc) {
        const int base = (col * nb + blockIdx.x) * 256 + (lane % 4) * 8 + 2 * warp;
#pragma unroll
        for (int j = 0; j < 8; j++) {
            a[j] = *(const float2 *) (y + base + j * 32);
            peak = fmaxf(peak, fmaxf(fabsf(a[j].x), fabsf(a[j].y)));
        }
    }
#pragma unroll
    for (int off = 16; off > 0; off /= 2) {
        peak = fmaxf(peak, __shfl_xor_sync(0xffffffffu, peak, off));
    }
    __shared__ float maxima[4];
    if (!lane) {
        maxima[warp] = peak;
    }
    __syncthreads();
    peak           = fmaxf(fmaxf(maxima[0], maxima[1]), fmaxf(maxima[2], maxima[3]));
    int   exponent = min(120, max(-120, int(__float_as_uint(peak) >> 23) - 127 - 13));
    float scale    = __uint_as_float(unsigned(127 - exponent) << 23);
    if (!threadIdx.x) {
        scales[tile] = __uint_as_float(unsigned(127 + exponent) << 23);
    }
    uint q[8];
#pragma unroll
    for (int j = 0; j < 8; j++) {
        float x0 = a[j].x * scale, x1 = a[j].y * scale;
        // Retain the publisher runtime's BF16 operand rounding for large
        // batches on NVIDIA RTX. The tile scale is an exact power of two.
        if (match_bf16) {
            x0 = __bfloat162float(__float2bfloat16_rn(x0));
            x1 = __bfloat162float(__float2bfloat16_rn(x1));
        }
        half2 h = __floats2half2_rn(x0, x1);
        // For up to eight inputs, compute the rounding error as extra
        // columns while the weight tile is still in registers.
        if (low) {
            float2 u = __half22float2(h);
            h        = __floats2half2_rn((x0 - u.x) * 2048.f, (x1 - u.y) * 2048.f);
        }
        q[j] = as_bits(h);
    }
    const int offs = (tile * 8 + warp * 2) * 32 + lane;
    v[offs]        = make_uint4(q[0], q[1], q[2], q[3]);
    v[offs + 32]   = make_uint4(q[4], q[5], q[6], q[7]);
}

// Each warp computes all or part of 16 rows and NC groups of eight columns.
// Lanes 4r..4r+3 own rows r and r+8. For each 256-weight block, read
// 64 packed codes per lane per row and feed sixteen m16n8k16 products.
// Apply block scales once per partial dot product in FP32.
template <int NC, bool residual, bool match_bf16, bool split_k>
__global__ void gemm(const uint4 * __restrict__ q,
                     const half * __restrict__ d,
                     const uint4 * __restrict__ v,
                     const float * __restrict__ scales,
                     float * __restrict__ out,
                     int nb,
                     int nr,
                     int nc) {
    int       l          = threadIdx.x;
    const int tile_row   = split_k ? blockIdx.x : blockIdx.x * blockDim.y + threadIdx.y;
    int       row        = 16 * tile_row + (l >> 2);
    int       col        = 8 * NC * blockIdx.y + 2 * (l & 3);
    float     sum[NC][4] = {};
#pragma unroll 1
    for (int ib = split_k ? threadIdx.y : 0; ib < nb; ib += split_k ? 4 : 1) {
        const int block = packed_index(row, ib, nb);
        // Both rows are in the same 64-row group.
        auto      w0    = q[block * 4 + (l & 3)];
        auto      w1    = q[(block + 8) * 4 + (l & 3)];
        float     dx = __half2float(d[block]), dz = __half2float(d[block + 8]);
        if (match_bf16) {
            dx = __bfloat162float(__float2bfloat16_rn(dx));
            dz = __bfloat162float(__float2bfloat16_rn(dz));
        }
        float acc[NC][4] = {};
        uint  x[4] = { w0.x, w0.y, w0.z, w0.w }, z[4] = { w1.x, w1.y, w1.z, w1.w };
#pragma unroll
        for (int p = 0; p < 4; p++) {
#pragma unroll
            for (int h = 0; h < 2; h++) {
                uint  a = (x[p] >> (h * 8)), b = (z[p] >> (h * 8));
                uint4 bvec[NC];
#pragma unroll
                for (int j = 0; j < NC; j++) {
                    int g   = blockIdx.y * NC + j;
                    bvec[j] = v[((g * nb + ib) * 8 + 2 * p + h) * 32 + l];
                }
#pragma unroll
                for (int j = 0; j < NC; j++) {
                    uint4 y = bvec[j];
                    mma_f16(acc[j], unpack_pair<0>(a), unpack_pair<0>(b), unpack_pair<1>(a), unpack_pair<1>(b), y.x,
                            y.y);
                    mma_f16(acc[j], unpack_pair<2>(a), unpack_pair<2>(b), unpack_pair<3>(a), unpack_pair<3>(b), y.z,
                            y.w);
                }
            }
        }
#pragma unroll
        for (int j = 0; j < NC; j++) {
            const float scale = scales[(blockIdx.y * NC + j) * nb + ib];
            const float sx = dx * scale, sz = dz * scale;
            sum[j][0] += acc[j][0] * sx;
            sum[j][1] += acc[j][1] * sx;
            sum[j][2] += acc[j][2] * sz;
            sum[j][3] += acc[j][3] * sz;
        }
    }
    // The 1024-row K/V projections would launch only 16 CTAs for a
    // small batch. Give each warp one quarter of K, then reduce in warp 0.
    if constexpr (split_k) {
        __shared__ float parts[3][NC][4][32];
        if (threadIdx.y != 0) {
#pragma unroll
            for (int j = 0; j < NC; j++) {
#pragma unroll
                for (int r = 0; r < 4; r++) {
                    parts[threadIdx.y - 1][j][r][l] = sum[j][r];
                }
            }
        }
        __syncthreads();
        if (threadIdx.y != 0) {
            return;
        }
#pragma unroll
        for (int t = 0; t < 3; t++) {
#pragma unroll
            for (int j = 0; j < NC; j++) {
#pragma unroll
                for (int r = 0; r < 4; r++) {
                    sum[j][r] += parts[t][j][r][l];
                }
            }
        }
    }
#pragma unroll
    for (int j = 0; j < NC; j++) {
#pragma unroll
        for (int r = 0; r < 4; r++) {
            int   ic  = col + 8 * j + (r & 1);
            float val = sum[j][r];
            if constexpr (residual && NC == 1) {
                val += __shfl_xor_sync(0xffffffffu, val, 2) * (1.f / 2048.f);
            } else if constexpr (residual && NC == 2) {
                val += sum[1][r] * (1.f / 2048.f);
            }
            if (ic < nc) {
                out[ic * nr + row + (r / 2) * 8] = val;
            }
        }
    }
}

template <int NC, bool residual, bool match_bf16 = false>
static void launch(ggml_backend_cuda_context & ctx,
                   const uint16_t *            q,
                   const half *                d,
                   const float *               y,
                   float *                     out,
                   int                         nb,
                   int                         nr,
                   int                         nc) {
    static_assert(!residual || (NC <= 2 && !match_bf16));
    int                         tiles = (nc + NC * 8 - 1) / (NC * 8);
    ggml_cuda_pool_alloc<uint4> packed(ctx.pool(), size_t(tiles) * NC * nb * 256);
    ggml_cuda_pool_alloc<float> scales(ctx.pool(), size_t(tiles) * NC * nb);
    pack_activations<NC, residual, match_bf16>
        <<<dim3(nb, tiles * NC), 128, 0, ctx.stream()>>>(y, packed.get(), scales.get(), nb, nc);
    if (nr == 1024 && nc <= 32) {
        gemm<NC, residual, match_bf16, true><<<dim3(nr / 16, tiles), dim3(32, 4), 0, ctx.stream()>>>(
            (const uint4 *) q, d, packed.get(), scales.get(), out, nb, nr, nc);
    } else {
        gemm<NC, residual, match_bf16, false><<<dim3(nr / 64, tiles), dim3(32, 4), 0, ctx.stream()>>>(
            (const uint4 *) q, d, packed.get(), scales.get(), out, nb, nr, nc);
    }
}

bool mul_mat(ggml_backend_cuda_context & ctx, const ggml_tensor * w, const ggml_tensor * x, ggml_tensor * dst) {
    GGML_ASSERT(!w->view_src && ggml_is_contiguous(w));
    if (x->type != GGML_TYPE_F32 || dst->type != GGML_TYPE_F32 || !ggml_is_contiguous(x) || !ggml_is_contiguous(dst) ||
        !ggml_is_matrix(x) || !ggml_is_matrix(dst)) {
        return false;
    }
    if (x->ne[1] > 65532 * 8 || (x->ne[1] + 32) * std::max(w->ne[0], w->ne[1]) > INT32_MAX) {
        return false;
    }
    const int    nb = w->ne[0] / 256, nr = w->ne[1], nc = x->ne[1];
    const auto * q     = (const uint16_t *) w->data;
    const auto * d     = (const half *) (q + nr * nb * 32);
    const auto * y     = (const float *) x->data;
    auto *       out   = (float *) dst->data;
    const bool   exact = selected_mode() == mode::exact;
    if (exact || ggml_prec_get_acc(dst) == GGML_PREC_F32 || (uintptr_t(y) % alignof(float2)) != 0) {
        // Tile several output rows and columns together to reuse the trits
        // and activations. Large batches keep the original cuBLAS arithmetic.
#define EXACT_CASE(C, R, U)                                                                      \
    case C:                                                                                      \
        exact_mv<C, R, U><<<nr / (R * 4), dim3(32, 4), 0, ctx.stream()>>>(q, d, y, out, nb, nr); \
        break
        switch (nc) {
            EXACT_CASE(1, 2, 4);
            EXACT_CASE(2, 2, 4);
            EXACT_CASE(3, 4, 2);
            EXACT_CASE(4, 4, 2);
            EXACT_CASE(5, 4, 1);
            EXACT_CASE(6, 4, 1);
            EXACT_CASE(7, 4, 1);
            EXACT_CASE(8, 4, 1);
            default:
                return false;
        }
#undef EXACT_CASE
    } else if (nc <= 4) {
        launch<1, true>(ctx, q, d, y, out, nb, nr, nc);
    } else if (nc <= 8) {
        launch<2, true>(ctx, q, d, y, out, nb, nr, nc);
    } else if (ggml_cuda_info().devices[ctx.device].prefer_fp32_acc) {
        // Match default BF16 input conversion in ggml_cuda_mul_mat_cublas.
        if (nc <= 16) {
            launch<2, false, true>(ctx, q, d, y, out, nb, nr, nc);
        } else {
            launch<4, false, true>(ctx, q, d, y, out, nb, nr, nc);
        }
    } else if (nc <= 16) {
        launch<2, false>(ctx, q, d, y, out, nb, nr, nc);
    } else {
        launch<4, false>(ctx, q, d, y, out, nb, nr, nc);
    }
    CUDA_CHECK(cudaGetLastError());
    return true;
}
}  // namespace loyal
