/**
 * ZSTD frame decoder (RFC 8878, format document 0.4.5).
 *
 * Two entry points share the same block decoder:
 *
 *  - `zstdDecode` writes into a caller-provided buffer. If the buffer is
 *    too small the call fails with `ErrorKind.internal` so the caller can
 *    retry with a larger one, mirroring `deflateDecode`.
 *  - `zstdDecodeToSink` hands the output to a delegate and keeps only the
 *    frame window in memory, so the output size is unbounded.
 */
module zipd.compressor.zstd_dec;

import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, noError,
    success, failure;
import zipd.compressor.xxhash : Xxh64;
import zipd.compressor.zstd_bitstream : ZstdBackBitReader;
import zipd.compressor.zstd_fse;
import zipd.compressor.zstd_frame;
import zipd.compressor.zstd_huffman;
import zipd.compressor.zstd_sequences : resolveOffset, initialRep;
import zipd.compressor.zstd_tables;

@safe:

/// Outcome of `zstdDecode`.
struct ZstdDecodeResult
{
    /// Input bytes consumed (the whole input on success).
    size_t consumed;
    /// Output bytes produced.
    ulong produced;
    /// Number of data frames decoded (skippable frames excluded).
    ulong  frames;
}

/// Receives decoded bytes; returns false to abort with an I/O error.
alias ZstdSink = bool delegate(scope const(ubyte)[]) @safe;

private ErrorInfo corrupt(string m) pure nothrow @nogc
{
    return ErrorInfo(ErrorKind.corruptInput, m);
}

private enum ErrorInfo errSmall = ErrorInfo(ErrorKind.internal,
    "zstd output buffer too small");

private FseDecodeTable predefinedTable(scope const(short)[] norm, uint acc)
    pure nothrow
{
    FseDecodeTable t;
    const e = buildFseDecodeTable(t, norm, cast(uint) norm.length, acc);
    assert(e.ok);
    return t;
}

private static immutable FseDecodeTable predefinedLl =
    predefinedTable(llDefaultNorm[], predefinedLlAccuracyLog);
private static immutable FseDecodeTable predefinedOf =
    predefinedTable(ofDefaultNorm[], predefinedOfAccuracyLog);
private static immutable FseDecodeTable predefinedMl =
    predefinedTable(mlDefaultNorm[], predefinedMlAccuracyLog);

/// Per-frame decoder state (reset at every frame boundary).
private struct FrameState
{
    uint[3] rep = initialRep;
    HuffmanTable huff;
    bool hasHuff;
    FseDecodeTable ll, of, ml;
    bool hasLl, hasOf, hasMl;
    /// Decoded literals; raw literals stay in the block instead.
    ubyte[] lit;
    size_t litLen;
    bool litRaw;
    size_t litRawPos;

    void reset() pure nothrow @nogc
    {
        rep = initialRep;
        hasHuff = hasLl = hasOf = hasMl = false;
        litLen = 0;
        litRaw = false;
    }
}

/// Output target over a caller-provided buffer.
private struct SliceOut
{
    ubyte[] buf;
    size_t pos;
    /// Start of the current frame's history inside `buf`.
    size_t base;

    bool beginFrame(in ZstdFrameHeader) pure nothrow @nogc scope
    {
        base = pos;
        return true;
    }

    bool prepare(size_t) pure nothrow @nogc scope
    {
        return true;
    }
}

/// Output target that keeps the window and flushes the rest to a sink.
///
/// `buf[0 .. pos]` only ever holds bytes of the current frame: frames
/// start at position 0, and sliding keeps exactly the last window. An
/// offset that passes the history checks therefore never reaches stale
/// data (compare the zstd 1.6.0 fix for output buffer wrap-around).
private struct WindowOut
{
    private enum size_t minSlack = 1024 * 1024;

    ubyte[] buf;
    size_t pos;
    enum size_t base = 0;
    private size_t flushed;
    private size_t window;
    private size_t cap;
    private ZstdSink sink;

    bool flush() scope
    {
        const ok = pos == flushed || sink(buf[flushed .. pos]);
        flushed = pos;
        return ok;
    }

