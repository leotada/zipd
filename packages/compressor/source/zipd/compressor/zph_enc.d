/**
 * ZPH frame encoder (see `ZPH_FORMAT.md`).
 *
 * Levels 1-3 parse with a hash chain (greedy, lazy, lazy2). Levels 4-9
 * collect every match of a block with a binary tree first, then run a
 * price-driven optimal parse over them, once or twice: the second pass
 * uses the statistics the first one produced. Literal mode (raw or
 * sub-literals, and the context that picks the tables) is chosen per
 * block by the exact cost of each candidate.
 *
 * Everything is integer arithmetic over the input and the level, so the
 * output is the same on every host.
 */
module zipd.compressor.zph_enc;

import core.bitop : bsr;

import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, noError,
    success, failure;
import zipd.compressor.xxhash : xxh64;
import zipd.compressor.zph_ans;
import zipd.compressor.zph_format;
import zipd.compressor.zph_match;
import zipd.compressor.zstd_bitstream : ZstdBackBitWriter;

@safe:

/// One parsed sequence. `ofv` below 4 is a repeat offset index,
/// otherwise the distance plus 3.
struct ZphSeq
{
    uint litLen;
    uint matchLen;
    uint ofv;
}

/// How a level parses.
enum ZphParser : ubyte
{
    greedy,
    lazy1,
    lazy2,
    optimal,
}

/// Parameters of a level.
struct ZphLevel
{
    uint windowLog;
    uint hashLog;
    uint chainLog;  /// hash chain levels only
    uint depth;     /// candidates per search
    uint niceLen;   /// a match this long is taken at once
    ZphParser parser;
    uint passes;    /// optimal parses per block
    uint blockLog;  /// log2 of the block size
    /// Price starts tried per block (optimal levels): 1 = prices learnt
    /// from the previous block; 2 = also fresh prices, keeping the smaller.
    uint tries = 1;
}

private alias L = ZphLevel;
private alias Pz = ZphParser;

/// Levels 1 to 9.
static immutable ZphLevel[9] zphLevels = [
    //  W,  H,  C, depth, nice, parser,      passes, block, tries
    L(20, 16, 16,     4,   32, Pz.greedy,  1, 18),
    L(21, 17, 17,     8,   48, Pz.lazy1,   1, 19),
    L(22, 18, 18,    16,   64, Pz.lazy2,   1, 19),
    L(22, 18,  0,     8,   32, Pz.optimal, 1, 18),
    L(23, 19,  0,    16,   48, Pz.optimal, 1, 18),
    L(23, 20,  0,    24,   64, Pz.optimal, 2, 18),
    // Above 64, a longer niceLen gains about 0.5% on binaries and source
    // but loses up to 9% on logs, at three times the time, so only
    // level 9 goes there.
    L(24, 20,  0,    32,   64, Pz.optimal, 2, 18, 2),
    L(24, 21,  0,    64,   64, Pz.optimal, 2, 18, 2),
    L(25, 22,  0,    64,  128, Pz.optimal, 2, 18, 2),
];

/// Level parameters adjusted to an input of `n` bytes.
ZphLevel zphLevelParams(uint level, size_t n) nothrow @nogc
{
    if (level < 1)
        level = 1;
    if (level > 9)
        level = 9;
    ZphLevel p = zphLevels[level - 1];
    uint need = zphMinWindowLog;
    while (need < zphMaxWindowLog && (size_t(1) << need) < n)
        need++;
    version (ZphTrace)
    {
        if (zphTune.blockLog) p.blockLog = zphTune.blockLog;
        if (zphTune.depth) p.depth = zphTune.depth;
        if (zphTune.niceLen) p.niceLen = zphTune.niceLen;
        if (zphTune.passes) p.passes = zphTune.passes;
        if (zphTune.windowLog) p.windowLog = zphTune.windowLog;
        if (zphTuneTries) p.tries = zphTuneTries;
    }
    p.windowLog = need < p.windowLog ? need : p.windowLog;
    // The parser tabulates match length prices up to `mlFastMax`.
    if (p.niceLen > mlFastMax)
        p.niceLen = mlFastMax;
    if (p.hashLog > need + 1)
        p.hashLog = need + 1;
    if (p.chainLog > need)
        p.chainLog = need;
    return p;
}

/// Largest output for `n` input bytes.
size_t zphEncodeBound(size_t n) pure nothrow @nogc
{
    return n + (n / zphBlockMax + 1) * 16 + 64;
}

// ------------------------------------------------------------------ //
// Statistics and prices

/// Lengths whose match length price is tabulated (the largest niceLen).
private enum uint mlFastMax = 256;

/// Offset table bucket of each tabulated length.
private static immutable ubyte[mlFastMax + 1] bucketByLen = () {
    ubyte[mlFastMax + 1] t;
    foreach (l; 1 .. mlFastMax + 1)
        t[l] = cast(ubyte) zphOfBucket(mlCodeOf(l - 1));
    return t;
}();

/// Symbol counts of an encoded block, under its literal and sequence
/// modes. Without a context, only table 0 of a family is filled.
struct ZphStats
{
    uint ctx;
    bool sub;
    bool mlCtx, ofCtx, hasAlign;
    uint[256][zphMaxLitTables] lit;
    uint[zphLenSymbols] ll;
    uint[zphMlSymbols][zphSeqTables] ml;
    uint[zphOffSymbols][zphSeqTables] of;
    uint[zphAlignSymbols] al;
}

/// Prices (1/256 bit) derived from `ZphStats`. Every table index is
/// valid; families without a context repeat table 0.
struct ZphPrices
{
    uint ctx;
    bool sub;
    uint[256][zphMaxLitTables] lit;
    uint[zphLenSymbols] ll;
    uint[zphMlSymbols][zphSeqTables] ml;
    uint[zphOffSymbols][zphSeqTables] of;
    uint[zphAlignSymbols] al;
    /// `mlCode` for lengths 1 .. `mlFastMax`, per position table.
    uint[mlFastMax + 1][zphSeqTables] mlByLen;

    /// A symbol present in a table of `1 << log` cells costs at most
    /// `log` bits, so prices stop there.
    private static void fill(scope const(uint)[] cnt, scope uint[] price,
        uint log) pure nothrow @nogc
    {
        const cap = log * priceOne;
        ulong total = 0;
        foreach (c; cnt)
            total += c;
        const t = log2Price(total * 4 + cnt.length);
        foreach (i, c; cnt)
        {
            const p = t - log2Price(cast(ulong) c * 4 + 1);
            price[i] = p < priceOne / 8 ? priceOne / 8 : p > cap ? cap : p;
        }
    }

