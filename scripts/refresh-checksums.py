#!/usr/bin/env python3
"""Keep the per-architecture sha256 ARGs in the Dockerfile in sync with the
pinned `<TOOL>_VERSION` ARGs of every release binary we download.

Usage:
  refresh-checksums.py            recompute tools whose *_VERSION line changed
                                  in `git diff HEAD` (what Renovate's
                                  postUpgradeTasks needs); falls back to all
                                  tools when git is unavailable
  refresh-checksums.py --tool N   recompute one tool; N is the Renovate depName
                                  (mikefarah/yq, ..., dsh-superagent) or ARG
                                  prefix (YQ)
  refresh-checksums.py --all      recompute every tool
  refresh-checksums.py --check    offline structural check: every tool has a
                                  version and two well-formed sha256 ARGs
  refresh-checksums.py --verify   download everything and fail on any drift
                                  (no file changes)

Where upstream publishes checksums, the downloaded asset is cross-checked
against them and any mismatch aborts (every current tool publishes them); the
Docker build re-verifies every hash either way.

dsh-superagent (the superagent variant's source) is one architecture-neutral
tarball: ARG SUPERAGENT_SHA256 is the sha256 of GitHub's codeload tarball of
the commit in ARG SUPERAGENT_REVISION. GitHub publishes no checksum for it, so
the tarball is downloaded twice and its embedded commit id (the gzip'd tar's
pax comment) must equal the pinned revision.
"""

from __future__ import annotations

import argparse
import functools
import hashlib
import io
import re
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

ROOT = Path(__file__).resolve().parent.parent
DOCKERFILE = ROOT / "Dockerfile"
ARCHES = ("amd64", "arm64")
UA = {"User-Agent": "deepseek-harness-augmented-refresh-checksums"}


def fetch(url: str, attempts: int = 3) -> bytes:
    last_err: Exception | None = None
    for i in range(1, attempts + 1):
        try:
            req = urllib.request.Request(url, headers=UA)
            with urllib.request.urlopen(req, timeout=300) as resp:
                return resp.read()
        except (urllib.error.URLError, TimeoutError, OSError) as err:
            last_err = err
            if i < attempts:
                time.sleep(i * 2)
    assert last_err is not None
    raise last_err


@functools.lru_cache(maxsize=None)
def fetch_text(url: str) -> str:
    return fetch(url).decode()


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sums_file_lookup(text: str, filename: str) -> str | None:
    """Parse `<hash>  <file>` (sha256sum / goreleaser) style content."""
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[-1].lstrip("*").removeprefix("./") == filename and re.fullmatch(r"[0-9a-f]{64}", parts[0]):
            return parts[0]
    return None


@dataclass
class Tool:
    key: str  # ARG prefix, e.g. YQ -> YQ_VERSION, YQ_SHA256_AMD64
    dep: str  # Renovate depName in the Dockerfile annotation
    url: Callable[[str, str], str]  # (version, arch) -> asset URL
    published: Callable[[str, str, str], str | None] | None = None  # (version, arch, url) -> expected sha

    def filename(self, version: str, arch: str) -> str:
        return self.url(version, arch).rsplit("/", 1)[-1]


def _fzf_published(v: str, arch: str, url: str) -> str | None:
    text = fetch_text(f"https://github.com/junegunn/fzf/releases/download/v{v}/fzf_{v}_checksums.txt")
    return sums_file_lookup(text, url.rsplit("/", 1)[-1])


def _atuin_published(v: str, arch: str, url: str) -> str | None:
    text = fetch_text(url + ".sha256")
    first = text.split()
    return first[0] if first and re.fullmatch(r"[0-9a-f]{64}", first[0]) else None


def _yq_published(v: str, arch: str, url: str) -> str | None:
    base = f"https://github.com/mikefarah/yq/releases/download/v{v}"
    order = fetch_text(f"{base}/checksums_hashes_order").split()
    try:
        idx = order.index("SHA-256")
    except ValueError:
        return None
    name = url.rsplit("/", 1)[-1]
    for line in fetch_text(f"{base}/checksums").splitlines():
        parts = line.split()
        if parts and parts[0] == name and len(parts) > idx + 1:
            return parts[idx + 1]
    return None


