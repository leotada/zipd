/**
 * DEFLATE decoder.
 *
 * Supports all three block types defined by RFC 1951:
 *   BTYPE=00  stored
 *   BTYPE=01  fixed Huffman
 *   BTYPE=10  dynamic Huffman
 *
 * The decoder is bit-buffered LSB-first via `BitReader`.
 * `deflateDecode` writes the inflated stream into a caller-provided
 * slice; if the slice fills before the BFINAL block ends, decoding
 * fails with `ErrorKind.internal` (caller must retry with a larger
 * buffer). `deflateDecodeToSink` hands the output to a delegate and
 * keeps only the 32 KiB window, so the output size is unbounded.
 *
 * The fixed-Huffman tables are built at compile time.
 */
module zipd.compressor.deflate_dec;

import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, success, failure;
import zipd.compressor.bitreader : BitReader;
import zipd.compressor.huffman :
    HuffmanDecoder, buildHuffman, decodeError, maxCodeBits;
import zipd.compressor.deflate_tables;

@safe:

/// Result of a DEFLATE decode operation.
struct DeflateDecoded
{
    /// Bytes consumed from the input slice.
    size_t consumed;
    /// Bytes produced.
    ulong produced;
}

/// Receives decoded bytes; returns false to abort with an I/O error.
alias DeflateSink = bool delegate(scope const(ubyte)[]) @safe;

/// Farthest distance a DEFLATE match may reach back.
private enum size_t deflateWindow = 32 * 1024;

/// Output over a caller-provided slice.
private struct SliceOut
{
    ubyte[] buf;
    size_t pos;

    enum ErrorInfo fullError = ErrorInfo(ErrorKind.internal,
        "decode output buffer overflow");

    /// True if `n` more bytes fit at `pos`.
    bool prepare(size_t n) const pure nothrow @nogc scope
    {
        return buf.length - pos >= n;
    }

    ulong total() const pure nothrow @nogc scope
    {
        return pos;
    }
}

/// Output that keeps the last 32 KiB and flushes the rest to a sink.
private struct WindowOut
{
    ubyte[] buf;
    size_t pos;
    private size_t flushed;
    private ulong done;
    private DeflateSink sink;

    enum ErrorInfo fullError = ErrorInfo(ErrorKind.io, "write failed");

    bool flush() scope
    {
        const ok = pos == flushed || sink(buf[flushed .. pos]);
        done += pos - flushed;
        flushed = pos;
        return ok;
    }

    /// Make room for `n` (at most 64 KiB) more bytes.
    bool prepare(size_t n) scope
    {
        if (buf.length - pos >= n)
            return true;
        if (!flush())
            return false;
        // The buffer is much larger than twice the window, so the two
        // slices never overlap.
        if (pos > deflateWindow)
        {
            buf[0 .. deflateWindow] = buf[pos - deflateWindow .. pos];
            pos = flushed = deflateWindow;
        }
        return buf.length - pos >= n;
    }

    ulong total() const pure nothrow @nogc scope
    {
        return done + (pos - flushed);
    }
}

/// Decode a complete DEFLATE bitstream from `input` into `output`.
/// Returns the number of bytes consumed from `input` and produced
/// into `output`.
Result!DeflateDecoded deflateDecode(scope const(ubyte)[] input,
                                    scope ubyte[] output) nothrow @safe
{
    scope SliceOut o;
    o.buf = output;
    return decodeStream(input, o);
}

/// Decode a complete DEFLATE bitstream from `input`, passing the output
/// to `sink` in order.
Result!DeflateDecoded deflateDecodeToSink(scope const(ubyte)[] input,
                                          scope DeflateSink sink) @safe
{
    scope WindowOut o;
    o.buf = new ubyte[256 * 1024];
    o.sink = sink;
    auto r = decodeStream(input, o);
    if (r.ok && !o.flush())
        return failure!DeflateDecoded(ErrorKind.io, "write failed");
    return r;
}

