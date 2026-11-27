/**
 * Optimization engine for ZPH v2 (`ZPH_V2_SPEC.md` §§10.3–10.4):
 *
 *  - Fast incompressible-block bypass (`isV2BlockIncompressible`, Order-0
 *    Shannon entropy + 4-byte hash-collision probe over 4 x 1 KiB slices).
 *  - Adaptive block splitting (`planV2BlockSplits`) within Sync Group bounds.
 *  - Enhanced Binary-Tree match finder with 2-byte (`head2`) and 3-byte
 *    (`head3`) short-match probes and non-truncated matches beyond `niceLen`.
 *  - 1-arrival and 2-arrival Optimal Parser (`optimalParseV2`) supporting 7
 *    repeat offsets, `match + 1 literal + rep0` lookahead, `subFirst`/`subAll`,
 *    and Order-1 / `pos4` / `inlineRef` literal pricing.
 *
 * Pure @safe D compatible with -preview=dip1000 and strict determinism.
 */
module zipd.compressor.zph_v2_opt;

import core.bitop : bsr;
import zipd.compressor.zph_ans : log2Price;
import zipd.compressor.zph_match : zphCommonLen;
import zipd.compressor.zph_table : load32LE, zphPriceOne;
import zipd.compressor.zph_v2_filters : detectV2Filter;
import zipd.compressor.zph_v2_format : ZphV2BlockType, ZphV2Filter,
    ZphV2LitContext, ZphV2LitTransform, v2LenBaseTable, v2LenBitsTable,
    v2LenCode, v2MlBaseTable, v2MlBitsTable, v2MlCodeOf, v2OfBucket,
    v2OffBaseTable, v2OffBitsTable, v2OffCode, v2UpdateReps,
    zphV2AlignSymbols, zphV2LenSymbols, zphV2MlSymbols, zphV2NumReps,
    zphV2OffSymbols;

@safe:

enum uint v2OptNoPos = uint.max;

/// Match candidate emitted by `V2BinTree`.
struct V2Match
{
    uint len;
    uint dist;
}

/// Sequence emitted by both lazy and optimal parsers.
struct V2EncSeq
{
    uint litLen;
    uint matchLen;
    uint offset;
}

/// Block segment returned by `planV2BlockSplits`.
struct V2BlockSpan
{
    size_t start;
    size_t end;
    bool syncPoint;
    ZphV2Filter filter;
}

// ------------------------------------------------------------------ //
// 1. Fast-Bypass for Incompressible Blocks

/// Samples 4 x 1 KiB slices across `block` and returns `true` iff Order-0
/// entropy exceeds ~7.95 bits/byte AND a 4-byte hash probe finds < 1% matches.
bool isV2BlockIncompressible(scope const(ubyte)[] block) pure nothrow @nogc
{
    if (block.length < 4096)
        return false;

    immutable size_t avail = block.length - 1024;
    immutable size_t[4] offs = [0, avail / 3, (avail * 2) / 3, avail];

    ubyte[4096] sample = void;
    uint[256] counts = 0;
    foreach (si, off; offs)
    {
        scope const(ubyte)[] s = block[off .. off + 1024];
        sample[si * 1024 .. (si + 1) * 1024] = s[];
        foreach (b; s)
            ++counts[b];
    }

    // 4096 * log2(4096) - sum(c * log2(c)) vs 4096 * 7.95 bits/byte
    immutable ulong fullLog = log2Price(4096);
    ulong entropy = 0;
    foreach (c; counts)
    {
        if (c > 0)
            entropy += cast(ulong) c * (fullLog - log2Price(c));
    }
    if (entropy < 4096uL * 2035uL)
        return false;

    // 4-byte hash probe across the 4 sampled slices (without crossing slice seams).
    ushort[4096] seen = ushort.max;
    uint hits = 0;
    foreach (si; 0 .. 4)
    {
        immutable size_t base = si * 1024;
        foreach (k; 0 .. 1021)
        {
            immutable size_t p = base + k;
            immutable uint val = load32LE(sample[], p);
            immutable uint h = (val * 2654435761u) >> 20;
            immutable ushort prev = seen[h];
            seen[h] = cast(ushort) p;
            if (prev != ushort.max && prev + 4 <= sample.length
                && load32LE(sample[], prev) == val)
            {
                ++hits;
                if (hits >= 41)
                    return false;
            }
        }
    }

    return true;
}

// ------------------------------------------------------------------ //
// 2. Adaptive Block Splitting within Sync Groups

private ulong shannon64Cost(ref const(uint[64]) hist, size_t total)
    pure nothrow @nogc
{
    if (total == 0)
        return 0;
    immutable ulong full = log2Price(total);
    ulong cost = 0;
    foreach (c; hist)
    {
        if (c > 0)
            cost += cast(ulong) c * (full - log2Price(c));
    }
    return cost;
}

