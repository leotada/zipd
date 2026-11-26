/**
 * ZSTD match finder and sequence parser.
 *
 * Matches may reach back across 128 KiB block boundaries up to the frame
 * window. Two finders, chosen as zstd chooses them: a hash chain, and
 * zstd's row-based finder for the greedy and lazy strategies with windows
 * above 16 KiB. The row finder compares 1-byte tags eight at a time in a
 * 64-bit word (zstd's portable SWAR path), so it needs no SIMD.
 * Repeat offsets are probed first, then lazy matching looks ahead.
 *
 * Parameters per level and input size follow zstd's own table
 * (`lib/compress/clevels.h` and `ZSTD_adjustCParams`, v1.6.0), so they
 * never depend on the machine and the output is reproducible.
 */
module zipd.compressor.zstd_lz;

import core.bitop : bsf, bsr;

import zipd.compressor.zstd_sequences;

@safe:

private enum uint noPos = uint.max;

/// Result of a block parse.
struct ParseResult
{
    size_t nSeq;
    size_t nLit;
}

/// zstd's match-finding strategies, in upstream order (`lazy1` is
/// zstd's `lazy`, a keyword in D).
enum ZstdStrategy : ubyte
{
    fast = 1,
    dfast,
    greedy,
    lazy1,
    lazy2,
    btlazy2,
}

/// Compression parameters, named as in zstd.
struct LevelParams
{
    uint windowLog;   /// log2 of the largest match offset
    uint chainLog;    /// log2 of the chain table entries
    uint hashLog;     /// log2 of the hash table entries
    uint searchLog;   /// log2 of the chain candidates tried per position
    uint minMatch;    /// bytes hashed per position
    ZstdStrategy strategy;

    /// Positions skipped ahead while looking for a better match:
    /// 0 (greedy), 1 (lazy) or 2 (lazy2). The hash-chain matcher stands
    /// in for zstd's fast, dfast and binary-tree finders.
    uint lazyDepth() const pure nothrow @nogc
    {
        with (ZstdStrategy) final switch (strategy)
        {
            case fast: case dfast: case greedy: return 0;
            case lazy1: return 1;
            case lazy2: case btlazy2: return 2;
        }
    }

    /// True if zstd would use its row-based finder
    /// (`ZSTD_resolveRowMatchFinderMode`).
    bool useRowFinder() const pure nothrow @nogc
    {
        return strategy >= ZstdStrategy.greedy
            && strategy <= ZstdStrategy.lazy2 && windowLog > 14;
    }

    /// log2 of the entries per row: 16, 32 or 64.
    uint rowLog() const pure nothrow @nogc
    {
        return searchLog < 4 ? 4 : searchLog > 6 ? 6 : searchLog;
    }

    /// Bytes the hash covers; zstd's lazy finders hash 4 to 6 bytes.
    uint hashBytes() const pure nothrow @nogc
    {
        const hi = strategy <= ZstdStrategy.dfast ? 7 : 6;
        return minMatch < 4 ? 4 : minMatch > hi ? hi : minMatch;
    }
}

private alias P = LevelParams;
private alias St = ZstdStrategy;

