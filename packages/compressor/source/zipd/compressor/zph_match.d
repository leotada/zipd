/**
 * Match finders for the ZPH encoder.
 *
 *  - `ZphHashChain`: a hash chain over 4-byte prefixes, for the greedy
 *    and lazy levels.
 *  - `ZphBinTree`: a binary tree per 4-byte hash, as LZMA's bt4 and zstd's
 *    btopt use. Each search returns every match longer than the previous
 *    one, which is what optimal parsing needs, and inserts the position.
 *
 * Positions are indices into the frame input; the input is in memory.
 */
module zipd.compressor.zph_match;

@safe:

enum uint zphNoPos = uint.max;

/// One match: length and distance.
struct ZphMatch
{
    uint len;
    uint dist;
}

private uint load32(scope const(ubyte)[] d, size_t p) pure nothrow @nogc
{
    return d[p] | (cast(uint) d[p + 1] << 8) | (cast(uint) d[p + 2] << 16)
        | (cast(uint) d[p + 3] << 24);
}

private uint hash4(scope const(ubyte)[] d, size_t p, uint bits)
    pure nothrow @nogc
{
    return (load32(d, p) * 2654435761u) >> (32 - bits);
}

private uint hash3(scope const(ubyte)[] d, size_t p, uint bits)
    pure nothrow @nogc
{
    const v = d[p] | (cast(uint) d[p + 1] << 8) | (cast(uint) d[p + 2] << 16);
    return ((v << 8) * 2654435761u) >> (32 - bits);
}

private ulong load64(scope const(ubyte)[] d, size_t p) pure nothrow @nogc
{
    pragma(inline, true);
    const ubyte[8] b = d[p .. p + 8];
    return b[0] | (cast(ulong) b[1] << 8) | (cast(ulong) b[2] << 16)
        | (cast(ulong) b[3] << 24) | (cast(ulong) b[4] << 32)
        | (cast(ulong) b[5] << 40) | (cast(ulong) b[6] << 48)
        | (cast(ulong) b[7] << 56);
}

/// Length of the common prefix of `d[a .. ]` and `d[b .. ]`, at most
/// `limit`. Compares eight bytes at a time.
uint zphCommonLen(scope const(ubyte)[] d, size_t a, size_t b, size_t limit)
    pure nothrow @nogc
{
    pragma(inline, true);
    import core.bitop : bsf;

    size_t k = 0;
    while (k + 8 <= limit)
    {
        const x = load64(d, a + k) ^ load64(d, b + k);
        if (x != 0)
            return cast(uint)(k + (bsf(x) >> 3));
        k += 8;
    }
    while (k < limit && d[a + k] == d[b + k])
        k++;
    return cast(uint) k;
}

/// Hash chain over 4-byte prefixes.
struct ZphHashChain
{
    private const(ubyte)[] data;
    private uint[] head;
    private uint[] chain;
    private uint hashLog;
    private size_t chainMask;
    private size_t window;
    private size_t next;
    uint depth;

    void init(return scope const(ubyte)[] input, uint hashLog_,
        uint chainLog, uint depth_, size_t window_, ref uint[] headBuf,
        ref uint[] chainBuf) pure nothrow scope
    {
        data = input;
        hashLog = hashLog_;
        depth = depth_;
        window = window_;
        next = 0;
        const hs = size_t(1) << hashLog;
        const cs = size_t(1) << chainLog;
        if (headBuf.length < hs)
            headBuf = new uint[hs];
        if (chainBuf.length < cs)
            chainBuf = new uint[cs];
        head = headBuf[0 .. hs];
        chain = chainBuf[0 .. cs];
        head[] = zphNoPos;
        chainMask = cs - 1;
    }

    /// Insert every position before `pos` not inserted yet.
    void insertUpTo(size_t pos) pure nothrow @nogc scope
    {
        const lastOk = data.length >= 4 ? data.length - 3 : 0;
        const stop = pos < lastOk ? pos : lastOk;
        for (; next < stop; next++)
        {
            const h = hash4(data, next, hashLog);
            chain[next & chainMask] = head[h];
            head[h] = cast(uint) next;
        }
        if (next < pos)
            next = pos;
    }

    /// Longest match at `pos` (inserted or not), of at most `limit`
    /// bytes. Ties keep the nearest.
    ZphMatch longest(size_t pos, size_t limit) const pure nothrow @nogc scope
    {
        ZphMatch best;
        if (limit < 4 || pos + 4 > data.length)
            return best;
        uint cand = head[hash4(data, pos, hashLog)];
        const minPos = pos > window ? pos - window : 0;
        const chainLow = pos > chainMask ? pos - chainMask : 0;
        foreach (i; 0 .. depth)
        {
            if (cand == zphNoPos || cand >= pos || cand < minPos
                || cand < chainLow)
                break;
            if (data[cand + best.len] == data[pos + best.len] || best.len == 0)
            {
                const len = zphCommonLen(data, cand, pos, limit);
                if (len > best.len)
                {
                    best = ZphMatch(len, cast(uint)(pos - cand));
                    if (len >= limit)
                        break;
                }
            }
            cand = chain[cand & chainMask];
        }
        return best;
    }
}

/// Binary-tree match finder.
struct ZphBinTree
{
    private const(ubyte)[] data;
    private uint[] head;
    private uint[] head3;
    private uint[] son;
    private uint hashLog;
    private size_t cyclicMask;
    private size_t cyclicSize;
    uint depth;

