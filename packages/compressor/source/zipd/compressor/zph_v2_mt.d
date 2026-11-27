/**
 * Multi-threaded ZPH v2 encoder and decoder with memory governor
 * (`ZPH_V2_SPEC.md` §9).
 *
 * Compression:
 *   - Intra-frame parallelism via Sync Groups (`syncPoint == 1`) + 2-stage
 *     deterministic compact RMF (`zph_v2_rmf.d`) + parallel pre-filters &
 *     XXH64. Output is 100% bit-identical for any thread count (1..128).
 *
 * Decompression:
 *   - Inter-frame parallelism via `SIDX` seek index (with linear scan fallback
 *     on concatenated or unindexed streams, and seamless v1 fallback).
 *   - Intra-frame Sync-Group Stage A (parallel tANS decode) -> Stage B/C
 *     (ordered LZ + inverse filter + XXH64 + sink) pipeline.
 *   - `maxMemory` governor bounding simultaneous frame windows.
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_v2_mt;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;

import zipd.compressor.errors : ErrorInfo, ErrorKind, Result, failure,
    noError, success;
import zipd.compressor.settings : defaultMaxMemory;
import zipd.compressor.unsafe : condNotifyAll, condWait, joinThread, mutexLock,
    mutexUnlock, newCondition, newMutex, spawnThread;
import zipd.compressor.xxhash : Xxh64, xxh64;
import zipd.compressor.zph_dec : ZphDecodeResult, ZphSink, zphDecodeToSink;
import zipd.compressor.zph_format : getVarint, putVarint, zphMagic,
    zphSkipMagic;
import zipd.compressor.zph_table : load32LE, store32LE;
import zipd.compressor.zph_v2_dec : V2DecodedEntropy, ZphV2DecState,
    ZphV2FrameHeader, ZphV2InspectResult, ZphV2Sink, ZphV2Window,
    decodeV2BlockStageA, executeV2BlockStageB, load64LE, parseV2FrameHeader,
    zphV2DecodeFrame, zphV2InspectFrame;
import zipd.compressor.zph_v2_enc : V2BlockClass, V2GroupPlan, V2LevelCfg,
    V2ParserKind, ZphV2EncOptions, ZphV2EncState, encodeV2SyncGroupBlocks,
    isNonOptimalParser, prepareV2SyncGroup, v2LevelConfig, zphV2EncodeBound,
    zphV2EncodeFrame;
import zipd.compressor.zph_v2_filters : applyV2FilterDecode;
import zipd.compressor.zph_v2_format : ZphSidxEntry, ZphV2BlockType,
    ZphV2Filter, readV2SidxFooter, unpackV2BlockHeader, zphV2BlockMax,
    zphV2EndOfFrame, zphV2FlagChecksum, zphV2FlagContentSize,
    zphV2InitialReps, zphV2MaxWindowLog, zphV2NumReps, zphV2Version;
import zipd.compressor.zph_v2_opt : V2BlockSpan;
import zipd.compressor.zph_v2_rmf : buildV2Rmf;

@safe:

// ------------------------------------------------------------------ //
// 1. Intra-Frame Multi-Thread Encoder
// ------------------------------------------------------------------ //

private final class EncPrepPool
{
    Mutex mtx;
    const(ubyte)[] input;
    ubyte[] lzInput;
    V2GroupPlan[] groups;
    size_t groupCap;
    size_t blockCap;
    bool enableSplit;
    ZphV2EncOptions opts;
    size_t nextGroup;

    this(const(ubyte)[] input_, ubyte[] lzInput_, V2GroupPlan[] groups_,
        size_t groupCap_, size_t blockCap_, bool enableSplit_,
        ZphV2EncOptions opts_) @safe
    {
        mtx = newMutex();
        input = input_;
        lzInput = lzInput_;
        groups = groups_;
        groupCap = groupCap_;
        blockCap = blockCap_;
        enableSplit = enableSplit_;
        opts = opts_;
    }
}

private void encPrepWorker(EncPrepPool pool) @safe nothrow
{
    while (true)
    {
        size_t gi = size_t.max;
        mutexLock(pool.mtx);
        if (pool.nextGroup < pool.groups.length)
            gi = pool.nextGroup++;
        mutexUnlock(pool.mtx);
        if (gi == size_t.max)
            break;

        immutable size_t gStart = gi * pool.groupCap;
        immutable size_t gEnd = gStart + pool.groupCap < pool.input.length
            ? gStart + pool.groupCap
            : pool.input.length;
        pool.groups[gi] = prepareV2SyncGroup(pool.input, gStart, gEnd,
            pool.blockCap, pool.enableSplit, pool.opts, pool.lzInput);
    }
}

private final class EncGroupPool
{
    Mutex mtx;
    const(ubyte)[] lzAll;
    const(uint)[] rmfTable;
    const(V2GroupPlan)[] groups;
    V2LevelCfg cfg;
    ZphV2EncOptions opts;
    size_t blockCap;
    ubyte[][] groupOut;
    size_t[] groupLen;
    ErrorInfo[] groupErr;
    size_t nextGroup;

    this(const(ubyte)[] lzAll_, const(uint)[] rmfTable_,
        const(V2GroupPlan)[] groups_, V2LevelCfg cfg_,
        ZphV2EncOptions opts_, size_t blockCap_) @safe
    {
        mtx = newMutex();
        lzAll = lzAll_;
        rmfTable = rmfTable_;
        groups = groups_;
        cfg = cfg_;
        opts = opts_;
        blockCap = blockCap_;
        groupOut = new ubyte[][groups_.length];
        groupLen = new size_t[groups_.length];
        groupErr = new ErrorInfo[groups_.length];
    }
}

private void encGroupWorker(EncGroupPool pool) @safe nothrow
{
    ZphV2EncState st;
    while (true)
    {
        size_t gi = size_t.max;
        mutexLock(pool.mtx);
        if (pool.nextGroup < pool.groups.length)
            gi = pool.nextGroup++;
        mutexUnlock(pool.mtx);
        if (gi == size_t.max)
            break;

        immutable size_t gLen = pool.groups[gi].gEnd - pool.groups[gi].gStart;
        immutable size_t need = zphV2EncodeBound(gLen, pool.blockCap);
        auto outBuf = new ubyte[need];
        auto res = encodeV2SyncGroupBlocks(st, pool.lzAll, pool.rmfTable,
            pool.groups[gi], pool.cfg, pool.opts, outBuf);
        if (!res.ok)
        {
            pool.groupErr[gi] = res.error;
            continue;
        }
        pool.groupOut[gi] = outBuf;
        pool.groupLen[gi] = res.value;
    }
}

/**
 * Encodes `input` as a single complete ZPH v2 frame into `dst` using up to
 * `threads` workers. Output is 100% bit-identical to `zphV2EncodeFrame`.
 */
