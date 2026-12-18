// Time the actual CUDA graph dispatch, including any input or weight conversions.
// The stock and packed graphs use the same tensors from the GGUF and the same input.
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cuda.h"
#include "ggml.h"
#include "gguf.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <stdexcept>
#include <vector>

using repack_fn = ggml_backend_buffer_type_t (*)(ggml_backend_buffer_type_t, const ggml_tensor *);
using Clock     = std::chrono::steady_clock;

static void check(bool ok, const char * message) {
    if (!ok) {
        throw std::runtime_error(message);
    }
}

struct Weights {
    ggml_context *             ctx = ggml_init({ 1 << 20, nullptr, true });
    ggml_backend_buffer_t      buffer;
    std::vector<ggml_tensor *> matrices;

    Weights(ggml_backend_buffer_type_t type, int k, int m, size_t count) {
        for (size_t i = 0; i < count; ++i) {
            matrices.push_back(ggml_new_tensor_2d(ctx, GGML_TYPE_TQ1_0, k, m));
        }
        buffer = ggml_backend_alloc_ctx_tensors_from_buft(ctx, type);
        check(buffer, "cannot allocate weights");
        ggml_backend_buffer_set_usage(buffer, GGML_BACKEND_BUFFER_USAGE_WEIGHTS);
    }

    Weights(const Weights &) = delete;

    ~Weights() {
        ggml_backend_buffer_free(buffer);
        ggml_free(ctx);
    }
};

struct Workload {
    ggml_context *        ctx   = ggml_init({ 2 << 20, nullptr, true });
    ggml_cgraph *         graph = ggml_new_graph_custom(ctx, 512, false);
    ggml_backend_buffer_t buffer;
    ggml_backend_t        device;
    ggml_tensor *         result = nullptr;
    int                   count  = 0;

    Workload(ggml_backend_t backend, const Weights & weights, int k, int n, const std::vector<float> & input) :
        device(backend) {
        auto x = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, k, n);
        for (auto w : weights.matrices) {
            auto y = ggml_mul_mat(ctx, w, x);
            ggml_build_forward_expand(graph, y);
            if (!result) {
                result = y;
            }
            ++count;
        }
        buffer = ggml_backend_alloc_ctx_tensors(ctx, device);
        check(buffer, "cannot allocate activations");
        ggml_backend_tensor_set(x, input.data(), 0, ggml_nbytes(x));
    }

    Workload(const Workload &) = delete;

    ~Workload() {
        ggml_backend_buffer_free(buffer);
        ggml_free(ctx);
    }

    double run(int passes) {
        auto start = Clock::now();
        for (int i = 0; i < passes; i++) {
            check(ggml_backend_graph_compute_async(device, graph) == GGML_STATUS_SUCCESS, "CUDA graph failed");
        }
        ggml_backend_synchronize(device);
        return std::chrono::duration<double, std::micro>(Clock::now() - start).count() / count / passes;
    }

    std::vector<float> read() {
        std::vector<float> data(ggml_nelements(result));
        ggml_backend_tensor_get(result, data.data(), 0, ggml_nbytes(result));
        return data;
    }
};

