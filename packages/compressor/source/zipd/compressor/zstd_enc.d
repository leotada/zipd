/**
 * ZSTD frame encoder.
 *
 * Emits a single RFC 8878 frame with a declared content size and an
 * XXH64 content checksum. Blocks (<= 128 KiB) are encoded as RLE, raw, or
 * compressed (Huffman literals + FSE-coded sequences). Each block picks
 * the cheapest of predefined, RLE, per-block and repeated FSE tables,
 * and may reuse the previous Huffman tree (treeless literals).
 */
module zipd.compressor.zstd_enc;

import core.bitop : bsr;

import zipd.compressor.errors : Result, ErrorKind, success, failure;
import zipd.compressor.xxhash : xxh64Low32;
import zipd.compressor.zstd_bitstream : ZstdBackBitWriter;
import zipd.compressor.zstd_fse_enc;
import zipd.compressor.zstd_frame;
import zipd.compressor.zstd_huffman_enc;
import zipd.compressor.zstd_lz;
import zipd.compressor.zstd_sequences;
import zipd.compressor.zstd_tables;

@safe:

/// Worst-case output size for `inputLen` bytes.
size_t zstdEncodeBound(size_t inputLen) pure nothrow @nogc
{
    const blocks = inputLen / splitChunk + 1;
    return 16 + blocks * zstdBlockHeaderSize + inputLen + zstdChecksumSize;
}

// ------------------------------------------------------------------ //
// Literals section

private size_t litSizeHeader(uint type, size_t n, scope ubyte[] o)
    pure nothrow @nogc
{
    if (n < 32)
    {
        o[0] = cast(ubyte)(type | (n << 3));
        return 1;
    }
    if (n < 4096)
    {
        o[0] = cast(ubyte)(type | (1 << 2) | ((n & 15) << 4));
        o[1] = cast(ubyte)(n >> 4);
        return 2;
    }
    o[0] = cast(ubyte)(type | (3 << 2) | ((n & 15) << 4));
    o[1] = cast(ubyte)((n >> 4) & 0xFF);
    o[2] = cast(ubyte)(n >> 12);
    return 3;
}

/// Entropy tables the decoder holds after the last emitted block.
private struct EntropyState
{
    HuffmanEncTable huff;
    bool huffValid;
    PrevTable ll, of, ml;

    void reset() pure nothrow @nogc
    {
        huffValid = ll.valid = of.valid = ml.valid = false;
    }
}

/// An FSE table available to Repeat_Mode, with the counts it came from.
private struct PrevTable
{
    bool valid;
    uint tableLog;
    short[mlSymbolCount] norm;
    FseCTable ct;
}

/// Coded size of `hist` in bits, or `ulong.max` if `t` lacks a symbol.
private ulong huffmanBits(ref const HuffmanEncTable t,
    scope ref const uint[256] hist) pure nothrow @nogc
{
    ulong bits = 0;
    foreach (s; 0 .. 256)
        if (hist[s] != 0)
        {
            if (t.len[s] == 0)
                return ulong.max;
            bits += cast(ulong) hist[s] * t.len[s];
        }
    return bits;
}