Result!size_t zphV2EncodeFrameMT(
    const(ubyte)[] input,
    scope ubyte[] dst,
    ZphV2EncOptions opts = ZphV2EncOptions.init,
    size_t threads = 1) @safe
{
    if (threads <= 1 || input.length == 0)
    {
        ZphV2EncState st;
        return zphV2EncodeFrame(st, input, dst, opts);
    }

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

    immutable size_t effSync = opts.syncInterval == 0 ? cfg.syncInterval
        : (opts.syncInterval == size_t.max ? input.length : opts.syncInterval);
    immutable size_t groupCap = effSync > 0 ? effSync : input.length;
    immutable size_t numGroups = (input.length + groupCap - 1) / groupCap;

    auto groups = new V2GroupPlan[numGroups];

    // Stage 0: parallel Sync-Group split + pre-filter + optional XXH64.
    ulong origHash = 0;
    Thread hashThread;
    if (opts.hasChecksum)
    {
        if (input.length >= 256 * 1024)
        {
            hashThread = spawnThread(() @safe nothrow {
                origHash = xxh64(input);
            });
        }
        else
        {
            origHash = xxh64(input);
        }
    }

    immutable size_t prepWorkers = threads < numGroups ? threads : numGroups;
    if (prepWorkers <= 1)
    {
        foreach (gi; 0 .. numGroups)
        {
            immutable size_t gStart = gi * groupCap;
            immutable size_t gEnd = gStart + groupCap < input.length
                ? gStart + groupCap : input.length;
            groups[gi] = prepareV2SyncGroup(input, gStart, gEnd, blockCap,
                cfg.enableSplit && !opts.disableBlockSplit, opts, null);
        }
    }
    else
    {
        auto prepPool = new EncPrepPool(input, null, groups, groupCap,
            blockCap, cfg.enableSplit && !opts.disableBlockSplit, opts);
        auto pThs = new Thread[prepWorkers - 1];
        foreach (i; 0 .. prepWorkers - 1)
        {
            pThs[i] = spawnThread(() @safe nothrow {
                encPrepWorker(prepPool);
            });
        }
        encPrepWorker(prepPool);
        foreach (t; pThs)
            joinThread(t);
    }

    if (hashThread !is null)
        joinThread(hashThread);

    bool anyFilter = false;
    V2BlockSpan[] activeSpans;
    foreach (ref gp; groups)
    {
        if (gp.hasFilter)
            anyFilter = true;
        if (!isNonOptimalParser(cfg.parser))
        {
            foreach (bi, kind; gp.kinds)
            {
                if (kind == V2BlockClass.compress)
                    activeSpans ~= gp.spans[bi];
            }
        }
    }

    const(ubyte)[] lzInput = input;
    if (anyFilter)
    {
        auto lzMut = new ubyte[input.length];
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
        lzInput = lzMut;
    }

    // Stage 1 + 2: parallel deterministic compact RMF.
    uint[] rmfTable;
    if (!isNonOptimalParser(cfg.parser) && activeSpans.length > 0)
    {
        rmfTable = new uint[input.length];
        buildV2Rmf(lzInput, activeSpans, rmfTable, window, cfg.rmfDepth,
            cfg.niceLen, threads);
    }

    // Stage 3: dynamic Sync-Group worker queue.
    immutable size_t encWorkers = threads < numGroups ? threads : numGroups;
    if (encWorkers <= 1)
    {
        ZphV2EncState st;
        foreach (gi; 0 .. numGroups)
        {
            auto gRes = encodeV2SyncGroupBlocks(st, lzInput, rmfTable,
                groups[gi], cfg, opts, dst[outPos .. $]);
            if (!gRes.ok)
                return gRes;
            outPos += gRes.value;
        }
    }
    else
    {
        auto encPool = new EncGroupPool(lzInput, rmfTable, groups, cfg, opts,
            blockCap);
        auto eThs = new Thread[encWorkers - 1];
        foreach (i; 0 .. encWorkers - 1)
        {
            eThs[i] = spawnThread(() @safe nothrow {
                encGroupWorker(encPool);
            });
        }
        encGroupWorker(encPool);
        foreach (t; eThs)
            joinThread(t);

        foreach (gi; 0 .. numGroups)
        {
            if (!encPool.groupErr[gi].ok)
                return failure!size_t(encPool.groupErr[gi].kind,
                    encPool.groupErr[gi].message);
            immutable size_t gl = encPool.groupLen[gi];
            if (dst.length - outPos < gl)
                return failure!size_t(ErrorKind.invalidArgs,
                    "zph v2 encode buffer too small");
            dst[outPos .. outPos + gl] = encPool.groupOut[gi][0 .. gl];
            outPos += gl;
            encPool.groupOut[gi] = null;
        }
    }

    if (!opts.hasContentSize)
        dst[outPos++] = zphV2EndOfFrame;

    if (opts.hasChecksum)
    {
        if (dst.length - outPos < 8)
            return failure!size_t(ErrorKind.invalidArgs,
                "zph v2 encode buffer too small");
        store32LE(dst, outPos, cast(uint)(origHash & 0xFFFF_FFFFu));
        store32LE(dst, outPos + 4, cast(uint)(origHash >> 32));
        outPos += 8;
    }

    return success!size_t(outPos);
}

