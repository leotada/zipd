/**
 * Deterministic 2-stage parallel compact Radix Match Finder (RMF) for ZPH v2
 * (`ZPH_V2_SPEC.md` §§9.1, 10.3).
 *
 * Produces a compact `uint[data.length]` link table (4 bytes per position):
 *   - `v2RmfNoLink` (`0xFFFF_FFFF`): no previous 4+ byte match link.
 *   - Otherwise: `(clampedLen << 28) | (prevPos & 0x0FFF_FFFFu)`, where
 *     `clampedLen` is in `4 .. 14` (never `15`).
 *
 * Determinism invariant:
 *   The output `table[0 .. data.length]` is 100% bit-identical regardless of
 *   the thread count (`1 .. 128`). Stage 1 partitions into stripes only for
 *   counting/scattering into per-bucket ascending position ranges; Stage 2
 *   refines disjoint 16-bit buckets independently.
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_v2_rmf;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.algorithm.sorting : sort;

import zipd.compressor.unsafe : condNotifyAll, condWait, joinThread, mutexLock,
    mutexUnlock, newCondition, newMutex, spawnThread;
import zipd.compressor.zph_match : zphCommonLen;
import zipd.compressor.zph_table : load32LE;
import zipd.compressor.zph_v2_opt : V2BlockSpan, V2Match, v2OptNoPos;

@safe:

/// Sentinel indicating no RMF match link at a position.
enum uint v2RmfNoLink = 0xFFFF_FFFFu;

/// 28-bit position mask (supports frames up to 256 MiB).
enum uint v2RmfPosMask = 0x0FFF_FFFFu;

/// Shift for 4-bit clamped match length (`4 .. 14`, never `15`).
enum uint v2RmfLenShift = 28;

/// Pack `(len, prevPos)` into a compact 32-bit RMF link entry.
pragma(inline, true)
uint packRmfEntry(uint len, uint prevPos) pure nothrow @nogc
{
    immutable uint clamped = len > 14 ? 14u : (len < 4 ? 4u : len);
    return (clamped << v2RmfLenShift) | (prevPos & v2RmfPosMask);
}

private struct RmfTask
{
    size_t off;
    size_t len;
    uint depth;
}

private struct RmfSpanRange
{
    size_t start;
    size_t end;
}

private final class RmfStage1Pool
{
    Mutex mtx;
    Condition cv;
    const(ubyte)[] data;
    const(RmfSpanRange)[] ranges;
    uint[] table;
    size_t numStripes;
    uint[65_536][] stripeCounts;
    uint[][] stripeOff;
    uint[] sortedPos;
    size_t nextStripe;
    bool phase2;
    bool shutdown;

    this(const(ubyte)[] data_, const(RmfSpanRange)[] ranges_, uint[] table_,
        size_t numStripes_) @safe
    {
        mtx = newMutex();
        cv = newCondition(mtx);
        data = data_;
        ranges = ranges_;
        table = table_;
        numStripes = numStripes_;
        stripeCounts = new uint[65_536][numStripes_];
        stripeOff = new uint[][numStripes_];
        foreach (s; 0 .. numStripes_)
            stripeOff[s] = new uint[65_536];
    }
}

private void runStage1CountStripe(
    scope const(ubyte)[] data,
    scope const(RmfSpanRange)[] ranges,
    size_t sStart,
    size_t sEnd,
    scope uint[] table,
    scope uint[] counts) pure nothrow @nogc
{
    counts[0 .. 65_536] = 0;
    foreach (rg; ranges)
    {
        if (rg.end <= sStart)
            continue;
        if (rg.start >= sEnd)
            break;
        immutable size_t lo = rg.start > sStart ? rg.start : sStart;
        immutable size_t hi = rg.end < sEnd ? rg.end : sEnd;
        foreach (p; lo .. hi)
        {
            immutable uint v = load32LE(data, p);
            if (p >= 1 && v == load32LE(data, p - 1))
            {
                table[p] = packRmfEntry(14, cast(uint)(p - 1));
                continue;
            }
            if (p >= 2 && v == load32LE(data, p - 2))
            {
                table[p] = packRmfEntry(14, cast(uint)(p - 2));
                continue;
            }
            immutable uint b = data[p] | (cast(uint) data[p + 1] << 8);
            ++counts[b];
        }
    }
}

private void runStage1ScatterStripe(
    scope const(ubyte)[] data,
    scope const(RmfSpanRange)[] ranges,
    size_t sStart,
    size_t sEnd,
    scope const(uint)[] table,
    scope uint[] cursors,
    scope uint[] sortedPos) pure nothrow @nogc
{
    foreach (rg; ranges)
    {
        if (rg.end <= sStart)
            continue;
        if (rg.start >= sEnd)
            break;
        immutable size_t lo = rg.start > sStart ? rg.start : sStart;
        immutable size_t hi = rg.end < sEnd ? rg.end : sEnd;
        foreach (p; lo .. hi)
        {
            if (table[p] != v2RmfNoLink)
                continue;
            immutable uint b = data[p] | (cast(uint) data[p + 1] << 8);
            sortedPos[cursors[b]++] = cast(uint) p;
        }
    }
}

private void stage1Worker(RmfStage1Pool pool, size_t stripeIdx) @safe nothrow
{
    immutable size_t n = pool.data.length;
    immutable size_t sStart = (n * stripeIdx) / pool.numStripes;
    immutable size_t sEnd = (n * (stripeIdx + 1)) / pool.numStripes;

    runStage1CountStripe(pool.data, pool.ranges, sStart, sEnd, pool.table,
        pool.stripeCounts[stripeIdx][]);

    mutexLock(pool.mtx);
    ++pool.nextStripe;
    condNotifyAll(pool.cv);
    while (!pool.phase2 && !pool.shutdown)
        condWait(pool.cv);
    mutexUnlock(pool.mtx);

    if (pool.shutdown)
        return;

    runStage1ScatterStripe(pool.data, pool.ranges, sStart, sEnd, pool.table,
        pool.stripeOff[stripeIdx], pool.sortedPos);
}

private pragma(inline, true) void updateRmfLink(
    scope uint[] table,
    uint pos,
    uint len,
    uint prevPos) pure nothrow @nogc
{
    immutable uint cand = packRmfEntry(len, prevPos);
    immutable uint old = table[pos];
    if (old == v2RmfNoLink || cand > old)
        table[pos] = cand;
}

private void refineRmfBucket(
    scope const(ubyte)[] data,
    size_t bucketOff,
    size_t bucketCnt,
    size_t window,
    uint maxRadixDepth,
    uint niceLen,
    scope uint[] sortedPos,
    scope uint[] table,
    ref uint[] tmpBuf,
    ref RmfTask[] stack) pure nothrow
{
    if (bucketCnt < 2)
        return;

    size_t sp = 0;
    void pushTask(size_t off, size_t len, uint depth)
    {
        if (sp >= stack.length)
            stack.length = stack.length == 0 ? 64 : stack.length * 2;
        stack[sp++] = RmfTask(off, len, depth);
    }

    pushTask(bucketOff, bucketCnt, 2);

    while (sp > 0)
    {
        immutable RmfTask t = stack[--sp];
        immutable size_t off = t.off;
        immutable size_t len = t.len;
        immutable uint d = t.depth;
        scope uint[] g = sortedPos[off .. off + len];

        if (d >= 14)
        {
            foreach (i; 1 .. len)
            {
                immutable uint p = g[i];
                immutable uint prev = g[i - 1];
                if (p - prev <= window)
                    updateRmfLink(table, p, 14, prev);
            }
            continue;
        }

        if (len == 2)
        {
            immutable uint p = g[1];
            immutable uint prev = g[0];
            if (p - prev <= window)
            {
                immutable size_t rem = data.length - p;
                immutable size_t leafCap = niceLen < 20 ? niceLen : 20;
                immutable size_t maxL = leafCap < rem ? leafCap : rem;
                if (maxL >= 4 && (d >= 4 || load32LE(data, prev) == load32LE(data, p)))
                {
                    immutable size_t base = d >= 4 ? d : 4;
                    immutable uint l = cast(uint)(base + zphCommonLen(
                        data, prev + base, p + base, maxL - base));
                    if (l >= 4)
                        updateRmfLink(table, p, l, prev);
                }
            }
            continue;
        }

        if (len <= 32 || d >= maxRadixDepth)
        {
            immutable size_t base = d >= 4 ? d : 4;
            immutable size_t leafCap = niceLen < 20 ? niceLen : 20;
            if (d < 4 && len <= 32)
            {
                uint[32] tags = void;
                foreach (k; 0 .. len)
                    tags[k] = load32LE(data, g[k]);
                foreach (i; 1 .. len)
                {
                    immutable uint p = g[i];
                    immutable uint tagP = tags[i];
                    immutable size_t rem = data.length - p;
                    immutable size_t maxL = leafCap < rem ? leafCap : rem;
                    if (maxL < 4)
                        continue;
                    uint bestLen = 0;
                    uint bestPrev = 0;
                    immutable size_t jMin = i > 12 ? i - 12 : 0;
                    for (size_t j = i; j-- > jMin;)
                    {
                        if (tags[j] != tagP)
                            continue;
                        immutable uint prev = g[j];
                        if (p - prev > window)
                            break;
                        if (bestLen >= 4 && bestLen < maxL
                            && data[prev + bestLen] != data[p + bestLen])
                            continue;
                        immutable uint l = cast(uint)(4 + zphCommonLen(
                            data, prev + 4, p + 4, maxL - 4));
                        if (l > bestLen)
                        {
                            bestLen = l;
                            bestPrev = prev;
                            if (l >= maxL)
                                break;
                        }
                    }
                    if (bestLen >= 4)
                        updateRmfLink(table, p, bestLen, bestPrev);
                }
                continue;
            }

            immutable size_t leafScan = len <= 6 ? len : 6;
            foreach (i; 1 .. len)
            {
                immutable uint p = g[i];
                immutable size_t rem = data.length - p;
                immutable size_t maxL = leafCap < rem ? leafCap : rem;
                if (maxL < 4)
                    continue;
                uint bestLen = 0;
                uint bestPrev = 0;
                immutable size_t jMin = i > leafScan ? i - leafScan : 0;
                for (size_t j = i; j-- > jMin;)
                {
                    immutable uint prev = g[j];
                    if (p - prev > window)
                        break;
                    if (d < 4 && load32LE(data, prev) != load32LE(data, p))
                        continue;
                    if (bestLen >= 4 && bestLen < maxL
                        && data[prev + bestLen] != data[p + bestLen])
                        continue;
                    immutable uint l = cast(uint)(base + zphCommonLen(
                        data, prev + base, p + base, maxL - base));
                    if (l > bestLen)
                    {
                        bestLen = l;
                        bestPrev = prev;
                        if (l >= maxL)
                            break;
                    }
                }
                if (bestLen >= 4)
                    updateRmfLink(table, p, bestLen, bestPrev);
            }
            continue;
        }

        uint[256] c = 0;
        foreach (i; 0 .. len)
        {
            immutable uint p = g[i];
            if (cast(size_t) p + d < data.length)
                ++c[data[cast(size_t) p + d]];
        }

        // The whole group shares the next byte: the child is this same group,
        // and it overwrites every link this depth would have written.
        if (cast(size_t) g[0] + d < data.length && c[data[cast(size_t) g[0] + d]] == len)
        {
            pushTask(off, len, d + 1);
            continue;
        }

        if (tmpBuf.length < len)
            tmpBuf = new uint[len];

        uint[256] pOff = void;
        uint[256] curOff = void;
        uint acc = 0;
        foreach (bv; 0 .. 256)
        {
            pOff[bv] = acc;
            curOff[bv] = acc;
            acc += c[bv];
        }

        // A child writes a strictly longer link for every position whose
        // predecessor inside that child is within the window. Only the other
        // positions need this depth's link (dropped at end of data, first or
        // only member of a child, or child predecessor out of window).
        immutable bool linkHere = d >= 4;
        foreach (i; 0 .. len)
        {
            immutable uint p = g[i];
            bool covered = false;
            if (cast(size_t) p + d < data.length)
            {
                immutable ubyte bv = data[cast(size_t) p + d];
                immutable uint at = curOff[bv]++;
                covered = at > pOff[bv] && p - tmpBuf[at - 1] <= window;
                tmpBuf[at] = p;
            }
            if (linkHere && !covered && i > 0 && p - g[i - 1] <= window)
                updateRmfLink(table, p, d, g[i - 1]);
        }
        g[0 .. acc] = tmpBuf[0 .. acc];

        // Push in reverse order so smaller byte buckets are processed first (not required, just tidy).
        for (size_t bv = 256; bv-- > 0;)
        {
            if (c[bv] >= 2)
                pushTask(off + pOff[bv], c[bv], d + 1);
        }
    }
}

private final class RmfStage2Pool
{
    Mutex mtx;
    const(ubyte)[] data;
    uint[] sortedPos;
    uint[] table;
    uint[65_536] bucketOff;
    uint[65_536] bucketCnt;
    uint[] heavyBuckets;
    size_t nextHeavy;
    size_t window;
    uint maxRadixDepth;
    uint niceLen;
    uint nextBucket;

    this(const(ubyte)[] data_, uint[] sortedPos_, uint[] table_,
        size_t window_, uint maxRadixDepth_, uint niceLen_) @safe
    {
        mtx = newMutex();
        data = data_;
        sortedPos = sortedPos_;
        table = table_;
        window = window_;
        maxRadixDepth = maxRadixDepth_;
        niceLen = niceLen_;
    }
}

private void stage2Worker(RmfStage2Pool pool) @safe nothrow
{
    uint[] tmpBuf;
    RmfTask[] stack;
    while (true)
    {
        size_t hIdx = size_t.max;
        uint bStart = 0;
        mutexLock(pool.mtx);
        if (pool.nextHeavy < pool.heavyBuckets.length)
        {
            hIdx = pool.nextHeavy++;
        }
        else
        {
            bStart = pool.nextBucket;
            if (bStart < 65_536)
                pool.nextBucket = bStart + 64u > 65_536u ? 65_536u : bStart + 64u;
        }
        mutexUnlock(pool.mtx);

        if (hIdx != size_t.max)
        {
            immutable uint b = pool.heavyBuckets[hIdx];
            refineRmfBucket(pool.data, pool.bucketOff[b], pool.bucketCnt[b],
                pool.window, pool.maxRadixDepth, pool.niceLen, pool.sortedPos,
                pool.table, tmpBuf, stack);
            continue;
        }

        if (bStart >= 65_536)
            break;

        immutable uint bEnd = bStart + 64u > 65_536u ? 65_536u : bStart + 64u;
        foreach (b; bStart .. bEnd)
        {
            immutable uint cnt = pool.bucketCnt[b];
            if (cnt >= 2 && cnt < 1024)
                refineRmfBucket(pool.data, pool.bucketOff[b], cnt, pool.window,
                    pool.maxRadixDepth, pool.niceLen, pool.sortedPos, pool.table,
                    tmpBuf, stack);
        }
    }
}

/**
 * Builds the deterministic compact RMF table `table[0 .. data.length]` over
 * `activeSpans` using up to `threads` workers.
 */
