#pragma once

#include "common.cuh"

#include <cstdlib>
#include <cstring>

namespace loyal {

enum class mode { disabled, exact, fast };

inline mode selected_mode() {
    static const mode selected = [] {
        const char * value = getenv("GGML_CUDA_LOYAL");
        if (value && !strcmp(value, "fast")) {
            return mode::fast;
        }
        if (value && !strcmp(value, "exact")) {
            return mode::exact;
        }
        return mode::disabled;
    }();
    return selected;
}

void set_weights(void * dst, const void * src, int nb, int nr);
void read_weights(void * dst, const void * src, int nb, int nr, size_t offset, size_t size);
bool mul_mat(ggml_backend_cuda_context & ctx, const ggml_tensor * w, const ggml_tensor * x, ggml_tensor * dst);
void expand(const ggml_tensor * w, half * dst, cudaStream_t stream);
void expand(const ggml_tensor * w, nv_bfloat16 * dst, cudaStream_t stream);
void expand(const ggml_tensor * w, float * dst, cudaStream_t stream);

}  // namespace loyal