// ------------------------------------------------------------------ //
// 2. Multi-Thread Decoder with Memory Governor
// ------------------------------------------------------------------ //

private ErrorInfo corrupt(string msg) pure nothrow @nogc
{
    return ErrorInfo(ErrorKind.corruptInput, msg);
}

private struct V2DecBlockJob
{
    ZphV2BlockType btype;
    ZphV2Filter filter;
    bool syncPoint;
    size_t decSize;
    ulong blockFramePos;
    size_t payloadOff;
    size_t payloadLen;
    ubyte rleByte;
}

private struct V2DecGroupSpan
{
    size_t startJob;
    size_t endJob;
}

private final class DecStageAPool
{
    Mutex mtx;
    Condition cv;
    const(ubyte)[] frameSrc;
    const(V2DecBlockJob)[] jobs;
    const(V2DecGroupSpan)[] groups;

    V2DecodedEntropy[][] slotEnt;
    size_t[] slotGroup; // size_t.max = unused
    bool[] slotReady;
    ErrorInfo[] slotErr;

    size_t nextGroup;
    size_t completedGroups;
    size_t maxInFlight;
    bool cancel;

    this(const(ubyte)[] frameSrc_, const(V2DecBlockJob)[] jobs_,
        const(V2DecGroupSpan)[] groups_, size_t maxInFlight_) @safe
    {
        mtx = newMutex();
        cv = newCondition(mtx);
        frameSrc = frameSrc_;
        jobs = jobs_;
        groups = groups_;
        maxInFlight = maxInFlight_;
        slotEnt = new V2DecodedEntropy[][maxInFlight_];
        slotGroup = new size_t[maxInFlight_];
        slotGroup[] = size_t.max;
        slotReady = new bool[maxInFlight_];
        slotErr = new ErrorInfo[maxInFlight_];
    }
}

private void decStageAWorker(DecStageAPool pool) @safe nothrow
{
    ZphV2DecState st;
    while (true)
    {
        size_t gi = size_t.max;
        size_t slot = 0;

        mutexLock(pool.mtx);
        while (true)
        {
            if (pool.cancel || pool.nextGroup >= pool.groups.length)
            {
                mutexUnlock(pool.mtx);
                return;
            }
            if (pool.nextGroup < pool.completedGroups + pool.maxInFlight)
            {
                gi = pool.nextGroup++;
                slot = gi % pool.maxInFlight;
                pool.slotGroup[slot] = gi;
                pool.slotReady[slot] = false;
                pool.slotErr[slot] = noError;
                break;
            }
            condWait(pool.cv);
        }
        mutexUnlock(pool.mtx);

        immutable auto gs = pool.groups[gi];
        immutable size_t nJobs = gs.endJob - gs.startJob;
        if (pool.slotEnt[slot].length < nJobs)
            pool.slotEnt[slot] = new V2DecodedEntropy[nJobs];

        st.resetFrame();
        ErrorInfo err = noError;
        foreach (ji; 0 .. nJobs)
        {
            immutable auto jb = pool.jobs[gs.startJob + ji];
            if (jb.syncPoint)
                st.resetSyncPoint();
            if (jb.btype == ZphV2BlockType.compressed)
            {
                err = decodeV2BlockStageA(
                    pool.frameSrc[jb.payloadOff .. jb.payloadOff + jb.payloadLen],
                    jb.decSize, st, pool.slotEnt[slot][ji]);
                if (!err.ok)
                    break;
            }
        }

        mutexLock(pool.mtx);
        pool.slotErr[slot] = err;
        pool.slotReady[slot] = true;
        if (!err.ok)
            pool.cancel = true;
        condNotifyAll(pool.cv);
        mutexUnlock(pool.mtx);
    }
}

/**
 * Decodes a single ZPH v2 frame slice `frameSrc` into `sink` using up to
 * `threads` workers (Sync-Group Stage A parallel tANS + Stage B/C LZ/filter).
 */
