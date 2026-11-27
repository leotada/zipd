/**
 * High-level file API: compress, decompress and test files.
 *
 * Output files are staged next to their destination and renamed on
 * success. The staging file gets an unpredictable name and is created
 * exclusively, so an existing file or symbolic link is never written
 * through (compare the zstd 1.6.0 fix for output symbolic links).
 *
 * The implementation is `@safe` end-to-end except for the audited
 * `unsafe.d` shim used for `File` I/O and atomic rename.
 */
module zipd.compressor.streaming;

import std.stdio : File;

import zipd.compressor.errors : Result, ErrorKind, ErrorInfo,
    success, failure, noError;
import zipd.compressor.settings : CompressionSettings, CompressionStats,
    ContainerKind, CompressMode, effectiveChunkSize, normalize;
import zipd.compressor.checksum : Crc32;
import zipd.compressor.deflate_enc : storeEncodeBound;
import zipd.compressor.deflate_enc_huffman :
    deflateEncode, deflateEncodeBound;
import zipd.compressor.deflate_dec : deflateDecodeToSink;
import zipd.compressor.gzip : writeGzipHeader, writeGzipTrailer,
    parseGzipHeader, parseGzipTrailer;
import zipd.compressor.scheduler : compressMultiMemberWithReader, effectiveThreads;
import zipd.compressor.tar : TarPacker, TarExtractor;
import zipd.compressor.zstd_enc : ZstdEncContext, zstdEncodeFrameWithContext,
    zstdEncodeBound;
import zipd.compressor.zstd_dec : zstdDecodeToSink;
import zipd.compressor.zstd_frame : isZstdMagic;
import zipd.compressor.zph_dec : zphDecodeToSink;
import zipd.compressor.zph_format : isZphMagic;
import zipd.compressor.zph_v2_enc : ZphV2EncOptions, ZphV2EncState,
    zphV2EncodeBound, zphV2EncodeFrame;
import zipd.compressor.zph_v2_format : ZphSidxEntry, ZphV2BlockType,
    ZphV2Filter, writeV2SidxFooter;
import zipd.compressor.zph_v2_mt : zphDecodeToSinkMT, zphV2EncodeFrameMT;
import zipd.compressor.unsafe : readInto, writeAll, flush, fileSize,
    renameFile, removeFileNoThrow, standardOutput,
    newMutex, newCondition, mutexLock, mutexUnlock, condWait, condNotifyAll,
    spawnThread, joinThread;

@safe:

/// I/O block size. Independent of the compressor's chunkSize.
private enum size_t ioBlockBytes = 64 * 1024;

/// Most input a single-threaded ZSTD frame or gzip member covers. Longer
/// inputs become several, which bounds memory use and keeps positions
/// within the match finders' 32 bits.
private enum size_t segmentBytes = 256 * 1024 * 1024;

// ------------------------------------------------------------------
// Output staging

/// True if something already occupies `path`, including a symbolic link
/// whose target does not exist.
bool outputOccupied(string path) @safe
{
    import std.file : exists, isSymlink;
    if (exists(path))
        return true;
    try
        return isSymlink(path);
    catch (Exception)
        return false;
}

/// Destination of one operation: a staged regular file, or a device or
/// pipe written in place.
private struct Output
{
    File file;
    private string path;
    private string staged;

    ErrorInfo open(string destination) @safe
    {
        import std.file : exists, isDir, isFile;
        import std.format : format;
        import std.random : unpredictableSeed;

        path = destination;
        try
        {
            // Renaming over a device node or pipe would replace it.
            if (exists(destination) && !isFile(destination))
            {
                if (isDir(destination))
                    return ErrorInfo(ErrorKind.io, "output is a directory");
                file = File(destination, "wb");
                return noError;
            }
            foreach (attempt; 0 .. 16)
            {
                const name = format("%s.%08x.tmp", destination,
                    unpredictableSeed);
                if (outputOccupied(name))
                    continue;
                // "x" creates the file or fails; it never opens an
                // existing one nor follows a link.
                file = File(name, "wbx");
                staged = name;
                return noError;
            }
        }
        catch (Exception)
        {
        }
        return ErrorInfo(ErrorKind.io, "cannot open output file");
    }

    /// Close the file and move it to its destination.
    ErrorInfo commit() @safe
    {
        try
            file.close();
        catch (Exception)
        {
            discard();
            return ErrorInfo(ErrorKind.io, "flush failed");
        }
        if (staged.length == 0)
            return noError;
        try
            renameFile(staged, path);
        catch (Exception)
        {
            discard();
            return ErrorInfo(ErrorKind.io, "rename failed");
        }
        staged = null;
        return noError;
    }

    /// Drop a partial result.
    void discard() @safe nothrow
    {
        try
            file.close();
        catch (Exception)
        {
        }
        if (staged.length != 0)
            removeFileNoThrow(staged);
        staged = null;
    }
}

/// Run `produce` on a staged output, then commit or discard it.
private Result!CompressionStats withOutput(string outputPath,
    scope Result!CompressionStats delegate(ref File) @safe produce) @safe
{
    Output o;
    auto e = o.open(outputPath);
    if (!e.ok)
        return failure!CompressionStats(e.kind, e.message);
    scope (failure) o.discard();
    auto r = produce(o.file);
    if (!r.ok)
    {
        o.discard();
        return r;
    }
    e = o.commit();
    if (!e.ok)
        return failure!CompressionStats(e.kind, e.message);
    return r;
}