/// Plans block spans inside `input`, strictly respecting Sync Group boundaries
/// (`syncInterval`) and never emitting spans larger than `maxBlockSize`.
V2BlockSpan[] planV2BlockSplits(
    scope const(ubyte)[] input,
    size_t maxBlockSize,
    size_t syncInterval,
    bool enableSplit,
    int forceFilter,
    int forceBlockType,
    size_t baseOffset = 0) pure nothrow
{
    if (input.length == 0)
        return null;

    immutable size_t blockCap = maxBlockSize == 0 ? (1u << 20)
        : (maxBlockSize > (1u << 20) ? (1u << 20) : maxBlockSize);
    immutable bool canSplit = enableSplit
        && blockCap >= 32_768
        && forceBlockType != ZphV2BlockType.rle
        && forceBlockType != ZphV2BlockType.raw;

    ZphV2Filter chooseFilter(size_t bs, size_t be)
    {
        if (forceFilter >= 0 && forceFilter <= ZphV2Filter.delta8)
            return cast(ZphV2Filter) forceFilter;
        if (forceBlockType == ZphV2BlockType.rle)
            return ZphV2Filter.none;
        return detectV2Filter(input[bs .. be], baseOffset + bs);
    }

    V2BlockSpan[] spans;
    immutable size_t groupCap = syncInterval > 0 ? syncInterval : input.length;
    immutable ulong splitPenalty = 640uL * 8uL * zphPriceOne;

    for (size_t gStart = 0; gStart < input.length;)
    {
        immutable size_t gEnd = gStart + groupCap < input.length
            ? gStart + groupCap
            : input.length;
        immutable size_t gLen = gEnd - gStart;
        bool isFirstInGroup = true;

        if (!canSplit || gLen <= 32_768)
        {
            for (size_t bs = gStart; bs < gEnd;)
            {
                immutable size_t be = bs + blockCap < gEnd ? bs + blockCap : gEnd;
                spans ~= V2BlockSpan(baseOffset + bs, baseOffset + be,
                    (baseOffset + gStart) > 0 && isFirstInGroup,
                    chooseFilter(bs, be));
                isFirstInGroup = false;
                bs = be;
            }
            gStart = gEnd;
            continue;
        }

        // Split Sync Group into 16 KiB atoms and merge adjacent atoms greedily.
        enum size_t atomSize = 16_384;
        immutable size_t maxAtoms = (gLen + atomSize - 1) / atomSize;
        size_t[] aStart = new size_t[maxAtoms];
        size_t[] aEnd = new size_t[maxAtoms];
        ZphV2Filter[] aFlt = new ZphV2Filter[maxAtoms];
        uint[64][] aHist = new uint[64][maxAtoms];
        ulong[] aCost = new ulong[maxAtoms];
        size_t numAtoms = 0;

        for (size_t p = gStart; p < gEnd;)
        {
            size_t e = p + atomSize < gEnd ? p + atomSize : gEnd;
            if (gEnd - e > 0 && gEnd - e < atomSize / 2 && (e - p) + (gEnd - e) <= blockCap)
                e = gEnd;
            aStart[numAtoms] = p;
            aEnd[numAtoms] = e;
            aFlt[numAtoms] = chooseFilter(p, e);
            foreach (b; input[p .. e])
                ++aHist[numAtoms][b >> 2];
            aCost[numAtoms] = shannon64Cost(aHist[numAtoms], e - p);
            ++numAtoms;
            p = e;
        }

        size_t curStart = aStart[0];
        size_t curEnd = aEnd[0];
        ZphV2Filter curFlt = aFlt[0];
        uint[64] curHist = aHist[0];
        ulong curCost = aCost[0];

        foreach (ai; 1 .. numAtoms)
        {
            immutable size_t nextLen = aEnd[ai] - aStart[ai];
            immutable size_t curLen = curEnd - curStart;
            if (curLen + nextLen <= blockCap && aFlt[ai] == curFlt)
            {
                uint[64] mergedHist = void;
                foreach (b; 0 .. 64)
                    mergedHist[b] = curHist[b] + aHist[ai][b];
                immutable ulong mergedCost = shannon64Cost(mergedHist,
                    curLen + nextLen);
                if (curCost + aCost[ai] + splitPenalty >= mergedCost)
                {
                    curEnd = aEnd[ai];
                    curHist[] = mergedHist[];
                    curCost = mergedCost;
                    continue;
                }
            }

            spans ~= V2BlockSpan(baseOffset + curStart, baseOffset + curEnd,
                (baseOffset + gStart) > 0 && isFirstInGroup, curFlt);
            isFirstInGroup = false;
            curStart = aStart[ai];
            curEnd = aEnd[ai];
            curFlt = aFlt[ai];
            curHist[] = aHist[ai][];
            curCost = aCost[ai];
        }
        spans ~= V2BlockSpan(baseOffset + curStart, baseOffset + curEnd,
            (baseOffset + gStart) > 0 && isFirstInGroup, curFlt);

        gStart = gEnd;
    }

    return spans;
}

// ------------------------------------------------------------------ //
// 3. Enhanced Binary-Tree + head2 / head3 Match Finder

private uint load24LE(scope const(ubyte)[] d, size_t p) pure nothrow @nogc
{
    return d[p] | (cast(uint) d[p + 1] << 8) | (cast(uint) d[p + 2] << 16);
}

private uint hash3Bits16(scope const(ubyte)[] d, size_t p) pure nothrow @nogc
{
    return ((load24LE(d, p) << 8) * 2654435761u) >> 16;
}

private uint hash4Tree(scope const(ubyte)[] d, size_t p, uint bits)
    pure nothrow @nogc
{
    return (load32LE(d, p) * 2654435761u) >> (32 - bits);
}

/// Binary tree match finder with 2-byte (`head2`), 3-byte (`head3`), and
/// full untruncated match extension past `niceLen` (zero internal slice fields).
struct V2BinTree
{
    uint hashLog;
    size_t cyclicMask;
    size_t cyclicSize;
    uint depth;

    enum uint hash2Len = 65_536;
    enum uint hash3Len = 65_536;

    /// Prepare scratch buffers `head`, `head2`, `head3`, and `son`.
    void setup(
        size_t inputLen,
        uint hashLog_,
        uint windowLog,
        uint depth_,
        ref uint[] headBuf,
        ref uint[] head2Buf,
        ref uint[] head3Buf,
        ref uint[] sonBuf) pure nothrow
    {
        hashLog = hashLog_;
        depth = depth_;

        size_t cs = 1;
        immutable size_t win = size_t(1) << windowLog;
        while (cs < inputLen && cs < win)
            cs <<= 1;
        if (cs < 1024)
            cs = 1024;
        cyclicSize = cs;
        cyclicMask = cs - 1;

        immutable size_t hs = size_t(1) << hashLog;
        if (headBuf.length < hs)
            headBuf = new uint[hs];
        if (head2Buf.length < hash2Len)
            head2Buf = new uint[hash2Len];
        if (head3Buf.length < hash3Len)
            head3Buf = new uint[hash3Len];
        if (sonBuf.length < 2 * cs)
            sonBuf = new uint[2 * cs];

        headBuf[0 .. hs] = v2OptNoPos;
        head2Buf[0 .. hash2Len] = v2OptNoPos;
        head3Buf[0 .. hash3Len] = v2OptNoPos;
    }

