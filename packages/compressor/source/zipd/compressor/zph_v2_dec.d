/**
 * Full ZPH v2 frame decoder and metadata inspector (`ZPH_V2_SPEC.md` §§2–8).
 *
 * Supports frame headers (streaming & contentSize, XXH64 checksums),
 * deterministic syncPoint state resets, pre-filters (BCJ x86-64, BCJ ARM64,
 * Delta-1/2/4/8), all literal transforms/contexts (raw, rle, 4-way batch,
 * pos4, batchO1 pre-baked LUT, subAll, subFirst, 1-state inlineO1/inlineRef),
 * and 4-way batch sequence decoding (LL, ML with mlCtx, OF with ofCtx,
 * optional Align nibbles, forward 64-bit ExtraBits, and 7 repeat offsets).
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_v2_dec;

import zipd.compressor.errors : ErrorInfo, ErrorKind, Result, failure,
    noError, success;
import zipd.compressor.xxhash : Xxh64;
import zipd.compressor.zph_extrabits : ExtraBitsReader;
import zipd.compressor.zph_format : getVarint, zphMagic;
import zipd.compressor.zph_table : load32LE, zphMaxLog;
import zipd.compressor.zph_tans : Tans1DecState, TansDecTable,
    bakeTansO1CtxMap, readAndBuildTansFamilyTables,
    readAndBuildTansSingleTable, rebakeTansO1CtxMap, tansDecodeCtxWithTable,
    tansDecodeO1WithTable, tansDecodeWithTable;
import zipd.compressor.zph_v2_filters : applyV2FilterDecode;
import zipd.compressor.zph_v2_format : ZphV2AlignMode, ZphV2BlockType,
    ZphV2Filter, ZphV2LitCoding, ZphV2LitContext, ZphV2LitTransform,
    ZphV2SeqMode, readV2CtxMap, unpackV2BlockHeader, v2Copy16At,
    v2CopyMatchWild,
    v2LenBaseTable, v2LenBitsTable, v2MlBaseTable, v2MlBitsTable, v2OfBucket,
    v2OffBaseTable, v2OffBitsTable, v2UpdateReps, zphV2AlignSymbols,
    zphV2AlignThreshold, zphV2BlockMax, zphV2FlagChecksum,
    zphV2FlagContentSize, zphV2FlagsReservedMask, zphV2InitialReps,
    zphV2LenSymbols, zphV2MaxWindowLog, zphV2MinWindowLog, zphV2MlSymbols,
    zphV2NumReps, zphV2OffSymbols, zphV2Version;

@safe:

/// Streaming output sink invoked once per decoded block in uncompressed order.
alias ZphV2Sink = bool delegate(scope const(ubyte)[]) @safe;

/// Parsed ZPH v2 frame header.
struct ZphV2FrameHeader
{
    bool hasChecksum;
    bool hasContentSize;
    uint windowLog;
    ulong contentSize;
    size_t headerBytes;
}

/// Result returned by `zphV2Decode` and `zphV2DecodeToSink`.
struct ZphV2DecodeResult
{
    size_t consumed;
    ulong produced;
    ulong frames;
}

/// Summary collected by `zphV2InspectFrame` for one v2 frame.
struct ZphV2InspectResult
{
    ulong blocks;
    ulong rawBlocks;
    ulong rleBlocks;
    ulong contentSize;
    bool hasChecksum;
    uint windowLog;
}

private enum size_t v2WindowSlack = 64;

private ErrorInfo corrupt(string msg) pure nothrow @nogc
{
    return ErrorInfo(ErrorKind.corruptInput, msg);
}

package ulong load64LE(scope const(ubyte)[] s, size_t at) pure nothrow @nogc
{
    immutable ulong lo = load32LE(s, at);
    immutable ulong hi = load32LE(s, at + 4);
    return lo | (hi << 32);
}

/// Sliding LZ history buffer retaining `window` bytes behind `pos`.
/// Stored always in LZ space (prior to inverse pre-filter).
struct ZphV2Window
{
    ubyte[] buf;
    size_t pos;
    size_t window;
    size_t cap;
    size_t initialHint;

    /// Initialize window capacity bounds for a new frame.
    void beginFrame(uint windowLog, bool hasContentSize, ulong contentSize,
        size_t compBytesHint = 0) pure nothrow
    {
        window = cast(size_t) 1uL << windowLog;
        pos = 0;

        immutable size_t stepCap = window >= (16u << 20)
            ? (16u << 20)
            : (window >= (4u << 20) ? (4u << 20) : 2 * zphV2BlockMax);
        ulong maxNeed = cast(ulong) window + stepCap + v2WindowSlack;
        if (hasContentSize && contentSize + v2WindowSlack < maxNeed)
            maxNeed = contentSize + v2WindowSlack;
        cap = cast(size_t) maxNeed;

        // Bound initial pre-allocation safely by compressed frame bytes * 16.
        size_t hint = compBytesHint > 0 ? compBytesHint * 16 : (16u << 20);
        if (hint < (4u << 20))
            hint = 4u << 20;
        if (hint > cap)
            hint = cap;
        initialHint = hint;
    }

    /// Ensure room for `n` LZ output bytes plus `v2WindowSlack`, preserving
    /// up to `window` recent history bytes immediately before `pos`.
    void prepare(size_t n) pure nothrow
    {
        if (pos + n + v2WindowSlack <= buf.length)
            return;

        if (buf.length < cap)
        {
            size_t want = void;
            if (buf.length == 0)
            {
                if (cap <= (16u << 20))
                {
                    want = cap;
                }
                else
                {
                    immutable size_t minStart = n + v2WindowSlack < 2 * zphV2BlockMax
                        ? 2 * zphV2BlockMax
                        : n + v2WindowSlack;
                    want = initialHint > minStart ? initialHint : minStart;
                    if (want > cap)
                        want = cap;
                }
            }
            else
            {
                want = buf.length * 2;
            }
            if (want < pos + n + v2WindowSlack)
                want = pos + n + v2WindowSlack;
            if (want > cap)
                want = cap > pos + n + v2WindowSlack ? cap : pos + n + v2WindowSlack;

            auto bigger = new ubyte[want];
            if (pos > 0)
                bigger[0 .. pos] = buf[0 .. pos];
            buf = bigger;
            return;
        }

        immutable size_t keep = pos < window ? pos : window;
        immutable size_t dist = pos - keep;
        for (size_t i = 0; i < keep && dist > 0;)
        {
            immutable size_t step = (keep - i < dist) ? (keep - i) : dist;
            buf[i .. i + step] = buf[i + dist .. i + dist + step];
            i += step;
        }
        pos = keep;
    }
}

/// Reusable per-frame decoder state (tANS tables, context maps, and scratch buffers).
struct ZphV2DecState
{
    uint[zphV2NumReps] reps = zphV2InitialReps;

    bool hasLitTable;
    ZphV2LitContext litContext;
    uint litTableKLog;
    TansDecTable litDt;
    ubyte litRleMask;
    ubyte[8] litRleSyms;

    bool hasFirstTable;
    TansDecTable firstDt;

    bool hasCtxMap;
    uint ctxKLog;
    ubyte[256] ctxMap;

    bool hasLlTable;
    TansDecTable llDt;

    bool hasMlTable;
    bool mlTableCtx;
    TansDecTable mlDt;

    bool hasOfTable;
    bool ofTableCtx;
    TansDecTable ofDt;

    bool hasAlignTable;
    TansDecTable alDt;

    // Reusable per-block scratch buffers (at most zphV2BlockMax bytes each).
    ubyte[] litBuf;
    ubyte[] firstBuf;
    ubyte[][4] litBuckets;
    ubyte[] llCodes;
    ubyte[] mlCodes;
    ubyte[] ofCodes;
    ubyte[] alNibbles;
    ubyte[] seqCtxBuf;
    ubyte[] filterBuf;

    /// Clear repeat offsets, tables, and context map (preserving scratch allocations).
    void resetSyncPoint() pure nothrow @nogc
    {
        reps = zphV2InitialReps;
        hasLitTable = false;
        litContext = ZphV2LitContext.order0;
        litTableKLog = 0;
        litRleMask = 0;
        litRleSyms[] = 0;
        hasFirstTable = false;
        hasCtxMap = false;
        ctxKLog = 0;
        hasLlTable = false;
        hasMlTable = false;
        mlTableCtx = false;
        hasOfTable = false;
        ofTableCtx = false;
        hasAlignTable = false;
    }

    /// Reset all frame state for a brand new frame.
    void resetFrame() pure nothrow @nogc
    {
        resetSyncPoint();
    }
}

private void ensureBuf(ref ubyte[] buf, size_t need) pure nothrow
{
    if (buf.length < need)
        buf = new ubyte[need];
}

/// Parse and strictly validate a ZPH v2 frame header at `src[at .. $]`.
ErrorInfo parseV2FrameHeader(
    scope const(ubyte)[] src,
    size_t at,
    out ZphV2FrameHeader h) pure nothrow @nogc
{
    h = ZphV2FrameHeader.init;
    if (src.length - at < 7)
        return corrupt("truncated zph v2 frame header");
    if (src[at .. at + 4] != zphMagic[])
        return corrupt("bad zph v2 magic");
    if (src[at + 4] != zphV2Version)
        return ErrorInfo(ErrorKind.unsupported, "unsupported zph version");

    immutable ubyte flags = src[at + 5];
    if ((flags & zphV2FlagsReservedMask) != 0)
        return corrupt("reserved flags in zph v2 header");

    immutable uint wLog = src[at + 6];
    if (wLog < zphV2MinWindowLog || wLog > zphV2MaxWindowLog)
        return corrupt("invalid zph v2 windowLog");

    h.hasChecksum = (flags & zphV2FlagChecksum) != 0;
    h.hasContentSize = (flags & zphV2FlagContentSize) != 0;
    h.windowLog = wLog;

    size_t p = at + 7;
    if (h.hasContentSize)
    {
        if (!getVarint(src, p, h.contentSize))
            return corrupt("truncated zph v2 contentSize");
    }
    h.headerBytes = p - at;
    return noError;
}

private ErrorInfo decodeSingleTansStream(
    scope const(ubyte)[] blk,
    ref size_t p,
    size_t count,
    ref const(TansDecTable) dt,
    uint tableIdx,
    scope ubyte[] dst,
    uint maxSym) pure nothrow @nogc
{
    ulong streamSize64 = 0;
    if (!getVarint(blk, p, streamSize64) || streamSize64 == 0
        || streamSize64 > blk.length - p)
        return corrupt("bad zph v2 tANS stream length");
    immutable size_t streamSize = cast(size_t) streamSize64;
    scope const(ubyte)[] stream = blk[p .. p + streamSize];
    auto decRes = tansDecodeWithTable(stream, count, dt, dst[0 .. count], tableIdx);
    if (!decRes.ok)
        return decRes.error;
    if (decRes.value != count)
        return corrupt("unconsumed bytes in zph v2 tANS stream");
    p += streamSize;
    return noError;
}

private ErrorInfo decodeCtxTansStream(
    scope const(ubyte)[] blk,
    ref size_t p,
    size_t count,
    scope const(ubyte)[] ctx,
    ref const(TansDecTable) dt,
    scope ubyte[] dst,
    uint maxSym) pure nothrow @nogc
{
    ulong streamSize64 = 0;
    if (!getVarint(blk, p, streamSize64) || streamSize64 == 0
        || streamSize64 > blk.length - p)
        return corrupt("bad zph v2 ctx tANS stream length");
    immutable size_t streamSize = cast(size_t) streamSize64;
    scope const(ubyte)[] stream = blk[p .. p + streamSize];
    auto decRes = tansDecodeCtxWithTable(stream, ctx[0 .. count], dt, dst[0 .. count]);
    if (!decRes.ok)
        return decRes.error;
    if (decRes.value != count)
        return corrupt("unconsumed bytes in zph v2 ctx tANS stream");
    p += streamSize;
    return noError;
}

private ErrorInfo decodeO1TansStream(
    scope const(ubyte)[] blk,
    ref size_t p,
    size_t count,
    ref const(TansDecTable) dt,
    scope ubyte[] dst) pure nothrow @nogc
{
    ulong streamSize64 = 0;
    if (!getVarint(blk, p, streamSize64) || streamSize64 == 0
        || streamSize64 > blk.length - p)
        return corrupt("bad zph v2 O1 tANS stream length");
    immutable size_t streamSize = cast(size_t) streamSize64;
    scope const(ubyte)[] stream = blk[p .. p + streamSize];
    auto decRes = tansDecodeO1WithTable(stream, count, dt, dst[0 .. count]);
    if (!decRes.ok)
        return decRes.error;
    if (decRes.value != count)
        return corrupt("unconsumed bytes in zph v2 O1 tANS stream");
    p += streamSize;
    return noError;
}

private struct ParsedLiterals
{
    ZphV2LitCoding coding;
    ZphV2LitTransform transform;
    ZphV2LitContext context;
    size_t nLit;
    size_t nFirstLit;
    size_t nContLit;
    bool contIsRaw;
    size_t contRawOff;
    size_t contRawLen;
    bool contIsRle;
    ubyte contRleByte;
    size_t[4] bucketCounts;
    bool isInline;
    size_t inlineStreamOff;
    size_t inlineStreamLen;
}

private ErrorInfo decodeV2FirstLits(
    scope const(ubyte)[] blk,
    ref size_t p,
    size_t nFirstLit,
    ref ZphV2DecState st) pure nothrow
{
    if (nFirstLit == 0)
        return noError;
    if (p >= blk.length)
        return corrupt("truncated firstLits mode");
    immutable ubyte firstHdr = blk[p++];
    if ((firstHdr & 0xFC) != 0)
        return corrupt("reserved bits set in firstLits mode");
    immutable auto fCoding = cast(ZphV2LitCoding)(firstHdr & 0x03);

    ensureBuf(st.firstBuf, nFirstLit);
    if (fCoding == ZphV2LitCoding.raw)
    {
        if (blk.length - p < nFirstLit)
            return corrupt("truncated raw firstLits");
        st.firstBuf[0 .. nFirstLit] = blk[p .. p + nFirstLit];
        p += nFirstLit;
        return noError;
    }
    if (fCoding == ZphV2LitCoding.rle)
    {
        if (p >= blk.length)
            return corrupt("truncated RLE firstLits");
        st.firstBuf[0 .. nFirstLit] = blk[p++];
        return noError;
    }
    if (fCoding == ZphV2LitCoding.tans)
    {
        size_t tdLen = 0;
        auto tErr = readAndBuildTansSingleTable(blk[p .. $], 256, zphMaxLog,
            st.firstDt, tdLen);
        if (!tErr.ok)
            return tErr;
        p += tdLen;
        st.hasFirstTable = true;
    }
    else
    {
        if (!st.hasFirstTable)
            return corrupt("firstLits repeat without prior tANS table");
    }
    return decodeSingleTansStream(blk, p, nFirstLit, st.firstDt, 0,
        st.firstBuf, 256);
}

private ErrorInfo decodeV2LiteralsSection(
    scope const(ubyte)[] blk,
    ref size_t p,
    size_t nLit,
    size_t nSeq,
    ref ZphV2DecState st,
    out ParsedLiterals pl) pure nothrow
{
    pl = ParsedLiterals.init;
    pl.nLit = nLit;
    if (nLit == 0)
        return noError;

    if (p >= blk.length)
        return corrupt("truncated litMode");
    immutable ubyte lm = blk[p++];
    immutable auto coding = cast(ZphV2LitCoding)(lm & 0x03);
    immutable uint trBits = (lm >> 2) & 0x03;
    immutable uint ctxBits = (lm >> 4) & 0x07;
    immutable bool reuseMap = (lm & 0x80) != 0;

    if (trBits == 3 || ctxBits > ZphV2LitContext.inlineRef)
        return corrupt("reserved litMode transform or context");

    immutable auto transform = cast(ZphV2LitTransform) trBits;
    immutable auto context = cast(ZphV2LitContext) ctxBits;
    immutable bool isO1Ctx = context == ZphV2LitContext.batchO1
        || context == ZphV2LitContext.inlineO1;

    if (reuseMap && !isO1Ctx)
        return corrupt("reuseMap set on non-O1 literal context");
    if (transform == ZphV2LitTransform.subFirst && context > ZphV2LitContext.batchO1)
        return corrupt("subFirst cannot use inline literal context");

    pl.coding = coding;
    pl.transform = transform;
    pl.context = context;

    if (transform == ZphV2LitTransform.subFirst)
    {
        ulong nFirst64 = 0;
        if (!getVarint(blk, p, nFirst64) || nFirst64 > nLit)
            return corrupt("invalid nFirstLit");
        pl.nFirstLit = cast(size_t) nFirst64;
        if (nSeq == 0 && pl.nFirstLit != 0)
            return corrupt("nFirstLit non-zero when nSeq == 0");

        auto fErr = decodeV2FirstLits(blk, p, pl.nFirstLit, st);
        if (!fErr.ok)
            return fErr;
    }

    pl.nContLit = nLit - pl.nFirstLit;
    if (pl.nContLit == 0)
    {
        if (coding != ZphV2LitCoding.raw || context != ZphV2LitContext.order0
            || reuseMap)
            return corrupt("non-canonical litMode for empty contLits");
        pl.contIsRaw = true;
        return noError;
    }

    if ((coding == ZphV2LitCoding.raw || coding == ZphV2LitCoding.rle)
        && context != ZphV2LitContext.order0)
        return corrupt("raw/rle literals require order0 context");

    if (coding == ZphV2LitCoding.raw)
    {
        if (blk.length - p < pl.nContLit)
            return corrupt("truncated raw literals");
        pl.contIsRaw = true;
        pl.contRawOff = p;
        pl.contRawLen = pl.nContLit;
        p += pl.nContLit;
        return noError;
    }

    if (coding == ZphV2LitCoding.rle)
    {
        if (p >= blk.length)
            return corrupt("truncated RLE literal byte");
        pl.contIsRle = true;
        pl.contRleByte = blk[p++];
        return noError;
    }

    // tANS or repeat literals
    uint kLog = 0;
    if (isO1Ctx)
    {
        if (!reuseMap)
        {
            auto cmRes = readV2CtxMap(blk[p .. $], kLog, st.ctxMap[]);
            if (!cmRes.ok)
                return cmRes.error;
            p += cmRes.value;
            st.ctxKLog = kLog;
            st.hasCtxMap = true;
        }
        else
        {
            if (!st.hasCtxMap)
                return corrupt("reuseMap without prior ctxMap");
            kLog = st.ctxKLog;
        }
    }

    if (coding == ZphV2LitCoding.repeat)
    {
        if (!st.hasLitTable || st.litContext != context)
            return corrupt("literal repeat without matching prior table");
        if (isO1Ctx && kLog != st.litTableKLog)
            return corrupt("literal repeat kLog mismatch");
        if (context == ZphV2LitContext.batchO1 && !reuseMap)
        {
            auto rbErr = rebakeTansO1CtxMap(st.litDt, st.ctxMap[]);
            if (!rbErr.ok)
                return rbErr;
        }
    }
    else
    {
        size_t tdLen = 0;
        ErrorInfo tErr = noError;
        final switch (context)
        {
            case ZphV2LitContext.order0:
                tErr = readAndBuildTansSingleTable(blk[p .. $], 256,
                    zphMaxLog, st.litDt, tdLen);
                st.litRleMask = 0;
                break;
            case ZphV2LitContext.pos4:
                tErr = readAndBuildTansFamilyTables(blk[p .. $], 4, 256,
                    st.litDt, st.litRleMask, st.litRleSyms[], tdLen);
                break;
            case ZphV2LitContext.batchO1:
                tErr = readAndBuildTansFamilyTables(blk[p .. $],
                    1u << kLog, 256, st.litDt, st.litRleMask,
                    st.litRleSyms[], tdLen);
                if (tErr.ok)
                    tErr = bakeTansO1CtxMap(st.litDt, st.ctxMap[]);
                break;
            case ZphV2LitContext.inlineO1:
                tErr = readAndBuildTansFamilyTables(blk[p .. $],
                    1u << kLog, 256, st.litDt, st.litRleMask,
                    st.litRleSyms[], tdLen);
                break;
            case ZphV2LitContext.inlineRef:
                tErr = readAndBuildTansFamilyTables(blk[p .. $], 4, 256,
                    st.litDt, st.litRleMask, st.litRleSyms[], tdLen);
                break;
        }
        if (!tErr.ok)
            return tErr;
        p += tdLen;
        st.hasLitTable = true;
        st.litContext = context;
        st.litTableKLog = kLog;
    }

    // Decode literal tANS stream(s) (or locate inline 1-state payload).
    final switch (context)
    {
        case ZphV2LitContext.order0:
            ensureBuf(st.litBuf, pl.nContLit + 16);
            return decodeSingleTansStream(blk, p, pl.nContLit, st.litDt, 0,
                st.litBuf, 256);

        case ZphV2LitContext.batchO1:
            ensureBuf(st.litBuf, pl.nContLit + 16);
            return decodeO1TansStream(blk, p, pl.nContLit, st.litDt, st.litBuf);

        case ZphV2LitContext.pos4:
            ulong[3] nTmp = void;
            size_t sum3 = 0;
            foreach (s; 0 .. 3)
            {
                if (!getVarint(blk, p, nTmp[s])
                    || nTmp[s] > pl.nContLit - sum3)
                    return corrupt("invalid pos4 bucket count");
                pl.bucketCounts[s] = cast(size_t) nTmp[s];
                sum3 += pl.bucketCounts[s];
            }
            pl.bucketCounts[3] = pl.nContLit - sum3;
            foreach (s; 0 .. 4)
            {
                immutable size_t ns = pl.bucketCounts[s];
                if (ns == 0)
                    continue;
                ensureBuf(st.litBuckets[s], ns);
                if (st.litRleMask & (1u << s))
                {
                    st.litBuckets[s][0 .. ns] = st.litRleSyms[s];
                }
                else
                {
                    auto bErr = decodeSingleTansStream(blk, p, ns, st.litDt,
                        s, st.litBuckets[s], 256);
                    if (!bErr.ok)
                        return bErr;
                }
            }
            return noError;

        case ZphV2LitContext.inlineO1:
        case ZphV2LitContext.inlineRef:
            ulong sSize64 = 0;
            if (!getVarint(blk, p, sSize64) || sSize64 == 0
                || sSize64 > blk.length - p)
                return corrupt("bad zph v2 inline literal stream length");
            pl.isInline = true;
            pl.inlineStreamOff = p;
            pl.inlineStreamLen = cast(size_t) sSize64;
            p += pl.inlineStreamLen;
            return noError;
    }
}

private struct ParsedSequences
{
    size_t nSeq;
    ZphV2AlignMode alMode;
    ubyte alRle;
    size_t nAlign;
}

private ErrorInfo readSeqFamilyOrSingle(
    scope const(ubyte)[] blk,
    ref size_t p,
    ZphV2SeqMode mode,
    bool ctxFlag,
    uint numCtxTables,
    uint maxSymbols,
    ref bool hasTable,
    ref bool savedCtxFlag,
    ref TansDecTable dt,
    out ubyte rleSym) pure nothrow @nogc
{
    rleSym = 0;
    if (mode == ZphV2SeqMode.rle)
    {
        if (ctxFlag)
            return corrupt("sequence RLE requires ctx flag == 0");
        if (p >= blk.length || blk[p] >= maxSymbols)
            return corrupt("invalid sequence RLE symbol");
        rleSym = blk[p++];
        return noError;
    }
    if (mode == ZphV2SeqMode.repeat)
    {
        if (!hasTable || (numCtxTables > 1 && savedCtxFlag != ctxFlag))
            return corrupt("sequence repeat without matching prior table");
        return noError;
    }

    size_t tdLen = 0;
    if (!ctxFlag || numCtxTables == 1)
    {
        auto err = readAndBuildTansSingleTable(blk[p .. $], maxSymbols,
            zphMaxLog, dt, tdLen);
        if (!err.ok)
            return err;
    }
    else
    {
        ubyte rleMask = 0;
        ubyte[8] rleSyms = void;
        auto err = readAndBuildTansFamilyTables(blk[p .. $], numCtxTables,
            maxSymbols, dt, rleMask, rleSyms[], tdLen);
        if (!err.ok)
            return err;
    }
    p += tdLen;
    hasTable = true;
    savedCtxFlag = ctxFlag;
    return noError;
}

private ErrorInfo decodeV2SequencesSection(
    scope const(ubyte)[] blk,
    ref size_t p,
    size_t nSeq,
    ref ZphV2DecState st,
    out ParsedSequences ps) pure nothrow
{
    ps = ParsedSequences.init;
    ps.nSeq = nSeq;
    if (nSeq == 0)
        return noError;

    if (blk.length - p < 2)
        return corrupt("truncated sequence section header");

    immutable ubyte sm = blk[p++];
    immutable ubyte sf = blk[p++];
    immutable uint llM = sm & 0x03;
    immutable uint mlM = (sm >> 2) & 0x03;
    immutable uint ofM = (sm >> 4) & 0x03;
    if (llM == 3 || mlM == 3 || ofM == 3)
        return corrupt("reserved sequence mode");
    if ((sf & 0xFC) != 0)
        return corrupt("reserved bits set in seqFlags");

    immutable auto llMode = cast(ZphV2SeqMode) llM;
    immutable auto mlMode = cast(ZphV2SeqMode) mlM;
    immutable auto ofMode = cast(ZphV2SeqMode) ofM;
    immutable bool mlCtx = (sm & 0x40) != 0;
    immutable bool ofCtx = (sm & 0x80) != 0;
    immutable auto alMode = cast(ZphV2AlignMode)(sf & 0x03);
    ps.alMode = alMode;

    ubyte llRle = 0;
    ubyte mlRle = 0;
    ubyte ofRle = 0;
    bool dummyLlCtx = false;
    bool savedLlDummy = false;

    auto e = readSeqFamilyOrSingle(blk, p, llMode, dummyLlCtx, 1,
        zphV2LenSymbols, st.hasLlTable, savedLlDummy, st.llDt, llRle);
    if (!e.ok)
        return e;

    e = readSeqFamilyOrSingle(blk, p, mlMode, mlCtx, 2, zphV2MlSymbols,
        st.hasMlTable, st.mlTableCtx, st.mlDt, mlRle);
    if (!e.ok)
        return e;

    e = readSeqFamilyOrSingle(blk, p, ofMode, ofCtx, 4, zphV2OffSymbols,
        st.hasOfTable, st.ofTableCtx, st.ofDt, ofRle);
    if (!e.ok)
        return e;

    if (alMode == ZphV2AlignMode.rle)
    {
        if (p >= blk.length || blk[p] >= zphV2AlignSymbols)
            return corrupt("invalid align RLE nibble");
        ps.alRle = blk[p++];
    }
    else if (alMode == ZphV2AlignMode.newTable)
    {
        size_t tdLen = 0;
        e = readAndBuildTansSingleTable(blk[p .. $], zphV2AlignSymbols,
            zphMaxLog, st.alDt, tdLen);
        if (!e.ok)
            return e;
        p += tdLen;
        st.hasAlignTable = true;
    }
    else if (alMode == ZphV2AlignMode.repeat)
    {
        if (!st.hasAlignTable)
            return corrupt("align repeat without prior table");
    }

    // 2. LL stream
    ensureBuf(st.llCodes, nSeq);
    if (llMode == ZphV2SeqMode.rle)
    {
        st.llCodes[0 .. nSeq] = llRle;
    }
    else
    {
        e = decodeSingleTansStream(blk, p, nSeq, st.llDt, 0, st.llCodes,
            zphV2LenSymbols);
        if (!e.ok)
            return e;
    }

    // 3. ML stream (ctx: llCodes[i] == 0 ? 0 : 1)
    ensureBuf(st.mlCodes, nSeq);
    if (mlMode == ZphV2SeqMode.rle)
    {
        st.mlCodes[0 .. nSeq] = mlRle;
    }
    else if (!mlCtx)
    {
        e = decodeSingleTansStream(blk, p, nSeq, st.mlDt, 0, st.mlCodes,
            zphV2MlSymbols);
        if (!e.ok)
            return e;
    }
    else
    {
        ensureBuf(st.seqCtxBuf, nSeq);
        foreach (i; 0 .. nSeq)
            st.seqCtxBuf[i] = st.llCodes[i] == 0 ? 0 : 1;
        e = decodeCtxTansStream(blk, p, nSeq, st.seqCtxBuf, st.mlDt, st.mlCodes,
            zphV2MlSymbols);
        if (!e.ok)
            return e;
    }

    // 4. OF stream (ctx: v2OfBucket(mlCodes[i]))
    ensureBuf(st.ofCodes, nSeq);
    if (ofMode == ZphV2SeqMode.rle)
    {
        st.ofCodes[0 .. nSeq] = ofRle;
    }
    else if (!ofCtx)
    {
        e = decodeSingleTansStream(blk, p, nSeq, st.ofDt, 0, st.ofCodes,
            zphV2OffSymbols);
        if (!e.ok)
            return e;
    }
    else
    {
        ensureBuf(st.seqCtxBuf, nSeq);
        foreach (i; 0 .. nSeq)
            st.seqCtxBuf[i] = cast(ubyte) v2OfBucket(st.mlCodes[i]);
        e = decodeCtxTansStream(blk, p, nSeq, st.seqCtxBuf, st.ofDt, st.ofCodes,
            zphV2OffSymbols);
        if (!e.ok)
            return e;
    }

    // 5. Align stream (present iff alMode in {newTable, repeat} and nAlign > 0)
    size_t nAlign = 0;
    foreach (c; st.ofCodes[0 .. nSeq])
    {
        if (c >= zphV2AlignThreshold)
            ++nAlign;
    }
    ps.nAlign = nAlign;
    if ((alMode == ZphV2AlignMode.newTable || alMode == ZphV2AlignMode.repeat)
        && nAlign > 0)
    {
        ensureBuf(st.alNibbles, nAlign);
        e = decodeSingleTansStream(blk, p, nAlign, st.alDt, 0, st.alNibbles,
            zphV2AlignSymbols);
        if (!e.ok)
            return e;
    }
    return noError;
}

private struct LitEmitCursor
{
    ulong blockFramePos;
    size_t blockStart;
    size_t o;

    size_t litIdx;
    size_t firstIdx;
    size_t[4] bIdx;

    Tans1DecState inlineSt;
    size_t inlineIdx;
}

private ErrorInfo emitV2Literals(StateT)(
    ref LitEmitCursor cur,
    scope ubyte[] dst,
    size_t len,
    bool allowFirst,
    uint rep0,
    scope const(ubyte)[] blk,
    scope const(ubyte)[] inlinePayload,
    ref const(ParsedLiterals) pl,
    ref const(StateT) st) pure nothrow @nogc
{
    if (len == 0)
        return noError;

    scope const(ubyte)[] contSrc = pl.contIsRaw
        ? blk[pl.contRawOff .. pl.contRawOff + pl.contRawLen]
        : st.litBuf;

    size_t k = 0;
    if (allowFirst)
    {
        if (cur.firstIdx >= pl.nFirstLit)
            return corrupt("firstLits underflow");
        immutable ulong frameP = cur.blockFramePos + (cur.o - cur.blockStart);
        immutable ubyte refB = rep0 <= frameP ? dst[cur.o - rep0] : 0;
        dst[cur.o++] = cast(ubyte)(st.firstBuf[cur.firstIdx++] + refB);
        k = 1;
        if (k == len)
            return noError;
    }

    immutable size_t rem = len - k;
    immutable bool isBatchContig = !pl.isInline
        && pl.context != ZphV2LitContext.pos4;

    if (isBatchContig && pl.transform != ZphV2LitTransform.subAll)
    {
        if (pl.contIsRle)
        {
            dst[cur.o .. cur.o + rem] = pl.contRleByte;
        }
        else
        {
            if (cur.litIdx + rem > pl.nContLit)
                return corrupt("contLits underflow");
            dst[cur.o .. cur.o + rem] = contSrc[cur.litIdx .. cur.litIdx + rem];
            cur.litIdx += rem;
        }
        cur.o += rem;
        return noError;
    }

    immutable bool doSubAll = pl.transform == ZphV2LitTransform.subAll;
    foreach (_; k .. len)
    {
        immutable ulong frameP = cur.blockFramePos + (cur.o - cur.blockStart);
        immutable uint refB = (doSubAll || pl.context == ZphV2LitContext.inlineRef)
            ? (rep0 <= frameP ? dst[cur.o - rep0] : 0)
            : 0;

        ubyte stored = 0;
        if (pl.contIsRle)
        {
            stored = pl.contRleByte;
        }
        else if (isBatchContig)
        {
            if (cur.litIdx >= pl.nContLit)
                return corrupt("contLits underflow");
            stored = contSrc[cur.litIdx++];
        }
        else if (pl.context == ZphV2LitContext.pos4)
        {
            immutable uint bucket = cast(uint) frameP & 3u;
            if (cur.bIdx[bucket] >= pl.bucketCounts[bucket])
                return corrupt("pos4 bucket underflow");
            stored = st.litBuckets[bucket][cur.bIdx[bucket]++];
        }
        else
        {
            if (cur.inlineIdx >= pl.nContLit)
                return corrupt("inline literal underflow");
            immutable uint ti = pl.context == ZphV2LitContext.inlineO1
                ? ((){
                    static if (is(StateT == V2DecodedEntropy))
                        return st.inlineCtxMap[frameP > 0 ? dst[cur.o - 1] : 0];
                    else
                        return st.ctxMap[frameP > 0 ? dst[cur.o - 1] : 0];
                }())
                : (refB >> 6);
            immutable bool readNext = (cur.inlineIdx + 1) < pl.nContLit;
            static if (is(StateT == V2DecodedEntropy))
            {
                if (!cur.inlineSt.step(inlinePayload, st.inlineLitDt, ti,
                        readNext, stored))
                    return corrupt("truncated inline literal tANS bitstream");
            }
            else
            {
                if (!cur.inlineSt.step(inlinePayload, st.litDt, ti,
                        readNext, stored))
                    return corrupt("truncated inline literal tANS bitstream");
            }
            ++cur.inlineIdx;
        }

        dst[cur.o++] = doSubAll ? cast(ubyte)(stored + refB) : stored;
    }
    return noError;
}

private ErrorInfo runV2FastBatchLoop(ZphV2LitTransform tr, bool useAlignMode, StateT)(
    scope const(ubyte)[] blk,
    size_t ebOff,
    size_t decodedSize,
    size_t nLit,
    size_t nSeq,
    ulong blockFramePos,
    size_t windowSize,
    ref const(ParsedLiterals) pl,
    ref const(ParsedSequences) ps,
    ref const(StateT) st,
    ref uint[7] reps,
    scope ubyte[] dst,
    size_t blockStart) pure nothrow @nogc
{
    scope const(ubyte)[] contSrc = pl.contIsRaw
        ? blk[pl.contRawOff .. pl.contRawOff + pl.contRawLen]
        : st.litBuf;
    scope const(ubyte)[] llArr = st.llCodes[0 .. nSeq];
    scope const(ubyte)[] mlArr = st.mlCodes[0 .. nSeq];
    scope const(ubyte)[] ofArr = st.ofCodes[0 .. nSeq];
    auto eb = ExtraBitsReader(blk[ebOff .. $]);
    immutable size_t blockEnd = blockStart + decodedSize;
    immutable bool alIsRle = ps.alMode == ZphV2AlignMode.rle;

    size_t o = blockStart;
    size_t litIdx = 0;
    size_t firstIdx = 0;
    size_t totalLitsSeen = 0;
    size_t totalMatchSeen = 0;
    size_t alIdx = 0;

    foreach (i; 0 .. nSeq)
    {
        immutable uint llC = llArr[i];
        immutable uint mlC = mlArr[i];
        immutable uint ofC = ofArr[i];

        immutable uint llBits = v2LenBitsTable[llC];
        immutable uint mlBits = v2MlBitsTable[mlC];
        immutable uint rawOfBits = v2OffBitsTable[ofC];

        uint llx = 0;
        uint mlx = 0;
        uint ofx = 0;
        static if (!useAlignMode)
        {
            if (eb.hasFastRoom())
            {
                eb.readTripleFast(llBits, llx, mlBits, mlx, rawOfBits, ofx);
            }
            else
            {
                if (!eb.readBitsSafe(llBits, llx)
                    || !eb.readBitsSafe(mlBits, mlx)
                    || !eb.readBitsSafe(rawOfBits, ofx))
                    return corrupt("truncated ExtraBits stream");
            }
        }
        else
        {
            immutable bool useAlign = ofC >= zphV2AlignThreshold;
            immutable uint ebOfBits = useAlign ? (rawOfBits - 4u) : rawOfBits;
            uint ofxHi = 0;
            if (eb.hasFastRoom())
            {
                eb.readTripleFast(llBits, llx, mlBits, mlx, ebOfBits, ofxHi);
            }
            else
            {
                if (!eb.readBitsSafe(llBits, llx)
                    || !eb.readBitsSafe(mlBits, mlx)
                    || !eb.readBitsSafe(ebOfBits, ofxHi))
                    return corrupt("truncated ExtraBits stream");
            }
            ofx = ofxHi;
            if (useAlign)
            {
                uint alNib = ps.alRle;
                if (!alIsRle)
                {
                    if (alIdx >= ps.nAlign)
                        return corrupt("align nibbles underflow");
                    alNib = st.alNibbles[alIdx++];
                }
                ofx = (ofxHi << 4) | alNib;
            }
        }

        immutable uint litLen = v2LenBaseTable[llC] + llx;
        immutable uint matchLen = v2MlBaseTable[mlC] + 1u + mlx;

        if (litLen > 0)
        {
            if (litLen > nLit - totalLitsSeen || litLen > blockEnd - o)
                return corrupt("sequence litLen exceeds block/literal bounds");
            totalLitsSeen += litLen;

            static if (tr == ZphV2LitTransform.none)
            {
                if (litIdx + litLen > pl.nContLit)
                    return corrupt("contLits underflow");
                if (litLen <= 16 && litIdx + 16 <= contSrc.length)
                {
                    v2Copy16At(dst, o, contSrc, litIdx);
                }
                else
                {
                    dst[o .. o + litLen] = contSrc[litIdx .. litIdx + litLen];
                }
                litIdx += litLen;
                o += litLen;
            }
            else static if (tr == ZphV2LitTransform.subFirst)
            {
                size_t k = 0;
                if (i >= 1)
                {
                    if (firstIdx >= pl.nFirstLit)
                        return corrupt("firstLits underflow");
                    immutable ulong fp = blockFramePos + (o - blockStart);
                    immutable ubyte rb = reps[0] <= fp ? dst[o - reps[0]] : 0;
                    dst[o++] = cast(ubyte)(st.firstBuf[firstIdx++] + rb);
                    k = 1;
                }
                immutable size_t rem = litLen - k;
                if (rem > 0)
                {
                    if (litIdx + rem > pl.nContLit)
                        return corrupt("contLits underflow");
                    if (rem <= 16 && litIdx + 16 <= contSrc.length)
                    {
                        v2Copy16At(dst, o, contSrc, litIdx);
                    }
                    else
                    {
                        dst[o .. o + rem] = contSrc[litIdx .. litIdx + rem];
                    }
                    litIdx += rem;
                    o += rem;
                }
            }
            else static if (tr == ZphV2LitTransform.subAll)
            {
                if (litIdx + litLen > pl.nContLit)
                    return corrupt("contLits underflow");
                immutable uint r0 = reps[0];
                immutable ulong fpStart = blockFramePos + (o - blockStart);
                if (r0 <= fpStart)
                {
                    foreach (k; 0 .. litLen)
                        dst[o + k] = cast(ubyte)(contSrc[litIdx + k] + dst[o + k - r0]);
                }
                else
                {
                    foreach (k; 0 .. litLen)
                    {
                        immutable ulong fp = fpStart + k;
                        immutable ubyte rb = r0 <= fp ? dst[o + k - r0] : 0;
                        dst[o + k] = cast(ubyte)(contSrc[litIdx + k] + rb);
                    }
                }
                litIdx += litLen;
                o += litLen;
            }
        }

        if (matchLen > blockEnd - o)
            return corrupt("sequence matchLen exceeds block end");
        totalMatchSeen += matchLen;

        immutable uint offset = v2UpdateReps(reps, litLen, ofC, ofx);
        immutable ulong curFrameP = blockFramePos + (o - blockStart);
        immutable size_t maxDist = curFrameP < windowSize
            ? cast(size_t) curFrameP
            : windowSize;
        if (offset == 0 || offset > maxDist)
            return corrupt("sequence offset out of window bounds");

        v2CopyMatchWild(dst, o, offset, matchLen);
        o += matchLen;
    }

    if (!eb.isFinished())
        return corrupt("unconsumed trailing bits in ExtraBits stream");

    immutable size_t remLit = nLit - totalLitsSeen;
    if (remLit != blockEnd - o)
        return corrupt("trailing literals do not match decodedSize");
    if (nLit + totalMatchSeen != decodedSize)
        return corrupt("nLit + sum(matchLen) != decodedSize");

    if (remLit > 0)
    {
        static if (tr == ZphV2LitTransform.none)
        {
            if (litIdx + remLit > pl.nContLit)
                return corrupt("contLits underflow");
            dst[o .. o + remLit] = contSrc[litIdx .. litIdx + remLit];
            litIdx += remLit;
            o += remLit;
        }
        else static if (tr == ZphV2LitTransform.subFirst)
        {
            size_t k = 0;
            if (nSeq > 0)
            {
                if (firstIdx >= pl.nFirstLit)
                    return corrupt("firstLits underflow");
                immutable ulong fp = blockFramePos + (o - blockStart);
                immutable ubyte rb = reps[0] <= fp ? dst[o - reps[0]] : 0;
                dst[o++] = cast(ubyte)(st.firstBuf[firstIdx++] + rb);
                k = 1;
            }
            immutable size_t rem = remLit - k;
            if (rem > 0)
            {
                if (litIdx + rem > pl.nContLit)
                    return corrupt("contLits underflow");
                dst[o .. o + rem] = contSrc[litIdx .. litIdx + rem];
                litIdx += rem;
                o += rem;
            }
        }
        else static if (tr == ZphV2LitTransform.subAll)
        {
            if (litIdx + remLit > pl.nContLit)
                return corrupt("contLits underflow");
            immutable uint r0 = reps[0];
            immutable ulong fpStart = blockFramePos + (o - blockStart);
            if (r0 <= fpStart)
            {
                foreach (k; 0 .. remLit)
                    dst[o + k] = cast(ubyte)(contSrc[litIdx + k] + dst[o + k - r0]);
            }
            else
            {
                foreach (k; 0 .. remLit)
                {
                    immutable ulong fp = fpStart + k;
                    immutable ubyte rb = r0 <= fp ? dst[o + k - r0] : 0;
                    dst[o + k] = cast(ubyte)(contSrc[litIdx + k] + rb);
                }
            }
            litIdx += remLit;
            o += remLit;
        }
    }

    if (firstIdx != pl.nFirstLit)
        return corrupt("unconsumed firstLits bytes");
    if (litIdx != pl.nContLit)
        return corrupt("unconsumed contLits bytes");
    return noError;
}

private ErrorInfo decodeV2CompressedBlock(
    scope const(ubyte)[] blk,
    size_t decodedSize,
    ulong blockFramePos,
    size_t windowSize,
    ref ZphV2DecState st,
    ref ZphV2Window w,
    size_t blockStart) pure nothrow
{
    size_t p = 0;
    ulong nLit64 = 0;
    ulong nSeq64 = 0;
    if (!getVarint(blk, p, nLit64) || !getVarint(blk, p, nSeq64))
        return corrupt("truncated compressed block counts");
    if (nLit64 > decodedSize || nSeq64 > decodedSize || (nLit64 == 0 && nSeq64 == 0))
        return corrupt("invalid compressed block nLit/nSeq");

    immutable size_t nLit = cast(size_t) nLit64;
    immutable size_t nSeq = cast(size_t) nSeq64;

    ParsedLiterals pl;
    auto lErr = decodeV2LiteralsSection(blk, p, nLit, nSeq, st, pl);
    if (!lErr.ok)
        return lErr;

    ParsedSequences ps;
    auto sErr = decodeV2SequencesSection(blk, p, nSeq, st, ps);
    if (!sErr.ok)
        return sErr;

    if (pl.transform == ZphV2LitTransform.subFirst && nSeq > 0)
    {
        size_t seqFirst = 0;
        foreach (llC; st.llCodes[1 .. nSeq])
        {
            if (llC != 0)
                ++seqFirst;
        }
        if (pl.nFirstLit < seqFirst || pl.nFirstLit > seqFirst + 1)
            return corrupt("subFirst nFirstLit inconsistent with llCodes");
    }

    if (!pl.isInline && !pl.contIsRle && pl.context != ZphV2LitContext.pos4)
    {
        if (ps.alMode == ZphV2AlignMode.off)
        {
            final switch (pl.transform)
            {
                case ZphV2LitTransform.none:
                    return runV2FastBatchLoop!(ZphV2LitTransform.none, false, ZphV2DecState)(
                        blk, p, decodedSize, nLit, nSeq, blockFramePos, windowSize,
                        pl, ps, st, st.reps, w.buf, blockStart);
                case ZphV2LitTransform.subFirst:
                    return runV2FastBatchLoop!(ZphV2LitTransform.subFirst, false, ZphV2DecState)(
                        blk, p, decodedSize, nLit, nSeq, blockFramePos, windowSize,
                        pl, ps, st, st.reps, w.buf, blockStart);
                case ZphV2LitTransform.subAll:
                    return runV2FastBatchLoop!(ZphV2LitTransform.subAll, false, ZphV2DecState)(
                        blk, p, decodedSize, nLit, nSeq, blockFramePos, windowSize,
                        pl, ps, st, st.reps, w.buf, blockStart);
            }
        }
        final switch (pl.transform)
        {
            case ZphV2LitTransform.none:
                return runV2FastBatchLoop!(ZphV2LitTransform.none, true, ZphV2DecState)(
                    blk, p, decodedSize, nLit, nSeq, blockFramePos, windowSize,
                    pl, ps, st, st.reps, w.buf, blockStart);
            case ZphV2LitTransform.subFirst:
                return runV2FastBatchLoop!(ZphV2LitTransform.subFirst, true, ZphV2DecState)(
                    blk, p, decodedSize, nLit, nSeq, blockFramePos, windowSize,
                    pl, ps, st, st.reps, w.buf, blockStart);
            case ZphV2LitTransform.subAll:
                return runV2FastBatchLoop!(ZphV2LitTransform.subAll, true, ZphV2DecState)(
                    blk, p, decodedSize, nLit, nSeq, blockFramePos, windowSize,
                    pl, ps, st, st.reps, w.buf, blockStart);
        }
    }

    return runV2SlowPath!(ZphV2DecState)(blk, p, decodedSize, nLit, nSeq,
        blockFramePos, windowSize, pl, ps, st, st.reps, w.buf, blockStart);
}

private ErrorInfo runV2SlowPath(StateT)(
    scope const(ubyte)[] blk,
    size_t ebOff,
    size_t decodedSize,
    size_t nLit,
    size_t nSeq,
    ulong blockFramePos,
    size_t windowSize,
    ref const(ParsedLiterals) pl,
    ref const(ParsedSequences) ps,
    ref const(StateT) st,
    ref uint[7] reps,
    scope ubyte[] dst,
    size_t blockStart) pure nothrow @nogc
{
    LitEmitCursor cur;
    cur.blockFramePos = blockFramePos;
    cur.blockStart = blockStart;
    cur.o = blockStart;

    scope const(ubyte)[] inlinePayload;
    if (pl.isInline)
    {
        size_t payOff = 0;
        static if (is(StateT == V2DecodedEntropy))
        {
            auto iErr = st.hasInlineTable
                ? cur.inlineSt.init(
                    blk[pl.inlineStreamOff .. pl.inlineStreamOff + pl.inlineStreamLen],
                    st.inlineLitDt, payOff)
                : corrupt("missing inline literal table");
        }
        else
        {
            auto iErr = st.hasLitTable
                ? cur.inlineSt.init(
                    blk[pl.inlineStreamOff .. pl.inlineStreamOff + pl.inlineStreamLen],
                    st.litDt, payOff)
                : corrupt("missing inline literal table");
        }
        if (!iErr.ok)
            return iErr;
        inlinePayload = blk[pl.inlineStreamOff + payOff
            .. pl.inlineStreamOff + pl.inlineStreamLen];
    }

    auto eb = ExtraBitsReader(blk[ebOff .. $]);
    immutable size_t blockEnd = blockStart + decodedSize;
    size_t totalLitsSeen = 0;
    size_t totalMatchSeen = 0;
    size_t alIdx = 0;

    foreach (i; 0 .. nSeq)
    {
        immutable uint llC = st.llCodes[i];
        immutable uint mlC = st.mlCodes[i];
        immutable uint ofC = st.ofCodes[i];

        immutable uint llBits = v2LenBitsTable[llC];
        immutable uint mlBits = v2MlBitsTable[mlC];
        immutable uint rawOfBits = v2OffBitsTable[ofC];
        immutable bool useAlign = ps.alMode != ZphV2AlignMode.off
            && ofC >= zphV2AlignThreshold;
        immutable uint ebOfBits = useAlign ? (rawOfBits - 4u) : rawOfBits;

        uint llx = 0;
        uint mlx = 0;
        uint ofxHi = 0;
        if (eb.hasFastRoom())
        {
            eb.readPairFast(llBits, llx, mlBits, mlx);
            eb.readOneFast(ebOfBits, ofxHi);
        }
        else
        {
            if (!eb.readBitsSafe(llBits, llx)
                || !eb.readBitsSafe(mlBits, mlx)
                || !eb.readBitsSafe(ebOfBits, ofxHi))
                return corrupt("truncated ExtraBits stream");
        }

        immutable uint litLen = v2LenBaseTable[llC] + llx;
        immutable uint matchLen = v2MlBaseTable[mlC] + 1u + mlx;
        uint ofx = ofxHi;
        if (useAlign)
        {
            uint alNib = ps.alRle;
            if (ps.alMode != ZphV2AlignMode.rle)
            {
                if (alIdx >= ps.nAlign)
                    return corrupt("align nibbles underflow");
                alNib = st.alNibbles[alIdx++];
            }
            ofx = (ofxHi << 4) | alNib;
        }

        if (litLen > nLit - totalLitsSeen || litLen > blockEnd - cur.o)
            return corrupt("sequence litLen exceeds block/literal bounds");
        totalLitsSeen += litLen;

        immutable bool allowFirst = pl.transform == ZphV2LitTransform.subFirst
            && i >= 1 && litLen > 0;
        auto eErr = emitV2Literals(cur, dst, litLen, allowFirst, reps[0],
            blk, inlinePayload, pl, st);
        if (!eErr.ok)
            return eErr;

        if (matchLen > blockEnd - cur.o)
            return corrupt("sequence matchLen exceeds block end");
        totalMatchSeen += matchLen;

        immutable uint offset = v2UpdateReps(reps, litLen, ofC, ofx);
        immutable ulong curFrameP = blockFramePos + (cur.o - blockStart);
        immutable size_t maxDist = curFrameP < windowSize
            ? cast(size_t) curFrameP
            : windowSize;
        if (offset == 0 || offset > maxDist)
            return corrupt("sequence offset out of window bounds");

        v2CopyMatchWild(dst, cur.o, offset, matchLen);
        cur.o += matchLen;
    }

    if (!eb.isFinished())
        return corrupt("unconsumed trailing bits in ExtraBits stream");

    immutable size_t remLit = nLit - totalLitsSeen;
    if (remLit != blockEnd - cur.o)
        return corrupt("trailing literals do not match decodedSize");
    if (nLit + totalMatchSeen != decodedSize)
        return corrupt("nLit + sum(matchLen) != decodedSize");

    if (remLit > 0)
    {
        immutable bool tailFirst = pl.transform == ZphV2LitTransform.subFirst
            && nSeq > 0;
        auto tErr = emitV2Literals(cur, dst, remLit, tailFirst, reps[0],
            blk, inlinePayload, pl, st);
        if (!tErr.ok)
            return tErr;
    }

    if (cur.firstIdx != pl.nFirstLit)
        return corrupt("unconsumed firstLits bytes");
    if (!pl.contIsRle && !pl.isInline)
    {
        if (pl.context == ZphV2LitContext.pos4)
        {
            foreach (s; 0 .. 4)
            {
                if (cur.bIdx[s] != pl.bucketCounts[s])
                    return corrupt("unconsumed pos4 bucket bytes");
            }
        }
        else if (cur.litIdx != pl.nContLit)
        {
            return corrupt("unconsumed contLits bytes");
        }
    }
    if (pl.isInline)
    {
        if (cur.inlineIdx != pl.nContLit
            || !cur.inlineSt.isFinished(inlinePayload))
            return corrupt("unconsumed bits in inline literal tANS stream");
    }

    return noError;
}

package struct V2DecodedEntropy
{
    ParsedLiterals pl;
    ParsedSequences ps;
    size_t nLit;
    size_t nSeq;
    size_t ebOff;

    ubyte[] litBuf;
    ubyte[] firstBuf;
    ubyte[][4] litBuckets;
    ubyte[] llCodes;
    ubyte[] mlCodes;
    ubyte[] ofCodes;
    ubyte[] alNibbles;

    bool hasInlineTable;
    TansDecTable inlineLitDt;
    ubyte[256] inlineCtxMap;
}

package ErrorInfo decodeV2BlockStageA(
    scope const(ubyte)[] blk,
    size_t decodedSize,
    ref ZphV2DecState st,
    ref V2DecodedEntropy outEnt) pure nothrow
{
    size_t p = 0;
    ulong nLit64 = 0;
    ulong nSeq64 = 0;
    if (!getVarint(blk, p, nLit64) || !getVarint(blk, p, nSeq64))
        return corrupt("truncated compressed block counts");
    if (nLit64 > decodedSize || nSeq64 > decodedSize || (nLit64 == 0 && nSeq64 == 0))
        return corrupt("invalid compressed block nLit/nSeq");

    immutable size_t nLit = cast(size_t) nLit64;
    immutable size_t nSeq = cast(size_t) nSeq64;

    ParsedLiterals pl;
    auto lErr = decodeV2LiteralsSection(blk, p, nLit, nSeq, st, pl);
    if (!lErr.ok)
        return lErr;

    ParsedSequences ps;
    auto sErr = decodeV2SequencesSection(blk, p, nSeq, st, ps);
    if (!sErr.ok)
        return sErr;

    if (pl.transform == ZphV2LitTransform.subFirst && nSeq > 0)
    {
        size_t seqFirst = 0;
        foreach (llC; st.llCodes[1 .. nSeq])
        {
            if (llC != 0)
                ++seqFirst;
        }
        if (pl.nFirstLit < seqFirst || pl.nFirstLit > seqFirst + 1)
            return corrupt("subFirst nFirstLit inconsistent with llCodes");
    }

    outEnt.pl = pl;
    outEnt.ps = ps;
    outEnt.nLit = nLit;
    outEnt.nSeq = nSeq;
    outEnt.ebOff = p;

    static void swapSlice(ref ubyte[] a, ref ubyte[] b) pure nothrow @nogc
    {
        auto t = a;
        a = b;
        b = t;
    }

    swapSlice(st.firstBuf, outEnt.firstBuf);
    swapSlice(st.litBuf, outEnt.litBuf);
    foreach (s; 0 .. 4)
        swapSlice(st.litBuckets[s], outEnt.litBuckets[s]);
    swapSlice(st.llCodes, outEnt.llCodes);
    swapSlice(st.mlCodes, outEnt.mlCodes);
    swapSlice(st.ofCodes, outEnt.ofCodes);
    swapSlice(st.alNibbles, outEnt.alNibbles);

    if (pl.isInline)
    {
        outEnt.hasInlineTable = st.hasLitTable;
        outEnt.inlineLitDt = st.litDt;
        outEnt.inlineCtxMap = st.ctxMap;
    }
    else
    {
        outEnt.hasInlineTable = false;
    }
    return noError;
}

package ErrorInfo executeV2BlockStageB(
    scope const(ubyte)[] blk,
    size_t decodedSize,
    ulong blockFramePos,
    size_t windowSize,
    ref const(V2DecodedEntropy) ent,
    ref uint[7] reps,
    scope ubyte[] dst,
    size_t blockStart) pure nothrow @nogc
{
    if (!ent.pl.isInline && !ent.pl.contIsRle
        && ent.pl.context != ZphV2LitContext.pos4)
    {
        if (ent.ps.alMode == ZphV2AlignMode.off)
        {
            final switch (ent.pl.transform)
            {
                case ZphV2LitTransform.none:
                    return runV2FastBatchLoop!(ZphV2LitTransform.none, false, V2DecodedEntropy)(
                        blk, ent.ebOff, decodedSize, ent.nLit, ent.nSeq,
                        blockFramePos, windowSize, ent.pl, ent.ps, ent, reps, dst,
                        blockStart);
                case ZphV2LitTransform.subFirst:
                    return runV2FastBatchLoop!(ZphV2LitTransform.subFirst, false, V2DecodedEntropy)(
                        blk, ent.ebOff, decodedSize, ent.nLit, ent.nSeq,
                        blockFramePos, windowSize, ent.pl, ent.ps, ent, reps, dst,
                        blockStart);
                case ZphV2LitTransform.subAll:
                    return runV2FastBatchLoop!(ZphV2LitTransform.subAll, false, V2DecodedEntropy)(
                        blk, ent.ebOff, decodedSize, ent.nLit, ent.nSeq,
                        blockFramePos, windowSize, ent.pl, ent.ps, ent, reps, dst,
                        blockStart);
            }
        }
        final switch (ent.pl.transform)
        {
            case ZphV2LitTransform.none:
                return runV2FastBatchLoop!(ZphV2LitTransform.none, true, V2DecodedEntropy)(
                    blk, ent.ebOff, decodedSize, ent.nLit, ent.nSeq,
                    blockFramePos, windowSize, ent.pl, ent.ps, ent, reps, dst,
                    blockStart);
            case ZphV2LitTransform.subFirst:
                return runV2FastBatchLoop!(ZphV2LitTransform.subFirst, true, V2DecodedEntropy)(
                    blk, ent.ebOff, decodedSize, ent.nLit, ent.nSeq,
                    blockFramePos, windowSize, ent.pl, ent.ps, ent, reps, dst,
                    blockStart);
            case ZphV2LitTransform.subAll:
                return runV2FastBatchLoop!(ZphV2LitTransform.subAll, true, V2DecodedEntropy)(
                    blk, ent.ebOff, decodedSize, ent.nLit, ent.nSeq,
                    blockFramePos, windowSize, ent.pl, ent.ps, ent, reps, dst,
                    blockStart);
        }
    }

    return runV2SlowPath!(V2DecodedEntropy)(blk, ent.ebOff, decodedSize,
        ent.nLit, ent.nSeq, blockFramePos, windowSize, ent.pl, ent.ps, ent,
        reps, dst, blockStart);
}

/// Decodes a single ZPH v2 frame starting at `src[at]`, advancing `at` to
/// the end of the frame and writing unfiltered output chunks to `sink`.
ErrorInfo zphV2DecodeFrame(
    scope const(ubyte)[] src,
    ref size_t at,
    ref ZphV2Window w,
    ref ZphV2DecState st,
    scope ZphV2Sink sink,
    uint maxWindowLog,
    out ulong produced)
{
    produced = 0;
    ZphV2FrameHeader h;
    auto hErr = parseV2FrameHeader(src, at, h);
    if (!hErr.ok)
        return hErr;
    if (h.windowLog > maxWindowLog)
        return ErrorInfo(ErrorKind.unsupported, "zph v2 windowLog exceeds limit");

    at += h.headerBytes;
    st.resetFrame();
    w.beginFrame(h.windowLog, h.hasContentSize, h.contentSize, src.length - at);

    Xxh64 xxh;
    if (h.hasChecksum)
        xxh.reset(0);

    while (true)
    {
        if (h.hasContentSize && produced >= h.contentSize)
            break;
        if (at >= src.length)
            return corrupt("truncated zph v2 frame before block end");

        immutable ubyte hdrByte = src[at++];
        ZphV2BlockType btype;
        ZphV2Filter filter;
        bool syncPoint = false;
        if (!unpackV2BlockHeader(hdrByte, btype, filter, syncPoint))
            return corrupt("invalid zph v2 block header");

        if (btype == ZphV2BlockType.endOfFrame)
        {
            if (h.hasContentSize)
                return corrupt("0xFF block forbidden when contentSize is present");
            break;
        }

        if (syncPoint)
            st.resetSyncPoint();

        ulong decSize64 = 0;
        if (!getVarint(src, at, decSize64) || decSize64 == 0
            || decSize64 > zphV2BlockMax)
            return corrupt("invalid zph v2 block decodedSize");
        if (decSize64 > ulong.max - produced)
            return corrupt("zph v2 frame size overflow");
        if (h.hasContentSize && produced + decSize64 > h.contentSize)
            return corrupt("zph v2 block exceeds frame contentSize");

        immutable size_t decSize = cast(size_t) decSize64;
        immutable ulong blockFramePos = produced;

        if (btype == ZphV2BlockType.raw)
        {
            if (src.length - at < decSize)
                return corrupt("truncated raw zph v2 block");
            w.prepare(decSize);
            w.buf[w.pos .. w.pos + decSize] = src[at .. at + decSize];
            at += decSize;
        }
        else if (btype == ZphV2BlockType.rle)
        {
            if (at >= src.length)
                return corrupt("truncated rle zph v2 block");
            w.prepare(decSize);
            w.buf[w.pos .. w.pos + decSize] = src[at++];
        }
        else
        {
            ulong compSize64 = 0;
            if (!getVarint(src, at, compSize64) || compSize64 == 0
                || compSize64 > src.length - at)
                return corrupt("invalid zph v2 compressed block size");
            immutable size_t compSize = cast(size_t) compSize64;
            scope const(ubyte)[] blk = src[at .. at + compSize];
            at += compSize;

            w.prepare(decSize);
            auto bErr = decodeV2CompressedBlock(blk, decSize, blockFramePos,
                w.window, st, w, w.pos);
            if (!bErr.ok)
                return bErr;
        }

        immutable size_t blkStart = w.pos;
        w.pos += decSize;
        produced += decSize;

        scope const(ubyte)[] emitSlice;
        if (filter == ZphV2Filter.none)
        {
            emitSlice = w.buf[blkStart .. blkStart + decSize];
        }
        else
        {
            ensureBuf(st.filterBuf, decSize);
            applyV2FilterDecode(filter, w.buf[blkStart .. blkStart + decSize],
                st.filterBuf[0 .. decSize], blockFramePos);
            emitSlice = st.filterBuf[0 .. decSize];
        }

        if (h.hasChecksum)
            xxh.put(emitSlice);
        if (sink !is null && !sink(emitSlice))
            return ErrorInfo(ErrorKind.io, "write failed");
    }

    if (h.hasChecksum)
    {
        if (src.length - at < 8)
            return corrupt("truncated zph v2 checksum");
        immutable ulong want = load64LE(src, at);
        at += 8;
        if (xxh.finish() != want)
            return ErrorInfo(ErrorKind.checksum, "zph v2 checksum mismatch");
    }

    return noError;
}

/// Decodes one or more concatenated ZPH v2 frames into `sink`.
Result!ZphV2DecodeResult zphV2DecodeToSink(
    scope const(ubyte)[] src,
    scope ZphV2Sink sink,
    uint maxWindowLog = zphV2MaxWindowLog)
{
    if (src.length == 0)
        return failure!ZphV2DecodeResult(ErrorKind.corruptInput, "empty input");

    ZphV2Window w;
    auto st = new ZphV2DecState;
    ZphV2DecodeResult res;
    size_t at = 0;
    while (at < src.length)
    {
        ulong frameProd = 0;
        auto e = zphV2DecodeFrame(src, at, w, *st, sink, maxWindowLog, frameProd);
        if (!e.ok)
            return Result!ZphV2DecodeResult(res, e);
        if (frameProd > ulong.max - res.produced)
            return failure!ZphV2DecodeResult(ErrorKind.corruptInput,
                "zph v2 total decoded size overflow");
        res.produced += frameProd;
        ++res.frames;
    }
    res.consumed = at;
    return success(res);
}

/// Decodes one or more concatenated ZPH v2 frames into `dst`.
Result!ZphV2DecodeResult zphV2Decode(
    scope const(ubyte)[] src,
    scope ubyte[] dst,
    uint maxWindowLog = zphV2MaxWindowLog)
{
    size_t outPos = 0;
    bool tooSmall = false;
    auto res = zphV2DecodeToSink(src, (scope const(ubyte)[] part) {
        if (part.length > dst.length - outPos)
        {
            tooSmall = true;
            return false;
        }
        dst[outPos .. outPos + part.length] = part[];
        outPos += part.length;
        return true;
    }, maxWindowLog);
    if (tooSmall)
        return failure!ZphV2DecodeResult(ErrorKind.internal,
            "zph v2 output buffer too small");
    return res;
}

/// Scans one ZPH v2 frame at `src[at]` without entropy-decoding payloads,
/// advancing `at` to the end of the frame and returning frame statistics.
ErrorInfo zphV2InspectFrame(
    scope const(ubyte)[] src,
    ref size_t at,
    out ZphV2InspectResult info) pure nothrow @nogc
{
    info = ZphV2InspectResult.init;
    ZphV2FrameHeader h;
    auto hErr = parseV2FrameHeader(src, at, h);
    if (!hErr.ok)
        return hErr;

    at += h.headerBytes;
    info.hasChecksum = h.hasChecksum;
    info.windowLog = h.windowLog;

    ulong frameProd = 0;
    while (true)
    {
        if (h.hasContentSize && frameProd >= h.contentSize)
            break;
        if (at >= src.length)
            return corrupt("truncated zph v2 frame during inspect");

        ZphV2BlockType btype;
        ZphV2Filter filter;
        bool syncPoint = false;
        if (!unpackV2BlockHeader(src[at++], btype, filter, syncPoint))
            return corrupt("invalid zph v2 block header");
        if (btype == ZphV2BlockType.endOfFrame)
        {
            if (h.hasContentSize)
                return corrupt("0xFF block forbidden when contentSize is present");
            break;
        }

        ulong decSize = 0;
        if (!getVarint(src, at, decSize) || decSize == 0 || decSize > zphV2BlockMax)
            return corrupt("invalid zph v2 block decodedSize");
        if (decSize > ulong.max - frameProd)
            return corrupt("zph v2 inspect size overflow");
        if (h.hasContentSize && frameProd + decSize > h.contentSize)
            return corrupt("zph v2 inspect block exceeds contentSize");

        final switch (btype)
        {
            case ZphV2BlockType.raw:
                if (src.length - at < decSize)
                    return corrupt("truncated raw block in zph v2 inspect");
                at += cast(size_t) decSize;
                ++info.rawBlocks;
                break;
            case ZphV2BlockType.rle:
                if (at >= src.length)
                    return corrupt("truncated rle block in zph v2 inspect");
                ++at;
                ++info.rleBlocks;
                break;
            case ZphV2BlockType.compressed:
                ulong compSize = 0;
                if (!getVarint(src, at, compSize) || compSize == 0
                    || compSize > src.length - at)
                    return corrupt("invalid compressed block size in zph v2 inspect");
                at += cast(size_t) compSize;
                break;
            case ZphV2BlockType.endOfFrame:
                assert(false);
        }
        ++info.blocks;
        frameProd += decSize;
    }

    if (h.hasChecksum)
    {
        if (src.length - at < 8)
            return corrupt("truncated zph v2 checksum in inspect");
        at += 8;
    }

    info.contentSize = frameProd;
    return noError;
}

@safe unittest
{
    import zipd.compressor.xxhash : xxh64;
    import zipd.compressor.zph_format : putVarint;
    import zipd.compressor.zph_table : store32LE;

    ubyte[256] buf = 0;
    size_t pos = 0;

    // 1. Minimal empty frame without contentSize (`0xFF` terminator) + XXH64
    buf[0 .. 4] = zphMagic[];
    buf[4] = zphV2Version;
    buf[5] = zphV2FlagChecksum;
    buf[6] = 12;
    buf[7] = 0xFF;
    immutable ulong emptyHash = xxh64([]);
    store32LE(buf[], 8, cast(uint)(emptyHash & 0xFFFF_FFFFu));
    store32LE(buf[], 12, cast(uint)(emptyHash >> 32));
    pos = 16;

    ubyte[64] outBuf = 0;
    auto decEmpty = zphV2Decode(buf[0 .. pos], outBuf[]);
    assert(decEmpty.ok && decEmpty.value.produced == 0
        && decEmpty.value.consumed == 16 && decEmpty.value.frames == 1);

    // 2. Reject 0xFF when hasContentSize is set
    pos = 0;
    buf[0 .. 4] = zphMagic[];
    buf[4] = zphV2Version;
    buf[5] = zphV2FlagContentSize;
    buf[6] = 12;
    pos = 7;
    assert(putVarint(buf[], pos, 5));
    buf[pos++] = 0xFF;
    assert(zphV2Decode(buf[0 .. pos], outBuf[]).error.kind == ErrorKind.corruptInput);

    // 3. Raw + RLE + Delta1 filtered frame + XXH64 + inspect check
    static immutable ubyte[12] orig = [10, 13, 16, 19, 22, 25, 28, 31, 42, 42, 42, 42];
    ubyte[8] deltaEncoded = [10, 3, 3, 3, 3, 3, 3, 3];

    pos = 0;
    buf[0 .. 4] = zphMagic[];
    buf[4] = zphV2Version;
    buf[5] = zphV2FlagChecksum | zphV2FlagContentSize;
    buf[6] = 10;
    pos = 7;
    assert(putVarint(buf[], pos, orig.length));
    // Block 1: raw with delta1 filter
    buf[pos++] = cast(ubyte)(ZphV2BlockType.raw | (ZphV2Filter.delta1 << 2));
    assert(putVarint(buf[], pos, 8));
    buf[pos .. pos + 8] = deltaEncoded[];
    pos += 8;
    // Block 2: rle with byte 42
    buf[pos++] = cast(ubyte)(ZphV2BlockType.rle | 0x20u); // syncPoint = 1
    assert(putVarint(buf[], pos, 4));
    buf[pos++] = 42;
    // Checksum
    immutable ulong origHash = xxh64(orig[]);
    store32LE(buf[], pos, cast(uint)(origHash & 0xFFFF_FFFFu));
    store32LE(buf[], pos + 4, cast(uint)(origHash >> 32));
    pos += 8;

    size_t inspAt = 0;
    ZphV2InspectResult insp;
    assert(zphV2InspectFrame(buf[0 .. pos], inspAt, insp).ok);
    assert(inspAt == pos && insp.blocks == 2 && insp.rawBlocks == 1
        && insp.rleBlocks == 1 && insp.contentSize == 12 && insp.hasChecksum);

    auto dec = zphV2Decode(buf[0 .. pos], outBuf[]);
    assert(dec.ok && dec.value.produced == 12 && outBuf[0 .. 12] == orig[]);

    // Corrupt checksum rejected cleanly with ErrorKind.checksum
    buf[pos - 1] ^= 0x01;
    assert(zphV2Decode(buf[0 .. pos], outBuf[]).error.kind == ErrorKind.checksum);
}