/// Run `produce` on standard output.
private Result!CompressionStats withStdout(
    scope Result!CompressionStats delegate(ref File) @safe produce) @safe
{
    auto f = standardOutput();
    auto r = produce(f);
    if (!r.ok)
        return r;
    try
        flush(f);
    catch (Exception)
        return failure!CompressionStats(ErrorKind.io, "flush failed");
    return r;
}

private ErrorInfo openInput(string path, out File f) @safe
{
    try
        f = File(path, "rb");
    catch (Exception)
        return ErrorInfo(ErrorKind.io, "cannot open input file");
    return noError;
}

// ------------------------------------------------------------------
// Compression

/// Compress `inputPath` to `outputPath` according to `settings`.
///
/// The output appears at `outputPath` only on success.
Result!CompressionStats compressFile(string inputPath,
                                     string outputPath,
                                     CompressionSettings settings) @safe
{
    return compressWith(inputPath, settings, (produce) =>
        withOutput(outputPath, produce));
}

/// Compress `inputPath` to standard output.
Result!CompressionStats compressToStdout(string inputPath,
    CompressionSettings settings) @safe
{
    return compressWith(inputPath, settings, (produce) => withStdout(produce));
}

/// Compress directory `dirPath` as a USTAR `.tar` stream into `outputPath`.
Result!CompressionStats compressDirectory(string dirPath,
                                          string outputPath,
                                          CompressionSettings settings) @safe
{
    return compressDirectoryWith(dirPath, settings, (produce) =>
        withOutput(outputPath, produce));
}

/// Compress directory `dirPath` as a USTAR `.tar` stream to standard output.
Result!CompressionStats compressDirectoryToStdout(string dirPath,
    CompressionSettings settings) @safe
{
    return compressDirectoryWith(dirPath, settings, (produce) => withStdout(produce));
}

private struct InputSource
{
    Result!(ubyte[]) delegate(size_t limit) @safe readUpToFn;
    Result!size_t delegate(ubyte[] dst) @safe readIntoFn;
}

private alias Produce = Result!CompressionStats delegate(ref File) @safe;

private Result!CompressionStats validateCompressSettings(ref CompressionSettings settings) @safe
{
    auto norm = normalize(settings);
    if (!norm.ok)
        return failure!CompressionStats(norm.error.kind, norm.error.message);
    settings = norm.value;

    if (settings.container != ContainerKind.gzip
        && settings.container != ContainerKind.zstd
        && settings.container != ContainerKind.zph)
        return failure!CompressionStats(ErrorKind.unsupported,
            "only gzip, zstd and zph containers are supported");
    if (settings.mode != CompressMode.store
        && settings.mode != CompressMode.deflate)
        return failure!CompressionStats(ErrorKind.unsupported,
            "unknown compression mode");
    return success(CompressionStats.init);
}

private Result!CompressionStats compressWith(string inputPath,
    CompressionSettings settings,
    scope Result!CompressionStats delegate(scope Produce) @safe run) @safe
{
    auto v = validateCompressSettings(settings);
    if (!v.ok)
        return v;

    File inFile;
    const e = openInput(inputPath, inFile);
    if (!e.ok)
        return failure!CompressionStats(e.kind, e.message);
    InputSource src = InputSource(
        (size_t limit) => readUpTo(inFile, limit),
        (ubyte[] dst) @safe {
            try
                return success(readInto(inFile, dst).length);
            catch (Exception)
                return failure!size_t(ErrorKind.io, "read failed");
        }
    );
    return run((ref File o) => compressStream(src, o, settings, inputPath));
}

private Result!CompressionStats compressDirectoryWith(string dirPath,
    CompressionSettings settings,
    scope Result!CompressionStats delegate(scope Produce) @safe run) @safe
{
    auto v = validateCompressSettings(settings);
    if (!v.ok)
        return v;

    TarPacker packer;
    const pe = TarPacker.open(dirPath, packer);
    if (!pe.ok)
        return failure!CompressionStats(pe.kind, pe.message);
    InputSource src = InputSource(
        (size_t limit) => packer.readUpTo(limit),
        (ubyte[] dst) => packer.readIntoBuf(dst)
    );
    return run((ref File o) => compressStream(src, o, settings, dirPath));
}

private Result!CompressionStats compressStream(InputSource src,
    ref File outFile, CompressionSettings settings, string inputPath) @safe
{
    if (settings.container == ContainerKind.zph)
        return compressZphV2(src, outFile, settings);
    // With several threads, emit independent concatenated frames or
    // members. FNAME only exists in the single-member gzip path.
    const wantThreads = effectiveThreads(settings.threads);
    if (wantThreads > 1
        && (!settings.storeName || settings.container != ContainerKind.gzip))
        return compressMultiMemberWithReader(src.readIntoFn, outFile, settings, "");
    if (settings.container == ContainerKind.zstd)
        return compressZstd(src, outFile, settings);
    return compressGzip(src, outFile, settings, inputPath);
}

private Result!CompressionStats compressZstd(InputSource src,
    ref File outFile, CompressionSettings settings) @safe
{
    CompressionStats st;
    ZstdEncContext ctx;
    ubyte[] encBuf;
    bool first = true;
    while (true)
    {
        auto seg = src.readUpToFn(segmentBytes);
        if (!seg.ok)
            return failure!CompressionStats(seg.error.kind, seg.error.message);
        const(ubyte)[] data = seg.value;
        // Empty input still produces one empty frame.
        if (data.length == 0 && !first)
            break;
        first = false;
        const need = zstdEncodeBound(data.length);
        if (encBuf.length < need)
            encBuf = new ubyte[need];
        auto enc = zstdEncodeFrameWithContext(ctx, data, encBuf,
            settings.level, settings.mode == CompressMode.store);
        if (!enc.ok)
            return failure!CompressionStats(enc.error.kind, enc.error.message);
        if (!safeWrite(outFile, encBuf[0 .. enc.value]))
            return failure!CompressionStats(ErrorKind.io, "write failed");
        st.inputBytes += data.length;
        st.outputBytes += enc.value;
        st.blocks++;
        if (data.length < segmentBytes)
            break;
    }
    return success(st);
}