    private enum uint hash3Log = 16;

    void init(return scope const(ubyte)[] input, uint hashLog_,
        uint windowLog, uint depth_, ref uint[] headBuf, ref uint[] head3Buf,
        ref uint[] sonBuf) pure nothrow scope
    {
        data = input;
        hashLog = hashLog_;
        depth = depth_;
        size_t cs = 1;
        while (cs < input.length && cs < (size_t(1) << windowLog))
            cs <<= 1;
        cyclicSize = cs;
        cyclicMask = cs - 1;
        const hs = size_t(1) << hashLog;
        if (headBuf.length < hs)
            headBuf = new uint[hs];
        if (head3Buf.length < (1u << hash3Log))
            head3Buf = new uint[1u << hash3Log];
        if (sonBuf.length < 2 * cs)
            sonBuf = new uint[2 * cs];
        head = headBuf[0 .. hs];
        head3 = head3Buf[0 .. 1u << hash3Log];
        son = sonBuf[0 .. 2 * cs];
        head[] = zphNoPos;
        head3[] = zphNoPos;
    }

    /// Insert `pos` and store its matches of 3 bytes or more, each longer
    /// than the previous, in `out_`. Lengths stop at `lenLimit` (which
    /// must not pass the input end). Returns the number stored.
    size_t find(size_t pos, uint lenLimit, scope ZphMatch[] out_)
        pure nothrow @nogc scope
    {
        if (lenLimit < 4 || pos + 4 > data.length)
            return 0;
        size_t n = 0;
        uint maxLen = 2;

        void record(uint len, size_t dist) pure nothrow @nogc @safe
        {
            if (n < out_.length)
                out_[n++] = ZphMatch(len, cast(uint) dist);
            else
                out_[n - 1] = ZphMatch(len, cast(uint) dist);
        }

        // Nearest 3-byte match, which the 4-byte tree cannot see.
        const h3 = hash3(data, pos, hash3Log);
        const c3 = head3[h3];
        head3[h3] = cast(uint) pos;
        if (c3 != zphNoPos && pos - c3 < cyclicSize
            && data[c3] == data[pos] && data[c3 + 1] == data[pos + 1]
            && data[c3 + 2] == data[pos + 2])
        {
            const len = 3 + zphCommonLen(data, c3 + 3, pos + 3, lenLimit - 3);
            maxLen = len;
            record(len, pos - c3);
        }

        const h = hash4(data, pos, hashLog);
        size_t cur = head[h];
        head[h] = cast(uint) pos;
        size_t ptr0 = ((pos & cyclicMask) << 1) + 1;
        size_t ptr1 = (pos & cyclicMask) << 1;
        uint len0 = 0, len1 = 0;
        uint cnt = depth;
        while (true)
        {
            if (cur == zphNoPos || pos - cur >= cyclicSize || cnt-- == 0)
            {
                son[ptr0] = son[ptr1] = zphNoPos;
                break;
            }
            const cp = (cur & cyclicMask) << 1;
            uint len = len0 < len1 ? len0 : len1;
            if (data[cur + len] == data[pos + len])
            {
                len++;
                if (len < lenLimit)
                    len += zphCommonLen(data, cur + len, pos + len,
                        lenLimit - len);
                if (len > maxLen)
                {
                    maxLen = len;
                    record(len, pos - cur);
                }
                if (len >= lenLimit)
                {
                    son[ptr1] = son[cp];
                    son[ptr0] = son[cp + 1];
                    break;
                }
            }
            if (data[cur + len] < data[pos + len])
            {
                son[ptr1] = cast(uint) cur;
                ptr1 = cp + 1;
                cur = son[ptr1];
                len1 = len;
            }
            else
            {
                son[ptr0] = cast(uint) cur;
                ptr0 = cp;
                cur = son[ptr0];
                len0 = len;
            }
        }
        return n;
    }
}

@safe unittest
{
    // Every reported match is real, and lengths increase.
    ubyte[20000] d;
    uint x = 12345;
    foreach (i, ref b; d)
    {
        x = x * 1103515245 + 12345;
        b = cast(ubyte)((x >> 16) % 4 + (i % 97 < 10 ? 'a' : 'A'));
    }
    uint[] h, h3, s;
    scope ZphBinTree t;
    t.init(d[], 12, 14, 32, h, h3, s);
    ZphMatch[16] m;
    size_t found = 0;
    foreach (pos; 0 .. d.length)
    {
        const lim = d.length - pos < 64 ? cast(uint)(d.length - pos) : 64;
        const n = t.find(pos, lim, m[]);
        uint prev = 0;
        foreach (k; 0 .. n)
        {
            assert(m[k].len > prev && m[k].len <= lim && m[k].dist <= pos);
            assert(d[pos .. pos + m[k].len] == d[pos - m[k].dist .. pos - m[k].dist + m[k].len]);
            prev = m[k].len;
        }
        found += n;
    }
    assert(found > d.length);

    uint[] hb, cb;
    scope ZphHashChain c;
    c.init(d[], 12, 14, 16, 1 << 14, hb, cb);
    size_t hits = 0;
    foreach (pos; 0 .. d.length - 8)
    {
        c.insertUpTo(pos);
        const best = c.longest(pos, d.length - pos);
        if (best.len >= 4)
        {
            assert(d[pos .. pos + best.len] == d[pos - best.dist .. pos - best.dist + best.len]);
            hits++;
        }
    }
    assert(hits > d.length / 2);
}