/// Try a Huffman-compressed literals section, reusing the tree in `es`
/// when that is cheaper. Returns its size, or 0 if it does not fit or is
/// not representable.
private size_t tryHuffmanLiterals(scope const(ubyte)[] lits, scope ubyte[] o,
    scope ubyte[] tmp, ref EntropyState es) pure nothrow @nogc
{
    const n = lits.length;
    uint[256] hist;
    foreach (b; lits)
        hist[b]++;

    const prevBits = es.huffValid ? huffmanBits(es.huff, hist) : ulong.max;
    HuffmanEncTable fresh;
    ubyte[300] tree;
    size_t treeLen = 0;
    ulong freshBits = ulong.max;
    if (n >= 32 && buildHuffmanEncTable(fresh, hist[]))
    {
        auto tr = writeHuffmanTreeDescription(fresh, tree[]);
        if (tr.ok)
        {
            treeLen = tr.value;
            freshBits = huffmanBits(fresh, hist) + 8 * treeLen;
        }
    }
    if (prevBits == ulong.max && freshBits == ulong.max)
        return 0;
    const treeless = prevBits <= freshBits;
    const estimate = (treeless ? prevBits : freshBits) / 8;
    if (estimate >= n)
        return 0;
    if (treeless)
        treeLen = 0;
    else
        es.huff = fresh;

    // One stream saves the jump table; it can describe up to 1023 bytes.
    const four = n >= 1024 || (n >= 256 && !treeless);
    size_t streamBytes = 0;
    size_t[3] sz;
    if (!four)
    {
        auto e = huffEncodeStream(es.huff, lits, tmp);
        if (!e.ok)
            return 0;
        streamBytes = e.value;
    }
    else
    {
        const seg = (n + 3) / 4;
        size_t off = 0;
        foreach (k; 0 .. 4)
        {
            const lo = k * seg;
            const hi = k == 3 ? n : (k + 1) * seg;
            auto e = huffEncodeStream(es.huff, lits[lo .. hi], tmp[off .. $]);
            if (!e.ok)
                return 0;
            if (k < 3)
            {
                if (e.value > 0xFFFF)
                    return 0;
                sz[k] = e.value;
            }
            off += e.value;
        }
        streamBytes = off;
    }

    const comp = treeLen + (four ? 6 : 0) + streamBytes;
    uint fmt, nbits;
    size_t hdr;
    if (!four)
    {
        fmt = 0; nbits = 10; hdr = 3;
    }
    else if (n <= 1023 && comp <= 1023)
    {
        fmt = 1; nbits = 10; hdr = 3;
    }
    else if (n <= 16383 && comp <= 16383)
    {
        fmt = 2; nbits = 14; hdr = 4;
    }
    else
    {
        fmt = 3; nbits = 18; hdr = 5;
    }
    if (n >= (1UL << nbits) || comp >= (1UL << nbits))
        return 0;
    if (o.length < hdr + comp)
        return 0;

    const ulong v = (treeless ? 3 : 2) | (fmt << 2) | (cast(ulong) n << 4)
        | (cast(ulong) comp << (4 + nbits));
    foreach (i; 0 .. hdr)
        o[i] = cast(ubyte)((v >> (8 * i)) & 0xFF);
    size_t p = hdr;
    o[p .. p + treeLen] = tree[0 .. treeLen];
    p += treeLen;
    if (four)
    {
        foreach (k; 0 .. 3)
        {
            o[p++] = cast(ubyte)(sz[k] & 0xFF);
            o[p++] = cast(ubyte)(sz[k] >> 8);
        }
    }
    o[p .. p + streamBytes] = tmp[0 .. streamBytes];
    return p + streamBytes;
}

private size_t encodeLiterals(scope const(ubyte)[] lits, scope ubyte[] o,
    scope ubyte[] tmp, ref EntropyState es, ref HuffmanEncTable saved)
    pure nothrow @nogc
{
    const n = lits.length;
    if (n >= 2)
    {
        bool uniform = true;
        foreach (b; lits)
            if (b != lits[0])
            {
                uniform = false;
                break;
            }
        if (uniform)
        {
            const h = litSizeHeader(1, n, o);
            o[h] = lits[0];
            return h + 1;
        }
    }
    ubyte[4] probe;
    const rawHdr = litSizeHeader(0, n, probe[]);
    if (n >= 32 || (n >= 8 && es.huffValid))
    {
        const hadTree = es.huffValid;
        if (hadTree)
            saved = es.huff;
        const hs = tryHuffmanLiterals(lits, o, tmp, es);
        // Literals that barely shrink are faster to decode when raw.
        if (hs != 0 && hs + (n >> 6) + 2 < rawHdr + n)
        {
            es.huffValid = true;
            return hs;
        }
        if (hadTree)
            es.huff = saved;
    }
    const h = litSizeHeader(0, n, o);
    o[h .. h + n] = lits[];
    return h + n;
}

// ------------------------------------------------------------------ //
// Sequences section

private enum uint modePredefined = 0;
private enum uint modeRle = 1;
private enum uint modeFse = 2;
private enum uint modeRepeat = 3;

private struct TableChoice
{
    uint mode;
    ubyte rleSymbol;
    ubyte[300] header;
    size_t headerLen;
}

