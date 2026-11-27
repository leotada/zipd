/**
 * Public compressor settings and codec/container enums.
 */
module zipd.compressor.settings;

@safe:

/// Compression algorithm selector.
enum CodecId : ubyte
{
    /// DEFLATE (RFC 1951).
    deflate = 1,
    /// Reserved for the optional Phase 5 codec.
    lzma2   = 2,
    /// Zstandard (RFC 8878).
    zstd    = 3,
    /// ZPH, this project's hybrid format (`ZPH_FORMAT.md`).
    zph     = 4,
}

/// Output framing for a compressed stream.
enum ContainerKind : ubyte
{
    /// gzip (RFC 1952). Default.
    gzip       = 1,
    /// Raw DEFLATE bitstream, no framing. Reserved.
    rawDeflate = 2,
    /// zlib (RFC 1950). Reserved.
    zlib       = 3,
    /// Zstandard frames (RFC 8878).
    zstd       = 4,
    /// ZPH frames.
    zph        = 5,
}

/// Compression mode.
enum CompressMode : ubyte
{
    /// Emit BTYPE=00 (uncompressed) DEFLATE blocks. Always available.
    store   = 0,
    /// Real DEFLATE compression at the configured level.
    deflate = 1,
}

/// Most worker threads a compression may use.
enum uint maxThreads = 128;

/// Largest independent block (gzip member or ZSTD frame).
enum size_t maxChunkSize = 1024 * 1024 * 1024;

/// Default memory governor cap for multi-threaded decompression (2 GiB).
enum size_t defaultMaxMemory = 2uL << 30;

/// Library-wide compression settings.
///
/// All fields have sane defaults suitable for the CLI; the CLI overrides
/// only the fields the user passes on the command line.
struct CompressionSettings
{
    CodecId       codec       = CodecId.deflate;
    ContainerKind container   = ContainerKind.gzip;
    CompressMode  mode        = CompressMode.deflate;
    /// gzip-style level, 1..9. Ignored when `mode == store`.
    uint          level       = 6;
    /// 0 means "auto" (logical CPU count).
    uint          threads     = 0;
    /// Independent block size for multicore mode (0 = auto per codec).
    size_t        chunkSize   = 0;
    /// When true, the gzip FNAME field carries the original file name.
    bool          storeName   = false;
    /// Memory budget for multi-threaded decompression (0 = auto, 2 GiB).
    size_t        maxMemory   = 0;
}

/// Resolve effective chunk/frame size for `s` (`0` = auto per codec).
size_t effectiveChunkSize(CompressionSettings s) pure nothrow @nogc @safe
{
    if (s.chunkSize > 0)
        return s.chunkSize;
    if (s.container == ContainerKind.zph || s.codec == CodecId.zph)
    {
        if (s.level <= 2)
            return 4uL << 20;
        if (s.level == 3)
            return 8uL << 20;
        if (s.level <= 6)
            return 16uL << 20;
        if (s.level <= 8)
            return 32uL << 20;
        return 64uL << 20;
    }
    return 1 * 1024 * 1024;
}

/// Statistics returned to the CLI after a successful operation.
struct CompressionStats
{
    ulong  inputBytes;
    ulong  outputBytes;
    ulong  blocks;
    double elapsedSeconds;
}

/// Normalize and validate `s`. Returns the normalized settings or an
/// error if a value is out of range.
import zipd.compressor.errors : Result, ErrorKind, success, failure;

Result!CompressionSettings normalize(CompressionSettings s) pure nothrow @nogc @safe
{
    // The codec and container selectors are linked for ZSTD and ZPH.
    if (s.codec == CodecId.zstd)
        s.container = ContainerKind.zstd;
    else if (s.codec == CodecId.zph)
        s.container = ContainerKind.zph;
    else if (s.container == ContainerKind.zstd)
        s.codec = CodecId.zstd;
    else if (s.container == ContainerKind.zph)
        s.codec = CodecId.zph;
    if (s.level < 1 || s.level > 9)
        return failure!CompressionSettings(ErrorKind.invalidArgs,
            "level must be in 1..9");
    if (s.chunkSize > maxChunkSize)
        return failure!CompressionSettings(ErrorKind.invalidArgs,
            "chunk-size must be at most 1 GiB");
    if (s.threads > maxThreads)
        return failure!CompressionSettings(ErrorKind.invalidArgs,
            "threads must be at most 128");
    // gzip stored-block payloads are <= 65535 bytes, but our chunkSize
    // governs the worker block size, not the deflate sub-block size.
    return success(s);
}

@safe unittest
{
    auto ok = normalize(CompressionSettings.init);
    assert(ok.ok);
    assert(ok.value.chunkSize == 0);
    assert(effectiveChunkSize(ok.value) == 1 * 1024 * 1024);

    CompressionSettings zphS;
    zphS.codec = CodecId.zph;
    zphS.container = ContainerKind.zph;
    zphS.level = 1;
    assert(normalize(zphS).ok);
    assert(effectiveChunkSize(zphS) == 4uL << 20);
    zphS.level = 2;
    assert(effectiveChunkSize(zphS) == 4uL << 20);
    zphS.level = 3;
    assert(effectiveChunkSize(zphS) == 8uL << 20);
    zphS.level = 6;
    assert(normalize(zphS).ok);
    assert(effectiveChunkSize(zphS) == 16uL << 20);
    zphS.level = 7;
    assert(effectiveChunkSize(zphS) == 32uL << 20);
    zphS.level = 9;
    assert(effectiveChunkSize(zphS) == 64uL << 20);
    zphS.chunkSize = 256 * 1024;
    assert(effectiveChunkSize(zphS) == 256 * 1024);

    CompressionSettings bad;
    bad.level = 0;
    assert(!normalize(bad).ok);

    bad = CompressionSettings.init;
    bad.chunkSize = maxChunkSize + 1;
    assert(!normalize(bad).ok);

    bad = CompressionSettings.init;
    bad.threads = maxThreads + 1;
    assert(!normalize(bad).ok);
}