    /// Insert `pos` and emit matches into `out_`, sorted by strictly increasing length.
    /// Does not truncate lengths at `niceLen`; extends long matches up to `blockEnd`.
    size_t find(
        scope const(ubyte)[] data,
        size_t pos,
        size_t blockEnd,
        uint niceLen,
        scope uint[] head,
        scope uint[] head2,
        scope uint[] head3,
        scope uint[] son,
        scope V2Match[] out_) const pure nothrow @nogc
    {
        if (pos >= blockEnd || blockEnd > data.length)
            return 0;
        immutable size_t lenLimitFull = blockEnd - pos;
        if (lenLimitFull < 2)
            return 0;
        immutable size_t searchLim = niceLen < lenLimitFull ? niceLen : lenLimitFull;

        size_t n = 0;
        uint maxLen = 1;

        void record(uint len, size_t dist) pure nothrow @nogc
        {
            if (n < out_.length)
                out_[n++] = V2Match(len, cast(uint) dist);
            else
                out_[n - 1] = V2Match(len, cast(uint) dist);
        }

        // 2-byte probe (near offsets <= 2048)
        immutable uint h2 = data[pos] | (cast(uint) data[pos + 1] << 8);
        immutable uint c2 = head2[h2];
        head2[h2] = cast(uint) pos;
        if (c2 != v2OptNoPos && c2 < pos && pos - c2 <= 2048
            && pos - c2 < cyclicSize
            && data[c2] == data[pos] && data[c2 + 1] == data[pos + 1])
        {
            immutable uint l2 = 2 + zphCommonLen(data, c2 + 2, pos + 2,
                searchLim - 2);
            maxLen = l2;
            record(l2, pos - c2);
        }

        // 3-byte probe (offsets <= 65536)
        if (searchLim >= 3 && pos + 3 <= data.length)
        {
            immutable uint h3 = hash3Bits16(data, pos);
            immutable uint c3 = head3[h3];
            head3[h3] = cast(uint) pos;
            if (c3 != v2OptNoPos && c3 < pos && pos - c3 <= 65_536
                && pos - c3 < cyclicSize && data[c3] == data[pos]
                && data[c3 + 1] == data[pos + 1] && data[c3 + 2] == data[pos + 2])
            {
                immutable uint l3 = 3 + zphCommonLen(data, c3 + 3, pos + 3,
                    searchLim - 3);
                if (l3 > maxLen)
                {
                    maxLen = l3;
                    record(l3, pos - c3);
                }
            }
        }

        if (searchLim < 4 || pos + 4 > data.length)
            return n;

        // Tree ordering must not depend on where the block ends, so nodes are
        // compared up to `niceLen` or end of data; only reported lengths are
        // clamped to the block.
        immutable size_t dataLeft = data.length - pos;
        immutable uint treeLim = cast(uint)(niceLen < dataLeft ? niceLen : dataLeft);
        immutable uint outLim = cast(uint) searchLim;
        immutable uint h = hash4Tree(data, pos, hashLog);
        size_t cur = head[h];
        head[h] = cast(uint) pos;
        size_t ptr0 = ((pos & cyclicMask) << 1) + 1;
        size_t ptr1 = (pos & cyclicMask) << 1;
        uint len0 = 0;
        uint len1 = 0;
        uint cnt = depth;

        while (true)
        {
            if (cur == v2OptNoPos || pos - cur >= cyclicSize || cnt-- == 0)
            {
                son[ptr0] = son[ptr1] = v2OptNoPos;
                break;
            }
            immutable size_t cp = (cur & cyclicMask) << 1;
            uint len = len0 < len1 ? len0 : len1;
            if (data[cur + len] == data[pos + len])
            {
                ++len;
                if (len < treeLim)
                    len += zphCommonLen(data, cur + len, pos + len,
                        treeLim - len);

                immutable uint outLen = len < outLim ? len : outLim;
                if (outLen > maxLen)
                {
                    maxLen = outLen;
                    record(outLen, pos - cur);
                }
                if (len >= treeLim)
                {
                    son[ptr1] = son[cp];
                    son[ptr0] = son[cp + 1];
                    break;
                }
            }
            if (data[cur + len] < data[pos + len])
            {
                son[ptr1] = cast(uint) cur;
                ptr1 = cp + 1;
                cur = son[ptr1];
                len1 = len;
            }
            else
            {
                son[ptr0] = cast(uint) cur;
                ptr0 = cp;
                cur = son[ptr0];
                len0 = len;
            }
        }
        return n;
    }

    /// Lightweight insert (no match emission) for skipped non-random blocks.
    void insertRange(
        scope const(ubyte)[] data,
        size_t bs,
        size_t be,
        scope uint[] head,
        scope uint[] head2,
        scope uint[] head3,
        scope uint[] son) const pure nothrow @nogc
    {
        V2Match[4] scratch = void;
        immutable size_t start = be - bs > 512 ? be - 512 : bs;
        foreach (pos; start .. be)
            find(data, pos, be, 16, head, head2, head3, son, scratch[]);
    }
}

/// Collects all match lists for block `[bs .. be)` into `mStart` and `mList`.
void collectV2BlockMatches(
    ref const(V2BinTree) bt,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    uint niceLen,
    scope uint[] head,
    scope uint[] head2,
    scope uint[] head3,
    scope uint[] son,
    ref uint[] mStart,
    ref V2Match[] mList) pure nothrow
{
    immutable size_t blkLen = be - bs;
    if (mStart.length < blkLen + 1)
        mStart = new uint[blkLen + 1];
    if (mList.length < blkLen * 2 + 64)
        mList = new V2Match[blkLen * 2 + 64];

    size_t used = 0;
    V2Match[32] tmp = void;
    foreach (pos; bs .. be)
    {
        mStart[pos - bs] = cast(uint) used;
        immutable size_t k = bt.find(data, pos, be, niceLen, head, head2,
            head3, son, tmp[]);
        if (used + k > mList.length)
        {
            auto bigger = new V2Match[mList.length * 2];
            bigger[0 .. used] = mList[0 .. used];
            mList = bigger;
        }
        mList[used .. used + k] = tmp[0 .. k];
        used += k;
    }
    mStart[blkLen] = cast(uint) used;
}

// ------------------------------------------------------------------ //
// 4. Optimal Parser v2 (1-Arrival & 2-Arrival DP + match+lit+rep0)

/// Block-level symbol frequency stats used to recompute exact DP bit prices.
struct V2BlockStats
{
    ZphV2LitTransform transform = ZphV2LitTransform.none;
    ZphV2LitContext context = ZphV2LitContext.order0;
    uint kLog;
    ubyte[256] ctxMap;
    uint[256] firstLit;
    uint[256][8] contLit;
    uint[zphV2LenSymbols] ll;
    bool mlCtx;
    uint[zphV2MlSymbols][2] ml;
    bool ofCtx;
    uint[zphV2OffSymbols][4] of;
    bool hasAlign;
    uint[zphV2AlignSymbols] al;
}

private enum uint v2MlFastMax = 256;
private enum uint v2LlFastMax = 63;

private static immutable ubyte[v2MlFastMax + 1] v2BucketByLen = () {
    ubyte[v2MlFastMax + 1] t;
    foreach (l; 1 .. v2MlFastMax + 1)
        t[l] = cast(ubyte) v2OfBucket(v2MlCodeOf(l - 1));
    return t;
}();

/// Integer fixed-point (`1/256` bit) pricing model for ZPH v2 DP.
struct V2Prices
{
    ZphV2LitTransform transform = ZphV2LitTransform.none;
    ZphV2LitContext context = ZphV2LitContext.order0;
    uint kLog;
    ubyte[256] ctxMap;

    uint[256] firstLit;
    uint[256][8] contLit;
    uint[zphV2LenSymbols] ll;
    uint[v2LlFastMax + 1] llByLen;
    uint[zphV2MlSymbols][2] ml;
    uint[v2MlFastMax + 1][2] mlByLen;
    uint[zphV2OffSymbols][4] of;
    uint[zphV2AlignSymbols] al;

