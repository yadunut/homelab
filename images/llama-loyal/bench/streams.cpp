// Time fixed-length greedy generation for independent sequences (one token per
// sequence per step). Supplying a dump prefix instead forces identical text
// through each model for distribution comparisons. Discard timings in that mode.
#include "llama.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <stdexcept>
#include <string>
#include <vector>
using namespace std;
using Clock = chrono::steady_clock;

static double now() {
    return chrono::duration<double>(Clock::now().time_since_epoch()).count();
}

static void check(bool ok) {
    if (!ok) {
        throw runtime_error("invalid llama result");
    }
}

static int argmax(const float * p, int nv) {
    int best = 0;
    for (int i = 1; i < nv; i++) {
        if (p[i] > p[best]) {
            best = i;
        }
    }
    return best;
}

static void add(llama_batch_ext * batch, int s, int pos, int tok, bool logits) {
    int id = llama_batch_ext_add_token(batch, s, tok);
    check(id >= 0 && llama_batch_ext_set_pos(batch, id, &pos) && llama_batch_ext_set_output_logits(batch, id, logits));
}

int main(int argc, char ** argv) {
    if (argc < 6 || argc > 7) {
        fprintf(stderr, "usage: streams model.gguf sequences steps repeats n_ctx [dump prefix]\n");
        return 1;
    }
    setbuf(stdout, nullptr);
    int  ns = atoi(argv[2]), nt = atoi(argv[3]), reps = atoi(argv[4]), ctx = atoi(argv[5]);
    bool dump = argc > 6;
    check(ns >= 1 && ns <= 32 && nt > 0 && nt <= 1000000 && reps > 0);
    const int np = ns > 16 ? 16 : 32;
    check(ctx >= ns * (np + nt + 2));
    llama_backend_init();
    auto mp         = llama_model_default_params();
    mp.n_gpu_layers = 99;
    auto * model    = llama_model_load_from_file(argv[1], mp);
    check(model);
    auto * vocab = llama_model_get_vocab(model);
    int    nv    = llama_vocab_n_tokens(vocab);
    auto   cp    = llama_context_default_params();
    cp.n_ctx     = ctx;
    cp.n_batch   = 512;
    cp.n_ubatch  = 512;
    cp.n_seq_max = ns;
    cp.n_threads = cp.n_threads_batch = 16;
    cp.type_k = cp.type_v = GGML_TYPE_F16;
    cp.kv_unified         = ns > 1;
    cp.flash_attn_type    = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    auto * lc             = llama_init_from_model(model, cp);
    check(lc);
    auto * batch = llama_batch_ext_init(lc);
    check(batch);
    vector<vector<llama_token>> prompts(ns);
    for (int s = 0; s < ns; s++) {
        string prompt = "Request " + to_string(s + 101) + ". Write a clear, detailed report about service-" +
                        to_string(s) +
                        " and explain how to handle its Kubernetes upgrade. Include a numbered list of validation and "
                        "recovery steps, with examples.";
        prompt +=
            "\n\n1. Establish a baseline. Check the running image and record the current number of Ready replicas. "
            "Verify that the database has a recent backup and can be restored.\n"
            "2. Apply a rolling update to the canary and inspect the application logs for errors. Monitor latency and "
            "request failures for several minutes.\n"
            "3. If error rates rise, pause the rollout, revert to the previous image and confirm that all replicas are "
            "serving traffic again.\n";
        auto & t = prompts[s];
        t.resize(512);
        int count = llama_tokenize(vocab, prompt.data(), prompt.size(), t.data(), t.size(), false, false);
        check(count >= np && (!dump || count >= np + std::max(nt, 2)));
        t.resize(count);
    }
    vector<int>    next(ns);
    vector<FILE *> dumps;
    if (dump) {
        for (int i = 0; i < ns; i++) {
            auto * f = fopen((string(argv[6]) + "-" + to_string(i) + ".f32").c_str(), "wb");
            check(f);
            dumps.push_back(f);
        }
    }
    auto decode = [&](bool prefill, int step, int rep) {
        llama_batch_ext_clear(batch);
        for (int s = 0; s < ns; s++) {
            if (prefill) {
                for (int p = 0; p < np; p++) {
                    add(batch, s, p, prompts[s][p], p == np - 1);
                }
            } else {
                add(batch, s, np + step, dump ? prompts[s][np + step] : next[s], true);
            }
        }
        check(llama_process(lc, LLAMA_PROCESS_TYPE_DECODE, batch) == 0);
        const auto * logits = llama_get_logits(lc);
        check(logits);
        int failed = 0;
#pragma omp parallel for num_threads(16) if (ns > 1) reduction(| : failed)
        for (int s = 0; s < ns; s++) {
            const float * row = logits + s * nv;
            if (dump && rep >= 0 && fwrite(row, sizeof(float), nv, dumps[s]) != size_t(nv))
                failed = 1;
            next[s] = argmax(row, nv);
            if (!isfinite(row[next[s]]))
                failed = 1;
        }
        check(!failed);
    };
    for (int r = -1; r < reps; r++) {
        llama_memory_clear(llama_get_memory(lc), true);
        double pre = now();
        decode(true, 0, r);
        pre          = now() - pre;
        int    steps = r < 0 ? 2 : nt;
        double t     = now();
        for (int j = 0; j < steps; j++) {
            decode(false, j, r);
        }
        double sec = now() - t;
        printf(
            "{\"streams\":%d,\"steps\":%d,\"ctx\":%d,\"repeat\":%d,\"prefill_s\":%.7f,\"seconds\":%.7f,\"tps\":%.5f,"
            "\"per_stream\":%.5f,\"last\":[",
            ns, steps, ctx, r, pre, sec, ns * steps / sec, steps / sec);
        for (int j = 0; j < ns; j++) {
            printf("%s%d", j ? "," : "", next[j]);
        }
        puts("]}");
    }
    for (auto f : dumps) {
        check(fclose(f) == 0);
    }
    llama_batch_ext_free(batch);
    llama_free(lc);
    llama_model_free(model);
    llama_backend_free();
}