/// Deterministic single-thread and multi-thread ZPH v2 compression.
/// Single-frame inputs use all `wantThreads` intra-frame; multi-frame inputs
/// emit independent frames with a trailing `SIDX` seek index.
private Result!CompressionStats compressZphV2(InputSource src,
    ref File outFile, CompressionSettings settings) @safe
{
    immutable size_t frameBytes = effectiveChunkSize(settings);
    immutable size_t wantThreads = effectiveThreads(settings.threads);

    ZphV2EncOptions opts;
    opts.level = settings.level;
    if (settings.mode == CompressMode.store)
    {
        opts.forceBlockType = ZphV2BlockType.raw;
        opts.forceFilter = ZphV2Filter.none;
    }

    auto seg0 = src.readUpToFn(frameBytes);
    if (!seg0.ok)
        return failure!CompressionStats(seg0.error.kind, seg0.error.message);

    if (seg0.value.length < frameBytes)
    {
        auto encBuf = new ubyte[zphV2EncodeBound(seg0.value.length)];
        auto enc = zphV2EncodeFrameMT(seg0.value, encBuf, opts, wantThreads);
        if (!enc.ok)
            return failure!CompressionStats(enc.error.kind, enc.error.message);
        if (!safeWrite(outFile, encBuf[0 .. enc.value]))
            return failure!CompressionStats(ErrorKind.io, "write failed");
        CompressionStats st;
        st.inputBytes = seg0.value.length;
        st.outputBytes = enc.value;
        st.blocks = 1;
        return success(st);
    }

    auto seg1 = src.readUpToFn(frameBytes);
    if (!seg1.ok)
        return failure!CompressionStats(seg1.error.kind, seg1.error.message);

    if (seg1.value.length == 0)
    {
        auto encBuf = new ubyte[zphV2EncodeBound(seg0.value.length)];
        auto enc = zphV2EncodeFrameMT(seg0.value, encBuf, opts, wantThreads);
        if (!enc.ok)
            return failure!CompressionStats(enc.error.kind, enc.error.message);
        if (!safeWrite(outFile, encBuf[0 .. enc.value]))
            return failure!CompressionStats(ErrorKind.io, "write failed");
        CompressionStats st;
        st.inputBytes = seg0.value.length;
        st.outputBytes = enc.value;
        st.blocks = 1;
        return success(st);
    }

    return encodeZphV2MultiFrameStream(src, outFile, seg0.value, seg1.value,
        frameBytes, opts, wantThreads);
}

