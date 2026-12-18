"""Compare two sets of raw, teacher-forced Loyal logit rows from streams."""

import argparse
import json
import math

import numpy as np

VOCAB_SIZE = 248320


def read(prefix, stream):
    path = f"{prefix}-{stream}.f32"
    return np.memmap(path, dtype=np.float32, mode="r").reshape(-1, VOCAB_SIZE)


def log_softmax(scores):
    shifted = scores - scores.max(axis=1, keepdims=True)
    return shifted - np.log(np.exp(shifted).sum(axis=1, keepdims=True))


def compare(reference, candidate, streams):
    rows = same = different = 0
    divergence = worst = gap = norm = squared = max_abs = 0.0
    for stream in range(streams):
        a, b = read(reference, stream), read(candidate, stream)
        if a.shape != b.shape:
            raise ValueError(f"shape mismatch on stream {stream}")
        for start in range(0, len(a), 8):
            x = a[start:start + 8].astype(np.float64)
            y = b[start:start + 8].astype(np.float64)
            if not np.isfinite(x).all() or not np.isfinite(y).all():
                raise ValueError(f"non-finite scores on stream {stream}")

            s, t = x.argmax(axis=1), y.argmax(axis=1)
            idx = np.arange(len(x))
            rows += len(x)
            same += int((s == t).sum())
            different += int((x != y).sum())
            max_abs = max(max_abs, float(np.max(np.abs(x - y))))
            squared += float(np.sum((x - y) ** 2))
            norm += float(np.sum(x ** 2))
            gap = max(gap, float(np.max(x[idx, s] - x[idx, t])))

            log_p, log_q = log_softmax(x), log_softmax(y)
            kl = np.sum(np.exp(log_p) * (log_p - log_q), axis=1)
            divergence += float(kl.sum())
            worst = max(worst, float(kl.max()))

    return dict(reference=reference, name=candidate, streams=streams, rows=rows,
                top1_matches=same, total_logits=rows * VOCAB_SIZE, different_logits=different,
                rms_relative=math.sqrt(squared / norm), max_absolute=max_abs,
                mean_kl_nats=divergence / rows, max_kl_nats=worst, max_top1_gap=gap)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference")
    parser.add_argument("candidate")
    parser.add_argument("stream_count", type=int, choices=range(1, 33))
    args = parser.parse_args()
    print(json.dumps(compare(args.reference, args.candidate, args.stream_count)))