ErrorInfo zphV2DecodeFrameMT(
    const(ubyte)[] frameSrc,
    scope ZphV2Sink sink,
    size_t threads,
    uint maxWindowLog,
    out ulong produced) @safe
{
    produced = 0;
    ZphV2FrameHeader h;
    size_t at = 0;
    auto hErr = parseV2FrameHeader(frameSrc, at, h);
    if (!hErr.ok)
        return hErr;
    if (h.windowLog > maxWindowLog)
        return ErrorInfo(ErrorKind.unsupported, "zph v2 windowLog exceeds limit");

    if (threads <= 1)
    {
        ZphV2Window w;
        ZphV2DecState st;
        size_t pos = 0;
        return zphV2DecodeFrame(frameSrc, pos, w, st, sink, maxWindowLog,
            produced);
    }

    // Pre-scan block headers and Sync Groups.
    at = h.headerBytes;
    V2DecBlockJob[] jobs;
    V2DecGroupSpan[] groups;
    ulong scanProd = 0;
    size_t curGroupStart = 0;

    while (true)
    {
        if (h.hasContentSize && scanProd >= h.contentSize)
            break;
        if (at >= frameSrc.length)
            return corrupt("truncated zph v2 frame before block end");

        immutable ubyte hdrByte = frameSrc[at++];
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

        if (syncPoint && jobs.length > curGroupStart)
        {
            groups ~= V2DecGroupSpan(curGroupStart, jobs.length);
            curGroupStart = jobs.length;
        }

        ulong decSize64 = 0;
        if (!getVarint(frameSrc, at, decSize64) || decSize64 == 0
            || decSize64 > zphV2BlockMax)
            return corrupt("invalid zph v2 block decodedSize");
        if (decSize64 > ulong.max - scanProd)
            return corrupt("zph v2 frame size overflow");
        if (h.hasContentSize && scanProd + decSize64 > h.contentSize)
            return corrupt("zph v2 block exceeds frame contentSize");

        immutable size_t decSize = cast(size_t) decSize64;
        V2DecBlockJob jb;
        jb.btype = btype;
        jb.filter = filter;
        jb.syncPoint = syncPoint;
        jb.decSize = decSize;
        jb.blockFramePos = scanProd;

        if (btype == ZphV2BlockType.raw)
        {
            if (frameSrc.length - at < decSize)
                return corrupt("truncated raw zph v2 block");
            jb.payloadOff = at;
            jb.payloadLen = decSize;
            at += decSize;
        }
        else if (btype == ZphV2BlockType.rle)
        {
            if (at >= frameSrc.length)
                return corrupt("truncated rle zph v2 block");
            jb.rleByte = frameSrc[at++];
        }
        else
        {
            ulong compSize64 = 0;
            if (!getVarint(frameSrc, at, compSize64) || compSize64 == 0
                || compSize64 > frameSrc.length - at)
                return corrupt("invalid zph v2 compressed block size");
            jb.payloadOff = at;
            jb.payloadLen = cast(size_t) compSize64;
            at += jb.payloadLen;
        }

        jobs ~= jb;
        scanProd += decSize;
    }

    if (jobs.length > curGroupStart)
        groups ~= V2DecGroupSpan(curGroupStart, jobs.length);

    ulong wantHash = 0;
    if (h.hasChecksum)
    {
        if (frameSrc.length - at < 8)
            return corrupt("truncated zph v2 checksum");
        wantHash = load64LE(frameSrc, at);
        at += 8;
    }

    if (groups.length < 2 || jobs.length < 4)
    {
        ZphV2Window w;
        ZphV2DecState st;
        size_t pos = 0;
        return zphV2DecodeFrame(frameSrc, pos, w, st, sink, maxWindowLog,
            produced);
    }

    immutable size_t maxInFlight = groups.length < threads + 2
        ? groups.length
        : threads + 2;
    immutable size_t nWorkers = (threads - 1) < maxInFlight
        ? (threads - 1)
        : maxInFlight;
    auto pool = new DecStageAPool(frameSrc, jobs, groups, maxInFlight);
    auto workers = new Thread[nWorkers];
    foreach (i; 0 .. nWorkers)
    {
        workers[i] = spawnThread(() @safe nothrow {
            decStageAWorker(pool);
        });
    }

    ZphV2Window w;
    w.beginFrame(h.windowLog, h.hasContentSize, h.contentSize, frameSrc.length);
    uint[zphV2NumReps] reps = zphV2InitialReps;
    ubyte[] filterBuf;
    Xxh64 xxh;
    if (h.hasChecksum)
        xxh.reset(0);

    ErrorInfo outErr = noError;
    foreach (gi; 0 .. groups.length)
    {
        immutable size_t slot = gi % maxInFlight;
        mutexLock(pool.mtx);
        while (!pool.slotReady[slot] || pool.slotGroup[slot] != gi)
        {
            if (pool.cancel && pool.slotReady[slot] && pool.slotGroup[slot] == gi)
                break;
            condWait(pool.cv);
        }
        immutable ErrorInfo sErr = pool.slotErr[slot];
        mutexUnlock(pool.mtx);

        if (!sErr.ok)
        {
            outErr = sErr;
            break;
        }

        immutable auto gs = groups[gi];
        foreach (ji; 0 .. gs.endJob - gs.startJob)
        {
            immutable auto jb = jobs[gs.startJob + ji];
            if (jb.syncPoint)
                reps = zphV2InitialReps;

            w.prepare(jb.decSize);
            if (jb.btype == ZphV2BlockType.raw)
            {
                w.buf[w.pos .. w.pos + jb.decSize] =
                    frameSrc[jb.payloadOff .. jb.payloadOff + jb.decSize];
            }
            else if (jb.btype == ZphV2BlockType.rle)
            {
                w.buf[w.pos .. w.pos + jb.decSize] = jb.rleByte;
            }
            else
            {
                auto bErr = executeV2BlockStageB(
                    frameSrc[jb.payloadOff .. jb.payloadOff + jb.payloadLen],
                    jb.decSize, jb.blockFramePos, w.window,
                    pool.slotEnt[slot][ji], reps, w.buf, w.pos);
                pool.slotEnt[slot][ji] = V2DecodedEntropy.init;
                if (!bErr.ok)
                {
                    outErr = bErr;
                    break;
                }
            }

            immutable size_t blkStart = w.pos;
            w.pos += jb.decSize;
            produced += jb.decSize;

            scope const(ubyte)[] emitSlice;
            if (jb.filter == ZphV2Filter.none)
            {
                emitSlice = w.buf[blkStart .. blkStart + jb.decSize];
            }
            else
            {
                if (filterBuf.length < jb.decSize)
                    filterBuf = new ubyte[jb.decSize];
                applyV2FilterDecode(jb.filter,
                    w.buf[blkStart .. blkStart + jb.decSize],
                    filterBuf[0 .. jb.decSize], jb.blockFramePos);
                emitSlice = filterBuf[0 .. jb.decSize];
            }

            if (h.hasChecksum)
                xxh.put(emitSlice);
            if (sink !is null && !sink(emitSlice))
            {
                outErr = ErrorInfo(ErrorKind.io, "write failed");
                break;
            }
        }

        if (!outErr.ok)
            break;

        mutexLock(pool.mtx);
        pool.completedGroups = gi + 1;
        condNotifyAll(pool.cv);
        mutexUnlock(pool.mtx);
    }

    if (!outErr.ok)
    {
        mutexLock(pool.mtx);
        pool.cancel = true;
        condNotifyAll(pool.cv);
        mutexUnlock(pool.mtx);
    }
    foreach (t; workers)
        joinThread(t);

    if (!outErr.ok)
        return outErr;

    if (h.hasChecksum && xxh.finish() != wantHash)
        return ErrorInfo(ErrorKind.checksum, "zph v2 checksum mismatch");

    return noError;
}

