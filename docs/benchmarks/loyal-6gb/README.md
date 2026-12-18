# Loyal 6GB on Penguin, 2026-12-18

This historical run used the publisher's CUDA implementation. The
[follow-up](optimized/README.md) measures the optimized kernels with
the same checkpoint. Loyal with DFlash2 subsequently overtook Inkling
on both single-chat decode rates.

At 55 W, Inkling generated tokens 5.3 times
as fast on prose and 4.8 times as fast on code. Loyal used about 2 GiB less
VRAM and began returning visible text immediately after prefill. Inkling spent
the entire 512-token allowance on reasoning in all six runs, even with
`reasoning_effort=none`. These rates include reasoning tokens. They do not
measure time to a correct, complete answer.

## Main results

Medians of three uncached requests per row. TTFT includes reasoning.

| Model and prompt | Input tokens | Prefill tok/s | Decode tok/s | TTFT s | Wall s |
|---|---:|---:|---:|---:|---:|
| Inkling, prose | 1,744 | 633.1 | 57.61 | 2.81 | 11.63 |
| Loyal, prose | 1,847 | 244.7 | 10.77 | 7.55 | 55.00 |
| Inkling, code | 1,753 | 622.5 | 46.31 | 2.89 | 13.86 |
| Loyal, code | 1,852 | 235.5 | 9.70 | 7.87 | 60.56 |

For comparison, the [November 49 W runs](../../inkling-benchmark.md) on
these prompts measured Inkling Q2 with DSpark at 45.6 / 37.0 tok/s,
Inkling IQ3 with DSpark at 34.9 / 33.5 and Qwen IQ3 with MTP at
17.9–20.4 / 18.4–20.5. Power limits differed from this run.

Loyal offloaded all 66 layers to the GPU and used a 4,096 MiB KV buffer.
The name “6GB” describes the download. Peak total GPU memory was 10,272 MiB
for Loyal and 12,278 MiB for Inkling.

## Earlier prompts

Generation rates on the September prompts with a 256-token output budget.

| Configuration | GPU cap | Runs per prompt | Library tok/s | YAML tok/s |
|---|---:|---:|---:|---:|
| Inkling Q2 + DSpark 2 | 55 W | 2 | 37.67 | 42.55 |
| Loyal TQ1_0 | 55 W | 1 | 9.75 | 9.78 |
| Qwen IQ3 + MTP 3, September | 70 W | 2 | 21.87 | 30.77 |
| Bonsai 2 PTQ1_0, September | 70 W | 2 | 22.93 | 22.91 |
| Bonsai 2 PQ2_0, September | 70 W | 2 | 24.29 | 24.48 |

Only one complete Loyal pair fit in the eight-minute measurement window.
The short checks queued on the same single slot during the transition to
these older prompts. This table uses server decode rates only. Client wall
times for those requests include queueing. All six main measurements per
model completed before any short check ran.

## Response checks

Loyal's three greedy prose responses were identical. Each reported 435 Gi
of storage. Summing the 24 listed volumes once each gives 672 Gi
(`24 × (5 + 51) / 2`). Its code stopped partway through a method when it hit
the token limit. Inkling gave no visible content for either of these long
prompts within the budget.

Both models called `get_weather` with city `Singapore` and used the supplied
31°C result. Both produced valid JSON with numeric replicas and returned the
expected CSV row `service-17,3,525m,1216Mi,39Gi,3941`.

## Method

Both servers ran on Penguin's RTX 2000 Ada Generation (16,380 MiB, driver
595.112.07) at the existing 55 W cap. The client ran on Penguin and used the
OpenAI chat completions endpoint directly. Inkling ran in its production pod.
Loyal ran separately in rootless Podman on loopback. Model loading, LiteLLM and
WAN latency are excluded.

Both used one slot, 65,536 tokens of context capacity, full GPU offload, flash
attention, FP16 K/V, batch and microbatch 512, 16 CPU threads and a 16 GiB host
prompt cache. Requests used greedy sampling, seed 42 and no prompt reuse. The
fixed-length requests ignored EOS. Each server had an excluded 32-token warm-up.
Decode and prefill rates come from llama.cpp timings. Wall time and time to first
streamed token come from the client. First token includes reasoning. Tokenizers
differ, and these short inputs do not measure a full 64K context.

- The [November workload](../../inkling-benchmark.md) uses the same synthetic
  Kubernetes inventory for an operational review and an asyncio job queue.
  Three streamed runs per prompt, 512 generated tokens each.
- The September workload asks for a library essay
  and a Python validator for YAML worker records. One Loyal run and two Inkling runs per
  prompt, 256 generated tokens each, without streaming.
- The short tasks allow normal stopping with a 512-token cap per request. They
  cover a synthetic Singapore weather function, JSON formatting and a CSV
  inventory lookup. No real tool was called.

## Versions

- Inkling 2 Mini UD-Q2_K_XL, Q8_0 DSpark depth 2, Unsloth
  `b12649-mix-c7059d6` at revision `2352f8ea3298`.
  Requests used `reasoning_effort=none`.
- [LoyalAI/loyal-6gb](https://huggingface.co/LoyalAI/loyal-6gb/tree/0508997ee518ecf7372cddf59200c83a694ab27f)
  TQ1_0, no drafter. Verified SHA-256 of `loyal-6gb.gguf`
  `fd6c4ab8bad7bd626b70c14fe139818b2501c54ced96130672afc01aed8ec079`.
  Built [llama.cpp](https://github.com/ggml-org/llama.cpp/tree/1f1e6cb26a478c772d8d1c1d456f62ecd1a3be6c)
  with Loyal's `runtime/llama-cpp-explicit-post.patch`, CUDA 13.2, SM 89,
  Release mode. Used `--reasoning-format deepseek` and request options
  `chat_template_kwargs.enable_thinking=false` and `presence_penalty=0` to
  match the greedy benchmark. The publisher's recommended sampling settings
  for tool use differ.

## Reading the data

The JSONL files contain one record per completed request, including warm-up.
`timings.predicted_per_second` measures generation and
`timings.prompt_per_second` measures prefill. `first_s` and `visible_s` apply to
streaming only. `output_sha256` hashes visible text, so responses with only
reasoning share the hash of an empty string. [prompts.json](prompts.json)
contains the November prompts. The September workload is reported for
historical comparison.

GPU CSV columns are local timestamp (Singapore), power draw and cap in watts,
temperature in °C, utilization percent, SM clock MHz, total VRAM used in MiB,
and software and hardware thermal slowdown flags. Samples are one second
apart. The GPU started cooler for Inkling (41°C) than for Loyal (65°C).
This is a live-system comparison. Neither repeated greedy outputs nor the
small set of functional checks establish general model quality.

Peak temperatures were 76°C for Inkling and 89°C for Loyal. No thermal
slowdown flags were active in the 140 Inkling or 480 Loyal samples.
See [Inkling timings](inkling-2-mini.jsonl), [Loyal timings](loyal.jsonl),
[Inkling GPU samples](inkling-2-mini-gpu.csv) and [Loyal GPU samples](loyal-gpu.csv).

## Restoration

The GPU could not hold both servers. The local backend paused twice, first
for an offload check that needed more verbose logging and then for the timed
run. Only the llama Deployment was excluded from reconciliation and scaled
down temporarily. Both recovery timers are inactive. The temporary server,
weights and build files were removed. The live Deployment spec matched the
saved original after restoration, with one Ready replica, the temporary
annotation removed and Flux Ready. The Service rejected an unauthenticated
model listing with HTTP 401, and an authenticated stream returned `OK`
from `inkling-2-mini`. No deployment manifests or model aliases changed.
