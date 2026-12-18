# Loyal 6GB CUDA optimization on Penguin, 2026-12-18

The new kernels delivered **10.62× the end-to-end throughput** for a batch
of 16 simultaneous 128-token completions. The server produced 2,048
output tokens in 12.36 s, down from 131.26 s. Direct decode across 16
sequences reached 198.62 tok/s, up from 16.40 tok/s.

For a single chat, the kernels alone improved median decode by **2.19×
on prose** and **2.42× on code**. Tenfold speedup for one chat remains
out of reach for this implementation. Fast mode can change outputs.

With the Q8_0 DFlash2 drafter, Loyal reached **61.00 tok/s on prose**
and **59.95 tok/s on code**. This is **5.66× and 6.18×** faster than
published Loyal and 5.9% and 29.5% faster than Inkling on decode.
It took about 1.5 seconds longer than Inkling to return the first token.
Adding the two median request times gives an effective tie at 25.60 s
for Loyal versus 25.49 s for Inkling. Only Loyal produced visible answers
within these token budgets. The tuned configuration used about 1.5 GiB
more GPU memory than Inkling.

[Build and run the CUDA overlay](../../../../images/llama-loyal/README.md)
or see [the original benchmark](../README.md).

## One chat

Each main row uses the [same prose and code inputs](../prompts.json),
one slot with 65,536 tokens of capacity, greedy decoding, seed 42,
an excluded 32-token warm-up and 512 generated tokens with EOS ignored.
Loyal used 1,847 and 1,852 input tokens with thinking disabled. Inkling
used 1,744 and 1,753 with `reasoning_effort=none`. Rates use the server's
timings. Time to first token (TTFT) and total wall time use the streaming
client's clock. Speedups compare decode rates to the same prompt on
published Loyal. Results are medians where more than one run is available.

| Prompt | Runtime | Runs | Prefill tok/s | Decode tok/s | Speedup | TTFT s | Wall s |
|---|---|---:|---:|---:|---:|---:|---:|
| Prose | Published | 3 | 244.7 | 10.77 | 1.00× | 7.55 | 55.00 |
| Prose | Fast | 3 | 414.1 | 23.56 | 2.19× | 4.47 | 26.16 |
| Prose | Fast + DFlash2 | 3 | 428.2 | 61.00 | 5.66× | 4.32 | 12.70 |
| Prose | Inkling + DSpark 2 | 3 | 633.1 | 57.61 | 5.35× | 2.81 | 11.63 |
| Code | Published | 3 | 235.5 | 9.70 | 1.00× | 7.87 | 60.56 |
| Code | Fast | 3 | 409.1 | 23.47 | 2.42× | 4.55 | 26.31 |
| Code | Fast + DFlash2 | 3 | 424.5 | 59.95 | 6.18× | 4.39 | 12.90 |
| Code | Inkling + DSpark 2 | 3 | 622.5 | 46.31 | 4.77× | 2.89 | 13.86 |

Each of the six Inkling requests exhausted its 512-token allowance on
reasoning, with no visible answer. The rates above include those tokens.
Loyal returned visible text right away after prefill. These timings alone
do not establish which model completes tasks better.

See [published Loyal](../loyal.jsonl), [fast](release-fast.jsonl),
[fast with DFlash2](release-draft.jsonl) and [Inkling](../inkling-2-mini.jsonl).
The exact mode was checked separately on identical token sequences and
with the direct decoder below.

### Output checks

The three fast prose results had the same visible text hash as stock.
Both incorrectly reported about 435 Gi of storage. Summing the 24 entries
once each gives 672 Gi. On code, the fast results agreed with one another
but diverged from stock after 1,707 characters. The first change was
`timeout_seconds` in place of `timeout`. Both code samples ended mid-method
at the token limit.

Fast mode called the mock weather function with Singapore and returned
the supplied temperature of 31. The numeric-replica JSON and CSV lookup
`service-17,3,525m,1216Mi,39Gi,3941` matched stock. These checks used normal
stopping with a 512-token cap. The weather response was synthetic.