/// Cost in bits of coding `hist` with `norm`, or `inf` if a symbol is
/// missing from it.
private double tableCost(scope const(uint)[] hist, uint symCount,
    scope const(short)[] norm, uint tableLog, double inf) pure nothrow @nogc
{
    double cost = 0;
    foreach (s; 0 .. symCount)
    {
        if (hist[s] == 0)
            continue;
        if (s >= norm.length || norm[s] == 0)
            return inf;
        cost += hist[s] * (cast(double) tableLog
            - fastLog2(norm[s] < 1 ? 1 : norm[s]));
    }
    return cost;
}

private double fastLog2(uint v) pure nothrow @nogc
{
    static immutable double[256] table = [
        0.000000, 1.000000, 1.584963, 2.000000, 2.321928, 2.584963, 2.807355, 3.000000,
        3.169925, 3.321928, 3.459432, 3.584963, 3.700440, 3.807355, 3.906891, 4.000000,
        4.087463, 4.169925, 4.247928, 4.321928, 4.392317, 4.459432, 4.523562, 4.584963,
        4.643856, 4.700440, 4.754888, 4.807355, 4.857981, 4.906891, 4.954196, 5.000000,
        5.044394, 5.087463, 5.129283, 5.169925, 5.209453, 5.247928, 5.285402, 5.321928,
        5.357552, 5.392317, 5.426265, 5.459432, 5.491853, 5.523562, 5.554589, 5.584963,
        5.614710, 5.643856, 5.672425, 5.700440, 5.727920, 5.754888, 5.781360, 5.807355,
        5.832890, 5.857981, 5.882643, 5.906891, 5.930737, 5.954196, 5.977280, 6.000000,
        6.022368, 6.044394, 6.066089, 6.087463, 6.108524, 6.129283, 6.149747, 6.169925,
        6.189825, 6.209453, 6.228819, 6.247928, 6.266787, 6.285402, 6.303781, 6.321928,
        6.339850, 6.357552, 6.375039, 6.392317, 6.409391, 6.426265, 6.442943, 6.459432,
        6.475733, 6.491853, 6.507795, 6.523562, 6.539159, 6.554589, 6.569856, 6.584963,
        6.599913, 6.614710, 6.629357, 6.643856, 6.658211, 6.672425, 6.686501, 6.700440,
        6.714246, 6.727920, 6.741467, 6.754888, 6.768184, 6.781360, 6.794416, 6.807355,
        6.820179, 6.832890, 6.845490, 6.857981, 6.870365, 6.882643, 6.894818, 6.906891,
        6.918863, 6.930737, 6.942515, 6.954196, 6.965784, 6.977280, 6.988685, 7.000000,
        7.011227, 7.022368, 7.033423, 7.044394, 7.055282, 7.066089, 7.076816, 7.087463,
        7.098032, 7.108524, 7.118941, 7.129283, 7.139551, 7.149747, 7.159871, 7.169925,
        7.179909, 7.189825, 7.199672, 7.209453, 7.219169, 7.228819, 7.238405, 7.247928,
        7.257388, 7.266787, 7.276124, 7.285402, 7.294621, 7.303781, 7.312883, 7.321928,
        7.330917, 7.339850, 7.348728, 7.357552, 7.366322, 7.375039, 7.383704, 7.392317,
        7.400879, 7.409391, 7.417853, 7.426265, 7.434628, 7.442943, 7.451211, 7.459432,
        7.467606, 7.475733, 7.483816, 7.491853, 7.499846, 7.507795, 7.515700, 7.523562,
        7.531381, 7.539159, 7.546894, 7.554589, 7.562242, 7.569856, 7.577429, 7.584963,
        7.592457, 7.599913, 7.607330, 7.614710, 7.622052, 7.629357, 7.636625, 7.643856,
        7.651052, 7.658211, 7.665336, 7.672425, 7.679480, 7.686501, 7.693487, 7.700440,
        7.707359, 7.714246, 7.721099, 7.727920, 7.734710, 7.741467, 7.748193, 7.754888,
        7.761551, 7.768184, 7.774787, 7.781360, 7.787903, 7.794416, 7.800900, 7.807355,
        7.813781, 7.820179, 7.826548, 7.832890, 7.839204, 7.845490, 7.851749, 7.857981,
        7.864186, 7.870365, 7.876517, 7.882643, 7.888743, 7.894818, 7.900867, 7.906891,
        7.912889, 7.918863, 7.924813, 7.930737, 7.936638, 7.942515, 7.948367, 7.954196,
        7.960002, 7.965784, 7.971544, 7.977280, 7.982994, 7.988685, 7.994353, 8.000000
    ];
    if (v >= 1 && v <= 256)
        return table[v - 1];
    import std.math : log2;
    return log2(cast(double)(v < 1 ? 1 : v));
}

