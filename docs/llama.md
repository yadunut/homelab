# Local inference

Penguin serves `loyal-6gb` with the [optimized CUDA runtime](../images/llama-loyal/README.md)
and Q8_0 DFlash2 at depth seven. The [CUDA comparison](benchmarks/loyal-6gb/optimized/README.md)
measured **61.00 tok/s on prose and 59.95 on code** at 55 W. Inkling
reached 57.61 and 46.31. Loyal took about 1.5 seconds longer to process
each prompt, but returned visible text where Inkling spent the full
512-token allowance reasoning. This deployment favors decode throughput
and visible answers. The 10.62× result required 16 simultaneous requests.
Production uses a single slot.

See [published Loyal vs Inkling](benchmarks/loyal-6gb/README.md) for the
original comparison and [the November benchmark](inkling-benchmark.md)
for the earlier 49 W results.

## Configuration

- The private API is at `http://llama.llama.svc.k8s.internal:8080/v1`.
  Public access is through LiteLLM at `https://llm.yadunut.dev/v1`.
  Use model `loyal-6gb` and a LiteLLM key. The gateway continues to accept
  `inkling-2-mini` and `qwen3.8-27b` for existing clients and model-scoped
  virtual keys. Both names route to Loyal.
- One replica on `penguin`, one inference slot, 65,536 tokens of context.
  Hermes enforces a minimum 64,000-token context at agent startup.
- Both models run on the GPU. Flash attention and Jinja are enabled.
  Target K/V are FP16 and draft K/V are Q8_0. Batch and microbatch are
  512 with 16 CPU threads. `--reasoning off` disables thinking by default.
- `GGML_CUDA_LOYAL=fast` repacks the ternary matrices and uses tensor
  cores. The disk format is unchanged. Rounding can affect output tokens.
  The draft comes from the Qwen3.8-27B family. Loyal verifies its proposals.
- The host prompt cache is 16 GiB and the container limit is 32 GiB.
  The 12 GiB `llama-loyal-models` claim uses `longhorn-penguin-1r`. It
  stores only replaceable GGUF downloads and selects the `no-backup`
  sentinel. [The downloader](../cluster/apps/llama/cache-loyal.sh) pins
  both revisions and checks both SHA-256 hashes at startup. Traffic uses
  direct IPv6 or DNS64/NAT64.
- Jellyfin shares the same GPU. The resource request grants a time slice.
  The 32 GiB RAM limit does not cap GPU memory. Loyal with the Q8_0 draft
  peaked at 13,816 MiB of 16,380 MiB in the benchmark, versus 12,278 MiB
  for Inkling. Check transcoding headroom before increasing concurrency.
  The server is text-only.

## Roll back to Inkling

The original 30 GiB `llama-models` claim remains in Flux and is unmounted.
Keep its Inkling Q2, Q8_0 DSpark and two Qwen files, along with the
[original server image](../images/llama-inkling/README.md) pinned at
`harbor.yadunut.dev/library/llama-inkling@sha256:574a4c1478e576f870f68cf2d9d4186a3277d5a2f43e5286718ebbfb61d12e1f`.

For a rollback, start with a clean change on current main. Restore only the
two routing and serving files from the last Inkling deployment. Review
any later edits to those files before committing.

```sh
jj restore --from 2352f8ea32988f0ea51d364f1759c7d21f80e3fd \
  cluster/apps/llama/deployment.yaml cluster/apps/litellm/internal/config.yaml
jj diff
```

Follow the deployment and validation steps below with `inkling-2-mini`
as the model name. This keeps both model claims. Clients using the new
`loyal-6gb` name must use the existing Inkling name on rollback.

## Authentication

Create a Secure Note named `llama` in the 1Password `cluster` vault. Add a
concealed field named `API_KEYS` containing two independently generated random
tokens, one per line: one for Hermes, one for personal clients. Use at least
32 random bytes per token, encoded as hex. Never commit the values.