private Result!DeflateDecoded decodeStream(Out)(scope const(ubyte)[] input,
    ref scope Out o)
{
    auto br = BitReader(input);

    while (true)
    {
        uint hdr;
        if (!br.readBits(3, hdr))
            return failure!DeflateDecoded(ErrorKind.corruptInput,
                "deflate header truncated");
        const bool bfinal = (hdr & 1) != 0;
        const uint  btype  = (hdr >> 1) & 0b11;

        if (btype == 0b00)
        {
            auto r = decodeStored(br, o);
            if (!r.ok)
                return failure!DeflateDecoded(r.error.kind, r.error.message);
        }
        else if (btype == 0b01)
        {
            auto fix = fixedTables();
            auto r = decodeHuffman(br, o,
                fix.litlen, fix.dist);
            if (!r.ok)
                return failure!DeflateDecoded(r.error.kind, r.error.message);
        }
        else if (btype == 0b10)
        {
            auto r = decodeDynamic(br, o);
            if (!r.ok)
                return failure!DeflateDecoded(r.error.kind, r.error.message);
        }
        else
        {
            return failure!DeflateDecoded(ErrorKind.corruptInput,
                "reserved DEFLATE block type");
        }

        if (bfinal)
            break;
    }

    return success(DeflateDecoded(br.bytesConsumed, o.total));
}

// ---------------------------------------------------------------- //
// Block decoders

private struct Unit { }

private Result!Unit decodeStored(Out)(scope ref BitReader br,
                                      ref scope Out o)
{
    br.alignToByte();
    ubyte[4] hdr;
    if (!br.readBytes(hdr[]))
        return failure!Unit(ErrorKind.corruptInput,
            "stored block header truncated");
    const uint len  = cast(uint) hdr[0] | (cast(uint) hdr[1] << 8);
    const uint nlen = cast(uint) hdr[2] | (cast(uint) hdr[3] << 8);
    if ((len ^ nlen) != 0xFFFF)
        return failure!Unit(ErrorKind.corruptInput,
            "stored block LEN/NLEN mismatch");
    if (!o.prepare(len))
        return failure!Unit(Out.fullError.kind, Out.fullError.message);
    if (!br.readBytes(o.buf[o.pos .. o.pos + len]))
        return failure!Unit(ErrorKind.corruptInput,
            "stored block payload truncated");
    o.pos += len;
    return success(Unit.init);
}

private Result!Unit decodeHuffman(Out)(scope ref BitReader br,
                                       ref scope Out o,
                                       scope ref const HuffmanDecoder litlen,
                                       scope ref const HuffmanDecoder dist)
{
    while (true)
    {
        const sym = litlen.decodeSymbol(br);
        if (sym < 0)
            return failure!Unit(ErrorKind.corruptInput,
                "litlen decode failed");
        if (sym < 256)
        {
            if (!o.prepare(1))
                return failure!Unit(Out.fullError.kind, Out.fullError.message);
            o.buf[o.pos++] = cast(ubyte) sym;
            continue;
        }
        if (sym == endOfBlock)
            return success(Unit.init);
        // sym in 257..285
        const uint lcode = cast(uint) sym - 257;
        if (lcode >= numLengthCodes)
            return failure!Unit(ErrorKind.corruptInput,
                "invalid length code");
        uint extra = 0;
        const uint lExtraBits = lengthExtraBits[lcode];
        if (lExtraBits != 0 && !br.readBits(lExtraBits, extra))
            return failure!Unit(ErrorKind.corruptInput,
                "length extra bits truncated");
        const uint matchLen = lengthBase[lcode] + extra;

        const dsym = dist.decodeSymbol(br);
        if (dsym < 0 || dsym >= cast(int) numDistanceCodes)
            return failure!Unit(ErrorKind.corruptInput,
                "distance code invalid");
        uint dExtra = 0;
        const uint dExtraBits = distanceExtraBits[dsym];
        if (dExtraBits != 0 && !br.readBits(dExtraBits, dExtra))
            return failure!Unit(ErrorKind.corruptInput,
                "distance extra bits truncated");
        const uint matchDist = distanceBase[dsym] + dExtra;

        if (matchDist == 0 || matchDist > o.pos)
            return failure!Unit(ErrorKind.corruptInput,
                "distance points before output start");
        if (!o.prepare(matchLen))
            return failure!Unit(Out.fullError.kind, Out.fullError.message);

        // LZ77 copy with possible overlap. If length > distance, copy
        // byte-by-byte so the source slides as we write.
        const size_t srcStart = o.pos - matchDist;
        if (matchLen <= matchDist)
        {
            o.buf[o.pos .. o.pos + matchLen]
                = o.buf[srcStart .. srcStart + matchLen];
        }
        else
        {
            foreach (i; 0 .. matchLen)
                o.buf[o.pos + i] = o.buf[srcStart + i];
        }
        o.pos += matchLen;
    }
}