private bool chooseTable(scope const(uint)[] hist, uint symCount, size_t nSeq,
    uint maxLog, scope const(short)[] defNorm, uint defLog,
    ref PrevTable prev, ref TableChoice tc) pure nothrow @nogc
{
    uint distinct = 0, maxSym = 0;
    foreach (s; 0 .. symCount)
        if (hist[s] != 0)
        {
            distinct++;
            maxSym = s;
        }
    if (distinct == 0)
        return false;
    if (distinct == 1)
    {
        tc.mode = modeRle;
        tc.rleSymbol = cast(ubyte) maxSym;
        tc.headerLen = 0;
        makeRleCTable(prev.ct);
        prev.valid = false;
        return true;
    }

    enum double inf = 1e300;
    const predCost = tableCost(hist, symCount, defNorm, defLog, inf);
    const repCost = prev.valid
        ? tableCost(hist, symCount, prev.norm[], prev.tableLog, inf) : inf;

    double dynCost = inf;
    short[mlSymbolCount] norm;
    const tl = optimalTableLog(maxLog, nSeq, maxSym);
    size_t hlen = 0;
    if (normalizeCounts(hist, maxSym + 1, nSeq, tl, norm[]).ok)
    {
        auto hw = writeFseTableDescription(norm[], maxSym + 1, tl, tc.header[]);
        if (hw.ok)
        {
            hlen = hw.value;
            dynCost = hlen * 8 + tableCost(hist, maxSym + 1, norm[], tl, inf);
        }
    }

    if (predCost >= inf && dynCost >= inf && repCost >= inf)
        return false;
    tc.headerLen = 0;
    if (repCost < inf && repCost <= predCost && repCost <= dynCost)
    {
        tc.mode = modeRepeat;
        return true;
    }
    if (predCost <= dynCost)
    {
        tc.mode = modePredefined;
        prev.valid = false;
        return buildFseCTable(prev.ct, defNorm, cast(uint) defNorm.length,
            defLog).ok;
    }
    tc.mode = modeFse;
    tc.headerLen = hlen;
    prev.valid = true;
    prev.tableLog = tl;
    prev.norm[] = 0;
    prev.norm[0 .. maxSym + 1] = norm[0 .. maxSym + 1];
    return buildFseCTable(prev.ct, norm[], maxSym + 1, tl).ok;
}

private struct EncWorkspace
{
    ZstdSeq[] seqs;
    ubyte[] lits;
    ubyte[] llc, ofc, mlc;
    ubyte[] blk;
    ubyte[] tmp;

    void allocate()
    {
        const maxSeq = zstdBlockMaxSize / 3 + 2;
        if (seqs.length < maxSeq)
            seqs = new ZstdSeq[maxSeq];
        if (lits.length < zstdBlockMaxSize + 8)
            lits = new ubyte[zstdBlockMaxSize + 8];
        if (llc.length < maxSeq)
            llc = new ubyte[maxSeq];
        if (ofc.length < maxSeq)
            ofc = new ubyte[maxSeq];
        if (mlc.length < maxSeq)
            mlc = new ubyte[maxSeq];
        if (blk.length < 2 * zstdBlockMaxSize + 4096)
            blk = new ubyte[2 * zstdBlockMaxSize + 4096];
        if (tmp.length < 2 * zstdBlockMaxSize + 4096)
            tmp = new ubyte[2 * zstdBlockMaxSize + 4096];
    }
}

/// Reusable per-worker ZSTD encoding scratch buffers.
struct ZstdEncContext
{
    private EncWorkspace ws;
    /// Tables known to the decoder, and those of the block in progress.
    private EntropyState known, pending;
    private HuffmanEncTable savedTree;
    private uint[] headBuf;
    private uint[] chainBuf;
}

