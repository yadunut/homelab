#!/usr/bin/env bash
# Build the pinned CUDA runtime in a fresh directory outside the checkout.
set -euo pipefail

if [[ $# != 1 || -z $1 ]]; then
  echo "Usage: $0 NEW_BUILD_DIRECTORY" >&2
  exit 2
fi
here=$(cd "$(dirname "$0")" && pwd -P)
mkdir -m 700 -- "$1"
cd "$1"
mkdir src
builder=docker.io/vllm/vllm-openai@sha256:b9f6c249f4cc7868ef1b8c214be8ffe28460da910b08ddbd3608da908b530797

fetch() {
  local url=$1 name=$2 sha=$3
  curl --fail --silent --show-error --location --retry 3 --proto '=https' --output "$name" "$url"
  printf '%s  %s\n' "$sha" "$name" | sha256sum --check -
}

fetch https://codeload.github.com/ggml-org/llama.cpp/tar.gz/1f1e6cb26a478c772d8d1c1d456f62ecd1a3be6c \
  llama.tar.gz b529c6955021d857770c66827abf3139377442f1ac0245ba75031cfd772691e1
fetch https://huggingface.co/LoyalAI/loyal-6gb/resolve/0508997ee518ecf7372cddf59200c83a694ab27f/runtime/llama-cpp-explicit-post.patch \
  loyal.patch ca5c760cb0879a83279f9d0675892b1b8b9e0f7b62a736bb960a87f8784c39b6
fetch https://huggingface.co/LoyalAI/loyal-6gb/resolve/0508997ee518ecf7372cddf59200c83a694ab27f/LICENSE \
  LICENSE.Loyal bbedc3fda3305820b977265f01b8619d87570a6739de3a5582c3464840f1e57a
fetch https://files.pythonhosted.org/packages/f4/2e/cefc60143950ca1a8dda26d4c8484e6fc406db16e7ca098ebae549de35f9/cmake-3.31.10-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl \
  cmake.whl 2f766bb46367e5e0559fa33184653754bce044583a06014dcaebf8e6dff8a1f1
fetch https://developer.download.nvidia.com/compute/cuda/redist/cuda_nvml_dev/linux-x86_64/cuda_nvml_dev-linux-x86_64-13.2.51-archive.tar.xz \
  nvml.tar.xz aa6f169825e5f5abe4ef69379a01a12fe85208c7f206eb2a1677a1bcaef00059

tar -xzf llama.tar.gz --strip-components=1 -C src
patch --batch --fuzz=0 -d src -p1 < loyal.patch
patch --batch --fuzz=0 -d src -p1 < "$here/integration.patch"
cp "$here"/loyal{.cu,.cuh,-buffer.cuh,-trits.cuh} src/ggml/src/ggml-cuda/
cp "$here"/bench/{layers.cpp,streams.cpp,compare.py,server_bench.py} .
cp "$here/NOTICE.txt" .
mkdir tool
tar -xJf nvml.tar.xz --strip-components=1 -C tool cuda_nvml_dev-linux-x86_64-13.2.51-archive/include/nvml.h

# Only the build directory is mounted. Compilation needs neither a GPU nor a network.
podman run --rm --network none --read-only --cap-drop all --security-opt no-new-privileges \
  --tmpfs /tmp:rw,size=4g -e HOME=/tmp -e CPATH=/work/tool/include -e JOBS="${JOBS:-8}" \
  -v "$PWD:/work" -w /work --entrypoint /bin/bash "$builder" -euc '
    python3 -m zipfile -e cmake.whl tool
    chmod +x tool/cmake/data/bin/*
    export PATH=/work/tool/cmake/data/bin:$PATH
    cmake -G Ninja -S src -B build -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON \
      -DCMAKE_CUDA_ARCHITECTURES=89 -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_UI=OFF \
      -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF
    cmake --build build --parallel "$JOBS" --target llama-server llama-bench
    # Match the driver SONAME for linking on a builder with no GPU mounted.
    ln -s /usr/local/cuda/lib64/stubs/libcuda.so /tmp/libcuda.so.1
    flags=(-O3 -std=c++17 -Isrc/include -Isrc/ggml/include -Lbuild/bin -Wl,-rpath-link,build/bin:/tmp)
    g++ "${flags[@]}" -fopenmp -march=native -fno-math-errno streams.cpp -lllama -lggml -lggml-base -o build/bin/streams
    g++ "${flags[@]}" layers.cpp -lggml-cuda -lggml -lggml-base -o build/bin/layers
    cp src/LICENSE build/bin/LICENSE.llama.cpp
    cp LICENSE.Loyal NOTICE.txt compare.py server_bench.py build/bin/
  '
echo "Runtime: $PWD/build/bin"