/// zstd v1.6.0 `ZSTD_defaultCParameters`, levels 1 to 9. Row 0 is for
/// inputs above 256 KiB, then up to 256 KiB, 128 KiB and 16 KiB.
private static immutable LevelParams[9][4] levelTable = [
    [   // W,  C,  H, S, L
        P(19, 13, 14, 1, 7, St.fast),
        P(20, 15, 16, 1, 6, St.fast),
        P(21, 16, 17, 1, 5, St.dfast),
        P(21, 18, 18, 1, 5, St.dfast),
        P(21, 18, 19, 3, 5, St.greedy),
        P(21, 18, 19, 3, 5, St.lazy1),
        P(21, 19, 20, 4, 5, St.lazy1),
        P(21, 19, 20, 4, 5, St.lazy2),
        P(22, 20, 21, 4, 5, St.lazy2),
    ],
    [
        P(18, 13, 14, 1, 6, St.fast),
        P(18, 14, 14, 1, 5, St.dfast),
        P(18, 16, 16, 1, 4, St.dfast),
        P(18, 16, 17, 3, 5, St.greedy),
        P(18, 17, 18, 5, 5, St.greedy),
        P(18, 18, 19, 3, 5, St.lazy1),
        P(18, 18, 19, 4, 4, St.lazy1),
        P(18, 18, 19, 4, 4, St.lazy2),
        P(18, 18, 19, 5, 4, St.lazy2),
    ],
    [
        P(17, 12, 13, 1, 6, St.fast),
        P(17, 13, 15, 1, 5, St.fast),
        P(17, 15, 16, 2, 5, St.dfast),
        P(17, 17, 17, 2, 4, St.dfast),
        P(17, 16, 17, 3, 4, St.greedy),
        P(17, 16, 17, 3, 4, St.lazy1),
        P(17, 16, 17, 3, 4, St.lazy2),
        P(17, 16, 17, 4, 4, St.lazy2),
        P(17, 16, 17, 5, 4, St.lazy2),
    ],
    [
        P(14, 14, 15, 1, 5, St.fast),
        P(14, 14, 15, 1, 4, St.fast),
        P(14, 14, 15, 2, 4, St.dfast),
        P(14, 14, 14, 4, 4, St.greedy),
        P(14, 14, 14, 3, 4, St.lazy1),
        P(14, 14, 14, 4, 4, St.lazy2),
        P(14, 14, 14, 6, 4, St.lazy2),
        P(14, 14, 14, 8, 4, St.lazy2),
        P(14, 15, 14, 5, 4, St.btlazy2),
    ],
];

/// Parameters for `level` (1..9) and an input of `srcSize` bytes, as
/// `ZSTD_getCParams` followed by `ZSTD_adjustCParams` choose them.
LevelParams levelParams(uint level, ulong srcSize) pure nothrow @nogc
{
    const lv = level < 1 ? 1 : level > 9 ? 9 : level;
    const table = (srcSize <= 256 * 1024) + (srcSize <= 128 * 1024)
        + (srcSize <= 16 * 1024);
    LevelParams p = levelTable[table][lv - 1];

    // Shrink the tables to the input. Upstream clamps the window to
    // 1 KiB only after sizing the hash and chain tables.
    uint srcLog = 31;
    if (srcSize <= (1UL << 30))
        srcLog = srcSize < 64 ? 6 : cast(uint) bsr(srcSize - 1) + 1;
    if (p.windowLog > srcLog)
        p.windowLog = srcLog;
    if (p.hashLog > p.windowLog + 1)
        p.hashLog = p.windowLog + 1;
    const cycleLog = p.chainLog - (p.strategy >= ZstdStrategy.btlazy2 ? 1 : 0);
    if (cycleLog > p.windowLog)
        p.chainLog -= cycleLog - p.windowLog;
    if (p.windowLog < 10)
        p.windowLog = 10;
    return p;
}

@safe unittest
{
    // Values from zstd's table and its size adjustment.
    auto p = levelParams(3, 100 << 20);
    assert(p.windowLog == 21 && p.chainLog == 16 && p.hashLog == 17);
    p = levelParams(9, 100 << 20);
    assert(p.windowLog == 22 && p.chainLog == 20 && p.lazyDepth == 2);
    p = levelParams(6, 1 << 20);
    assert(p.windowLog == 20 && p.chainLog == 18 && p.hashLog == 19);
    // btlazy2 sizes its chain table with one bit less (ZSTD_cycleLog).
    p = levelParams(9, 10_000);
    assert(p.windowLog == 14 && p.chainLog == 15 && p.hashLog == 14);
    p = levelParams(1, 0);
    assert(p.windowLog == 10 && p.hashLog == 7 && p.chainLog == 6);
    assert(levelParams(1, 1 << 20).hashBytes == 7);
    assert(levelParams(6, 1 << 20).hashBytes == 5);
    assert(levelParams(6, 1 << 20).useRowFinder);
    assert(!levelParams(3, 1 << 20).useRowFinder);
    assert(!levelParams(6, 10_000).useRowFinder);
    assert(levelParams(9, 1 << 20).rowLog == 4);
}

