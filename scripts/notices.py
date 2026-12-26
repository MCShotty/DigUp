#!/usr/bin/env python3
"""Writes the third-party notices DigUp's Windows and Linux packages carry: the license of every library they ship, from
the libraries' own license files (llama.cpp's and PDFium's from Vendor/, ffmpeg's, dav1d's and zlib's from the small
ffmpeg scripts/build-ffmpeg.sh makes, Swift's from the toolchain or scripts/licenses), and of every Rust crate the app
is built from (Cargo's own record of them, normal dependencies only: build tools and macros don't end up in the app).

    scripts/notices.py linux|windows <out.txt> [--target <rust-triple>]

Run it from the packaging scripts, after scripts/fetch-vendor.sh, scripts/build-llama.sh and scripts/build-ffmpeg.sh.
It stops if a license it needs is missing: the packages don't go out without their notices.
"""
import argparse
from email.parser import Parser
import json
import os
import platform as py_platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VENDOR = ROOT / "Vendor"
RULE = "=" * 80
LICENSE_FILE = re.compile(r"(?i)^(licen[cs]e|copying|copyright|notice|unlicense)([-_.].*)?$")
NPU_LICENSE_FILE = re.compile(
    r"(?i)^(licen[cs]e|copying|copyright|notice|unlicense|third[-_]party[-_a-z0-9]*)([-_.].*)?$"
)


def read(path):
    return Path(path).read_text(encoding="utf-8", errors="replace").strip()


def need(path):
    path = Path(path)
    if not path.is_file():
        sys.exit(f"notices: missing {path} (run the vendor and ffmpeg scripts first)")
    return read(path)


def section(title, *texts):
    return "\n".join([RULE, title, RULE, "", *[t.strip() + "\n" for t in texts if t]])


def build_ffmpeg_versions():
    script = read(ROOT / "scripts/build-ffmpeg.sh")
    ffmpeg = re.search(r"^FFMPEG_VERSION=(\S+)", script, re.M).group(1)
    dav1d = re.search(r"^DAV1D_VERSION=(\S+)", script, re.M).group(1)
    return ffmpeg, dav1d


def swift_license():
    """The toolchain's own LICENSE.txt (Linux), else the copy in scripts/licenses (Windows' toolchain ships none)."""
    swift = shutil.which("swift")
    if swift:
        found = Path(swift).resolve().parent.parent / "share" / "swift" / "LICENSE.txt"
        if found.is_file():
            return read(found)
    return need(ROOT / "scripts/licenses/swift-LICENSE.txt")


def stb_license():
    header = need(VENDOR / "stb/include/stb_image.h")
    start = header.rfind("This software is available under 2 licenses")
    if start < 0:
        sys.exit("notices: stb_image.h has no license block")
    block = header[start:].replace("*/", "")
    return "\n".join(line.rstrip() for line in block.splitlines()).strip()


def miniz_license():
    if (VENDOR / "miniz/LICENSE").is_file():
        return read(VENDOR / "miniz/LICENSE")
    sys.exit("notices: Vendor/miniz/LICENSE is missing (run scripts/fetch-vendor.sh)")


def llama_licenses():
    """Read llama.cpp's LICENSE and bundled licenses from Vendor/llama/licenses first (so Vendor/llama can be cached
    without Vendor/llama.cpp), falling back to LLAMA_SOURCE or Vendor/llama.cpp."""
    cached = VENDOR / "llama" / "licenses"
    if (cached / "LICENSE").is_file():
        extras = [path for path in sorted(cached.glob("*")) if path.is_file() and path.name != "LICENSE"]
        return need(cached / "LICENSE"), extras
    candidates = []
    env_source = os.environ.get("LLAMA_SOURCE")
    if env_source:
        candidates.append(Path(env_source))
    candidates.append(VENDOR / "llama.cpp")
    for source in candidates:
        if (source / "LICENSE").is_file():
            extras = [path for path in sorted((source / "licenses").glob("*")) if path.is_file()]
            return need(source / "LICENSE"), extras
    return need(cached / "LICENSE"), []


def default_rust_target(os_name, machine=None):
    arch = (machine or py_platform.machine()).lower()
    rust_arch = "aarch64" if arch in ("aarch64", "arm64") else "x86_64"
    if os_name == "linux":
        return f"{rust_arch}-unknown-linux-gnu"
    if os_name == "windows":
        return f"{rust_arch}-pc-windows-msvc"
    sys.exit(f"notices: unsupported platform {os_name!r}")


