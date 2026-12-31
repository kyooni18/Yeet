#!/usr/bin/env python3
"""Builds the SearXNG folder Yeet ships: a portable CPython with SearXNG's dependencies, the searx package at a pinned
commit, and yeet_search.py. No server is involved; Yeet runs yeet_search.py once per search.

Usage: bundle.py OUTPUT_DIR   (builds for the host it runs on)

SearXNG is AGPL-3.0-or-later; its licence and source are copied into the output and must stay with it.
"""

import hashlib
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

SEARXNG_REPO = "https://github.com/searxng/searxng.git"
SEARXNG_COMMIT = "05cd77f71b466b7674658429d834a8db3b26811f"
PYTHON_VERSION, PYTHON_RELEASE = "3.13.18", "20261215"
PYTHON_BASE = f"https://github.com/astral-sh/python-build-standalone/releases/download/{PYTHON_RELEASE}"


def host_triple() -> str:
    machine = platform.machine().lower()
    arch = {"amd64": "x86_64", "x86_64": "x86_64", "arm64": "aarch64", "aarch64": "aarch64"}[machine]
    system = {"Darwin": "apple-darwin", "Linux": "unknown-linux-gnu", "Windows": "pc-windows-msvc"}[platform.system()]
    return f"{arch}-{system}"


def download(url: str, path: str) -> None:
    with urllib.request.urlopen(url, timeout=120) as response, open(path, "wb") as file:
        shutil.copyfileobj(response, file)


def fetch_python(scratch: str, output: str) -> str:
    name = f"cpython-{PYTHON_VERSION}+{PYTHON_RELEASE}-{host_triple()}-install_only_stripped.tar.gz"
    archive, sums = os.path.join(scratch, name), os.path.join(scratch, "SHA256SUMS")
    download(f"{PYTHON_BASE}/SHA256SUMS", sums)
    download(f"{PYTHON_BASE}/{name.replace('+', '%2B')}", archive)
    with open(sums, encoding="utf-8") as file:
        expected = dict(reversed(line.split()) for line in file if line.strip())[name]
    with open(archive, "rb") as file:
        actual = hashlib.sha256(file.read()).hexdigest()
    if actual != expected:
        raise SystemExit(f"checksum mismatch for {name}")
    with tarfile.open(archive) as tar:
        if hasattr(tarfile, "data_filter"):
            tar.extractall(output, filter="data")
        else:
            tar.extractall(output)
    if platform.system() == "Windows":
        return os.path.join(output, "python", "python.exe")
    return os.path.join(output, "python", "bin", "python3")


def trim(root: str, python: str) -> None:
    """Drops what a search never imports, then byte-compiles so each search does not recompile (it runs with -B)."""
    unused = {"pip", "ensurepip", "idlelib", "tkinter", "turtledemo", "include", "Include", "tcl", "__pycache__"}
    for parent, directories, _ in os.walk(root):
        for name in list(directories):
            if name in unused or (name.startswith("pip-") and name.endswith(".dist-info")):
                shutil.rmtree(os.path.join(parent, name))
                directories.remove(name)
    subprocess.run([python, "-I", "-m", "compileall", "-q", "--invalidation-mode", "unchecked-hash", root],
                   check=False, stdout=subprocess.DEVNULL)


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    output = os.path.abspath(sys.argv[1])
    staging = output + ".new"
    shutil.rmtree(staging, ignore_errors=True)
    os.makedirs(staging)
    with tempfile.TemporaryDirectory() as scratch:
        python = fetch_python(scratch, staging)

        source = os.path.join(scratch, "searxng")
        git = ["git", "-c", "core.autocrlf=false", "-C", source]
        subprocess.run(["git", "init", "-q", source], check=True)
        subprocess.run(git + ["fetch", "-q", "--depth", "1", SEARXNG_REPO, SEARXNG_COMMIT], check=True)
        subprocess.run(git + ["checkout", "-q", "FETCH_HEAD"], check=True)

        subprocess.run([python, "-I", "-m", "pip", "install", "--quiet", "--disable-pip-version-check",
                        "--only-binary=:all:", "-r", os.path.join(source, "requirements.txt")], check=True)

        target = os.path.join(staging, "searxng")
        # The web page parts stay: SearXNG refuses to start without their directories, though nothing is served.
        shutil.copytree(os.path.join(source, "searx"), os.path.join(target, "searx"),
                        ignore=shutil.ignore_patterns("__pycache__"))
        shutil.copy(os.path.join(source, "LICENSE"), target)
        with open(os.path.join(target, "SOURCE.txt"), "w", encoding="utf-8") as file:
            file.write(f"SearXNG, unmodified, from {SEARXNG_REPO} at commit {SEARXNG_COMMIT}.\n")

    shutil.copy(os.path.join(os.path.dirname(os.path.abspath(__file__)), "yeet_search.py"), staging)
    trim(staging, python)
    shutil.rmtree(output, ignore_errors=True)
    os.rename(staging, output)
    print(f"Built {output}")


if __name__ == "__main__":
    main()
