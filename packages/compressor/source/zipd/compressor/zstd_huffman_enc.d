/**
 * ZSTD Huffman literal encoder (RFC 8878 §4.2).
 *
 * Builds a length-limited (11-bit) canonical code, serializes the tree
 * description (direct nibbles or FSE-compressed weights, whichever is
 * smaller) and encodes backward bitstreams.
 */
module zipd.compressor.zstd_huffman_enc;

import zipd.compressor.errors : Result, ErrorKind, success, failure;
import zipd.compressor.zstd_bitstream : ZstdBackBitWriter;
import zipd.compressor.zstd_fse_enc;
import zipd.compressor.zstd_huffman : maxHuffmanBits;

@safe:

/// Encoding side of a Huffman table.
struct HuffmanEncTable
{
    ubyte[256]  len;
    ushort[256] code;
    ubyte[256]  weight;
    uint maxBits;
    /// Highest symbol present; its weight is implicit in the description.
    uint lastSymbol;
}

/// Plain Huffman code lengths for `cnt`. Returns the longest length, or
/// 0 if fewer than two symbols are present.
private uint computeLengths(scope const(uint)[] cnt, ref ubyte[256] len)
    pure nothrow @nogc
{
    ubyte[256] sym;
    uint present = 0;
    len[] = 0;
    foreach (s; 0 .. 256)
        if (cnt[s] != 0)
            sym[present++] = cast(ubyte) s;
    if (present < 2)
        return 0;

    // Shell sort by count, then symbol: deterministic and allocation-free.
    static immutable uint[6] gaps = [132, 57, 23, 10, 4, 1];
    foreach (gap; gaps)
        for (uint i = gap; i < present; i++)
        {
            const x = sym[i];
            uint k = i;
            while (k >= gap && (cnt[sym[k - gap]] > cnt[x]
                || (cnt[sym[k - gap]] == cnt[x] && sym[k - gap] > x)))
            {
                sym[k] = sym[k - gap];
                k -= gap;
            }
            sym[k] = x;
        }

    // Two queues: sorted leaves, and parents, which are created in
    // ascending order of weight. Node ids: leaves first, then parents.
    uint[511] w;
    ushort[511] parent;
    foreach (i; 0 .. present)
        w[i] = cnt[sym[i]];
    uint leaf = 0, node = present, total = present;
    const nodes = 2 * present - 1;
    uint take() pure nothrow @nogc @safe
    {
        if (leaf < present && (node >= total || w[leaf] <= w[node]))
            return leaf++;
        return node++;
    }
    while (total < nodes)
    {
        const a = take();
        const b = take();
        w[total] = w[a] + w[b];
        parent[a] = cast(ushort) total;
        parent[b] = cast(ushort) total;
        total++;
    }

    // Parents always have higher ids than their children.
    ubyte[511] depth;
    uint maxLen = 0;
    foreach_reverse (i; 0 .. nodes - 1)
    {
        depth[i] = cast(ubyte)(depth[parent[i]] + 1);
        if (i < present)
        {
            len[sym[i]] = depth[i];
            if (depth[i] > maxLen)
                maxLen = depth[i];
        }
    }
    return maxLen;
}

/// Build the encoding table from a 256-entry histogram. Returns false if
/// fewer than two symbols are present.
bool buildHuffmanEncTable(ref HuffmanEncTable t, scope const(uint)[] hist)
    pure nothrow @nogc
{
    uint[256] cnt;
    cnt[] = hist[0 .. 256];
    uint maxLen;
    while (true)
    {
        maxLen = computeLengths(cnt[], t.len);
        if (maxLen == 0)
            return false;
        if (maxLen <= maxHuffmanBits)
            break;
        // Flatten the distribution until the code fits in 11 bits.
        foreach (ref c; cnt)
            if (c != 0)
                c = (c + 1) >> 1;
    }
    t.maxBits = maxLen;
    t.lastSymbol = 0;
    foreach (s; 0 .. 256)
    {
        t.weight[s] = t.len[s] == 0 ? 0 : cast(ubyte)(maxLen + 1 - t.len[s]);
        if (t.len[s] != 0)
            t.lastSymbol = s;
    }
    // Canonical assignment, mirroring the decoder's table layout:
    // weight ascending, then symbol ascending.
    uint pos = 0;
    foreach (w; 1 .. maxLen + 1)
        foreach (s; 0 .. 256)
            if (t.weight[s] == w)
            {
                t.code[s] = cast(ushort)(pos >> (maxLen - t.len[s]));
                pos += 1u << (w - 1);
            }
    return true;
}