With Q8_0 DFlash2, all three prose responses agreed with each other but
gave 497 Gi, still incorrect. The code outputs matched the fast runs without
a draft. The function call, weather result, JSON and CSV all passed again.

## Speculative decoding

[DFlash2 for Qwen3.8-27B](https://huggingface.co/incoai/Qwen3.8-27B-DFlash2-GGUF/tree/144eb06583b4fb0b6e54bc814b16a206a240f4d2)
was an experimental drafter for the
[Loyal checkpoint](https://huggingface.co/LoyalAI/loyal-6gb/tree/0508997ee518ecf7372cddf59200c83a694ab27f).
Loyal still evaluates the proposed tokens. This improves speed when it
accepts enough of them to cover the extra cost of drafting and verification.
The two models use different arithmetic. Greedy output can also change with
batch width.

One 128-token run per prompt made up each pilot. The configuration with
the highest geometric mean of the two decode rates was used for the
longer three-repeat comparison on those same prompts. Each configuration
used a separate server, one 32-token warm-up, 65,536 total context capacity,
Q8_0 draft K/V and FP16 target K/V. The build guide includes
[the exact draft files, hashes and flags](../../../../images/llama-loyal/README.md#optional-speculative-decoding).

| Drafter, max draft tokens | Prose tok/s | Code tok/s | Geometric mean |
|---|---:|---:|---:|
| [Q4_K_M, 7](pilot-q4-7.jsonl) | 44.50 | 58.64 | 51.08 |
| [Q4_K_M, 3](pilot-q4-3.jsonl) | 45.69 | 52.91 | 49.17 |
| [Q8_0, 7](pilot-q8-7.jsonl) | 49.49 | 56.58 | 52.92 |
| [Q8_0, 3](pilot-q8-3.jsonl) | 43.02 | 48.81 | 45.83 |

Q8_0 at depth seven led the pilots. All four returned the same 128-token
visible text for each prompt. Individual rankings vary with the prompt
and temperature of the GPU. The two warm Q4 pilots earlier in the day
were almost tied. The selection is specific to this small workload.

On the 512-token runs, Loyal accepted 1,161 of 2,595 proposed tokens on
prose (44.7%) and 1,158 of 2,601 on code (44.5%). Including the position
generated directly by Loyal in each round, this yielded about 4.1 tokens
per verification pass. Both models were fully offloaded (66/66 and 6/6).
The 26.56 MiB draft KV allocation was in addition to the 4,096 MiB target KV.

## 16 simultaneous requests

The [server client](../../../../images/llama-loyal/bench/server_bench.py)
submitted 16 distinct 32-token prompts in one native `/completion` HTTP
request. It checked that the server reported zero cached tokens, 32 input
tokens and the requested output length for every sequence. Both servers
used 16 slots of 4,096 tokens with 65,536 total capacity. Sampling was
greedy with seed 42 and EOS ignored. Neither server used a drafter.

These are **client wall times** on isolated loopback, including prompt
evaluation, checkpoint creation, generation and response handling. Rates
are generated tokens divided by wall time. Repeat −1 was a three-token
warm-up. The shorter batches use medians. The 128-token batch is a single
measurement per build. All rows count output tokens regardless of text.

| Tokens per request | Mode | Batches | Batch wall s | Total tok/s | Per request tok/s | Speedup |
|---:|---|---:|---:|---:|---:|---:|
| 13 | off | 3 | 15.23 | 13.66 | 0.85 | 1.00× |
| 13 | fast | 3 | 3.20 | 65.08 | 4.07 | 4.77× |
| 128 | off | 1 | 131.26 | 15.60 | 0.98 | 1.00× |
| 128 | fast | 1 | 12.36 | 165.63 | 10.35 | 10.62× |

The long batch produced 2,048 output tokens per run. Its reported decode
phase alone took about 127.88 s for stock and 10.52 s for fast mode.
The prompt phase and per-request setup take a larger share of short runs.
See [stock HTTP](http-off.jsonl) and [fast HTTP](http-fast.jsonl).

### Direct llama.cpp decode

The [C++ client](../../../../images/llama-loyal/bench/streams.cpp) runs
independent sequences with 32 prompt tokens each. The timer starts after
prefill. It includes the model, logit transfer and greedy selection. Each row
is the median of three runs after an excluded two-step warm-up. Runs use 32
generation steps at one stream and 12 at 16 streams. The production backend
has one slot. Dividing the aggregate by 16 gives the per-stream rate.

| Streams | Mode | Total tok/s | Per stream tok/s | Speedup |
|---:|---|---:|---:|---:|
| 1 | off | 11.77 | 11.77 | 1.00× |
| 1 | fast | 24.04 | 24.04 | 2.04× |
| 1 | exact | 15.21 | 15.21 | 1.29× |
| 16 | off | 16.40 | 1.02 | 1.00× |
| 16 | fast | 198.62 | 12.41 | 12.11× |
| 16 | exact | 28.78 | 1.80 | 1.76× |

Raw runs by stream count and mode are [one stock](streams-1-off.jsonl),
[one fast](release-1-fast.jsonl), [16 stock](streams-16-off.jsonl) and
[16 fast](release-16-fast.jsonl).

The exact runs used the same driver at [one](release-1-exact.jsonl) and [16](release-16-exact.jsonl) streams.

### Prompt processing

Standalone llama-bench prompt evaluation, mean of three repetitions, without
a drafter. This measures prefill on synthetic token inputs at the specified
width, separate from the longer streamed chat prompts.
See [stock](pp-off.jsonl) and [fast](release-pp.jsonl).

| Input tokens | Stock tok/s | Fast tok/s | Speedup |
|---:|---:|---:|---:|
| 16 | 15.88 | 292.42 | 18.41× |
| 32 | 31.44 | 387.21 | 12.31× |
| 512 | 259.37 | 466.23 | 1.80× |

## Why the speedup depends on the batch

The [published patch](https://huggingface.co/LoyalAI/loyal-6gb/blob/0508997ee518ecf7372cddf59200c83a694ab27f/runtime/llama-cpp-explicit-post.patch)
uses a CUDA matrix-vector kernel for up to eight columns. It decodes the
base-three digits for each product. At nine columns it switches to a full
matrix conversion followed by cuBLAS. For a small batch, the cost of writing
and rereading the expanded weights dominates.

[Fast mode](../../../../images/llama-loyal/loyal.cu) unpacks directly into
tensor core operands and reuses each weight tile across columns. Repacking
happens once at model load. It keeps the original trits and scales and costs
1.06 GiB of additional GPU memory. Exact mode uses the same storage with the
original order of additions for the matrix-vector path. It keeps the cuBLAS
path above eight columns and accelerates its conversion.

The table shows ratios of median stock time to median fast time for the seven
TQ1_0 projection shapes. One column corresponds to one input token in a
projection. At width 16 the range is **13.51× to 27.34×**.

| Output rows × input width | Count | 1 column | 8 columns | 16 columns | Stock µs at 16 | Fast µs at 16 |
|---|---:|---:|---:|---:|---:|---:|
| 1,024 × 5,120 | 32 | 1.47× | 4.06× | 13.51× | 156.8 | 11.6 |
| 6,144 × 5,120 | 48 | 1.68× | 5.54× | 25.02× | 1,221.8 | 48.8 |
| 10,240 × 5,120 | 48 | 1.54× | 6.41× | 26.24× | 2,008.2 | 76.5 |
| 12,288 × 5,120 | 16 | 1.54× | 5.50× | 22.93× | 2,437.8 | 106.3 |
| 17,408 × 5,120 | 128 | 1.63× | 6.62× | 27.34× | 3,459.0 | 126.5 |
| 5,120 × 6,144 | 64 | 1.59× | 5.91× | 25.68× | 1,242.0 | 48.4 |
| 5,120 × 17,408 | 64 | 1.57× | 5.85× | 26.13× | 3,436.0 | 131.5 |

[Layer driver](../../../../images/llama-loyal/bench/layers.cpp) measurements
include the weight or activation conversions, the CUDA graph and the final
synchronization. Each graph cycles through enough distinct checkpoint
matrices for at least 64 MiB of source weights, or all available matrices for
the smallest shape. Three warm-up passes precede three timed samples with
alternating order. Each sample uses eight passes at widths 1–8 and two above
that. Stock and optimized graphs see identical seeded normal inputs. The
driver checks the first output matrix of each pair. The 140 combinations in
[fast](layers-fast.jsonl) range from 1.47× to 27.51×, with relative RMS
error at most 1.37 × 10⁻⁵. All 140 [exact](layers-exact.jsonl) comparisons
were bitwise equal. Inkling was resident but idle during the layer runs.

Weighting these isolated timings by the count of each shape gives
50.16 → 31.37 ms for all 400 projections at width one and 941.21 →
35.80 ms at width 16. These estimates exclude all other model operations.
The single-column estimate corresponds to about 200 GB/s for the packed
matrices alone, already 89% of nominal peak. Cache behavior, clocks and
power draw differ from a continuous full-model run.

### Single-token bandwidth estimate

Penguin reports a 7,001 MHz memory clock and a 128-bit bus, giving about
224 GB/s peak. A [512 MiB CUDA read](diagnostics.txt) measured about 195 GB/s. For
a single unshared forward pass, streaming only the 5.131 GB of stock
ternary matrices and the 0.546 GB Q3_K output head consumes about 25 ms
even at peak bandwidth. This is an optimistic **39.5 tokens/s** before
attention, state updates, the other weights and launch overhead. Repacking
increases those reads to 6.818 GB, about **32.9 tokens/s** at peak.

Ten times the stock chat rates would require 107.7 and 97.0 tokens/s.
Speculative decoding can clear the single-pass limit when Loyal accepts
multiple tokens per pass. The drafter and verification also take time.

## Numerical fidelity

[Comparison](../../../../images/llama-loyal/bench/compare.py) used identical
input token sequences for both runtimes, without a draft. This keeps one
early change in a generated token from dominating every subsequent result.
For one sequence, the harness captured the last prefill position and 64
continuation positions. For 16 sequences it captured the last prefill
position and 12 continuation positions per sequence. Each position has
248,320 FP32 logits. KL is the divergence from the stock softmax to the
candidate softmax, in nats.

| Mode | Streams | Matching top token | Relative RMS | Mean KL | Largest absolute logit change |
|---|---:|---:|---:|---:|---:|
| fast | 1 | 64/65 | 0.00224 | 1.74e-05 | 0.06352 |
| fast | 16 | 207/208 | 0.00392 | 4.82e-05 | 0.09014 |
| exact | 1 | 65/65 | 0 | 0 | 0 |
| exact | 16 | 208/208 | 0 | 0 | 0 |

A byte comparison of all 17 exact files against stock matched all 67,791,360
logits. Fast mode picked the same top token at **271 of 273 positions**.
On the two disagreements, the stock margins over the competing tokens were
0.00587 and 0.01604. Small shifts in scores can change a greedy answer.
See the [full comparison](release-quality.jsonl) and
[the two changes](token-changes.jsonl). The token strings in that file
use the GGUF vocabulary's original encoding. This sample measures numerical
agreement on a short fixed continuation, with no claims about wider accuracy.

### Validation scope

All 400 TQ1_0 tensors were uploaded to the new GPU buffer and read back.
The round trip matched every byte, covering 24,326,963,200 weights and
95,027,200 FP16 scales. The private layout uses 6,271,795,200 bytes on
the GPU for these tensors versus 5,131,468,800 in the file. The published
Hadamard rotations and signs, embeddings and output projection were preserved.

NVIDIA Compute Sanitizer checked the `loyal` kernels on one actual matrix
of each shape. Memcheck covered both modes at widths 1–9, 15–17, 31–33
and 512. Synccheck and racecheck covered fast mode at 1, 5, 9, 17 and 33.
There were no reported errors or race warnings.
See the [diagnostic summaries](diagnostics.txt).

## Environment and reproduction

- Penguin, NVIDIA RTX 2000 Ada Generation, 16,380 MiB, driver 595.112.07,
  55 W configured limit, Ryzen 9 9955HX. All full model trials ran with
  Inkling paused and 66/66 Loyal layers offloaded.
- Same [checkpoint and published runtime](../README.md#versions) as the
  baseline. The [build instructions](../../../../images/llama-loyal/README.md)
  include the pinned sources, hashes, compiler image, per-mode commands and
  clients. The overlay defaults to the original path. Choose
  `GGML_CUDA_LOYAL=fast` or `GGML_CUDA_LOYAL=exact` before loading.
- Release build, CUDA 13.2, SM 89, full GPU offload, flash attention,
  FP16 K/V for Loyal, batch and microbatch 512, 16 CPU threads. The
  llama-server runs used a 16 GiB host prompt cache with prompt reuse
  disabled on each benchmark request. Load time and WAN latency are excluded.
- Chat and HTTP used a local isolated server. The original one-slot
  results come from the [earlier comparison](../README.md) the same day.
  Stock direct decode, reference logits and stock llama-bench prefill came
  from the first kernel trial. Both HTTP modes, fast chat without a draft
  and fast direct decode ran in the release window. The verification
  window covered both sets of optimized logits, optimized prefill, draft
  selection, draft-assisted chat and exact direct decode. The stock
  reference used a separate build with only the publisher patch.
  The layer driver uses both buffer types in the same binary.
- GPU samples use UTC, at one-second intervals. Columns are timestamp,
  power draw (W), power limit (W), GPU temperature (°C), utilization (%),
  SM frequency (MHz), device memory used (MiB), software thermal slowdown
  and hardware thermal slowdown. Stages mark start times in UTC. The
  first trial includes development builds that have since changed.

The [first window](first-stages.log) reached 88°C in
[551 samples](first-gpu.csv). The [release window](release-stages.log)
reached 93°C in [456 samples](release-gpu.csv). No thermal slowdown
flags appeared in either trace. During single-slot fast mode, peak
GPU memory was 11,188 MiB. It was 13,394 MiB in the 16-slot HTTP run.

The thermal guard stopped the release window at 93°C during the Q8 warm-up.
The completed server measurements above preceded that stop. For traceability,
the first [Q4 depth 7](warm-q4-7.jsonl), [Q4 depth 3](warm-q4-3.jsonl)
and [partial Q8](stopped-q8-warmup.jsonl) data are retained separately.
The selection table uses fresh pilots with cooldowns. A Q8 warm-up alone
cannot establish the cause of the temperature spike after sustained load.

The [verification window](verification-stages.log) began with the GPU at
52°C, used a 90°C stop and cooled to 65°C before the full DFlash2 trial.
It finished in 4 min 31 s. [All 273 GPU samples](verification-gpu.csv)
were free of thermal slowdown flags. Peak temperature was 82°C. The
single-slot server with the Q8_0 draft peaked at 13,816 MiB. The highest
sample, 13,992 MiB, came during the separate 16-sequence exact checks.

Each full-model window temporarily paused only the llama backend. Each
had an exit handler and an independent recovery timer. Inkling was restored
after each window. After the last one, the Deployment spec matched the
original with one Ready replica, the temporary annotation removed, Flux
Ready and the timer inactive. An unauthenticated model request returned
401 and a private authenticated stream from Inkling returned `OK`.
This was the recovery check before the separate [GitOps cutover](../../../llama.md).