The operator creates the `llama` Secret. Only `API_KEYS` is mounted into the
server, which refuses to start with an empty or comment-only file. Internal
inference calls require `Authorization: Bearer <token>`.
These are static keys with equal access, not scoped OAuth tokens or per-user quotas.
After rotating keys in 1Password and observing both namespaces' Secret updates,
restart llama and update the affected client. The server reads keys at startup;
LiteLLM reads the mounted token when its container starts.

LiteLLM connects directly to the private Kubernetes Service and supplies a llama
token. Public clients use the LiteLLM key instead; see `docs/litellm.md`.
The built-in llama UI is disabled. The llama IngressRoute and Certificate have
been removed from these manifests.

## Deployment and validation

Render `cluster`, `cluster/apps/llama`, and `cluster/apps/litellm/internal`.
Commit and push the scoped manifests, reconcile `flux-system` with its source,
then reconcile `llama` and `litellm`. Wait for both Deployments to roll out and
check authenticated generation, streaming, and tool calls through LiteLLM.
Keep the existing PVC, authentication, private Service, and public gateway.

## Historical initial manual validation (superseded)

Do not apply until the user has reviewed the manifests. Render locally:

```sh
kubectl kustomize cluster >/dev/null
kubectl kustomize cluster/apps/llama >/dev/null
```

After review and 1Password provisioning, first apply only the internal resources:

```sh
kubectl apply -f cluster/apps/llama/namespace.yaml
kubectl apply -f cluster/apps/llama/onepassworditem.yaml
# Wait for the operator to create the Secret; do not print its data.
kubectl -n llama get secret llama
kubectl apply -f cluster/apps/llama/pvc.yaml
kubectl apply -f cluster/apps/llama/deployment.yaml
kubectl apply -f cluster/apps/llama/service.yaml
kubectl -n llama rollout status deployment/llama --timeout=30m
kubectl -n llama logs deployment/llama -c download-model
kubectl -n llama logs deployment/llama -c llama --tail=100
kubectl -n llama port-forward service/llama 8080:8080
```

Through the port-forward, verify missing and invalid keys return 401 on
`/v1/models` and `/v1/chat/completions`. Verify a valid token can list the alias,
complete a request, stream a response, and perform a tool call followed by a
tool-result continuation. Confirm IPv6 Service access from Hermes as well.
Check GPU memory and latency with a representative Hermes prompt and with
Jellyfin transcoding. A ready health probe does not prove inference works.

Public authentication and streaming checks go through LiteLLM, following
`docs/litellm.md`. Do not recreate a direct public llama route.

During the manual 2026-09-22 cutover, the live Flux `llama` Kustomization was
suspended and annotated `kustomize.toolkit.fluxcd.io/reconcile: disabled` so the
parent assembly cannot undo suspension and recreate Git's old route. Remove that
annotation and resume it only after Flux's source
contains the removal of the llama IngressRoute and Certificate. The running
Deployment and Service continue serving traffic while reconciliation is suspended.

## Original direct Hermes cutover (superseded)

Hermes now connects through LiteLLM with a dedicated virtual key; see
`docs/hermes.md`. The direct provider and credential mount described below were
removed. These notes record the original local-model validation.

The Hermes manifests register `providers.llama` with `api_mode: chat_completions`,
the internal base URL, a 64K context, and a 4096-token output limit. Its
`key_cmd` reads the first line of `/llama-auth/api-keys`. A OnePasswordItem in
the Hermes namespace syncs the same item and mounts the `API_KEYS` field.
Both tokens are present in that mount; the configured provider uses only the
first. Credentials are not stored in the config file or bootstrap ConfigMap.

Hermes persists `/opt/data/config.yaml`. The init container reconciles the
named provider on startup but preserves the selected default. Fresh installations
default to llama. For the existing installation, after testing, set
`model.provider` to `custom:llama` and `model.default` to `qwen3.8-27b` through
`hermes config set`, then restart the gateway to pick up the change.
The previous default was provider `openrouter`, model `z-ai/glm-5.3-flash`;
its credentials remain available for manual rollback.