/// Write the sequences section. Returns bytes written or 0 on failure.
private size_t encodeSequences(ref EncWorkspace ws, size_t n, scope ubyte[] o,
    ref EntropyState es) pure nothrow @nogc
{
    size_t pos = 0;
    if (o.length < 8)
        return 0;
    if (n == 0)
    {
        o[0] = 0;
        return 1;
    }
    if (n < 128)
        o[pos++] = cast(ubyte) n;
    else if (n < 0x7F00)
    {
        o[pos++] = cast(ubyte)((n >> 8) + 128);
        o[pos++] = cast(ubyte)(n & 0xFF);
    }
    else
    {
        o[pos++] = 255;
        o[pos++] = cast(ubyte)((n - 0x7F00) & 0xFF);
        o[pos++] = cast(ubyte)((n - 0x7F00) >> 8);
    }

    uint[llSymbolCount] llH;
    uint[ofSymbolCount] ofH;
    uint[mlSymbolCount] mlH;
    foreach (i; 0 .. n)
    {
        const s = ws.seqs[i];
        ws.llc[i] = cast(ubyte) llCode(s.litLength);
        ws.mlc[i] = cast(ubyte) mlCode(s.matchLength);
        ws.ofc[i] = cast(ubyte) ofCode(s.offsetValue);
        llH[ws.llc[i]]++;
        mlH[ws.mlc[i]]++;
        ofH[ws.ofc[i]]++;
    }

    TableChoice llC, ofC, mlC;
    if (!chooseTable(llH[], llSymbolCount, n, maxLlAccuracyLog,
            llDefaultNorm[], predefinedLlAccuracyLog, es.ll, llC)
        || !chooseTable(ofH[], ofSymbolCount, n, maxOfAccuracyLog,
            ofDefaultNorm[], predefinedOfAccuracyLog, es.of, ofC)
        || !chooseTable(mlH[], mlSymbolCount, n, maxMlAccuracyLog,
            mlDefaultNorm[], predefinedMlAccuracyLog, es.ml, mlC))
        return 0;

    o[pos++] = cast(ubyte)((llC.mode << 6) | (ofC.mode << 4) | (mlC.mode << 2));
    void writeTableChoice(scope const ref TableChoice tc) pure nothrow @nogc @safe
    {
        if (tc.mode == modeRle)
            o[pos++] = tc.rleSymbol;
        else if (tc.mode == modeFse)
        {
            o[pos .. pos + tc.headerLen] = tc.header[0 .. tc.headerLen];
            pos += tc.headerLen;
        }
    }
    if (pos + llC.headerLen + ofC.headerLen + mlC.headerLen + 3 > o.length)
        return 0;
    writeTableChoice(llC);
    writeTableChoice(ofC);
    writeTableChoice(mlC);

    auto w = ZstdBackBitWriter(o[pos .. $]);
    uint stLL, stOF, stML;
    const last = n - 1;
    if (!es.ml.ct.rle) stML = fseInitState(es.ml.ct, ws.mlc[last]);
    if (!es.of.ct.rle) stOF = fseInitState(es.of.ct, ws.ofc[last]);
    if (!es.ll.ct.rle) stLL = fseInitState(es.ll.ct, ws.llc[last]);

    void extras(size_t i) pure nothrow @nogc @safe
    {
        const s = ws.seqs[i];
        const lc = ws.llc[i];
        const mc = ws.mlc[i];
        const oc = ws.ofc[i];
        w.writeBits(s.litLength - llBase[lc], llExtraBits[lc]);
        w.writeBits(s.matchLength - mlBase[mc], mlExtraBits[mc]);
        w.writeBits(s.offsetValue - (1u << oc), oc);
    }
    extras(last);
    size_t i = last;
    while (i > 0)
    {
        i--;
        if (!es.of.ct.rle) fseEncodeSymbol(w, es.of.ct, stOF, ws.ofc[i]);
        if (!es.ml.ct.rle) fseEncodeSymbol(w, es.ml.ct, stML, ws.mlc[i]);
        if (!es.ll.ct.rle) fseEncodeSymbol(w, es.ll.ct, stLL, ws.llc[i]);
        extras(i);
    }
    if (!es.ml.ct.rle) fseFlushState(w, es.ml.ct, stML);
    if (!es.of.ct.rle) fseFlushState(w, es.of.ct, stOF);
    if (!es.ll.ct.rle) fseFlushState(w, es.ll.ct, stLL);
    auto f = w.finish();
    if (!f.ok)
        return 0;
    return pos + f.value;
}