void buildV2Rmf(
    const(ubyte)[] data,
    scope const(V2BlockSpan)[] activeSpans,
    uint[] table,
    size_t window,
    uint maxRadixDepth,
    uint niceLen,
    size_t threads = 1) @safe
{
    if (table.length < data.length)
        return;
    table[0 .. data.length] = v2RmfNoLink;
    if (data.length < 4 || activeSpans.length == 0)
        return;

    immutable size_t limit4 = data.length - 3;
    RmfSpanRange[] ranges;
    ranges.reserve(activeSpans.length);
    foreach (sp; activeSpans)
    {
        if (sp.start >= limit4 || sp.end <= sp.start)
            continue;
        immutable size_t hi = sp.end < limit4 ? sp.end : limit4;
        if (hi > sp.start)
            ranges ~= RmfSpanRange(sp.start, hi);
    }
    if (ranges.length == 0)
        return;

    immutable size_t n = data.length;
    size_t numStripes = (threads > 1 && n >= 256 * 1024) ? threads : 1;
    if (numStripes > 16)
        numStripes = 16;

    auto pool1 = new RmfStage1Pool(data, ranges, table, numStripes);

    if (numStripes == 1)
    {
        runStage1CountStripe(data, ranges, 0, n, table, pool1.stripeCounts[0][]);
    }
    else
    {
        static final class Stage1Job
        {
            RmfStage1Pool pool;
            size_t idx;

            this(RmfStage1Pool p, size_t sIdx) @safe
            {
                pool = p;
                idx = sIdx;
            }

            void run() @safe nothrow
            {
                stage1Worker(pool, idx);
            }
        }

        auto ths = new Thread[numStripes - 1];
        foreach (s; 1 .. numStripes)
        {
            auto job = new Stage1Job(pool1, s);
            ths[s - 1] = spawnThread(&job.run);
        }
        runStage1CountStripe(data, ranges, 0, n / numStripes, table,
            pool1.stripeCounts[0][]);

        mutexLock(pool1.mtx);
        while (pool1.nextStripe < numStripes - 1)
            condWait(pool1.cv);
        mutexUnlock(pool1.mtx);

        // Compute prefix sums before waking Stage 1 scatter workers.
        auto pool2 = new RmfStage2Pool(data, null, table, window, maxRadixDepth,
            niceLen);
        uint totalActive = 0;
        foreach (b; 0 .. 65_536)
        {
            pool2.bucketOff[b] = totalActive;
            uint bSum = 0;
            foreach (s; 0 .. numStripes)
            {
                pool1.stripeOff[s][b] = totalActive + bSum;
                bSum += pool1.stripeCounts[s][b];
            }
            pool2.bucketCnt[b] = bSum;
            if (bSum >= 1024)
                pool2.heavyBuckets ~= cast(uint) b;
            totalActive += bSum;
        }

        if (totalActive == 0)
        {
            mutexLock(pool1.mtx);
            pool1.shutdown = true;
            condNotifyAll(pool1.cv);
            mutexUnlock(pool1.mtx);
            foreach (t; ths)
                joinThread(t);
            return;
        }

        // Largest buckets first, so a big one never starts last.
        sort!((a, b) => pool2.bucketCnt[a] > pool2.bucketCnt[b])(pool2.heavyBuckets);

        pool1.sortedPos = new uint[totalActive];
        pool2.sortedPos = pool1.sortedPos;

        mutexLock(pool1.mtx);
        pool1.phase2 = true;
        condNotifyAll(pool1.cv);
        mutexUnlock(pool1.mtx);

        runStage1ScatterStripe(data, ranges, 0, n / numStripes, table,
            pool1.stripeOff[0], pool1.sortedPos);
        foreach (t; ths)
            joinThread(t);

        if (totalActive < 65_536)
        {
            uint[] tmpBuf;
            RmfTask[] stack;
            foreach (b; 0 .. 65_536)
            {
                if (pool2.bucketCnt[b] >= 2)
                    refineRmfBucket(data, pool2.bucketOff[b], pool2.bucketCnt[b],
                        window, maxRadixDepth, niceLen, pool2.sortedPos, table,
                        tmpBuf, stack);
            }
        }
        else
        {
            immutable size_t w2 = threads > 16 ? 16 : threads;
            auto ths2 = new Thread[w2 - 1];
            foreach (i; 0 .. w2 - 1)
            {
                ths2[i] = spawnThread(() @safe nothrow {
                    stage2Worker(pool2);
                });
            }
            stage2Worker(pool2);
            foreach (t; ths2)
                joinThread(t);
        }
        return;
    }

    // Single-stripe path
    uint[65_536] bucketOff = void;
    uint[65_536] bucketCnt = void;
    uint totalActive = 0;
    foreach (b; 0 .. 65_536)
    {
        bucketOff[b] = totalActive;
        pool1.stripeOff[0][b] = totalActive;
        immutable uint c = pool1.stripeCounts[0][b];
        bucketCnt[b] = c;
        totalActive += c;
    }
    if (totalActive == 0)
        return;

    auto sortedPos = new uint[totalActive];
    runStage1ScatterStripe(data, ranges, 0, n, table, pool1.stripeOff[0],
        sortedPos);

    uint[] tmpBuf;
    RmfTask[] stack;
    foreach (b; 0 .. 65_536)
    {
        if (bucketCnt[b] >= 2)
            refineRmfBucket(data, bucketOff[b], bucketCnt[b], window,
                maxRadixDepth, niceLen, sortedPos, table, tmpBuf, stack);
    }
}