private struct V2FrameDesc
{
    size_t off;
    size_t len;
    uint windowLog;
    ulong contentSize;
    bool hasContentSize;
}

private final class DecFramePool
{
    Mutex mtx;
    Condition cv;
    const(ubyte)[] src;
    const(V2FrameDesc)[] frames;
    size_t intraThreads;
    uint maxWindowLog;
    bool discardOutput;

    ubyte[][] slotOutBuf;
    size_t[] slotOutLen;
    ulong[] slotProduced;
    size_t[] slotFrame;
    bool[] slotReady;
    ErrorInfo[] slotErr;

    size_t nextFrame;
    size_t completedFrames;
    size_t activeSlots;
    bool cancel;

    this(const(ubyte)[] src_, const(V2FrameDesc)[] frames_,
        size_t activeSlots_, size_t intraThreads_, uint maxWindowLog_,
        bool discardOutput_) @safe
    {
        mtx = newMutex();
        cv = newCondition(mtx);
        src = src_;
        frames = frames_;
        activeSlots = activeSlots_;
        intraThreads = intraThreads_;
        maxWindowLog = maxWindowLog_;
        discardOutput = discardOutput_;

        slotOutBuf = new ubyte[][activeSlots_];
        slotOutLen = new size_t[activeSlots_];
        slotProduced = new ulong[activeSlots_];
        slotFrame = new size_t[activeSlots_];
        slotFrame[] = size_t.max;
        slotReady = new bool[activeSlots_];
        slotErr = new ErrorInfo[activeSlots_];
    }
}