    void build(ref const ZphStats s) pure nothrow @nogc
    {
        ctx = s.ctx;
        sub = s.sub;
        foreach (t; 0 .. zphMaxLitTables)
            fill(s.lit[t][], lit[t][], zphLitMaxLog);
        fill(s.ll[], ll[], zphSeqMaxLog);
        foreach (t; 0 .. zphSeqTables)
        {
            fill(s.ml[s.mlCtx ? t : 0][], ml[t][], zphSeqMaxLog);
            fill(s.of[s.ofCtx ? t : 0][], of[t][], zphSeqMaxLog);
        }
        if (s.hasAlign)
            fill(s.al[], al[], zphSeqMaxLog);
        else
            al[] = 4 * priceOne;
        foreach (t; 0 .. zphSeqTables)
            foreach (l; 1 .. mlFastMax + 1)
            {
                const mc = mlCodeOf(l - 1);
                mlByLen[t][l] = ml[t][mc] + mlBitsTable[mc] * priceOne;
            }
    }

    /// Prices before any block was encoded: the block's byte histogram
    /// for literals, short lengths and repeat offsets favoured.
    void defaults(scope const(ubyte)[] block) pure nothrow @nogc
    {
        ZphStats s;
        foreach (b; block)
            s.lit[0][b]++;
        foreach (c; 0 .. zphLenSymbols)
        {
            s.ll[c] = c < 12 ? 4096u >> c : 1;
        }
        foreach (c; 0 .. zphMlSymbols)
        {
            s.ml[0][c] = c < 2 ? 256 : c < 24 ? 4096u >> (c / 2) : 1;
        }
        s.of[0][0] = 2048;
        s.of[0][1] = s.of[0][2] = s.of[0][3] = 512;
        foreach (c; 4 .. zphOffSymbols)
            s.of[0][c] = 64;
        build(s);
    }

    uint litLen(uint n) const pure nothrow @nogc
    {
        const c = lenCode(n);
        return ll[c] + lenBitsTable[c] * priceOne;
    }

    /// Match length code `mc` for a match starting at frame position `pos`.
    uint mlCode(uint mc, size_t pos) const pure nothrow @nogc
    {
        return ml[pos & 3][mc] + mlBitsTable[mc] * priceOne;
    }

    /// `offset` for the four buckets at once.
    void offsets(uint ofv, ref uint[zphSeqTables] p) const pure nothrow @nogc
    {
        if (ofv < 4)
        {
            foreach (b; 0 .. zphSeqTables)
                p[b] = of[b][ofv];
            return;
        }
        const d = ofv - 3;
        const c = offCode(d);
        const eb = offBitsTable[c];
        const extra = eb < 4 ? eb * priceOne
            : (eb - 4) * priceOne + al[(d - offBaseTable[c]) & 15];
        foreach (b; 0 .. zphSeqTables)
            p[b] = of[b][c] + extra;
    }

    /// Offset `ofv` coded in the table of bucket `b`.
    uint offset(uint ofv, uint b) const pure nothrow @nogc
    {
        if (ofv < 4)
            return of[b][ofv];
        const d = ofv - 3;
        const c = offCode(d);
        const eb = offBitsTable[c];
        if (eb < 4)
            return of[b][c] + eb * priceOne;
        return of[b][c] + (eb - 4) * priceOne + al[(d - offBase(c)) & 15];
    }
}

// ------------------------------------------------------------------ //
// Context

private struct OptNode
{
    uint price;
    uint litLen;
    uint mlen;   // 0: reached by a literal
    uint ofv;
    uint[4] reps;
}

private enum size_t optCap = 2048;
private enum size_t maxMatchesPerPos = 24;

/// Reusable encoder state; keeps its buffers between frames.
struct ZphEncContext
{
    private uint[] head, chain, head3, son;
    private uint[] mStart;
    private ZphMatch[] mList;
    private OptNode[] opt;
    private uint[] edges;
    private ZphSeq[] seqs;
    private ubyte[] litVal, litRef, litPrev, litPos;
    private ubyte[] stored, tidx;
    private ubyte[] sqLl, sqMl, sqOf, sqPos;
    private uint[] sqOfx;
    private ubyte[] blockBuf, scratch, descBuf;
    private AnsEncTable[] tables; // zphMaxLitTables literal, then LL, OF, ML
    private ZphStats stats;
    private ZphPrices prices, carried;
    private ZphSeq[] seqsAlt;
}

private void ensure(T)(ref T[] a, size_t n) pure nothrow
{
    if (a.length < n)
        a = new T[n];
}

/// Apply `ofv` to `reps`; returns the distance.
private uint applyOffset(ref uint[4] reps, uint ofv) pure nothrow @nogc
{
    uint d;
    if (ofv < 4)
    {
        d = reps[ofv];
        foreach_reverse (k; 1 .. ofv + 1)
            reps[k] = reps[k - 1];
    }
    else
    {
        d = ofv - 3;
        reps[3] = reps[2];
        reps[2] = reps[1];
        reps[1] = reps[0];
    }
    reps[0] = d;
    return d;
}

// ------------------------------------------------------------------ //
// Greedy and lazy parsing (levels 1-3)

private size_t lazyParse(ref ZphEncContext c, scope ref ZphHashChain hc,
    scope const(ubyte)[] data, size_t bs, size_t be, ref uint[4] reps,
    const ZphLevel p, size_t window) @safe
{
    const depth = p.parser == ZphParser.greedy ? 0
        : p.parser == ZphParser.lazy1 ? 1 : 2;
    ensure(c.seqs, (be - bs) / 2 + 2);
    size_t nseq = 0;
    size_t pos = bs, anchor = bs;

    // Best match at `q`: gain and sequence code.
    int best(size_t q, ref uint len, ref uint ofv) @safe
    {
        len = 0;
        int gain = int.min;
        const limit = be - q;
        foreach (k; 0 .. 4)
        {
            const r = reps[k];
            if (r > q || r > window)
                continue;
            const l = zphCommonLen(data, q - r, q, limit);
            if (l < 3)
                continue;
            const g = cast(int)(l * 4) - (k == 0 ? 0 : 1);
            if (g > gain)
            {
                gain = g;
                len = l;
                ofv = k;
            }
        }
        hc.insertUpTo(q);
        const m = hc.longest(q, limit);
        if (m.len >= 4)
        {
            const g = cast(int)(m.len * 4) - cast(int) bsr(m.dist) - 4;
            if (g > gain)
            {
                gain = g;
                len = m.len;
                ofv = m.dist + 3;
            }
        }
        return gain;
    }

    while (pos + 4 <= be)
    {
        uint len, ofv;
        int gain = best(pos, len, ofv);
        if (len == 0)
        {
            pos += 1 + ((pos - anchor) >> 8);
            continue;
        }
        foreach (step; 0 .. depth)
        {
            if (len >= p.niceLen || pos + 5 > be)
                break;
            uint l2, o2;
            const g2 = best(pos + 1, l2, o2);
            if (l2 == 0 || g2 <= gain + 4)
                break;
            pos++;
            len = l2;
            ofv = o2;
            gain = g2;
        }
        c.seqs[nseq++] = ZphSeq(cast(uint)(pos - anchor), len, ofv);
        applyOffset(reps, ofv);
        pos += len;
        anchor = pos;
    }
    return nseq;
}