/// Warms up `head2`, `head3`, `head4`, and `chain4` over `[fromPos .. toPos)`.
void warmUpV2NearHashes(
    scope const(ubyte)[] data,
    size_t fromPos,
    size_t toPos,
    scope uint[] head2,
    scope uint[] head3,
    scope uint[] head4,
    scope uint[] chain4) pure nothrow @nogc
{
    if (toPos <= fromPos || data.length < 2)
        return;
    for (size_t p = fromPos; p < toPos; ++p)
    {
        if (p + 2 <= data.length)
        {
            immutable uint h2 = data[p] | (cast(uint) data[p + 1] << 8);
            head2[h2] = cast(uint) p;
        }
        if (p + 3 <= data.length)
        {
            immutable uint v3 = data[p] | (cast(uint) data[p + 1] << 8)
                | (cast(uint) data[p + 2] << 16);
            immutable uint h3 = ((v3 << 8) * 2654435761u) >> 16;
            head3[h3] = cast(uint) p;
        }
        if (p + 4 <= data.length)
        {
            immutable uint h4 = (load32LE(data, p) * 2654435761u) >> 16;
            chain4[p & 0x3FFFFu] = head4[h4];
            head4[h4] = cast(uint) p;
        }
    }
}

/// Collects strictly-increasing-length match candidates per position in
/// `data[blockStart .. blockEnd)` combining local near hashes (`head2/3/4`)
/// and the pre-built compact `rmfTable`.
void collectV2BlockMatchesRmf(
    scope const(ubyte)[] data,
    size_t blockStart,
    size_t blockEnd,
    scope const(uint)[] rmfTable,
    size_t window,
    uint niceLen,
    uint rmfSteps,
    uint chain4Steps,
    scope uint[] head2,
    scope uint[] head3,
    scope uint[] head4,
    scope uint[] chain4,
    ref uint[] mStart,
    ref V2Match[] mList,
    uint stopLen = 0) pure nothrow
{
    immutable uint effStop = (stopLen > 0 && stopLen < niceLen) ? stopLen : niceLen;
    immutable size_t len = blockEnd - blockStart;
    if (mStart.length < len + 1)
        mStart = new uint[len + 1];
    mStart[0] = 0;

    size_t total = 0;
    V2Match[128] tmp = void;
    uint prevRunLen = 0;

    foreach (rel; 0 .. len)
    {
        immutable size_t pos = blockStart + rel;
        immutable size_t remFull = blockEnd - pos;
        size_t n = 0;

        if (remFull >= 2 && pos + 2 <= data.length)
        {
            immutable size_t searchLim = niceLen < remFull ? niceLen : remFull;
            uint maxLen = 1;

            void record(uint mlen, uint dist)
            {
                if (mlen > maxLen)
                {
                    maxLen = mlen;
                    if (n < tmp.length)
                        tmp[n++] = V2Match(mlen, dist);
                    else
                        tmp[n - 1] = V2Match(mlen, dist);
                }
                else if (mlen == maxLen && n > 0 && dist < tmp[n - 1].dist)
                {
                    tmp[n - 1].dist = dist;
                }
            }

            // 1) 2-byte probe (near <= 2048)
            immutable uint h2 = data[pos] | (cast(uint) data[pos + 1] << 8);
            immutable uint c2 = head2[h2];
            head2[h2] = cast(uint) pos;

            // Fast-skip inside long 1-byte RLE runs without walking chain4/RMF.
            // `prevRunLen >= searchLim` guarantees `searchLim - 1` bytes match `data[pos]`;
            // checking `data[pos + searchLim - 1]` ensures we never overshoot the run end.
            if (prevRunLen >= searchLim && searchLim >= 4 && c2 == cast(uint)(pos - 1)
                && pos > blockStart && (rmfTable[pos] >> v2RmfLenShift) == 14
                && (rmfTable[pos] & v2RmfPosMask) == cast(uint)(pos - 1)
                && data[pos + searchLim - 1] == data[pos])
            {
                if (pos + 3 <= data.length)
                {
                    immutable uint v3 = data[pos] | (cast(uint) data[pos + 1] << 8)
                        | (cast(uint) data[pos + 2] << 16);
                    head3[((v3 << 8) * 2654435761u) >> 16] = cast(uint) pos;
                }
                if (pos + 4 <= data.length)
                {
                    immutable uint h4 = (load32LE(data, pos) * 2654435761u) >> 16;
                    chain4[pos & 0x3FFFFu] = head4[h4];
                    head4[h4] = cast(uint) pos;
                }
                immutable uint runL = cast(uint) searchLim;
                tmp[0] = V2Match(runL, 1);
                n = 1;
                prevRunLen = runL;
            }
            else
            {
                if (c2 != v2OptNoPos && c2 < pos && pos - c2 <= 2048
                    && pos - c2 <= window && data[c2] == data[pos]
                    && data[c2 + 1] == data[pos + 1])
                {
                    immutable uint l2 = 2 + zphCommonLen(data, c2 + 2, pos + 2,
                        searchLim - 2);
                    record(l2, cast(uint)(pos - c2));
                }

                // 2) 3-byte probe (near <= 65536)
                if (searchLim >= 3 && pos + 3 <= data.length)
                {
                    immutable uint v3 = data[pos] | (cast(uint) data[pos + 1] << 8)
                        | (cast(uint) data[pos + 2] << 16);
                    immutable uint h3 = ((v3 << 8) * 2654435761u) >> 16;
                    immutable uint c3 = head3[h3];
                    head3[h3] = cast(uint) pos;
                    if (c3 != v2OptNoPos && c3 < pos && pos - c3 <= 65_536
                        && pos - c3 <= window && data[c3] == data[pos]
                        && data[c3 + 1] == data[pos + 1]
                        && data[c3 + 2] == data[pos + 2])
                    {
                        immutable uint dist3 = cast(uint)(pos - c3);
                        if (n == 0 || maxLen < 3 || dist3 < tmp[n - 1].dist
                            || (maxLen < searchLim
                                && data[c3 + maxLen] == data[pos + maxLen]))
                        {
                            immutable uint l3 = 3 + zphCommonLen(data, c3 + 3,
                                pos + 3, searchLim - 3);
                            record(l3, dist3);
                        }
                    }
                }

                // 3) 4-byte near hash chain (dist <= 262144)
                if (searchLim >= 4 && pos + 4 <= data.length)
                {
                    immutable uint h4 = (load32LE(data, pos) * 2654435761u) >> 16;
                    uint cur4 = head4[h4];
                    chain4[pos & 0x3FFFFu] = cur4;
                    head4[h4] = cast(uint) pos;

                    uint cSteps = chain4Steps;
                    immutable uint lim4 = cast(uint) searchLim;
                    immutable uint val4 = load32LE(data, pos);
                    while (cur4 != v2OptNoPos && cur4 < pos
                        && pos - cur4 <= 262_144 && pos - cur4 <= window
                        && cSteps-- > 0)
                    {
                        immutable uint d4 = cast(uint)(pos - cur4);
                        if ((n == 0 || d4 < tmp[n - 1].dist
                                || (maxLen < lim4
                                    && data[cur4 + maxLen] == data[pos + maxLen]))
                            && load32LE(data, cur4) == val4)
                        {
                            immutable uint l4 = 4 + zphCommonLen(data, cur4 + 4,
                                pos + 4, lim4 - 4);
                            record(l4, d4);
                            if (l4 >= effStop || l4 >= lim4)
                                break;
                        }
                        cur4 = chain4[cur4 & 0x3FFFFu];
                    }

                    // 4) Compact RMF link walk across full window
                    if (maxLen < lim4 && maxLen < effStop)
                    {
                        uint rEnt = rmfTable[pos];
                        uint rSteps = (maxLen >= 24 && rmfSteps > 4)
                            ? (rmfSteps + 1) / 2
                            : rmfSteps;
                        while (rEnt != v2RmfNoLink && rSteps-- > 0)
                        {
                            immutable uint prev = rEnt & v2RmfPosMask;
                            if (prev >= pos || pos - prev > window)
                                break;
                            immutable uint dr = cast(uint)(pos - prev);
                            if (n == 0 || dr < tmp[n - 1].dist
                                || data[prev + maxLen] == data[pos + maxLen])
                            {
                                immutable uint lr = 4 + zphCommonLen(data,
                                    prev + 4, pos + 4, lim4 - 4);
                                record(lr, dr);
                                if (lr >= effStop || lr >= lim4)
                                    break;
                            }
                            rEnt = rmfTable[prev];
                        }
                    }
                }
                prevRunLen = (n > 0 && tmp[n - 1].dist == 1) ? tmp[n - 1].len : 0;
            }
        }

        if (total + n > mList.length)
            mList.length = (total + n) * 2 + 256;
        if (n > 0)
            mList[total .. total + n] = tmp[0 .. n];
        total += n;
        mStart[rel + 1] = cast(uint) total;
    }
}