The existing Daily briefing and Weekly review jobs are explicitly pinned to
their previous OpenRouter model so changing the global default does not trigger
Hermes's cron provider/model drift guard.

## Measured validation (2026-09-15)

- IQ3_XXS loaded with a 16K context, using roughly 10.4–10.6 GiB VRAM at idle.
- Internal calls from Hermes: both valid tokens accepted, missing/invalid keys
  rejected, chat streaming and tool-call/result continuation passed.
- Public HTTPS: both valid tokens accepted, missing/invalid keys returned 401;
  UI, health, props and slots paths returned 404. IPv4 and IPv6 both reached
  the authenticated API.
- An isolated Hermes agent executed a harmless terminal command and returned
  its output in 15 seconds over two inference requests.
- While Jellyfin performed a synthetic 1080p H.264 NVENC encode, a 7,022-token
  prompt processed at 349.5 tokens/sec; generation ran at 9.75 tokens/sec for
  256 output tokens. Total request time was 46.5 seconds. GPU memory use during
  the overlap was 11,088 MiB. This tests synthetic encoding, not a full media
  playback/transcode pipeline. Benchmark requests disabled thinking.
- The same uncached request with the GPU otherwise idle processed at 359.2
  prompt tokens/sec and generated at 10.40 tokens/sec (44.2 seconds total).
- The final server context is 64K because Hermes rejects a declared context
  below 64,000 tokens. At 64K, startup VRAM use was 13,802 MiB and about
  14,000 MiB during the agent test; free memory was roughly 1.9 GiB.
  The earlier 16K benchmark figures above are retained for comparison.
- At the final 64K setting, the same 7,022-token uncached benchmark processed
  at 341.2 prompt tokens/sec and generated 256 tokens at 8.89 tokens/sec,
  taking 49.6 seconds total. A default reasoning-enabled Hermes terminal-tool
  round trip completed successfully in 63.9 seconds over two requests.

## Performance tuning (2026-09-15)

### GPU cooling

Penguin's NixOS `nvidia-gpu-limits.service` now sets 70 W and retains the
90 C driver temperature target. Its NVML fan controller runs without X11:

- GPU utilization of at least 10% requests 100% fan within the two-second poll.
- Full fan is held for 15 seconds after load ends.
- At idle, the curve is 30% at 45 C, 40% at 55 C, 65% at 65 C, and 100%
  at 75 C, interpolated in 5% steps. A hot GPU stays at full fan while cooling.
- A watchdog restarts a stalled controller. Stopping or failing the service
  first restores 49 W, then automatic fan control.

The service and `nvidia-fan-control.py` live in the separate Nix repository's
`modules/configurations/penguin/` directory. This policy was deployed and
verified at idle and during inference; it replaces the earlier fixed 100% fan.

The MS-A2 case was removed for the final tests. With the case on, even maximum
fan at 70 W reached 96 C and thermally throttled during a 1,536-token request.
With the case removed, that non-MTP request averaged 14.89 tokens/sec, peaked
at 92 C and had no sampled thermal slowdown. These short tests do not establish
thermal behavior for indefinite load or different ambient temperatures.

### MTP comparison

The MTP file is pinned to the same repository revision as the original model.
The publisher's SHA-256 was verified before testing. Model context remained
65,536 tokens, one slot, full GPU offload and FP16 attention cache throughout.
Tests used greedy sampling, disabled thinking and prompt reuse, and forced
256 output tokens. Prose and code prompts contained 3,230 and 2,474 tokens.
The table reports medians of two runs per workload and maximum sampled VRAM.