    private static void fillRow(scope const(uint)[] cnt, scope uint[] price,
        uint maxLog) pure nothrow @nogc
    {
        immutable uint cap = maxLog * zphPriceOne;
        ulong total = 0;
        foreach (c; cnt)
            total += c;
        immutable uint topLog = log2Price(total * 4 + cnt.length);
        foreach (i, c; cnt)
        {
            immutable uint p = topLog - log2Price(cast(ulong) c * 4 + 1);
            price[i] = p < zphPriceOne / 8 ? zphPriceOne / 8
                : (p > cap ? cap : p);
        }
    }

    void build(ref const(V2BlockStats) st) pure nothrow @nogc
    {
        transform = st.transform;
        context = st.context;
        kLog = st.kLog;
        ctxMap[] = st.ctxMap[];

        if (transform == ZphV2LitTransform.subFirst)
            fillRow(st.firstLit[], firstLit[], 12);
        else
            firstLit[] = 8 * zphPriceOne;

        uint nt = 1;
        uint litMaxLog = 12;
        if (context == ZphV2LitContext.pos4 || context == ZphV2LitContext.inlineRef)
        {
            nt = 4;
            litMaxLog = 10;
        }
        else if (context == ZphV2LitContext.batchO1 || context == ZphV2LitContext.inlineO1)
        {
            nt = 1u << (kLog >= 1 && kLog <= 3 ? kLog : 1);
            litMaxLog = 12 - (kLog >= 1 && kLog <= 3 ? kLog : 1);
        }

        foreach (t; 0 .. nt)
        {
            ulong sum = 0;
            foreach (c; st.contLit[t])
                sum += c;
            if (sum > 0)
                fillRow(st.contLit[t][], contLit[t][], litMaxLog);
            else if (t > 0)
                contLit[t][] = contLit[0][];
            else
                contLit[0][] = 8 * zphPriceOne;
        }
        foreach (t; nt .. 8)
            contLit[t][] = contLit[0][];

        fillRow(st.ll[], ll[], 12);
        foreach (n; 0 .. v2LlFastMax + 1)
        {
            immutable uint lc = v2LenCode(n);
            llByLen[n] = ll[lc] + v2LenBitsTable[lc] * zphPriceOne;
        }

        fillRow(st.ml[0][], ml[0][], st.mlCtx ? 11 : 12);
        if (st.mlCtx)
            fillRow(st.ml[1][], ml[1][], 11);
        else
            ml[1][] = ml[0][];

        foreach (ctx; 0 .. 2)
        {
            foreach (l; 1 .. v2MlFastMax + 1)
            {
                immutable uint mc = v2MlCodeOf(l - 1);
                mlByLen[ctx][l] = ml[ctx][mc] + v2MlBitsTable[mc] * zphPriceOne;
            }
        }

        if (st.ofCtx)
        {
            foreach (t; 0 .. 4)
            {
                ulong s = 0;
                foreach (c; st.of[t])
                    s += c;
                if (s > 0)
                    fillRow(st.of[t][], of[t][], 10);
                else if (t > 0)
                    of[t][] = of[0][];
                else
                    of[0][] = 8 * zphPriceOne;
            }
        }
        else
        {
            fillRow(st.of[0][], of[0][], 12);
            foreach (t; 1 .. 4)
                of[t][] = of[0][];
        }

        if (st.hasAlign)
            fillRow(st.al[], al[], 12);
        else
            al[] = 4 * zphPriceOne;
    }

    void defaults(scope const(ubyte)[] block) pure nothrow @nogc
    {
        V2BlockStats st;
        st.transform = ZphV2LitTransform.none;
        st.context = ZphV2LitContext.order0;
        foreach (b; block)
            ++st.contLit[0][b];
        foreach (c; 0 .. zphV2LenSymbols)
            st.ll[c] = c < 12 ? (4096u >> c) : 1;
        foreach (c; 0 .. zphV2MlSymbols)
            st.ml[0][c] = c < 2 ? 256u : (c < 24 ? (4096u >> (c / 2)) : 1u);
        st.of[0][0] = 2048;
        st.of[0][1] = 768;
        st.of[0][2] = 512;
        st.of[0][3 .. 7] = 256;
        foreach (c; 7 .. zphV2OffSymbols)
            st.of[0][c] = 64;
        build(st);
    }

    pragma(inline, true)
    uint litLenPrice(uint litLen) const pure nothrow @nogc
    {
        if (litLen <= v2LlFastMax)
            return llByLen[litLen];
        immutable uint c = v2LenCode(litLen);
        return ll[c] + v2LenBitsTable[c] * zphPriceOne;
    }

    pragma(inline, true)
    uint mlPrice(bool litNz, uint matchLen) const pure nothrow @nogc
    {
        immutable uint ctx = litNz ? 1u : 0u;
        if (matchLen <= v2MlFastMax)
            return mlByLen[ctx][matchLen];
        immutable uint mc = v2MlCodeOf(matchLen - 1);
        return ml[ctx][mc] + v2MlBitsTable[mc] * zphPriceOne;
    }

    pragma(inline, true)
    uint ofPrice(uint ofC, uint ofx, uint mlBucket) const pure nothrow @nogc
    {
        if (ofC < 7)
            return of[mlBucket][ofC];
        immutable uint eb = v2OffBitsTable[ofC];
        immutable uint extra = eb < 4
            ? eb * zphPriceOne
            : (eb - 4u) * zphPriceOne + al[ofx & 15u];
        return of[mlBucket][ofC] + extra;
    }

    uint literalPrice(
        scope const(ubyte)[] data,
        size_t p,
        uint rep0,
        bool isFirstAfterMatch) const pure nothrow @nogc
    {
        pragma(inline, true);
        immutable ubyte b = data[p];
        immutable ubyte refB = rep0 <= p ? data[p - rep0] : 0;
        if (transform == ZphV2LitTransform.subFirst && isFirstAfterMatch)
            return firstLit[cast(ubyte)(b - refB)];
        immutable ubyte sym = transform == ZphV2LitTransform.subAll
            ? cast(ubyte)(b - refB)
            : b;

        uint ti = 0;
        if (context == ZphV2LitContext.pos4)
            ti = cast(uint)(p & 3);
        else if (context == ZphV2LitContext.batchO1 || context == ZphV2LitContext.inlineO1)
            ti = ctxMap[p > 0 ? data[p - 1] : 0];
        else if (context == ZphV2LitContext.inlineRef)
            ti = refB >> 6;
        return contLit[ti][sym];
    }
}

/// Compact DP arrival node (`reps` materialized lazily on expansion).
struct V2OptSlot
{
    uint price = uint.max;
    uint prevPos;
    ubyte prevSlot;
    bool seqLitNz;
    bool hadMatch;
    uint litLen;
    uint mlen;
    uint mlen2;
    uint off;
    ubyte ofC;
    uint rep0Hint;
}