private struct Candidate
{
    uint length;
    uint offset;
    int  score;
}

/// Hash-chain matcher bound to one input slice.
struct ZstdMatcher
{
    private const(ubyte)[] data;
    private uint[] head;
    private uint[] chain;
    private uint windowSize;
    private uint chainSize;
    private uint chainMask;
    private uint hashLog;
    private uint hashBytes;
    private ulong hashPrime;
    private uint depth;
    private uint lazyDepth;

    // Row finder: `head` holds the rows of positions and `tags` one tag
    // byte per position; byte 0 of each tag row is the row's head.
    private bool useRow;
    private ubyte[] tags;
    private uint rowLog;
    private uint rowMask;
    private uint rowHashBits;
    private uint rowAttempts;
    /// First position not yet inserted into the rows.
    private size_t nextToUpdate;

    /// Bind to `input` with parameters `p` (see `levelParams`).
    void init(return scope const(ubyte)[] input, LevelParams p) @safe scope
    {
        uint[] h, c;
        ubyte[] t;
        initWithBuffers(input, p, h, c, t);
    }

    /// Initialize matcher reusing caller-owned buffers.
    void initWithBuffers(return scope const(ubyte)[] input, LevelParams p,
        return scope ref uint[] headBuf,
        return scope ref uint[] chainBuf,
        return scope ref ubyte[] tagBuf) @safe scope
    {
        static immutable ulong[8] primes = [0, 0, 0, 0, 2654435761UL,
            889523592379UL, 227718039650203UL, 58295818150454627UL];
        data = input;
        windowSize = 1u << p.windowLog;
        chainSize = 1u << p.chainLog;
        chainMask = chainSize - 1;
        hashLog = p.hashLog;
        hashBytes = p.hashBytes;
        hashPrime = primes[hashBytes];
        if (headBuf.length < (1u << hashLog))
            headBuf = new uint[1u << hashLog];
        head = headBuf[0 .. (1u << hashLog)];
        head[] = noPos;
        depth = 1u << p.searchLog;
        lazyDepth = p.lazyDepth;
        useRow = p.useRowFinder;
        nextToUpdate = 0;
        if (useRow)
        {
            // Rows replace the chain (ms->rowHashLog = hashLog - rowLog).
            rowLog = p.rowLog;
            rowMask = (1u << rowLog) - 1;
            rowHashBits = hashLog - rowLog + 8;
            const cap = p.searchLog < rowLog ? p.searchLog : rowLog;
            rowAttempts = 1u << cap;
            if (tagBuf.length < (1u << hashLog))
                tagBuf = new ubyte[1u << hashLog];
            tags = tagBuf[0 .. (1u << hashLog)];
            tags[] = 0;
            return;
        }
        if (chainBuf.length < chainSize)
            chainBuf = new uint[chainSize];
        chain = chainBuf[0 .. chainSize];
    }

    private uint hashAt(size_t pos) const pure nothrow @nogc scope
    {
        return hashWith(pos, hashLog);
    }

    /// zstd's `ZSTD_hashPtr` over `hashBytes` bytes at `pos`, `bits` wide.
    private uint hashWith(size_t pos, uint bits) const pure nothrow @nogc scope
    {
        if (hashBytes == 4)
        {
            const v = cast(uint) data[pos] | (cast(uint) data[pos + 1] << 8)
                | (cast(uint) data[pos + 2] << 16)
                | (cast(uint) data[pos + 3] << 24);
            return (v * 2654435761u) >> (32 - bits);
        }
        ulong v = 0;
        if (pos + 8 <= data.length)
        {
            const ubyte[8] b = data[pos .. pos + 8];
            v = b[0] | (cast(ulong) b[1] << 8) | (cast(ulong) b[2] << 16)
                | (cast(ulong) b[3] << 24) | (cast(ulong) b[4] << 32)
                | (cast(ulong) b[5] << 40) | (cast(ulong) b[6] << 48)
                | (cast(ulong) b[7] << 56);
        }
        else
        {
            foreach (i; 0 .. hashBytes)
                v |= cast(ulong) data[pos + i] << (8 * i);
        }
        return cast(uint)(((v << (64 - 8 * hashBytes)) * hashPrime)
            >> (64 - bits));
    }