// ------------------------------------------------------------------ //
// Optimal parsing (levels 4-9)

/// Find the matches of every position of `[bs, be)`.
private void collectMatches(ref ZphEncContext c, scope ref ZphBinTree bt,
    size_t n, size_t bs, size_t be, uint niceLen) @safe
{
    ensure(c.mStart, be - bs + 1);
    if (c.mList.length < 4 * (be - bs) + maxMatchesPerPos)
        c.mList = new ZphMatch[4 * (be - bs) + maxMatchesPerPos];
    size_t used = 0;
    ZphMatch[maxMatchesPerPos] tmp;
    foreach (pos; bs .. be)
    {
        c.mStart[pos - bs] = cast(uint) used;
        const left = n - pos;
        const lim = left < niceLen ? cast(uint) left : niceLen;
        const k = bt.find(pos, lim, tmp[]);
        if (used + k > c.mList.length)
        {
            auto bigger = new ZphMatch[c.mList.length * 2];
            bigger[0 .. used] = c.mList[0 .. used];
            c.mList = bigger;
        }
        c.mList[used .. used + k] = tmp[0 .. k];
        used += k;
    }
    c.mStart[be - bs] = cast(uint) used;
}

private size_t optimalParse(ref ZphEncContext c, scope const(ubyte)[] data,
    size_t bs, size_t be, ref uint[4] reps, uint niceLen, size_t window)
    @safe
{
    const pr = &c.prices;
    ensure(c.seqs, (be - bs) / 2 + 2);
    ensure(c.opt, optCap + niceLen + 2);
    ensure(c.edges, optCap + niceLen + 2);
    auto opt = c.opt;
    size_t nseq = 0;
    size_t seg = bs;
    uint pending = 0;

    uint litPrice(size_t p, uint rep0) @safe
    {
        const uint refByte = rep0 <= p ? data[p - rep0] : 0;
        const uint prev = p > 0 ? data[p - 1] : 0;
        const uint v = pr.sub ? (data[p] - refByte) & 0xFF : data[p];
        return pr.lit[zphContextIndex(pr.ctx, p, prev, refByte)][v];
    }

    while (seg < be)
    {
        // Every node's price includes the literal length price of its own
        // pending run, so the literal step below never goes negative.
        opt[0] = OptNode(pr.litLen(pending), pending, 0, 0, reps);
        size_t last = 0, reach = 0, endNode = 0;
        uint tailLen = 0, tailOfv = 0;

        void relax(size_t j, uint price, uint mlen, uint ofv,
            ref const uint[4] fromReps) @safe
        {
            if (j > last)
            {
                foreach (q; last + 1 .. j + 1)
                    opt[q].price = uint.max;
                last = j;
            }
            if (price < opt[j].price)
            {
                opt[j].price = price;
                opt[j].mlen = mlen;
                opt[j].ofv = ofv;
                opt[j].litLen = 0;
                opt[j].reps = fromReps;
                applyOffset(opt[j].reps, ofv);
            }
            if (j > reach)
                reach = j;
        }

        for (size_t i = 0;; i++)
        {
            const cur = seg + i;
            if (i > 0 && (i >= reach || i >= optCap || cur >= be))
            {
                endNode = i;
                break;
            }
            const node = opt[i];
            // Every node up to `last` is reached at least by literals.
            assert(node.price != uint.max);
            // Literal.
            {
                const price = node.price - pr.litLen(node.litLen)
                    + pr.litLen(node.litLen + 1) + litPrice(cur, node.reps[0]);
                const j = i + 1;
                if (j > last)
                {
                    opt[j].price = uint.max;
                    last = j;
                }
                if (price < opt[j].price)
                {
                    opt[j] = node;
                    opt[j].price = price;
                    opt[j].litLen = node.litLen + 1;
                    opt[j].mlen = 0;
                }
            }
            const maxLen = be - cur;
            const base = node.price + pr.litLen(0);
            uint longLen = 0, longOfv = 0;
            // Repeat offsets.
            foreach (k; 0 .. 4)
            {
                const r = node.reps[k];
                if (r > cur || r > window)
                    continue;
                bool dup = false;
                foreach (q; 0 .. k)
                    dup |= node.reps[q] == r;
                if (dup)
                    continue;
                const len = zphCommonLen(data, cur - r, cur, maxLen);
                const minL = k == 0 ? 1 : 2;
                if (len < minL)
                    continue;
                if (len >= niceLen)
                {
                    if (len > longLen)
                    {
                        longLen = len;
                        longOfv = k;
                    }
                    continue;
                }
                uint[zphSeqTables] rp;
                pr.offsets(k, rp);
                foreach (ref x; rp)
                    x += base;
                const mlp = pr.mlByLen[cur & 3][];
                foreach (l; minL .. len + 1)
                    relax(i + l, rp[bucketByLen[l]] + mlp[l], l, k, node.reps);
            }
            // Matches from the tree.
            const ms = c.mList[c.mStart[cur - bs] .. c.mStart[cur - bs + 1]];
            uint prevL = 2;
            foreach (m; ms)
            {
                uint len = m.len < maxLen ? m.len : cast(uint) maxLen;
                if (len <= prevL)
                    continue;
                uint ofv = m.dist + 3;
                foreach (k; 0 .. 4)
                    if (node.reps[k] == m.dist)
                    {
                        ofv = k;
                        break;
                    }
                if (len >= niceLen)
                {
                    if (maxLen > len)
                        len += zphCommonLen(data, cur - m.dist + len,
                            cur + len, maxLen - len);
                    if (len > longLen)
                    {
                        longLen = len;
                        longOfv = ofv;
                    }
                    break;
                }
                uint[zphSeqTables] op;
                pr.offsets(ofv, op);
                foreach (ref x; op)
                    x += base;
                const mlp = pr.mlByLen[cur & 3][];
                foreach (l; prevL + 1 .. len + 1)
                    relax(i + l, op[bucketByLen[l]] + mlp[l], l, ofv, node.reps);
                prevL = len;
            }
            if (longLen > 0)
            {
                tailLen = longLen;
                tailOfv = longOfv;
                endNode = i;
                break;
            }
        }

        version (ZphTrace)
            zphTrace.estPrice += opt[endNode].price - opt[0].price;
        // Walk back from the end node, then emit forwards.
        size_t ne = 0;
        for (size_t j = endNode; j > 0;)
        {
            const ml = opt[j].mlen;
            c.edges[ne++] = cast(uint) j;
            j -= ml == 0 ? 1 : ml;
        }
        version (ZphTrace)
        {
            uint[4] chk = opt[0].reps;
            foreach_reverse (e; c.edges[0 .. ne])
            {
                if (opt[e].mlen != 0)
                    applyOffset(chk, opt[e].ofv);
                if (chk != opt[e].reps)
                {
                    debug { import std.stdio : stderr; stderr.writefln(
                        "reps divergem no nó %s (mlen %s ofv %s) seg %s: caminho %s nó %s",
                        e, opt[e].mlen, opt[e].ofv, seg, chk, opt[e].reps); }
                    assert(0);
                }
            }
        }
        foreach_reverse (e; c.edges[0 .. ne])
        {
            const nd = opt[e];
            if (nd.mlen == 0)
            {
                version (ZphTrace)
                {
                    const p = seg + e - 1;
                    zphTrace.litEst += litPrice(p, opt[e].reps[0]);
                    zphTrace.nLitEst++;
                }
                pending++;
                continue;
            }
            c.seqs[nseq++] = ZphSeq(pending, nd.mlen, nd.ofv);
            applyOffset(reps, nd.ofv);
            pending = 0;
        }
        if (tailLen > 0)
        {
            c.seqs[nseq++] = ZphSeq(pending, tailLen, tailOfv);
            applyOffset(reps, tailOfv);
            pending = 0;
        }
        seg += endNode + tailLen;
    }
    return nseq;
}

