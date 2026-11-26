/**
 * ZPH frame decoder (see `ZPH_FORMAT.md`).
 *
 * Literals are decoded while the sequences run, because sub-literals and
 * the byte contexts read the output already produced. The output goes to
 * a sink; only the frame window (and one block) stays in memory.
 */
module zipd.compressor.zph_dec;

import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, noError,
    success, failure;
import zipd.compressor.xxhash : Xxh64;
import zipd.compressor.zph_ans;
import zipd.compressor.zph_format;
import zipd.compressor.zph_table : load32LE;
import zipd.compressor.zph_v2_dec : ZphV2DecState, ZphV2InspectResult,
    ZphV2Window, zphV2DecodeFrame, zphV2InspectFrame;
import zipd.compressor.zph_v2_format : zphV2MaxWindowLog, zphV2Version;
import zipd.compressor.zstd_bitstream : ZstdBackBitReader;

@safe:

/// Outcome of a decode.
struct ZphDecodeResult
{
    size_t consumed;
    ulong produced;
    ulong frames;
}

/// Receives decoded bytes; returns false to abort with an I/O error.
alias ZphSink = bool delegate(scope const(ubyte)[]) @safe;

/// What `zphInspect` reports.
struct ZphInfo
{
    ulong frames;
    ulong blocks;
    ulong rawBlocks;
    ulong rleBlocks;
    ulong contentSize;
    ulong checksums;
    uint maxWindowLog;
}

private ErrorInfo corrupt(string m) pure nothrow @nogc
{
    return ErrorInfo(ErrorKind.corruptInput, m);
}

/// Tables a block may use, allocated once per decode.
private final class Tables
{
    AnsDecTable[zphMaxLitTables] lit;
    AnsDecTable ll, al;
    AnsDecTable[zphSeqTables] of, ml;
}

/// Output window: `buf[0 .. pos]` holds the newest bytes of the frame,
/// `bufBase` is the frame position of `buf[0]`.
private struct Window
{
    ubyte[] buf;
    size_t pos;
    ulong bufBase;
    size_t flushed;
    size_t window;
    size_t cap;
    ZphSink sink;

    bool flush() scope
    {
        const ok = pos == flushed || sink is null || sink(buf[flushed .. pos]);
        flushed = pos;
        return ok;
    }

    bool beginFrame(size_t windowSize, ulong contentSize) scope
    {
        if (!flush())
            return false;
        pos = flushed = 0;
        bufBase = 0;
        window = windowSize;
        const slack = window / 2 > 2 * zphBlockMax ? window / 2 : 2 * zphBlockMax;
        cap = window + slack;
        if (contentSize < cap)
            cap = cast(size_t) contentSize;
        return true;
    }

    /// Guarantee room for `n` more bytes, keeping the window behind.
    bool prepare(size_t n) scope
    {
        if (buf.length - pos >= n)
            return true;
        if (buf.length < cap)
        {
            size_t want = buf.length * 2;
            if (want < pos + n)
                want = pos + n;
            if (want < 2 * zphBlockMax)
                want = 2 * zphBlockMax;
            if (want > cap)
                want = cap > pos + n ? cap : pos + n;
            auto bigger = new ubyte[want];
            bigger[0 .. pos] = buf[0 .. pos];
            buf = bigger;
            return true;
        }
        if (!flush())
            return false;
        const keep = pos < window ? pos : window;
        const dist = pos - keep;
        for (size_t i = 0; i < keep && dist > 0;)
        {
            const step = keep - i < dist ? keep - i : dist;
            buf[i .. i + step] = buf[i + dist .. i + dist + step];
            i += step;
        }
        pos = flushed = keep;
        bufBase += dist;
        return buf.length - pos >= n;
    }
}

private ErrorInfo skipZphFrame(scope const(ubyte)[] src, ref size_t at)
    pure nothrow @nogc
{
    if (src.length - at < 8)
        return corrupt("truncated zph skippable frame");
    const uint payloadSize = load32LE(src, at + 4);
    if (payloadSize > src.length - (at + 8))
        return corrupt("truncated zph skippable payload");
    at += 8 + payloadSize;
    return noError;
}

