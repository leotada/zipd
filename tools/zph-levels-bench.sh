#!/usr/bin/env bash
# Per-level ZPH v2 benchmark: size, encode/decode speed, peak RSS, roundtrip
# and SHA-256 of every compressed output (to prove bit-identity across builds).
#
# Usage:
#   tools/zph-levels-bench.sh
#   ZIPD=path/to/zipd LEVELS="4 5 6" THREADS=4 CORPUS_DIR=/tmp/c tools/zph-levels-bench.sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIPD="${ZIPD:-$ROOT_DIR/packages/compress-cli/zipd}"
export LEVELS="${LEVELS:-1 2 3 4 5 6 7 8 9}"
export THREADS="${THREADS:-$(($(nproc) < 8 ? $(nproc) : 8))}"
DATA_DIR="$ROOT_DIR/tools/benchmark-data"

if [[ ! -x "$ZIPD" ]]; then
    echo "zph-levels-bench: $ZIPD not found or not executable" >&2
    exit 1
fi

if [[ ! -f "$DATA_DIR/mixed-128m.log" || ! -f "$DATA_DIR/lcg-64m.bin" || ! -f "$DATA_DIR/compressible-128m.txt" ]]; then
    bash "$ROOT_DIR/tools/benchmark-data.sh"
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export TMP_DIR

# The mixed corpus matches tools/zph-v2-bench100.sh. Set CORPUS_DIR to reuse the
# same bytes across runs (needed to compare output hashes).
CORPUS_DIR="${CORPUS_DIR:-$TMP_DIR}"
export CORPUS="$CORPUS_DIR/corpus-100m.bin"
export LOG="$DATA_DIR/mixed-128m.log"
if [[ ! -f "$CORPUS" ]]; then
    mkdir -p "$CORPUS_DIR"
    {
        head -c 36700160 "$LOG"
        head -c 31457280 /usr/bin/dmd /usr/bin/ld.bfd /usr/bin/as /usr/bin/gdb /usr/bin/objdump /usr/bin/gcc /usr/bin/g++ /usr/bin/python3 /usr/bin/bash /usr/bin/tar /usr/bin/git 2>/dev/null \
            | head -c 31457280
        {
            cat "$ROOT_DIR"/packages/compressor/source/zipd/compressor/*.d "$ROOT_DIR/ZPH_V2_SPEC.md" /usr/include/*.h 2>/dev/null || true
            head -c 20971520 "$DATA_DIR/compressible-128m.txt"
        } | head -c 20971520
        head -c 15728640 "$DATA_DIR/lcg-64m.bin"
    } > "$CORPUS"
fi

python3 -I - <<'EOF'
import hashlib, os, subprocess, time

ZIPD, TMP = os.environ["ZIPD"], os.environ["TMP_DIR"]
THREADS = os.environ["THREADS"]
LEVELS = os.environ["LEVELS"].split()

def run(cmd):
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL)
    _, status, usage = os.wait4(p.pid, 0)
    dt = time.perf_counter() - t0
    p.returncode = os.waitstatus_to_exitcode(status)
    if p.returncode != 0:
        raise SystemExit("FAILED: " + " ".join(cmd))
    return dt, usage.ru_maxrss / 1024.0

for name, src in [("log-128m", os.environ["LOG"]), ("mixed-100m", os.environ["CORPUS"])]:
    mib = os.path.getsize(src) / (1024 * 1024)
    print(f"\n== {name} ({mib:.0f} MiB, {THREADS}T) ==")
    print("level |    size B | enc MiB/s | dec MiB/s | enc RSS MiB | sha256")
    for lv in LEVELS:
        out, dec = os.path.join(TMP, "o.zph"), os.path.join(TMP, "d.bin")
        common = ["--threads", THREADS, "--force", "--quiet"]
        te, rss = run([ZIPD, "compress", src, "-o", out, "--codec", "zph", "--level", lv] + common)
        td, _ = run([ZIPD, "decompress", out, "-o", dec] + common)
        subprocess.run(["cmp", "-s", src, dec], check=True)
        with open(out, "rb") as fh:
            sha = hashlib.sha256(fh.read()).hexdigest()[:16]
        print(f"{lv:>5} | {os.path.getsize(out):>9} | {mib/te:>9.2f} | {mib/td:>9.1f} | {rss:>11.0f} | {sha}", flush=True)
EOF