// ------------------------------------------------------------------ //
// Block encoding

/// Literal mode chosen for a block.
private struct LitPlan
{
    uint coding;
    bool sub;
    uint ctx;
    uint log;
    ulong cost; // 1/256 bit, headers included
    short[256][zphMaxLitTables] norm;
}

/// Gather each literal with what the contexts need.
private size_t collectLiterals(ref ZphEncContext c, scope const(ubyte)[] data,
    size_t bs, size_t be, scope const(ZphSeq)[] seqs, uint[4] reps)
    pure nothrow @safe
{
    ensure(c.litVal, be - bs);
    ensure(c.litRef, be - bs);
    ensure(c.litPrev, be - bs);
    ensure(c.litPos, be - bs);
    size_t n = 0, p = bs;

    void lits(size_t count) pure nothrow @nogc @safe
    {
        const r = reps[0];
        foreach (k; 0 .. count)
        {
            c.litVal[n] = data[p];
            c.litRef[n] = r <= p ? data[p - r] : 0;
            c.litPrev[n] = p > 0 ? data[p - 1] : 0;
            c.litPos[n] = cast(ubyte)(p & 3);
            n++;
            p++;
        }
    }

    foreach (s; seqs)
    {
        lits(s.litLen);
        applyOffset(reps, s.ofv);
        p += s.matchLen;
    }
    lits(be - p);
    return n;
}

private uint tableIndex(ref const ZphEncContext c, uint ctx, size_t i)
    pure nothrow @nogc
{
    switch (ctx)
    {
        case 1: return c.litPos[i];
        case 2: return c.litPrev[i] >> 6;
        case 3: return c.litPrev[i] >> 5;
        case 4: return c.litRef[i] >> 6;
        default: return 0;
    }
}

/// Pick the cheapest literal mode for the `n` gathered literals.
private void planLiterals(ref ZphEncContext c, size_t n, ref LitPlan best)
    @safe
{
    best.coding = ZphLitCoding.raw;
    best.sub = false;
    best.ctx = 0;
    best.cost = cast(ulong) n * 8 * priceOne;
    if (n == 0)
        return;
    ensure(c.descBuf, 4096);
    // Table slots per context: 0 | 1-4 | 5-8 | 9-16 | 17-20.
    static immutable ubyte[zphContextCount] slot0 = [0, 1, 5, 9, 17];
    auto hist = new uint[256][21];
    foreach (sub; [false, true])
    {
        foreach (ref h; hist)
            h[] = 0;
        bool same = true;
        uint first = 0, maxSym = 0;
        foreach (i; 0 .. n)
        {
            const uint v = sub ? (c.litVal[i] - c.litRef[i]) & 0xFF
                : c.litVal[i];
            if (i == 0)
                first = v;
            same &= v == first;
            if (v > maxSym)
                maxSym = v;
            hist[0][v]++;
            hist[1 + c.litPos[i]][v]++;
            hist[5 + (c.litPrev[i] >> 6)][v]++;
            hist[9 + (c.litPrev[i] >> 5)][v]++;
            hist[17 + (c.litRef[i] >> 6)][v]++;
        }
        if (same)
        {
            best.coding = ZphLitCoding.rle;
            best.sub = sub;
            best.ctx = 0;
            best.cost = 8 * priceOne;
            return;
        }
        const log = chooseAnsLog(zphLitMaxLog, n, maxSym);
        foreach (ctx; 0 .. zphContextCount)
        {
            const nt = zphContextTables[ctx];
            ulong cost = (4 * log + 24) * priceOne; // final states, size
            short[256][zphMaxLitTables] norm;
            foreach (t; 0 .. nt)
            {
                const h = hist[slot0[ctx] + t][];
                size_t total = 0;
                foreach (x; h)
                    total += x;
                if (total == 0)
                {
                    norm[t][] = 0;
                    norm[t][0] = cast(short)(1 << log);
                    cost += 2 * 8 * priceOne;
                    continue;
                }
                uint top = 0;
                foreach (s; 0 .. 256)
                    if (h[s] != 0)
                        top = s;
                const e = normalizeAnsCounts(h, top + 1, total, log, norm[t]);
                assert(e.ok);
                auto d = writeAnsDescription(norm[t][], top + 1, log, c.descBuf);
                assert(d.ok);
                cost += d.value * 8 * priceOne
                    + ansCodedCost(h, top + 1, norm[t][], log);
                if (cost >= best.cost)
                    break;
            }
            if (cost < best.cost)
            {
                best.coding = ZphLitCoding.ans;
                best.sub = sub;
                best.ctx = ctx;
                best.log = log;
                best.cost = cost;
                best.norm[0 .. nt] = norm[0 .. nt];
            }
        }
    }
}