    // ---------------------------------------------------------------- //
    // Row finder (zstd_lazy.c, "Row-based matchfinder")

    /// Insert `pos` into its row (`ZSTD_row_update_internalImpl`).
    private void rowInsert(size_t pos) pure nothrow @nogc scope
    {
        if (pos + hashBytes > data.length)
            return;
        const hv = hashWith(pos, rowHashBits);
        rowPut((hv >> 8) << rowLog, cast(ubyte) hv, pos);
    }

    /// Store `pos` with `tag` in the row at `rowStart`, overwriting its
    /// oldest entry (`ZSTD_row_nextIndex`; slot 0 holds the head).
    private void rowPut(size_t rowStart, ubyte tag, size_t pos)
        pure nothrow @nogc scope
    {
        uint next = (tags[rowStart] - 1u) & rowMask;
        if (next == 0)
            next = rowMask;
        tags[rowStart] = cast(ubyte) next;
        tags[rowStart + next] = tag;
        head[rowStart + next] = cast(uint) pos;
    }

    /// Insert the positions up to `target` (`ZSTD_row_update_internal`).
    /// After a long gap only its first 96 and last 32 positions go in.
    private void rowUpdate(size_t target) pure nothrow @nogc scope
    {
        size_t idx = nextToUpdate;
        if (target > idx + 384)
        {
            foreach (p; idx .. idx + 96)
                rowInsert(p);
            idx = target - 32;
        }
        foreach (p; idx .. target)
            rowInsert(p);
        if (target > nextToUpdate)
            nextToUpdate = target;
    }

    /// Bit k set if entry `(head + k) & rowMask` of the row has `tag`
    /// (`ZSTD_row_getMatchMask`, SWAR path).
    private ulong rowMatches(size_t rowStart, ubyte tag, uint rowHead)
        const pure nothrow @nogc scope
    {
        enum ulong x01 = 0x0101_0101_0101_0101UL;
        enum ulong x80 = x01 << 7;
        enum ulong extractMagic = (ulong.max / 0x7F) >> 8;
        const ulong splat = tag * x01;
        const entries = 1u << rowLog;
        ulong matches = 0;
        for (int i = cast(int) entries - 8; i >= 0; i -= 8)
        {
            const ubyte[8] b = tags[rowStart + i .. rowStart + i + 8];
            ulong chunk = b[0] | (cast(ulong) b[1] << 8)
                | (cast(ulong) b[2] << 16) | (cast(ulong) b[3] << 24)
                | (cast(ulong) b[4] << 32) | (cast(ulong) b[5] << 40)
                | (cast(ulong) b[6] << 48) | (cast(ulong) b[7] << 56);
            chunk ^= splat;
            chunk = (((chunk | x80) - x01) | chunk) & x80;
            matches <<= 8;
            matches |= (chunk * extractMagic) >> 56;
        }
        matches = ~matches;
        if (entries < 64)
            matches &= (1UL << entries) - 1;
        if (rowHead == 0)
            return matches;
        const rotated = (matches >> rowHead) | (matches << (entries - rowHead));
        return entries < 64 ? rotated & ((1UL << entries) - 1) : rotated;
    }

    /// Add `pos` to the hash chains (no-op near the end of input).
    void insert(size_t pos) pure nothrow @nogc scope
    {
        if (pos + hashBytes > data.length)
            return;
        const h = hashAt(pos);
        if (head[h] == pos)
            return;
        chain[pos & chainMask] = head[h];
        head[h] = cast(uint) pos;
    }