/// Serialize the tree description. Returns bytes written.
Result!size_t writeHuffmanTreeDescription(ref const HuffmanEncTable t,
    scope ubyte[] dst) pure nothrow @nogc
{
    const n = t.lastSymbol; // explicit weights are weight[0 .. n]
    size_t directSize = n <= 128 ? 1 + (n + 1) / 2 : size_t.max;

    // Try FSE-compressed weights.
    ubyte[256] fseBuf;
    size_t fseSize = size_t.max;
    if (n >= 2)
    {
        uint[16] hist;
        uint maxW = 0;
        foreach (i; 0 .. n)
        {
            hist[t.weight[i]]++;
            if (t.weight[i] > maxW)
                maxW = t.weight[i];
        }
        uint distinct = 0;
        foreach (c; hist)
            if (c != 0)
                distinct++;
        if (distinct > 1)
        {
            const tl = optimalTableLog(6, n, maxW);
            short[16] norm;
            FseCTable ct;
            if (normalizeCounts(hist[], maxW + 1, n, tl, norm[]).ok
                && buildFseCTable(ct, norm[], maxW + 1, tl).ok)
            {
                auto h = writeFseTableDescription(norm[], maxW + 1, tl, fseBuf[]);
                if (h.ok)
                {
                    ubyte[256] stream;
                    auto s = fseEncodeInterleaved(t.weight[0 .. n], ct, stream[]);
                    if (s.ok && h.value + s.value < 128
                        && h.value + s.value + h.value < fseBuf.length)
                    {
                        // Append the stream after the table description.
                        fseBuf[h.value .. h.value + s.value] = stream[0 .. s.value];
                        fseSize = 1 + h.value + s.value;
                    }
                }
            }
        }
    }

    if (fseSize < directSize)
    {
        if (dst.length < fseSize)
            return failure!size_t(ErrorKind.internal, "tree buffer too small");
        dst[0] = cast(ubyte)(fseSize - 1);
        dst[1 .. fseSize] = fseBuf[0 .. fseSize - 1];
        return success(fseSize);
    }
    if (directSize == size_t.max)
        return failure!size_t(ErrorKind.internal,
            "Huffman tree not representable");
    if (dst.length < directSize)
        return failure!size_t(ErrorKind.internal, "tree buffer too small");
    dst[0] = cast(ubyte)(127 + n);
    foreach (i; 0 .. (n + 1) / 2)
    {
        const hi = t.weight[2 * i];
        const lo = 2 * i + 1 < n ? t.weight[2 * i + 1] : 0;
        dst[1 + i] = cast(ubyte)((hi << 4) | lo);
    }
    return success(directSize);
}

/// Encode `src` as one backward bitstream.
Result!size_t huffEncodeStream(ref const HuffmanEncTable t,
    scope const(ubyte)[] src, scope ubyte[] dst) pure nothrow @nogc
{
    auto w = ZstdBackBitWriter(dst);
    foreach_reverse (b; src)
        w.writeBits(t.code[b], t.len[b]);
    return w.finish();
}

@safe unittest
{
    import zipd.compressor.zstd_huffman;

    static void check(const(ubyte)[] text) @safe
    {
        uint[256] hist;
        foreach (b; text)
            hist[b]++;
        HuffmanEncTable et;
        assert(buildHuffmanEncTable(et, hist[]));
        assert(et.maxBits <= 11);

        ubyte[300] desc;
        auto dw = writeHuffmanTreeDescription(et, desc[]);
        assert(dw.ok);
        HuffmanTable dt;
        auto dr = readHuffmanTreeDescription(desc[0 .. dw.value], dt);
        assert(dr.ok && dr.value == dw.value);
        assert(dt.maxBits == et.maxBits);

        auto buf = new ubyte[text.length * 2 + 16];
        auto es = huffEncodeStream(et, text, buf);
        assert(es.ok);
        auto outp = new ubyte[text.length];
        assert(huffDecodeStream(buf[0 .. es.value], dt, outp).ok);
        assert(outp == text);
    }

    check(cast(const(ubyte)[]) "abracadabra alakazam, the quick brown fox");
    check(cast(const(ubyte)[]) "aab");
    auto many = new ubyte[5000];
    foreach (i, ref b; many)
        b = cast(ubyte)((i * i + i / 3) % 200); // symbols above 128: FSE path
    check(many);
    auto skew = new ubyte[20_000];
    foreach (i, ref b; skew)
        b = cast(ubyte)(i % 97 == 0 ? (i / 97) % 256 : 'e');
    check(skew);
}

@safe unittest
{
    // Length limiting on a heavily skewed (Fibonacci-like) histogram.
    import zipd.compressor.zstd_huffman;
    uint[256] hist;
    uint a = 1, b = 1;
    foreach (i; 0 .. 30)
    {
        hist[i] = a;
        const c = a + b;
        a = b;
        b = c;
    }
    HuffmanEncTable et;
    assert(buildHuffmanEncTable(et, hist[]));
    assert(et.maxBits <= 11);
    ubyte[300] desc;
    auto dw = writeHuffmanTreeDescription(et, desc[]);
    assert(dw.ok);
    HuffmanTable dt;
    assert(readHuffmanTreeDescription(desc[0 .. dw.value], dt).ok);
}