private void decFrameWorker(DecFramePool pool) @safe nothrow
{
    ZphV2Window w;
    ZphV2DecState st;
    while (true)
    {
        size_t fi = size_t.max;
        size_t slot = 0;

        mutexLock(pool.mtx);
        while (true)
        {
            if (pool.cancel || pool.nextFrame >= pool.frames.length)
            {
                mutexUnlock(pool.mtx);
                return;
            }
            if (pool.nextFrame < pool.completedFrames + pool.activeSlots)
            {
                fi = pool.nextFrame++;
                slot = fi % pool.activeSlots;
                pool.slotFrame[slot] = fi;
                pool.slotReady[slot] = false;
                pool.slotErr[slot] = noError;
                pool.slotOutLen[slot] = 0;
                pool.slotProduced[slot] = 0;
                break;
            }
            condWait(pool.cv);
        }
        mutexUnlock(pool.mtx);

        immutable auto fd = pool.frames[fi];
        const(ubyte)[] fSlice = pool.src[fd.off .. fd.off + fd.len];
        ubyte[] outBuf = pool.discardOutput ? null : pool.slotOutBuf[slot];
        size_t outLen = 0;
        ulong prod = 0;
        ErrorInfo err = noError;

        try
        {
            ZphV2Sink fSink = null;
            if (!pool.discardOutput)
            {
                if (outBuf.length == 0)
                {
                    ulong initCap = fd.len * 16uL;
                    if (initCap < (1uL << 20))
                        initCap = 1uL << 20;
                    if (fd.hasContentSize && fd.contentSize < initCap)
                        initCap = fd.contentSize;
                    if (fd.hasContentSize && fd.contentSize <= (64uL << 20)
                        && fd.contentSize <= fd.len * 32uL && fd.contentSize > initCap)
                        initCap = fd.contentSize;
                    if (initCap > (64uL << 20))
                        initCap = 64uL << 20;
                    outBuf = new ubyte[cast(size_t) initCap];
                }

                fSink = (scope const(ubyte)[] part) @safe {
                    if (part.length == 0)
                        return true;
                    immutable size_t need = outLen + part.length;
                    if (need > outBuf.length)
                    {
                        size_t newCap = outBuf.length * 2;
                        if (newCap < need)
                            newCap = need;
                        auto bigger = new ubyte[newCap];
                        if (outLen > 0)
                            bigger[0 .. outLen] = outBuf[0 .. outLen];
                        outBuf = bigger;
                    }
                    outBuf[outLen .. need] = part[];
                    outLen = need;
                    return true;
                };
            }

            if (pool.intraThreads <= 1)
            {
                size_t at = 0;
                err = zphV2DecodeFrame(fSlice, at, w, st, fSink,
                    pool.maxWindowLog, prod);
                if (err.ok && at != fSlice.length)
                    err = corrupt("trailing bytes inside sidx frame");
            }
            else
            {
                err = zphV2DecodeFrameMT(fSlice, fSink,
                    pool.intraThreads, pool.maxWindowLog, prod);
            }
        }
        catch (Exception)
        {
            err = ErrorInfo(ErrorKind.internal, "decoder worker exception");
        }

        mutexLock(pool.mtx);
        pool.slotOutBuf[slot] = outBuf;
        pool.slotOutLen[slot] = outLen;
        pool.slotProduced[slot] = prod;
        pool.slotErr[slot] = err;
        pool.slotReady[slot] = true;
        if (!err.ok)
            pool.cancel = true;
        condNotifyAll(pool.cv);
        mutexUnlock(pool.mtx);
    }
}

/**
 * Multi-threaded ZPH decoder with `maxMemory` governor.
 * Uses `SIDX` for O(1) inter-frame dispatch when present, falls back to linear
 * scan on unindexed streams, and falls back to `zphDecodeToSink` on ZPH v1.
 */
