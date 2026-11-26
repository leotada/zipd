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
    ContainerKind, CompressMode, normalize;
import zipd.compressor.checksum : Crc32;
import zipd.compressor.deflate_enc : storeEncodeBound;
import zipd.compressor.deflate_enc_huffman :
    deflateEncode, deflateEncodeBound;
import zipd.compressor.deflate_dec : deflateDecodeToSink;
import zipd.compressor.gzip : writeGzipHeader, writeGzipTrailer,
    parseGzipHeader, parseGzipTrailer;
import zipd.compressor.scheduler : compressMultiMember, effectiveThreads;
import zipd.compressor.zstd_enc : ZstdEncContext, zstdEncodeFrameWithContext,
    zstdEncodeBound;
import zipd.compressor.zstd_dec : zstdDecodeToSink;
import zipd.compressor.zstd_frame : isZstdMagic;
import zipd.compressor.zph_enc : ZphEncContext, zphEncodeFrame, zphEncodeBound;
import zipd.compressor.zph_dec : zphDecodeToSink;
import zipd.compressor.zph_format : isZphMagic;
import zipd.compressor.unsafe : readInto, writeAll, flush, fileSize,
    renameFile, removeFileNoThrow, standardOutput;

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

private alias Produce = Result!CompressionStats delegate(ref File) @safe;

private Result!CompressionStats compressWith(string inputPath,
    CompressionSettings settings,
    scope Result!CompressionStats delegate(scope Produce) @safe run) @safe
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

    File inFile;
    const e = openInput(inputPath, inFile);
    if (!e.ok)
        return failure!CompressionStats(e.kind, e.message);
    return run((ref File o) => compressStream(inFile, o, settings, inputPath));
}

private Result!CompressionStats compressStream(ref File inFile,
    ref File outFile, CompressionSettings settings, string inputPath) @safe
{
    // With several threads, emit independent concatenated frames or
    // members. FNAME only exists in the single-member gzip path.
    const wantThreads = effectiveThreads(settings.threads);
    if (wantThreads > 1
        && (!settings.storeName || settings.container != ContainerKind.gzip))
        return compressMultiMember(inFile, outFile, settings, "");
    if (settings.container == ContainerKind.zstd)
        return compressZstd(inFile, outFile, settings);
    if (settings.container == ContainerKind.zph)
        return compressZph(inFile, outFile, settings);
    return compressGzip(inFile, outFile, settings, inputPath);
}

private Result!CompressionStats compressZstd(ref File inFile,
    ref File outFile, CompressionSettings settings) @safe
{
    CompressionStats st;
    ZstdEncContext ctx;
    ubyte[] encBuf;
    bool first = true;
    while (true)
    {
        auto seg = readUpTo(inFile, segmentBytes);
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

/// Single-thread ZPH: one frame per segment.
private Result!CompressionStats compressZph(ref File inFile,
    ref File outFile, CompressionSettings settings) @safe
{
    CompressionStats st;
    ZphEncContext ctx;
    ubyte[] encBuf;
    bool first = true;
    while (true)
    {
        auto seg = readUpTo(inFile, segmentBytes);
        if (!seg.ok)
            return failure!CompressionStats(seg.error.kind, seg.error.message);
        const(ubyte)[] data = seg.value;
        if (data.length == 0 && !first)
            break;
        first = false;
        const need = zphEncodeBound(data.length);
        if (encBuf.length < need)
            encBuf = new ubyte[need];
        auto enc = zphEncodeFrame(ctx, data, encBuf, settings.level,
            settings.mode == CompressMode.store);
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

private Result!CompressionStats compressGzip(ref File inFile,
    ref File outFile, CompressionSettings settings, string inputPath) @safe
{
    import std.path : baseName;

    // No FNAME unless requested, for determinism. RFC 1952 stores the
    // name without its directory.
    const name = settings.storeName ? baseName(inputPath) : "";
    if (settings.mode == CompressMode.store)
        return storeGzip(inFile, outFile, name);

    CompressionStats st;
    ubyte[] encBuf;
    bool first = true;
    while (true)
    {
        auto seg = readUpTo(inFile, segmentBytes);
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
private Result!CompressionStats storeGzip(ref File inFile, ref File outFile,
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
        ubyte[] got;
        try
            got = readInto(inFile, inputBuf);
        catch (Exception)
            return failure!CompressionStats(ErrorKind.io, "read failed");
        if (got.length == 0)
            break;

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

/// Decompress `inputPath` (gzip members or ZSTD frames) to `outputPath`,
/// validating every checksum. The output appears only on success.
Result!CompressionStats decompressFile(string inputPath,
                                       string outputPath) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    const(ubyte)[] data = src.value;
    return withOutput(outputPath, (ref File o) =>
        decodeTo(data, (scope const(ubyte)[] part) => safeWrite(o, part)));
}

/// Decompress `inputPath` to standard output. Bytes are written as they
/// are decoded, so a corrupt input may leave partial output behind.
Result!CompressionStats decompressToStdout(string inputPath) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    const(ubyte)[] data = src.value;
    return withStdout((ref File o) =>
        decodeTo(data, (scope const(ubyte)[] part) => safeWrite(o, part)));
}

/// Decode `inputPath` and validate it without writing anything.
Result!CompressionStats testFile(string inputPath) @safe
{
    auto src = readInput(inputPath);
    if (!src.ok)
        return failure!CompressionStats(src.error.kind, src.error.message);
    return decodeTo(src.value, (scope const(ubyte)[]) => true);
}

/// Decode a gzip, ZSTD or ZPH stream held in memory, passing the output to
/// `sink` in order. Output memory is bounded by the codec's window.
Result!CompressionStats decodeTo(const(ubyte)[] src,
    scope ByteSink sink) @safe
{
    if (src.length == 0)
        return failure!CompressionStats(ErrorKind.corruptInput,
            "input is empty");

    CompressionStats st;
    st.inputBytes = src.length;
    if (isZphMagic(src))
    {
        auto zr = zphDecodeToSink(src, sink);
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