    private uint commonLen(size_t a, size_t b, size_t maxLen)
        const pure nothrow @nogc scope
    {
        uint k = 0;
        while (k + 16 <= maxLen)
        {
            if (data[a + k]      != data[b + k])      return k;
            if (data[a + k + 1]  != data[b + k + 1])  return k + 1;
            if (data[a + k + 2]  != data[b + k + 2])  return k + 2;
            if (data[a + k + 3]  != data[b + k + 3])  return k + 3;
            if (data[a + k + 4]  != data[b + k + 4])  return k + 4;
            if (data[a + k + 5]  != data[b + k + 5])  return k + 5;
            if (data[a + k + 6]  != data[b + k + 6])  return k + 6;
            if (data[a + k + 7]  != data[b + k + 7])  return k + 7;
            if (data[a + k + 8]  != data[b + k + 8])  return k + 8;
            if (data[a + k + 9]  != data[b + k + 9])  return k + 9;
            if (data[a + k + 10] != data[b + k + 10]) return k + 10;
            if (data[a + k + 11] != data[b + k + 11]) return k + 11;
            if (data[a + k + 12] != data[b + k + 12]) return k + 12;
            if (data[a + k + 13] != data[b + k + 13]) return k + 13;
            if (data[a + k + 14] != data[b + k + 14]) return k + 14;
            if (data[a + k + 15] != data[b + k + 15]) return k + 15;
            k += 16;
        }
        while (k + 4 <= maxLen)
        {
            if (data[a + k]     != data[b + k])     return k;
            if (data[a + k + 1] != data[b + k + 1]) return k + 1;
            if (data[a + k + 2] != data[b + k + 2]) return k + 2;
            if (data[a + k + 3] != data[b + k + 3]) return k + 3;
            k += 4;
        }
        while (k < maxLen && data[a + k] == data[b + k])
            k++;
        return k;
    }

    private static int score(uint len, uint offset, bool rep)
        pure nothrow @nogc
    {
        const cost = rep ? 3 : cast(int) bsr(offset) + 6;
        return cast(int) len * 8 - cost;
    }

    private Candidate findBest(size_t pos, size_t end, uint litLen,
        scope const ref uint[3] rep) pure nothrow @nogc scope
    {
        Candidate best;
        best.score = int.min;
        const maxLen = end - pos;
        if (maxLen < 3)
            return best;

        const ubyte p0 = data[pos];
        const ubyte p1 = data[pos + 1];
        const ubyte p2 = data[pos + 2];

        foreach (r; rep)
        {
            if (r == 0 || r > pos || r > windowSize)
                continue;
            const size_t matchPos = pos - r;
            if (data[matchPos] != p0 ||
                data[matchPos + 1] != p1 ||
                data[matchPos + 2] != p2)
                continue;
            const len = 3 + commonLen(matchPos + 3, pos + 3, maxLen - 3);
            const sc = score(len, r, isRepeatOffset(litLen, r, rep));
            if (sc > best.score)
            {
                best = Candidate(len, r, sc);
                if (len >= 128 || len >= maxLen)
                    break;
            }
        }

        if (useRow)
        {
            if (maxLen >= 4 && pos + hashBytes <= data.length)
                rowSearch(pos, maxLen, litLen, rep, best);
        }
        else if (maxLen >= 4 && pos + hashBytes <= data.length)
        {
            const h = hashAt(pos);
            uint cand = head[h];
            chain[pos & chainMask] = cand;
            head[h] = cast(uint) pos;

            if (best.length < 128 && best.length < maxLen)
            {
                const ubyte p3 = data[pos + 3];
                ubyte pBest = best.length >= 4 ? data[pos + best.length] : 0;
                const limit = pos > windowSize ? pos - windowSize : 0;
                // Older chain slots have been reused by newer positions.
                const chainLimit = pos > chainSize ? pos - chainSize : 0;
                uint walks = 0;
                while (cand != noPos && cand < pos && cand >= limit && walks < depth)
                {
                    if (best.length >= 4 && data[cand + best.length] != pBest)
                    {
                        if (cand <= chainLimit)
                            break;
                        const next = chain[cand & chainMask];
                        if (next >= cand) break;
                        cand = next;
                        walks++;
                        continue;
                    }

                    if (data[cand] != p0 ||
                        data[cand + 1] != p1 ||
                        data[cand + 2] != p2 ||
                        data[cand + 3] != p3)
                    {
                        if (cand <= chainLimit)
                            break;
                        const next = chain[cand & chainMask];
                        if (next >= cand) break;
                        cand = next;
                        walks++;
                        continue;
                    }

                    const len = 4 + commonLen(cand + 4, pos + 4, maxLen - 4);
                    const off = cast(uint)(pos - cand);
                    if (!(len == 4 && off >= (1u << 16)))
                    {
                        const sc = score(len, off, isRepeatOffset(litLen, off, rep));
                        if (sc > best.score)
                        {
                            best = Candidate(len, off, sc);
                            if (len >= 128 || len >= maxLen)
                                break;
                            pBest = data[pos + best.length];
                        }
                    }

                    if (cand <= chainLimit)
                        break;
                    const next = chain[cand & chainMask];
                    if (next >= cand)
                        break;
                    cand = next;
                    walks++;
                }
            }
        }
        else
        {
            insert(pos);
        }

        if (best.score == int.min)
            best.length = 0;
        return best;
    }