def _ocr_published(v: str, arch: str, url: str) -> str | None:
    text = fetch_text(f"https://github.com/alibaba/open-code-review/releases/download/v{v}/sha256sum.txt")
    return sums_file_lookup(text, url.rsplit("/", 1)[-1])


ATUIN_TARGET = {"amd64": "x86_64-unknown-linux-musl", "arm64": "aarch64-unknown-linux-musl"}

SUPERAGENT_DEP = "dsh-superagent"
SUPERAGENT_REPO = "louisremi/dsh-superagent-prototype"


def superagent_sha(revision: str) -> str:
    url = f"https://codeload.github.com/{SUPERAGENT_REPO}/tar.gz/{revision}"
    print(f"  SUPERAGENT {revision}: {url}", file=sys.stderr)
    first = fetch(url)
    with tarfile.open(fileobj=io.BytesIO(first), mode="r:gz") as tar:
        if tar.pax_headers.get("comment") != revision:
            sys.exit(f"error: {url} is commit {tar.pax_headers.get('comment')!r}, expected {revision}")
    digest = sha256(first)
    if sha256(fetch(url)) != digest:
        sys.exit(f"error: {url} is not reproducible (two downloads differ); refusing to pin it")
    print("    ok, embedded commit matches and a second download is identical", file=sys.stderr)
    return digest


def superagent_problems(text: str) -> list[str]:
    problems = []
    rev = read_arg(text, "SUPERAGENT_REVISION")
    if rev is None or not re.fullmatch(r"[0-9a-f]{40}", rev):
        problems.append(f"missing/malformed ARG SUPERAGENT_REVISION={rev}")
    val = read_arg(text, "SUPERAGENT_SHA256")
    if val is None or not re.fullmatch(r"[0-9a-f]{64}", val):
        problems.append(f"missing/malformed ARG SUPERAGENT_SHA256={val}")
    return problems

TOOLS = [
    Tool(
        "YQ",
        "mikefarah/yq",
        lambda v, a: f"https://github.com/mikefarah/yq/releases/download/v{v}/yq_linux_{a}",
        _yq_published,
    ),
    Tool(
        "FZF",
        "junegunn/fzf",
        lambda v, a: f"https://github.com/junegunn/fzf/releases/download/v{v}/fzf-{v}-linux_{a}.tar.gz",
        _fzf_published,
    ),
    Tool(
        "ATUIN",
        "atuinsh/atuin",
        lambda v, a: f"https://github.com/atuinsh/atuin/releases/download/v{v}/atuin-{ATUIN_TARGET[a]}.tar.gz",
        _atuin_published,
    ),
    Tool(
        "OCR",
        "alibaba/open-code-review",
        lambda v, a: f"https://github.com/alibaba/open-code-review/releases/download/v{v}/opencodereview-linux-{a}",
        _ocr_published,
    ),
]


def read_arg(text: str, name: str) -> str | None:
    m = re.search(rf"^ARG {name}=(\S+)$", text, re.M)
    return m.group(1) if m else None


def write_arg(text: str, name: str, value: str) -> str:
    new, n = re.subn(rf"^ARG {name}=\S+$", f"ARG {name}={value}", text, flags=re.M)
    if n != 1:
        sys.exit(f"error: expected exactly one 'ARG {name}=' line in Dockerfile, found {n}")
    return new