private Result!Unit decodeDynamic(Out)(scope ref BitReader br,
                                       ref scope Out o)
{
    uint hlit, hdist, hclen;
    if (!br.readBits(5, hlit) || !br.readBits(5, hdist)
        || !br.readBits(4, hclen))
        return failure!Unit(ErrorKind.corruptInput,
            "dynamic header truncated");
    const uint nLit  = hlit  + 257;
    const uint nDist = hdist + 1;
    const uint nCL   = hclen + 4;
    if (nLit > 286 || nDist > 30)
        return failure!Unit(ErrorKind.corruptInput,
            "dynamic alphabet sizes out of range");

    // Read code-length-code lengths in their permuted order.
    ubyte[19] clLengths;
    foreach (i; 0 .. nCL)
    {
        uint v;
        if (!br.readBits(3, v))
            return failure!Unit(ErrorKind.corruptInput,
                "code-length code lengths truncated");
        clLengths[codeLengthOrder[i]] = cast(ubyte) v;
    }

    ushort[19] clSyms;
    auto clBuild = buildHuffman(clLengths[]);
    if (!clBuild.ok)
        return failure!Unit(clBuild.error.kind, clBuild.error.message);
    const HuffmanDecoder clDec = clBuild.value;

    // Decode the combined code-length sequence for litlen + dist.
    ubyte[286 + 30] combined;
    const uint total = nLit + nDist;
    uint i = 0;
    while (i < total)
    {
        const sym = clDec.decodeSymbol(br);
        if (sym < 0)
            return failure!Unit(ErrorKind.corruptInput,
                "code-length decode failed");
        if (sym < 16)
        {
            combined[i++] = cast(ubyte) sym;
        }
        else if (sym == 16)
        {
            uint extra;
            if (!br.readBits(2, extra))
                return failure!Unit(ErrorKind.corruptInput,
                    "code-length extra bits truncated");
            const uint repeat = 3 + extra;
            if (i == 0 || i + repeat > total)
                return failure!Unit(ErrorKind.corruptInput,
                    "code-length repeat out of range");
            const ubyte prev = combined[i - 1];
            foreach (_; 0 .. repeat)
                combined[i++] = prev;
        }
        else if (sym == 17)
        {
            uint extra;
            if (!br.readBits(3, extra))
                return failure!Unit(ErrorKind.corruptInput,
                    "code-length extra bits truncated");
            const uint repeat = 3 + extra;
            if (i + repeat > total)
                return failure!Unit(ErrorKind.corruptInput,
                    "code-length repeat out of range");
            foreach (_; 0 .. repeat)
                combined[i++] = 0;
        }
        else if (sym == 18)
        {
            uint extra;
            if (!br.readBits(7, extra))
                return failure!Unit(ErrorKind.corruptInput,
                    "code-length extra bits truncated");
            const uint repeat = 11 + extra;
            if (i + repeat > total)
                return failure!Unit(ErrorKind.corruptInput,
                    "code-length repeat out of range");
            foreach (_; 0 .. repeat)
                combined[i++] = 0;
        }
        else
        {
            return failure!Unit(ErrorKind.corruptInput,
                "invalid code-length symbol");
        }
    }

    ushort[286] litlenSyms;
    auto litBuild = buildHuffman(combined[0 .. nLit]);
    if (!litBuild.ok)
        return failure!Unit(litBuild.error.kind, litBuild.error.message);

    ushort[30] distSyms;
    auto distBuild = buildHuffman(combined[nLit .. nLit + nDist]);
    if (!distBuild.ok)
        return failure!Unit(distBuild.error.kind, distBuild.error.message);

    return decodeHuffman(br, o, litBuild.value, distBuild.value);
}