    bool beginFrame(in ZstdFrameHeader h) scope
    {
        if (!flush())
            return false;
        pos = flushed = 0;
        window = cast(size_t) h.windowSize;
        const slack = window / 2 > minSlack ? window / 2 : minSlack;
        cap = window + slack;
        if (h.hasContentSize && h.contentSize + zstdBlockMaxSize < cap)
            cap = cast(size_t) h.contentSize + zstdBlockMaxSize;
        return true;
    }

    /// Guarantee room for a block of `n` bytes.
    bool prepare(size_t n) scope
    {
        if (buf.length - pos >= n)
            return true;
        if (buf.length < cap)
        {
            // Grow lazily: a header may declare a window it never fills.
            size_t want = buf.length * 2;
            if (want < pos + n)
                want = pos + n;
            if (want < 2 * zstdBlockMaxSize)
                want = 2 * zstdBlockMaxSize;
            if (want > cap)
                want = cap;
            if (want > buf.length)
            {
                auto bigger = new ubyte[want];
                bigger[0 .. pos] = buf[0 .. pos];
                buf = bigger;
            }
            if (buf.length - pos >= n)
                return true;
        }
        if (!flush())
            return false;
        // Move the window to the front. Copying in steps no larger than
        // the distance moved keeps every slice copy free of overlap.
        const keep = pos < window ? pos : window;
        const dist = pos - keep;
        for (size_t i = 0; i < keep && dist > 0;)
        {
            const step = keep - i < dist ? keep - i : dist;
            buf[i .. i + step] = buf[i + dist .. i + dist + step];
            i += step;
        }
        pos = flushed = keep;
        return buf.length - pos >= n;
    }
}

/**
 * Decode every frame in `src` into `dst`.
 *
 * `maxWindow` caps the window size a frame may declare.
 */
Result!ZstdDecodeResult zstdDecode(scope const(ubyte)[] src,
    scope ubyte[] dst, ulong maxWindow = zstdDefaultMaxWindow) @safe
{
    scope SliceOut o;
    o.buf = dst;
    return decodeAll(src, o, maxWindow);
}

/**
 * Decode every frame in `src`, passing the output to `sink` in order.
 *
 * Memory use is bounded by about 1.5 times the largest frame window,
 * independently of the output size.
 */
Result!ZstdDecodeResult zstdDecodeToSink(scope const(ubyte)[] src,
    scope ZstdSink sink, ulong maxWindow = zstdDefaultMaxWindow) @safe
{
    scope WindowOut o;
    o.sink = sink;
    auto r = decodeAll(src, o, maxWindow);
    if (r.ok && !o.flush())
        return failure!ZstdDecodeResult(ErrorKind.io, "write failed");
    return r;
}

private Result!ZstdDecodeResult decodeAll(Out)(scope const(ubyte)[] src,
    ref scope Out o, ulong maxWindow)
{
    if (src.length == 0)
        return failure!ZstdDecodeResult(ErrorKind.corruptInput,
            "empty zstd input");

    auto st = new FrameState;
    st.lit = new ubyte[zstdBlockMaxSize];

    ZstdDecodeResult res;
    size_t pos = 0;
    while (pos < src.length)
    {
        const rest = src[pos .. $];
        if (isZstdSkippableMagic(rest))
        {
            auto sk = parseZstdSkippableFrame(rest);
            if (!sk.ok)
                return failure!ZstdDecodeResult(sk.error.kind, sk.error.message);
            pos += sk.value;
            continue;
        }
        if (!isZstdFrameMagic(rest))
            return failure!ZstdDecodeResult(ErrorKind.corruptInput,
                "bad zstd magic number");
        st.reset();
        size_t used;
        ulong produced;
        auto e = decodeFrame(rest, o, *st, maxWindow, used, produced);
        if (!e.ok)
            return failure!ZstdDecodeResult(e.kind, e.message);
        pos += used;
        res.produced += produced;
        res.frames++;
    }
    res.consumed = pos;
    return success(res);
}

