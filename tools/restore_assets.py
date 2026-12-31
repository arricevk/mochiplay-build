#!/usr/bin/env python3
"""CI asset restore (v0.28.53): download the bundled offline
Chinese ASR model (sherpa-onnx streaming Zipformer zh-14M
int8, Apache-2.0, ~25 MB) into assets/asr/. The binary model
files are not pushed through the text snapshot route; the
GitHub runner fetches them from Hugging Face and verifies
size + sha256 before the Flutter build bundles them.
"""
import hashlib
import os
import sys
import urllib.request

BASE = (
    "https://huggingface.co/csukuangfj/"
    "sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23/resolve/main/"
)
FILES = {
    "encoder.int8.onnx": (
        "encoder-epoch-99-avg-1.int8.onnx",
        21621684,
        "1c556ea57cec304e55ec4b72e52c1cc098bb01476ed7d90f3de939fe126487b1",
    ),
    "decoder.int8.onnx": (
        "decoder-epoch-99-avg-1.int8.onnx",
        1888682,
        "22f123bb8cba9b38974b3df18a3f45e7081f4985ebb2e075d9f21f618c468bbf",
    ),
    "joiner.int8.onnx": (
        "joiner-epoch-99-avg-1.int8.onnx",
        1795562,
        "a7cf9d82757bdcf786059454495a9ca95e4bd7347f72473fc08d794475c36169",
    ),
    "tokens.txt": (
        "tokens.txt",
        48697,
        "8b294db9045d6e5f94647f4c1eec1af4da143a75053c399611444b378ff966ac",
    ),
}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    dest_dir = os.path.join("assets", "asr")
    os.makedirs(dest_dir, exist_ok=True)
    for local, (remote, size, digest) in FILES.items():
        dest = os.path.join(dest_dir, local)
        if (
            os.path.exists(dest)
            and os.path.getsize(dest) == size
            and sha256(dest) == digest
        ):
            print(f"ok (cached) {local}")
            continue
        print(f"downloading {remote} -> {dest}")
        urllib.request.urlretrieve(BASE + remote, dest)
        if os.path.getsize(dest) != size or sha256(dest) != digest:
            print(f"ERROR: {local} size/hash mismatch", file=sys.stderr)
            return 1
        print(f"ok {local}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