/// Decode every frame of `src` into `dst`. Fails with
/// `ErrorKind.internal` if `dst` is too small.
Result!ZphDecodeResult zphDecode(scope const(ubyte)[] src,
    scope ubyte[] dst, uint maxWindowLog = zphV2MaxWindowLog) @safe
{
    size_t at = 0;
    bool small = false;
    auto r = zphDecodeToSink(src, (scope const(ubyte)[] part) {
        if (part.length > dst.length - at)
        {
            small = true;
            return false;
        }
        dst[at .. at + part.length] = part[];
        at += part.length;
        return true;
    }, maxWindowLog);
    if (small)
        return failure!ZphDecodeResult(ErrorKind.internal,
            "zph output buffer too small");
    return r;
}

/// Decode every frame of `src`, passing the output to `sink` in order.
Result!ZphDecodeResult zphDecodeToSink(scope const(ubyte)[] src,
    scope ZphSink sink, uint maxWindowLog = zphV2MaxWindowLog) @safe
{
    if (src.length == 0)
        return failure!ZphDecodeResult(ErrorKind.corruptInput, "empty input");
    Window w;
    w.sink = sink;
    Tables t = null;
    ZphV2Window v2w;
    ZphV2DecState* v2st = null;
    ZphDecodeResult res;
    size_t at = 0;
    while (at < src.length)
    {
        if (src.length - at >= 4 && src[at .. at + 4] == zphSkipMagic[])
        {
            const skipErr = skipZphFrame(src, at);
            if (!skipErr.ok)
                return failure!ZphDecodeResult(skipErr.kind, skipErr.message);
            continue;
        }
        ulong produced = 0;
        if (src.length - at >= 5 && src[at .. at + 4] == zphMagic[]
            && src[at + 4] == zphV2Version)
        {
            if (!w.flush())
                return failure!ZphDecodeResult(ErrorKind.io, "write failed");
            if (v2st is null)
                v2st = new ZphV2DecState;
            const e = zphV2DecodeFrame(src, at, v2w, *v2st, sink, maxWindowLog,
                produced);
            if (!e.ok)
                return failure!ZphDecodeResult(e.kind, e.message);
        }
        else
        {
            if (t is null)
                t = new Tables;
            const e = decodeFrame(src, at, w, t, maxWindowLog, produced);
            if (!e.ok)
                return failure!ZphDecodeResult(e.kind, e.message);
        }
        if (produced > ulong.max - res.produced)
            return failure!ZphDecodeResult(ErrorKind.corruptInput,
                "zph total decoded size overflow");
        res.produced += produced;
        res.frames++;
    }
    if (!w.flush())
        return failure!ZphDecodeResult(ErrorKind.io, "write failed");
    res.consumed = at;
    return success(res);
}

/// Parsed frame header.
private struct FrameHeader
{
    bool checksum;
    uint windowLog;
    ulong contentSize;
}

private ErrorInfo parseHeader(scope const(ubyte)[] src, ref size_t at,
    uint maxWindowLog, out FrameHeader h) pure nothrow @nogc
{
    if (src.length - at < 7 || src[at .. at + 4] != zphMagic[])
        return corrupt("not a zph frame");
    if (src[at + 4] != zphVersion)
        return ErrorInfo(ErrorKind.unsupported, "unsupported zph version");
    const flags = src[at + 5];
    if ((flags & ~zphFlagChecksum) != 0)
        return corrupt("reserved zph frame flags set");
    h.checksum = (flags & zphFlagChecksum) != 0;
    h.windowLog = src[at + 6];
    if (h.windowLog < zphMinWindowLog || h.windowLog > zphMaxWindowLog)
        return corrupt("zph window log out of range");
    if (h.windowLog > maxWindowLog)
        return ErrorInfo(ErrorKind.unsupported, "zph window too large");
    at += 7;
    if (!getVarint(src, at, h.contentSize))
        return corrupt("bad zph content size");
    return noError;
}