/// Encode block `[start, end)` as a compressed block body in `ctx.ws.blk`.
/// Returns the body size, or 0 if it could not be produced. The entropy
/// tables the block would leave behind end up in `ctx.pending`.
private size_t compressBlock(ref ZstdEncContext ctx, scope ref ZstdMatcher m,
    size_t start, size_t end, ref uint[3] rep) pure nothrow @nogc
{
    auto pr = m.parseBlock(start, end, rep, ctx.ws.seqs, ctx.ws.lits);
    ctx.pending = ctx.known;
    const ls = encodeLiterals(ctx.ws.lits[0 .. pr.nLit], ctx.ws.blk,
        ctx.ws.tmp, ctx.pending, ctx.savedTree);
    if (ls == 0)
        return 0;
    const ss = encodeSequences(ctx.ws, pr.nSeq, ctx.ws.blk[ls .. $],
        ctx.pending);
    if (ss == 0)
        return 0;
    return ls + ss;
}

// ------------------------------------------------------------------ //
// Block boundaries

/// Granularity of block boundaries.
private enum size_t splitChunk = 8 * 1024;
private enum uint splitHashLog = 9;

/// Sampled histogram of byte pairs.
private struct Fingerprint
{
    uint[1 << splitHashLog] count;
    uint total;

    void add(scope const(ubyte)[] d) pure nothrow @nogc
    {
        for (size_t i = 0; i + 1 < d.length; i += 3)
        {
            const v = d[i] | (cast(uint) d[i + 1] << 8);
            count[(v * 2654435761u) >> (32 - splitHashLog)]++;
            total++;
        }
    }

    void merge(scope ref const Fingerprint o) pure nothrow @nogc
    {
        foreach (i, c; o.count)
            count[i] += c;
        total += o.total;
    }

    /// Distance to `o` in 1/64ths: 0 for equal distributions, 128 for
    /// disjoint ones.
    uint distance(scope ref const Fingerprint o) const pure nothrow @nogc
    {
        ulong sum = 0;
        foreach (i, c; o.count)
        {
            const a = cast(long) count[i] * o.total;
            const b = cast(long) c * total;
            sum += a > b ? a - b : b - a;
        }
        return cast(uint)(sum * 64 / (cast(ulong) total * o.total));
    }
}

/// Length of the next block: up to 128 KiB, ending early where the
/// statistics of the data change. Entropy tables then fit each part
/// (same goal as the zstd 1.5.7 block pre-splitter).
private size_t nextBlockLength(scope const(ubyte)[] rest)
    pure nothrow @nogc
{
    if (rest.length < zstdBlockMaxSize)
        return rest.length;
    Fingerprint past;
    past.add(rest[0 .. splitChunk]);
    for (size_t at = splitChunk; at < zstdBlockMaxSize; at += splitChunk)
    {
        Fingerprint next;
        next.add(rest[at .. at + splitChunk]);
        // Short histories are noisy, so they need a larger difference.
        const threshold = splitThreshold + cast(uint)(4 * splitChunk / at) * 6;
        if (past.distance(next) > threshold)
            return at;
        past.merge(next);
    }
    return zstdBlockMaxSize;
}

/// Distance that justifies a new block.
private enum uint splitThreshold = 55;

// ------------------------------------------------------------------ //
// Frame

/// Encode `input` as one ZSTD frame into `output`.
///
/// `level` (1..9) controls match-search effort; `storeOnly` forces raw
/// blocks. Returns bytes written.
Result!size_t zstdEncodeFrame(scope const(ubyte)[] input,
    scope ubyte[] output, uint level = 6, bool storeOnly = false) @safe
{
    ZstdEncContext ctx;
    return zstdEncodeFrameWithContext(ctx, input, output, level, storeOnly);
}