def changed_keys() -> set[str] | None:
    try:
        diff = subprocess.run(
            ["git", "diff", "HEAD", "--unified=0", "--", str(DOCKERFILE)],
            cwd=ROOT, capture_output=True, text=True, check=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    keys = set()
    for line in diff.splitlines():
        m = re.match(r"^\+ARG ([A-Z0-9]+)_VERSION=", line)
        if m:
            keys.add(m.group(1))
        if re.match(r"^\+ARG SUPERAGENT_REVISION=", line):
            keys.add("SUPERAGENT")
    return keys


def compute(tool: Tool, version: str) -> dict[str, str]:
    out = {}
    for arch in ARCHES:
        url = tool.url(version, arch)
        print(f"  {tool.key} {version} {arch}: {url}", file=sys.stderr)
        digest = sha256(fetch(url))
        if tool.published is not None:
            expected = tool.published(version, arch, url)
            if expected is None:
                sys.exit(f"error: {tool.key} {version} {arch}: upstream checksum entry not found")
            if expected != digest:
                sys.exit(f"error: {tool.key} {version} {arch}: downloaded {digest} != published {expected}")
            print(f"    ok, matches upstream-published checksum", file=sys.stderr)
        else:
            print(f"    no upstream checksum published; trusting first download", file=sys.stderr)
        out[arch] = digest
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--tool", metavar="NAME")
    mode.add_argument("--all", action="store_true")
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--verify", action="store_true")
    args = ap.parse_args()

    text = DOCKERFILE.read_text()
    problems = []
    for tool in TOOLS:
        if read_arg(text, f"{tool.key}_VERSION") is None:
            problems.append(f"missing ARG {tool.key}_VERSION")
        for arch in ARCHES:
            val = read_arg(text, f"{tool.key}_SHA256_{arch.upper()}")
            if val is None or not re.fullmatch(r"[0-9a-f]{64}", val):
                problems.append(f"missing/malformed ARG {tool.key}_SHA256_{arch.upper()}={val}")
    problems += superagent_problems(text)
    if args.check:
        for p in problems:
            print(f"error: {p}", file=sys.stderr)
        if not problems:
            print(f"ok: {len(TOOLS)} tools x {len(ARCHES)} arches and the superagent source have well-formed checksums")
        return 1 if problems else 0

    if args.tool:
        match = [t.key for t in TOOLS if args.tool in (t.key, t.dep)]
        if args.tool in ("SUPERAGENT", SUPERAGENT_DEP):
            match = ["SUPERAGENT"]
        if not match:
            sys.exit(f"error: unknown tool {args.tool!r}; known: {', '.join([t.dep for t in TOOLS] + [SUPERAGENT_DEP])}")
        selected = set(match)
    elif args.all or args.verify:
        selected = {t.key for t in TOOLS} | {"SUPERAGENT"}
    else:
        selected = changed_keys()
        if selected is None:
            print("git diff unavailable; refreshing all tools", file=sys.stderr)
            selected = {t.key for t in TOOLS} | {"SUPERAGENT"}

    drift = []
    for tool in TOOLS:
        if tool.key not in selected:
            continue
        version = read_arg(text, f"{tool.key}_VERSION")
        if version is None:
            sys.exit(f"error: missing ARG {tool.key}_VERSION")
        for arch, digest in compute(tool, version).items():
            name = f"{tool.key}_SHA256_{arch.upper()}"
            cur = read_arg(text, name)
            if cur != digest:
                drift.append(f"{name}: {cur} -> {digest}")
                if not args.verify:
                    text = write_arg(text, name, digest)
    if "SUPERAGENT" in selected:
        rev = read_arg(text, "SUPERAGENT_REVISION")
        if rev is None:
            sys.exit("error: missing ARG SUPERAGENT_REVISION")
        digest = superagent_sha(rev)
        cur = read_arg(text, "SUPERAGENT_SHA256")
        if cur != digest:
            drift.append(f"SUPERAGENT_SHA256: {cur} -> {digest}")
            if not args.verify:
                text = write_arg(text, "SUPERAGENT_SHA256", digest)

    if args.verify:
        for d in drift:
            print(f"drift: {d}", file=sys.stderr)
        return 1 if drift else 0

    if drift:
        DOCKERFILE.write_text(text)
        for d in drift:
            print(f"updated {d}")
    else:
        print("checksums already up to date" if selected else "no tool versions changed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