private ErrorInfo decodeFrame(Out)(scope const(ubyte)[] src, ref scope Out o,
    ref FrameState st, ulong maxWindow, out size_t used, out ulong produced)
{
    auto hr = parseZstdFrameHeader(src, maxWindow);
    if (!hr.ok)
        return hr.error;
    const hdr = hr.value;
    if (hdr.dictId != 0)
        return ErrorInfo(ErrorKind.unsupported,
            "zstd dictionary frames are not supported");
    if (!o.beginFrame(hdr))
        return ErrorInfo(ErrorKind.io, "write failed");

    size_t pos = hdr.headerSize;
    const blockMax = blockMaximumSize(hdr);
    Xxh64 hash;
    hash.reset();

    while (true)
    {
        auto bh = parseZstdBlockHeader(src[pos .. $]);
        if (!bh.ok)
            return bh.error;
        pos += zstdBlockHeaderSize;
        const b = bh.value;
        if (b.blockSize > blockMax)
            return corrupt("zstd block larger than Block_Maximum_Size");
        if (!o.prepare(blockMax))
            return ErrorInfo(ErrorKind.io, "write failed");
        const start = o.pos;

        final switch (b.type)
        {
            case ZstdBlockType.raw:
                if (src.length - pos < b.blockSize)
                    return corrupt("truncated zstd raw block");
                if (o.buf.length - o.pos < b.blockSize)
                    return errSmall;
                o.buf[o.pos .. o.pos + b.blockSize] =
                    src[pos .. pos + b.blockSize];
                o.pos += b.blockSize;
                pos += b.blockSize;
                break;
            case ZstdBlockType.rle:
                if (src.length - pos < 1)
                    return corrupt("truncated zstd RLE block");
                if (o.buf.length - o.pos < b.blockSize)
                    return errSmall;
                o.buf[o.pos .. o.pos + b.blockSize] = src[pos];
                o.pos += b.blockSize;
                pos += 1;
                break;
            case ZstdBlockType.compressed:
                if (src.length - pos < b.blockSize)
                    return corrupt("truncated zstd compressed block");
                auto e = decodeCompressedBlock(st,
                    src[pos .. pos + b.blockSize], o.buf, o.pos, o.base,
                    hdr.windowSize, blockMax);
                if (!e.ok)
                    return e;
                pos += b.blockSize;
                break;
            case ZstdBlockType.reserved:
                return corrupt("reserved zstd block type");
        }

        produced += o.pos - start;
        // Stop as soon as the frame exceeds what it declared.
        if (hdr.hasContentSize && produced > hdr.contentSize)
            return corrupt("zstd frame content size mismatch");
        if (hdr.hasChecksum)
            hash.put(o.buf[start .. o.pos]);
        if (b.lastBlock)
            break;
    }

    if (hdr.hasContentSize && produced != hdr.contentSize)
        return corrupt("zstd frame content size mismatch");

    if (hdr.hasChecksum)
    {
        auto ck = parseZstdChecksum(src[pos .. $]);
        if (!ck.ok)
            return ck.error;
        if (ck.value != hash.finishLow32())
            return ErrorInfo(ErrorKind.checksum, "zstd content checksum mismatch");
        pos += zstdChecksumSize;
    }
    used = pos;
    return noError;
}

/// Block_Maximum_Size of a frame: it bounds both the stored and the
/// decompressed size of every block.
private size_t blockMaximumSize(in ZstdFrameHeader h) pure nothrow @nogc
{
    return h.windowSize < zstdBlockMaxSize
        ? cast(size_t) h.windowSize : zstdBlockMaxSize;
}

// ------------------------------------------------------------------ //
// Inspection

/// Structure of a ZSTD stream, gathered without decoding it.
struct ZstdStreamInfo
{
    ulong frames;
    ulong skippableFrames;
    ulong blocks;
    /// Sum of the declared content sizes.
    ulong contentSize;
    /// True if every frame declares its content size.
    bool  contentSizeKnown = true;
    /// Largest window declared by any frame.
    ulong maxWindow;
    /// Frames carrying a content checksum.
    ulong checksums;
    /// Frames that require a dictionary.
    ulong dictFrames;
}