private ErrorInfo decodeFrame(scope const(ubyte)[] src, ref size_t at,
    ref scope Window w, Tables t, uint maxWindowLog, out ulong produced) @safe
{
    FrameHeader h;
    auto e = parseHeader(src, at, maxWindowLog, h);
    if (!e.ok)
        return e;
    const window = size_t(1) << h.windowLog;
    if (!w.beginFrame(window, h.contentSize))
        return ErrorInfo(ErrorKind.io, "write failed");
    uint[4] reps = zphInitialReps;
    Xxh64 hash;
    hash.reset();
    produced = 0;
    while (produced < h.contentSize)
    {
        if (at >= src.length)
            return corrupt("truncated zph frame");
        const bh = src[at++];
        if ((bh & ~3) != 0 || (bh & 3) == 3)
            return corrupt("bad zph block header");
        ulong size;
        if (!getVarint(src, at, size) || size == 0 || size > zphBlockMax
            || size > h.contentSize - produced)
            return corrupt("bad zph block size");
        const n = cast(size_t) size;
        if (!w.prepare(n))
            return ErrorInfo(ErrorKind.io, "write failed");
        const start = w.pos;
        switch (bh)
        {
            case ZphBlock.raw:
                if (src.length - at < n)
                    return corrupt("truncated zph block");
                w.buf[start .. start + n] = src[at .. at + n];
                at += n;
                break;
            case ZphBlock.rle:
                if (at >= src.length)
                    return corrupt("truncated zph block");
                w.buf[start .. start + n] = src[at++];
                break;
            default:
                ulong csize;
                if (!getVarint(src, at, csize) || csize > src.length - at)
                    return corrupt("truncated zph block");
                const blk = src[at .. at + cast(size_t) csize];
                at += cast(size_t) csize;
                e = decodeBlock(blk, w.buf, start, w.bufBase + start, n,
                    reps, window, t);
                if (!e.ok)
                    return e;
                break;
        }
        if (h.checksum)
            hash.put(w.buf[start .. start + n]);
        w.pos = start + n;
        produced += n;
    }
    if (h.checksum)
    {
        if (src.length - at < 8)
            return corrupt("zph checksum missing");
        ulong want = 0;
        foreach (i; 0 .. 8)
            want |= cast(ulong) src[at + i] << (8 * i);
        at += 8;
        if (hash.finish() != want)
            return ErrorInfo(ErrorKind.checksum, "zph checksum mismatch");
    }
    return noError;
}

/// Everything the sequence loop needs.
private struct Block
{
    const(ubyte)[] litBytes;  // raw literals
    ubyte litRle;
    uint litLog;
    const(ubyte)[] litStream;
    const(ubyte)[] seqStream;
    bool ofCtx, mlCtx, hasAlign;
    size_t nLit;
    size_t nSeq;
}

private ErrorInfo readSeqTable(scope const(ubyte)[] blk, ref size_t pos,
    uint mode, uint symbols, ref AnsDecTable t) pure nothrow @nogc
{
    if (mode == 1)
    {
        if (pos >= blk.length || blk[pos] >= symbols)
            return corrupt("bad zph RLE code");
        t.log = 0;
        t.cells[0] = AnsCell(0, blk[pos++], 0);
        return noError;
    }
    if (mode != 0)
        return corrupt("bad zph table mode");
    short[256] norm;
    uint log, nsym;
    auto r = readAnsDescription(blk[pos .. $], zphSeqMaxLog, symbols, norm,
        log, nsym);
    if (!r.ok)
        return r.error;
    pos += r.value;
    return buildAnsDecTable(t, norm[], nsym, log);
}

/// Read the `n` tables of one sequence family; they share a log.
private ErrorInfo readSeqFamily(scope const(ubyte)[] blk, ref size_t pos,
    uint mode, uint symbols, scope AnsDecTable[] tabs) pure nothrow @nogc
{
    if (tabs.length > 1 && mode != 0)
        return corrupt("bad zph table mode");
    foreach (k, ref t; tabs)
    {
        const e = readSeqTable(blk, pos, mode, symbols, t);
        if (!e.ok)
            return e;
        if (k > 0 && t.log != tabs[0].log)
            return corrupt("zph tables differ in size");
    }
    return noError;
}