/// Append a table description of `norm` (trailing zeros dropped).
private bool putTable(scope ubyte[] dst, ref size_t pos,
    scope const(short)[] norm, uint log) pure nothrow @nogc
{
    uint top = 0;
    foreach (s; 0 .. norm.length)
        if (norm[s] != 0)
            top = cast(uint) s;
    auto d = writeAnsDescription(norm, top + 1, log, dst[pos .. $]);
    if (!d.ok)
        return false;
    pos += d.value;
    return true;
}

version (ZphTrace)
{
    /// Encoder counters for tuning (`-version=ZphTrace`).
    struct ZphTrace
    {
        ulong blocks, nLit, nSeq, litBytes, seqBytes, shortRep, newOff;
        ulong[4] rep;
        ulong[zphContextCount][2] modes;
        ulong rawLit, rleLit;
        ulong[16] align_;
        ulong estPrice, litEst, nLitEst, freshWins;
    }
    ZphTrace zphTrace;
    /// Non-zero fields override the level.
    ZphLevel zphTune;
    /// ditto, for `tries` (whose default is not zero)
    uint zphTuneTries;
    /// Literals of each final block: value, ref, prev, pos & 3, index in
    /// the run (capped at 255); a block ends with five 0xFF bytes.
    ubyte[] zphDump;
    /// Sequences of each final block: litLen, matchLen, ofv, frame
    /// position of the match; a block ends with litLen uint.max.
    uint[] zphSeqDump;
    bool zphDumpOn;
}

/// Tables planned for one sequence family.
private struct Family
{
    bool rle;
    uint rleSym;
    uint nt;
    uint log;
    ulong cost; // 1/256 bit, descriptions included
    short[256][zphSeqTables] norm;
}

/// Plan `rows` (one histogram per table) of `n` symbols in total over an
/// alphabet of `symbols`.
private void planFamily(scope const(uint[])[] rows, uint symbols, size_t n,
    scope ubyte[] scratch, ref Family f) pure nothrow @safe
{
    f.nt = cast(uint) rows.length;
    f.rle = false;
    uint maxSym = 0, distinct = 0;
    foreach (s; 0 .. symbols)
    {
        uint any = 0;
        foreach (r; rows)
            any |= r[s];
        if (any)
        {
            maxSym = s;
            distinct++;
        }
    }
    if (rows.length == 1 && distinct == 1)
    {
        f.rle = true;
        f.rleSym = maxSym;
        f.cost = 8 * priceOne;
        return;
    }
    f.log = chooseAnsLog(zphSeqMaxLog, n, maxSym);
    f.cost = 0;
    foreach (t, r; rows)
    {
        size_t total = 0;
        uint top = 0;
        foreach (s; 0 .. symbols)
            if (r[s])
            {
                total += r[s];
                top = s;
            }
        f.norm[t][] = 0;
        if (total == 0)
        {
            f.norm[t][0] = cast(short)(1 << f.log);
            f.cost += 2 * 8 * priceOne;
            continue;
        }
        const e = normalizeAnsCounts(r, top + 1, total, f.log, f.norm[t]);
        assert(e.ok);
        auto d = writeAnsDescription(f.norm[t][], top + 1, f.log, scratch);
        assert(d.ok);
        f.cost += d.value * 8 * priceOne
            + ansCodedCost(r, top + 1, f.norm[t][], f.log);
    }
}

/// Write the tables of `f` (RLE byte or descriptions) and build their
/// encoding tables at `c.tables[first .. ]`.
private bool putFamily(ref ZphEncContext c, ref const Family f, size_t first,
    scope ubyte[] dst, ref size_t pos) @safe
{
    if (f.rle)
    {
        if (pos >= dst.length)
            return false;
        dst[pos++] = cast(ubyte) f.rleSym;
        return true;
    }
    foreach (t; 0 .. f.nt)
    {
        if (!putTable(dst, pos, f.norm[t][], f.log))
            return false;
        const e = buildAnsEncTable(c.tables[first + t], f.norm[t][], 256, f.log);
        assert(e.ok);
    }
    return true;
}

private enum size_t tabLl = zphMaxLitTables;
private enum size_t tabOf = tabLl + 1;
private enum size_t tabMl = tabOf + zphSeqTables;
private enum size_t tabAl = tabMl + zphSeqTables;
private enum size_t tabCount = tabAl + 1;