def rust_crates(os_name, target=None):
    """The crates in the app's binary for the platform: Cargo's resolve graph from the app, through normal
    dependencies, without proc-macro crates (they run while compiling)."""
    target = target or default_rust_target(os_name)
    metadata = json.loads(subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target],
        cwd=ROOT / "shell/src-tauri", check=True, capture_output=True, encoding="utf-8").stdout)
    packages = {package["id"]: package for package in metadata["packages"]}
    nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
    root = metadata["resolve"]["root"]
    seen, stack = set(), [root]
    while stack:
        current = stack.pop()
        if current in seen:
            continue
        seen.add(current)
        for dependency in nodes[current]["deps"]:
            if not any(kind["kind"] is None for kind in dependency["dep_kinds"]):
                continue
            package = packages[dependency["pkg"]]
            if any("proc-macro" in target_["kind"] for target_ in package["targets"]):
                continue
            stack.append(dependency["pkg"])
    seen.discard(root)
    return sorted((packages[i] for i in seen), key=lambda package: (package["name"], package["version"]))


def rust_section(os_name, target=None):
    crates = rust_crates(os_name, target=target)
    by_text = {}   # a license file's text, its spacing aside → the text and the crates that ship it (printed once)
    without = []
    for crate in crates:
        folder = Path(crate["manifest_path"]).parent
        files = sorted(path for path in folder.iterdir() if path.is_file() and LICENSE_FILE.match(path.name))
        label = f"{crate['name']} {crate['version']} ({crate.get('license') or 'see its files'})"
        if not files:
            without.append((label, crate))
        for path in files:
            text = read(path)
            by_text.setdefault(" ".join(text.split()), (text, []))[1].append(label)
    parts = [RULE, f"Rust crates in the app ({len(crates)}), each under its own license", RULE, "",
             "The app around DigUp's search on Windows and Linux is written in Rust with Tauri (https://tauri.app). "
             "These are the crates it is built from, with the license files they ship; a text several crates share "
             "is printed once, after their names.", ""]
    for text, labels in sorted(by_text.values(), key=lambda item: item[1][0]):
        parts += ["-" * 80, *labels, "-" * 80, "", text, ""]
    if without:
        parts += ["-" * 80, "Crates that ship no license file: their license, authors and source (the license texts are "
                  "above, as other crates ship them):", "-" * 80, ""]
        for label, crate in without:
            authors = ", ".join(crate.get("authors") or []) or "its authors"
            source = crate.get("repository") or f"https://crates.io/crates/{crate['name']}"
            parts += [f"{label}: copyright {authors}; source {source}"]
        parts += [""]
    return "\n".join(parts)


def _find_cpython_license(worker_dir):
    candidates = [
        worker_dir / "python" / "LICENSE.txt",
        worker_dir / "python" / "Lib" / "LICENSE.txt",
        *sorted((worker_dir / "python").glob("lib/python*/LICENSE.txt")),
        *sorted((worker_dir / "python").glob("cpython-*/LICENSE.txt")),
        *sorted((worker_dir / "python").glob("cpython-*/Lib/LICENSE.txt")),
        *sorted((worker_dir / "python").glob("cpython-*/lib/python*/LICENSE.txt")),
    ]
    for path in candidates:
        if path.is_file():
            return read(path)
    return None


def _npu_site_packages(worker_dir):
    dirs = [
        worker_dir / "python" / "Lib" / "site-packages",
        *sorted((worker_dir / "python").glob("lib/python*/site-packages")),
        worker_dir / ".venv" / "Lib" / "site-packages",
        *sorted((worker_dir / ".venv").glob("lib/python*/site-packages")),
    ]
    seen = set()
    result = []
    for path in dirs:
        if path.is_dir():
            key = path.resolve()
            if key not in seen:
                seen.add(key)
                result.append(path)
    return result


def _dist_license_files(dist_info):
    files = [
        path for path in sorted(dist_info.iterdir())
        if path.is_file() and NPU_LICENSE_FILE.match(path.name)
    ]
    for subdir_name in ("licenses", "license_files"):
        subdir = dist_info / subdir_name
        if subdir.is_dir():
            files.extend(path for path in sorted(subdir.rglob("*")) if path.is_file())
    return files