/// Walk the frame and block headers of `src`.
Result!ZstdStreamInfo zstdInspect(scope const(ubyte)[] src)
    pure nothrow @nogc
{
    ZstdStreamInfo info;
    size_t pos = 0;
    while (pos < src.length)
    {
        const rest = src[pos .. $];
        if (isZstdSkippableMagic(rest))
        {
            auto sk = parseZstdSkippableFrame(rest);
            if (!sk.ok)
                return failure!ZstdStreamInfo(sk.error.kind, sk.error.message);
            pos += sk.value;
            info.skippableFrames++;
            continue;
        }
        auto hr = parseZstdFrameHeader(rest, ulong.max);
        if (!hr.ok)
            return failure!ZstdStreamInfo(hr.error.kind, hr.error.message);
        const h = hr.value;
        info.frames++;
        if (h.hasContentSize)
            info.contentSize += h.contentSize;
        else
            info.contentSizeKnown = false;
        if (h.windowSize > info.maxWindow)
            info.maxWindow = h.windowSize;
        if (h.hasChecksum)
            info.checksums++;
        if (h.dictId != 0)
            info.dictFrames++;
        pos += h.headerSize;
        while (true)
        {
            auto bh = parseZstdBlockHeader(src[pos .. $]);
            if (!bh.ok)
                return failure!ZstdStreamInfo(bh.error.kind, bh.error.message);
            pos += zstdBlockHeaderSize;
            const size = bh.value.type == ZstdBlockType.rle
                ? 1 : bh.value.blockSize;
            if (src.length - pos < size)
                return failure!ZstdStreamInfo(ErrorKind.corruptInput,
                    "truncated zstd block");
            pos += size;
            info.blocks++;
            if (bh.value.lastBlock)
                break;
        }
        if (h.hasChecksum)
        {
            if (src.length - pos < zstdChecksumSize)
                return failure!ZstdStreamInfo(ErrorKind.corruptInput,
                    "truncated zstd content checksum");
            pos += zstdChecksumSize;
        }
    }
    return success(info);
}

// ------------------------------------------------------------------ //
// Literals section

private ErrorInfo decodeLiterals(ref FrameState st, scope const(ubyte)[] blk,
    size_t blockMax, ref size_t pos) pure nothrow @nogc @safe
{
    if (blk.length < 1)
        return corrupt("empty zstd compressed block");
    const b0 = blk[0];
    const type = b0 & 3;
    const fmt = (b0 >> 2) & 3;

    if (type < 2)
    {
        size_t hdr;
        uint size;
        if ((fmt & 1) == 0)
        {
            hdr = 1;
            size = b0 >> 3;
        }
        else if (fmt == 1)
        {
            if (blk.length < 2) return corrupt("truncated literals header");
            hdr = 2;
            size = (b0 >> 4) | (cast(uint) blk[1] << 4);
        }
        else
        {
            if (blk.length < 3) return corrupt("truncated literals header");
            hdr = 3;
            size = (b0 >> 4) | (cast(uint) blk[1] << 4)
                | (cast(uint) blk[2] << 12);
        }
        if (size > blockMax)
            return corrupt("literals exceed block size");
        if (type == 0)
        {
            if (blk.length - hdr < size)
                return corrupt("truncated raw literals");
            st.litRaw = true;
            st.litRawPos = hdr;
            pos = hdr + size;
        }
        else
        {
            if (blk.length - hdr < 1)
                return corrupt("truncated RLE literals");
            st.litRaw = false;
            st.lit[0 .. size] = blk[hdr];
            pos = hdr + 1;
        }
        st.litLen = size;
        return noError;
    }

    size_t hdr;
    uint nbits;
    if (fmt <= 1) { hdr = 3; nbits = 10; }
    else if (fmt == 2) { hdr = 4; nbits = 14; }
    else { hdr = 5; nbits = 18; }
    if (blk.length < hdr)
        return corrupt("truncated literals header");
    ulong v = 0;
    foreach (i; 0 .. hdr)
        v |= cast(ulong) blk[i] << (8 * i);
    const mask = (1UL << nbits) - 1;
    const regen = cast(size_t)((v >> 4) & mask);
    const comp = cast(size_t)((v >> (4 + nbits)) & mask);
    if (regen == 0 || regen > blockMax)
        return corrupt("bad literals regenerated size");
    if (blk.length - hdr < comp)
        return corrupt("truncated compressed literals");
    auto payload = blk[hdr .. hdr + comp];

    if (type == 2)
    {
        auto t = readHuffmanTreeDescription(payload, st.huff);
        if (!t.ok)
            return t.error;
        payload = payload[t.value .. $];
        st.hasHuff = true;
    }
    else if (!st.hasHuff)
        return corrupt("treeless literals without a previous tree");

    ErrorInfo e;
    if (fmt == 0)
        e = huffDecodeStream(payload, st.huff, st.lit[0 .. regen]);
    else
        e = huffDecode4Streams(payload, st.huff, st.lit[0 .. regen]);
    if (!e.ok)
        return e;
    st.litRaw = false;
    st.litLen = regen;
    pos = hdr + comp;
    return noError;
}