/// Encode `input` as one ZSTD frame into `output`, reusing scratch buffers in `ctx`.
Result!size_t zstdEncodeFrameWithContext(ref ZstdEncContext ctx,
    scope const(ubyte)[] input, scope ubyte[] output, uint level = 6,
    bool storeOnly = false) @safe
{
    if (output.length < zstdEncodeBound(input.length))
        return failure!size_t(ErrorKind.internal,
            "zstd encode buffer too small");
    if (input.length >= 0xFFFF_0000UL)
        return failure!size_t(ErrorKind.unsupported,
            "input too large for a single zstd frame");

    uint windowLog = 10;
    if (input.length > 1)
        windowLog = cast(uint) bsr(input.length - 1) + 1;
    if (windowLog < 10)
        windowLog = 10;
    const maxWindowLog = levelParams(level).windowLog;
    if (windowLog > maxWindowLog)
        windowLog = maxWindowLog;

    ZstdFrameHeader h;
    h.windowSize = 1UL << windowLog;
    h.hasContentSize = true;
    h.contentSize = input.length;
    h.hasChecksum = true;
    auto hr = writeZstdFrameHeader(output, h);
    if (!hr.ok)
        return hr;
    size_t out_ = hr.value;

    scope ZstdMatcher matcher;
    uint[3] rep = initialRep;
    ctx.known.reset();
    if (!storeOnly && input.length >= 16)
    {
        ctx.ws.allocate();
        matcher.initWithBuffers(input, windowLog, level, ctx.headBuf, ctx.chainBuf);
    }

    size_t pos = 0;
    do
    {
        const rest = input.length - pos;
        const len = storeOnly
            ? (rest > zstdBlockMaxSize ? zstdBlockMaxSize : rest)
            : nextBlockLength(input[pos .. $]);
        const chunk = input[pos .. pos + len];
        const last = pos + len == input.length;

        // zstd <= 1.4.3 rejects an RLE block that opens a frame of
        // several blocks (see the upstream decompressor errata).
        bool uniform = len > 3 && !storeOnly && (pos > 0 || last);
        if (uniform)
            foreach (b; chunk)
                if (b != chunk[0])
                {
                    uniform = false;
                    break;
                }

        ZstdBlockHeader bh;
        bh.lastBlock = last;
        bh.blockSize = cast(uint) len;
        bool done = false;
        if (uniform)
        {
            bh.type = ZstdBlockType.rle;
            writeZstdBlockHeader(output[out_ .. $], bh);
            out_ += zstdBlockHeaderSize;
            output[out_++] = chunk[0];
            done = true;
        }
        else if (!storeOnly && input.length >= 16 && len >= 16)
        {
            const snapshot = rep;
            const cs = compressBlock(ctx, matcher, pos, pos + len, rep);
            if (cs != 0 && cs < len)
            {
                bh.type = ZstdBlockType.compressed;
                bh.blockSize = cast(uint) cs;
                writeZstdBlockHeader(output[out_ .. $], bh);
                out_ += zstdBlockHeaderSize;
                output[out_ .. out_ + cs] = ctx.ws.blk[0 .. cs];
                out_ += cs;
                ctx.known = ctx.pending;
                done = true;
            }
            else
                rep = snapshot;
        }
        if (!done)
        {
            bh.type = ZstdBlockType.raw;
            writeZstdBlockHeader(output[out_ .. $], bh);
            out_ += zstdBlockHeaderSize;
            output[out_ .. out_ + len] = chunk[];
            out_ += len;
        }
        pos += len;
    }
    while (pos < input.length);

    auto ck = writeZstdChecksum(output[out_ .. $], xxh64Low32(input));
    if (!ck.ok)
        return ck;
    return success(out_ + ck.value);
}

@safe unittest
{
    import zipd.compressor.zstd_dec : zstdDecode;

    static void roundTrip(const(ubyte)[] data, bool store) @safe
    {
        auto buf = new ubyte[zstdEncodeBound(data.length)];
        auto e = zstdEncodeFrame(data, buf, 6, store);
        assert(e.ok);
        auto outp = new ubyte[data.length + 8];
        auto d = zstdDecode(buf[0 .. e.value], outp);
        assert(d.ok);
        assert(d.value.produced == data.length);
        assert(outp[0 .. data.length] == data);
        assert(d.value.consumed == e.value);
    }

    foreach (rle; [false, true])
    {
        roundTrip([], rle);
        roundTrip(cast(const(ubyte)[]) "a", rle);
        roundTrip(cast(const(ubyte)[]) "hello, zstd", rle);
        roundTrip(new ubyte[300_000], rle); // uniform: RLE or raw, 3 blocks
        auto mixed = new ubyte[300_000];
        foreach (i, ref b; mixed)
            b = cast(ubyte)((i * 7) ^ (i >> 5));
        roundTrip(mixed, rle);
    }
}