@safe unittest
{
    // Determinism & validity: 1T == 2T == 4T == 8T bit-identical RMF tables
    // across repetitive, binary, mixed, and random data.
    auto buf = new ubyte[420_000];
    foreach (i; 0 .. 140_000)
        buf[i] = cast(ubyte)((i % 29) + 'A');
    foreach (i; 140_000 .. 280_000)
        buf[i] = cast(ubyte)(i & 1 ? (i * 17) : 0xE8);
    uint x = 0x12345678u;
    foreach (i; 280_000 .. buf.length)
    {
        x = x * 1664525u + 1013904223u;
        buf[i] = cast(ubyte)(x >> 24);
    }

    V2BlockSpan[2] spans = [
        V2BlockSpan(0, 260_000, false),
        V2BlockSpan(300_000, 420_000, true),
    ];

    auto t1 = new uint[buf.length];
    auto t2 = new uint[buf.length];
    auto t4 = new uint[buf.length];
    auto t8 = new uint[buf.length];

    buildV2Rmf(buf, spans[], t1, 1u << 20, 20, 128, 1);
    buildV2Rmf(buf, spans[], t2, 1u << 20, 20, 128, 2);
    buildV2Rmf(buf, spans[], t4, 1u << 20, 20, 128, 4);
    buildV2Rmf(buf, spans[], t8, 1u << 20, 20, 128, 8);

    assert(t1 == t2);
    assert(t1 == t4);
    assert(t1 == t8);

    // Verify all recorded links are valid 4+ byte matches within window.
    size_t linked = 0;
    foreach (p, ent; t1)
    {
        if (ent == v2RmfNoLink)
            continue;
        ++linked;
        immutable uint prev = ent & v2RmfPosMask;
        immutable uint l = ent >> v2RmfLenShift;
        assert(l >= 4 && l <= 14);
        assert(prev < p && p - prev <= (1u << 20));
        assert(buf[prev .. prev + 4] == buf[p .. p + 4]);
    }
    assert(linked > 50_000);
}