private Result!CompressionStats encodeZphV2MultiFrameStream(
    InputSource src,
    ref File outFile,
    ubyte[] seg0,
    ubyte[] seg1,
    size_t frameBytes,
    ZphV2EncOptions opts,
    size_t wantThreads) @safe
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;

    CompressionStats st;
    ZphSidxEntry[] sidxEntries;

    size_t activeFrames = 1;
    size_t intraThreads = 1;
    if (wantThreads > 1)
    {
        if (opts.level <= 3 && frameBytes <= (16uL << 20))
        {
            activeFrames = wantThreads < 16 ? wantThreads : 16;
            intraThreads = 1;
        }
        else if (frameBytes < (64uL << 20))
        {
            activeFrames = frameBytes >= (32uL << 20) ? 2 : 4;
            if (activeFrames > wantThreads)
                activeFrames = wantThreads;
            intraThreads = wantThreads / activeFrames >= 1
                ? wantThreads / activeFrames : 1;
        }
        else
        {
            intraThreads = wantThreads;
        }
    }

    if (activeFrames <= 1)
    {
        ubyte[] encBuf = new ubyte[zphV2EncodeBound(frameBytes)];
        ubyte[] cur = seg0;
        ubyte[] next = seg1;
        while (true)
        {
            auto enc = zphV2EncodeFrameMT(cur, encBuf, opts, intraThreads);
            if (!enc.ok)
                return failure!CompressionStats(enc.error.kind, enc.error.message);
            if (!safeWrite(outFile, encBuf[0 .. enc.value]))
                return failure!CompressionStats(ErrorKind.io, "write failed");
            st.inputBytes += cur.length;
            st.outputBytes += enc.value;
            st.blocks++;
            sidxEntries ~= ZphSidxEntry(enc.value, cur.length);

            if (next.length == 0)
                break;
            cur = next;
            if (cur.length < frameBytes)
            {
                next = null;
            }
            else
            {
                auto more = src.readUpToFn(frameBytes);
                if (!more.ok)
                    return failure!CompressionStats(more.error.kind, more.error.message);
                next = more.value;
            }
        }
    }
    else
    {
        enum ubyte sEmpty = 0, sSub = 1, sWork = 2, sDone = 3;
        struct FrameSlot
        {
            ubyte state;
            size_t index;
            ubyte[] inputBuf;
            ubyte[] input;
            ubyte[] output;
            size_t outputLen;
            ErrorInfo err;
        }

        static final class ZphFramePool
        {
            Mutex mtx;
            Condition jobCv;
            Condition resCv;
            FrameSlot[] slots;
            ZphV2EncOptions opts;
            size_t intraThreads;
            bool shutdown;

            this(size_t nSlots, ZphV2EncOptions o, size_t intra) @safe
            {
                mtx = newMutex();
                jobCv = newCondition(mtx);
                resCv = newCondition(mtx);
                slots = new FrameSlot[nSlots];
                opts = o;
                intraThreads = intra;
            }
        }

        immutable size_t nSlots = activeFrames <= 4 ? activeFrames * 2 : activeFrames + 2;
        auto pool = new ZphFramePool(nSlots, opts, intraThreads);

        auto workers = new Thread[activeFrames];
        foreach (wi; 0 .. activeFrames)
        {
            workers[wi] = spawnThread(() @safe nothrow {
                ZphV2EncState workerSt;
                while (true)
                {
                    size_t slot = size_t.max;
                    size_t bestIdx = size_t.max;
                    mutexLock(pool.mtx);
                    while (true)
                    {
                        if (pool.shutdown)
                        {
                            mutexUnlock(pool.mtx);
                            return;
                        }
                        foreach (i, ref sl; pool.slots)
                        {
                            if (sl.state == sSub && sl.index < bestIdx)
                            {
                                bestIdx = sl.index;
                                slot = i;
                            }
                        }
                        if (slot != size_t.max)
                        {
                            pool.slots[slot].state = sWork;
                            break;
                        }
                        condWait(pool.jobCv);
                    }
                    mutexUnlock(pool.mtx);

                    ubyte[] inSlice = pool.slots[slot].input;
                    ubyte[] outBuf = pool.slots[slot].output;
                    ErrorInfo err = noError;
                    size_t produced = 0;
                    try
                    {
                        immutable size_t need = zphV2EncodeBound(inSlice.length);
                        if (outBuf.length < need)
                            outBuf = new ubyte[need];
                        auto er = pool.intraThreads <= 1
                            ? zphV2EncodeFrame(workerSt, inSlice, outBuf, pool.opts)
                            : zphV2EncodeFrameMT(inSlice, outBuf,
                                pool.opts, pool.intraThreads);
                        if (!er.ok)
                            err = er.error;
                        else
                            produced = er.value;
                    }
                    catch (Exception)
                    {
                        err = ErrorInfo(ErrorKind.internal, "zph v2 worker exception");
                    }

                    mutexLock(pool.mtx);
                    pool.slots[slot].output = outBuf;
                    pool.slots[slot].outputLen = produced;
                    pool.slots[slot].err = err;
                    pool.slots[slot].state = sDone;
                    condNotifyAll(pool.resCv);
                    mutexUnlock(pool.mtx);
                }
            });
        }

        size_t reservedIdx = 0;
        size_t writeIdx = 0;
        bool eof = false;
        ubyte[][2] pre = [seg0, seg1];
        size_t preIdx = 0;
        ErrorInfo writeErr = noError;

        while (true)
        {
            // Drain ready frames in order.
            while (true)
            {
                mutexLock(pool.mtx);
                size_t doneSlot = size_t.max;
                foreach (i, ref sl; pool.slots)
                {
                    if (sl.state == sDone && sl.index == writeIdx)
                    {
                        doneSlot = i;
                        break;
                    }
                }
                if (doneSlot == size_t.max)
                {
                    mutexUnlock(pool.mtx);
                    break;
                }
                immutable ErrorInfo fErr = pool.slots[doneSlot].err;
                ubyte[] toWrite = pool.slots[doneSlot].output[0 .. pool.slots[doneSlot].outputLen];
                immutable size_t inLen = pool.slots[doneSlot].input.length;
                mutexUnlock(pool.mtx);

                if (!fErr.ok)
                {
                    writeErr = fErr;
                    break;
                }
                if (!safeWrite(outFile, toWrite))
                {
                    writeErr = ErrorInfo(ErrorKind.io, "write failed");
                    break;
                }
                st.inputBytes += inLen;
                st.outputBytes += toWrite.length;
                st.blocks++;
                sidxEntries ~= ZphSidxEntry(toWrite.length, inLen);

                mutexLock(pool.mtx);
                pool.slots[doneSlot].input = null;
                pool.slots[doneSlot].state = sEmpty;
                ++writeIdx;
                condNotifyAll(pool.jobCv);
                mutexUnlock(pool.mtx);
            }
            if (!writeErr.ok)
                break;

            if (!eof)
            {
                mutexLock(pool.mtx);
                size_t emptySlot = size_t.max;
                foreach (i, ref sl; pool.slots)
                {
                    if (sl.state == sEmpty)
                    {
                        emptySlot = i;
                        break;
                    }
                }
                mutexUnlock(pool.mtx);
                if (emptySlot != size_t.max)
                {
                    ubyte[] chunk;
                    if (preIdx < 2)
                    {
                        chunk = pre[preIdx++];
                        if (chunk.length < frameBytes)
                            eof = true;
                    }
                    else
                    {
                        if (pool.slots[emptySlot].inputBuf.length < frameBytes)
                            pool.slots[emptySlot].inputBuf = new ubyte[frameBytes];
                        size_t gotPos = 0;
                        while (gotPos < frameBytes)
                        {
                            auto rd = src.readIntoFn(pool.slots[emptySlot].inputBuf[gotPos .. frameBytes]);
                            if (!rd.ok)
                            {
                                writeErr = rd.error;
                                break;
                            }
                            if (rd.value == 0)
                                break;
                            gotPos += rd.value;
                        }
                        if (!writeErr.ok)
                            break;
                        if (gotPos == 0)
                        {
                            eof = true;
                            continue;
                        }
                        chunk = pool.slots[emptySlot].inputBuf[0 .. gotPos];
                        if (gotPos < frameBytes)
                            eof = true;
                    }

                    pool.slots[emptySlot].input = chunk;
                    pool.slots[emptySlot].index = reservedIdx++;
                    pool.slots[emptySlot].err = noError;
                    mutexLock(pool.mtx);
                    pool.slots[emptySlot].state = sSub;
                    condNotifyAll(pool.jobCv);
                    mutexUnlock(pool.mtx);
                    continue;
                }
            }

            mutexLock(pool.mtx);
            if (eof && writeIdx == reservedIdx)
            {
                mutexUnlock(pool.mtx);
                break;
            }
            bool anyProgress = false;
            foreach (ref sl; pool.slots)
            {
                if ((sl.state == sDone && sl.index == writeIdx)
                    || (!eof && sl.state == sEmpty))
                {
                    anyProgress = true;
                    break;
                }
            }
            if (!anyProgress)
                condWait(pool.resCv);
            mutexUnlock(pool.mtx);
        }

        mutexLock(pool.mtx);
        pool.shutdown = true;
        condNotifyAll(pool.jobCv);
        mutexUnlock(pool.mtx);
        foreach (t; workers)
            joinThread(t);

        if (!writeErr.ok)
            return failure!CompressionStats(writeErr.kind, writeErr.message);
    }

    if (sidxEntries.length > 1)
    {
        auto sidxBuf = new ubyte[8 + 4 + 4 + sidxEntries.length * 16];
        auto sr = writeV2SidxFooter(sidxEntries, sidxBuf);
        if (!sr.ok)
            return failure!CompressionStats(sr.error.kind, sr.error.message);
        if (!safeWrite(outFile, sidxBuf[0 .. sr.value]))
            return failure!CompressionStats(ErrorKind.io, "write failed");
        st.outputBytes += sr.value;
    }

    return success(st);
}