// ------------------------------------------------------------------ //
// Sequences

private ErrorInfo setupTable(ref FseDecodeTable t, ref bool has, uint mode,
    uint maxAcc, uint maxSymbols, ref immutable FseDecodeTable predefined,
    scope const(ubyte)[] s, ref size_t sp) pure nothrow @nogc @safe
{
    switch (mode)
    {
        case 0:
            const n = size_t(1) << predefined.accuracyLog;
            t.accuracyLog = predefined.accuracyLog;
            t.entries[0 .. n] = predefined.entries[0 .. n];
            has = true;
            return noError;
        case 1:
            if (sp >= s.length)
                return corrupt("truncated RLE sequence table");
            const sym = s[sp++];
            if (sym >= maxSymbols)
                return corrupt("RLE sequence symbol out of range");
            makeRleTable(t, sym);
            has = true;
            return noError;
        case 2:
            FseNorm norm;
            auto r = readFseTableDescription(s[sp .. $], maxAcc, maxSymbols, norm);
            if (!r.ok)
                return r.error;
            sp += r.value;
            // A failed build leaves `t` half-written; forget it.
            has = false;
            auto e = buildFseDecodeTable(t, norm.counts[], norm.symbolCount,
                norm.accuracyLog);
            if (!e.ok) return e;
            has = true;
            return noError;
        default:
            if (!has)
                return corrupt("repeat mode without a previous table");
            return noError;
    }
}

