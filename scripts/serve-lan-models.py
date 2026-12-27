#!/usr/bin/env python3
"""
Generates a real SHA-256 verified models.json from this Mac's installed Core AI
models (WhisperSmallEN, ForgeE2B, EmbeddingGemma2, slim JeffV4) and serves them
over LAN HTTP so you can test the full download + install + onboarding flow on
another Apple Silicon Mac without creating any cloud accounts.

Usage:
  python3 scripts/serve-lan-models.py [--port 8099] [--host 0.0.0.0]
"""

import argparse
import hashlib
import http.server
import json
import os
import shutil
import socket
import socketserver
import sys
import tempfile
from pathlib import Path
from urllib.parse import quote


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def lan_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        return "127.0.0.1"


def collect_dir_files(src_root: Path, url_prefix: str, exclude_names=None):
    exclude_names = set(exclude_names or [])
    entries = []
    total = 0
    for dirpath, dirnames, filenames in os.walk(src_root):
        dirnames[:] = [d for d in sorted(dirnames) if not d.startswith(".")]
        for fname in sorted(filenames):
            if fname.startswith(".") or fname in exclude_names:
                continue
            full = Path(dirpath) / fname
            if not full.is_file():
                continue
            rel = full.relative_to(src_root).as_posix()
            size = full.stat().st_size
            total += size
            print(f"  hashing {rel} ({size / (1024 * 1024):.1f} MB)...", flush=True)
            entries.append({
                "relativePath": rel,
                "url": f"{url_prefix}/{quote(rel)}",
                "sha256": sha256_file(full),
                "bytes": size,
            })
    return entries, total