private Result!CompressionStats compressGzip(InputSource src,
    ref File outFile, CompressionSettings settings, string inputPath) @safe
{
    import std.path : baseName;

    // No FNAME unless requested, for determinism. RFC 1952 stores the
    // name without its directory.
    const name = settings.storeName ? baseName(inputPath) : "";
    if (settings.mode == CompressMode.store)
        return storeGzip(src, outFile, name);

    CompressionStats st;
    ubyte[] encBuf;
    bool first = true;
    while (true)
    {
        auto seg = src.readUpToFn(segmentBytes);
        if (!seg.ok)
            return failure!CompressionStats(seg.error.kind, seg.error.message);
        const(ubyte)[] data = seg.value;
        // Empty input still produces one empty member.
        if (data.length == 0 && !first)
            break;

        auto e = putGzipHeader(outFile, first ? name : "", st);
        if (!e.ok)
            return failure!CompressionStats(e.kind, e.message);
        first = false;

        const need = deflateEncodeBound(data.length);
        if (encBuf.length < need)
            encBuf = new ubyte[need];
        auto enc = deflateEncode(data, encBuf, settings.level);
        if (!enc.ok)
            return failure!CompressionStats(enc.error.kind, enc.error.message);
        if (!safeWrite(outFile, encBuf[0 .. enc.value]))
            return failure!CompressionStats(ErrorKind.io, "write failed");
        st.inputBytes += data.length;
        st.outputBytes += enc.value;
        st.blocks++;

        Crc32 crc;
        crc.put(data);
        e = putGzipTrailer(outFile, crc.finish(), data.length, st);
        if (!e.ok)
            return failure!CompressionStats(e.kind, e.message);
        if (data.length < segmentBytes)
            break;
    }
    return success(st);
}

/// Write one gzip member made of stored blocks.
private Result!CompressionStats storeGzip(InputSource src, ref File outFile,
    string name) @safe
{
    CompressionStats st;
    auto e = putGzipHeader(outFile, name, st);
    if (!e.ok)
        return failure!CompressionStats(e.kind, e.message);

    Crc32 crc;
    auto inputBuf = new ubyte[ioBlockBytes];
    auto encBuf = new ubyte[storeEncodeBound(ioBlockBytes) + 16];
    while (true)
    {
        auto rd = src.readIntoFn(inputBuf);
        if (!rd.ok)
            return failure!CompressionStats(rd.error.kind, rd.error.message);
        if (rd.value == 0)
            break;
        const(ubyte)[] got = inputBuf[0 .. rd.value];

        crc.put(got);
        st.inputBytes += got.length;

        // One run of stored blocks per I/O block, all non-final; an
        // empty BFINAL=1 block follows the loop.
        auto enc = storeEncodeNonFinal(got, encBuf);
        if (!enc.ok)
            return failure!CompressionStats(enc.error.kind, enc.error.message);
        if (!safeWrite(outFile, encBuf[0 .. enc.value]))
            return failure!CompressionStats(ErrorKind.io, "write failed");
        st.outputBytes += enc.value;
        st.blocks++;
    }

    immutable ubyte[5] finalBlock = [0x01, 0x00, 0x00, 0xFF, 0xFF];
    if (!safeWrite(outFile, finalBlock[]))
        return failure!CompressionStats(ErrorKind.io, "write failed");
    st.outputBytes += finalBlock.length;
    st.blocks++;

    e = putGzipTrailer(outFile, crc.finish(), st.inputBytes, st);
    if (!e.ok)
        return failure!CompressionStats(e.kind, e.message);
    return success(st);
}

private ErrorInfo putGzipHeader(ref File f, string name,
    ref CompressionStats st) @safe
{
    auto buf = new ubyte[16 + name.length];
    auto n = writeGzipHeader(buf, name);
    if (!n.ok)
        return ErrorInfo(n.error.kind, n.error.message);
    if (!safeWrite(f, buf[0 .. n.value]))
        return ErrorInfo(ErrorKind.io, "write failed");
    st.outputBytes += n.value;
    return noError;
}