private ErrorInfo decodeCompressedBlock(ref FrameState st,
    scope const(ubyte)[] blk, scope ubyte[] dst, ref size_t outPos,
    size_t frameStart, ulong windowSize, size_t blockMax)
    pure nothrow @nogc @safe
{
    size_t pos = 0;
    auto le = decodeLiterals(st, blk, blockMax, pos);
    if (!le.ok)
        return le;
    scope const(ubyte)[] lits = st.litRaw
        ? blk[st.litRawPos .. st.litRawPos + st.litLen]
        : st.lit[0 .. st.litLen];

    auto s = blk[pos .. $];
    if (s.length == 0)
        return corrupt("missing sequences section");

    // Number_of_Sequences.
    size_t sp = 0;
    uint nSeq;
    if (s[0] == 0)
    {
        nSeq = 0;
        sp = 1;
    }
    else if (s[0] < 128)
    {
        nSeq = s[0];
        sp = 1;
    }
    else if (s[0] < 255)
    {
        if (s.length < 2) return corrupt("truncated sequence count");
        nSeq = ((cast(uint) s[0] - 128) << 8) + s[1];
        sp = 2;
    }
    else
    {
        if (s.length < 3) return corrupt("truncated sequence count");
        nSeq = cast(uint) s[1] + (cast(uint) s[2] << 8) + 0x7F00;
        sp = 3;
    }

    size_t blockOut = 0;
    size_t litPos = 0;

    if (nSeq == 0 && sp != s.length)
        return corrupt("extra bytes after an empty sequences section");
    if (nSeq > 0)
    {
        if (sp >= s.length)
            return corrupt("missing symbol compression modes");
        const modes = s[sp++];
        if ((modes & 3) != 0)
            return corrupt("reserved sequence mode bits set");

        auto e = setupTable(st.ll, st.hasLl, modes >> 6, maxLlAccuracyLog,
            llSymbolCount, predefinedLl, s, sp);
        if (!e.ok) return e;
        e = setupTable(st.of, st.hasOf, (modes >> 4) & 3, maxOfAccuracyLog,
            ofSymbolCount, predefinedOf, s, sp);
        if (!e.ok) return e;
        e = setupTable(st.ml, st.hasMl, (modes >> 2) & 3, maxMlAccuracyLog,
            mlSymbolCount, predefinedMl, s, sp);
        if (!e.ok) return e;

        auto rr = ZstdBackBitReader.create(s[sp .. $]);
        if (!rr.ok)
            return corrupt("invalid sequence bitstream");
        auto rd = rr.value;

        uint llS, ofS, mlS;
        if (!rd.readBits(st.ll.accuracyLog, llS)
            || !rd.readBits(st.of.accuracyLog, ofS)
            || !rd.readBits(st.ml.accuracyLog, mlS))
            return corrupt("truncated sequence bitstream");

        foreach (i; 0 .. nSeq)
        {
            const eL = st.ll.entries[llS];
            const eO = st.of.entries[ofS];
            const eM = st.ml.entries[mlS];
            const ofC = eO.symbol;
            const mlC = eM.symbol;
            const llC = eL.symbol;

            uint ofx, mlx, llx;
            if (!rd.readBits(ofC, ofx)
                || !rd.readBits(mlExtraBits[mlC], mlx)
                || !rd.readBits(llExtraBits[llC], llx))
                return corrupt("truncated sequence bitstream");
            const offsetValue = (1u << ofC) + ofx;
            const matchLen = mlBase[mlC] + mlx;
            const litLen = llBase[llC] + llx;

            if (i + 1 < nSeq)
            {
                uint b;
                if (!rd.readBits(eL.numBits, b))
                    return corrupt("truncated sequence bitstream");
                llS = eL.newState + b;
                if (!rd.readBits(eM.numBits, b))
                    return corrupt("truncated sequence bitstream");
                mlS = eM.newState + b;
                if (!rd.readBits(eO.numBits, b))
                    return corrupt("truncated sequence bitstream");
                ofS = eO.newState + b;
            }

            // Resolve the offset against the repeat-offset history.
            uint offset;
            if (!resolveOffset(offsetValue, litLen, st.rep, offset))
                return corrupt("zero repeat offset");

            // Execute the sequence.
            if (litLen > lits.length - litPos)
                return corrupt("sequence literals exceed literals section");
            const seqLen = cast(size_t) litLen + matchLen;
            blockOut += seqLen;
            if (blockOut > blockMax)
                return corrupt("zstd block exceeds Block_Maximum_Size");
            if (offset > outPos - frameStart + litLen || offset > windowSize)
                return corrupt("zstd match offset out of range");
            if (dst.length - outPos < seqLen)
                return errSmall;

            copyShort(dst[outPos .. outPos + litLen],
                lits[litPos .. litPos + litLen]);
            outPos += litLen;
            litPos += litLen;
            copyMatch(dst, outPos, offset, matchLen);
            outPos += matchLen;
        }
        if (!rd.isFinished())
            return corrupt("unconsumed bits in sequence bitstream");
    }

    // Remaining literals.
    const rem = lits.length - litPos;
    blockOut += rem;
    if (blockOut > blockMax)
        return corrupt("zstd block exceeds Block_Maximum_Size");
    if (dst.length - outPos < rem)
        return errSmall;
    dst[outPos .. outPos + rem] = lits[litPos .. litPos + rem];
    outPos += rem;
    return noError;
}

/// Copy between disjoint slices of equal length. Most literal runs are
/// a few bytes, where a loop beats the call behind a slice copy.
private void copyShort(scope ubyte[] d, scope const(ubyte)[] s)
    pure nothrow @nogc
{
    if (d.length <= 8)
    {
        foreach (i, ref x; d)
            x = s[i];
    }
    else
        d[] = s[];
}

/// Append `len` bytes found `offset` back from `pos`. The regions may
/// overlap, in which case the last `offset` bytes repeat.
private void copyMatch(scope ubyte[] dst, size_t pos, size_t offset,
    size_t len) pure nothrow @nogc
{
    const from = pos - offset;
    if (len <= 8)
    {
        foreach (k; 0 .. len)
            dst[pos + k] = dst[from + k];
        return;
    }
    if (offset == 1)
    {
        const ubyte v = dst[from];
        dst[pos .. pos + len] = v;
        return;
    }
    // Each step copies everything produced since `from`, which doubles
    // the repeated region and never overlaps the target.
    size_t done = 0;
    while (done < len)
    {
        const span = offset + done;
        const step = len - done < span ? len - done : span;
        dst[pos + done .. pos + done + step] = dst[from .. from + step];
        done += step;
    }
}