/// Encode the sequences section at `dst[pos .. ]`, choosing the length
/// and offset contexts and the align table by their exact cost.
private bool encodeSequences(ref ZphEncContext c, size_t bs,
    scope const(ZphSeq)[] seqs, scope ubyte[] dst, ref size_t pos,
    ref ZphStats st) @safe
{
    const n = seqs.length;
    ensure(c.descBuf, 4096);
    ensure(c.sqLl, n);
    ensure(c.sqMl, n);
    ensure(c.sqOf, n);
    ensure(c.sqPos, n);
    ensure(c.sqOfx, n);
    uint[zphLenSymbols][1] hLl;
    uint[zphMlSymbols][zphSeqTables] hMl;
    uint[zphOffSymbols][zphSeqTables] hOf;
    uint[zphAlignSymbols][1] hAl;
    size_t nAl = 0;
    size_t mp = bs;
    foreach (i, s; seqs)
    {
        mp += s.litLen;
        const llc = lenCode(s.litLen), mlc = mlCodeOf(s.matchLen - 1);
        c.sqLl[i] = cast(ubyte) llc;
        c.sqMl[i] = cast(ubyte) mlc;
        c.sqPos[i] = cast(ubyte)(mp & 3);
        uint ofc, ofx = 0;
        if (s.ofv < 4)
            ofc = s.ofv;
        else
        {
            const d = s.ofv - 3;
            ofc = offCode(d);
            ofx = d - offBase(ofc);
            if (offBitsTable[ofc] >= 4)
            {
                hAl[0][ofx & 15]++;
                nAl++;
            }
        }
        c.sqOf[i] = cast(ubyte) ofc;
        c.sqOfx[i] = ofx;
        hLl[0][llc]++;
        hMl[mp & 3][mlc]++;
        hOf[zphOfBucket(mlc)][ofc]++;
        mp += s.matchLen;
    }
    uint[zphMlSymbols][1] mlAll;
    uint[zphOffSymbols][1] ofAll;
    foreach (t; 0 .. zphSeqTables)
    {
        mlAll[0][] += hMl[t][];
        ofAll[0][] += hOf[t][];
    }

    Family fLl, fMl, fOf, fAl, alt;
    planFamily([hLl[0][]], zphLenSymbols, n, c.descBuf, fLl);
    planFamily([mlAll[0][]], zphMlSymbols, n, c.descBuf, fMl);
    planFamily([hMl[0][], hMl[1][], hMl[2][], hMl[3][]], zphMlSymbols, n,
        c.descBuf, alt);
    const mlCtx = alt.cost < fMl.cost;
    if (mlCtx)
        fMl = alt;
    planFamily([ofAll[0][]], zphOffSymbols, n, c.descBuf, fOf);
    planFamily([hOf[0][], hOf[1][], hOf[2][], hOf[3][]], zphOffSymbols, n,
        c.descBuf, alt);
    const ofCtx = alt.cost < fOf.cost;
    if (ofCtx)
        fOf = alt;
    bool hasAlign = false;
    if (nAl > 0)
    {
        planFamily([hAl[0][]], zphAlignSymbols, nAl, c.descBuf, fAl);
        // An RLE family has no state, so align always uses a table.
        if (!fAl.rle && fAl.cost < nAl * 4 * priceOne)
            hasAlign = true;
    }

    st.ll = hLl[0];
    st.mlCtx = mlCtx;
    st.ofCtx = ofCtx;
    st.hasAlign = hasAlign;
    if (mlCtx)
        st.ml = hMl;
    else
        st.ml[0] = mlAll[0];
    if (ofCtx)
        st.of = hOf;
    else
        st.of[0] = ofAll[0];
    st.al = hAl[0];

    if (dst.length - pos < 2 + (2 * zphSeqTables + 2) * 160)
        return false;
    dst[pos++] = cast(ubyte)((fLl.rle ? 1 : 0) | (fOf.rle ? 4 : 0)
        | (fMl.rle ? 16 : 0) | (ofCtx ? 0x40 : 0) | (mlCtx ? 0x80 : 0));
    dst[pos++] = hasAlign ? 1 : 0;
    if (!putFamily(c, fLl, tabLl, dst, pos) || !putFamily(c, fOf, tabOf, dst, pos)
        || !putFamily(c, fMl, tabMl, dst, pos)
        || (hasAlign && !putFamily(c, fAl, tabAl, dst, pos)))
        return false;

    ensure(c.blockBuf, n * 16 + 64);
    auto w = ZstdBackBitWriter(c.blockBuf);
    uint sL, sO, sM, sA = 1u << fAl.log;
    size_t tm(size_t i) { return tabMl + (mlCtx ? c.sqPos[i] : 0); }
    size_t to(size_t i) { return tabOf + (ofCtx ? zphOfBucket(c.sqMl[i]) : 0); }
    void extras(size_t i) @safe
    {
        const s = seqs[i];
        const eb = offBitsTable[c.sqOf[i]];
        if (hasAlign && eb >= 4)
        {
            ansEncode(w, c.tables[tabAl], sA, c.sqOfx[i] & 15);
            w.writeBits(c.sqOfx[i] >> 4, eb - 4);
        }
        else
            w.writeBits(c.sqOfx[i], eb);
        w.writeBits(s.matchLen - 1 - mlBase(c.sqMl[i]), mlBitsTable[c.sqMl[i]]);
        w.writeBits(s.litLen - lenBase(c.sqLl[i]), lenBitsTable[c.sqLl[i]]);
    }
    const last = n - 1;
    if (!fLl.rle) sL = ansInitState(c.tables[tabLl], c.sqLl[last]);
    if (!fOf.rle) sO = ansInitState(c.tables[to(last)], c.sqOf[last]);
    if (!fMl.rle) sM = ansInitState(c.tables[tm(last)], c.sqMl[last]);
    extras(last);
    foreach_reverse (i; 0 .. last)
    {
        if (!fOf.rle) ansEncode(w, c.tables[to(i)], sO, c.sqOf[i]);
        if (!fMl.rle) ansEncode(w, c.tables[tm(i)], sM, c.sqMl[i]);
        if (!fLl.rle) ansEncode(w, c.tables[tabLl], sL, c.sqLl[i]);
        extras(i);
    }
    if (hasAlign) ansFlush(w, fAl.log, sA);
    if (!fMl.rle) ansFlush(w, fMl.log, sM);
    if (!fOf.rle) ansFlush(w, fOf.log, sO);
    if (!fLl.rle) ansFlush(w, fLl.log, sL);
    auto r = w.finish();
    if (!r.ok || dst.length - pos < r.value)
        return false;
    dst[pos .. pos + r.value] = c.blockBuf[0 .. r.value];
    pos += r.value;
    return true;
}