// ---------------------------------------------------------------- //
// Fixed-Huffman tables, built at compile time via CTFE.

private immutable HuffmanDecoder fixedLitLenDecoder = () {
    auto r = buildHuffman(fixedLitLenLengths[]);
    assert(r.ok, "fixed litlen Huffman build failed at CTFE");
    return r.value;
}();
private immutable HuffmanDecoder fixedDistDecoder = () {
    auto r = buildHuffman(fixedDistLengths[]);
    assert(r.ok, "fixed dist Huffman build failed at CTFE");
    return r.value;
}();

private struct FixedTables
{
    HuffmanDecoder litlen;
    HuffmanDecoder dist;
}

private FixedTables fixedTables() pure nothrow @nogc @safe
{
    return FixedTables(fixedLitLenDecoder, fixedDistDecoder);
}


// ---------------------------------------------------------------- //
// Tests

@safe unittest
{
    // Empty stored stream → empty output.
    immutable ubyte[] empty = [0x01, 0x00, 0x00, 0xFF, 0xFF];
    ubyte[16] outBuf;
    auto r = deflateDecode(empty, outBuf[]);
    assert(r.ok);
    assert(r.value.consumed == 5);
    assert(r.value.produced == 0);
}

@safe unittest
{
    import zipd.compressor.deflate_enc : storeEncode, storeEncodeBound;
    immutable ubyte[] data = [10, 20, 30, 40, 50];
    auto enc = new ubyte[storeEncodeBound(data.length)];
    auto e = storeEncode(data, enc);
    assert(e.ok);
    auto dec = new ubyte[data.length];
    auto d = deflateDecode(enc[0 .. e.value], dec);
    assert(d.ok);
    assert(d.value.produced == data.length);
    assert(dec == data);
}

@safe unittest
{
    // Empty fixed-Huffman block: BFINAL=1, BTYPE=01, then EOB (sym 256 =
    // 7-bit code 0000000). Bits LSB-first: 1, 1, 0, then 0000000.
    // Packed: byte0=0b00000011, byte1=0b00000000.
    immutable ubyte[] block = [0x03, 0x00];
    ubyte[16] outBuf;
    auto r = deflateDecode(block, outBuf[]);
    assert(r.ok);
    assert(r.value.produced == 0);
}

@safe unittest
{
    // The sliding window produces the same bytes as the one-shot decoder
    // on output far larger than its buffer.
    import zipd.compressor.deflate_enc_huffman : deflateEncode,
        deflateEncodeBound;

    auto data = new ubyte[1_500_000];
    uint seed = 5;
    foreach (i, ref b; data)
    {
        seed = seed * 1664525 + 1013904223;
        b = (seed >> 28) == 0 ? cast(ubyte)(seed >> 16)
            : cast(ubyte)("sliding window "[i % 15]);
    }
    auto enc = new ubyte[deflateEncodeBound(data.length)];
    auto e = deflateEncode(data, enc, 6);
    assert(e.ok);
    size_t at = 0;
    auto r = deflateDecodeToSink(enc[0 .. e.value], (scope const(ubyte)[] p) {
        assert(p == data[at .. at + p.length]);
        at += p.length;
        return true;
    });
    assert(r.ok && r.value.produced == data.length && at == data.length);
    assert(r.value.consumed == e.value);
    assert(deflateDecodeToSink(enc[0 .. e.value],
        (scope const(ubyte)[]) => false).error.kind == ErrorKind.io);
}