Result!ZphDecodeResult zphDecodeToSinkMT(
    const(ubyte)[] src,
    scope ZphSink sink,
    size_t threads = 1,
    size_t maxMemory = 0,
    uint maxWindowLog = zphV2MaxWindowLog) @safe
{
    if (src.length == 0)
        return failure!ZphDecodeResult(ErrorKind.corruptInput, "empty input");
    if (threads <= 1)
        return zphDecodeToSink(src, sink, maxWindowLog);

    V2FrameDesc[] frames;
    bool usedSidx = false;
    size_t consumedTotal = src.length;

    ZphSidxEntry[] sidxEntries;
    size_t sidxStart = 0;
    if (readV2SidxFooter(src, sidxEntries, sidxStart) && sidxEntries.length > 0)
    {
        bool sidxValid = true;
        size_t off = 0;
        frames.length = sidxEntries.length;
        foreach (i, se; sidxEntries)
        {
            if (se.compSize > sidxStart - off)
            {
                sidxValid = false;
                break;
            }
            immutable size_t csz = cast(size_t) se.compSize;
            ZphV2FrameHeader h;
            auto hErr = parseV2FrameHeader(src[off .. off + csz], 0, h);
            if (!hErr.ok || h.windowLog > maxWindowLog)
            {
                sidxValid = false;
                break;
            }
            frames[i] = V2FrameDesc(off, csz, h.windowLog,
                h.contentSize, h.hasContentSize);
            off += csz;
        }
        if (sidxValid && off == sidxStart)
            usedSidx = true;
        else
            frames = null;
    }

    if (!usedSidx)
    {
        size_t at = 0;
        while (at < src.length)
        {
            if (src.length - at >= 4 && src[at .. at + 4] == zphSkipMagic[])
            {
                if (src.length - at < 8)
                    return failure!ZphDecodeResult(ErrorKind.corruptInput,
                        "truncated zph skippable frame");
                immutable uint paySz = load32LE(src, at + 4);
                if (paySz > src.length - (at + 8))
                    return failure!ZphDecodeResult(ErrorKind.corruptInput,
                        "truncated zph skippable payload");
                at += 8 + paySz;
                continue;
            }
            if (src.length - at >= 5 && src[at .. at + 4] == zphMagic[]
                && src[at + 4] == zphV2Version)
            {
                immutable size_t fStart = at;
                ZphV2InspectResult ir;
                auto iErr = zphV2InspectFrame(src, at, ir);
                if (!iErr.ok)
                    return failure!ZphDecodeResult(iErr.kind, iErr.message);
                if (ir.windowLog > maxWindowLog)
                    return failure!ZphDecodeResult(ErrorKind.unsupported,
                        "zph v2 windowLog exceeds limit");
                frames ~= V2FrameDesc(fStart, at - fStart, ir.windowLog,
                    ir.contentSize, ir.contentSize > 0);
                continue;
            }
            // ZPH v1 or unknown: delegate to standard decoder.
            return zphDecodeToSink(src, sink, maxWindowLog);
        }
        if (frames.length == 0)
            return zphDecodeToSink(src, sink, maxWindowLog);
    }

    // Memory governor
    immutable size_t budget = maxMemory == 0 ? defaultMaxMemory
        : (maxMemory < (64uL << 20) ? (64uL << 20) : maxMemory);

    size_t maxWinMem = 0;
    foreach (f; frames)
    {
        size_t wm = (size_t(1) << f.windowLog) + (4uL << 20);
        if (f.hasContentSize && f.contentSize + (4uL << 20) < wm)
            wm = cast(size_t) f.contentSize + (4uL << 20);
        if (wm > maxWinMem)
            maxWinMem = wm;
    }
    immutable size_t estFrameMem = maxWinMem * 2 + (8uL << 20) > (8uL << 20)
        ? maxWinMem * 2 + (8uL << 20)
        : (8uL << 20);

    size_t activeFrames = 1;
    if (frames.length > 1)
    {
        activeFrames = budget / estFrameMem;
        if (activeFrames < 1)
            activeFrames = 1;
        if (activeFrames > threads)
            activeFrames = threads;
        if (activeFrames > frames.length)
            activeFrames = frames.length;
    }

    ZphDecodeResult res;
    res.consumed = consumedTotal;

    if (activeFrames == 1)
    {
        foreach (f; frames)
        {
            ulong fProd = 0;
            auto e = zphV2DecodeFrameMT(src[f.off .. f.off + f.len], sink,
                threads, maxWindowLog, fProd);
            if (!e.ok)
                return failure!ZphDecodeResult(e.kind, e.message);
            if (fProd > ulong.max - res.produced)
                return failure!ZphDecodeResult(ErrorKind.corruptInput,
                    "zph v2 total decoded size overflow");
            res.produced += fProd;
            ++res.frames;
        }
        return success(res);
    }

    immutable size_t intraThreads = threads / activeFrames >= 1
        ? threads / activeFrames : 1;
    immutable bool discardOut = sink is null;
    auto pool = new DecFramePool(src, frames, activeFrames, intraThreads,
        maxWindowLog, discardOut);
    immutable size_t nWorkers = activeFrames < threads ? activeFrames : threads;
    auto workers = new Thread[nWorkers];
    foreach (i; 0 .. nWorkers)
    {
        workers[i] = spawnThread(() @safe nothrow {
            decFrameWorker(pool);
        });
    }

    ErrorInfo outErr = noError;
    foreach (fi; 0 .. frames.length)
    {
        immutable size_t slot = fi % activeFrames;
        mutexLock(pool.mtx);
        while (!pool.slotReady[slot] || pool.slotFrame[slot] != fi)
            condWait(pool.cv);
        immutable ErrorInfo fErr = pool.slotErr[slot];
        immutable ulong fProd = pool.slotProduced[slot];
        ubyte[] outBuf = pool.slotOutBuf[slot];
        immutable size_t outLen = pool.slotOutLen[slot];
        mutexUnlock(pool.mtx);

        if (!fErr.ok)
        {
            outErr = fErr;
            break;
        }

        if (!discardOut && outLen > 0 && !sink(outBuf[0 .. outLen]))
        {
            outErr = ErrorInfo(ErrorKind.io, "write failed");
            break;
        }

        if (fProd > ulong.max - res.produced)
        {
            outErr = corrupt("zph v2 total decoded size overflow");
            break;
        }
        res.produced += fProd;
        ++res.frames;

        mutexLock(pool.mtx);
        pool.completedFrames = fi + 1;
        condNotifyAll(pool.cv);
        mutexUnlock(pool.mtx);
    }

    if (!outErr.ok)
    {
        mutexLock(pool.mtx);
        pool.cancel = true;
        condNotifyAll(pool.cv);
        mutexUnlock(pool.mtx);
    }
    foreach (t; workers)
        joinThread(t);

    if (!outErr.ok)
        return failure!ZphDecodeResult(outErr.kind, outErr.message);

    return success(res);
}