    /// Look for matches at `pos` in its row, newest first, then insert
    /// `pos` (`ZSTD_RowFindBestMatch`).
    private void rowSearch(size_t pos, size_t maxLen, uint litLen,
        scope const ref uint[3] rep, ref Candidate best)
        pure nothrow @nogc scope
    {
        if (pos < nextToUpdate)
            return; // already inserted; searched before
        rowUpdate(pos);
        const hv = hashWith(pos, rowHashBits);
        const rowStart = (hv >> 8) << rowLog;
        const tag = cast(ubyte) hv;
        const rowHead = tags[rowStart] & rowMask;

        if (best.length < 128 && best.length < maxLen)
        {
            const limit = pos > windowSize ? pos - windowSize : 0;
            const ubyte p0 = data[pos], p1 = data[pos + 1],
                p2 = data[pos + 2], p3 = data[pos + 3];
            ulong m = rowMatches(rowStart, tag, rowHead);
            uint attempts = rowAttempts;
            for (; m != 0 && attempts != 0; m &= m - 1)
            {
                const slot = (rowHead + bsf(m)) & rowMask;
                if (slot == 0)
                    continue;
                const cand = head[rowStart + slot];
                // Older entries follow; unused ones hold noPos.
                if (cand >= pos || cand < limit)
                    break;
                attempts--;
                if (best.length >= 4 && data[cand + best.length] != data[pos + best.length])
                    continue;
                if (data[cand] != p0 || data[cand + 1] != p1
                    || data[cand + 2] != p2 || data[cand + 3] != p3)
                    continue;
                const len = 4 + commonLen(cand + 4, pos + 4, maxLen - 4);
                const off = cast(uint)(pos - cand);
                if (len == 4 && off >= (1u << 16))
                    continue;
                const sc = score(len, off, isRepeatOffset(litLen, off, rep));
                if (sc > best.score)
                {
                    best = Candidate(len, off, sc);
                    if (len >= 128 || len >= maxLen)
                        break;
                }
            }
        }
        rowPut(rowStart, tag, pos);
        nextToUpdate = pos + 1;
    }