private ErrorInfo decodeBlock(scope const(ubyte)[] blk, scope ubyte[] buf,
    size_t start, ulong framePos, size_t size, ref uint[4] reps,
    size_t window, Tables t) @safe
{
    scope Block b;
    size_t pos = 0;
    ulong v;
    if (!getVarint(blk, pos, v) || v > size)
        return corrupt("bad zph literal count");
    b.nLit = cast(size_t) v;
    if (!getVarint(blk, pos, v) || v > size)
        return corrupt("bad zph sequence count");
    b.nSeq = cast(size_t) v;

    uint coding = ZphLitCoding.raw, context = 0;
    bool sub = false;
    if (b.nLit > 0)
    {
        if (pos >= blk.length)
            return corrupt("truncated zph literals");
        const mode = blk[pos++];
        coding = mode & 3;
        sub = (mode & 4) != 0;
        context = (mode >> 3) & 7;
        if ((mode & 0xC0) != 0 || coding == 3 || context >= zphContextCount
            || (context != 0 && coding != ZphLitCoding.ans))
            return corrupt("bad zph literal mode");
        if (coding == ZphLitCoding.raw)
        {
            if (blk.length - pos < b.nLit)
                return corrupt("truncated zph literals");
            b.litBytes = blk[pos .. pos + b.nLit];
            pos += b.nLit;
        }
        else if (coding == ZphLitCoding.rle)
        {
            if (pos >= blk.length)
                return corrupt("truncated zph literals");
            b.litRle = blk[pos++];
        }
        else
        {
            uint log = 0;
            foreach (k; 0 .. zphContextTables[context])
            {
                short[256] norm;
                uint lg, nsym;
                auto r = readAnsDescription(blk[pos .. $], zphLitMaxLog, 256,
                    norm, lg, nsym);
                if (!r.ok)
                    return r.error;
                if (k > 0 && lg != log)
                    return corrupt("zph literal tables differ in size");
                log = lg;
                pos += r.value;
                const e = buildAnsDecTable(t.lit[k], norm[], nsym, lg);
                if (!e.ok)
                    return e;
            }
            if (!getVarint(blk, pos, v) || v > blk.length - pos)
                return corrupt("bad zph literal stream size");
            b.litStream = blk[pos .. pos + cast(size_t) v];
            b.litLog = log;
            pos += cast(size_t) v;
        }
    }

    if (b.nSeq > 0)
    {
        if (pos >= blk.length)
            return corrupt("truncated zph sequences");
        if (blk.length - pos < 2)
            return corrupt("truncated zph sequences");
        const modes = blk[pos++];
        const flags = blk[pos++];
        if ((flags & ~1) != 0)
            return corrupt("bad zph sequence flags");
        b.ofCtx = (modes & 0x40) != 0;
        b.mlCtx = (modes & 0x80) != 0;
        b.hasAlign = (flags & 1) != 0;
        auto e = readSeqTable(blk, pos, modes & 3, zphLenSymbols, t.ll);
        if (!e.ok) return e;
        e = readSeqFamily(blk, pos, (modes >> 2) & 3, zphOffSymbols,
            t.of[0 .. b.ofCtx ? zphSeqTables : 1]);
        if (!e.ok) return e;
        e = readSeqFamily(blk, pos, (modes >> 4) & 3, zphMlSymbols,
            t.ml[0 .. b.mlCtx ? zphSeqTables : 1]);
        if (!e.ok) return e;
        if (b.hasAlign)
        {
            e = readSeqTable(blk, pos, 0, zphAlignSymbols, t.al);
            if (!e.ok) return e;
        }
        b.seqStream = blk[pos .. $];
    }
    else if (pos != blk.length)
        return corrupt("trailing bytes in zph block");

    // One instantiation of the sequence loop per literal mode.
    if (coding == ZphLitCoding.raw)
        return sub ? run!(0, true, 0)(b, buf, start, framePos, size, reps, window, t)
                   : run!(0, false, 0)(b, buf, start, framePos, size, reps, window, t);
    if (coding == ZphLitCoding.rle)
        return sub ? run!(1, true, 0)(b, buf, start, framePos, size, reps, window, t)
                   : run!(1, false, 0)(b, buf, start, framePos, size, reps, window, t);
    static foreach (c; 0 .. zphContextCount)
        if (context == c)
            return sub ? run!(2, true, c)(b, buf, start, framePos, size, reps, window, t)
                       : run!(2, false, c)(b, buf, start, framePos, size, reps, window, t);
    assert(0);
}