int main(int argc, char ** argv) {
    if (argc < 2) {
        std::fprintf(stderr, "usage: GGML_CUDA_LOYAL=fast|exact layers model.gguf [columns ...]\n");
        return 1;
    }
    setbuf(stdout, nullptr);
    auto device = ggml_backend_cuda_init(0);
    auto base   = ggml_backend_cuda_buffer_type(0);
    auto pack   = (repack_fn) ggml_backend_reg_get_proc_address(ggml_backend_cuda_reg(), "ggml_cuda_loyal_buffer_type");
    check(device && pack, "CUDA Loyal backend is required");
    ggml_context * metadata = nullptr;
    auto           gguf     = gguf_init_from_file(argv[1], { true, &metadata });
    auto           f        = fopen(argv[1], "rb");
    check(f && gguf, "GGUF unavailable");
    std::map<std::pair<int, int>, std::vector<size_t>> groups;
    for (int64_t i = 0; i < gguf_get_n_tensors(gguf); i++) {
        if (gguf_get_tensor_type(gguf, i) != GGML_TYPE_TQ1_0) {
            continue;
        }
        auto t = ggml_get_tensor(metadata, gguf_get_tensor_name(gguf, i));
        check(t && ggml_is_matrix(t), "expected a TQ1_0 matrix");
        groups[{ t->ne[0], t->ne[1] }].push_back(gguf_get_data_offset(gguf) + gguf_get_tensor_offset(gguf, i));
    }
    gguf_free(gguf);
    ggml_free(metadata);
    check(!groups.empty(), "no ternary weights");
    std::vector<int> sizes;
    for (int i = 2; i < argc; i++) {
        int n = std::atoi(argv[i]);
        check(n >= 1 && n <= 512, "column count out of range");
        sizes.push_back(n);
    }
    if (sizes.empty()) {
        sizes = { 1, 2, 4, 5, 8, 9, 15, 16, 17, 31, 32, 33, 128, 512 };
    }
    for (const auto & [shape, offsets] : groups) {
        auto [k, m]        = shape;
        const size_t bytes = ggml_row_size(GGML_TYPE_TQ1_0, k) * m;
        const size_t count = std::min(offsets.size(), ((size_t(64) << 20) + bytes - 1) / bytes);
        Weights      stock(base, k, m, count);
        auto         type = pack(base, stock.matrices[0]);
        check(type != base, "opt-in mode required for this model");
        Weights              loyal(type, k, m, count);
        std::vector<uint8_t> raw(bytes), out(bytes);
        for (size_t i = 0; i < count; i++) {
            check(fseek(f, offsets[i], SEEK_SET) == 0 && fread(raw.data(), 1, bytes, f) == bytes, "cannot read weight");
            ggml_backend_tensor_set(stock.matrices[i], raw.data(), 0, bytes);
            ggml_backend_tensor_set(loyal.matrices[i], raw.data(), 0, bytes);
            ggml_backend_tensor_get(loyal.matrices[i], out.data(), 0, bytes);
            check(raw == out, "weight readback failed");
        }
        for (int n : sizes) {
            std::mt19937                    rng(31415);
            std::normal_distribution<float> normal;
            std::vector<float>              input(size_t(k) * n);
            for (auto & v : input) {
                v = normal(rng);
            }
            Workload a(device, stock, k, n, input), b(device, loyal, k, n, input);
            a.run(3);
            b.run(3);
            double    before[3], after[3];
            const int rounds = n <= 8 ? 8 : 2;
            for (int i = 0; i < 3; i++) {
                if (i % 2 == 0) {
                    before[i] = a.run(rounds);
                    after[i]  = b.run(rounds);
                } else {
                    after[i]  = b.run(rounds);
                    before[i] = a.run(rounds);
                }
            }
            std::sort(before, before + 3);
            std::sort(after, after + 3);
            auto   ref = a.read(), got = b.read();
            double sq = 0, norm = 0, largest = 0;
            size_t neq = 0;
            for (size_t i = 0; i < ref.size(); i++) {
                check(std::isfinite(ref[i]) && std::isfinite(got[i]), "non-finite output");
                double err = double(ref[i]) - got[i];
                sq += err * err;
                norm += double(ref[i]) * ref[i];
                largest = std::max(largest, std::abs(err));
                neq += std::memcmp(&ref[i], &got[i], sizeof(float)) != 0;
            }
            check(norm > 0, "zero reference norm");
            std::printf(
                R"({"m":%d,"k":%d,"n":%d,"matrices":%zu,"calls_per_sample":%zu,"stock_us":%.4f,"optimized_us":%.4f,"ratio":%.4f,"different":%zu,"rms_relative":%.8g,"max_absolute":%.8g})"
                "\n",
                m, k, n, count, count * rounds, before[1], after[1], before[1] / after[1], neq, std::sqrt(sq / norm),
                largest);
        }
    }
    fclose(f);
    ggml_backend_free(device);
}