    /// Parse `[start, end)` into sequences and a literal buffer. `rep`
    /// is updated as the decoder will update it. `seqs` must hold at
    /// least `(end - start) / 3 + 1` entries and `lits` at least
    /// `end - start` bytes.
    ParseResult parseBlock(size_t start, size_t end, ref uint[3] rep,
        scope ZstdSeq[] seqs, scope ubyte[] lits) pure nothrow @nogc scope
    {
        ParseResult r;
        size_t pos = start;
        size_t anchor = start;
        uint misses = 0;

        while (pos + 3 <= end)
        {
            uint litLen = cast(uint)(pos - anchor);
            auto c = findBest(pos, end, litLen, rep);
            if (c.length == 0)
            {
                misses++;
                pos += 1 + (misses >> 5);
                continue;
            }
            misses = 0;
            // Look up to `lazyDepth` positions ahead for a better match,
            // starting over from each one that wins (as zstd's lazy2).
            uint ahead = 0;
            while (ahead < lazyDepth && c.length < 32 && pos + ahead + 5 <= end)
            {
                ahead++;
                auto c2 = findBest(pos + ahead, end, litLen + ahead, rep);
                if (c2.length != 0 && c2.score > c.score + 4 * cast(int) ahead)
                {
                    pos += ahead;
                    litLen += ahead;
                    c = c2;
                    ahead = 0;
                }
            }
            const nl = pos - anchor;
            lits[r.nLit .. r.nLit + nl] = data[anchor .. pos];
            r.nLit += nl;
            const ov = encodeOffset(litLen, c.offset, rep);
            seqs[r.nSeq++] = ZstdSeq(litLen, c.length, ov);

            const matchEnd = pos + c.length;
            if (useRow)
            {
                // The next search inserts the skipped positions.
            }
            else if (c.length <= 32)
            {
                foreach (p; pos + 1 .. matchEnd)
                    insert(p);
            }
            else
            {
                const pLimit = pos + 4 < matchEnd ? pos + 4 : matchEnd;
                foreach (p; pos + 1 .. pLimit)
                    insert(p);
                for (size_t p = pos + 4; p + 2 < matchEnd; p += 8)
                    insert(p);
                if (matchEnd > 2)
                    insert(matchEnd - 2);
                if (matchEnd > 1)
                    insert(matchEnd - 1);
            }
            pos = matchEnd;
            anchor = pos;
        }
        const tail = end - anchor;
        lits[r.nLit .. r.nLit + tail] = data[anchor .. end];
        r.nLit += tail;
        return r;
    }
}

@safe unittest
{
    // Replaying the parsed sequences over the literals reproduces the
    // input, and the offsets obey the window.
    import zipd.compressor.zstd_sequences : resolveOffset, initialRep;

    auto buf = new ubyte[20_000];
    foreach (i, ref b; buf)
        b = cast(ubyte)((i % 251 < 40 ? i % 251 : (i * 31) % 17) + 'a');

    foreach (level; [1u, 4, 5, 6, 9])
    {
        ZstdMatcher m;
        m.init(buf, levelParams(level, buf.length));
        auto seqs = new ZstdSeq[buf.length / 3 + 1];
        auto lits = new ubyte[buf.length];
        uint[3] rep = initialRep;
        auto pr = m.parseBlock(0, buf.length, rep, seqs, lits);
        assert(pr.nSeq > 0);

        uint[3] drep = initialRep;
        auto rebuilt = new ubyte[buf.length];
        size_t o = 0, lp = 0;
        foreach (s; seqs[0 .. pr.nSeq])
        {
            rebuilt[o .. o + s.litLength] = lits[lp .. lp + s.litLength];
            o += s.litLength;
            lp += s.litLength;
            uint off;
            assert(resolveOffset(s.offsetValue, s.litLength, drep, off));
            assert(off >= 1 && off <= o && off <= 32768);
            foreach (k; 0 .. s.matchLength)
            {
                rebuilt[o] = rebuilt[o - off];
                o++;
            }
        }
        const rest = pr.nLit - lp;
        rebuilt[o .. o + rest] = lits[lp .. lp + rest];
        o += rest;
        assert(o == buf.length);
        assert(rebuilt == buf);
        assert(rep == drep);
    }
}