def npu_worker_sections(worker_dir):
    """Notices for the optional bundled Intel NPU worker (standalone CPython + OpenVINO Python packages)."""
    if not ((worker_dir / "python").is_dir() or (worker_dir / ".venv").is_dir()):
        return []

    cpython_text = _find_cpython_license(worker_dir) or (
        "Licensed under the Python Software Foundation License Version 2 (PSF-2.0, "
        "https://docs.python.org/3/license.html)."
    )
    sections = [
        section(
            "CPython 3.12 (https://www.python.org), standalone Python runtime for the bundled Intel NPU worker "
            "(PSF-2.0)",
            cpython_text,
        )
    ]

    dists = {}
    for site_dir in _npu_site_packages(worker_dir):
        for dist_info in sorted(site_dir.glob("*.dist-info")):
            if not dist_info.is_dir():
                continue
            meta_path = dist_info / "METADATA"
            msg = Parser().parsestr(read(meta_path)) if meta_path.is_file() else None
            name = (msg.get("Name") if msg else None) or dist_info.name.split("-", 1)[0]
            version = (msg.get("Version") if msg else None) or ""
            key = (name.lower(), version)
            if key in dists:
                continue
            raw_license = ""
            if msg:
                raw_license = (msg.get("License-Expression") or msg.get("License") or "").strip()
            inline_license_text = None
            if "\n" in raw_license or len(raw_license) > 120:
                inline_license_text = raw_license
                short_license = "see its license below"
            else:
                short_license = raw_license or "see its files"
            source = ""
            if msg:
                home = (msg.get("Home-page") or "").strip()
                if home and home.upper() != "UNKNOWN":
                    source = home
                else:
                    for entry in msg.get_all("Project-URL") or []:
                        _, _, url = entry.partition(",")
                        url = url.strip()
                        if url.startswith(("http://", "https://")):
                            source = url
                            break
            if not source:
                source = f"https://pypi.org/project/{name}/"
            dists[key] = (name, version, short_license, source, _dist_license_files(dist_info), inline_license_text)

    by_text = {}
    without = []
    for key in sorted(dists):
        name, version, short_license, source, files, inline_text = dists[key]
        label = f"{name} {version} ({short_license})".strip()
        texts = [read(path) for path in files if read(path)]
        if not texts and inline_text:
            texts = [inline_text]
        if not texts:
            without.append((label, source))
        for text in texts:
            labels = by_text.setdefault(" ".join(text.split()), (text, []))[1]
            if label not in labels:
                labels.append(label)

    parts = [
        RULE,
        "Intel NPU embedding worker Python packages (OpenVINO, tokenizers, NumPy, Pillow and dependencies)",
        RULE,
        "",
        "When bundled with the Intel NPU worker, DigUp ships Intel OpenVINO "
        "(https://github.com/openvinotoolkit/openvino, Apache-2.0), Hugging Face tokenizers "
        "(https://github.com/huggingface/tokenizers, Apache-2.0), NumPy (https://numpy.org, BSD-3-Clause), "
        "Pillow (https://python-pillow.org, MIT-CMU), and their Python dependencies under helper/npu-worker/. "
        "The license files bundled by those packages follow; a text several packages share is printed once, after "
        "their names.",
        "",
    ]
    for text, labels in sorted(by_text.values(), key=lambda item: item[1][0].lower()):
        parts += ["-" * 80, *labels, "-" * 80, "", text, ""]
    if without:
        parts += [
            "-" * 80,
            "Bundled Python packages without a separate license file in their distribution metadata:",
            "-" * 80,
            "",
        ]
        for label, source in without:
            parts += [f"{label}: source {source}"]
        parts += [""]
    sections.append("\n".join(parts))
    return sections


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("platform", choices=("linux", "windows"))
    parser.add_argument("out", type=Path)
    parser.add_argument("--target", help="Rust target triple for cargo metadata (default: derived from host arch)")
    args = parser.parse_args()

    os_name, out = args.platform, args.out
    ffmpeg, dav1d = build_ffmpeg_versions()
    llama_license, llama_extra = llama_licenses()
    pdfium = VENDOR / "pdfium"
    ffmpeg_licenses = VENDOR / "ffmpeg/licenses"
    windows = os_name == "windows"

    parts = [
        "DigUp for Windows and Linux includes code from these projects, under their own licenses. Thank you.",
        "",
        "DigUp (https://github.com/ARahim3/DigUp) is MIT licensed; its license is the first one below. The model it uses, "
        "Google DeepMind's EmbeddingGemma 2 (Apache 2.0), isn't part of this download: DigUp downloads it from Hugging "
        "Face on first launch.",
        "",
        section("DigUp", need(ROOT / "LICENSE")),
        section("llama.cpp and ggml (https://github.com/ggml-org/llama.cpp), the embedding runtime, with one small "
                "change in scripts/llama.cpp-no-logits.patch",
                llama_license,
                *[f"{path.name}:\n\n{read(path)}" for path in llama_extra]),
        section("Vulkan headers (https://github.com/KhronosGroup/Vulkan-Headers), compiled into ggml's Vulkan backend",
                "Copyright 2015-2026 The Khronos Group Inc. Licensed under the Apache License, Version 2.0 or the MIT "
                "License, at your option (texts of both are in this file)."),
        section("PDFium (https://pdfium.googlesource.com/pdfium/), built by Benoit Blanchon's pdfium-binaries "
                "(https://github.com/bblanchon/pdfium-binaries), reads PDFs; it includes the libraries whose licenses "
                "follow it",
                need(pdfium / "LICENSE"),
                *[f"{path.name}:\n\n{read(path)}" for path in sorted((pdfium / "licenses").glob("*")) if path.is_file()]),
        section(f"FFmpeg {ffmpeg} (https://ffmpeg.org), reads audio, video and some pictures, as the separate programs "
                f"ffmpeg and ffprobe",
                "FFmpeg is licensed under the GNU Lesser General Public License, version 2.1 or later. This build uses "
                "no GPL or nonfree parts. Its source is FFmpeg's release tarball, "
                f"https://ffmpeg.org/releases/ffmpeg-{ffmpeg}.tar.xz, unmodified, configured and built by "
                "scripts/build-ffmpeg.sh in DigUp's repository (https://github.com/ARahim3/DigUp), which also builds "
                "dav1d and links zlib. ffmpeg and ffprobe run as programs of their own: you can replace them in DigUp's "
                "helper folder with your own build.",
                f"What this build says about itself:\n\n{need(ffmpeg_licenses / 'ffmpeg-version.txt')}",
                need(ffmpeg_licenses / "ffmpeg-LICENSE.md"),
                need(ffmpeg_licenses / "ffmpeg-COPYING.LGPLv2.1")),
        section(f"dav1d {dav1d} (https://code.videolan.org/videolan/dav1d), decodes AV1 inside ffmpeg",
                need(ffmpeg_licenses / "dav1d-COPYING")),
        section("zlib (https://zlib.net), linked into ffmpeg", need(pdfium / "licenses/zlib.txt")),
        section("SQLite (https://sqlite.org), the index",
                "SQLite is in the public domain: \"The author disclaims copyright to this source code. In place of a "
                "legal notice, here is a blessing: May you do good and not evil. May you find forgiveness for yourself "
                "and forgive others. May you share freely, never taking more than you give.\""),
        section("stb (https://github.com/nothings/stb), reads and writes pictures", stb_license()),
        section("miniz (https://github.com/richgel999/miniz), reads docx and odt files", miniz_license()),
        section("Swift's runtime, Foundation and libdispatch (https://swift.org), which DigUp's helper is written with",
                swift_license()),
        section("ICU (https://icu.unicode.org), in Swift's Foundation and in PDFium (the same license, printed with "
                "PDFium's above)", need(pdfium / "licenses/icu.txt")),
    ]
    parts += npu_worker_sections(ROOT / "shell/src-tauri/helper/npu-worker")
    if windows:
        parts += [section("Microsoft Visual C++ runtime and WebView2",
                          "DigUp's helper ships Microsoft's Visual C++ runtime libraries, which their license allows "
                          "redistributing, and the app's window uses the Microsoft Edge WebView2 runtime that Windows "
                          "provides (its loader is linked into the app under the WebView2 SDK's license).")]
    else:
        parts += [section("The AppImage's libraries",
                          "The AppImage also carries the libraries the app's window uses (GTK, WebKitGTK, GStreamer and "
                          "the plugins it plays sound and video with, and what they need) from Ubuntu 22.04, each with "
                          "its copyright file in usr/share/doc inside the AppImage. "
                          "Their source is Ubuntu's: https://packages.ubuntu.com/jammy. The .deb uses your system's "
                          "own copies instead.")]
    parts.append(rust_section(os_name, target=args.target))
    out.write_text("\n".join(parts) + "\n", encoding="utf-8")
    print(f"{out}: {out.stat().st_size // 1024} KB")


if __name__ == "__main__":
    main()