private ErrorInfo putGzipTrailer(ref File f, uint crc, ulong size,
    ref CompressionStats st) @safe
{
    ubyte[8] buf;
    auto r = writeGzipTrailer(buf[], crc, cast(uint)(size & 0xFFFFFFFFu));
    if (!r.ok)
        return ErrorInfo(r.error.kind, r.error.message);
    if (!safeWrite(f, buf[]))
        return ErrorInfo(ErrorKind.io, "write failed");
    st.outputBytes += buf.length;
    return noError;
}

// ------------------------------------------------------------------
// Decompression

private alias ByteSink = bool delegate(scope const(ubyte)[]) @safe;

/// Decompress `inputPath` (gzip members, ZSTD frames, or ZPH frames) and
/// extract the contained USTAR tar stream into `destDir`.
Result!CompressionStats decompressToDirectory(string inputPath,
                                              string destDir,
                                              uint threads = 0,
                                              size_t maxMemory = 0) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    TarExtractor ex;
    const ee = TarExtractor.open(destDir, ex);
    if (!ee.ok)
        return failure!CompressionStats(ee.kind, ee.message);
    auto dec = decodeTo(src.value, (scope const(ubyte)[] part) => ex.push(part),
        threads, maxMemory);
    if (!dec.ok)
    {
        if (!ex.error().ok)
            return failure!CompressionStats(ex.error().kind, ex.error().message);
        return dec;
    }
    const fin = ex.finish();
    if (!fin.ok)
        return failure!CompressionStats(fin.kind, fin.message);
    return dec;
}

/// Decompress `inputPath` (gzip members, ZSTD frames, or ZPH frames) to
/// `outputPath`, validating every checksum. The output appears only on success.
Result!CompressionStats decompressFile(string inputPath,
                                       string outputPath,
                                       uint threads = 0,
                                       size_t maxMemory = 0) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    const(ubyte)[] data = src.value;
    return withOutput(outputPath, (ref File o) =>
        decodeTo(data, (scope const(ubyte)[] part) => safeWrite(o, part),
            threads, maxMemory));
}

/// Decompress `inputPath` to standard output. Bytes are written as they
/// are decoded, so a corrupt input may leave partial output behind.
Result!CompressionStats decompressToStdout(string inputPath,
                                           uint threads = 0,
                                           size_t maxMemory = 0) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    const(ubyte)[] data = src.value;
    return withStdout((ref File o) =>
        decodeTo(data, (scope const(ubyte)[] part) => safeWrite(o, part),
            threads, maxMemory));
}

/// Decode `inputPath` and validate it without writing anything.
Result!CompressionStats testFile(string inputPath,
                                 uint threads = 0,
                                 size_t maxMemory = 0) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    if (isZphMagic(src.value))
        return decodeTo(src.value, null, threads, maxMemory);
    return decodeTo(src.value, (scope const(ubyte)[]) => true,
        threads, maxMemory);
}

/// Decode a gzip, ZSTD or ZPH stream held in memory, passing the output to
/// `sink` in order. Output memory is bounded by the codec's window.
Result!CompressionStats decodeTo(const(ubyte)[] src,
    scope ByteSink sink, uint threads = 0, size_t maxMemory = 0) @safe
{
    if (src.length == 0)
        return failure!CompressionStats(ErrorKind.corruptInput,
            "input is empty");

    CompressionStats st;
    st.inputBytes = src.length;
    if (isZphMagic(src))
    {
        immutable size_t nThreads = effectiveThreads(threads);
        auto zr = nThreads > 1
            ? zphDecodeToSinkMT(src, sink, nThreads, maxMemory)
            : zphDecodeToSink(src, sink);
        if (!zr.ok)
            return failure!CompressionStats(zr.error.kind, zr.error.message);
        st.outputBytes = zr.value.produced;
        st.blocks = zr.value.frames;
        return success(st);
    }
    if (isZstdMagic(src))
    {
        auto zr = zstdDecodeToSink(src, sink);
        if (!zr.ok)
            return failure!CompressionStats(zr.error.kind, zr.error.message);
        st.outputBytes = zr.value.produced;
        st.blocks = zr.value.frames;
        return success(st);
    }

    while (src.length > 0)
    {
        auto hdr = parseGzipHeader(src);
        if (!hdr.ok)
            return failure!CompressionStats(hdr.error.kind, hdr.error.message);
        src = src[hdr.value.headerSize .. $];

        Crc32 crc;
        auto d = deflateDecodeToSink(src, (scope const(ubyte)[] part) {
            crc.put(part);
            return sink(part);
        });
        if (!d.ok)
            return failure!CompressionStats(d.error.kind, d.error.message);
        src = src[d.value.consumed .. $];

        if (src.length < 8)
            return failure!CompressionStats(ErrorKind.corruptInput,
                "gzip trailer missing");
        auto tr = parseGzipTrailer(src[0 .. 8]);
        if (!tr.ok)
            return failure!CompressionStats(tr.error.kind, tr.error.message);
        src = src[8 .. $];

        if (crc.finish() != tr.value.crc32Value)
            return failure!CompressionStats(ErrorKind.checksum,
                "CRC32 mismatch");
        if ((cast(uint)(d.value.produced & 0xFFFFFFFFu)) != tr.value.isizeMod32)
            return failure!CompressionStats(ErrorKind.checksum,
                "ISIZE mismatch");

        st.outputBytes += d.value.produced;
        st.blocks++;
    }
    return success(st);
}

