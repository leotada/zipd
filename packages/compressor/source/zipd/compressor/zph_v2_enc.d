/**
 * ZPH v2 frame encoder (`ZPH_V2_SPEC.md` §§2–8, §10).
 *
 * Supports raw, RLE, and compressed blocks, automatic/forced pre-filters
 * (BCJ x86-64, BCJ ARM64, Delta-1/2/4/8), deterministic syncPoint resets,
 * multi-block LZ window history, lazy hash-chain + 7-repeat match parsing,
 * all literal transforms/contexts (order0, pos4, batchO1, inlineO1, inlineRef,
 * subAll, subFirst, preset/custom ctxMap, repeat), 4-way batch sequence
 * coding (LL, ML with mlCtx, OF with ofCtx, optional Align nibbles, forward
 * 64-bit ExtraBits), and multi-frame SIDX output.
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_v2_enc;

import zipd.compressor.errors : ErrorInfo, ErrorKind, Result, failure, noError,
    success;
import zipd.compressor.xxhash : xxh64;
import zipd.compressor.zph_ans : log2Price;
import zipd.compressor.zph_extrabits : ExtraBitsWriter;
import zipd.compressor.zph_format : putVarint, zphMagic;
import zipd.compressor.zph_match : zphCommonLen, zphNoPos;
import zipd.compressor.zph_table : chooseTableLog, normalizeCounts, store32LE,
    tableCodedCost, writeFamilyDesc, writeTableDesc, zphMaxLog,
    zphMaxLogForTables, zphMinLog, zphPriceOne;
import zipd.compressor.zph_tans : TansEncTable, buildTansEncTable,
    tansEncode1StateCtxWithTable, tansEncodeCtxWithTable,
    tansEncodeO1WithTable, tansEncodeWithTable;
import zipd.compressor.zph_v2_filters : applyV2FilterEncode, detectV2Filter;
import zipd.compressor.zph_v2_format : ZphSidxEntry, ZphV2AlignMode,
    ZphV2BlockType, ZphV2Filter, ZphV2LitCoding, ZphV2LitContext,
    ZphV2LitTransform, ZphV2SeqMode, packV2BlockHeader, v2LenBaseTable,
    v2LenBitsTable, v2LenCode, v2MlBaseTable, v2MlBitsTable, v2MlCodeOf,
    v2OfBucket, v2OffBaseTable, v2OffBitsTable, v2OffCode, v2UpdateReps,
    writeV2CtxMap, writeV2SidxFooter, zphV2AlignSymbols, zphV2AlignThreshold,
    zphV2BlockMax, zphV2EndOfFrame, zphV2FlagChecksum, zphV2FlagContentSize,
    zphV2InitialReps, zphV2LenSymbols, zphV2MaxWindowLog, zphV2MinWindowLog,
    zphV2MlSymbols, zphV2NumReps, zphV2OffSymbols, zphV2PresetCtxMap,
    zphV2Version;
import zipd.compressor.zph_v2_opt : V2BinTree, V2BlockSpan, V2BlockStats,
    V2EncSeq, V2Match, V2OptWorkspace, V2Prices, collectV2BlockMatches,
    isV2BlockIncompressible, optimalParseV2, planV2BlockSplits, v2OptNoPos;
import zipd.compressor.zph_v2_rmf : buildV2Rmf, collectV2BlockMatchesRmf,
    warmUpV2NearHashes;

@safe:

/// Encoder configuration and deterministic testing overrides (`-1` = auto).
struct ZphV2EncOptions
{
    uint level = 6;
    bool hasChecksum = true;
    bool hasContentSize = true;
    uint windowLog = 0; // 0 = automatic from level & input size
    size_t maxBlockSize = zphV2BlockMax;
    size_t syncInterval = 0; // 0 = automatic from level; size_t.max = disabled
    bool enableInlineModes = false;
    bool disableBlockSplit = false;
    bool disableFastBypass = false;

    int forceBlockType = -1;     // ZphV2BlockType (0..2)
    int forceFilter = -1;        // ZphV2Filter (0..6)
    int forceLitCoding = -1;     // 0=raw, 1=rle, 2=tans, 3=repeat
    int forceLitTransform = -1;  // ZphV2LitTransform (0..2)
    int forceLitContext = -1;    // ZphV2LitContext (0..4)
    int forceKLog = -1;          // 1..3
    int forceCustomCtxMap = -1;  // 0=preset, 1=custom clustered
    int forceReuseMap = -1;      // 0=emit ctxMap, 1=reuse when available
    int forceMlCtx = -1;         // 0=off, 1=on
    int forceOfCtx = -1;         // 0=off, 1=on
    int forceAlign = -1;         // 0=off, 1=auto/rle/new, 2=new, 3=repeat
    int forceSeqRepeat = -1;     // 0=never, 1=prefer repeat when valid
}

private alias EncSeq = V2EncSeq;

private struct LitMeta
{
    ubyte val;
    ubyte refByte;
    ubyte prevLz;
    ubyte posMod4;
    bool isFirst;
}

private struct LitSavedTable
{
    bool valid;
    ZphV2LitContext context;
    uint kLog;
    uint probLog;
    ubyte rleMask;
    ubyte[8] rleSyms;
    ushort[256][8] norm;
    TansEncTable et;
}

private struct SeqSavedTable
{
    bool valid;
    bool ctxFlag;
    uint numTables;
    uint probLog;
    ubyte rleMask;
    ubyte[8] rleSyms;
    ushort[256][4] norm;
    TansEncTable et;
}

/// Snapshot of repeat-state metadata preserved across blocks until syncPoint.
private struct V2EncRepeatState
{
    LitSavedTable litSaved;
    bool hasFirstSaved;
    ushort[256] firstNorm;
    uint firstProbLog;
    TansEncTable firstEt;

    bool hasCtxMap;
    uint ctxKLog;
    ubyte[256] ctxMap;

    SeqSavedTable llSaved;
    SeqSavedTable mlSaved;
    SeqSavedTable ofSaved;
    SeqSavedTable alSaved;
}

/// Reusable encoder state; keeps allocations across blocks and frames.
struct ZphV2EncState
{
    uint[zphV2NumReps] reps = zphV2InitialReps;

    V2EncRepeatState saved;

    // Reusable working buffers
    ubyte[] lzInput;
    uint[] head;
    uint[] chain;
    uint[] head2;
    uint[] head3;
    uint[] head4;
    uint[] chain4;
    uint[] son;
    uint[] btSon; // `son` doubles as the single-thread RMF table
    uint[] mStart;
    V2Match[] mList;
    V2OptWorkspace optWs;
    V2Prices optPrices;
    V2Prices carriedPrices;
    V2BlockStats carriedStats;
    ulong carriedCostPerByte;
    bool haveCarriedPrices;
    EncSeq[] seqs;
    EncSeq[] seqsAlt;
    EncSeq[] seqsPassAlt;
    LitMeta[] lits;
    ubyte[] firstArr;
    ubyte[] contArr;
    ubyte[] contRef;
    ubyte[] contPrevLz;
    ubyte[] contPos4;
    ubyte[][4] pos4Buckets;
    ubyte[] ctxScratch;
    ubyte[] llCodes;
    ubyte[] mlCodes;
    ubyte[] ofCodes;
    uint[] ofExtra;
    ubyte[] alNibbles;
    ubyte[] streamBuf;
    ubyte[] extraBuf;
    ubyte[] blockBuf;
    ubyte[] descBuf;

    void resetSyncPoint() pure nothrow @nogc
    {
        reps = zphV2InitialReps;
        saved.litSaved.valid = false;
        saved.hasFirstSaved = false;
        saved.hasCtxMap = false;
        saved.ctxKLog = 0;
        saved.llSaved.valid = false;
        saved.mlSaved.valid = false;
        saved.ofSaved.valid = false;
        saved.alSaved.valid = false;
        haveCarriedPrices = false;
    }

    void resetFrame() pure nothrow @nogc
    {
        resetSyncPoint();
    }
}

private void ensureSlice(T)(ref T[] arr, size_t need) pure nothrow
{
    if (arr.length < need)
        arr = new T[need];
}

private uint load32(scope const(ubyte)[] d, size_t p) pure nothrow @nogc
{
    pragma(inline, true);
    immutable ubyte[4] b = d[p .. p + 4];
    return b[0] | (cast(uint) b[1] << 8)
        | (cast(uint) b[2] << 16) | (cast(uint) b[3] << 24);
}

private uint hash4Bits(scope const(ubyte)[] d, size_t p, uint bits) pure nothrow @nogc
{
    pragma(inline, true);
    return (load32(d, p) * 2654435761u) >> (32 - bits);
}

/// Conservative upper bound on `zphV2EncodeFrame` output bytes for `n` input bytes.
size_t zphV2EncodeBound(size_t n, size_t maxBlockSize = zphV2BlockMax)
    pure nothrow @nogc
{
    immutable size_t bs = maxBlockSize == 0 ? zphV2BlockMax
        : (maxBlockSize > zphV2BlockMax ? zphV2BlockMax : maxBlockSize);
    immutable size_t minBlk = bs < 16_384 ? bs : 16_384;
    immutable size_t blocks = (n + minBlk - 1) / minBlk;
    return n + (blocks + 1) * 16 + 128;
}

package enum V2ParserKind : ubyte
{
    lazy_ = 0,
    optimal1 = 1,
    optimal2 = 2,
    fast_ = 3,
}

package bool isNonOptimalParser(V2ParserKind p) pure nothrow @nogc
{
    pragma(inline, true);
    return p == V2ParserKind.lazy_ || p == V2ParserKind.fast_;
}

package enum V2MatchFinder : ubyte
{
    hash = 0, // fast/lazy parsers, own hash tables
    binTree = 1, // per Sync-Group binary tree (local window)
    rmf = 2, // global Radix Match Finder over the whole frame
}

/// Local binary-tree window and how much history it indexes before a Sync Group.
private enum uint v2TreeWindowLog = 21;
private enum size_t v2TreeWarmup = 1u << 19;

/// Level-derived window/hash/search parameters for ZPH v2 (`ZPH_V2_SPEC.md` §10.4).
package struct V2LevelCfg
{
    uint windowLog;
    uint hashLog;
    uint chainLog;
    uint depth;
    uint lazySteps; // 0 = greedy, 1 = lazy1, 2 = lazy2
    bool useHead2;
    V2ParserKind parser;
    uint niceLen;
    uint passes;
    uint tries;
    bool enableSplit;
    size_t syncInterval;
    uint rmfDepth;
    uint rmfSteps;
    uint chain4Steps;
    V2MatchFinder finder;
    uint sufLen; // matches this long end the search; 0 = niceLen
}

package V2LevelCfg v2LevelConfig(uint level, size_t inputLen, uint optWindowLog)
    pure nothrow @nogc
{
    if (level < 1)
        level = 1;
    if (level > 9)
        level = 9;

    static immutable V2LevelCfg[9] presets = [
        V2LevelCfg(22, 15,  0,   2, 0, false, V2ParserKind.fast_,     64, 0, 1, false,  4u << 20,  0,  0,  0, V2MatchFinder.hash, 0), // 1
        V2LevelCfg(21, 18, 17,  10, 1, false, V2ParserKind.lazy_,     64, 0, 1, false,  2u << 20,  0,  0,  0, V2MatchFinder.hash, 0), // 2
        V2LevelCfg(22, 19, 18,  16, 2, true,  V2ParserKind.lazy_,     64, 0, 1, false,  2u << 20,  0,  0,  0, V2MatchFinder.hash, 0), // 3
        V2LevelCfg(23, 19,  0,  6, 0, true,  V2ParserKind.optimal1,  64, 1, 1, true,   4u << 20, 12,  6,  4, V2MatchFinder.binTree, 0), // 4
        V2LevelCfg(24, 20, 0, 32, 0, true, V2ParserKind.optimal2, 96, 2, 1, true, 2u << 20, 16,  4,  3, V2MatchFinder.rmf, 48), // 5
        V2LevelCfg(25, 20, 0, 48, 0, true, V2ParserKind.optimal2, 128, 2, 1, true, 2u << 20, 20,  4,  3, V2MatchFinder.rmf, 64), // 6
        V2LevelCfg(26, 21, 0, 64, 0, true, V2ParserKind.optimal2, 192, 2, 1, true, 4u << 20, 24, 16, 12, V2MatchFinder.rmf, 64), // 7
        V2LevelCfg(26, 21, 0, 96, 0, true, V2ParserKind.optimal2, 192, 2, 1, true, 4u << 20, 28, 20, 16, V2MatchFinder.rmf, 64), // 8
        V2LevelCfg(28, 22, 0, 128, 0, true, V2ParserKind.optimal2, 256, 2, 2, true, 4u << 20, 32, 24, 20, V2MatchFinder.rmf, 64), // 9
    ];

    V2LevelCfg cfg = presets[level - 1];
    uint needLog = zphV2MinWindowLog;
    while (needLog < zphV2MaxWindowLog && (size_t(1) << needLog) < inputLen)
        ++needLog;

    if (optWindowLog >= zphV2MinWindowLog && optWindowLog <= zphV2MaxWindowLog)
        cfg.windowLog = optWindowLog;
    else if (needLog < cfg.windowLog)
        cfg.windowLog = needLog;

    if (cfg.hashLog > needLog + 1)
        cfg.hashLog = needLog + 1 < 12 ? 12 : needLog + 1;
    if (cfg.chainLog > cfg.windowLog)
        cfg.chainLog = cfg.windowLog;
    return cfg;
}

/// Compute offset code `0..62` for `(litLen, offset)` given current `reps`.
private uint findV2OffCode(
    ref const(uint[7]) reps,
    uint litLen,
    uint offset,
    out uint ofx) pure nothrow @nogc
{
    pragma(inline, true);
    if (litLen > 0)
    {
        foreach (k; 0 .. zphV2NumReps)
        {
            if (reps[k] == offset)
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
            if (reps[k + 1] == offset)
            {
                ofx = 0;
                return k;
            }
        }
        immutable uint r0Minus1 = reps[0] > 1 ? reps[0] - 1 : 1;
        if (r0Minus1 == offset)
        {
            ofx = 0;
            return 6;
        }
    }

    immutable uint code = v2OffCode(offset);
    ofx = offset - v2OffBaseTable[code];
    return code;
}

private uint estimateOffBitsCost(
    ref const(uint[7]) reps,
    uint litLen,
    uint offset) pure nothrow @nogc
{
    pragma(inline, true);
    uint ofx = 0;
    immutable uint code = findV2OffCode(reps, litLen, offset, ofx);
    if (code < 7)
        return 3 + code / 2;
    return 5 + v2OffBitsTable[code];
}

private struct BestMatchAt
{
    uint len;
    uint off;
    int gain;
}

pragma(inline, true)
private BestMatchAt probeBestMatch(
    scope const(ubyte)[] data,
    size_t pos,
    size_t blockEnd,
    size_t window,
    ref const(uint[7]) reps,
    bool hasPendingLit,
    scope const(uint)[] head,
    scope const(uint)[] chain,
    scope const(uint)[] head2,
    uint hashLog,
    size_t chainMask,
    uint depth) pure nothrow @nogc
{
    BestMatchAt best;
    best.gain = int.min;
    immutable size_t limit = blockEnd - pos;
    if (limit == 0)
        return best;

    void consider(uint off, uint len, uint ob)
    {
        pragma(inline, true);
        immutable uint mlC = v2MlCodeOf(len - 1);
        immutable int score = cast(int)(len * 8) - cast(int)(ob + v2MlBitsTable[mlC] + 6);
        if (score > 0 && score > best.gain)
        {
            best.len = len;
            best.off = off;
            best.gain = score;
        }
    }

    // Probe 7 repeat offsets (allowing short 2B..3B repeats when profitable, and 1B rep0).
    immutable size_t maxHist = pos < window ? pos : window;
    foreach (k; 0 .. zphV2NumReps)
    {
        immutable uint d = (k == 6 && !hasPendingLit)
            ? (reps[0] > 1 ? reps[0] - 1 : 1)
            : reps[k];
        if (d == 0 || d > maxHist)
            continue;
        immutable size_t src = pos - d;
        immutable size_t minL = (k == 0 && hasPendingLit) ? 1 : 2;
        if (limit < minL || data[src] != data[pos]
            || (minL >= 2 && data[src + 1] != data[pos + 1]))
            continue;
        immutable uint len = zphCommonLen(data, src, pos, limit);
        if (len >= minL)
            consider(d, len, cast(uint)(3 + k / 2));
    }

    // Optional near 2-byte/3-byte match probe via head2[65536] (level 3).
    if (head2.length >= 65_536 && limit >= 2 && pos + 2 <= data.length)
    {
        immutable uint c2 = head2[data[pos] | (cast(uint) data[pos + 1] << 8)];
        if (c2 != zphNoPos && c2 < pos && pos - c2 <= 2048 && pos - c2 <= maxHist
            && data[c2] == data[pos] && data[c2 + 1] == data[pos + 1])
        {
            immutable uint l2 = 2 + zphCommonLen(data, c2 + 2, pos + 2, limit - 2);
            immutable uint off2 = cast(uint)(pos - c2);
            consider(off2, l2, estimateOffBitsCost(reps, hasPendingLit ? 1 : 0, off2));
        }
    }

    // Probe 4-byte hash chain matches.
    if (limit >= 4 && pos + 4 <= data.length)
    {
        immutable uint val4 = load32(data, pos);
        uint cand = head[hash4Bits(data, pos, hashLog)];
        immutable size_t minPos = pos > window ? pos - window : 0;
        immutable size_t minChain = pos > chainMask ? pos - chainMask : 0;
        foreach (_; 0 .. depth)
        {
            if (cand == zphNoPos || cand >= pos || cand < minPos || cand < minChain)
                break;
            if ((best.len < 4 || (best.len < limit && data[cand + best.len] == data[pos + best.len]))
                && load32(data, cand) == val4)
            {
                immutable uint len = 4 + zphCommonLen(data, cand + 4, pos + 4, limit - 4);
                immutable uint off4 = cast(uint)(pos - cand);
                consider(off4, len, estimateOffBitsCost(reps, hasPendingLit ? 1 : 0, off4));
                if (len >= limit)
                    break;
            }
            cand = chain[cand & chainMask];
        }
    }

    return best;
}

pragma(inline, true)
private void insertHashUpTo(
    scope const(ubyte)[] data,
    ref size_t nextPos,
    size_t stopPos,
    scope uint[] head,
    scope uint[] chain,
    scope uint[] head2,
    uint hashLog,
    size_t chainMask) pure nothrow @nogc
{
    immutable size_t last4 = data.length >= 4 ? data.length - 3 : 0;
    immutable size_t lim = stopPos < last4 ? stopPos : last4;
    immutable bool updH2 = head2.length >= 65_536;
    for (; nextPos < lim; ++nextPos)
    {
        if (updH2)
            head2[data[nextPos] | (cast(uint) data[nextPos + 1] << 8)] = cast(uint) nextPos;
        immutable uint h = hash4Bits(data, nextPos, hashLog);
        chain[nextPos & chainMask] = head[h];
        head[h] = cast(uint) nextPos;
    }
    if (nextPos < stopPos)
        nextPos = stopPos;
}

private size_t parseV2LazyBlock(
    ref ZphV2EncState st,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    ref size_t hashNext,
    V2LevelCfg cfg,
    size_t window,
    scope uint[7] initReps,
    ref uint[7] outReps) pure nothrow
{
    outReps = initReps;
    immutable size_t blkLen = be - bs;
    ensureSlice(st.seqs, blkLen / 2 + 4);

    immutable size_t chainMask = (size_t(1) << cfg.chainLog) - 1;
    scope uint[] head = st.head[0 .. size_t(1) << cfg.hashLog];
    scope uint[] chain = st.chain[0 .. size_t(1) << cfg.chainLog];
    scope uint[] head2 = cfg.useHead2 ? st.head2[0 .. 65_536] : null;

    immutable uint skipThresh = cfg.lazySteps == 0 ? 192
        : (cfg.lazySteps == 1 ? 256 : 512);

    size_t nSeq = 0;
    size_t pos = bs;
    size_t anchor = bs;

    while (pos < be)
    {
        insertHashUpTo(data, hashNext, pos, head, chain, head2, cfg.hashLog, chainMask);
        auto cur = probeBestMatch(data, pos, be, window, outReps,
            pos > anchor, head, chain, head2, cfg.hashLog, chainMask, cfg.depth);
        if (cur.len == 0)
        {
            ++pos;
            continue;
        }

        foreach (_step; 0 .. cfg.lazySteps)
        {
            if (pos + 1 >= be)
                break;
            insertHashUpTo(data, hashNext, pos + 1, head, chain, head2,
                cfg.hashLog, chainMask);
            auto nextM = probeBestMatch(data, pos + 1, be, window, outReps,
                true, head, chain, head2, cfg.hashLog, chainMask, cfg.depth);
            if (nextM.gain > cur.gain + 8)
            {
                ++pos;
                cur = nextM;
            }
            else
            {
                break;
            }
        }

        immutable uint litLen = cast(uint)(pos - anchor);
        uint ofx = 0;
        immutable uint ofC = findV2OffCode(outReps, litLen, cur.off, ofx);
        v2UpdateReps(outReps, litLen, ofC, ofx);

        st.seqs[nSeq++] = EncSeq(litLen, cur.len, cur.off);
        immutable size_t mEnd = pos + cur.len;
        if (cur.len > skipThresh)
        {
            insertHashUpTo(data, hashNext, pos + 1, head, chain, head2,
                cfg.hashLog, chainMask);
            if (mEnd > pos + 3)
            {
                hashNext = mEnd - 2;
                insertHashUpTo(data, hashNext, mEnd, head, chain, head2,
                    cfg.hashLog, chainMask);
            }
        }
        else if (cfg.lazySteps == 0 && cur.len > 16)
        {
            insertHashUpTo(data, hashNext, pos + 1, head, chain, head2,
                cfg.hashLog, chainMask);
            immutable size_t last4 = data.length >= 4 ? data.length - 3 : 0;
            immutable size_t strideEnd = (mEnd > 2 ? mEnd - 2 : 0) < last4
                ? (mEnd > 2 ? mEnd - 2 : 0)
                : last4;
            for (; hashNext < strideEnd; hashNext += 2)
            {
                immutable uint h = hash4Bits(data, hashNext, cfg.hashLog);
                chain[hashNext & chainMask] = head[h];
                head[h] = cast(uint) hashNext;
            }
            if (mEnd > 2)
                insertHashUpTo(data, hashNext, mEnd, head, chain, head2,
                    cfg.hashLog, chainMask);
        }
        pos = mEnd;
        anchor = pos;
    }

    insertHashUpTo(data, hashNext, be, head, chain, head2, cfg.hashLog, chainMask);
    return nSeq;
}

/// Fast 2-slot hash greedy parser for Level 1 (no chain table, step acceleration,
/// fast rep-match check, and backward match extension).
private size_t parseV2FastBlock(
    ref ZphV2EncState st,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    V2LevelCfg cfg,
    size_t window,
    scope uint[7] initReps,
    ref uint[7] outReps) pure nothrow
{
    outReps = initReps;
    immutable size_t blkLen = be - bs;
    immutable size_t maxSeqs = blkLen / 4 + 4;
    ensureSlice(st.seqs, maxSeqs);
    ensureSlice(st.llCodes, maxSeqs);
    ensureSlice(st.mlCodes, maxSeqs);
    ensureSlice(st.ofCodes, maxSeqs);
    ensureSlice(st.ofExtra, maxSeqs);

    immutable uint hashLog = cfg.hashLog;
    immutable uint hashShift = 32 - hashLog;
    scope uint[] head = st.head[0 .. size_t(2) << hashLog];

    size_t nSeq = 0;
    size_t pos = bs;
    size_t anchor = bs;
    uint searchMisses = 0;

    while (pos + 4 <= be)
    {
        immutable uint val4 = load32(data, pos);
        immutable size_t b = cast(size_t)((val4 * 2654435761u) >> hashShift) << 1;

        // Fast repeat-offset probe (rep0 when literals precede, else rep1).
        immutable uint rep = (pos > anchor) ? outReps[0] : outReps[1];
        if (rep > 0 && rep <= pos && rep <= window && load32(data, pos - rep) == val4)
        {
            immutable uint mLen = 4 + zphCommonLen(data, pos - rep + 4, pos + 4, be - pos - 4);
            immutable uint litLen = cast(uint)(pos - anchor);
            if (litLen == 0)
            {
                immutable uint tmp = outReps[1];
                outReps[1] = outReps[0];
                outReps[0] = tmp;
            }

            st.llCodes[nSeq] = cast(ubyte) v2LenCode(litLen);
            st.mlCodes[nSeq] = cast(ubyte) v2MlCodeOf(mLen - 1);
            st.ofCodes[nSeq] = 0;
            st.ofExtra[nSeq] = 0;
            st.seqs[nSeq++] = EncSeq(litLen, mLen, rep);
            head[b + 1] = head[b];
            head[b] = cast(uint) pos;
            immutable size_t mEnd = pos + mLen;
            if (mEnd >= 2 && mEnd + 2 <= data.length)
            {
                immutable size_t bh = cast(size_t) hash4Bits(data, mEnd - 2, hashLog) << 1;
                head[bh + 1] = head[bh];
                head[bh] = cast(uint)(mEnd - 2);
            }
            pos = mEnd;
            anchor = pos;
            searchMisses = 0;
            continue;
        }

        immutable uint c0 = head[b];
        immutable uint c1 = head[b + 1];
        head[b + 1] = c0;
        head[b] = cast(uint) pos;

        uint bestLen = 0;
        uint bestCand = 0;
        if (c0 != zphNoPos && c0 < pos && pos - c0 <= window && load32(data, c0) == val4)
        {
            bestLen = 4 + zphCommonLen(data, c0 + 4, pos + 4, be - pos - 4);
            bestCand = c0;
        }
        if (bestLen < 32 && c1 != zphNoPos && c1 < pos && pos - c1 <= window
            && (bestLen == 0 || (pos + bestLen < be && data[c1 + bestLen] == data[pos + bestLen]))
            && load32(data, c1) == val4)
        {
            immutable uint l1 = 4 + zphCommonLen(data, c1 + 4, pos + 4, be - pos - 4);
            if (bestLen == 0 || l1 > bestLen + 1)
            {
                bestLen = l1;
                bestCand = c1;
            }
        }

        if (bestLen > 0)
        {
            size_t mStart = pos;
            size_t cStart = bestCand;
            uint mLen = bestLen;
            while (mStart > anchor && cStart > 0 && data[cStart - 1] == data[mStart - 1])
            {
                --mStart;
                --cStart;
                ++mLen;
            }

            immutable uint litLen = cast(uint)(mStart - anchor);
            immutable uint off = cast(uint)(mStart - cStart);
            uint ofx = 0;
            immutable uint ofC = findV2OffCode(outReps, litLen, off, ofx);
            v2UpdateReps(outReps, litLen, ofC, ofx);

            st.llCodes[nSeq] = cast(ubyte) v2LenCode(litLen);
            st.mlCodes[nSeq] = cast(ubyte) v2MlCodeOf(mLen - 1);
            st.ofCodes[nSeq] = cast(ubyte) ofC;
            st.ofExtra[nSeq] = ofx;
            st.seqs[nSeq++] = EncSeq(litLen, mLen, off);
            immutable size_t mEnd = mStart + mLen;
            if (mEnd >= 2 && mEnd + 2 <= data.length)
            {
                immutable size_t bh = cast(size_t) hash4Bits(data, mEnd - 2, hashLog) << 1;
                head[bh + 1] = head[bh];
                head[bh] = cast(uint)(mEnd - 2);
            }
            pos = mEnd;
            anchor = pos;
            searchMisses = 0;
            continue;
        }

        ++searchMisses;
        immutable size_t step = 1 + (searchMisses >> 7);
        pos += step < 16 ? step : 16;
    }

    return nSeq;
}

/// Gathers every literal byte together with its LZ refByte, prev LZ byte, pos4, and subFirst tag.
private size_t collectV2Literals(
    ref ZphV2EncState st,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    scope const(EncSeq)[] seqs,
    uint[7] reps) pure nothrow
{
    ensureSlice(st.lits, be - bs);
    size_t n = 0;
    size_t p = bs;

    void pushRange(size_t count, bool markFirst)
    {
        immutable uint r0 = reps[0];
        foreach (k; 0 .. count)
        {
            immutable size_t cur = p + k;
            immutable ubyte refB = r0 <= cur ? data[cur - r0] : 0;
            immutable ubyte prev = cur > 0 ? data[cur - 1] : 0;
            st.lits[n++] = LitMeta(data[cur], refB, prev,
                cast(ubyte)(cur & 3), markFirst && k == 0);
        }
        p += count;
    }

    foreach (i, sq; seqs)
    {
        pushRange(sq.litLen, i >= 1);
        uint ofx = 0;
        immutable uint ofC = findV2OffCode(reps, sq.litLen, sq.offset, ofx);
        v2UpdateReps(reps, sq.litLen, ofC, ofx);
        p += sq.matchLen;
    }
    pushRange(be - p, seqs.length > 0);
    return n;
}

/// Checks if a single symbol sequence is RLE or needs normalization.
private ErrorInfo buildNormForBucket(
    scope const(uint)[] counts,
    uint maxSym,
    uint probLog,
    scope ushort[] norm,
    out bool isRle,
    out ubyte rleSym) pure nothrow @nogc
{
    isRle = false;
    rleSym = 0;
    norm[] = 0;

    size_t total = 0;
    uint distinct = 0;
    uint topSym = 0;
    uint lastSym = 0;
    foreach (s; 0 .. maxSym)
    {
        if (counts[s] > 0)
        {
            total += counts[s];
            ++distinct;
            lastSym = s;
            topSym = s;
        }
    }

    if (total == 0)
    {
        isRle = true;
        rleSym = 0;
        norm[0] = cast(ushort)(1u << probLog);
        return noError;
    }
    if (distinct == 1)
    {
        isRle = true;
        rleSym = cast(ubyte) lastSym;
        norm[lastSym] = cast(ushort)(1u << probLog);
        return noError;
    }

    return normalizeCounts(counts[0 .. topSym + 1], topSym + 1, total,
        probLog, norm[0 .. topSym + 1]);
}

private bool canRepeatLit(
    ref const(LitSavedTable) saved,
    ZphV2LitContext ctx,
    uint kLog,
    scope const(uint[256][8]) counts,
    uint numBuckets) pure nothrow @nogc
{
    if (!saved.valid || saved.context != ctx)
        return false;
    if ((ctx == ZphV2LitContext.batchO1 || ctx == ZphV2LitContext.inlineO1)
        && saved.kLog != kLog)
        return false;
    foreach (t; 0 .. numBuckets)
    {
        immutable bool isRle = (saved.rleMask & (1u << t)) != 0;
        foreach (s; 0 .. 256)
        {
            if (counts[t][s] == 0)
                continue;
            if (isRle)
            {
                if (s != saved.rleSyms[t])
                    return false;
            }
            else if (saved.norm[t][s] == 0)
            {
                return false;
            }
        }
    }
    return true;
}

private ulong repeatLitCost(
    ref const(LitSavedTable) saved,
    scope const(uint[256][8]) counts,
    uint numBuckets) pure nothrow @nogc
{
    ulong cost = 16 * zphPriceOne;
    foreach (t; 0 .. numBuckets)
    {
        if (saved.rleMask & (1u << t))
            continue;
        cost += 40 * zphPriceOne + tableCodedCost(counts[t][], 256,
            saved.norm[t][], saved.probLog);
    }
    return cost;
}

/// Deterministic integer clustering of 256 conditional previous-byte distributions
/// into `K = 1 << kLog` context buckets using coarse 16-bin L1 distance.
private void buildCustomCtxMap(
    scope const(uint[256][256]) prevCounts,
    uint kLog,
    scope ubyte[] outMap) pure nothrow @nogc
{
    immutable uint numK = 1u << kLog;
    zphV2PresetCtxMap(kLog, outMap);

    uint[256] rowTot;
    uint[16][256] rowSig;
    uint active = 0;
    foreach (p; 0 .. 256)
    {
        uint tot = 0;
        foreach (b; 0 .. 16)
        {
            uint s = 0;
            foreach (j; 0 .. 16)
                s += prevCounts[p][b * 16 + j];
            tot += s;
        }
        rowTot[p] = tot;
        if (tot > 0)
        {
            ++active;
            foreach (b; 0 .. 16)
            {
                uint s = 0;
                foreach (j; 0 .. 16)
                    s += prevCounts[p][b * 16 + j];
                rowSig[p][b] = (s * 1024u) / tot;
            }
        }
    }
    if (active <= numK)
    {
        uint idx = 0;
        foreach (p; 0 .. 256)
        {
            if (rowTot[p] > 0)
                outMap[p] = cast(ubyte)(idx++ % numK);
        }
        return;
    }

    // Seed centroids by deterministic sorted top-weight distinct signatures.
    uint[16][8] cSig;
    bool[256] usedSeed;
    foreach (k; 0 .. numK)
    {
        uint bestP = 0;
        ulong bestScore = 0;
        foreach (p; 0 .. 256)
        {
            if (rowTot[p] == 0 || usedSeed[p])
                continue;
            ulong distScore = rowTot[p];
            if (k > 0)
            {
                uint minDist = uint.max;
                foreach (c; 0 .. k)
                {
                    uint l1 = 0;
                    foreach (b; 0 .. 16)
                    {
                        immutable uint a = rowSig[p][b];
                        immutable uint z = cSig[c][b];
                        l1 += a > z ? a - z : z - a;
                    }
                    if (l1 < minDist)
                        minDist = l1;
                }
                distScore = cast(ulong) rowTot[p] * (minDist + 16u);
            }
            if (distScore > bestScore)
            {
                bestScore = distScore;
                bestP = p;
            }
        }
        usedSeed[bestP] = true;
        cSig[k][] = rowSig[bestP][];
    }

    // Two Lloyd iterations in integer arithmetic.
    foreach (_iter; 0 .. 2)
    {
        ulong[16][8] acc = 0;
        ulong[8] cTot = 0;
        foreach (p; 0 .. 256)
        {
            if (rowTot[p] == 0)
                continue;
            uint bestK = 0;
            uint bestDist = uint.max;
            foreach (k; 0 .. numK)
            {
                uint l1 = 0;
                foreach (b; 0 .. 16)
                {
                    immutable uint a = rowSig[p][b];
                    immutable uint z = cSig[k][b];
                    l1 += a > z ? a - z : z - a;
                }
                if (l1 < bestDist)
                {
                    bestDist = l1;
                    bestK = k;
                }
            }
            outMap[p] = cast(ubyte) bestK;
            cTot[bestK] += rowTot[p];
            foreach (b; 0 .. 16)
            {
                uint s = 0;
                foreach (j; 0 .. 16)
                    s += prevCounts[p][b * 16 + j];
                acc[bestK][b] += s;
            }
        }
        foreach (k; 0 .. numK)
        {
            if (cTot[k] > 0)
            {
                foreach (b; 0 .. 16)
                    cSig[k][b] = cast(uint)((acc[k][b] * 1024uL) / cTot[k]);
            }
        }
    }
}

private struct LitContPlan
{
    ZphV2LitCoding coding = ZphV2LitCoding.raw;
    ZphV2LitContext context = ZphV2LitContext.order0;
    uint kLog;
    bool reuseMap;
    ubyte[256] ctxMap;
    uint probLog;
    ubyte rleSym;
    ubyte rleMask;
    ubyte[8] rleSyms;
    ushort[256][8] norm;
    ulong totalCost = ulong.max;
}

private ulong shannonFastCost(scope const(uint)[] counts, uint maxSymbols)
    pure nothrow @nogc
{
    ulong total = 0;
    foreach (c; counts[0 .. maxSymbols])
        total += c;
    if (total == 0)
        return 0;
    immutable ulong full = log2Price(total);
    ulong cost = 0;
    foreach (c; counts[0 .. maxSymbols])
    {
        if (c > 0)
            cost += cast(ulong) c * (full - log2Price(c));
    }
    return cost;
}

private void planContLiterals(
    ref ZphV2EncState st,
    scope const(ubyte)[] vals,
    scope const(ubyte)[] refs,
    scope const(ubyte)[] prevLzs,
    scope const(ubyte)[] pos4s,
    bool allowInline,
    ZphV2EncOptions opts,
    out LitContPlan best,
    bool fastMode = false) pure nothrow
{
    best = LitContPlan.init;
    immutable size_t m = vals.length;
    if (m == 0)
    {
        best.coding = ZphV2LitCoding.raw;
        best.context = ZphV2LitContext.order0;
        best.totalCost = 0;
        return;
    }

    ensureSlice(st.descBuf, 4096);

    // Order-0 counts + fast uniformity check
    uint[256] o0Counts;
    bool allSame = true;
    immutable ubyte firstVal = vals[0];
    uint maxSym = 0;
    uint o0Pres = 0;
    foreach (b; vals)
    {
        if (b != firstVal)
            allSame = false;
        if (b > maxSym)
            maxSym = b;
        if (o0Counts[b]++ == 0)
            ++o0Pres;
    }

    // Raw candidate
    immutable ulong rawCost = cast(ulong) m * 8 * zphPriceOne + 8 * zphPriceOne;
    if (opts.forceLitCoding == ZphV2LitCoding.raw
        || ((opts.forceLitCoding < 0 || opts.forceLitCoding == ZphV2LitCoding.tans)
            && opts.forceLitContext <= 0))
    {
        best.coding = ZphV2LitCoding.raw;
        best.context = ZphV2LitContext.order0;
        best.totalCost = rawCost;
    }
    if (opts.forceLitCoding == ZphV2LitCoding.raw)
        return;

    // RLE candidate
    if (allSame && opts.forceLitCoding != ZphV2LitCoding.tans)
    {
        best.coding = ZphV2LitCoding.rle;
        best.context = ZphV2LitContext.order0;
        best.rleSym = firstVal;
        best.totalCost = 16 * zphPriceOne;
        if (opts.forceLitCoding == ZphV2LitCoding.rle)
            return;
    }

    bool considerCtx(ZphV2LitContext c)
    {
        if (opts.forceLitContext >= 0)
            return c == cast(ZphV2LitContext) opts.forceLitContext;
        if (c == ZphV2LitContext.inlineO1 || c == ZphV2LitContext.inlineRef)
            return allowInline;
        if (c == ZphV2LitContext.pos4 && opts.level < 3)
            return false;
        if (c == ZphV2LitContext.batchO1 && opts.level < 4)
            return false;
        return true;
    }

    // Helper: evaluate a K-table family candidate (`batchO1`, `inlineO1`, `pos4`, `inlineRef`, `order0`)
    void evaluateCandidate(
        ZphV2LitContext ctx,
        uint kLog,
        uint numTables,
        scope const(uint[256][8]) tblCounts,
        scope const(ubyte)[] cmap,
        bool useReuseMap,
        ulong mapWireCostBits)
    {
        // Try repeat if valid and allowed
        if ((opts.forceLitCoding == -1 || opts.forceLitCoding == ZphV2LitCoding.repeat)
            && canRepeatLit(st.saved.litSaved, ctx, kLog, tblCounts, numTables))
        {
            immutable ulong repCost = mapWireCostBits
                + repeatLitCost(st.saved.litSaved, tblCounts, numTables);
            immutable bool prefer = opts.forceLitCoding == ZphV2LitCoding.repeat
                || repCost < best.totalCost;
            if (prefer && best.coding != ZphV2LitCoding.repeat)
            {
                best.coding = ZphV2LitCoding.repeat;
                best.context = ctx;
                best.kLog = kLog;
                best.reuseMap = useReuseMap;
                if (kLog > 0)
                    best.ctxMap[] = cmap[0 .. 256];
                best.probLog = st.saved.litSaved.probLog;
                best.rleMask = st.saved.litSaved.rleMask;
                best.rleSyms = st.saved.litSaved.rleSyms;
                best.norm[0 .. numTables] = st.saved.litSaved.norm[0 .. numTables];
                best.totalCost = repCost;
                if (opts.forceLitCoding == ZphV2LitCoding.repeat)
                    return;
            }
        }
        if (opts.forceLitCoding == ZphV2LitCoding.repeat)
            return;
        if (numTables == 1 && o0Pres < 2)
            return;

        uint maxPres = 0;
        uint sumPres = 0;
        uint globalMax = 0;
        foreach (t; 0 .. numTables)
        {
            uint pr = 0;
            foreach (s; 0 .. 256)
            {
                if (tblCounts[t][s] > 0)
                {
                    ++pr;
                    if (s > globalMax)
                        globalMax = s;
                }
            }
            sumPres += pr;
            if (pr > maxPres)
                maxPres = pr;
        }
        immutable uint maxAllowed = zphMaxLogForTables(numTables);
        immutable uint pLog = fastMode
            ? zphMinLog
            : chooseTableLog(maxAllowed, m, globalMax, maxPres);

        ushort[256][8] tmpNorm;
        ubyte tmpMask = 0;
        ubyte[8] tmpSyms = 0;
        ulong hdrBytes = 0;
        ulong symCost = 0;

        if (fastMode)
        {
            if (numTables == 1)
            {
                hdrBytes = 4 + (maxPres + 1) / 2;
                symCost = shannonFastCost(tblCounts[0][], 256);
            }
            else
            {
                hdrBytes = numTables * 5 + 2 + sumPres / 2;
                foreach (t; 0 .. numTables)
                    symCost += shannonFastCost(tblCounts[t][], 256);
            }
        }
        else if (numTables == 1)
        {
            bool rle0 = false;
            ubyte rs0 = 0;
            if (!buildNormForBucket(tblCounts[0][], 256, pLog, tmpNorm[0][],
                    rle0, rs0).ok)
                return;
            auto d = writeTableDesc(tmpNorm[0][], 256, pLog, st.descBuf);
            if (!d.ok)
                return;
            hdrBytes = d.value + 3;
            symCost = tableCodedCost(tblCounts[0][], 256, tmpNorm[0][], pLog);
        }
        else
        {
            foreach (t; 0 .. numTables)
            {
                bool isR = false;
                ubyte rs = 0;
                if (!buildNormForBucket(tblCounts[t][], 256, pLog,
                        tmpNorm[t][], isR, rs).ok)
                    return;
                if (isR)
                {
                    tmpMask |= cast(ubyte)(1u << t);
                    tmpSyms[t] = rs;
                }
                else
                {
                    symCost += tableCodedCost(tblCounts[t][], 256,
                        tmpNorm[t][], pLog);
                }
            }
            auto fd = writeFamilyDesc(tmpNorm[0 .. numTables], 256, pLog, st.descBuf);
            if (!fd.ok)
                return;
            hdrBytes = fd.value + numTables * 4 + 2;
        }

        immutable ulong totCost = mapWireCostBits + hdrBytes * 8 * zphPriceOne
            + symCost;
        if (totCost < best.totalCost || opts.forceLitCoding == ZphV2LitCoding.tans)
        {
            if (totCost < best.totalCost || best.coding == ZphV2LitCoding.raw)
            {
                best.coding = ZphV2LitCoding.tans;
                best.context = ctx;
                best.kLog = kLog;
                best.reuseMap = useReuseMap;
                if (kLog > 0)
                    best.ctxMap[] = cmap[0 .. 256];
                best.probLog = pLog;
                best.rleMask = tmpMask;
                best.rleSyms = tmpSyms;
                if (!fastMode)
                    best.norm[0 .. numTables] = tmpNorm[0 .. numTables];
                best.totalCost = totCost;
            }
        }
    }

    ubyte[256] dummyMap = 0;

    // 1. Order-0
    if (considerCtx(ZphV2LitContext.order0))
    {
        uint[256][8] c0;
        c0[0][] = o0Counts[];
        evaluateCandidate(ZphV2LitContext.order0, 0, 1, c0, dummyMap[], false, 0);
    }

    // 2. Pos-4 (`framePos & 3`)
    if (considerCtx(ZphV2LitContext.pos4) && (m >= 16 || opts.forceLitContext == ZphV2LitContext.pos4))
    {
        uint[256][8] cp;
        foreach (i; 0 .. m)
            ++cp[pos4s[i] & 3][vals[i]];
        evaluateCandidate(ZphV2LitContext.pos4, 0, 4, cp, dummyMap[], false, 6 * 8 * zphPriceOne);
    }

    // 3. BatchO1 (`prev` inside `contLits` quarters) and InlineO1 (`prev` from lzInput)
    void evalO1Ctx(ZphV2LitContext o1Ctx)
    {
        if (!considerCtx(o1Ctx))
            return;
        if (opts.forceLitContext != o1Ctx && m < 32)
            return;

        uint[256][256] rawPairs;
        if (o1Ctx == ZphV2LitContext.batchO1)
        {
            if (m < 64)
            {
                ubyte prev = 0;
                foreach (b; vals)
                {
                    ++rawPairs[prev][b];
                    prev = b;
                }
            }
            else
            {
                immutable size_t q = m / 4;
                foreach (lane; 0 .. 4)
                {
                    immutable size_t qStart = lane * q;
                    immutable size_t qEnd = lane == 3 ? m : (lane + 1) * q;
                    ubyte prev = 0;
                    foreach (b; vals[qStart .. qEnd])
                    {
                        ++rawPairs[prev][b];
                        prev = b;
                    }
                }
            }
        }
        else
        {
            foreach (i; 0 .. m)
                ++rawPairs[prevLzs[i]][vals[i]];
        }

        uint kMin = 1;
        uint kMax = 3;
        if (opts.forceKLog >= 1 && opts.forceKLog <= 3)
        {
            kMin = cast(uint) opts.forceKLog;
            kMax = kMin;
        }
        else if (opts.forceLitContext < 0 && m < 192)
        {
            kMax = 2;
        }

        ubyte[640] mapWire = void;
        foreach (kl; kMin .. kMax + 1)
        {
            immutable uint K = 1u << kl;

            // Try both reuseSaved (if matching kLog) and fresh maps (preset / custom)
            if (st.saved.hasCtxMap && st.saved.ctxKLog == kl
                && (opts.forceReuseMap == -1 || opts.forceReuseMap == 1))
            {
                uint[256][8] cm;
                foreach (p; 0 .. 256)
                {
                    immutable uint k = st.saved.ctxMap[p];
                    foreach (s; 0 .. 256)
                        cm[k][s] += rawPairs[p][s];
                }
                evaluateCandidate(o1Ctx, kl, K, cm, st.saved.ctxMap[], true, 0);
            }

            if (opts.forceReuseMap == 1 && st.saved.hasCtxMap && st.saved.ctxKLog == kl)
                continue;

            foreach (modeIdx; 0 .. 2)
            {
                if (modeIdx == 0 && opts.forceCustomCtxMap == 1)
                    continue;
                if (modeIdx == 1 && (fastMode || opts.forceCustomCtxMap == 0))
                    continue;
                if (modeIdx == 1 && m < 128 && opts.forceCustomCtxMap != 1)
                    continue;

                ubyte[256] cMap = void;
                if (modeIdx == 0)
                    zphV2PresetCtxMap(kl, cMap[]);
                else
                    buildCustomCtxMap(rawPairs, kl, cMap[]);

                auto mw = writeV2CtxMap(kl, cMap[], mapWire[]);
                if (!mw.ok)
                    continue;

                uint[256][8] cm;
                foreach (p; 0 .. 256)
                {
                    immutable uint k = cMap[p];
                    foreach (s; 0 .. 256)
                        cm[k][s] += rawPairs[p][s];
                }
                evaluateCandidate(o1Ctx, kl, K, cm, cMap[], false,
                    mw.value * 8 * zphPriceOne);
            }
        }
    }

    evalO1Ctx(ZphV2LitContext.batchO1);
    evalO1Ctx(ZphV2LitContext.inlineO1);

    // 4. InlineRef (`ref >> 6`)
    if (considerCtx(ZphV2LitContext.inlineRef))
    {
        uint[256][8] cr;
        foreach (i; 0 .. m)
            ++cr[refs[i] >> 6][vals[i]];
        evaluateCandidate(ZphV2LitContext.inlineRef, 0, 4, cr, dummyMap[],
            false, 0);
    }

    if (best.totalCost == ulong.max)
    {
        best.coding = ZphV2LitCoding.raw;
        best.context = ZphV2LitContext.order0;
        best.reuseMap = false;
        best.totalCost = rawCost;
    }
}

private bool writeContLiteralStream(
    ref ZphV2EncState st,
    ref const(LitContPlan) plan,
    scope const(ubyte)[] vals,
    scope const(ubyte)[] refs,
    scope const(ubyte)[] prevLzs,
    scope const(ubyte)[] pos4s,
    scope ubyte[] dst,
    ref size_t pos) pure nothrow
{
    immutable size_t m = vals.length;
    if (m == 0)
        return true;

    if (plan.coding == ZphV2LitCoding.raw)
    {
        if (dst.length - pos < m)
            return false;
        dst[pos .. pos + m] = vals[];
        pos += m;
        return true;
    }
    if (plan.coding == ZphV2LitCoding.rle)
    {
        if (pos >= dst.length)
            return false;
        dst[pos++] = plan.rleSym;
        return true;
    }

    immutable bool isO1 = plan.context == ZphV2LitContext.batchO1
        || plan.context == ZphV2LitContext.inlineO1;

    if (isO1 && !plan.reuseMap)
    {
        auto cw = writeV2CtxMap(plan.kLog, plan.ctxMap[], dst[pos .. $]);
        if (!cw.ok)
            return false;
        pos += cw.value;
        st.saved.ctxMap[] = plan.ctxMap[];
        st.saved.ctxKLog = plan.kLog;
        st.saved.hasCtxMap = true;
    }

    immutable uint nt = plan.context == ZphV2LitContext.order0 ? 1
        : (plan.context == ZphV2LitContext.pos4 || plan.context == ZphV2LitContext.inlineRef
            ? 4 : (1u << plan.kLog));

    if (plan.coding == ZphV2LitCoding.tans)
    {
        if (nt == 1)
        {
            auto dw = writeTableDesc(plan.norm[0][], 256, plan.probLog,
                dst[pos .. $]);
            if (!dw.ok)
                return false;
            pos += dw.value;
        }
        else
        {
            auto fw = writeFamilyDesc(plan.norm[0 .. nt], 256, plan.probLog,
                dst[pos .. $]);
            if (!fw.ok)
                return false;
            pos += fw.value;
        }

        st.saved.litSaved.valid = true;
        st.saved.litSaved.context = plan.context;
        st.saved.litSaved.kLog = plan.kLog;
        st.saved.litSaved.probLog = plan.probLog;
        st.saved.litSaved.rleMask = plan.rleMask;
        st.saved.litSaved.rleSyms = plan.rleSyms;
        st.saved.litSaved.norm[0 .. nt] = plan.norm[0 .. nt];
        st.saved.litSaved.et.reset();
        foreach (t; 0 .. nt)
        {
            if (nt > 1 && (plan.rleMask & (1u << t)))
            {
                ushort[256] rNorm = 0;
                rNorm[plan.rleSyms[t]] = cast(ushort)(1u << plan.probLog);
                if (!buildTansEncTable(st.saved.litSaved.et, t, rNorm[], 256,
                        plan.probLog).ok)
                    return false;
            }
            else
            {
                if (!buildTansEncTable(st.saved.litSaved.et, t, plan.norm[t][], 256,
                        plan.probLog).ok)
                    return false;
            }
        }
    }

    ensureSlice(st.streamBuf, m * 2 + 256);

    bool emitStreamSlice(size_t sLen)
    {
        if (!putVarint(dst, pos, sLen) || dst.length - pos < sLen)
            return false;
        dst[pos .. pos + sLen] = st.streamBuf[0 .. sLen];
        pos += sLen;
        return true;
    }

    final switch (plan.context)
    {
        case ZphV2LitContext.order0:
            auto er = tansEncodeWithTable(vals, st.saved.litSaved.et, st.streamBuf, 0);
            if (!er.ok)
                return false;
            return emitStreamSlice(er.value);

        case ZphV2LitContext.batchO1:
            scope const(ubyte)[] cmap = isO1 ? plan.ctxMap[] : st.saved.ctxMap[];
            auto eo = tansEncodeO1WithTable(vals, st.saved.litSaved.et, cmap,
                st.streamBuf);
            if (!eo.ok)
                return false;
            return emitStreamSlice(eo.value);

        case ZphV2LitContext.pos4:
            size_t[4] bCnt = 0;
            foreach (p4; pos4s)
                ++bCnt[p4 & 3];
            foreach (s; 0 .. 4)
                ensureSlice(st.pos4Buckets[s], bCnt[s]);
            size_t[4] bWrite = 0;
            foreach (i; 0 .. m)
            {
                immutable uint s = pos4s[i] & 3;
                st.pos4Buckets[s][bWrite[s]++] = vals[i];
            }
            foreach (s; 0 .. 3)
            {
                if (!putVarint(dst, pos, bCnt[s]))
                    return false;
            }
            foreach (s; 0 .. 4)
            {
                if (bCnt[s] == 0 || (st.saved.litSaved.rleMask & (1u << s)))
                    continue;
                auto eb = tansEncodeWithTable(st.pos4Buckets[s][0 .. bCnt[s]],
                    st.saved.litSaved.et, st.streamBuf, s);
                if (!eb.ok || !emitStreamSlice(eb.value))
                    return false;
            }
            return true;

        case ZphV2LitContext.inlineO1:
        case ZphV2LitContext.inlineRef:
            ensureSlice(st.ctxScratch, m);
            if (plan.context == ZphV2LitContext.inlineO1)
            {
                scope const(ubyte)[] cmap = plan.ctxMap[];
                foreach (i; 0 .. m)
                    st.ctxScratch[i] = cmap[prevLzs[i]];
            }
            else
            {
                foreach (i; 0 .. m)
                    st.ctxScratch[i] = cast(ubyte)(refs[i] >> 6);
            }
            auto ei = tansEncode1StateCtxWithTable(vals, st.ctxScratch[0 .. m],
                st.saved.litSaved.et, st.streamBuf);
            if (!ei.ok)
                return false;
            return emitStreamSlice(ei.value);
    }
}

private struct LitSectionPlan
{
    ZphV2LitTransform chosenTr = ZphV2LitTransform.none;
    size_t nfOut;
    size_t ncOut;
    ZphV2LitCoding firstCoding = ZphV2LitCoding.raw;
    ubyte firstRle;
    uint firstPLog;
    ushort[256] firstNorm;
    LitContPlan chosenCont;
    ulong totalCostBits;
}

private void planV2LiteralsSection(
    ref ZphV2EncState st,
    size_t nLit,
    size_t nSeq,
    ZphV2EncOptions opts,
    out LitSectionPlan lsp,
    bool fastMode = false) pure nothrow
{
    lsp = LitSectionPlan.init;
    if (nLit == 0)
        return;

    ZphV2LitTransform chosenTr = ZphV2LitTransform.none;
    ZphV2LitCoding firstCoding = ZphV2LitCoding.raw;
    ubyte firstRle = 0;
    uint firstPLog = 0;
    ushort[256] firstNorm = 0;
    LitContPlan chosenCont;
    ulong bestGrandCost = ulong.max;

    bool allowInlineBase = opts.enableInlineModes
        || opts.forceLitContext == ZphV2LitContext.inlineO1
        || opts.forceLitContext == ZphV2LitContext.inlineRef;

    ensureSlice(st.firstArr, nLit);
    ensureSlice(st.contArr, nLit);
    ensureSlice(st.contRef, nLit);
    ensureSlice(st.contPrevLz, nLit);
    ensureSlice(st.contPos4, nLit);

    foreach (trIdx; 0 .. 3)
    {
        immutable auto tr = cast(ZphV2LitTransform) trIdx;
        if (opts.forceLitTransform >= 0 && tr != opts.forceLitTransform)
            continue;
        if (opts.forceLitTransform < 0)
        {
            if (tr == ZphV2LitTransform.subAll && opts.level < 2)
                continue;
            if (tr == ZphV2LitTransform.subFirst && opts.level < 3)
                continue;
        }
        if (tr == ZphV2LitTransform.subFirst)
        {
            if (opts.forceLitContext >= ZphV2LitContext.inlineO1)
                continue;
            if (nSeq == 0 && opts.forceLitTransform < 0)
                continue;
        }

        size_t nf = 0;
        size_t nc = 0;
        foreach (i; 0 .. nLit)
        {
            immutable auto lm = st.lits[i];
            if (tr == ZphV2LitTransform.subFirst && lm.isFirst)
            {
                st.firstArr[nf++] = cast(ubyte)(lm.val - lm.refByte);
            }
            else
            {
                st.contArr[nc] = (tr == ZphV2LitTransform.subAll)
                    ? cast(ubyte)(lm.val - lm.refByte)
                    : lm.val;
                st.contRef[nc] = lm.refByte;
                st.contPrevLz[nc] = lm.prevLz;
                st.contPos4[nc] = lm.posMod4;
                ++nc;
            }
        }

        ulong fCost = 0;
        ZphV2LitCoding fCod = ZphV2LitCoding.raw;
        ubyte fRle = 0;
        uint fLog = 0;
        ushort[256] fNorm = 0;

        if (tr == ZphV2LitTransform.subFirst && nf > 0)
        {
            fCost = cast(ulong) nf * 8 * zphPriceOne + 16 * zphPriceOne;
            uint[256] fc;
            bool sameF = true;
            immutable ubyte f0 = st.firstArr[0];
            uint fPres = 0;
            uint fMax = 0;
            foreach (b; st.firstArr[0 .. nf])
            {
                if (b != f0)
                    sameF = false;
                if (b > fMax)
                    fMax = b;
                if (fc[b]++ == 0)
                    ++fPres;
            }
            if (sameF)
            {
                fCod = ZphV2LitCoding.rle;
                fRle = f0;
                fCost = 24 * zphPriceOne;
            }
            else
            {
                bool canRepF = st.saved.hasFirstSaved;
                if (canRepF)
                {
                    foreach (s; 0 .. 256)
                    {
                        if (fc[s] > 0 && st.saved.firstNorm[s] == 0)
                        {
                            canRepF = false;
                            break;
                        }
                    }
                }
                if (canRepF)
                {
                    immutable ulong repFC = 24 * zphPriceOne
                        + tableCodedCost(fc[], 256, st.saved.firstNorm[], st.saved.firstProbLog);
                    if (opts.forceLitCoding == ZphV2LitCoding.repeat || repFC < fCost)
                    {
                        fCod = ZphV2LitCoding.repeat;
                        fCost = repFC;
                    }
                }
                if (fPres >= 2 && fCod != ZphV2LitCoding.repeat)
                {
                    if (fastMode)
                    {
                        immutable ulong tc = (4 + (fPres + 1) / 2) * 8 * zphPriceOne
                            + shannonFastCost(fc[], 256);
                        if (tc < fCost)
                        {
                            fCod = ZphV2LitCoding.tans;
                            fLog = zphMinLog;
                            fCost = tc;
                        }
                    }
                    else
                    {
                        immutable uint pl = chooseTableLog(zphMaxLog, nf, fMax, fPres);
                        ushort[256] fn;
                        bool dummyR = false;
                        ubyte dummyRs = 0;
                        if (buildNormForBucket(fc[], 256, pl, fn[], dummyR, dummyRs).ok
                            && !dummyR)
                        {
                            ensureSlice(st.descBuf, 4096);
                            auto fd = writeTableDesc(fn[], 256, pl, st.descBuf);
                            if (fd.ok)
                            {
                                immutable ulong tc = (fd.value + 3) * 8 * zphPriceOne
                                    + tableCodedCost(fc[], 256, fn[], pl);
                                if (tc < fCost || opts.forceLitCoding == ZphV2LitCoding.tans)
                                {
                                    fCod = ZphV2LitCoding.tans;
                                    fLog = pl;
                                    fNorm[] = fn[];
                                    fCost = tc;
                                }
                            }
                        }
                    }
                }
            }
        }

        LitContPlan cPlan;
        if (nc == 0)
        {
            cPlan.coding = ZphV2LitCoding.raw;
            cPlan.context = ZphV2LitContext.order0;
            cPlan.totalCost = 0;
        }
        else
        {
            planContLiterals(st, st.contArr[0 .. nc], st.contRef[0 .. nc],
                st.contPrevLz[0 .. nc], st.contPos4[0 .. nc],
                allowInlineBase && tr != ZphV2LitTransform.subFirst,
                opts, cPlan, fastMode);
        }

        immutable ulong gCost = (fCost <= ulong.max - cPlan.totalCost)
            ? fCost + cPlan.totalCost
            : ulong.max;
        if (gCost < bestGrandCost || opts.forceLitTransform == tr)
        {
            bestGrandCost = gCost;
            chosenTr = tr;
            firstCoding = fCod;
            firstRle = fRle;
            firstPLog = fLog;
            firstNorm[] = fNorm[];
            chosenCont = cPlan;
            if (opts.forceLitTransform == tr)
                break;
        }
    }

    size_t nfOut = 0;
    size_t ncOut = 0;
    foreach (i; 0 .. nLit)
    {
        immutable auto lm = st.lits[i];
        if (chosenTr == ZphV2LitTransform.subFirst && lm.isFirst)
        {
            st.firstArr[nfOut++] = cast(ubyte)(lm.val - lm.refByte);
        }
        else
        {
            st.contArr[ncOut] = (chosenTr == ZphV2LitTransform.subAll)
                ? cast(ubyte)(lm.val - lm.refByte)
                : lm.val;
            st.contRef[ncOut] = lm.refByte;
            st.contPrevLz[ncOut] = lm.prevLz;
            st.contPos4[ncOut] = lm.posMod4;
            ++ncOut;
        }
    }

    if (ncOut == 0)
    {
        chosenCont.coding = ZphV2LitCoding.raw;
        chosenCont.context = ZphV2LitContext.order0;
        chosenCont.reuseMap = false;
    }

    lsp.chosenTr = chosenTr;
    lsp.nfOut = nfOut;
    lsp.ncOut = ncOut;
    lsp.firstCoding = firstCoding;
    lsp.firstRle = firstRle;
    lsp.firstPLog = firstPLog;
    lsp.firstNorm[] = firstNorm[];
    lsp.chosenCont = chosenCont;
    lsp.totalCostBits = bestGrandCost;
}

private bool encodeV2LiteralsSection(
    ref ZphV2EncState st,
    size_t nLit,
    size_t nSeq,
    ZphV2EncOptions opts,
    scope ubyte[] dst,
    ref size_t pos) pure nothrow
{
    if (nLit == 0)
        return true;

    LitSectionPlan lsp;
    planV2LiteralsSection(st, nLit, nSeq, opts, lsp);

    if (pos >= dst.length)
        return false;
    dst[pos++] = cast(ubyte)(cast(uint) lsp.chosenCont.coding
        | (cast(uint) lsp.chosenTr << 2)
        | (cast(uint) lsp.chosenCont.context << 4)
        | (lsp.chosenCont.reuseMap ? 0x80u : 0u));

    if (lsp.chosenTr == ZphV2LitTransform.subFirst)
    {
        if (!putVarint(dst, pos, lsp.nfOut))
            return false;
        if (lsp.nfOut > 0)
        {
            if (pos >= dst.length)
                return false;
            dst[pos++] = cast(ubyte) lsp.firstCoding;
            if (lsp.firstCoding == ZphV2LitCoding.raw)
            {
                if (dst.length - pos < lsp.nfOut)
                    return false;
                dst[pos .. pos + lsp.nfOut] = st.firstArr[0 .. lsp.nfOut];
                pos += lsp.nfOut;
            }
            else if (lsp.firstCoding == ZphV2LitCoding.rle)
            {
                if (pos >= dst.length)
                    return false;
                dst[pos++] = lsp.firstRle;
            }
            else
            {
                if (lsp.firstCoding == ZphV2LitCoding.tans)
                {
                    auto dw = writeTableDesc(lsp.firstNorm[], 256, lsp.firstPLog,
                        dst[pos .. $]);
                    if (!dw.ok)
                        return false;
                    pos += dw.value;
                    st.saved.hasFirstSaved = true;
                    st.saved.firstNorm[] = lsp.firstNorm[];
                    st.saved.firstProbLog = lsp.firstPLog;
                    st.saved.firstEt.reset();
                    if (!buildTansEncTable(st.saved.firstEt, 0, lsp.firstNorm[], 256,
                            lsp.firstPLog).ok)
                        return false;
                }
                ensureSlice(st.streamBuf, lsp.nfOut * 2 + 256);
                auto fe = tansEncodeWithTable(st.firstArr[0 .. lsp.nfOut],
                    st.saved.firstEt, st.streamBuf, 0);
                if (!fe.ok || !putVarint(dst, pos, fe.value)
                    || dst.length - pos < fe.value)
                    return false;
                dst[pos .. pos + fe.value] = st.streamBuf[0 .. fe.value];
                pos += fe.value;
            }
        }
    }

    return writeContLiteralStream(st, lsp.chosenCont, st.contArr[0 .. lsp.ncOut],
        st.contRef[0 .. lsp.ncOut], st.contPrevLz[0 .. lsp.ncOut],
        st.contPos4[0 .. lsp.ncOut], dst, pos);
}

/// Fast literal collector for Level 1 (`transform == none`, `context == order0`):
/// copies literal slices directly into `st.contArr` without per-byte `LitMeta`.
private size_t collectV2LiteralsRaw(
    ref ZphV2EncState st,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    scope const(EncSeq)[] seqs) pure nothrow
{
    ensureSlice(st.contArr, be - bs);
    size_t n = 0;
    size_t p = bs;
    foreach (sq; seqs)
    {
        if (sq.litLen > 0)
        {
            st.contArr[n .. n + sq.litLen] = data[p .. p + sq.litLen];
            n += sq.litLen;
            p += sq.litLen;
        }
        p += sq.matchLen;
    }
    if (p < be)
    {
        immutable size_t tail = be - p;
        st.contArr[n .. n + tail] = data[p .. be];
        n += tail;
    }
    return n;
}

/// Fast order-0 literal encoder for Level 1: picks among raw, RLE, repeat, and
/// order-0 tANS directly over `st.contArr[0 .. nLit]`.
private bool encodeV2LiteralsOrder0Fast(
    ref ZphV2EncState st,
    size_t nLit,
    scope ubyte[] dst,
    ref size_t pos) pure nothrow
{
    if (nLit == 0)
        return true;

    scope const(ubyte)[] vals = st.contArr[0 .. nLit];
    uint[256] cnt;
    bool allSame = true;
    immutable ubyte v0 = vals[0];
    uint maxSym = 0;
    uint pres = 0;
    foreach (b; vals)
    {
        if (b != v0)
            allSame = false;
        if (b > maxSym)
            maxSym = b;
        if (cnt[b]++ == 0)
            ++pres;
    }

    ZphV2LitCoding chosen = ZphV2LitCoding.raw;
    ulong bestCost = cast(ulong) nLit * 8 * zphPriceOne + 8 * zphPriceOne;
    uint chosenPLog = 0;
    ushort[256] chosenNorm = 0;

    if (allSame)
    {
        chosen = ZphV2LitCoding.rle;
    }
    else
    {
        if (st.saved.litSaved.valid
            && st.saved.litSaved.context == ZphV2LitContext.order0)
        {
            bool canRep = true;
            foreach (s; 0 .. 256)
            {
                if (cnt[s] > 0 && st.saved.litSaved.norm[0][s] == 0)
                {
                    canRep = false;
                    break;
                }
            }
            if (canRep)
            {
                immutable ulong repCost = 8 * zphPriceOne
                    + tableCodedCost(cnt[], 256, st.saved.litSaved.norm[0][],
                        st.saved.litSaved.probLog);
                if (repCost < bestCost)
                {
                    bestCost = repCost;
                    chosen = ZphV2LitCoding.repeat;
                }
            }
        }

        if (pres >= 2)
        {
            immutable uint pl = chooseTableLog(zphMaxLog, nLit, maxSym, pres);
            ushort[256] norm;
            bool dummyR = false;
            ubyte dummyRs = 0;
            if (buildNormForBucket(cnt[], 256, pl, norm[], dummyR, dummyRs).ok
                && !dummyR)
            {
                ensureSlice(st.descBuf, 4096);
                auto d = writeTableDesc(norm[], 256, pl, st.descBuf);
                if (d.ok)
                {
                    immutable ulong tc = (d.value + 3) * 8 * zphPriceOne
                        + tableCodedCost(cnt[], 256, norm[], pl);
                    if (tc < bestCost)
                    {
                        bestCost = tc;
                        chosen = ZphV2LitCoding.tans;
                        chosenPLog = pl;
                        chosenNorm[] = norm[];
                    }
                }
            }
        }
    }

    if (pos >= dst.length)
        return false;
    dst[pos++] = cast(ubyte)(cast(uint) chosen
        | (cast(uint) ZphV2LitTransform.none << 2)
        | (cast(uint) ZphV2LitContext.order0 << 4));

    if (chosen == ZphV2LitCoding.raw)
    {
        if (dst.length - pos < nLit)
            return false;
        dst[pos .. pos + nLit] = vals[];
        pos += nLit;
        return true;
    }
    if (chosen == ZphV2LitCoding.rle)
    {
        if (pos >= dst.length)
            return false;
        dst[pos++] = v0;
        return true;
    }

    if (chosen == ZphV2LitCoding.tans)
    {
        auto dw = writeTableDesc(chosenNorm[], 256, chosenPLog, dst[pos .. $]);
        if (!dw.ok)
            return false;
        pos += dw.value;

        st.saved.litSaved.valid = true;
        st.saved.litSaved.context = ZphV2LitContext.order0;
        st.saved.litSaved.kLog = 0;
        st.saved.litSaved.probLog = chosenPLog;
        st.saved.litSaved.rleMask = 0;
        st.saved.litSaved.rleSyms = 0;
        st.saved.litSaved.norm[0][] = chosenNorm[];
        st.saved.litSaved.et.reset();
        if (!buildTansEncTable(st.saved.litSaved.et, 0, chosenNorm[], 256,
                chosenPLog).ok)
            return false;
    }

    ensureSlice(st.streamBuf, nLit + (nLit >> 2) + 512);
    auto er = tansEncodeWithTable(vals, st.saved.litSaved.et, st.streamBuf, 0);
    if (!er.ok || !putVarint(dst, pos, er.value) || dst.length - pos < er.value)
        return false;
    dst[pos .. pos + er.value] = st.streamBuf[0 .. er.value];
    pos += er.value;
    return true;
}

private struct SeqFamilyPlan
{
    ZphV2SeqMode mode = ZphV2SeqMode.newTable;
    bool ctxFlag;
    uint numTables = 1;
    uint probLog;
    ubyte rleSym;
    ubyte rleMask;
    ubyte[8] rleSyms;
    ushort[256][4] norm;
    ulong cost = ulong.max;
}

private SeqFamilyPlan planSeqFamily(
    ref ZphV2EncState st,
    scope const(ubyte)[] syms,
    scope const(ubyte)[] ctxArr,
    uint maxSymbols,
    uint candNumTables,
    bool allowCtxFlag,
    int forceCtxFlag,
    int forceRepeatFlag,
    ref const(SeqSavedTable) saved,
    bool fastMode = false) pure nothrow
{
    SeqFamilyPlan best;
    immutable size_t n = syms.length;
    ensureSlice(st.descBuf, 4096);

    uint[256] singleCnt;
    bool allSame = true;
    immutable ubyte sym0 = syms[0];
    uint sMax = 0;
    uint sPres = 0;
    foreach (s; syms)
    {
        if (s != sym0)
            allSame = false;
        if (s > sMax)
            sMax = s;
        if (singleCnt[s]++ == 0)
            ++sPres;
    }

    if (allSame && forceRepeatFlag != 1)
    {
        best.mode = ZphV2SeqMode.rle;
        best.ctxFlag = false;
        best.numTables = 1;
        best.rleSym = sym0;
        best.cost = 8 * zphPriceOne;
        return best;
    }

    foreach (ctxBit; 0 .. 2)
    {
        immutable bool useCtx = ctxBit == 1;
        if (useCtx && !allowCtxFlag)
            continue;
        if (forceCtxFlag >= 0 && useCtx != (forceCtxFlag != 0))
            continue;

        immutable uint nt = useCtx ? candNumTables : 1;
        uint[256][4] counts;
        if (nt == 1)
        {
            counts[0][0 .. maxSymbols] = singleCnt[0 .. maxSymbols];
        }
        else
        {
            foreach (i; 0 .. n)
                ++counts[ctxArr[i]][syms[i]];
        }

        // Repeat check
        bool canRep = saved.valid && (nt == 1 || saved.ctxFlag == useCtx)
            && saved.numTables == nt;
        if (canRep)
        {
            foreach (t; 0 .. nt)
            {
                immutable bool isR = (saved.rleMask & (1u << t)) != 0;
                foreach (s; 0 .. maxSymbols)
                {
                    if (counts[t][s] == 0)
                        continue;
                    if (isR)
                    {
                        if (s != saved.rleSyms[t])
                        {
                            canRep = false;
                            break;
                        }
                    }
                    else if (saved.norm[t][s] == 0)
                    {
                        canRep = false;
                        break;
                    }
                }
                if (!canRep)
                    break;
            }
        }
        if (canRep && forceRepeatFlag != 0)
        {
            ulong rc = 8 * zphPriceOne;
            foreach (t; 0 .. nt)
            {
                if (!(saved.rleMask & (1u << t)))
                    rc += tableCodedCost(counts[t][], maxSymbols,
                        saved.norm[t][], saved.probLog);
            }
            if (rc < best.cost || forceRepeatFlag == 1)
            {
                best.mode = ZphV2SeqMode.repeat;
                best.ctxFlag = useCtx;
                best.numTables = nt;
                best.probLog = saved.probLog;
                best.rleMask = saved.rleMask;
                best.rleSyms = saved.rleSyms;
                best.norm[0 .. nt] = saved.norm[0 .. nt];
                best.cost = rc;
                if (forceRepeatFlag == 1)
                    return best;
            }
        }

        if (nt == 1 && sPres < 2)
            continue;

        uint maxPres = 0;
        uint sumPres = 0;
        uint gMax = 0;
        foreach (t; 0 .. nt)
        {
            uint pr = 0;
            foreach (s; 0 .. maxSymbols)
            {
                if (counts[t][s] > 0)
                {
                    ++pr;
                    if (s > gMax)
                        gMax = s;
                }
            }
            sumPres += pr;
            if (pr > maxPres)
                maxPres = pr;
        }
        immutable uint pLog = fastMode
            ? zphMinLog
            : chooseTableLog(zphMaxLogForTables(nt), n, gMax, maxPres);
        ushort[256][4] norms;
        ubyte rMask = 0;
        ubyte[8] rSyms = 0;
        ulong hdrCost = 0;
        ulong codCost = 0;

        if (fastMode)
        {
            if (nt == 1)
            {
                hdrCost = (4 + (sPres + 1) / 2) * 8 * zphPriceOne;
                codCost = shannonFastCost(counts[0][], maxSymbols);
            }
            else
            {
                hdrCost = (nt * 5 + 2 + sumPres / 2) * 8 * zphPriceOne;
                foreach (t; 0 .. nt)
                    codCost += shannonFastCost(counts[t][], maxSymbols);
            }
        }
        else if (nt == 1)
        {
            bool isR = false;
            ubyte rs = 0;
            if (!buildNormForBucket(counts[0][], maxSymbols, pLog, norms[0][],
                    isR, rs).ok || isR)
                continue;
            auto d = writeTableDesc(norms[0][], maxSymbols, pLog, st.descBuf);
            if (!d.ok)
                continue;
            hdrCost = (d.value + 3) * 8 * zphPriceOne;
            codCost = tableCodedCost(counts[0][], maxSymbols, norms[0][], pLog);
        }
        else
        {
            bool okF = true;
            foreach (t; 0 .. nt)
            {
                bool isR = false;
                ubyte rs = 0;
                if (!buildNormForBucket(counts[t][], maxSymbols, pLog,
                        norms[t][], isR, rs).ok)
                {
                    okF = false;
                    break;
                }
                if (isR)
                {
                    rMask |= cast(ubyte)(1u << t);
                    rSyms[t] = rs;
                }
                else
                {
                    codCost += tableCodedCost(counts[t][], maxSymbols,
                        norms[t][], pLog);
                }
            }
            if (!okF)
                continue;
            auto fd = writeFamilyDesc(norms[0 .. nt], maxSymbols, pLog, st.descBuf);
            if (!fd.ok)
                continue;
            hdrCost = (fd.value + 3) * 8 * zphPriceOne;
        }

        if (hdrCost + codCost < best.cost)
        {
            best.mode = ZphV2SeqMode.newTable;
            best.ctxFlag = useCtx;
            best.numTables = nt;
            best.probLog = pLog;
            best.rleMask = rMask;
            best.rleSyms = rSyms;
            if (!fastMode)
                best.norm[0 .. nt] = norms[0 .. nt];
            best.cost = hdrCost + codCost;
        }
    }

    if (best.cost == ulong.max && allSame)
    {
        best.mode = ZphV2SeqMode.rle;
        best.ctxFlag = false;
        best.numTables = 1;
        best.rleSym = sym0;
        best.cost = 8 * zphPriceOne;
    }

    return best;
}

private bool writeSeqTableDescAndSave(
    scope const(SeqFamilyPlan) fp,
    uint maxSymbols,
    ref SeqSavedTable saved,
    scope ubyte[] dst,
    ref size_t pos) pure nothrow @nogc
{
    if (fp.mode == ZphV2SeqMode.rle)
    {
        if (pos >= dst.length)
            return false;
        dst[pos++] = fp.rleSym;
        return true;
    }
    if (fp.mode == ZphV2SeqMode.repeat)
        return true;

    if (fp.numTables == 1)
    {
        auto dw = writeTableDesc(fp.norm[0][], maxSymbols, fp.probLog,
            dst[pos .. $]);
        if (!dw.ok)
            return false;
        pos += dw.value;
    }
    else
    {
        auto fw = writeFamilyDesc(fp.norm[0 .. fp.numTables], maxSymbols,
            fp.probLog, dst[pos .. $]);
        if (!fw.ok)
            return false;
        pos += fw.value;
    }

    saved.valid = true;
    saved.ctxFlag = fp.ctxFlag;
    saved.numTables = fp.numTables;
    saved.probLog = fp.probLog;
    saved.rleMask = fp.rleMask;
    saved.rleSyms = fp.rleSyms;
    saved.norm[0 .. fp.numTables] = fp.norm[0 .. fp.numTables];
    saved.et.reset();
    foreach (t; 0 .. fp.numTables)
    {
        if (fp.numTables > 1 && (fp.rleMask & (1u << t)))
        {
            ushort[256] rn = 0;
            rn[fp.rleSyms[t]] = cast(ushort)(1u << fp.probLog);
            if (!buildTansEncTable(saved.et, t, rn[], maxSymbols, fp.probLog).ok)
                return false;
        }
        else
        {
            if (!buildTansEncTable(saved.et, t, fp.norm[t][], maxSymbols,
                    fp.probLog).ok)
                return false;
        }
    }
    return true;
}

private struct SeqSectionPlan
{
    SeqFamilyPlan llPlan;
    SeqFamilyPlan mlPlan;
    SeqFamilyPlan ofPlan;
    ZphV2AlignMode alMode = ZphV2AlignMode.off;
    ubyte alRle;
    SeqFamilyPlan alPlan;
    size_t nAlign;
    ulong totalCostBits;
}

private void planV2SequencesSection(
    ref ZphV2EncState st,
    scope const(EncSeq)[] seqs,
    uint[7] reps,
    ZphV2EncOptions opts,
    out SeqSectionPlan ssp,
    bool fastMode = false,
    bool precomputedCodes = false) pure nothrow
{
    ssp = SeqSectionPlan.init;
    immutable size_t nSeq = seqs.length;
    if (nSeq == 0)
        return;

    size_t nAlign = 0;
    ulong extraTotalBits = 0;
    if (!precomputedCodes)
    {
        ensureSlice(st.llCodes, nSeq);
        ensureSlice(st.mlCodes, nSeq);
        ensureSlice(st.ofCodes, nSeq);
        ensureSlice(st.ofExtra, nSeq);
        ensureSlice(st.alNibbles, nSeq);

        foreach (i, sq; seqs)
        {
            immutable uint llC = v2LenCode(sq.litLen);
            immutable uint mlC = v2MlCodeOf(sq.matchLen - 1);
            st.llCodes[i] = cast(ubyte) llC;
            st.mlCodes[i] = cast(ubyte) mlC;
            uint ofx = 0;
            immutable uint ofC = findV2OffCode(reps, sq.litLen, sq.offset, ofx);
            v2UpdateReps(reps, sq.litLen, ofC, ofx);
            st.ofCodes[i] = cast(ubyte) ofC;
            st.ofExtra[i] = ofx;
            extraTotalBits += cast(ulong)(v2LenBitsTable[llC] + v2MlBitsTable[mlC]
                + v2OffBitsTable[ofC]) * zphPriceOne;
            if (ofC >= zphV2AlignThreshold)
                st.alNibbles[nAlign++] = cast(ubyte)(ofx & 0x0Fu);
        }
    }

    ensureSlice(st.ctxScratch, nSeq);
    ssp.llPlan = planSeqFamily(st, st.llCodes[0 .. nSeq], null, zphV2LenSymbols,
        1, false, 0, opts.forceSeqRepeat, st.saved.llSaved, fastMode);

    immutable bool allowMlCtx = opts.level >= 4 || opts.forceMlCtx >= 0;
    if (allowMlCtx)
    {
        foreach (i; 0 .. nSeq)
            st.ctxScratch[i] = st.llCodes[i] == 0 ? 0 : 1;
        ssp.mlPlan = planSeqFamily(st, st.mlCodes[0 .. nSeq],
            st.ctxScratch[0 .. nSeq], zphV2MlSymbols, 2, true, opts.forceMlCtx,
            opts.forceSeqRepeat, st.saved.mlSaved, fastMode);
    }
    else
    {
        ssp.mlPlan = planSeqFamily(st, st.mlCodes[0 .. nSeq],
            null, zphV2MlSymbols, 1, false, 0,
            opts.forceSeqRepeat, st.saved.mlSaved, fastMode);
    }

    immutable bool allowOfCtx = opts.level >= 3 || opts.forceOfCtx >= 0;
    if (allowOfCtx)
    {
        foreach (i; 0 .. nSeq)
            st.ctxScratch[i] = cast(ubyte) v2OfBucket(st.mlCodes[i]);
        ssp.ofPlan = planSeqFamily(st, st.ofCodes[0 .. nSeq],
            st.ctxScratch[0 .. nSeq], zphV2OffSymbols, 4, true, opts.forceOfCtx,
            opts.forceSeqRepeat, st.saved.ofSaved, fastMode);
    }
    else
    {
        ssp.ofPlan = planSeqFamily(st, st.ofCodes[0 .. nSeq],
            null, zphV2OffSymbols, 1, false, 0,
            opts.forceSeqRepeat, st.saved.ofSaved, fastMode);
    }

    ZphV2AlignMode alMode = ZphV2AlignMode.off;
    ubyte alRle = 0;
    SeqFamilyPlan alPlan;
    ulong alSavingsOrCost = 0;
    if (nAlign > 0 && opts.forceAlign != 0 && (opts.level >= 3 || opts.forceAlign > 0))
    {
        immutable ulong offAlCost = nAlign * 4 * zphPriceOne;
        uint[16] alCnt = 0;
        bool sameAl = true;
        immutable ubyte a0 = st.alNibbles[0];
        uint alPres = 0;
        foreach (a; st.alNibbles[0 .. nAlign])
        {
            if (a != a0)
                sameAl = false;
            if (alCnt[a]++ == 0)
                ++alPres;
        }
        if (sameAl && opts.forceAlign != 2 && opts.forceAlign != 3)
        {
            alMode = ZphV2AlignMode.rle;
            alRle = a0;
            alSavingsOrCost = 8 * zphPriceOne;
            extraTotalBits -= offAlCost;
        }
        else if (alPres >= 2 || opts.forceAlign == 3)
        {
            alPlan = planSeqFamily(st, st.alNibbles[0 .. nAlign], null,
                zphV2AlignSymbols, 1, false, 0,
                opts.forceAlign == 3 ? 1 : opts.forceSeqRepeat,
                st.saved.alSaved, fastMode);
            if (alPlan.cost < offAlCost || opts.forceAlign > 0)
            {
                if (alPlan.mode == ZphV2SeqMode.rle)
                {
                    alMode = ZphV2AlignMode.rle;
                    alRle = alPlan.rleSym;
                    alSavingsOrCost = 8 * zphPriceOne;
                    extraTotalBits -= offAlCost;
                }
                else if (alPlan.mode == ZphV2SeqMode.repeat)
                {
                    alMode = ZphV2AlignMode.repeat;
                    alSavingsOrCost = alPlan.cost;
                    extraTotalBits -= offAlCost;
                }
                else if (alPlan.cost != ulong.max)
                {
                    alMode = ZphV2AlignMode.newTable;
                    alSavingsOrCost = alPlan.cost;
                    extraTotalBits -= offAlCost;
                }
            }
        }
    }
    else if (nAlign == 0 && opts.forceAlign == 3 && st.saved.alSaved.valid)
    {
        alMode = ZphV2AlignMode.repeat;
    }

    ssp.alMode = alMode;
    ssp.alRle = alRle;
    ssp.alPlan = alPlan;
    ssp.nAlign = nAlign;
    ssp.totalCostBits = 16 * zphPriceOne + ssp.llPlan.cost + ssp.mlPlan.cost
        + ssp.ofPlan.cost + alSavingsOrCost + extraTotalBits;
}

private bool encodeV2SequencesSection(
    ref ZphV2EncState st,
    scope const(EncSeq)[] seqs,
    uint[7] reps,
    ZphV2EncOptions opts,
    scope ubyte[] dst,
    ref size_t pos,
    bool precomputedCodes = false) pure nothrow
{
    immutable size_t nSeq = seqs.length;
    if (nSeq == 0)
        return true;

    SeqSectionPlan ssp;
    planV2SequencesSection(st, seqs, reps, opts, ssp, false, precomputedCodes);

    if (dst.length - pos < 2)
        return false;
    dst[pos++] = cast(ubyte)(cast(uint) ssp.llPlan.mode
        | (cast(uint) ssp.mlPlan.mode << 2)
        | (cast(uint) ssp.ofPlan.mode << 4)
        | (ssp.mlPlan.ctxFlag ? 0x40u : 0u)
        | (ssp.ofPlan.ctxFlag ? 0x80u : 0u));
    dst[pos++] = cast(ubyte) ssp.alMode;

    // 1. Table descriptions (LL, ML, OF, Align)
    if (!writeSeqTableDescAndSave(ssp.llPlan, zphV2LenSymbols, st.saved.llSaved, dst, pos))
        return false;
    if (!writeSeqTableDescAndSave(ssp.mlPlan, zphV2MlSymbols, st.saved.mlSaved, dst, pos))
        return false;
    if (!writeSeqTableDescAndSave(ssp.ofPlan, zphV2OffSymbols, st.saved.ofSaved, dst, pos))
        return false;
    if (ssp.alMode == ZphV2AlignMode.rle)
    {
        if (pos >= dst.length)
            return false;
        dst[pos++] = ssp.alRle;
    }
    else if (ssp.alMode == ZphV2AlignMode.newTable)
    {
        if (!writeSeqTableDescAndSave(ssp.alPlan, zphV2AlignSymbols, st.saved.alSaved, dst, pos))
            return false;
    }

    ensureSlice(st.streamBuf, nSeq * 2 + 256);

    bool emitSeqStream(size_t len)
    {
        if (!putVarint(dst, pos, len) || dst.length - pos < len)
            return false;
        dst[pos .. pos + len] = st.streamBuf[0 .. len];
        pos += len;
        return true;
    }

    // 2. LL stream
    if (ssp.llPlan.mode != ZphV2SeqMode.rle)
    {
        auto lr = tansEncodeWithTable(st.llCodes[0 .. nSeq], st.saved.llSaved.et,
            st.streamBuf, 0);
        if (!lr.ok || !emitSeqStream(lr.value))
            return false;
    }

    // 3. ML stream
    if (ssp.mlPlan.mode != ZphV2SeqMode.rle)
    {
        if (!ssp.mlPlan.ctxFlag)
        {
            auto mr = tansEncodeWithTable(st.mlCodes[0 .. nSeq], st.saved.mlSaved.et,
                st.streamBuf, 0);
            if (!mr.ok || !emitSeqStream(mr.value))
                return false;
        }
        else
        {
            foreach (i; 0 .. nSeq)
                st.ctxScratch[i] = st.llCodes[i] == 0 ? 0 : 1;
            auto mr = tansEncodeCtxWithTable(st.mlCodes[0 .. nSeq],
                st.ctxScratch[0 .. nSeq], st.saved.mlSaved.et, st.streamBuf);
            if (!mr.ok || !emitSeqStream(mr.value))
                return false;
        }
    }

    // 4. OF stream
    if (ssp.ofPlan.mode != ZphV2SeqMode.rle)
    {
        if (!ssp.ofPlan.ctxFlag)
        {
            auto or = tansEncodeWithTable(st.ofCodes[0 .. nSeq], st.saved.ofSaved.et,
                st.streamBuf, 0);
            if (!or.ok || !emitSeqStream(or.value))
                return false;
        }
        else
        {
            foreach (i; 0 .. nSeq)
                st.ctxScratch[i] = cast(ubyte) v2OfBucket(st.mlCodes[i]);
            auto or = tansEncodeCtxWithTable(st.ofCodes[0 .. nSeq],
                st.ctxScratch[0 .. nSeq], st.saved.ofSaved.et, st.streamBuf);
            if (!or.ok || !emitSeqStream(or.value))
                return false;
        }
    }

    // 5. Align stream (present iff alMode in {newTable, repeat} and nAlign > 0)
    if ((ssp.alMode == ZphV2AlignMode.newTable || ssp.alMode == ZphV2AlignMode.repeat)
        && ssp.nAlign > 0)
    {
        auto ar = tansEncodeWithTable(st.alNibbles[0 .. ssp.nAlign], st.saved.alSaved.et,
            st.streamBuf, 0);
        if (!ar.ok || !emitSeqStream(ar.value))
            return false;
    }

    // 6. ExtraBits stream
    ensureSlice(st.extraBuf, nSeq * 10 + 16);
    auto ew = ExtraBitsWriter(st.extraBuf);
    foreach (i; 0 .. nSeq)
    {
        immutable uint llC = st.llCodes[i];
        immutable uint mlC = st.mlCodes[i];
        immutable uint ofC = st.ofCodes[i];
        immutable uint llx = seqs[i].litLen - v2LenBaseTable[llC];
        immutable uint mlx = (seqs[i].matchLen - 1u) - v2MlBaseTable[mlC];
        immutable uint ofx = st.ofExtra[i];

        ew.writeBits(llx, v2LenBitsTable[llC]);
        ew.writeBits(mlx, v2MlBitsTable[mlC]);
        immutable uint eb = v2OffBitsTable[ofC];
        if (ssp.alMode != ZphV2AlignMode.off && ofC >= zphV2AlignThreshold)
            ew.writeBits(ofx >> 4, eb - 4u);
        else
            ew.writeBits(ofx, eb);
    }
    auto ebRes = ew.finish();
    if (!ebRes.ok || dst.length - pos < ebRes.value)
        return false;
    dst[pos .. pos + ebRes.value] = st.extraBuf[0 .. ebRes.value];
    pos += ebRes.value;
    return true;
}

/// Cost-only block evaluator: collects symbol stats and exact estimated bit cost
/// without serializing tANS streams or mutating `st.saved`.
private void analyzeV2BlockCost(
    ref ZphV2EncState st,
    scope const(ubyte)[] data,
    size_t bs,
    size_t be,
    scope const(EncSeq)[] seqs,
    uint[7] startReps,
    ZphV2EncOptions opts,
    out V2BlockStats bStats,
    out ulong estCostBits,
    bool fastMode = true) pure nothrow
{
    bStats = V2BlockStats.init;
    estCostBits = 0;

    immutable size_t nLit = collectV2Literals(st, data, bs, be, seqs, startReps);

    LitSectionPlan lsp;
    planV2LiteralsSection(st, nLit, seqs.length, opts, lsp, fastMode);

    SeqSectionPlan ssp;
    planV2SequencesSection(st, seqs, startReps, opts, ssp, fastMode);

    bStats.transform = lsp.chosenTr;
    bStats.context = lsp.chosenCont.context;
    bStats.kLog = lsp.chosenCont.kLog;
    if (bStats.kLog > 0)
        bStats.ctxMap[] = lsp.chosenCont.ctxMap[];

    if (lsp.chosenTr == ZphV2LitTransform.subFirst)
    {
        foreach (b; st.firstArr[0 .. lsp.nfOut])
            ++bStats.firstLit[b];
    }

    if (lsp.ncOut > 0)
    {
        if (lsp.chosenCont.coding == ZphV2LitCoding.raw)
        {
            bStats.contLit[0][] = 1;
        }
        else if (lsp.chosenCont.context == ZphV2LitContext.order0)
        {
            foreach (b; st.contArr[0 .. lsp.ncOut])
                ++bStats.contLit[0][b];
        }
        else if (lsp.chosenCont.context == ZphV2LitContext.pos4)
        {
            foreach (i; 0 .. lsp.ncOut)
                ++bStats.contLit[st.contPos4[i] & 3][st.contArr[i]];
        }
        else if (lsp.chosenCont.context == ZphV2LitContext.inlineRef)
        {
            foreach (i; 0 .. lsp.ncOut)
                ++bStats.contLit[st.contRef[i] >> 6][st.contArr[i]];
        }
        else if (lsp.chosenCont.context == ZphV2LitContext.inlineO1)
        {
            foreach (i; 0 .. lsp.ncOut)
                ++bStats.contLit[bStats.ctxMap[st.contPrevLz[i]]][st.contArr[i]];
        }
        else
        {
            // batchO1
            immutable size_t m = lsp.ncOut;
            if (m < 64)
            {
                ubyte prev = 0;
                foreach (b; st.contArr[0 .. m])
                {
                    ++bStats.contLit[bStats.ctxMap[prev]][b];
                    prev = b;
                }
            }
            else
            {
                immutable size_t q = m / 4;
                foreach (lane; 0 .. 4)
                {
                    immutable size_t qStart = lane * q;
                    immutable size_t qEnd = lane == 3 ? m : (lane + 1) * q;
                    ubyte prev = 0;
                    foreach (b; st.contArr[qStart .. qEnd])
                    {
                        ++bStats.contLit[bStats.ctxMap[prev]][b];
                        prev = b;
                    }
                }
            }
        }
    }

    if (seqs.length > 0)
    {
        foreach (c; st.llCodes[0 .. seqs.length])
            ++bStats.ll[c];
        bStats.mlCtx = ssp.mlPlan.ctxFlag;
        foreach (i, c; st.mlCodes[0 .. seqs.length])
        {
            immutable uint mt = bStats.mlCtx ? (st.llCodes[i] == 0 ? 0u : 1u) : 0u;
            ++bStats.ml[mt][c];
        }
        bStats.ofCtx = ssp.ofPlan.ctxFlag;
        foreach (i, c; st.ofCodes[0 .. seqs.length])
        {
            immutable uint ot = bStats.ofCtx ? v2OfBucket(st.mlCodes[i]) : 0u;
            ++bStats.of[ot][c];
        }
        bStats.hasAlign = ssp.alMode != ZphV2AlignMode.off && ssp.nAlign > 0;
        if (bStats.hasAlign)
        {
            foreach (a; st.alNibbles[0 .. ssp.nAlign])
                ++bStats.al[a];
        }
    }

    estCostBits = lsp.totalCostBits + ssp.totalCostBits;
}

package enum V2BlockClass : ubyte
{
    compress = 0,
    rle = 1,
    fastRaw = 2,
    forceRaw = 3,
}

package struct V2GroupPlan
{
    size_t gStart;
    size_t gEnd;
    V2BlockSpan[] spans;
    V2BlockClass[] kinds;
    ubyte[] rleBytes;
    bool hasFilter;
    ubyte[] filteredGroup;
}

package V2GroupPlan prepareV2SyncGroup(
    scope const(ubyte)[] input,
    size_t gStart,
    size_t gEnd,
    size_t blockCap,
    bool enableSplit,
    ZphV2EncOptions opts,
    scope ubyte[] lzOut) pure nothrow
{
    V2GroupPlan gp;
    gp.gStart = gStart;
    gp.gEnd = gEnd;

    if (!opts.disableFastBypass && opts.forceBlockType < 0 && opts.forceFilter < 0
        && gEnd > gStart)
    {
        bool allIncomp = true;
        size_t nChunks = 0;
        for (size_t p = gStart; p < gEnd; p += blockCap)
        {
            immutable size_t e = p + blockCap < gEnd ? p + blockCap : gEnd;
            if (!isV2BlockIncompressible(input[p .. e]))
            {
                allIncomp = false;
                break;
            }
            ++nChunks;
        }
        if (allIncomp && nChunks > 0)
        {
            gp.spans = new V2BlockSpan[nChunks];
            gp.kinds = new V2BlockClass[nChunks];
            gp.rleBytes = new ubyte[nChunks];
            size_t idx = 0;
            for (size_t p = gStart; p < gEnd; p += blockCap)
            {
                immutable size_t e = p + blockCap < gEnd ? p + blockCap : gEnd;
                gp.spans[idx] = V2BlockSpan(p, e, gStart > 0 && idx == 0,
                    ZphV2Filter.none);
                gp.kinds[idx] = V2BlockClass.fastRaw;
                ++idx;
            }
            if (lzOut.length > 0)
                lzOut[gStart .. gEnd] = input[gStart .. gEnd];
            return gp;
        }
    }

    gp.spans = planV2BlockSplits(input[gStart .. gEnd], blockCap, 0, enableSplit,
        opts.forceFilter, opts.forceBlockType, gStart);
    gp.kinds = new V2BlockClass[gp.spans.length];
    gp.rleBytes = new ubyte[gp.spans.length];

    bool anyFilter = false;
    foreach (sp; gp.spans)
    {
        if (sp.filter != ZphV2Filter.none)
        {
            anyFilter = true;
            break;
        }
    }
    gp.hasFilter = anyFilter;
    if (lzOut.length == 0 && anyFilter)
        gp.filteredGroup = new ubyte[gEnd - gStart];

    foreach (bi, sp; gp.spans)
    {
        scope const(ubyte)[] lzBlk;
        if (lzOut.length > 0)
        {
            applyV2FilterEncode(sp.filter, input[sp.start .. sp.end],
                lzOut[sp.start .. sp.end], sp.start);
            lzBlk = lzOut[sp.start .. sp.end];
        }
        else if (anyFilter)
        {
            ubyte[] dstBlk = gp.filteredGroup[sp.start - gStart .. sp.end - gStart];
            applyV2FilterEncode(sp.filter, input[sp.start .. sp.end],
                dstBlk, sp.start);
            lzBlk = dstBlk;
        }
        else
        {
            lzBlk = input[sp.start .. sp.end];
        }

        bool isConst = true;
        immutable ubyte b0 = lzBlk[0];
        foreach (b; lzBlk)
        {
            if (b != b0)
            {
                isConst = false;
                break;
            }
        }
        if (isConst && opts.forceBlockType != ZphV2BlockType.raw
            && opts.forceBlockType != ZphV2BlockType.compressed)
        {
            gp.kinds[bi] = V2BlockClass.rle;
            gp.rleBytes[bi] = b0;
            continue;
        }

        immutable bool fastRaw = !opts.disableFastBypass
            && opts.forceBlockType < 0 && opts.forceFilter < 0
            && sp.filter == ZphV2Filter.none
            && isV2BlockIncompressible(lzBlk);
        if (fastRaw)
        {
            gp.kinds[bi] = V2BlockClass.fastRaw;
            continue;
        }
        if (opts.forceBlockType == ZphV2BlockType.raw)
        {
            gp.kinds[bi] = V2BlockClass.forceRaw;
            continue;
        }
        gp.kinds[bi] = V2BlockClass.compress;
    }
    return gp;
}

package Result!size_t encodeV2SyncGroupBlocks(
    ref ZphV2EncState st,
    scope const(ubyte)[] lzAll,
    scope const(uint)[] rmfTable,
    ref const(V2GroupPlan) gp,
    V2LevelCfg cfg,
    ZphV2EncOptions opts,
    scope ubyte[] outBuf) pure nothrow
{
    immutable size_t window = size_t(1) << cfg.windowLog;
    immutable size_t blockCap = opts.maxBlockSize == 0 ? zphV2BlockMax
        : (opts.maxBlockSize > zphV2BlockMax ? zphV2BlockMax : opts.maxBlockSize);

    st.resetSyncPoint();
    size_t hashNext = 0;
    if (cfg.parser == V2ParserKind.fast_)
    {
        ensureSlice(st.head, size_t(2) << cfg.hashLog);
        st.head[0 .. size_t(2) << cfg.hashLog] = zphNoPos;
        immutable size_t warmup = 32_768;
        immutable size_t warmStart = gp.gStart > warmup ? gp.gStart - warmup : 0;
        immutable size_t last4 = lzAll.length >= 4 ? lzAll.length - 3 : 0;
        immutable size_t lim = gp.gStart < last4 ? gp.gStart : last4;
        for (size_t p = warmStart; p < lim; p += 2)
        {
            immutable size_t bh = cast(size_t) hash4Bits(lzAll, p, cfg.hashLog) << 1;
            st.head[bh + 1] = st.head[bh];
            st.head[bh] = cast(uint) p;
        }
    }
    else if (cfg.parser == V2ParserKind.lazy_)
    {
        ensureSlice(st.head, size_t(1) << cfg.hashLog);
        ensureSlice(st.chain, size_t(1) << cfg.chainLog);
        st.head[0 .. size_t(1) << cfg.hashLog] = zphNoPos;
        if (cfg.useHead2)
        {
            ensureSlice(st.head2, 65_536);
            st.head2[0 .. 65_536] = zphNoPos;
        }
        immutable size_t warmup = window < 262_144 ? window : 262_144;
        hashNext = gp.gStart > warmup ? gp.gStart - warmup : 0;
        if (gp.gStart > hashNext)
        {
            insertHashUpTo(lzAll, hashNext, gp.gStart, st.head, st.chain,
                cfg.useHead2 ? st.head2[0 .. 65_536] : null,
                cfg.hashLog, (size_t(1) << cfg.chainLog) - 1);
        }
    }
    else if (cfg.finder == V2MatchFinder.rmf)
    {
        ensureSlice(st.head2, 65_536);
        ensureSlice(st.head3, 65_536);
        ensureSlice(st.head4, 65_536);
        ensureSlice(st.chain4, 262_144);
        st.head2[0 .. 65_536] = v2OptNoPos;
        st.head3[0 .. 65_536] = v2OptNoPos;
        st.head4[0 .. 65_536] = v2OptNoPos;
        st.chain4[0 .. 262_144] = v2OptNoPos;
        immutable size_t warmup = window < 262_144 ? window : 262_144;
        immutable size_t warmStart = gp.gStart > warmup ? gp.gStart - warmup : 0;
        if (gp.gStart > warmStart)
        {
            warmUpV2NearHashes(lzAll, warmStart, gp.gStart,
                st.head2[0 .. 65_536], st.head3[0 .. 65_536],
                st.head4[0 .. 65_536], st.chain4[0 .. 262_144]);
        }
    }

    V2BinTree tree;
    if (cfg.finder == V2MatchFinder.binTree)
    {
        immutable uint treeLog = cfg.windowLog < v2TreeWindowLog
            ? cfg.windowLog : v2TreeWindowLog;
        tree.setup(lzAll.length, cfg.hashLog, treeLog, cfg.depth, st.head,
            st.head2, st.head3, st.btSon);
        V2Match[32] scratch = void;
        immutable size_t warmStart = gp.gStart > v2TreeWarmup
            ? gp.gStart - v2TreeWarmup : 0;
        foreach (p; warmStart .. gp.gStart)
            tree.find(lzAll, p, gp.gEnd, cfg.niceLen, st.head, st.head2,
                st.head3, st.btSon, scratch[]);
    }

    // Blocks that skip match collection still have to feed the tree.
    void indexSkipped(size_t bs, size_t be)
    {
        if (cfg.finder == V2MatchFinder.binTree)
            tree.insertRange(lzAll, bs, be, st.head, st.head2, st.head3,
                st.btSon);
    }

    ensureSlice(st.blockBuf, blockCap + 8192);
    size_t outPos = 0;

    foreach (bi, sp; gp.spans)
    {
        immutable size_t bs = sp.start;
        immutable size_t be = sp.end;
        immutable size_t decSize = be - bs;
        immutable ZphV2Filter flt = sp.filter;
        immutable bool syncPoint = sp.syncPoint;
        immutable V2BlockClass kind = gp.kinds[bi];
        scope const(ubyte)[] lzBlk = lzAll[bs .. be];

        if (kind == V2BlockClass.rle)
        {
            ubyte bh = 0;
            packV2BlockHeader(ZphV2BlockType.rle, flt, syncPoint, bh);
            outBuf[outPos++] = bh;
            putVarint(outBuf, outPos, decSize);
            outBuf[outPos++] = gp.rleBytes[bi];
            indexSkipped(bs, be);
            if (cfg.parser == V2ParserKind.lazy_)
                insertHashUpTo(lzAll, hashNext, be, st.head, st.chain,
                    cfg.useHead2 ? st.head2[0 .. 65_536] : null,
                    cfg.hashLog, (size_t(1) << cfg.chainLog) - 1);
            continue;
        }

        if (kind == V2BlockClass.fastRaw || kind == V2BlockClass.forceRaw)
        {
            ubyte bh = 0;
            packV2BlockHeader(ZphV2BlockType.raw, flt, syncPoint, bh);
            outBuf[outPos++] = bh;
            putVarint(outBuf, outPos, decSize);
            outBuf[outPos .. outPos + decSize] = lzBlk[];
            outPos += decSize;
            indexSkipped(bs, be);
            if (kind == V2BlockClass.forceRaw)
            {
                if (cfg.parser == V2ParserKind.lazy_)
                    insertHashUpTo(lzAll, hashNext, be, st.head, st.chain,
                        cfg.useHead2 ? st.head2[0 .. 65_536] : null,
                        cfg.hashLog, (size_t(1) << cfg.chainLog) - 1);
                else if (cfg.parser == V2ParserKind.fast_)
                {
                    immutable size_t last4 = lzAll.length >= 4 ? lzAll.length - 3 : 0;
                    immutable size_t lim = be < last4 ? be : last4;
                    for (size_t p = bs; p < lim; p += 4)
                    {
                        immutable size_t bIdx = cast(size_t) hash4Bits(lzAll, p, cfg.hashLog) << 1;
                        st.head[bIdx + 1] = st.head[bIdx];
                        st.head[bIdx] = cast(uint) p;
                    }
                }
            }
            continue;
        }

        size_t nSeq = 0;
        uint[7] newReps = void;
        V2BlockStats bestStats;
        ulong bestCost = 0;
        if (cfg.parser == V2ParserKind.fast_)
        {
            nSeq = parseV2FastBlock(st, lzAll, bs, be, cfg, window, st.reps, newReps);
        }
        else if (cfg.parser == V2ParserKind.lazy_)
        {
            nSeq = parseV2LazyBlock(st, lzAll, bs, be, hashNext, cfg,
                window, st.reps, newReps);
        }
        else
        {
            immutable uint optSufLen = cfg.sufLen ? cfg.sufLen : cfg.niceLen;
            if (cfg.finder == V2MatchFinder.binTree)
                collectV2BlockMatches(tree, lzAll, bs, be, cfg.niceLen,
                    st.head, st.head2, st.head3, st.btSon, st.mStart, st.mList);
            else
                collectV2BlockMatchesRmf(lzAll, bs, be, rmfTable, window,
                    cfg.niceLen, cfg.rmfSteps, cfg.chain4Steps,
                    st.head2[0 .. 65_536], st.head3[0 .. 65_536],
                    st.head4[0 .. 65_536], st.chain4[0 .. 262_144],
                    st.mStart, st.mList, optSufLen);

            immutable bool twoArr = cfg.parser == V2ParserKind.optimal2;
            size_t runOpt(bool fresh, ref uint[7] outR, out V2BlockStats bSt,
                out ulong bCost)
            {
                if (fresh)
                    st.optPrices.defaults(lzBlk);
                else
                    st.optPrices = st.carriedPrices;

                size_t bestN = 0;
                ulong bestPassCost = ulong.max;
                uint[7] bestR = st.reps;
                V2BlockStats bestPSt;

                foreach (pass; 0 .. cfg.passes)
                {
                    uint[7] curR = void;
                    immutable size_t ns = optimalParseV2(st.optWs, st.optPrices,
                        lzAll, bs, be, st.mStart, st.mList, st.reps, curR,
                        st.seqs, cfg.niceLen, window, twoArr, twoArr, optSufLen);
                    V2BlockStats curSt;
                    ulong curCost = 0;
                    analyzeV2BlockCost(st, lzAll, bs, be, st.seqs[0 .. ns],
                        st.reps, opts, curSt, curCost, false);

                    if (curCost < bestPassCost)
                    {
                        bestPassCost = curCost;
                        bestN = ns;
                        bestR = curR;
                        bestPSt = curSt;
                        if (pass + 1 < cfg.passes)
                        {
                            if (!fresh && cfg.passes == 2 && opts.level <= 6)
                            {
                                immutable ulong blkSz = be - bs;
                                immutable ulong curCpb = curCost / (blkSz > 0 ? blkSz : 1);
                                immutable ulong prevCpb = st.carriedCostPerByte;
                                immutable ulong diffCpb = curCpb > prevCpb
                                    ? curCpb - prevCpb : prevCpb - curCpb;
                                if (curSt.transform == st.carriedStats.transform
                                    && curSt.context == st.carriedStats.context
                                    && curSt.kLog == st.carriedStats.kLog
                                    && diffCpb * 8 <= prevCpb)
                                {
                                    break;
                                }
                            }
                            ensureSlice(st.seqsPassAlt, ns);
                            st.seqsPassAlt[0 .. ns] = st.seqs[0 .. ns];
                        }
                    }
                    else if (bestPassCost < ulong.max)
                    {
                        st.seqs[0 .. bestN] = st.seqsPassAlt[0 .. bestN];
                        break;
                    }

                    if (pass + 1 < cfg.passes)
                        st.optPrices.build(curSt);
                }

                outR = bestR;
                bSt = bestPSt;
                bCost = bestPassCost;
                return bestN;
            }

            nSeq = runOpt(!st.haveCarriedPrices, newReps, bestStats, bestCost);
            if (st.haveCarriedPrices && cfg.tries > 1)
            {
                ensureSlice(st.seqsAlt, nSeq);
                st.seqsAlt[0 .. nSeq] = st.seqs[0 .. nSeq];
                immutable size_t nA = nSeq;
                immutable uint[7] repsA = newReps;
                immutable V2BlockStats statsA = bestStats;
                immutable ulong costA = bestCost;

                uint[7] repsB = void;
                V2BlockStats statsB;
                ulong costB = 0;
                immutable size_t nB = runOpt(true, repsB, statsB, costB);
                if (costA <= costB)
                {
                    st.seqs[0 .. nA] = st.seqsAlt[0 .. nA];
                    nSeq = nA;
                    newReps = repsA;
                    bestStats = statsA;
                }
                else
                {
                    nSeq = nB;
                    newReps = repsB;
                    bestStats = statsB;
                    bestCost = costB;
                }
            }
        }

        immutable bool fastLits = opts.level == 1
            && !opts.enableInlineModes
            && opts.forceLitTransform < 0
            && opts.forceLitContext < 0
            && opts.forceLitCoding < 0;

        immutable size_t nLit = fastLits
            ? collectV2LiteralsRaw(st, lzAll, bs, be, st.seqs[0 .. nSeq])
            : collectV2Literals(st, lzAll, bs, be, st.seqs[0 .. nSeq], st.reps);

        auto savedBackup = st.saved;
        size_t compPos = 0;
        bool okBlk = putVarint(st.blockBuf, compPos, nLit)
            && putVarint(st.blockBuf, compPos, nSeq);
        if (okBlk)
            okBlk = fastLits
                ? encodeV2LiteralsOrder0Fast(st, nLit, st.blockBuf, compPos)
                : encodeV2LiteralsSection(st, nLit, nSeq, opts, st.blockBuf, compPos);
        if (okBlk)
        {
            immutable bool precomputed = cfg.parser == V2ParserKind.fast_
                && opts.forceAlign <= 0;
            okBlk = encodeV2SequencesSection(st, st.seqs[0 .. nSeq],
                st.reps, opts, st.blockBuf, compPos, precomputed);
        }

        if (!okBlk || (opts.forceBlockType != ZphV2BlockType.compressed
                && compPos >= decSize))
        {
            st.saved = savedBackup;
            ubyte bh = 0;
            packV2BlockHeader(ZphV2BlockType.raw, flt, syncPoint, bh);
            outBuf[outPos++] = bh;
            putVarint(outBuf, outPos, decSize);
            outBuf[outPos .. outPos + decSize] = lzBlk[];
            outPos += decSize;
            continue;
        }

        st.reps = newReps;
        if (!isNonOptimalParser(cfg.parser))
        {
            st.carriedPrices.build(bestStats);
            st.carriedStats = bestStats;
            st.carriedCostPerByte = decSize > 0 ? (bestCost / decSize) : 0;
            st.haveCarriedPrices = true;
        }

        ubyte bh = 0;
        packV2BlockHeader(ZphV2BlockType.compressed, flt, syncPoint, bh);
        outBuf[outPos++] = bh;
        putVarint(outBuf, outPos, decSize);
        putVarint(outBuf, outPos, compPos);
        outBuf[outPos .. outPos + compPos] = st.blockBuf[0 .. compPos];
        outPos += compPos;
    }

    return success!size_t(outPos);
}

/// Encodes `input` as a single complete ZPH v2 frame into `dst`.
Result!size_t zphV2EncodeFrame(
    ref ZphV2EncState st,
    scope const(ubyte)[] input,
    scope ubyte[] dst,
    ZphV2EncOptions opts = ZphV2EncOptions.init)
{
    immutable size_t blockCap = opts.maxBlockSize == 0 ? zphV2BlockMax
        : (opts.maxBlockSize > zphV2BlockMax ? zphV2BlockMax : opts.maxBlockSize);
    immutable size_t needBound = zphV2EncodeBound(input.length, blockCap);
    if (dst.length < needBound)
        return failure!size_t(ErrorKind.invalidArgs, "zph v2 encode buffer too small");

    immutable auto cfg = v2LevelConfig(opts.level, input.length, opts.windowLog);
    immutable size_t window = size_t(1) << cfg.windowLog;

    size_t outPos = 0;
    dst[outPos++] = zphMagic[0];
    dst[outPos++] = zphMagic[1];
    dst[outPos++] = zphMagic[2];
    dst[outPos++] = zphMagic[3];
    dst[outPos++] = zphV2Version;
    dst[outPos++] = cast(ubyte)((opts.hasChecksum ? zphV2FlagChecksum : 0)
        | (opts.hasContentSize ? zphV2FlagContentSize : 0));
    dst[outPos++] = cast(ubyte) cfg.windowLog;

    if (opts.hasContentSize)
    {
        if (!putVarint(dst, outPos, input.length))
            return failure!size_t(ErrorKind.internal, "zph v2 contentSize varint failed");
    }

    st.resetFrame();
    immutable ulong origHash = opts.hasChecksum ? xxh64(input) : 0;

    if (input.length > 0)
    {
        immutable size_t effSync = opts.syncInterval == 0 ? cfg.syncInterval
            : (opts.syncInterval == size_t.max ? input.length : opts.syncInterval);
        immutable size_t groupCap = effSync > 0 ? effSync : input.length;
        immutable size_t numGroups = (input.length + groupCap - 1) / groupCap;
        auto groups = new V2GroupPlan[numGroups];
        bool anyFilter = false;

        V2BlockSpan[] activeSpans;
        foreach (gi; 0 .. numGroups)
        {
            immutable size_t gStart = gi * groupCap;
            immutable size_t gEnd = gStart + groupCap < input.length
                ? gStart + groupCap
                : input.length;
            groups[gi] = prepareV2SyncGroup(input, gStart, gEnd, blockCap,
                cfg.enableSplit && !opts.disableBlockSplit, opts, null);
            if (groups[gi].hasFilter)
                anyFilter = true;
            if (cfg.finder == V2MatchFinder.rmf)
            {
                foreach (bi, kind; groups[gi].kinds)
                {
                    if (kind == V2BlockClass.compress)
                        activeSpans ~= groups[gi].spans[bi];
                }
            }
        }

        scope const(ubyte)[] lzAll = input;
        if (anyFilter || activeSpans.length > 0)
        {
            ensureSlice(st.lzInput, input.length);
            ubyte[] lzMut = st.lzInput[0 .. input.length];
            foreach (ref gp; groups)
            {
                if (gp.hasFilter)
                {
                    lzMut[gp.gStart .. gp.gEnd] = gp.filteredGroup[];
                    gp.filteredGroup = null;
                }
                else
                {
                    lzMut[gp.gStart .. gp.gEnd] = input[gp.gStart .. gp.gEnd];
                }
            }
            lzAll = lzMut;
        }

        uint[] rmfTable;
        if (activeSpans.length > 0)
        {
            ensureSlice(st.son, input.length);
            rmfTable = st.son[0 .. input.length];
            buildV2Rmf(st.lzInput[0 .. input.length], activeSpans, rmfTable,
                window, cfg.rmfDepth, cfg.niceLen, 1);
        }

        foreach (gi; 0 .. numGroups)
        {
            auto gRes = encodeV2SyncGroupBlocks(st, lzAll, rmfTable, groups[gi],
                cfg, opts, dst[outPos .. $]);
            if (!gRes.ok)
                return gRes;
            outPos += gRes.value;
        }
    }

    if (!opts.hasContentSize)
        dst[outPos++] = zphV2EndOfFrame;

    if (opts.hasChecksum)
    {
        store32LE(dst, outPos, cast(uint)(origHash & 0xFFFF_FFFFu));
        store32LE(dst, outPos + 4, cast(uint)(origHash >> 32));
        outPos += 8;
    }

    return success!size_t(outPos);
}

/// Encodes `input` across multiple ZPH v2 frames of at most `maxFrameSize` bytes
/// and appends a valid Skippable SIDX seek-index footer (`ZPH_V2_SPEC.md` §3.3).
Result!size_t zphV2EncodeMultiFrameWithSidx(
    ref ZphV2EncState st,
    scope const(ubyte)[] input,
    scope ubyte[] dst,
    size_t maxFrameSize,
    ZphV2EncOptions opts = ZphV2EncOptions.init)
{
    if (maxFrameSize == 0)
        return failure!size_t(ErrorKind.invalidArgs, "maxFrameSize must be >= 1");

    immutable size_t nFrames = input.length == 0 ? 1
        : (input.length + maxFrameSize - 1) / maxFrameSize;
    auto entries = new ZphSidxEntry[nFrames];
    size_t pos = 0;

    foreach (fi; 0 .. nFrames)
    {
        immutable size_t start = fi * maxFrameSize;
        immutable size_t end = start + maxFrameSize < input.length
            ? start + maxFrameSize
            : input.length;
        scope const(ubyte)[] slice = input.length == 0 ? input : input[start .. end];
        auto fRes = zphV2EncodeFrame(st, slice, dst[pos .. $], opts);
        if (!fRes.ok)
            return fRes;
        entries[fi] = ZphSidxEntry(fRes.value, slice.length);
        pos += fRes.value;
    }

    auto sRes = writeV2SidxFooter(entries[], dst[pos .. $]);
    if (!sRes.ok)
        return sRes;
    pos += sRes.value;
    return success!size_t(pos);
}

@safe unittest
{
    import zipd.compressor.xxhash : Xxh64;
    import zipd.compressor.zph_dec : zphDecode, zphDecodeToSink, zphInspect;
    import zipd.compressor.zph_enc : ZphEncContext, zphEncodeFrame;
    import zipd.compressor.zph_format : isZphMagic, putVarint;
    import zipd.compressor.zph_v2_dec : zphV2Decode;
    import zipd.compressor.zph_v2_format : readV2SidxFooter;

    void checkRoundTrip(
        scope const(ubyte)[] data,
        ZphV2EncOptions opts,
        string label)
    {
        ZphV2EncState enc;
        ubyte[] comp = new ubyte[zphV2EncodeBound(data.length, opts.maxBlockSize) + 256];
        auto er = zphV2EncodeFrame(enc, data, comp, opts);
        assert(er.ok, label ~ " encode failed: " ~ er.error.message);

        ubyte[] dec = new ubyte[data.length + 64];
        auto dr = zphV2Decode(comp[0 .. er.value], dec);
        assert(dr.ok, label ~ " decode failed: " ~ dr.error.message);
        assert(dr.value.consumed == er.value, label ~ " consumed mismatch");
        assert(dr.value.produced == data.length, label ~ " produced mismatch");
        assert(dec[0 .. data.length] == data, label ~ " output mismatch");
    }

    // 1. Empty & tiny inputs across all (hasContentSize x hasChecksum) modes
    ubyte[64] tinyBuf = void;
    foreach (i; 0 .. tinyBuf.length)
        tinyBuf[i] = cast(ubyte)((i * 29 + 7) & 0x7F);
    foreach (len; [0, 1, 2, 3, 7, 15, 64])
    {
        foreach (cs; [false, true])
        {
            foreach (chk; [false, true])
            {
                ZphV2EncOptions opts;
                opts.hasContentSize = cs;
                opts.hasChecksum = chk;
                checkRoundTrip(tinyBuf[0 .. len], opts, "tiny");
            }
        }
    }

    // 2. Synthetic structured / code / text corpora
    ubyte[] codeCorpus = new ubyte[6144];
    foreach (size_t i; 0 .. codeCorpus.length)
    {
        if (i % 20 == 0 && i + 5 <= codeCorpus.length)
        {
            immutable uint rel = cast(uint)((((i / 40) & 7) * 64) - cast(int)(i + 5));
            codeCorpus[i] = (i & 1) ? 0xE9 : 0xE8;
            store32LE(codeCorpus, i + 1, rel);
        }
        else if (i % 20 >= 5)
        {
            codeCorpus[i] = cast(ubyte)((i * 13 + (i % 17)) & 0xFF);
        }
    }
    ubyte[] armCorpus = new ubyte[4096];
    for (size_t i = 0; i + 4 <= armCorpus.length; i += 4)
    {
        if (i % 16 == 0)
        {
            immutable uint target = cast(uint)(((i / 32) & 3) * 128);
            immutable uint imm = (target - cast(uint) i) >> 2;
            store32LE(armCorpus, i, 0x9400_0000u | (imm & 0x03FF_FFFFu));
        }
        else
        {
            store32LE(armCorpus, i, cast(uint)(0xD100_03FFu ^ (i * 19)));
        }
    }
    ubyte[] richCorpus = new ubyte[8192];
    static immutable string textSeed =
        "function alpha(x, y) { return (x + y) * 16; }\n"
        ~ "function beta(a, b) { if (a == 0) return b; return alpha(a, b) + 42; }\n"
        ~ "const table_entry_01 = \"sample literal string 0123456789\";\n"
        ~ "0000111122223333444455556666777788889999\x00\x01\x02\x80\xFE\xFF\n";
    foreach (i; 0 .. richCorpus.length)
    {
        immutable size_t blkOff = i & 511;
        immutable ubyte baseB = cast(ubyte) textSeed[i % textSeed.length];
        richCorpus[i] = cast(ubyte)(baseB ^ ((i / 1024) * 3 + (blkOff / 128)));
    }

    // 3. Every pre-filter across multi-block LZ space + auto filter
    static immutable string[7] fltNames = [
        "filter-0", "filter-1", "filter-2", "filter-3",
        "filter-4", "filter-5", "filter-6"
    ];
    foreach (flt; 0 .. ZphV2Filter.max + 1)
    {
        ZphV2EncOptions opts;
        opts.maxBlockSize = 1024;
        opts.forceFilter = flt;
        checkRoundTrip(flt == ZphV2Filter.bcjArm64 ? armCorpus : codeCorpus,
            opts, fltNames[flt]);
    }
    {
        ZphV2EncOptions opts;
        opts.maxBlockSize = 2048;
        opts.forceFilter = -1;
        checkRoundTrip(codeCorpus, opts, "auto-bcjX86");
        checkRoundTrip(armCorpus, opts, "auto-bcjArm64");
        checkRoundTrip(richCorpus, opts, "auto-rich");
    }

    // 4. Exhaustive literal coding x transform x context matrix + O1 kLog + repeat + rebake
    foreach (tr; [ZphV2LitTransform.none, ZphV2LitTransform.subAll, ZphV2LitTransform.subFirst])
    {
        foreach (ctx; [ZphV2LitContext.order0, ZphV2LitContext.pos4,
                ZphV2LitContext.batchO1, ZphV2LitContext.inlineO1,
                ZphV2LitContext.inlineRef])
        {
            if (tr == ZphV2LitTransform.subFirst && ctx >= ZphV2LitContext.inlineO1)
                continue;

            ZphV2EncOptions opts;
            opts.maxBlockSize = 1536;
            opts.forceFilter = ZphV2Filter.none;
            opts.forceLitTransform = tr;
            opts.forceLitContext = ctx;
            opts.enableInlineModes = true;
            opts.forceAlign = 2;
            checkRoundTrip(richCorpus, opts, "lit-matrix");
        }
    }

    // Raw & RLE literal coding + raw & rle block types
    foreach (lc; [ZphV2LitCoding.raw, ZphV2LitCoding.rle])
    {
        ZphV2EncOptions opts;
        opts.maxBlockSize = 1024;
        opts.forceFilter = ZphV2Filter.none;
        opts.forceLitCoding = lc;
        opts.forceLitContext = ZphV2LitContext.order0;
        checkRoundTrip(richCorpus[0 .. 3072], opts, "lit-raw-rle");
    }
    foreach (bt; [ZphV2BlockType.raw, ZphV2BlockType.rle, ZphV2BlockType.compressed])
    {
        ZphV2EncOptions opts;
        opts.maxBlockSize = 1024;
        opts.forceBlockType = bt;
        ubyte[2048] uBuf = 0x5A;
        checkRoundTrip(bt == ZphV2BlockType.rle ? uBuf[] : richCorpus[0 .. 2048],
            opts, "blk-type");
    }

    // BatchO1 / InlineO1 with kLog in 1..3, preset & custom ctxMap, reuseMap=1, and repeat+rebake
    foreach (ctx; [ZphV2LitContext.batchO1, ZphV2LitContext.inlineO1])
    {
        foreach (uint kl; [1u, 2u, 3u])
        {
            foreach (custom; [0, 1])
            {
                ZphV2EncOptions opts;
                opts.maxBlockSize = 1536;
                opts.syncInterval = 4096;
                opts.forceFilter = ZphV2Filter.none;
                opts.forceLitContext = ctx;
                opts.forceKLog = kl;
                opts.forceCustomCtxMap = custom;
                opts.forceLitTransform = ZphV2LitTransform.none;
                opts.enableInlineModes = true;
                checkRoundTrip(richCorpus[0 .. 6144], opts, "o1-klog");

                // Reuse saved ctxMap across blocks
                opts.forceReuseMap = 1;
                checkRoundTrip(richCorpus[0 .. 6144], opts, "o1-reuseMap");

                // Repeat tables across blocks with new ctxMap (triggers rebakeTansO1CtxMap)
                opts.forceLitCoding = ZphV2LitCoding.repeat;
                opts.forceReuseMap = 0;
                checkRoundTrip(richCorpus[0 .. 4608], opts, "o1-repeat-rebake");
            }
        }
    }

    // 5. All sequence context combinations, Align modes (incl. repeat + nAlign==0),
    //    subFirst firstLits (raw/rle/tans/repeat), and syncPoint resets.
    foreach (mlC; [0, 1])
    {
        foreach (ofC; [0, 1])
        {
            foreach (alM; [0, 1, 2, 3])
            {
                ZphV2EncOptions opts;
                opts.maxBlockSize = 1024;
                opts.syncInterval = 2048;
                opts.forceFilter = ZphV2Filter.none;
                opts.forceLitTransform = ZphV2LitTransform.subFirst;
                opts.forceLitContext = ZphV2LitContext.pos4;
                opts.forceMlCtx = mlC;
                opts.forceOfCtx = ofC;
                opts.forceAlign = alM;
                opts.forceSeqRepeat = 1;
                checkRoundTrip(richCorpus[0 .. 5120], opts, "seq-matrix");
            }
        }
    }
    // Verify intermediate raw/rle block with syncPoint==false preserves repeat state
    {
        ubyte[] midRaw = new ubyte[4096];
        midRaw[0 .. 1024] = richCorpus[0 .. 1024];
        midRaw[1024 .. 2048] = 0x33; // triggers RLE block in middle
        midRaw[2048 .. 4096] = richCorpus[0 .. 2048];
        ZphV2EncOptions opts;
        opts.maxBlockSize = 1024;
        opts.syncInterval = 3072; // RLE at 1024 has syncPoint=false, block 3 triggers syncPoint
        opts.forceFilter = ZphV2Filter.none;
        opts.forceLitCoding = ZphV2LitCoding.repeat;
        opts.forceSeqRepeat = 1;
        checkRoundTrip(midRaw, opts, "raw-rle-preserves-repeat");
    }

    // 6. ZphV2Window compaction across > 2.5 MiB output using 3x1MiB RLE blocks + tail block
    {
        ubyte[128] streamComp = void;
        size_t sp = 0;
        streamComp[sp .. sp + 4] = zphMagic[];
        streamComp[sp + 4] = zphV2Version;
        streamComp[sp + 5] = zphV2FlagContentSize | zphV2FlagChecksum;
        streamComp[sp + 6] = zphV2MinWindowLog; // window = 1024, cap ~ 2 MiB + 1 KiB
        sp += 7;
        immutable ulong rleTotal = 3uL * zphV2BlockMax + 128uL;
        assert(putVarint(streamComp[], sp, rleTotal));

        ubyte[3] rleBytes = [0xAA, 0xBB, 0xCC];
        Xxh64 bigHash;
        bigHash.reset(0);
        ubyte[] chunk = new ubyte[zphV2BlockMax];
        foreach (bi; 0 .. 3)
        {
            streamComp[sp++] = cast(ubyte) ZphV2BlockType.rle;
            assert(putVarint(streamComp[], sp, zphV2BlockMax));
            streamComp[sp++] = rleBytes[bi];
            chunk[] = rleBytes[bi];
            bigHash.put(chunk);
        }
        streamComp[sp++] = cast(ubyte) ZphV2BlockType.rle;
        assert(putVarint(streamComp[], sp, 128));
        streamComp[sp++] = 0xDD;
        chunk[0 .. 128] = 0xDD;
        bigHash.put(chunk[0 .. 128]);
        immutable ulong expBigHash = bigHash.finish();
        store32LE(streamComp[], sp, cast(uint)(expBigHash & 0xFFFF_FFFFu));
        store32LE(streamComp[], sp + 4, cast(uint)(expBigHash >> 32));
        sp += 8;

        ulong sinkTotal = 0;
        auto sinkRes = zphDecodeToSink(streamComp[0 .. sp],
            (scope const(ubyte)[] part) {
                sinkTotal += part.length;
                return true;
            });
        assert(sinkRes.ok && sinkRes.value.produced == rleTotal
            && sinkTotal == rleTotal);
    }

    // 7. Mixed Skippable + ZPH v1 + ZPH v2 SIDX multi-frame + streaming v2 (hasContentSize=false)
    {
        ubyte[] skipOnly = [0x5A, 0x50, 0x48, 0xB0, 4, 0, 0, 0, 'M', 'E', 'T', 'A'];
        assert(isZphMagic(skipOnly));
        ubyte[16] emptyOut;
        auto skipDec = zphDecode(skipOnly, emptyOut);
        assert(skipDec.ok && skipDec.value.consumed == skipOnly.length
            && skipDec.value.produced == 0 && skipDec.value.frames == 0);
        auto skipInsp = zphInspect(skipOnly);
        assert(skipInsp.ok && skipInsp.value.frames == 0 && skipInsp.value.contentSize == 0);

        // Truncated skippable must fail
        assert(!zphDecode(skipOnly[0 .. 10], emptyOut).ok);
        assert(!zphInspect(skipOnly[0 .. 10]).ok);

        ubyte[] v1In = richCorpus[0 .. 2000].dup;
        ubyte[] v2SidxIn = codeCorpus[0 .. 4000].dup;
        ubyte[] v2StreamIn = richCorpus[2000 .. 4500].dup;

        ZphEncContext v1Enc;
        ubyte[] v1Comp = new ubyte[8192];
        auto v1R = zphEncodeFrame(v1Enc, v1In, v1Comp, 3);
        assert(v1R.ok);

        ZphV2EncState v2Enc;
        ubyte[] sidxComp = new ubyte[16_384];
        auto sidxR = zphV2EncodeMultiFrameWithSidx(v2Enc, v2SidxIn, sidxComp, 1500);
        assert(sidxR.ok);

        ZphV2EncOptions sOpts;
        sOpts.hasContentSize = false;
        sOpts.hasChecksum = true;
        sOpts.maxBlockSize = 1024;
        ubyte[] streamComp = new ubyte[8192];
        auto stR = zphV2EncodeFrame(v2Enc, v2StreamIn, streamComp, sOpts);
        assert(stR.ok);

        ubyte[] mixed = skipOnly ~ v1Comp[0 .. v1R.value]
            ~ sidxComp[0 .. sidxR.value] ~ streamComp[0 .. stR.value];
        ubyte[] expected = v1In ~ v2SidxIn ~ v2StreamIn;
        ubyte[] got = new ubyte[expected.length + 64];

        assert(isZphMagic(mixed));
        auto mDec = zphDecode(mixed, got);
        assert(mDec.ok && mDec.value.consumed == mixed.length
            && mDec.value.produced == expected.length
            && mDec.value.frames == 5);
        assert(got[0 .. expected.length] == expected);

        auto mInsp = zphInspect(mixed);
        assert(mInsp.ok && mInsp.value.frames == 5
            && mInsp.value.contentSize == expected.length
            && mInsp.value.checksums == 5);
    }

    // 8. Truncation sweep & deterministic corruption fuzzing
    {
        ZphV2EncOptions fOpts;
        fOpts.level = 6;
        fOpts.maxBlockSize = 1024;
        fOpts.syncInterval = 2048;
        fOpts.forceLitTransform = ZphV2LitTransform.subFirst;
        fOpts.forceLitContext = ZphV2LitContext.batchO1;
        fOpts.forceMlCtx = 1;
        fOpts.forceOfCtx = 1;
        fOpts.forceAlign = 2;

        ZphV2EncState fEnc;
        ubyte[] fIn = richCorpus[0 .. 4096];
        ubyte[] fComp = new ubyte[16_384];
        auto fRes = zphV2EncodeFrame(fEnc, fIn, fComp, fOpts);
        assert(fRes.ok);
        immutable size_t cLen = fRes.value;

        ubyte[] fOut = new ubyte[fIn.length + 64];
        auto okChk = zphV2Decode(fComp[0 .. cLen], fOut);
        assert(okChk.ok && fOut[0 .. fIn.length] == fIn);

        // Full prefix truncation sweep
        foreach (cut; 0 .. cLen)
        {
            auto tRes = zphV2Decode(fComp[0 .. cut], fOut);
            assert(!tRes.ok);
            auto tiRes = zphInspect(fComp[0 .. cut]);
            if (cut > 0)
                assert(!tiRes.ok || tiRes.value.contentSize != fIn.length);
        }

        // 640 deterministic corruptions
        ubyte[] mutated = fComp[0 .. cLen].dup;
        uint rng = 0x5A50_4802u;
        foreach (iter; 0 .. 640)
        {
            mutated[] = fComp[0 .. cLen];
            rng = rng * 1664525u + 1013904223u;
            immutable size_t idx0 = rng % cLen;
            immutable ubyte mask0 = cast(ubyte)(1u << ((rng >> 24) & 7u));
            mutated[idx0] ^= mask0;
            if ((iter & 3) == 1 && cLen > 12)
            {
                rng = rng * 1664525u + 1013904223u;
                mutated[rng % cLen] ^= cast(ubyte)((rng >> 16) | 1u);
            }
            auto mRes = zphV2Decode(mutated, fOut);
            if (mRes.ok)
                assert(mRes.value.produced == fIn.length
                    && fOut[0 .. fIn.length] == fIn);
        }
    }

    // 9. Marco 3: Levels 1..9 round-trip, determinism, optimal > L1 ratio, and fast-bypass split
    {
        ubyte[] logCorpus = new ubyte[24_576];
        static immutable string logA = "2026-11-26T14:00:00Z INFO req_id=1001 user=alice lat=14ms ok\n";
        static immutable string logB = "2026-11-26T14:00:01Z INFO req_id=1002 user=alice lat=19ms ok\n";
        size_t lp = 0;
        uint lidx = 0;
        while (lp < logCorpus.length)
        {
            string s = (lidx++ % 3 == 0) ? logB : logA;
            immutable size_t c = lp + s.length <= logCorpus.length
                ? s.length : logCorpus.length - lp;
            logCorpus[lp .. lp + c] = cast(const(ubyte)[]) s[0 .. c];
            lp += c;
        }

        size_t l1RichSz = 0;
        size_t l6RichSz = 0;
        size_t l9RichSz = 0;
        size_t l1LogSz = 0;
        size_t l6LogSz = 0;
        size_t l9LogSz = 0;

        foreach (uint lvl; 1 .. 10)
        {
            ZphV2EncOptions lOpts;
            lOpts.level = lvl;
            checkRoundTrip(richCorpus, lOpts, "lvl-rich");
            checkRoundTrip(codeCorpus, lOpts, "lvl-code");
            checkRoundTrip(armCorpus, lOpts, "lvl-arm");
            checkRoundTrip(logCorpus, lOpts, "lvl-log");

            if (lvl == 1 || lvl == 6 || lvl == 9)
            {
                ZphV2EncState e1, e2;
                ubyte[] c1 = new ubyte[zphV2EncodeBound(logCorpus.length)];
                ubyte[] c2 = new ubyte[zphV2EncodeBound(logCorpus.length)];
                auto r1 = zphV2EncodeFrame(e1, logCorpus, c1, lOpts);
                auto r2 = zphV2EncodeFrame(e2, logCorpus, c2, lOpts);
                assert(r1.ok && r2.ok && r1.value == r2.value
                    && c1[0 .. r1.value] == c2[0 .. r2.value]);

                ubyte[] rc = new ubyte[zphV2EncodeBound(richCorpus.length)];
                auto rr = zphV2EncodeFrame(e1, richCorpus, rc, lOpts);
                assert(rr.ok);

                if (lvl == 1) { l1RichSz = rr.value; l1LogSz = r1.value; }
                if (lvl == 6) { l6RichSz = rr.value; l6LogSz = r1.value; }
                if (lvl == 9) { l9RichSz = rr.value; l9LogSz = r1.value; }
            }
        }
        import std.format : format;
        assert(l6RichSz < l1RichSz && l9RichSz <= l1RichSz,
            format("rich l1=%s l6=%s l9=%s", l1RichSz, l6RichSz, l9RichSz));
        assert(l6LogSz <= l1LogSz && l9LogSz <= l1LogSz,
            format("log l1=%s l6=%s l9=%s", l1LogSz, l6LogSz, l9LogSz));

        // Mixed [32K text | 32K LCG random] at L6 must emit a raw block for the noise span
        ubyte[] mixSplit = new ubyte[65_536];
        foreach (i; 0 .. 32_768)
            mixSplit[i] = richCorpus[i % richCorpus.length];
        uint rng = 0xDEAD_BEEFu;
        foreach (i; 32_768 .. 65_536)
        {
            rng = rng * 1664525u + 1013904223u;
            mixSplit[i] = cast(ubyte)(rng >> 24);
        }
        ZphV2EncState mEnc;
        ubyte[] mComp = new ubyte[zphV2EncodeBound(mixSplit.length)];
        ZphV2EncOptions mOpts;
        mOpts.level = 6;
        auto mRes = zphV2EncodeFrame(mEnc, mixSplit, mComp, mOpts);
        assert(mRes.ok);
        auto mInsp = zphInspect(mComp[0 .. mRes.value]);
        assert(mInsp.ok && mInsp.value.rawBlocks >= 1 && mInsp.value.blocks >= 2);
        ubyte[] mOut = new ubyte[mixSplit.length];
        auto mDec = zphDecode(mComp[0 .. mRes.value], mOut);
        assert(mDec.ok && mOut == mixSplit);
    }
}
