"""Measure uncached Loyal requests against a local llama-server. Write JSONL to stdout."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import time
import urllib.request


def request(route, **payload):
    headers = {"Content-Type": "application/json"}
    key = os.environ.get("LOYAL_BENCH_KEY")
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request("http://127.0.0.1:18082" + route, headers=headers,
                                 data=json.dumps(payload).encode())
    return urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=240)


def chat(name, prompt, length, run, *, tools=None, fixed=True):
    messages = [{"role": "user", "content": prompt}] if isinstance(prompt, str) else prompt
    stream = tools is None
    body = dict(model="loyal", messages=messages, temperature=0, seed=42, max_tokens=length,
                stream=stream, cache_prompt=False, ignore_eos=fixed,
                chat_template_kwargs={"enable_thinking": False}, presence_penalty=0)
    if stream:
        body["stream_options"] = {"include_usage": True}
    elif tools:
        body["tools"] = tools

    first = visible = finish = usage = timings = None
    content = reasoning = ""
    message = {}
    start = time.monotonic()
    with request("/v1/chat/completions", **body) as response:
        if stream:
            for line in response:
                if not line.startswith(b"data:") or line[5:].strip() == b"[DONE]":
                    continue
                data = json.loads(line[5:])
                if "error" in data:
                    raise RuntimeError(data["error"])
                usage = data.get("usage") or usage
                timings = data.get("timings") or timings
                if not data.get("choices"):
                    continue
                choice = data["choices"][0]
                delta = choice.get("delta", {})
                finish = choice.get("finish_reason") or finish
                content += delta.get("content") or ""
                reasoning += delta.get("reasoning_content") or delta.get("reasoning") or ""
                if first is None and (content or reasoning):
                    first = time.monotonic() - start
                if visible is None and content:
                    visible = time.monotonic() - start
        else:
            data = json.load(response)
            message = data["choices"][0]["message"]
            content = message.get("content") or ""
            reasoning = message.get("reasoning_content") or message.get("reasoning") or ""
            finish = data["choices"][0]["finish_reason"]
            usage, timings = data["usage"], data["timings"]
    elapsed = time.monotonic() - start
    if timings.get("cache_n", 0) or (fixed and usage["completion_tokens"] != length):
        raise ValueError("Prompt cache hit or unexpected output length")
    row = dict(model="loyal", name=name, run=run, requested=length, usage=usage, timings=timings,
               wall_s=elapsed, first_s=first, visible_s=visible, content_chars=len(content),
               reasoning_chars=len(reasoning), finish=finish,
               output_sha256=hashlib.sha256(content.encode()).hexdigest(),
               tool_calls=message.get("tool_calls") or [])
    print(json.dumps(row), flush=True)
    if args.answers:
        with args.answers.open("a") as transcript:
            print(json.dumps([name, run, content]), file=transcript)
    return message


def examples(prompts):
    weather = {"name": "get_weather", "description": "Current weather by city.",
               "parameters": {"type": "object", "properties": {"city": {"type": "string"}},
                              "required": ["city"]}}
    tools = [{"type": "function", "function": weather}]
    messages = [{"role": "user", "content": "Use get_weather for Singapore, then reply with only "
                 "the temperature in degrees Celsius."}]
    reply = chat("tool", messages, 512, 0, tools=tools, fixed=False)
    calls = reply.get("tool_calls") or []
    if (len(calls) == 1 and calls[0]["function"]["name"] == "get_weather" and
            json.loads(calls[0]["function"]["arguments"]) == {"city": "Singapore"}):
        messages.extend([reply, {"role": "tool", "tool_call_id": calls[0]["id"],
                                  "content": '{"temperature_celsius":31}'}])
        chat("tool_result", messages, 512, 0, tools=tools, fixed=False)
    chat("json", 'Return only a valid JSON object with keys "replicas" and "service" for a '
         "deployment of service-7 with 3 replicas. Use a number for replicas.", 512, 0, fixed=False)
    inventory = prompts["prose"].split("\n\n", 1)[1]
    chat("lookup", "Based only on the following inventory, return exactly one line of CSV for "
         "service-17 and no header or code fences. Fields in order: name, replicas, CPU request "
         "including unit, memory request including unit, volume size including unit, requests per day."
         "\n\n" + inventory, 512, 0, fixed=False)


def multi():
    prompts = []
    for i in range(16):
        text = (f"Request {101+i}. Write a clear, detailed report about service-{i} and explain "
                "how to handle its Kubernetes upgrade. Include a numbered list of validation "
                "and recovery steps, with examples.")
        with request("/tokenize", content=text, add_special=False) as response:
            prompts.append(json.load(response)["tokens"][:32])
    if len({tuple(row) for row in prompts}) != 16:
        raise ValueError("Expected independent inputs")
    # The first token comes from prefill. Keep the longer run separate from the short repetitions.
    for repeat, length in enumerate([3, 13, 13, 13, 128], start=-1):
        start = time.monotonic()
        with request("/completion", prompt=prompts, n_predict=length, temperature=0, seed=42,
                     ignore_eos=True, cache_prompt=False, stream=False) as response:
            results = json.load(response)
        elapsed = time.monotonic() - start
        timings = [r["timings"] for r in results]
        if len(results) != 16 or any(t["predicted_n"] != length or t["prompt_n"] != 32 or
                                     t.get("cache_n", 0) for t in timings):
            raise ValueError("Unexpected batch, prompt cache hit or incorrect length")
        print(json.dumps(dict(repeat=repeat, requests=16, tokens=length, wall_s=elapsed,
                              output_tps=16*length/elapsed,
                              prompt_ms=[t["prompt_ms"] for t in timings],
                              decode_ms=[t["predicted_ms"] for t in timings])), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    kind = parser.add_mutually_exclusive_group(required=True)
    kind.add_argument("--prompts", type=Path, help="Path to the Loyal benchmark prompts.json")
    kind.add_argument("--multi", action="store_true", help="Measure 16 simultaneous completions")
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--length", type=int, default=512)
    parser.add_argument("--examples", action="store_true", help="Also run short tasks with normal stops")
    parser.add_argument("--answers", type=Path, help="Optional JSONL transcript to append to")
    args = parser.parse_args()
    if args.multi:
        multi()
    else:
        prompts = json.loads(args.prompts.read_text())
        chat("warmup", prompts["prose"], 32, -1)
        for name, prompt in prompts.items():
            for i in range(args.repeats):
                chat(name, prompt, args.length, i)
        if args.examples:
            examples(prompts)