@safe unittest
{
    // Regression: RLE fast-skip in `collectV2BlockMatchesRmf` must never
    // overshoot by 1 byte when `prevRunLen == niceLen` and the run ends.
    auto buf = new ubyte[256];
    buf[0 .. 100] = 0xAA;
    buf[100 .. 165] = 0x00; // 65 zeros: at pos=101, prevRunLen=64 (at pos=100)
    buf[165] = 0xD0;        // ends at pos=165 (64th byte from pos=102!)
    buf[166 .. $] = 0x55;

    V2BlockSpan[1] spans = [V2BlockSpan(0, buf.length, false)];
    auto rmf = new uint[buf.length];
    buildV2Rmf(buf, spans[], rmf, 1u << 20, 12, 64, 1);

    auto h2 = new uint[65_536];
    auto h3 = new uint[65_536];
    auto h4 = new uint[65_536];
    auto c4 = new uint[262_144];
    h2[] = v2OptNoPos;
    h3[] = v2OptNoPos;
    h4[] = v2OptNoPos;
    uint[] mStart;
    V2Match[] mList;

    collectV2BlockMatchesRmf(buf, 0, buf.length, rmf, 1u << 20, 64, 6, 4,
        h2, h3, h4, c4, mStart, mList, 64);

    foreach (pos; 0 .. buf.length)
    {
        foreach (mi; mStart[pos] .. mStart[pos + 1])
        {
            immutable m = mList[mi];
            assert(m.dist > 0 && m.dist <= pos);
            assert(pos + m.len <= buf.length);
            assert(buf[pos .. pos + m.len] == buf[pos - m.dist .. pos - m.dist + m.len]);
        }
    }
}