@safe unittest
{
    import zipd.compressor.zph_dec : zphDecode, zphInspect;
    import zipd.compressor.zph_enc : ZphEncContext, zphEncodeFrame;
    import zipd.compressor.zph_v2_enc : zphV2EncodeMultiFrameWithSidx;
    import zipd.compressor.zph_v2_format : zphV2BlockMax;

    // Build a heterogeneous ~1.35 MiB payload: text, x86-64 BCJ patterns,
    // delta-4 wave, RLE zeros, and incompressible PRNG.
    auto payload = new ubyte[1_350_000];
    foreach (i; 0 .. 350_000)
        payload[i] = cast(ubyte)(((i * 7) % 53) + ' ');
    foreach (i; 350_000 .. 650_000)
    {
        if (i % 5 == 0)
            payload[i] = 0xE8;
        else if (i % 5 == 4)
            payload[i] = 0x00;
        else
            payload[i] = cast(ubyte)((i / 5) & 0xFF);
    }
    foreach (i; 650_000 .. 900_000)
        payload[i] = cast(ubyte)((i / 4) * 3);
    payload[900_000 .. 1_100_000] = 0x5Au;
    uint x = 0xCAFEBABEu;
    foreach (i; 1_100_000 .. payload.length)
    {
        x = x * 1664525u + 1013904223u;
        payload[i] = cast(ubyte)(x >> 24);
    }

    // 1. Strict 1T == 2T == 4T == 8T bit-identity across levels L1, L3, L4, L6, L9
    auto out1 = new ubyte[zphV2EncodeBound(payload.length)];
    auto out2 = new ubyte[zphV2EncodeBound(payload.length)];
    auto out4 = new ubyte[zphV2EncodeBound(payload.length)];
    auto out8 = new ubyte[zphV2EncodeBound(payload.length)];
    auto decBuf = new ubyte[payload.length];

    foreach (lvl; [1u, 3u, 4u, 6u, 9u])
    {
        ZphV2EncOptions opts;
        opts.level = lvl;
        opts.syncInterval = 256 * 1024;
        if (lvl == 9)
            opts.enableInlineModes = true;

        auto r1 = zphV2EncodeFrameMT(payload, out1, opts, 1);
        auto r2 = zphV2EncodeFrameMT(payload, out2, opts, 2);
        auto r4 = zphV2EncodeFrameMT(payload, out4, opts, 4);
        auto r8 = zphV2EncodeFrameMT(payload, out8, opts, 8);
        assert(r1.ok && r2.ok && r4.ok && r8.ok);
        assert(r1.value == r2.value && r1.value == r4.value && r1.value == r8.value);
        assert(out1[0 .. r1.value] == out2[0 .. r2.value]);
        assert(out1[0 .. r1.value] == out4[0 .. r4.value]);
        assert(out1[0 .. r1.value] == out8[0 .. r8.value]);

        // 1T decode
        auto d1 = zphDecode(out1[0 .. r1.value], decBuf);
        assert(d1.ok && d1.value.produced == payload.length);
        assert(decBuf == payload);

        // 4T intra-frame MT decode
        size_t pos = 0;
        auto d4 = zphDecodeToSinkMT(out1[0 .. r1.value], (scope const(ubyte)[] part) {
            decBuf[pos .. pos + part.length] = part[];
            pos += part.length;
            return true;
        }, 4);
        assert(d4.ok && d4.value.produced == payload.length);
        assert(pos == payload.length && decBuf == payload);
    }

    // 2. Multi-frame SIDX MT decode: normal maxMemory vs tight maxMemory (1 MiB)
    {
        ZphV2EncState st;
        ZphV2EncOptions opts;
        opts.level = 4;
        opts.syncInterval = 128 * 1024;
        auto mfBuf = new ubyte[zphV2EncodeBound(payload.length) + 1024];
        auto mfRes = zphV2EncodeMultiFrameWithSidx(st, payload, mfBuf,
            300_000, opts);
        assert(mfRes.ok);
        const(ubyte)[] mf = mfBuf[0 .. mfRes.value];

        foreach (memCap; [cast(size_t) 0, cast(size_t)(1uL << 20)])
        {
            size_t pos = 0;
            decBuf[] = 0;
            auto dr = zphDecodeToSinkMT(mf, (scope const(ubyte)[] part) {
                decBuf[pos .. pos + part.length] = part[];
                pos += part.length;
                return true;
            }, 4, memCap);
            assert(dr.ok && dr.value.frames == 5);
            assert(pos == payload.length && decBuf == payload);
        }

        // 3. Corrupt checksum & truncated frame handling under 4T MT decode
        ZphSidxEntry[] sidxCheck;
        size_t sidxOff = 0;
        assert(readV2SidxFooter(mf, sidxCheck, sidxOff));
        auto badCsum = mf.dup;
        badCsum[sidxOff - 1] ^= 0xFF; // flip last frame's XXH64 checksum before SIDX footer
        auto cErr = zphDecodeToSinkMT(badCsum, (scope const(ubyte)[]) => true, 4);
        assert(!cErr.ok && cErr.error.kind == ErrorKind.checksum);

        auto trunc = mf[0 .. mf.length / 2];
        auto tErr = zphDecodeToSinkMT(trunc, (scope const(ubyte)[]) => true, 4);
        assert(!tErr.ok && tErr.error.kind == ErrorKind.corruptInput);
    }

    // 4. Concatenated SIDX + extra v2 frame fallback + mixed v1/v2/skippable fallback
    {
        ZphEncContext v1ctx;
        auto v1Buf = new ubyte[65_536];
        auto v1Slice = payload[0 .. 20_000];
        auto v1r = zphEncodeFrame(v1ctx, v1Slice, v1Buf, 3, false);
        assert(v1r.ok);

        auto v2Buf = new ubyte[zphV2EncodeBound(20_000)];
        ZphV2EncOptions v2opts;
        v2opts.level = 3;
        auto v2r = zphV2EncodeFrameMT(payload[20_000 .. 40_000], v2Buf, v2opts, 2);
        assert(v2r.ok);

        immutable ubyte[10] skip = [
            zphSkipMagic[0], zphSkipMagic[1], zphSkipMagic[2], zphSkipMagic[3],
            2, 0, 0, 0, 0xAA, 0xBB
        ];
        auto mixed = v1Buf[0 .. v1r.value] ~ skip[] ~ v2Buf[0 .. v2r.value];
        ubyte[] outMix;
        auto mr = zphDecodeToSinkMT(mixed, (scope const(ubyte)[] part) {
            outMix ~= part;
            return true;
        }, 4);
        assert(mr.ok && outMix == payload[0 .. 40_000]);

        auto ir = zphInspect(mixed);
        assert(ir.ok && ir.value.frames == 2);
    }
}