// ------------------------------------------------------------------
// Internal helpers

/// Encode `input` as a sequence of stored DEFLATE blocks, all marked
/// non-final. Returns the number of bytes written. Mirrors
/// `storeEncode` but with BFINAL=0 for every block.
private Result!size_t storeEncodeNonFinal(scope const(ubyte)[] input,
                                          scope ubyte[] output) pure nothrow @nogc @safe
{
    import zipd.compressor.deflate_enc : maxStoredBlockBytes;

    if (input.length == 0)
        return success(cast(size_t) 0);
    const need = input.length
        + ((input.length + maxStoredBlockBytes - 1) / maxStoredBlockBytes) * 5;
    if (output.length < need)
        return failure!size_t(ErrorKind.internal,
            "store encode buffer too small");

    size_t inPos = 0;
    size_t outPos = 0;
    while (inPos < input.length)
    {
        const remaining = input.length - inPos;
        const chunk = remaining > maxStoredBlockBytes
            ? maxStoredBlockBytes : remaining;
        output[outPos++] = 0x00; // BFINAL=0, BTYPE=00
        const ushort len = cast(ushort) chunk;
        const ushort nlen = cast(ushort)(~cast(uint) len & 0xFFFF);
        output[outPos++] = cast(ubyte)(len & 0xFF);
        output[outPos++] = cast(ubyte)((len >> 8) & 0xFF);
        output[outPos++] = cast(ubyte)(nlen & 0xFF);
        output[outPos++] = cast(ubyte)((nlen >> 8) & 0xFF);
        output[outPos .. outPos + chunk] = input[inPos .. inPos + chunk];
        inPos += chunk;
        outPos += chunk;
    }
    return success(outPos);
}

private bool safeWrite(ref File f, scope const(ubyte)[] data) @safe
{
    try
        writeAll(f, data);
    catch (Exception)
        return false;
    return true;
}

private Result!(ubyte[]) readInput(string path) @safe
{
    File f;
    const e = openInput(path, f);
    if (!e.ok)
        return failure!(ubyte[])(e.kind, e.message);
    return readUpTo(f, size_t.max);
}

/// Read until end of file or `limit` bytes.
private Result!(ubyte[]) readUpTo(ref File f, size_t limit) @safe
{
    // One spare byte lets the read that fills the file also see its end.
    ulong want = fileSize(f);
    want = want == 0 ? ioBlockBytes : want + 1;
    if (want > limit)
        want = limit;
    auto buf = new ubyte[cast(size_t) want];
    size_t pos = 0;
    while (pos < limit)
    {
        if (pos == buf.length)
            buf.length = buf.length > limit / 2 ? limit : buf.length * 2;
        ubyte[] got;
        try
            got = readInto(f, buf[pos .. $]);
        catch (Exception)
            return failure!(ubyte[])(ErrorKind.io, "read failed");
        if (got.length == 0)
            break;
        pos += got.length;
    }
    return success(buf[0 .. pos]);
}

@safe unittest
{
    import std.file : tempDir, write, read, remove, exists;
    import std.path : buildPath;

    const dir = tempDir();
    const inPath = buildPath(dir, "zipd-roundtrip.in");
    const gzPath = buildPath(dir, "zipd-roundtrip.in.gz");
    const outPath = buildPath(dir, "zipd-roundtrip.out");

    immutable ubyte[] payload = cast(immutable(ubyte)[]) "hello, gzip world!";
    write(inPath, payload);

    CompressionSettings s;
    s.mode = CompressMode.store;
    auto c = compressFile(inPath, gzPath, s);
    assert(c.ok);
    assert(c.value.inputBytes == payload.length);

    auto d = decompressFile(gzPath, outPath);
    assert(d.ok);
    auto round = cast(const(ubyte)[]) read(outPath);
    assert(round == payload);

    remove(inPath);
    remove(gzPath);
    remove(outPath);
}

@safe unittest
{
    // Empty input round trip.
    import std.file : tempDir, write, read, remove;
    import std.path : buildPath;

    const dir = tempDir();
    const inPath = buildPath(dir, "zipd-empty.in");
    const gzPath = buildPath(dir, "zipd-empty.in.gz");
    const outPath = buildPath(dir, "zipd-empty.out");

    write(inPath, cast(immutable(ubyte)[]) "");
    auto c = compressFile(inPath, gzPath, CompressionSettings.init);
    assert(c.ok);
    auto d = decompressFile(gzPath, outPath);
    assert(d.ok);
    assert((cast(const(ubyte)[]) read(outPath)).length == 0);

    remove(inPath);
    remove(gzPath);
    remove(outPath);
}

version (unittest)
{
    private string scratchDir(string name) @safe
    {
        import std.file : tempDir, mkdirRecurse;
        import std.path : buildPath;
        import std.format : format;
        import std.random : unpredictableSeed;
        const d = buildPath(tempDir(), format("zipd-%s-%08x", name,
            unpredictableSeed));
        mkdirRecurse(d);
        return d;
    }

    import zipd.compressor.unsafe : entryCount, removeTree;
}