@safe unittest
{
    // Golden RMF tables: refinement shortcuts must not change a single link.
    // Covers deep radix splits, long shared prefixes, windows smaller than the
    // bucket span (parent links survive) and positions near the end of data.
    import zipd.compressor.xxhash : xxh64;

    auto buf = new ubyte[600_000];
    uint x = 0x9E3779B9u;
    uint next() @safe
    {
        x = x * 1664525u + 1013904223u;
        return x >> 16;
    }

    size_t at = 0;
    void put(scope const(char)[] s) @safe
    {
        foreach (ch; s)
            if (at < 400_000)
                buf[at++] = cast(ubyte) ch;
    }

    while (at < 400_000)
    {
        put("2026-01-01T00:00:00 INFO service=api request_id=");
        foreach (_; 0 .. 1 + next() % 5)
            put(["0", "1", "7"][next() % 3]);
        put([" status=200 OK\n", " status=404 NOT FOUND\n", " retry\n"][next() % 3]);
    }
    foreach (i; 400_000 .. 500_000)
        buf[i] = cast(ubyte)("abcde"[i % 5]);
    foreach (i; 500_000 .. buf.length)
        buf[i] = cast(ubyte)('a' + next() % 3);

    V2BlockSpan[1] spans = [V2BlockSpan(0, buf.length, false)];
    static immutable ulong[9] golden = [
        6108833132060115254uL,
        17701465887845423833uL,
        5904063668486745797uL,
        9008722771491902202uL,
        275842627839436887uL,
        16084971914924709798uL,
        588590767350991718uL,
        588590767350991718uL,
        588590767350991718uL,
    ];
    auto table = new uint[buf.length];
    size_t i;
    foreach (window; [size_t(1) << 20, size_t(4096), size_t(64)])
    {
        foreach (depth; [6u, 12u, 32u])
        {
            foreach (threads; [1, 8])
            {
                buildV2Rmf(buf, spans[], table, window, depth, 64, threads);
                assert(xxh64(cast(const(ubyte)[]) table) == golden[i]);
            }
            ++i;
        }
    }
}