| Configuration | Prose tokens/sec | Code tokens/sec | Peak VRAM (MiB) |
|---|---:|---:|---:|
| Original model, no speculation | 15.96 | 15.86 | 14,002 |
| MTP, 1 draft token | 21.29 | 24.16 | 14,884 |
| MTP, 3 draft tokens | **21.38** | **30.25** | **15,184** |
| MTP, 5 draft tokens | 18.29 | 30.57 | 15,484 |

Three draft tokens is the selected balance: approximately 34% faster prose
generation and 91% faster code generation than the baseline. Whole-request
times fell from 23.25 to 19.62 seconds for prose and 21.72 to 14.35 seconds for
code; prompt processing itself became slightly slower. All four three-token
outputs matched their baseline SHA-256 hashes. Other draft lengths sometimes
changed the greedy output, so these results are not a general quality evaluation.
No thermal slowdown was sampled during the comparison. Starting temperatures
varied between configurations; this was a live-system test, not a laboratory run.

The selected setting also passed:

- A 1,536-token prose request: 22.21 generated tokens/sec, 76.75 seconds of
  server processing, 82 C peak, 15,182 MiB peak VRAM, no sampled thermal slowdown.
- Weather-tool call/result continuations, both with thinking disabled and with
  the model's default reasoning enabled. Tool results were synthetic test data.
- Interleaved conversation restoration from the 16 GiB host cache: returning
  to a 3,229-token prompt after an unrelated request reused 3,225 tokens.
  Prompt processing fell from 7.86 seconds to 0.15 seconds; the whole request
  fell from 10.59 to 2.92 seconds. The earlier 8 GiB cache also passed this
  small retention test, so increasing capacity is not itself a measured speedup.
- Container memory use reached about 14.3 GiB during the validation sequence,
  within the proposed 32 GiB limit. The cache limit is a maximum, not a reservation.

Benchmark rollouts restored the original live model and Flux reconciliation
after testing. These manifests record the validated MTP/RAM configuration for
GitOps adoption. An ancestor Flux reconciliation can overwrite a temporary
child suspension; tests protected both the child Kustomization and Deployment
with `kustomize.toolkit.fluxcd.io/reconcile: disabled`, then removed those
temporary annotations during cleanup.

### Jellyfin GPU separation

MTP leaves about 1.2 GiB of free NVIDIA VRAM in these tests. Penguin also has an
AMD render device at `/dev/dri/by-path/pci-0000:01:00.0-render` (currently
`renderD128`). VA-API advertised H.264 and HEVC/HEVC Main10 encoding, and AV1
decoding. A host-side synthetic 1080p H.264 encode completed successfully
(60 frames, approximately 6.1x realtime). This is not a complete playback or
HDR tone-mapping test.

The other cluster nodes expose no render nodes. The preferred migration is
therefore to expose only the AMD render device to Jellyfin via a Kubernetes
device plugin and select VA-API, removing its NVIDIA runtime/resource request.
This preserves the existing media PVC and its shared, single-node mounts.
Jellyfin has not yet been migrated; real playback, tone mapping and encoder
quality should be checked as part of that change.

## Historical Flux handover (completed)

Once local validation and Hermes integration work, commit the finalized manifests
and documentation, push `main`, and reconcile Flux. `cluster/apps/llama.yaml`
depends on infrastructure and points at the same resources applied manually.
Do not apply the root assembly or create the Flux Kustomization during the initial
local test: its source still points at the previously committed repository.
After pushing, verify Flux adopts the resources and the workload remains healthy.
Do not delete the namespace or PVC during handover.

## References

- https://huggingface.co/unsloth/Inkling-2-Mini-GGUF/tree/8078d149286eec7193795413b9e0643da6d11fa1
- https://github.com/unslothai/llama.cpp/releases/tag/b12649-mix-c7059d6
- https://huggingface.co/ISTA-DASLab/Qwen3.8-27B-GSQ-RCO-GGUF
- https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
- https://github.com/ggml-org/llama.cpp/blob/master/docs/function-calling.md
- https://hermes-agent.nousresearch.com/docs/integrations/providers/