/// Run the sequences of a block, producing `size` bytes at
/// `buf[start .. ]`. `framePos` is the frame position of `buf[start]`.
private ErrorInfo run(uint coding, bool sub, uint context)(ref scope Block b,
    scope ubyte[] buf, size_t start, ulong framePos, size_t size,
    ref uint[4] reps, size_t window, Tables t) @safe
{
    enum bool needRef = sub || context == 4;
    // Frame positions below `size_t` range never occur: a frame holds at
    // most `zphBlockMax` times the block count, and the window is in RAM.
    const size_t base = cast(size_t) framePos - start; // frame pos of buf[0]
    size_t o = start;
    const end = start + size;
    size_t litIdx = 0;
    const nLit = b.nLit;

    static if (coding == 2)
    {
        auto lr = ZstdBackBitReader.create(b.litStream);
        if (!lr.ok)
            return corrupt("bad zph literal stream");
        auto litRd = lr.value;
        uint[4] litState;
        foreach (k; 0 .. nLit < 4 ? nLit : 4)
            if (!litRd.readBits(b.litLog, litState[k]))
                return corrupt("truncated zph literal stream");
    }

    // Emit `n` literals at `o`.
    ErrorInfo literals(size_t n) @safe
    {
        if (n > nLit - litIdx || n > end - o)
            return corrupt("zph literals exceed the block");
        static if (coding == 0 && !sub)
        {
            buf[o .. o + n] = b.litBytes[litIdx .. litIdx + n];
            o += n;
            litIdx += n;
            return noError;
        }
        else
        {
            const r = reps[0];
            foreach (k; 0 .. n)
            {
                const p = base + o;
                static if (needRef)
                    const uint refByte = r <= p ? buf[o - r] : 0;
                else
                    enum uint refByte = 0;
                static if (coding == 0)
                    uint stored = b.litBytes[litIdx];
                else static if (coding == 1)
                    uint stored = b.litRle;
                else
                {
                    static if (context == 0)
                        enum uint ti = 0;
                    else static if (context == 1)
                        const uint ti = cast(uint) p & 3;
                    else static if (context == 4)
                        const uint ti = refByte >> 6;
                    else
                    {
                        const uint prev = p > 0 ? buf[o - 1] : 0;
                        static if (context == 2)
                            const uint ti = prev >> 6;
                        else
                            const uint ti = prev >> 5;
                    }
                    const si = litIdx & 3;
                    const cell = t.lit[ti].cells[litState[si]];
                    uint stored = cell.symbol;
                    if (litIdx + 4 < nLit)
                    {
                        uint bits;
                        if (!litRd.readBits(cell.nbBits, bits))
                            return corrupt("truncated zph literal stream");
                        litState[si] = cell.newState + bits;
                    }
                }
                static if (sub)
                    stored += refByte;
                buf[o++] = cast(ubyte) stored;
                litIdx++;
            }
            return noError;
        }
    }

    if (b.nSeq > 0)
    {
        auto sr = ZstdBackBitReader.create(b.seqStream);
        if (!sr.ok)
            return corrupt("bad zph sequence stream");
        auto seqRd = sr.value;
        uint llS, ofS, mlS, alS;
        if (!seqRd.readBits(t.ll.log, llS) || !seqRd.readBits(t.of[0].log, ofS)
            || !seqRd.readBits(t.ml[0].log, mlS)
            || (b.hasAlign && !seqRd.readBits(t.al.log, alS)))
            return corrupt("truncated zph sequence stream");
        foreach (i; 0 .. b.nSeq)
        {
            const cL = t.ll.cells[llS];
            const llC = cL.symbol;
            uint llx, mlx, ofx;
            if (!seqRd.readBits(lenBitsTable[llC], llx))
                return corrupt("truncated zph sequence stream");
            const litLen = lenBaseTable[llC] + llx;
            const mt = b.mlCtx ? cast(uint)(base + o + litLen) & 3 : 0;
            const cM = t.ml[mt].cells[mlS];
            const mlC = cM.symbol;
            if (!seqRd.readBits(mlBitsTable[mlC], mlx))
                return corrupt("truncated zph sequence stream");
            const cO = t.of[b.ofCtx ? zphOfBucket(mlC) : 0].cells[ofS];
            const ofC = cO.symbol;
            const eb = offBitsTable[ofC];
            if (b.hasAlign && eb >= 4)
            {
                const cA = t.al.cells[alS];
                uint hi, x;
                if (!seqRd.readBits(eb - 4, hi) || !seqRd.readBits(cA.nbBits, x))
                    return corrupt("truncated zph sequence stream");
                ofx = (hi << 4) | cA.symbol;
                alS = cA.newState + x;
            }
            else if (!seqRd.readBits(eb, ofx))
                return corrupt("truncated zph sequence stream");
            if (i + 1 < b.nSeq)
            {
                uint x;
                if (!seqRd.readBits(cL.nbBits, x))
                    return corrupt("truncated zph sequence stream");
                llS = cL.newState + x;
                if (!seqRd.readBits(cM.nbBits, x))
                    return corrupt("truncated zph sequence stream");
                mlS = cM.newState + x;
                if (!seqRd.readBits(cO.nbBits, x))
                    return corrupt("truncated zph sequence stream");
                ofS = cO.newState + x;
            }
            const matchLen = cast(size_t) mlBaseTable[mlC] + mlx + 1;

            auto e = literals(litLen);
            if (!e.ok)
                return e;

            uint offset;
            if (ofC < 4)
            {
                offset = reps[ofC];
                foreach_reverse (k; 1 .. ofC + 1)
                    reps[k] = reps[k - 1];
                reps[0] = offset;
            }
            else
            {
                offset = offBaseTable[ofC] + ofx;
                reps[3] = reps[2];
                reps[2] = reps[1];
                reps[1] = reps[0];
                reps[0] = offset;
            }
            if (offset > base + o || offset > window)
                return corrupt("zph match offset out of range");
            if (matchLen > end - o)
                return corrupt("zph match exceeds the block");
            copyMatch(buf, o, offset, matchLen);
            o += matchLen;
        }
        if (!seqRd.isFinished() || alS != 0)
            return corrupt("unconsumed bits in zph sequence stream");
    }
    auto e = literals(nLit - litIdx);
    if (!e.ok)
        return e;
    static if (coding == 2)
        if (!litRd.isFinished())
            return corrupt("unconsumed bits in zph literal stream");
    if (o != end)
        return corrupt("zph block size mismatch");
    return noError;
}