@safe unittest
{
    // A failed operation leaves neither output nor staging file behind,
    // and does not touch an existing output.
    import std.file : write, read;
    import std.path : buildPath;

    const dir = scratchDir("fail");
    scope (exit) removeTree(dir);
    foreach (codec; [ContainerKind.gzip, ContainerKind.zstd, ContainerKind.zph])
    {
        const inPath = buildPath(dir, "in");
        const packed = buildPath(dir, "packed");
        const outPath = buildPath(dir, "out");
        write(inPath, "some text that is long enough to compress, compress");
        CompressionSettings s;
        s.container = codec;
        s.threads = 1;
        assert(compressFile(inPath, packed, s).ok);
        auto bytes = (cast(const(ubyte)[]) read(packed)).dup;
        bytes[$ - 1] ^= 0xFF;
        write(packed, bytes);
        write(outPath, "untouched");
        assert(decompressFile(packed, outPath).error.kind == ErrorKind.checksum);
        assert(testFile(packed).error.kind == ErrorKind.checksum);
        assert(read(outPath) == cast(const(void)[]) "untouched");
        assert(entryCount(dir) == 3);
    }
    assert(compressFile(buildPath(dir, "missing"), buildPath(dir, "x"),
        CompressionSettings.init).error.kind == ErrorKind.io);
    assert(entryCount(dir) == 3);
    write(buildPath(dir, "empty"), "");
    assert(testFile(buildPath(dir, "empty")).error.kind
        == ErrorKind.corruptInput);
}

version (Posix) @safe unittest
{
    // Links are replaced, never written through.
    import std.file : write, read, symlink, isSymlink;
    import std.path : buildPath;

    const dir = scratchDir("link");
    scope (exit) removeTree(dir);
    const victim = buildPath(dir, "victim");
    const inPath = buildPath(dir, "in");
    const outPath = buildPath(dir, "out.zst");
    write(victim, "important");
    write(inPath, "payload");
    symlink(victim, outPath);
    symlink(victim, outPath ~ ".tmp");
    CompressionSettings s;
    s.container = ContainerKind.zstd;
    assert(compressFile(inPath, outPath, s).ok);
    assert(read(victim) == cast(const(void)[]) "important");
    assert(!isSymlink(outPath) && testFile(outPath).ok);

    const dangling = buildPath(dir, "dangling");
    symlink(buildPath(dir, "nowhere"), dangling);
    assert(outputOccupied(dangling) && !outputOccupied(buildPath(dir, "no")));
}

@safe unittest
{
    // ZPH v2 multi-frame + SIDX file round-trip and strict 1T == 2T == 4T bit-identity.
    import std.file : read, write;
    import std.path : buildPath;
    import zipd.compressor.settings : CodecId;
    import zipd.compressor.zph_dec : zphInspect;

    const dir = scratchDir("zphv2-mt");
    scope (exit) removeTree(dir);
    const inPath = buildPath(dir, "in.bin");
    const out1 = buildPath(dir, "out1.zph");
    const out2 = buildPath(dir, "out2.zph");
    const out4 = buildPath(dir, "out4.zph");
    const decPath = buildPath(dir, "dec.bin");

    auto payload = new ubyte[700_000];
    foreach (i, ref b; payload)
        b = cast(ubyte)((i % 37) ^ ((i >> 7) & 0xFF));
    write(inPath, payload);

    CompressionSettings s;
    s.codec = CodecId.zph;
    s.container = ContainerKind.zph;
    s.level = 4;
    s.chunkSize = 256 * 1024; // 3 frames + SIDX

    s.threads = 1;
    assert(compressFile(inPath, out1, s).ok);
    s.threads = 2;
    assert(compressFile(inPath, out2, s).ok);
    s.threads = 4;
    assert(compressFile(inPath, out4, s).ok);

    auto b1 = cast(const(ubyte)[]) read(out1);
    auto b2 = cast(const(ubyte)[]) read(out2);
    auto b4 = cast(const(ubyte)[]) read(out4);
    assert(b1 == b2 && b1 == b4, "ZPH v2 multi-frame MT output must be bit-identical");

    auto zi = zphInspect(b1);
    assert(zi.ok && zi.value.frames == 3 && zi.value.contentSize == payload.length);

    assert(testFile(out1, 4).ok);
    assert(decompressFile(out1, decPath, 4, 1uL << 20).ok);
    assert(cast(const(ubyte)[]) read(decPath) == payload);
}

@safe unittest
{
    import std.file : mkdirRecurse, write, read;
    import std.path : buildPath;
    import zipd.compressor.settings : CodecId;

    const dir = scratchDir("dir-roundtrip");
    scope (exit) removeTree(dir);

    const srcDir = buildPath(dir, "project");
    mkdirRecurse(buildPath(srcDir, "Assets"));
    immutable ubyte[] binPayload = [10, 20, 30, 40, 50];
    write(buildPath(srcDir, "README.txt"), "hello unity folder");
    write(buildPath(srcDir, "Assets", "data.bin"), binPayload);

    foreach (c; [ContainerKind.gzip, ContainerKind.zstd, ContainerKind.zph])
    {
        CompressionSettings s;
        s.container = c;
        s.codec = c == ContainerKind.zph ? CodecId.zph
            : (c == ContainerKind.zstd ? CodecId.zstd : CodecId.deflate);
        s.level = 3;
        const arch = buildPath(dir, c == ContainerKind.zph ? "p.tar.zph"
            : (c == ContainerKind.zstd ? "p.tar.zst" : "p.tar.gz"));
        const dst = buildPath(dir, c == ContainerKind.zph ? "out-zph"
            : (c == ContainerKind.zstd ? "out-zst" : "out-gz"));

        assert(compressDirectory(srcDir, arch, s).ok);
        assert(decompressToDirectory(arch, dst).ok);
        assert(cast(const(char)[]) read(buildPath(dst, "project", "README.txt")) == "hello unity folder");
        assert(cast(const(ubyte)[]) read(buildPath(dst, "project", "Assets", "data.bin")) == binPayload);
    }
}
