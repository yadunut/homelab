// Included by ggml-cuda.cu after the ordinary buffer definitions.
#pragma once

#include "loyal.cuh"

namespace loyal {

static size_t packed_size(ggml_backend_buffer_type_t buft, const ggml_tensor * t) {
    if (t->type != GGML_TYPE_TQ1_0) {
        return ggml_backend_cuda_buffer_type_get_alloc_size(buft, t);
    }
    // One ushort per lane (eight ternary values) + one half scale per block.
    return size_t(ggml_nelements(t) / QK_K) * (32 * sizeof(uint16_t) + sizeof(half));
}

static bool is_buffer(ggml_backend_buffer_type_t buft) {
    return buft && buft->iface.get_alloc_size == packed_size;
}

static bool is_packed(const ggml_tensor * t) {
    return t->type == GGML_TYPE_TQ1_0 && t->buffer && is_buffer(t->buffer->buft);
}

static void set_tensor(ggml_backend_buffer_t buffer, ggml_tensor * t, const void * data, size_t offset, size_t size) {
    if (t->type != GGML_TYPE_TQ1_0) {
        // The loader places the F32 Hadamard rotation and sign vectors on the same buffer type.
        ggml_backend_cuda_buffer_set_tensor(buffer, t, data, offset, size);
        return;
    }
    GGML_ASSERT(!t->view_src && offset == 0 && size == ggml_nbytes(t));
    ggml_cuda_set_device(((ggml_backend_cuda_buffer_context *) buffer->context)->device);
    set_weights(t->data, data, t->ne[0] / QK_K, t->ne[1]);
}

static void get_tensor(ggml_backend_buffer_t buffer, const ggml_tensor * t, void * data, size_t offset, size_t size) {
    if (t->type != GGML_TYPE_TQ1_0) {
        ggml_backend_cuda_buffer_get_tensor(buffer, t, data, offset, size);
        return;
    }
    GGML_ASSERT(!t->view_src);
    ggml_cuda_set_device(((ggml_backend_cuda_buffer_context *) buffer->context)->device);
    read_weights(data, t->data, t->ne[0] / QK_K, t->ne[1], offset, size);
}

static ggml_backend_buffer_t allocate(ggml_backend_buffer_type_t buft, size_t size) {
    auto buffer = ggml_backend_cuda_buffer_type_alloc_buffer(buft, size);
    if (buffer) {
        // In this llama.cpp revision the CUDA copy fast paths identify raw
        // buffers by free_buffer. Force cross-layout copies through get/set.
        buffer->iface.free_buffer = [](ggml_backend_buffer_t b) {
            ggml_backend_cuda_buffer_free_buffer(b);
        };
        buffer->iface.set_tensor    = set_tensor;
        buffer->iface.get_tensor    = get_tensor;
        // Immutable model weights are uploaded whole, never as raw device slices.
        buffer->iface.set_tensor_2d = nullptr;
        buffer->iface.get_tensor_2d = nullptr;
        buffer->iface.set_tensor_n  = nullptr;
        buffer->iface.get_tensor_n  = nullptr;
        buffer->iface.cpy_tensor    = nullptr;
        buffer->iface.cpy_tensor_n  = nullptr;
    }
    return buffer;
}

static ggml_backend_buffer_type_t buffer_type(ggml_backend_buffer_type_t base, const ggml_tensor * t) {
    if (!t || t->type != GGML_TYPE_TQ1_0 || !base || selected_mode() == mode::disabled) {
        return base;
    }
    if (!ggml_backend_buft_is_cuda(base) || is_buffer(base)) {
        return base;
    }
    auto *     ctx = (ggml_backend_cuda_buffer_type_context *) base->context;
    int        id  = ctx->device;
    const auto k = t->ne[0], m = t->ne[1];
    // Restrict the alternate storage to the seven validated projection shapes.
    const bool known = (k == 5120 && (m == 1024 || m == 6144 || m == 10240 || m == 12288 || m == 17408)) ||
                       ((k == 6144 || k == 17408) && m == 5120);
    if (!known || !ampere_mma_available(ggml_cuda_info().devices[id].cc) || !ggml_is_matrix(t) ||
        !ggml_is_contiguous(t) || t->view_src) {
        return base;
    }
    static std::mutex                            mutex;
    std::lock_guard<std::mutex>                  lock(mutex);
    static ggml_backend_buffer_type              bufts[GGML_CUDA_MAX_DEVICES]    = {};
    static ggml_backend_cuda_buffer_type_context contexts[GGML_CUDA_MAX_DEVICES] = {};
    auto &                                       packed                          = bufts[id];
    if (!packed.context) {
        packed                      = *base;
        contexts[id]                = { id, ctx->name + "_Loyal" };
        packed.context              = &contexts[id];
        packed.iface.get_alloc_size = packed_size;
        packed.iface.alloc_buffer   = allocate;
    }
    return &packed;
}

}  // namespace loyal