// ------------------------------------------------------------------ //
// Tests

/// Single-block frame with a window descriptor, no content size and no
/// checksum.
version (unittest) private ubyte[] testFrame(ubyte winDesc,
    scope const(ubyte)[] block) @safe
{
    const h = (cast(uint) block.length << 3) | (2 << 1) | 1;
    ubyte[] f = [0x28, 0xB5, 0x2F, 0xFD, 0x00, winDesc,
        cast(ubyte) h, cast(ubyte)(h >> 8), cast(ubyte)(h >> 16)];
    foreach (b; block)
        f ~= b;
    return f;
}

@safe unittest
{
    // Conformance with format document 0.4.5.
    static ErrorKind kindOf(ubyte[] f) @safe
    {
        auto o = new ubyte[300_000];
        const one = zstdDecode(f, o);
        const two = zstdDecodeToSink(f, (scope const(ubyte)[]) => true);
        assert(one.error.kind == two.error.kind);
        return one.error.kind;
    }

    // Control, then zero sequences in the 2-byte form (errata, valid).
    immutable ubyte[] control = [3 << 3, 'a', 'b', 'c', 0];
    assert(kindOf(testFrame(0, control)) == ErrorKind.none);
    immutable ubyte[] twoByte = [3 << 3, 'a', 'b', 'c', 0x80, 0];
    assert(kindOf(testFrame(0, twoByte)) == ErrorKind.none);
    // Extra bytes after zero sequences.
    immutable ubyte[] extra = [3 << 3, 'a', 'b', 'c', 0, 0xAA];
    assert(kindOf(testFrame(0, extra)) == ErrorKind.corruptInput);
    immutable ubyte[] extra2 = [3 << 3, 'a', 'b', 'c', 0x80, 0, 0xAA];
    assert(kindOf(testFrame(0, extra2)) == ErrorKind.corruptInput);

    // 4096 RLE literals: fine in a 4 KiB window, too large for 1 KiB.
    immutable ubyte[] rle4k = [1 | (3 << 2), 0x00, 0x01, 'x', 0];
    assert(kindOf(testFrame(2 << 3, rle4k)) == ErrorKind.none);
    assert(kindOf(testFrame(0, rle4k)) == ErrorKind.corruptInput);

    // Zero-byte compressed block (accepted by zstd < 1.6.0 streaming).
    assert(kindOf(testFrame(0, [])) == ErrorKind.corruptInput);

    // Decompressor errata: compressed block with no literals and no
    // sequences (`empty-block.zst` of the zstd golden files), and an RLE
    // block of 128 KiB as first block.
    immutable ubyte[] empty = [0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, 0x15,
        0x00, 0x00, 0x00, 0x00];
    assert(kindOf(empty.dup) == ErrorKind.none);
    immutable ubyte[] rleFirst = [0x28, 0xB5, 0x2F, 0xFD, 0xA0, 0x01, 0x00,
        0x02, 0x00, 0x02, 0x00, 0x10, 0x00, 0x0B, 0x00, 0x00, 0x00];
    assert(kindOf(rleFirst.dup) == ErrorKind.none);
}

@safe unittest
{
    // 4-stream literals need at least 6 regenerated bytes.
    import zipd.compressor.zstd_bitstream : ZstdBackBitWriter;

    static ubyte[] block(size_t lits) @safe
    {
        // Weights: symbol 0 = 1, symbol 1 inferred = 1.
        ubyte[] payload = [cast(ubyte)(127 + 1), 0x10];
        ubyte[] streams, jump;
        const seg = (lits + 3) / 4;
        size_t left = lits;
        foreach (k; 0 .. 4)
        {
            const n = left < seg ? left : seg;
            left -= n;
            ubyte[8] tmp;
            auto w = ZstdBackBitWriter(tmp[]);
            foreach (i; 0 .. n)
                w.writeBits(1, 1);
            const len = w.finish().value;
            streams ~= tmp[0 .. len];
            if (k < 3)
            {
                jump ~= cast(ubyte) len;
                jump ~= cast(ubyte) 0;
            }
        }
        payload ~= jump ~ streams;
        const v = 2 | (1 << 2) | (lits << 4) | (payload.length << 14);
        ubyte[] b = [cast(ubyte) v, cast(ubyte)(v >> 8), cast(ubyte)(v >> 16)];
        b ~= payload;
        b ~= cast(ubyte) 0;
        return b;
    }

    auto o = new ubyte[64];
    assert(!zstdDecode(testFrame(0, block(3)), o).ok);
    assert(!zstdDecode(testFrame(0, block(4)), o).ok);
    auto six = zstdDecode(testFrame(0, block(6)), o);
    assert(six.ok && six.value.produced == 6);
}