/// Append `len` bytes found `offset` back from `pos`; the regions may
/// overlap, in which case the last `offset` bytes repeat.
private void copyMatch(scope ubyte[] dst, size_t pos, size_t offset,
    size_t len) pure nothrow @nogc
{
    const from = pos - offset;
    if (len <= 16)
    {
        foreach (k; 0 .. len)
            dst[pos + k] = dst[from + k];
        return;
    }
    if (offset == 1)
    {
        dst[pos .. pos + len] = dst[from];
        return;
    }
    // Each step copies everything produced since `from`, doubling the
    // repeated region without overlapping the target.
    size_t done = 0;
    while (done < len)
    {
        const span = offset + done;
        const step = len - done < span ? len - done : span;
        dst[pos + done .. pos + done + step] = dst[from .. from + step];
        done += step;
    }
}

/// Walk the frames and block headers of `src` without decoding.
Result!ZphInfo zphInspect(scope const(ubyte)[] src) @safe
{
    ZphInfo info;
    size_t at = 0;
    if (src.length == 0)
        return failure!ZphInfo(ErrorKind.corruptInput, "empty input");
    while (at < src.length)
    {
        if (src.length - at >= 4 && src[at .. at + 4] == zphSkipMagic[])
        {
            const skipErr = skipZphFrame(src, at);
            if (!skipErr.ok)
                return failure!ZphInfo(skipErr.kind, skipErr.message);
            continue;
        }
        if (src.length - at >= 5 && src[at .. at + 4] == zphMagic[]
            && src[at + 4] == zphV2Version)
        {
            ZphV2InspectResult v2Info;
            const e2 = zphV2InspectFrame(src, at, v2Info);
            if (!e2.ok)
                return failure!ZphInfo(e2.kind, e2.message);
            info.frames++;
            info.blocks += v2Info.blocks;
            info.rawBlocks += v2Info.rawBlocks;
            info.rleBlocks += v2Info.rleBlocks;
            if (v2Info.hasChecksum)
                info.checksums++;
            if (v2Info.windowLog > info.maxWindowLog)
                info.maxWindowLog = v2Info.windowLog;
            if (v2Info.contentSize > ulong.max - info.contentSize)
                return failure!ZphInfo(ErrorKind.corruptInput,
                    "zph inspect contentSize overflow");
            info.contentSize += v2Info.contentSize;
            continue;
        }
        FrameHeader h;
        const e = parseHeader(src, at, zphMaxWindowLog, h);
        if (!e.ok)
            return failure!ZphInfo(e.kind, e.message);
        info.frames++;
        if (h.windowLog > info.maxWindowLog)
            info.maxWindowLog = h.windowLog;
        ulong produced = 0;
        while (produced < h.contentSize)
        {
            if (at >= src.length)
                return failure!ZphInfo(ErrorKind.corruptInput,
                    "truncated zph frame");
            const bh = src[at++];
            ulong size, skip;
            if (bh > 2 || !getVarint(src, at, size) || size == 0
                || size > zphBlockMax || size > h.contentSize - produced)
                return failure!ZphInfo(ErrorKind.corruptInput,
                    "bad zph block header");
            if (bh == ZphBlock.raw)
            {
                skip = size;
                info.rawBlocks++;
            }
            else if (bh == ZphBlock.rle)
            {
                skip = 1;
                info.rleBlocks++;
            }
            else if (!getVarint(src, at, skip))
                return failure!ZphInfo(ErrorKind.corruptInput,
                    "bad zph block header");
            if (skip > src.length - at)
                return failure!ZphInfo(ErrorKind.corruptInput,
                    "truncated zph block");
            at += cast(size_t) skip;
            produced += size;
            info.blocks++;
        }
        if (h.checksum)
        {
            if (src.length - at < 8)
                return failure!ZphInfo(ErrorKind.corruptInput,
                    "zph checksum missing");
            at += 8;
            info.checksums++;
        }
        info.contentSize += h.contentSize;
    }
    return success(info);
}