@safe unittest
{
    // Corruption is detected.
    import zipd.compressor.zstd_dec : zstdDecode;
    auto data = cast(const(ubyte)[]) "corruption check payload";
    auto buf = new ubyte[zstdEncodeBound(data.length)];
    auto e = zstdEncodeFrame(data, buf, 6, true);
    assert(e.ok);
    auto outp = new ubyte[64];

    auto bad = buf[0 .. e.value].dup;
    bad[$ - 1] ^= 0x01; // checksum
    assert(zstdDecode(bad, outp).error.kind == ErrorKind.checksum);

    bad = buf[0 .. e.value].dup;
    bad[14] ^= 0x01; // payload byte
    assert(zstdDecode(bad, outp).error.kind == ErrorKind.checksum);

    bad = buf[0 .. e.value].dup;
    bad[0] ^= 0xFF; // magic
    assert(zstdDecode(bad, outp).error.kind == ErrorKind.corruptInput);

    assert(!zstdDecode(buf[0 .. e.value - 6], outp).ok); // truncated

    // Too-small output asks for a retry.
    auto tiny = new ubyte[3];
    assert(zstdDecode(buf[0 .. e.value], tiny).error.kind == ErrorKind.internal);
}

@safe unittest
{
    // Concatenated frames with a skippable frame in between.
    import zipd.compressor.zstd_dec : zstdDecode;
    auto a = cast(const(ubyte)[]) "first ";
    auto b = cast(const(ubyte)[]) "second";
    ubyte[256] buf;
    size_t n = 0;
    n += zstdEncodeFrame(a, buf[n .. $]).value;
    n += writeZstdSkippableFrame(buf[n .. $], cast(const(ubyte)[]) "meta", 3).value;
    n += zstdEncodeFrame(b, buf[n .. $]).value;
    ubyte[32] outp;
    auto d = zstdDecode(buf[0 .. n], outp[]);
    assert(d.ok && d.value.frames == 2);
    assert(outp[0 .. d.value.produced] == cast(const(ubyte)[]) "first second");
}

@safe unittest
{
    // Compressed-block round trips across data shapes and levels.
    import zipd.compressor.zstd_dec : zstdDecode;

    static ubyte[] shape(size_t n, uint kind) @safe
    {
        auto d = new ubyte[n];
        uint seed = 99;
        foreach (i, ref b; d)
        {
            seed = seed * 1664525 + 1013904223;
            final switch (kind)
            {
                case 0: b = cast(ubyte)("the quick brown fox "[i % 20]); break;
                case 1: b = cast(ubyte)(seed >> 24); break;           // random
                case 2: b = cast(ubyte)((seed >> 29) + 'a'); break;   // skewed
                case 3: b = cast(ubyte)(((i / 7) * 13 + (seed >> 30)) & 0xFF); break;
                case 4: b = i % 1000 < 900 ? 0 : cast(ubyte)(seed >> 24); break;
            }
        }
        return d;
    }

    foreach (kind; 0 .. 5)
        foreach (n; [16UL, 17, 100, 1000, 5000, 70_000, 131_072, 131_073,
                     400_000, 1_300_000])
            foreach (level; [1u, 6, 9])
            {
                auto data = shape(n, kind);
                auto buf = new ubyte[zstdEncodeBound(n)];
                auto e = zstdEncodeFrame(data, buf, level);
                assert(e.ok);
                auto outp = new ubyte[n + 8];
                auto d = zstdDecode(buf[0 .. e.value], outp);
                assert(d.ok);
                assert(d.value.produced == n);
                assert(outp[0 .. n] == data);
                if (kind == 0 && n >= 5000)
                    assert(e.value * 20 < n); // redundant text: < 5%
            }
}