/// Reusable DP buffers for `optimalParseV2`.
struct V2OptWorkspace
{
    uint[2][] slotPrice;
    V2OptSlot[2][] slots;
    uint[7][2][] expandedReps;
    uint[] edgePos;
    ubyte[] edgeSlot;
    uint[] litCostCache;
}

enum size_t v2OptSegCap = 2048;

private uint mapDistToV2OffCode(
    ref const(uint[7]) reps,
    bool litNz,
    uint dist,
    out uint ofx) pure nothrow @nogc
{
    pragma(inline, true);
    if (litNz)
    {
        foreach (k; 0 .. zphV2NumReps)
        {
            if (reps[k] == dist)
            {
                ofx = 0;
                return k;
            }
        }
    }
    else
    {
        foreach (k; 0 .. 6)
        {
            if (reps[k + 1] == dist)
            {
                ofx = 0;
                return k;
            }
        }
        immutable uint r0m1 = reps[0] > 1 ? reps[0] - 1 : 1;
        if (r0m1 == dist)
        {
            ofx = 0;
            return 6;
        }
    }
    immutable uint code = v2OffCode(dist);
    ofx = dist - v2OffBaseTable[code];
    return code;
}

private void materializeReps(
    ref const(V2OptSlot) sl,
    ref const(uint[7]) parentReps,
    out uint[7] outR) pure nothrow @nogc
{
    pragma(inline, true);
    outR = parentReps;
    if (sl.mlen == 0)
        return;
    if (sl.ofC >= 7)
    {
        foreach_reverse (r; 1 .. 7)
            outR[r] = outR[r - 1];
        outR[0] = sl.off;
    }
    else
    {
        v2UpdateReps(outR, sl.seqLitNz ? 1u : 0u, sl.ofC, 0);
    }
    // Note: if mlen2 > 0, Seq 2 uses (litLen = 1, ofC = 0), leaving outR identical.
}

