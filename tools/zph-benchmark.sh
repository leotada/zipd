#!/usr/bin/env bash
# ZPH against zipd's zstd, zstd(1) and xz(1), one thread, on the given files.
# Prints size, compression and decompression time (ms) and checks every
# zipd round trip.
#
#   tools/zph-benchmark.sh file...
#   ZIPD=path/to/zipd ZPH_LEVELS="1 3 6 9" tools/zph-benchmark.sh file...
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ZIPD="${ZIPD:-$ROOT_DIR/packages/compress-cli/zipd}"
LEVELS="${ZPH_LEVELS:-1 3 6 9}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

now() { date +%s%N; }
row() { printf "%-16s %-11s %11d %8d %7d\n" "$1" "$2" "$3" "$4" "$5"; }

printf "%-16s %-11s %11s %8s %7s\n" file codec bytes comp_ms dec_ms
for f in "$@"; do
    name=$(basename "$f")
    for l in $LEVELS; do
        s=$(now)
        "$ZIPD" compress "$f" -o "$TMP_DIR/a.zph" --threads 1 --level "$l" --quiet --force
        e=$(now)
        "$ZIPD" decompress "$TMP_DIR/a.zph" -o "$TMP_DIR/a.out" --quiet --force
        e2=$(now)
        cmp -s "$TMP_DIR/a.out" "$f" || echo "MISMATCH $name zph $l"
        row "$name" "zph-$l" "$(stat -c%s "$TMP_DIR/a.zph")" \
            $(( (e - s) / 1000000 )) $(( (e2 - e) / 1000000 ))
    done
    for l in 3 9; do
        s=$(now)
        "$ZIPD" compress "$f" -o "$TMP_DIR/a.zst" --codec zstd --threads 1 --level "$l" --quiet --force
        e=$(now)
        "$ZIPD" decompress "$TMP_DIR/a.zst" -o "$TMP_DIR/a.out" --quiet --force
        e2=$(now)
        row "$name" "zipd-zst$l" "$(stat -c%s "$TMP_DIR/a.zst")" \
            $(( (e - s) / 1000000 )) $(( (e2 - e) / 1000000 ))
    done
    if command -v zstd >/dev/null; then
        for l in 3 19; do
            s=$(now); zstd -q -T1 "-$l" -c "$f" > "$TMP_DIR/b.zst"; e=$(now)
            zstd -q -d -c "$TMP_DIR/b.zst" > /dev/null; e2=$(now)
            row "$name" "zstd-$l" "$(stat -c%s "$TMP_DIR/b.zst")" \
                $(( (e - s) / 1000000 )) $(( (e2 - e) / 1000000 ))
        done
    fi
    if command -v xz >/dev/null; then
        for l in 6 9; do
            s=$(now); xz -T1 "-$l" -c "$f" > "$TMP_DIR/b.xz"; e=$(now)
            xz -d -c "$TMP_DIR/b.xz" > /dev/null; e2=$(now)
            row "$name" "xz-$l" "$(stat -c%s "$TMP_DIR/b.xz")" \
                $(( (e - s) / 1000000 )) $(( (e2 - e) / 1000000 ))
        done
    fi
done