/// Encode a compressed block body into `dst`. Fills `st` with the
/// block's statistics. Returns the size, or 0 if it does not fit.
private size_t encodeBlock(ref ZphEncContext c, scope const(ubyte)[] data,
    size_t bs, size_t be, size_t nseq, uint[4] reps, scope ubyte[] dst,
    ref ZphStats st) @safe
{
    const seqs = c.seqs[0 .. nseq];
    const nLit = collectLiterals(c, data, bs, be, seqs, reps);
    LitPlan plan;
    planLiterals(c, nLit, plan);
    version (ZphTrace)
    {
        zphTrace.blocks++;
        zphTrace.nLit += nLit;
        zphTrace.nSeq += nseq;
        if (plan.coding == ZphLitCoding.ans)
            zphTrace.modes[plan.sub][plan.ctx]++;
        else if (plan.coding == ZphLitCoding.raw)
            zphTrace.rawLit++;
        else
            zphTrace.rleLit++;
        foreach (q; seqs)
        {
            if (q.ofv < 4)
                zphTrace.rep[q.ofv]++;
            else
            {
                zphTrace.newOff++;
                const d = q.ofv - 3;
                if (offExtraBits(offCode(d)) >= 4)
                    zphTrace.align_[(d - offBase(offCode(d))) & 15]++;
            }
            if (q.ofv == 0 && q.matchLen == 1)
                zphTrace.shortRep++;
        }
    }

    version (ZphTrace) if (zphDumpOn)
    {
        size_t li = 0;
        void run(size_t cnt) @safe
        {
            foreach (k; 0 .. cnt)
            {
                zphDump ~= [c.litVal[li], c.litRef[li], c.litPrev[li],
                    c.litPos[li], cast(ubyte)(k < 255 ? k : 255)];
                li++;
            }
        }
        foreach (q; seqs)
            run(q.litLen);
        run(nLit - li);
        {
            size_t mp = bs;
            foreach (q; seqs)
            {
                mp += q.litLen;
                zphSeqDump ~= [q.litLen, q.matchLen, q.ofv, cast(uint) mp];
                mp += q.matchLen;
            }
            zphSeqDump ~= [uint.max, 0, 0, 0];
        }
        zphDump ~= [ubyte(0xFF), ubyte(0xFF), ubyte(0xFF), ubyte(0xFF), ubyte(0xFF)];
    }
    st = ZphStats.init;
    st.ctx = plan.ctx;
    st.sub = plan.sub;
    size_t pos = 0;
    if (!putVarint(dst, pos, nLit) || !putVarint(dst, pos, nseq))
        return 0;

    if (nLit > 0)
    {
        ensure(c.stored, nLit);
        ensure(c.tidx, nLit);
        foreach (i; 0 .. nLit)
        {
            const v = plan.sub ? (c.litVal[i] - c.litRef[i]) & 0xFF
                : c.litVal[i];
            c.stored[i] = cast(ubyte) v;
            c.tidx[i] = cast(ubyte) tableIndex(c, plan.ctx, i);
            st.lit[c.tidx[i]][v]++;
        }
        if (plan.coding == ZphLitCoding.raw)
            foreach (ref row; st.lit)
                row[] = 1;
        if (dst.length - pos < nLit + 4096)
            return 0;
        dst[pos++] = cast(ubyte)(plan.coding | (plan.sub ? 4 : 0)
            | (plan.ctx << 3));
        if (plan.coding == ZphLitCoding.raw)
        {
            dst[pos .. pos + nLit] = c.stored[0 .. nLit];
            pos += nLit;
        }
        else if (plan.coding == ZphLitCoding.rle)
            dst[pos++] = c.stored[0];
        else
        {
            const nt = zphContextTables[plan.ctx];
            foreach (t; 0 .. nt)
            {
                if (!putTable(dst, pos, plan.norm[t][], plan.log))
                    return 0;
                const e = buildAnsEncTable(c.tables[t], plan.norm[t][], 256,
                    plan.log);
                assert(e.ok);
            }
            ensure(c.blockBuf, nLit * 2 + 64);
            auto w = ZstdBackBitWriter(c.blockBuf);
            uint[4] state;
            foreach_reverse (i; 0 .. nLit)
            {
                const s = i & 3;
                if (i + 4 >= nLit)
                    state[s] = ansInitState(c.tables[c.tidx[i]], c.stored[i]);
                else
                    ansEncode(w, c.tables[c.tidx[i]], state[s], c.stored[i]);
            }
            foreach_reverse (k; 0 .. nLit < 4 ? nLit : 4)
                ansFlush(w, plan.log, state[k]);
            auto r = w.finish();
            if (!r.ok)
                return 0;
            if (!putVarint(dst, pos, r.value) || dst.length - pos < r.value)
                return 0;
            dst[pos .. pos + r.value] = c.blockBuf[0 .. r.value];
            pos += r.value;
        }
    }

    version (ZphTrace)
        zphTrace.litBytes += pos;
    const seqAt = pos;
    if (nseq > 0)
    {
        if (!encodeSequences(c, bs, seqs, dst, pos, st))
            return 0;
    }
    version (ZphTrace)
        zphTrace.seqBytes += pos - seqAt;
    return pos;
}

// ------------------------------------------------------------------ //
// Frame

/// Encode `input` as one ZPH frame into `dst` (at least
/// `zphEncodeBound(input.length)` bytes). `store` writes raw blocks.
Result!size_t zphEncodeFrame(ref ZphEncContext c, scope const(ubyte)[] input,
    scope ubyte[] dst, uint level, bool store = false) @safe
{
    if (dst.length < zphEncodeBound(input.length))
        return failure!size_t(ErrorKind.internal, "zph output buffer too small");
    const n = input.length;
    const p = zphLevelParams(level, n);
    const window = size_t(1) << p.windowLog;
    size_t pos = 0;
    dst[0 .. 4] = zphMagic[];
    dst[4] = zphVersion;
    dst[5] = zphFlagChecksum;
    dst[6] = cast(ubyte) p.windowLog;
    pos = 7;
    putVarint(dst, pos, n);

    if (c.tables.length < tabCount)
        c.tables = new AnsEncTable[tabCount];
    const blockSize = size_t(1) << p.blockLog;
    ensure(c.scratch, 2 * blockSize + 8192);

    scope ZphHashChain hc;
    scope ZphBinTree bt;
    if (!store)
    {
        if (p.parser == ZphParser.optimal)
            bt.init(input, p.hashLog, p.windowLog, p.depth, c.head, c.head3,
                c.son);
        else
            hc.init(input, p.hashLog, p.chainLog, p.depth, window, c.head,
                c.chain);
    }
    uint[4] reps = zphInitialReps;
    bool havePrices = false;

    void rawBlock(size_t bs, size_t be) @safe
    {
        dst[pos++] = ZphBlock.raw;
        putVarint(dst, pos, be - bs);
        dst[pos .. pos + (be - bs)] = input[bs .. be];
        pos += be - bs;
    }

    for (size_t bs = 0; bs < n;)
    {
        const be = n - bs < blockSize ? n : bs + blockSize;
        if (store)
        {
            rawBlock(bs, be);
            bs = be;
            continue;
        }
        bool same = true;
        foreach (b; input[bs + 1 .. be])
            if (b != input[bs])
            {
                same = false;
                break;
            }
        if (same && be - bs > 1)
        {
            dst[pos++] = ZphBlock.rle;
            putVarint(dst, pos, be - bs);
            dst[pos++] = input[bs];
            bs = be;
            continue;
        }

        const uint[4] startReps = reps;
        size_t nseq;
        if (p.parser == ZphParser.optimal)
        {
            collectMatches(c, bt, n, bs, be, p.niceLen);
            // Prices learnt from the previous block can lock the parser
            // into a poor parse that keeps reinforcing itself (on logs,
            // rep0 with literals in between instead of new offsets), so
            // with `tries` 2 blocks after the first also try fresh prices
            // and keep the smaller result.
            size_t parseFrom(bool fresh, ref uint[4] r)
            {
                if (fresh)
                    c.prices.defaults(input[bs .. be]);
                else
                    c.prices = c.carried;
                size_t ns;
                foreach (pass; 0 .. p.passes)
                {
                    r = startReps;
                    ns = optimalParse(c, input, bs, be, r, p.niceLen, window);
                    if (pass + 1 < p.passes)
                    {
                        ZphStats st;
                        encodeBlock(c, input, bs, be, ns, startReps,
                            c.scratch, st);
                        c.prices.build(st);
                    }
                }
                return ns;
            }
            nseq = parseFrom(!havePrices, reps);
            if (havePrices && p.tries > 1)
            {
                ZphStats st;
                const szA = encodeBlock(c, input, bs, be, nseq, startReps,
                    c.scratch, st);
                ensure(c.seqsAlt, nseq);
                c.seqsAlt[0 .. nseq] = c.seqs[0 .. nseq];
                const nA = nseq;
                const uint[4] repsA = reps;
                nseq = parseFrom(true, reps);
                const szB = encodeBlock(c, input, bs, be, nseq, startReps,
                    c.scratch, st);
                version (ZphTrace)
                    zphTrace.freshWins += szB != 0 && (szA == 0 || szB < szA);
                if (szA != 0 && (szB == 0 || szA <= szB))
                {
                    c.seqs[0 .. nA] = c.seqsAlt[0 .. nA];
                    nseq = nA;
                    reps = repsA;
                }
            }
        }
        else
            nseq = lazyParse(c, hc, input, bs, be, reps, p, window);

        version (ZphTrace)
        {
            uint[4] rr = startReps;
            size_t q = bs;
            foreach (si, sq; c.seqs[0 .. nseq])
            {
                q += sq.litLen;
                const d = applyOffset(rr, sq.ofv);
                assert(d <= q && d <= window, "bad offset");
                foreach (k; 0 .. sq.matchLen)
                    if (input[q + k] != input[q + k - d])
                    {
                        debug { import std.stdio : stderr; stderr.writefln("FALSO match bloco %s seq %s pos %s len %s ofv %s d %s k %s",
                            bs, si, q, sq.matchLen, sq.ofv, d, k); }
                        assert(0);
                    }
                q += sq.matchLen;
            }
            assert(q <= be);
            assert(rr == reps, "reps diverge");
        }
        ZphStats st;
        const sz = encodeBlock(c, input, bs, be, nseq, startReps, c.scratch, st);
        // Block header: type, size, compressed size.
        ubyte[24] hdr;
        size_t hl = 1;
        hdr[0] = ZphBlock.compressed;
        putVarint(hdr[], hl, be - bs);
        putVarint(hdr[], hl, sz);
        if (sz == 0 || sz + hl >= be - bs + 4)
        {
            rawBlock(bs, be);
            reps = startReps;
        }
        else
        {
            dst[pos .. pos + hl] = hdr[0 .. hl];
            pos += hl;
            dst[pos .. pos + sz] = c.scratch[0 .. sz];
            pos += sz;
            c.carried.build(st);
            havePrices = true;
        }
        bs = be;
    }
    const h = xxh64(input);
    foreach (i; 0 .. 8)
        dst[pos++] = cast(ubyte)(h >> (8 * i));
    return success(pos);
}