@safe unittest
{
    // The sliding window matches the one-shot decoder when the output is
    // many times larger than the window, and bounds its buffering.
    import zipd.compressor.zstd_enc : zstdEncodeFrame, zstdEncodeBound;

    auto data = new ubyte[9_000_000];
    uint seed = 7;
    foreach (i, ref b; data)
    {
        if (i % 4096 == 0)
            seed = seed * 1664525 + 1013904223;
        b = cast(ubyte)((seed >> (i % 23)) + (i % 37));
    }
    auto enc = new ubyte[zstdEncodeBound(data.length)];
    auto e = zstdEncodeFrame(data, enc, 1);
    assert(e.ok);
    size_t at = 0;
    auto r = zstdDecodeToSink(enc[0 .. e.value], (scope const(ubyte)[] part) {
        assert(part == data[at .. at + part.length]);
        at += part.length;
        return true;
    });
    assert(r.ok && r.value.produced == data.length && at == data.length);

    // A failing sink surfaces as an I/O error.
    auto bad = zstdDecodeToSink(enc[0 .. e.value],
        (scope const(ubyte)[]) => false);
    assert(bad.error.kind == ErrorKind.io);
}

@safe unittest
{
    // History never crosses a frame boundary: the second frame copies
    // from before its own start and must be rejected.
    import zipd.compressor.zstd_enc : zstdEncodeFrame;
    import zipd.compressor.zstd_bitstream : ZstdBackBitWriter;

    ubyte[128] first;
    const n = zstdEncodeFrame(cast(const(ubyte)[]) "secret secret", first[]).value;

    // One sequence: 0 literals, match length 3, RLE tables, offset 4.
    ubyte[8] bits;
    auto w = ZstdBackBitWriter(bits[]);
    w.writeBits(3, 2); // offset code 2, value 4 + 3 -> offset 4
    const len = w.finish().value;
    ubyte[] block = [0, 1, (1 << 6) | (1 << 4) | (1 << 2), 0, 2, 0];
    block ~= bits[0 .. len];
    auto f = first[0 .. n] ~ testFrame(0, block);
    auto o = new ubyte[64];
    assert(zstdDecode(f, o).error.message == "zstd match offset out of range");
    assert(zstdDecodeToSink(f, (scope const(ubyte)[]) => true)
        .error.message == "zstd match offset out of range");
}

@safe unittest
{
    // Overlapping copies repeat the last `offset` bytes.
    ubyte[64] a, b;
    foreach (offset; [1u, 2, 3, 5, 8, 11])
        foreach (len; [3u, 7, 8, 9, 10, 25, 40])
        {
            foreach (i; 0 .. 12)
                a[i] = b[i] = cast(ubyte)(i + 1);
            copyMatch(a[], 12, offset, len);
            foreach (k; 0 .. len)
                b[12 + k] = b[12 + k - offset];
            assert(a[0 .. 12 + len] == b[0 .. 12 + len]);
        }
}

@safe unittest
{
    import zipd.compressor.zstd_enc : zstdEncodeFrame;
    ubyte[256] buf;
    size_t n = writeZstdSkippableFrame(buf[], cast(const(ubyte)[]) "meta", 0).value;
    n += zstdEncodeFrame(cast(const(ubyte)[]) "hello", buf[n .. $]).value;
    auto i = zstdInspect(buf[0 .. n]);
    assert(i.ok && i.value.frames == 1 && i.value.skippableFrames == 1);
    assert(i.value.contentSizeKnown && i.value.contentSize == 5);
    assert(i.value.checksums == 1 && i.value.blocks == 1);
    assert(!zstdInspect(buf[0 .. n - 1]).ok);
    assert(!zstdInspect(buf[0 .. 6]).ok); // truncated skippable header
}
