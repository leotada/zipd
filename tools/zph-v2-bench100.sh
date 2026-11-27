#!/usr/bin/env bash
# Official 100 MiB (104,857,600 B) mixed-corpus benchmark for ZPH v2 vs zstd, xz, and 7z.
#
# Corpus composition (100.00 MiB):
#   - 35 MiB structured logs (tools/benchmark-data/mixed-128m.log)
#   - 30 MiB ELF x86-64 binaries (/usr/bin/*)
#   - 20 MiB source code, specs, headers & text
#   - 15 MiB incompressible data (tools/benchmark-data/lcg-64m.bin)
#
# Usage:
#   tools/zph-v2-bench100.sh
#   ZIPD=path/to/ldc-zipd tools/zph-v2-bench100.sh
#   THREADS=4 tools/zph-v2-bench100.sh   (default: up to 8)
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export ZIPD="${ZIPD:-$ROOT_DIR/packages/compress-cli/zipd}"
DATA_DIR="$ROOT_DIR/tools/benchmark-data"

if [[ ! -x "$ZIPD" ]]; then
    echo "zph-v2-bench100: $ZIPD not found or not executable" >&2
    exit 1
fi

if [[ ! -f "$DATA_DIR/mixed-128m.log" || ! -f "$DATA_DIR/lcg-64m.bin" || ! -f "$DATA_DIR/compressible-128m.txt" ]]; then
    echo "zph-v2-bench100: generating benchmark-data..."
    bash "$ROOT_DIR/tools/benchmark-data.sh"
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

