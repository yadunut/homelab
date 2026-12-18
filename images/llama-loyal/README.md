# Loyal 6GB CUDA runtime for Penguin

This is an opt-in overlay for the [pinned Loyal runtime](https://huggingface.co/LoyalAI/loyal-6gb/tree/0508997ee518ecf7372cddf59200c83a694ab27f/runtime).
It runs the original GGUF with the published post-Hadamard sign transform.
The build targets Penguin's single RTX 2000 Ada (SM 89). See the
[measurements and tradeoffs](../../docs/benchmarks/loyal-6gb/optimized/README.md)
before choosing a mode. The production Deployment is separate.

| Set before model load | Computation |
|---|---|
| Unset or `GGML_CUDA_LOYAL=off` | Original Loyal patch and original weight storage |
| `GGML_CUDA_LOYAL=exact` | Repacked weights, same FP32 lane order for 1–8 inputs, original cuBLAS arithmetic for larger batches |
| `GGML_CUDA_LOYAL=fast` | Repacked weights, fused ternary tensor core products and FP32 accumulation. Rounding can change tokens |

Both optimized modes use about **1.06 GiB more VRAM** for the weights.
The GGUF on disk is unchanged. Only use this overlay for the pinned checkpoint
on a CUDA host with enough headroom. The serving scope is one GPU with
immutable, whole-tensor model uploads. Arbitrary tensor edits, other checkpoint
layouts, tensor splits and other GPU architectures have not been validated.

## Build from source

Run from the homelab checkout on Linux x86-64 with Bash, curl, GNU patch, tar,
xz, sha256sum and rootless Podman. Choose a new directory outside the checkout.
The pinned builder is large. Penguin already has it cached.

```sh
out="$HOME/loyal-sm89"
JOBS=12 images/llama-loyal/build.sh "$out"
```

[build.sh](build.sh) verifies the source archive, publisher patch and license,
CMake and NVML header against SHA-256 pins. It applies the publisher patch before
[integration.patch](integration.patch). The compiler runs offline with no
GPU mounted. The runtime uses CUDA 13.2, a native CPU build, shared libraries,
no embedded UI and no TLS. Use the pinned container environment for compatible
CUDA and system libraries. The build does not fetch any weights. Since the
source comes from a tarball, `--version` reports an unknown commit. The source
revision is recorded in [NOTICE.txt](NOTICE.txt).

If using the prebuilt `loyal-sm89.tar.gz` archive, replace the build step
with the following commands from the directory holding the archive and
checksum. Use an empty output directory to keep library versions together.

```sh
out="$HOME/loyal-sm89"
sha256sum -c loyal-sm89.tar.gz.sha256
mkdir -p "$out/build/bin"
tar -xzf loyal-sm89.tar.gz -C "$out/build/bin"
```

Both paths use the original model file.

```sh
model="$out/loyal-6gb.gguf"
curl -fL --retry 3 -o "$model" \
  https://huggingface.co/LoyalAI/loyal-6gb/resolve/0508997ee518ecf7372cddf59200c83a694ab27f/loyal-6gb.gguf
printf '%s  %s\n' fd6c4ab8bad7bd626b70c14fe139818b2501c54ced96130672afc01aed8ec079 "$model" | sha256sum -c -
```

## Server image

The [Containerfile](Containerfile) copies only the runtime libraries needed
from the builder onto NVIDIA CUDA 13.2.1 base for Ubuntu 24.04. It runs as
UID/GID 1000. Use a fresh context so the model files and credentials stay
outside the image. Run in Bash from the checkout with `out` as defined above.

```sh
context=$(mktemp -d)
mkdir "$context/runtime"
cp images/llama-loyal/Containerfile "$context/"
cp -a "$out"/build/bin/{LICENSE.*,NOTICE.txt,llama-server,libggml*.so*,libllama-server-impl.so,libllama-common.so*,libllama.so*,libmtmd.so*} "$context/runtime/"
podman build --network=none -t localhost/llama-loyal:sm89 -f "$context/Containerfile" "$context"
```

The [Penguin deployment](../../cluster/apps/llama/deployment.yaml) references
the Harbor manifest by digest. It enables fast mode and uses a single slot,
Q8_0 DFlash2, at most seven proposed tokens and thinking off by default.
See [operations and rollback](../../docs/llama.md). The image copies the
server and libraries directly from the measured build. For that build,
the runtime archive SHA-256 was
`c14b40499d496f8c586e49aeb3018e2cc86cc072217adb51f28db009cc88cb58`.

## Run in isolation

Start with a free GPU. Penguin cannot fit the two full servers simultaneously.
The following shell mounts the binaries and the model read-only and publishes
no network port. The server and its client run inside the same container.

```sh
builder=docker.io/vllm/vllm-openai@sha256:b9f6c249f4cc7868ef1b8c214be8ffe28460da910b08ddbd3608da908b530797
podman run --rm -it --network none --device nvidia.com/gpu=all \
  --memory=26g --cpus=16 --cap-drop all --security-opt no-new-privileges \
  --read-only --tmpfs /tmp:rw,size=4g -e HOME=/tmp \
  -v "$out/build/bin:/runtime:ro" -v "$model:/model.gguf:ro" \
  -v "$PWD/docs/benchmarks/loyal-6gb/prompts.json:/prompts.json:ro" \
  -w /runtime --entrypoint /bin/bash "$builder"
```

Inside that shell, export the library path first. For a one-slot run use
the following commands. The API listens only on the isolated loopback interface.

```sh
export LD_LIBRARY_PATH=/runtime:/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}
export GGML_CUDA_LOYAL=fast
./llama-server -m /model.gguf --alias loyal --host 127.0.0.1 --port 18082 \
  --no-webui --no-slots --parallel 1 --ctx-size 65536 -ngl 99 -fa on \
  -ctk f16 -ctv f16 -b 512 -ub 512 -t 16 -tb 16 --cache-ram 16384 \
  --jinja --reasoning-format deepseek -lv 4 > /tmp/server.log 2>&1 &
server=$!
```

After the server reports it is listening, check for `CUDA0_Loyal` and full
offload in the log. Then run the client and stop this server before running
any command that loads another model.

```sh
grep -E 'offloaded|CUDA0_Loyal|listening' /tmp/server.log
python3 server_bench.py --prompts /prompts.json --examples --answers /tmp/answers.jsonl
kill "$server"
wait "$server"
```

For the HTTP batch measurement, restart the same command with `--parallel 16`
and use `python3 server_bench.py --multi`. The client accepts an optional
`LOYAL_BENCH_KEY` for servers launched with `--api-key-file`.
The synthetic tool task uses a fixed weather response. No external tool runs.

### Optional speculative decoding

The [DFlash2 comparison](../../docs/benchmarks/loyal-6gb/optimized/README.md#speculative-decoding)
uses a separate [Qwen3.8-27B drafter](https://huggingface.co/incoai/Qwen3.8-27B-DFlash2-GGUF/tree/144eb06583b4fb0b6e54bc814b16a206a240f4d2).
This pairing with Loyal is experimental. Each proposed continuation is
verified by the target. The drafter needs additional VRAM. To reproduce
the comparison, download a draft on the host before starting the container.

```sh
quant=Q4_K_M
case "$quant" in
  Q4_K_M) sha=d169ad335929adc0d77e10e2523f968f3e75f547637ad739b0a137ccde111b5f ;;
  Q8_0)   sha=651a1b2930c9825080480f79cf38057e681c9b175d580a357c14f67cf77ccf49 ;;
  *) exit 2 ;;
esac
draft="$out/draft-$quant.gguf"
curl -fL --retry 3 -o "$draft" \
  "https://huggingface.co/incoai/Qwen3.8-27B-DFlash2-GGUF/resolve/144eb06583b4fb0b6e54bc814b16a206a240f4d2/Qwen3.8-27B-DFlash2-$quant.gguf"
printf '%s  %s\n' "$sha" "$draft" | sha256sum -c -
```

Add `-v "$draft:/draft.gguf:ro"` to Podman. Append the following flags
to the one-slot fast server command before redirecting its output.
For the short trials, vary the maximum between 7 and 3 and run
`python3 server_bench.py --prompts /prompts.json --length 128 --repeats 1`.

```sh
--spec-type draft-dflash2 --model-draft /draft.gguf --n-gpu-layers-draft 99 \
  --spec-draft-n-max 7 --spec-draft-type-k q8_0 --spec-draft-type-v q8_0
```

## Benchmarks without a server

[streams.cpp](bench/streams.cpp) uses the llama.cpp extended batch API.
Its arguments are the model, sequence count, decode steps, repetitions and
total context capacity. Ignore repeat `-1`. The first generated token comes
from prefill. Timed steps include fetching the logits and greedy selection.
[layers.cpp](bench/layers.cpp) benchmarks the original CUDA buffer and the
selected packed buffer in the same process. Each graph cycles through distinct
real projections of one shape. Timings include conversions. The input is a
seeded normal vector or matrix.

```sh
GGML_CUDA_LOYAL=off ./streams /model.gguf 16 12 3 65536
GGML_CUDA_LOYAL=fast ./streams /model.gguf 16 12 3 65536
GGML_CUDA_LOYAL=fast ./streams /model.gguf 1 32 3 65536
GGML_CUDA_LOYAL=fast ./layers /model.gguf 1 2 3 4 5 6 7 8 9 15 16 17 24 31 32 33 64 128 256 512
GGML_CUDA_LOYAL=fast ./llama-bench -m /model.gguf -ngl 99 -fa 1 -b 512 -ub 512 -t 16 -p 16,32,512 -n 0 -r 3 -o jsonl
```

An optional last argument to `streams` selects fixed continuation tokens and
writes full-vocabulary FP32 scores. Discard timings in this mode. The example
uses about 394 MiB of temporary storage. For one stream use 64 steps and
pass `1` to the comparison tool. [compare.py](bench/compare.py) requires
NumPy and the checkpoint's 248,320-token vocabulary.

```sh
GGML_CUDA_LOYAL=off ./streams /model.gguf 16 12 1 65536 /tmp/ref
GGML_CUDA_LOYAL=fast ./streams /model.gguf 16 12 1 65536 /tmp/candidate
python3 compare.py /tmp/ref /tmp/candidate 16
```

## Implementation

- [loyal-buffer.cuh](loyal-buffer.cuh) registers a different CUDA buffer type
  only for the seven supported contiguous TQ1_0 matrix shapes used in dense
  products. It accounts for the extra device storage before allocation.
  The CPU representation, embedding table and Q3_K output head stay unchanged.
- [loyal-trits.cuh](loyal-trits.cuh) contains the original trit reader moved
  out of the publisher's conversion code. Each 54-byte block becomes 64 bytes
  of two-bit codes and a two-byte scale. Codes and scales occupy separate
  arrays in groups of 64 rows. Readback reconstructs the canonical TQ1_0 bytes.
- [loyal.cu](loyal.cu) unpacks trits directly into the warp's matrix operands.
  The fast path uses FP16 products, FP32 partial sums and power-of-two
  activation scaling. Up to eight columns also include a rounding residual.
  For larger batches on Penguin it rounds operands to BF16 precision to track
  the original cuBLAS inputs. The order of the partial sums still differs.
  For 1,024-row projections with at most 32 inputs, four warps split the
  inner dimension and combine partial sums in shared memory.
- Exact mode retains the original summation order and cuBLAS dispatch. When
  a packed matrix needs cuBLAS, the runtime expands it directly from the
  private layout. Packed bytes are never fed to the ordinary TQ1_0 converter.