@safe unittest
{
    // Hand-made frame: one raw block, one RLE block, checksum.
    import zipd.compressor.xxhash : xxh64;

    const content = cast(const(ubyte)[]) "hello zzzz";
    ubyte[] f = zphMagic.dup;
    f ~= [zphVersion, zphFlagChecksum, ubyte(10), ubyte(10), ZphBlock.raw,
        ubyte(6)];
    f ~= cast(const(ubyte)[]) "hello ";
    f ~= [ZphBlock.rle, ubyte(4), ubyte('z')];
    const h = xxh64(content);
    foreach (i; 0 .. 8)
        f ~= cast(ubyte)(h >> (8 * i));
    auto outp = new ubyte[64];
    auto r = zphDecode(f, outp);
    assert(r.ok && r.value.produced == 10 && outp[0 .. 10] == content);
    auto info = zphInspect(f);
    assert(info.ok && info.value.blocks == 2 && info.value.rleBlocks == 1);

    f[$ - 1] ^= 1;
    assert(zphDecode(f, outp).error.kind == ErrorKind.checksum);
    f[$ - 1] ^= 1;
    assert(zphDecode(f, outp[0 .. 5]).error.kind == ErrorKind.internal);
    // Truncations never succeed.
    foreach (n; 1 .. f.length)
        assert(!zphDecode(f[0 .. n], outp).ok);
}