/// Optimal parser for ZPH v2 supporting 1-arrival (L4-L5) and 2-arrival +
/// `match + 1 literal + rep0` lookahead (L6-L9).
size_t optimalParseV2(
    ref V2OptWorkspace ws,
    ref V2Prices pr,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    scope const(uint)[] mStart,
    scope const(V2Match)[] mList,
    uint[7] reps,
    ref uint[7] outReps,
    ref V2EncSeq[] seqs,
    uint niceLen,
    size_t window,
    bool twoArrival,
    bool tryMatchLitRep0,
    uint sufLen = 0) pure nothrow
{
    outReps = reps;
    immutable uint effSuf = (sufLen > 0 && sufLen < niceLen) ? sufLen : niceLen;
    immutable size_t blkLen = be - bs;
    if (blkLen == 0)
        return 0;

    immutable size_t limNice = niceLen < blkLen ? niceLen : blkLen;
    immutable size_t needSlots = v2OptSegCap + 2 * limNice + 32;
    if (ws.slots.length < needSlots)
    {
        ws.slotPrice = new uint[2][needSlots];
        ws.slots = new V2OptSlot[2][needSlots];
        ws.expandedReps = new uint[7][2][needSlots];
    }
    if (ws.edgePos.length < needSlots)
    {
        ws.edgePos = new uint[needSlots];
        ws.edgeSlot = new ubyte[needSlots];
    }
    if (seqs.length < blkLen / 2 + 8)
        seqs = new V2EncSeq[blkLen / 2 + 8];

    immutable bool useLitCache = (pr.transform == ZphV2LitTransform.none)
        && (pr.context != ZphV2LitContext.inlineRef);
    if (useLitCache)
    {
        if (ws.litCostCache.length < blkLen)
            ws.litCostCache = new uint[blkLen];
        if (pr.context == ZphV2LitContext.order0)
        {
            foreach (k; 0 .. blkLen)
                ws.litCostCache[k] = pr.contLit[0][data[bs + k]];
        }
        else if (pr.context == ZphV2LitContext.pos4)
        {
            foreach (k; 0 .. blkLen)
                ws.litCostCache[k] = pr.contLit[(bs + k) & 3][data[bs + k]];
        }
        else
        {
            foreach (k; 0 .. blkLen)
            {
                immutable size_t p = bs + k;
                immutable ubyte prev = p > 0 ? data[p - 1] : 0;
                ws.litCostCache[k] = pr.contLit[pr.ctxMap[prev]][data[p]];
            }
        }
    }

    void appendSeq(ref size_t nSeq, V2EncSeq s)
    {
        if (nSeq >= seqs.length)
        {
            auto bigger = new V2EncSeq[seqs.length * 2];
            bigger[0 .. nSeq] = seqs[0 .. nSeq];
            seqs = bigger;
        }
        seqs[nSeq++] = s;
    }

    size_t nSeq = 0;
    size_t seg = bs;
    uint pending = 0;

    while (seg < be)
    {
        immutable size_t segLimit = be - seg < v2OptSegCap ? (be - seg) : v2OptSegCap;
        immutable size_t segInit = segLimit + 2 * limNice + 16;
        ws.slotPrice[1 .. segInit] = [uint.max, uint.max];
        immutable uint initPrice = pr.litLenPrice(pending);
        ws.slotPrice[0] = [initPrice, uint.max];
        ws.slots[0][0] = V2OptSlot(initPrice, 0, 0, false,
            nSeq > 0, pending, 0, 0, 0, 0, outReps[0]);
        ws.slots[0][1] = V2OptSlot.init;
        ws.expandedReps[0][0] = outReps;

        size_t reach = 0;
        size_t endNode = 0;
        ubyte endSlot = 0;
        uint tailLen = 0;
        uint tailOff = 0;
        bool tailHadPendingLit = false;

        void relax(
            size_t j,
            uint price,
            size_t prevPos,
            ubyte prevSlot,
            bool seqLitNz,
            bool hadMatch,
            uint litLen,
            uint mlen,
            uint mlen2,
            uint off,
            ubyte ofC,
            uint rep0Hint)
        {
            pragma(inline, true);
            immutable uint[2] sp = ws.slotPrice[j];
            if (!twoArrival)
            {
                if (price >= sp[0])
                    return;
                ws.slotPrice[j][0] = price;
                ws.slots[j][0] = V2OptSlot(price, cast(uint) prevPos, prevSlot,
                    seqLitNz, hadMatch, litLen, mlen, mlen2, off, ofC, rep0Hint);
                if (j > reach)
                    reach = j;
                return;
            }

            if (price >= sp[0] && price >= sp[1])
                return;

            V2OptSlot cand = V2OptSlot(price, cast(uint) prevPos, prevSlot,
                seqLitNz, hadMatch, litLen, mlen, mlen2, off, ofC, rep0Hint);
            if (price < sp[0])
            {
                if (sp[0] != uint.max && rep0Hint != ws.slots[j][0].rep0Hint)
                {
                    ws.slotPrice[j][1] = sp[0];
                    ws.slots[j][1] = ws.slots[j][0];
                }
                ws.slotPrice[j][0] = price;
                ws.slots[j][0] = cand;
            }
            else if (rep0Hint != ws.slots[j][0].rep0Hint && price < sp[1])
            {
                ws.slotPrice[j][1] = price;
                ws.slots[j][1] = cand;
            }
            if (j > reach)
                reach = j;
        }

        for (size_t i = 0;; ++i)
        {
            immutable size_t cur = seg + i;
            if (i > 0 && (i >= reach || i >= segLimit || cur >= be))
            {
                endNode = i;
                endSlot = 0;
                break;
            }

            uint longPrice = uint.max;
            uint longLen = 0;
            uint longOff = 0;
            ubyte longSlot = 0;

            immutable uint numSlots = twoArrival ? 2u : 1u;
            foreach (ubyte sIdx; 0 .. cast(ubyte) numSlots)
            {
                immutable uint nodePrice = ws.slotPrice[i][sIdx];
                if (nodePrice == uint.max)
                    continue;
                if (sIdx == 1 && nodePrice >= ws.slotPrice[i][0] + 7u * zphPriceOne)
                    continue;
                immutable auto node = ws.slots[i][sIdx];

                if (i > 0)
                    materializeReps(node,
                        ws.expandedReps[node.prevPos][node.prevSlot],
                        ws.expandedReps[i][sIdx]);
                const uint[7] curReps = ws.expandedReps[i][sIdx];

                // 1. Literal step (i -> i + 1)
                {
                    immutable bool isFirst = (node.litLen == 0) && node.hadMatch;
                    immutable uint lSym = useLitCache
                        ? ws.litCostCache[cur - bs]
                        : pr.literalPrice(data, cur, curReps[0], isFirst);
                    immutable uint lCost = pr.litLenPrice(node.litLen + 1)
                        - pr.litLenPrice(node.litLen) + lSym;
                    relax(i + 1, node.price + lCost, i, sIdx, false,
                        node.hadMatch, node.litLen + 1, 0, 0, 0, 0, curReps[0]);
                }

                immutable size_t maxLen = be - cur;
                immutable bool litNz = node.litLen > 0;
                immutable uint lit0Base = node.price + pr.litLenPrice(0);
                immutable size_t maxHist = cur < window ? cur : window;

                void probeCompound(size_t basePos, uint firstLen, uint d,
                    ubyte firstOfC, uint firstTotalPrice)
                {
                    pragma(inline, true);
                    if (!tryMatchLitRep0 || d == 0 || d > window)
                        return;
                    immutable size_t afterLit = basePos + firstLen + 1;
                    if (afterLit + 2 > be)
                        return;
                    if (data[afterLit - d] != data[afterLit]
                        || data[afterLit - d + 1] != data[afterLit + 1])
                        return;
                    immutable size_t lim2 = be - afterLit < niceLen
                        ? (be - afterLit)
                        : niceLen;
                    immutable uint len2 = 2 + zphCommonLen(data,
                        afterLit - d + 2, afterLit + 2, lim2 - 2);
                    if (len2 >= 2 && firstLen + 1 + len2 <= maxLen
                        && i + firstLen + 1 + len2 < ws.slots.length)
                    {
                        immutable uint b2 = v2BucketByLen[len2 <= v2MlFastMax ? len2 : v2MlFastMax];
                        immutable uint midLitPrice = pr.literalPrice(data,
                            basePos + firstLen, d, true);
                        immutable uint seq2Price = pr.litLenPrice(1)
                            + midLitPrice + pr.mlPrice(true, len2)
                            + pr.ofPrice(0, 0, b2);
                        relax(i + firstLen + 1 + len2, firstTotalPrice + seq2Price,
                            i, sIdx, litNz, true, 0, firstLen, len2, d, firstOfC, d);
                    }
                }

                // 2. Probe 7 repeat offsets (deduplicated during probing only)
                uint[7] probedDists = void;
                uint nProbed = 0;
                foreach (ubyte k; 0 .. cast(ubyte) zphV2NumReps)
                {
                    immutable uint d = (!litNz && k == 6)
                        ? (curReps[0] > 1 ? curReps[0] - 1 : 1)
                        : (litNz ? curReps[k] : (k < 6 ? curReps[k + 1] : 0));
                    if (d == 0 || d > maxHist)
                        continue;
                    bool dup = false;
                    foreach (q; 0 .. nProbed)
                    {
                        if (probedDists[q] == d)
                        {
                            dup = true;
                            break;
                        }
                    }
                    if (dup)
                        continue;
                    probedDists[nProbed++] = d;

                    immutable uint minL = (k == 0 && litNz) ? 1u : 2u;
                    if (maxLen < minL || data[cur - d] != data[cur])
                        continue;
                    immutable size_t repLim = niceLen < maxLen ? niceLen : maxLen;
                    immutable uint len = zphCommonLen(data, cur - d, cur, repLim);
                    if (len < minL)
                        continue;

                    if (len >= effSuf)
                    {
                        uint fullLen = len;
                        if (maxLen > fullLen)
                            fullLen += zphCommonLen(data, cur - d + fullLen,
                                cur + fullLen, maxLen - fullLen);
                        immutable uint mb = fullLen <= v2MlFastMax
                            ? v2BucketByLen[fullLen]
                            : v2OfBucket(v2MlCodeOf(fullLen - 1));
                        immutable uint tot = lit0Base + pr.mlPrice(litNz, fullLen)
                            + pr.ofPrice(k, 0, mb);
                        if (fullLen > longLen || (fullLen == longLen && tot < longPrice))
                        {
                            longLen = fullLen;
                            longOff = d;
                            longPrice = tot;
                            longSlot = sIdx;
                        }
                        continue;
                    }

                    immutable uint capRepL = (sIdx == 0) ? (k == 0 ? 24u : 12u) : 8u;
                    immutable uint limL = len < capRepL ? len : capRepL;
                    foreach (uint l; minL .. limL + 1)
                    {
                        immutable uint tot = lit0Base + pr.mlPrice(litNz, l)
                            + pr.of[v2BucketByLen[l]][k];
                        relax(i + l, tot, i, sIdx, litNz, true, 0, l, 0, d, k, d);
                        if (sIdx == 0 && l == len)
                            probeCompound(cur, l, d, k, tot);
                    }
                    if (len > capRepL)
                    {
                        if (sIdx == 0 && k == 0 && len - 1 > capRepL)
                        {
                            immutable uint l1 = len - 1;
                            immutable uint mb1 = l1 <= v2MlFastMax
                                ? v2BucketByLen[l1]
                                : v2OfBucket(v2MlCodeOf(l1 - 1));
                            relax(i + l1, lit0Base + pr.mlPrice(litNz, l1)
                                + pr.of[mb1][k], i, sIdx, litNz, true, 0, l1, 0, d, k, d);
                        }
                        immutable uint mb = len <= v2MlFastMax
                            ? v2BucketByLen[len]
                            : v2OfBucket(v2MlCodeOf(len - 1));
                        immutable uint tot = lit0Base + pr.mlPrice(litNz, len)
                            + pr.of[mb][k];
                        relax(i + len, tot, i, sIdx, litNz, true, 0, len, 0, d, k, d);
                        if (sIdx == 0)
                            probeCompound(cur, len, d, k, tot);
                    }
                }

                // 3. Tree matches
                const ms = mList[mStart[cur - bs] .. mStart[cur - bs + 1]];
                uint prevL = 1;
                foreach (mi, m; ms)
                {
                    immutable uint len = m.len < maxLen ? m.len : cast(uint) maxLen;
                    if (len <= prevL || m.dist == 0 || m.dist > maxHist)
                        continue;

                    uint ofx = 0;
                    immutable ubyte ofC = cast(ubyte) mapDistToV2OffCode(
                        curReps, litNz, m.dist, ofx);

                    immutable uint ofExtraP = ofC < 7 ? 0u
                        : ((v2OffBitsTable[ofC] < 4)
                            ? v2OffBitsTable[ofC] * zphPriceOne
                            : (v2OffBitsTable[ofC] - 4u) * zphPriceOne
                                + pr.al[ofx & 15u]);
                    immutable uint lit0Extra = lit0Base + ofExtraP;

                    if (len >= effSuf)
                    {
                        uint fullLen = len;
                        if (maxLen > fullLen)
                            fullLen += zphCommonLen(data, cur - m.dist + fullLen,
                                cur + fullLen, maxLen - fullLen);
                        immutable uint mb = fullLen <= v2MlFastMax
                            ? v2BucketByLen[fullLen]
                            : v2OfBucket(v2MlCodeOf(fullLen - 1));
                        immutable uint tot = lit0Extra + pr.mlPrice(litNz, fullLen)
                            + pr.of[mb][ofC];
                        if (fullLen > longLen || (fullLen == longLen && tot < longPrice))
                        {
                            longLen = fullLen;
                            longOff = m.dist;
                            longPrice = tot;
                            longSlot = sIdx;
                        }
                        break;
                    }

                    immutable bool probeTree = sIdx == 0;
                    immutable uint maxTreeLim = (sIdx == 0 || blkLen <= 2048) ? 24u : 8u;
                    immutable uint capTreeL = len < maxTreeLim ? len : maxTreeLim;
                    if (prevL < capTreeL)
                    {
                        uint l = prevL + 1;
                        while (l <= capTreeL)
                        {
                            immutable uint tot = lit0Extra + pr.mlPrice(litNz, l)
                                + pr.of[v2BucketByLen[l]][ofC];
                            relax(i + l, tot, i, sIdx, litNz, true, 0, l, 0,
                                m.dist, ofC, m.dist);
                            if (probeTree && l == len)
                                probeCompound(cur, l, m.dist, ofC, tot);
                            l += (blkLen > 2048 && l >= 12) ? 2u : 1u;
                        }
                    }
                    if (len > capTreeL)
                    {
                        immutable uint mb = len <= v2MlFastMax
                            ? v2BucketByLen[len]
                            : v2OfBucket(v2MlCodeOf(len - 1));
                        immutable uint tot = lit0Extra + pr.mlPrice(litNz, len)
                            + pr.of[mb][ofC];
                        relax(i + len, tot, i, sIdx, litNz, true, 0, len, 0,
                            m.dist, ofC, m.dist);
                        if (probeTree)
                            probeCompound(cur, len, m.dist, ofC, tot);
                    }
                    prevL = len;
                }
            }

            if (longLen > 0)
            {
                tailLen = longLen;
                tailOff = longOff;
                tailHadPendingLit = ws.slots[i][longSlot].litLen > 0;
                endNode = i;
                endSlot = longSlot;
                break;
            }
        }

        // Backtrack chosen DP edges along `(prevPos, prevSlot)`.
        size_t ne = 0;
        uint bp = cast(uint) endNode;
        ubyte bsIdx = endSlot;
        while (bp > 0)
        {
            immutable auto sl = ws.slots[bp][bsIdx];
            ws.edgePos[ne] = bp;
            ws.edgeSlot[ne] = bsIdx;
            ++ne;
            bp = sl.prevPos;
            bsIdx = sl.prevSlot;
        }

        foreach_reverse (ei; 0 .. ne)
        {
            immutable auto nd = ws.slots[ws.edgePos[ei]][ws.edgeSlot[ei]];
            if (nd.mlen == 0)
            {
                ++pending;
                continue;
            }
            uint ofx = 0;
            immutable uint ofC = mapDistToV2OffCode(outReps, pending > 0,
                nd.off, ofx);
            v2UpdateReps(outReps, pending, ofC, ofx);
            appendSeq(nSeq, V2EncSeq(pending, nd.mlen, nd.off));
            pending = 0;

            if (nd.mlen2 > 0)
            {
                uint ofx2 = 0;
                immutable uint ofC2 = mapDistToV2OffCode(outReps, true,
                    nd.off, ofx2);
                v2UpdateReps(outReps, 1, ofC2, ofx2);
                appendSeq(nSeq, V2EncSeq(1, nd.mlen2, nd.off));
            }
        }

        if (tailLen > 0)
        {
            uint ofx = 0;
            immutable uint ofC = mapDistToV2OffCode(outReps, pending > 0,
                tailOff, ofx);
            v2UpdateReps(outReps, pending, ofC, ofx);
            appendSeq(nSeq, V2EncSeq(pending, tailLen, tailOff));
            pending = 0;
        }

        seg += endNode + tailLen;
    }

    return nSeq;
}