head -c 36700160 "$DATA_DIR/mixed-128m.log" > "$TMP_DIR/p1.bin"
head -c 31457280 /usr/bin/dmd /usr/bin/ld.bfd /usr/bin/as /usr/bin/gdb /usr/bin/objdump /usr/bin/gcc /usr/bin/g++ /usr/bin/python3 /usr/bin/bash /usr/bin/tar /usr/bin/git 2>/dev/null \
    | head -c 31457280 > "$TMP_DIR/p2.bin"
{
    cat "$ROOT_DIR"/packages/compressor/source/zipd/compressor/*.d "$ROOT_DIR/ZPH_V2_SPEC.md" /usr/include/*.h 2>/dev/null || true
    head -c 20971520 "$DATA_DIR/compressible-128m.txt"
} | head -c 20971520 > "$TMP_DIR/p3.bin"
head -c 15728640 "$DATA_DIR/lcg-64m.bin" > "$TMP_DIR/p4.bin"

cat "$TMP_DIR/p1.bin" "$TMP_DIR/p2.bin" "$TMP_DIR/p3.bin" "$TMP_DIR/p4.bin" > "$TMP_DIR/corpus-100m.bin"
rm -f "$TMP_DIR/p1.bin" "$TMP_DIR/p2.bin" "$TMP_DIR/p3.bin" "$TMP_DIR/p4.bin"

export TMP_DIR
python3 - <<'EOF'
import os, shutil, subprocess, time

ZIPD = os.environ["ZIPD"]
TMP = os.environ["TMP_DIR"]
SRC = os.path.join(TMP, "corpus-100m.bin")
SZ = os.path.getsize(SRC)
MB = SZ / (1024 * 1024)
MAXT = os.environ.get("THREADS") or str(min(os.cpu_count() or 8, 8))
print(f"Corpus: {SZ} B ({MB:.2f} MiB), CPUs={MAXT}\n")

def timed(cmd, stdout=subprocess.PIPE):
    t0 = time.perf_counter()
    r = subprocess.run(cmd, stdout=stdout, stderr=subprocess.PIPE)
    dt = time.perf_counter() - t0
    if r.returncode != 0:
        raise RuntimeError(f"FAILED: {' '.join(cmd)}\n{r.stderr.decode()}")
    return dt, r.stdout

for label, args, threads_list in [
    ("ZPH v2 -L1", ["--level", "1"], ["1", MAXT]),
    ("ZPH v2 -L3", ["--level", "3"], ["1", MAXT]),
    ("ZPH v2 -L6 (auto 64m)", ["--level", "6"], [MAXT]),
    ("ZPH v2 -L6 (--chunk-size 16m)", ["--level", "6", "--chunk-size", "16m"], [MAXT]),
]:
    out = os.path.join(TMP, "out.zph")
    dec = os.path.join(TMP, "dec.bin")
    for t in threads_list:
        for p in (out, dec):
            if os.path.exists(p): os.remove(p)
        t_enc, _ = timed([ZIPD, "compress", SRC, "-o", out, "--codec", "zph", "--threads", t, "--force", "--quiet"] + args)
        t_dec1, _ = timed([ZIPD, "decompress", out, "-o", dec, "--threads", "1", "--force", "--quiet"])
        subprocess.run(["cmp", "-s", SRC, dec], check=True)
        t_decm, _ = timed([ZIPD, "decompress", out, "-o", dec, "--threads", MAXT, "--force", "--quiet"])
        subprocess.run(["cmp", "-s", SRC, dec], check=True)
        t_tst1, _ = timed([ZIPD, "test", out, "--threads", "1", "--quiet"])
        t_tstm, _ = timed([ZIPD, "test", out, "--threads", MAXT, "--quiet"])
        _, info = timed([ZIPD, "info", out])
        csz = os.path.getsize(out)
        print(f"{label:<30} ({t:>2}T enc): {csz:>10} B ({100.0*csz/SZ:5.2f}%) | enc={MB/t_enc:6.2f} MiB/s | dec 1T={MB/t_dec1:6.1f} {MAXT}T={MB/t_decm:6.1f} | test 1T={MB/t_tst1:6.1f} {MAXT}T={MB/t_tstm:6.1f} MiB/s | {info.decode().strip()}")

if shutil.which("zstd"):
    for label, zargs in [
        ("zstd -3 (1T)", ["-3", "-T1"]),
        (f"zstd -3 ({MAXT}T)", ["-3", f"-T{MAXT}"]),
        (f"zstd -9 ({MAXT}T)", ["-9", f"-T{MAXT}"]),
        (f"zstd -19 ({MAXT}T)", ["-19", f"-T{MAXT}"]),
    ]:
        out = os.path.join(TMP, "out.zst")
        dec = os.path.join(TMP, "dec.bin")
        for p in (out, dec):
            if os.path.exists(p): os.remove(p)
        t_enc, _ = timed(["zstd"] + zargs + ["-f", "-q", SRC, "-o", out])
        t_dec, _ = timed(["zstd", "-d", "-f", "-q", out, "-o", dec])
        t_null, _ = timed(["zstd", "-d", "-c", "-q", out], stdout=subprocess.DEVNULL)
        csz = os.path.getsize(out)
        print(f"{label:<30}          : {csz:>10} B ({100.0*csz/SZ:5.2f}%) | enc={MB/t_enc:6.2f} MiB/s | dec file={MB/t_dec:6.1f} /dev/null={MB/t_null:6.1f} MiB/s")

if shutil.which("xz"):
    for label, xargs in [
        ("xz -6 (1T)", ["-6", "-T1"]),
        (f"xz -6 ({MAXT}T)", ["-6", f"-T{MAXT}"]),
        (f"xz -9 ({MAXT}T)", ["-9", f"-T{MAXT}"]),
    ]:
        out = os.path.join(TMP, "out.xz")
        dec = os.path.join(TMP, "dec.bin")
        for p in (out, dec):
            if os.path.exists(p): os.remove(p)
        with open(out, "wb") as fh:
            t_enc, _ = timed(["xz"] + xargs + ["-c", SRC], stdout=fh)
        with open(dec, "wb") as fh:
            t_dec1, _ = timed(["xz", "-d", "-T1", "-c", out], stdout=fh)
        with open(dec, "wb") as fh:
            t_decm, _ = timed(["xz", "-d", f"-T{MAXT}", "-c", out], stdout=fh)
        t_null, _ = timed(["xz", "-d", f"-T{MAXT}", "-c", out], stdout=subprocess.DEVNULL)
        csz = os.path.getsize(out)
        print(f"{label:<30}          : {csz:>10} B ({100.0*csz/SZ:5.2f}%) | enc={MB/t_enc:6.2f} MiB/s | dec 1T={MB/t_dec1:6.1f} {MAXT}T={MB/t_decm:6.1f} /dev/null={MB/t_null:6.1f} MiB/s")

if shutil.which("7z"):
    for label, mx in [("7z -mx=6 (MT)", "-mx=6"), ("7z -mx=9 (MT)", "-mx=9")]:
        out = os.path.join(TMP, "out.7z")
        if os.path.exists(out): os.remove(out)
        t_enc, _ = timed(["7z", "a", mx, f"-mmt={MAXT}", "-bd", out, SRC])
        t_tst, _ = timed(["7z", "t", "-bd", out])
        csz = os.path.getsize(out)
        print(f"{label:<30}          : {csz:>10} B ({100.0*csz/SZ:5.2f}%) | enc={MB/t_enc:6.2f} MiB/s | test={MB/t_tst:6.1f} MiB/s")
EOF