// ------------------------------------------------------------------ //
// Tests

version (unittest)
{
    import zipd.compressor.zph_dec : zphDecode;

    private void roundTrip(scope const(ubyte)[] input, uint level)
    {
        ZphEncContext c;
        auto buf = new ubyte[zphEncodeBound(input.length)];
        auto r = zphEncodeFrame(c, input, buf, level);
        assert(r.ok, r.error.message);
        auto outp = new ubyte[input.length + 1];
        auto d = zphDecode(buf[0 .. r.value], outp);
        assert(d.ok, d.error.message);
        assert(d.value.produced == input.length);
        assert(outp[0 .. input.length] == input);
    }
}

@safe unittest
{
    roundTrip([], 6);
    roundTrip(cast(const(ubyte)[]) "a", 1);
    roundTrip(cast(const(ubyte)[]) "abcabcabcabcabcabcabcabcabcabc", 9);
    ubyte[300000] d;
    uint x = 7;
    foreach (i, ref b; d)
    {
        x = x * 1103515245 + 12345;
        // Records of 12 bytes with a counter and a little noise.
        const k = i % 12;
        b = k < 4 ? cast(ubyte)((i / 12) >> (8 * k))
            : k < 8 ? cast(ubyte)("REC:"[k - 4])
            : cast(ubyte)((x >> 16) % 3);
    }
    foreach (level; 1 .. 10)
        roundTrip(d[], level);
    // Long runs cross blocks, RLE blocks, raw blocks.
    auto big = new ubyte[3 << 20];
    foreach (i, ref b; big)
    {
        x = x * 1103515245 + 12345;
        b = i < (1 << 20) ? 0 : i < (2 << 20) ? cast(ubyte)(x >> 24)
            : cast(ubyte)(i % 251);
    }
    roundTrip(big, 3);
    roundTrip(big, 5);
}

@safe unittest
{
    // Under adversarial prices (a literal plus the code of a one-literal
    // run cheaper than the code of an empty run, which made the literal
    // step go negative and wrap in an earlier version, and then emit a
    // repeat match the data did not contain on a 4 MB log), every match
    // the parser emits must exist in the data.
    auto d = new ubyte[1 << 17];
    uint x = 99;
    foreach (i, ref b; d)
    {
        x = x * 1103515245 + 12345;
        b = (x >> 28) < 3 ? cast(ubyte)(x >> 16)
            : i >= 1000 ? d[i - 1 - (x >> 22) % 900] : cast(ubyte) i;
    }
    ZphEncContext c;
    scope ZphBinTree bt;
    bt.init(d, 16, 17, 16, c.head, c.head3, c.son);
    collectMatches(c, bt, d.length, 0, d.length, 32);
    c.prices.defaults(d);
    // An empty literal run dearer than a one-literal run plus its literal.
    foreach (k, ref p; c.prices.ll)
        p = k == 0 ? 10 * priceOne : priceOne / 8;
    foreach (ref t; c.prices.lit)
        t[] = priceOne / 8;
    uint[4] reps = zphInitialReps;
    const n = optimalParse(c, d, 0, d.length, reps, 32, d.length);
    uint[4] rr = zphInitialReps;
    size_t q = 0;
    foreach (sq; c.seqs[0 .. n])
    {
        q += sq.litLen;
        const dist = applyOffset(rr, sq.ofv);
        assert(dist <= q);
        assert(d[q .. q + sq.matchLen] == d[q - dist .. q - dist + sq.matchLen]);
        q += sq.matchLen;
    }
    assert(q <= d.length && rr == reps);
}