def main():
    ap = argparse.ArgumentParser(description="Serve local Core AI models + models.json over LAN HTTP")
    ap.add_argument("--port", type=int, default=8099)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--base-url", default="", help="Override base URL in models.json (e.g. https://huggingface.co/.../resolve/main)")
    ap.add_argument("--manifest-only", default="", help="Write models.json to path and exit without serving")
    args = ap.parse_args()

    home = Path.home()
    app_sup = home / "Library/Application Support/AnemllAgentHost"
    ip = lan_ip()
    base_url = args.base_url.rstrip("/") if args.base_url else f"http://{ip}:{args.port}"

    stage = Path(tempfile.mkdtemp(prefix="anemll-lan-models-"))
    print(f"Staging symlinks in {stage}...", flush=True)

    packages = []

    def add_symlink_pkg(pkg_id, name, summary, subpath, src_dir, required, min_ram, est_ram, required_files, exclude=None):
        if not src_dir or not src_dir.exists():
            print(f"[skip] {name}: not found at {src_dir}")
            return
        if not all((src_dir / r).exists() for r in required_files):
            print(f"[skip] {name}: missing required files under {src_dir}")
            return
        print(f"[pack] {name} <- {src_dir}", flush=True)
        link = stage / subpath
        if not link.exists():
            os.symlink(src_dir, link)
        files, total = collect_dir_files(src_dir, f"{base_url}/{quote(subpath)}", exclude_names=exclude)
        packages.append({
            "id": pkg_id,
            "name": name,
            "summary": summary,
            "kind": "core_ai",
            "required": required,
            "minRAMGB": min_ram,
            "totalBytes": total,
            "installSubpath": subpath,
            "requiredFiles": required_files,
            "files": files,
            "quantization": "Core AI ANE",
            "estimatedRAMGB": est_ram,
            "supportedChips": ["M1", "M2", "M3", "M4", "M5", "M6"],
        })

    # 1. Whisper Small EN
    whisper_dir = app_sup / "Models/WhisperSmallEN"
    if not whisper_dir.exists():
        whisper_dir = app_sup / "WhisperSmallEN"
    add_symlink_pkg(
        "whisper-small-en", "Whisper Small EN (Core AI)",
        "Local speech recognition on Apple Neural Engine + GPU",
        "WhisperSmallEN", whisper_dir, True, 16, 0.7,
        ["encode.aimodel/main.mlirb", "decode.aimodel/main.mlirb", "mel.bin", "vocabulary.json"],
    )

    # 2. Gemma 4 E2B + Vision
    gemma_dir = app_sup / "Models/ForgeE2B"
    if not gemma_dir.exists():
        gemma_dir = app_sup / "ForgeE2B"
    add_symlink_pkg(
        "gemma-4-e2b-vision", "Gemma 4 E2B + Vision (Core AI)",
        "Local visual inspection (locate + describe) and offline agent planner",
        "ForgeE2B", gemma_dir, True, 16, 2.8,
        ["tokenizer.model", "layers.npy", "tree8.aimodel/main.mlirb", "drafter.aimodel/main.mlirb"],
    )

    # 3. EmbeddingGemma 2
    emb_dir = app_sup / "Models/EmbeddingGemma2"
    if not emb_dir.exists():
        emb_dir = home / ".anemll-embeddings"
    add_symlink_pkg(
        "embedding-gemma-2", "EmbeddingGemma 2 (Core AI)",
        "Local semantic retrieval for controls, apps, and session memory",
        "EmbeddingGemma2", emb_dir, True, 16, 0.8,
        ["ane/host/tokenizer.model", "ane/host/embed_tokens.safetensors", "ane/text_embeds_s320/text_embeds_s320.aimodel/main.mlirb"],
    )

    # 4. Slim Jeff v4 (omits unused 1.6 GB model.safetensors!)
    jeff_model = home / "Models/jeff-ane/base/model"
    jeff_build = home / "Models/jeff-coreai/adapters/macos-v4-e3-s0/coreai"
    if jeff_model.exists() and jeff_build.exists():
        print(f"[pack] Jeff v4 (slim) <- {jeff_model} + {jeff_build}", flush=True)
        jstage = stage / "JeffV4"
        jstage.mkdir(parents=True, exist_ok=True)
        for fname in ["tokenizer.json", "decision_config.json", "embed_tokens_fp16.npy", "config.json"]:
            src = jeff_model / fname
            if src.exists():
                os.symlink(src, jstage / fname)
        os.symlink(jeff_build, jstage / "coreai")
        files, total = collect_dir_files(jstage, f"{base_url}/JeffV4")
        packages.append({
            "id": "jeff-v4",
            "name": "Jeff v4 Hierarchical (Core AI)",
            "summary": "Fast ~67 ms target selector on ANE (slim bundle, no base safetensors)",
            "kind": "core_ai",
            "required": False,
            "minRAMGB": 16,
            "totalBytes": total,
            "installSubpath": "JeffV4",
            "requiredFiles": ["tokenizer.json", "decision_config.json", "embed_tokens_fp16.npy", "coreai/manifest.json"],
            "files": files,
            "quantization": "Core AI ANE",
            "estimatedRAMGB": 1.1,
            "supportedChips": ["M1", "M2", "M3", "M4", "M5", "M6"],
        })

    manifest = {
        "schemaVersion": 1,
        "releaseTag": "0.5.2-b43",
        "forgeDownloadURL": "https://github.com/Anemll/anemll-forge",
        "packages": packages,
    }
    manifest_json = json.dumps(manifest, indent=2)
    (stage / "models.json").write_text(manifest_json, encoding="utf-8")

    if args.manifest_only:
        Path(args.manifest_only).write_text(manifest_json, encoding="utf-8")
        print(f"Wrote manifest to {args.manifest_only} ({len(packages)} packages)")
        shutil.rmtree(stage, ignore_errors=True)
        return

    print("\n" + "=" * 72)
    print(f"Serving {len(packages)} Core AI packages on {base_url}/models.json")
    print(f"On the other Mac, paste into Setup Wizard -> Manifest Source:")
    print(f"  {base_url}/models.json")
    print("Or launch directly:")
    print(f"  open /Applications/AnemllAgentHost.app --args --models-manifest {base_url}/models.json")
    print("=" * 72 + "\n", flush=True)

    class RangeHandler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **kw):
            super().__init__(*a, directory=str(stage), **kw)

        def send_head(self):
            path = self.translate_path(self.path)
            if os.path.isfile(path) and "Range" in self.headers:
                range_hdr = self.headers["Range"]
                if range_hdr.startswith("bytes="):
                    start_s, _, end_s = range_hdr[6:].partition("-")
                    size = os.path.getsize(path)
                    start = int(start_s) if start_s else 0
                    end = int(end_s) if end_s else size - 1
                    end = min(end, size - 1)
                    if 0 <= start <= end < size:
                        f = open(path, "rb")
                        f.seek(start)
                        self.send_response(206)
                        self.send_header("Content-Type", self.guess_type(path))
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                        self.send_header("Content-Length", str(end - start + 1))
                        self.end_headers()
                        return f
            return super().send_head()

    class ThreadedTCP(socketserver.ThreadingMixIn, socketserver.TCPServer):
        allow_reuse_address = True
        daemon_threads = True

    try:
        with ThreadedTCP((args.host, args.port), RangeHandler) as httpd:
            httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")
    finally:
        shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    main()