@safe unittest
{
    import zipd.compressor.zph_v2_format : zphV2InitialReps;

    // 1. Fast-bypass differentiates incompressible LCG data vs structured text
    ubyte[16_384] noise = void;
    uint rng = 0x1357_2468u;
    foreach (ref b; noise)
    {
        rng = rng * 1664525u + 1013904223u;
        b = cast(ubyte)(rng >> 24);
    }
    assert(isV2BlockIncompressible(noise[]));

    ubyte[16_384] text = void;
    foreach (i, ref b; text)
        b = cast(ubyte)('A' + (i % 13));
    assert(!isV2BlockIncompressible(text[]));

    // 2. Adaptive block splitting across mixed [32K text | 32K x86 calls | 32K noise]
    ubyte[] mixed = new ubyte[98_304];
    mixed[0 .. 32_768] = text[0 .. 16_384] ~ text[0 .. 16_384];
    for (size_t i = 0; i < 32_768; i += 24)
    {
        if (i + 5 <= 32_768)
        {
            mixed[32_768 + i] = 0xE8;
            immutable uint rel = cast(uint)(0x100u - cast(int)(32_768 + i + 5));
            mixed[32_768 + i + 1] = cast(ubyte)(rel & 0xFF);
            mixed[32_768 + i + 2] = cast(ubyte)((rel >> 8) & 0xFF);
            mixed[32_768 + i + 3] = cast(ubyte)((rel >> 16) & 0xFF);
            mixed[32_768 + i + 4] = cast(ubyte)((rel >> 24) & 0xFF);
        }
        foreach (j; 5 .. 24)
            if (i + j < 32_768)
                mixed[32_768 + i + j] = cast(ubyte)(j * 3);
    }
    mixed[65_536 .. 98_304] = noise[0 .. 16_384] ~ noise[0 .. 16_384];

    auto spans = planV2BlockSplits(mixed, 1 << 20, 65_536, true, -1, -1);
    assert(spans.length >= 3);
    size_t covered = 0;
    foreach (idx, sp; spans)
    {
        assert(sp.start == covered && sp.end > sp.start);
        assert(sp.end - sp.start <= (1 << 20));
        if (sp.start == 65_536)
            assert(sp.syncPoint);
        covered = sp.end;
    }
    assert(covered == mixed.length);

    // 3. V2BinTree detects 2-byte, 3-byte, and > niceLen long matches cleanly
    ubyte[] btData = new ubyte[4096];
    btData[0 .. 16] = cast(const(ubyte)[]) "ABXYZ1234567890!";
    btData[20 .. 22] = cast(const(ubyte)[]) "AB"; // 2-byte head2 hit (dist = 20 <= 2048)
    btData[40 .. 43] = cast(const(ubyte)[]) "XYZ"; // 3-byte head3 hit (dist = 38 <= 65536)
    btData[100 .. 500] = 0x77; // long RLE > niceLen = 32
    V2BinTree bt;
    uint[] h, h2, h3, s;
    uint[] mStart;
    V2Match[] mList;
    bt.setup(btData.length, 14, 14, 32, h, h2, h3, s);
    collectV2BlockMatches(bt, btData, 0, btData.length, 32, h, h2, h3, s, mStart, mList);

    bool saw2 = false;
    bool saw3 = false;
    bool sawLong = false;
    foreach (m; mList[mStart[20] .. mStart[21]])
    {
        assert(btData[20 .. 20 + m.len] == btData[20 - m.dist .. 20 - m.dist + m.len]);
        if (m.len == 2 && m.dist == 20)
            saw2 = true;
    }
    foreach (m; mList[mStart[40] .. mStart[41]])
    {
        assert(btData[40 .. 40 + m.len] == btData[40 - m.dist .. 40 - m.dist + m.len]);
        if (m.len == 3 && m.dist == 38)
            saw3 = true;
    }
    foreach (m; mList[mStart[101] .. mStart[102]])
    {
        assert(btData[101 .. 101 + m.len] == btData[101 - m.dist .. 101 - m.dist + m.len]);
        if (m.len >= 32)
            sawLong = true;
    }
    assert(saw2 && saw3 && sawLong);

    // 4. OptimalParser v2 (both 1-arrival & 2-arrival + match+1lit+rep0) replay integrity
    ubyte[] logPattern = new ubyte[4096];
    static immutable string rowA = "INFO worker-01 status=OK lat=12ms req=/api/v1/items\n";
    static immutable string rowB = "INFO worker-02 status=OK lat=19ms req=/api/v1/items\n";
    size_t wp = 0;
    uint patIdx = 0;
    while (wp < logPattern.length)
    {
        string r = (patIdx++ & 1) ? rowA : rowB;
        immutable size_t cp = wp + r.length <= logPattern.length
            ? r.length
            : logPattern.length - wp;
        logPattern[wp .. wp + cp] = cast(const(ubyte)[]) r[0 .. cp];
        wp += cp;
    }
    bt.setup(logPattern.length, 14, 14, 64, h, h2, h3, s);
    collectV2BlockMatches(bt, logPattern, 0, logPattern.length, 128,
        h, h2, h3, s, mStart, mList);

    V2OptWorkspace ws;
    V2Prices pr;
    pr.defaults(logPattern);
    V2EncSeq[] optSeqs;
    uint[7] endReps = void;
    immutable size_t optN = optimalParseV2(ws, pr, logPattern, 0,
        logPattern.length, mStart, mList, zphV2InitialReps, endReps, optSeqs,
        128, 1 << 14, true, true);
    assert(optN > 0);
    // Exact byte + reps verification
    uint[7] replayReps = zphV2InitialReps;
    size_t verifyP = 0;
    foreach (sq; optSeqs[0 .. optN])
    {
        verifyP += sq.litLen;
        assert(sq.offset >= 1 && sq.offset <= verifyP);
        assert(logPattern[verifyP .. verifyP + sq.matchLen]
            == logPattern[verifyP - sq.offset .. verifyP - sq.offset + sq.matchLen]);
        uint ofx = 0;
        immutable uint ofC = mapDistToV2OffCode(replayReps, sq.litLen > 0,
            sq.offset, ofx);
        v2UpdateReps(replayReps, sq.litLen, ofC, ofx);
        verifyP += sq.matchLen;
    }
    assert(verifyP <= logPattern.length);
    assert(replayReps == endReps);
}

@safe unittest
{
    // Regression: many short blocks over one shared tree. Truncating tree
    // comparisons at each block end used to break node ordering and later
    // emit matches whose bytes differ.
    auto data = new ubyte[200_000];
    uint x = 0x2545F491u;
    foreach (ref b; data)
    {
        x = x * 1664525u + 1013904223u;
        b = cast(ubyte)('a' + (x >> 16) % 3);
    }

    V2BinTree bt;
    uint[] h, h2, h3, s, mStart;
    V2Match[] mList;
    bt.setup(data.length, 14, 18, 24, h, h2, h3, s);
    for (size_t bs = 0; bs < data.length; bs += 997)
    {
        immutable size_t be = bs + 997 < data.length ? bs + 997 : data.length;
        collectV2BlockMatches(bt, data, bs, be, 64, h, h2, h3, s, mStart, mList);
        foreach (pos; bs .. be)
        {
            foreach (m; mList[mStart[pos - bs] .. mStart[pos - bs + 1]])
            {
                assert(m.dist > 0 && m.dist <= pos && pos + m.len <= be);
                assert(data[pos .. pos + m.len]
                    == data[pos - m.dist .. pos - m.dist + m.len]);
            }
        }
    }
}
