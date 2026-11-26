/**
 * tANS (FSE) tables for the ZPH format.
 *
 * The algorithms are zstd's (RFC 8878 §4.1): count normalization, the
 * table description, the cell spread and the encode/decode steps. ZPH
 * needs larger tables than zstd allows (up to 2048 states, for literals),
 * so this module keeps its own copy instead of widening zstd's.
 *
 * Prices are in 1/256 bit, computed with integers only, so the encoder's
 * choices never depend on the host's floating point.
 */
module zipd.compressor.zph_ans;

import core.bitop : bsr;

import zipd.compressor.bitreader : BitReader;
import zipd.compressor.errors : Result, ErrorKind, ErrorInfo, noError,
    success, failure;
import zipd.compressor.zstd_bitstream : ZstdBackBitWriter;

@safe:

/// Largest accuracy log of any ZPH table.
enum uint ansMaxLog = 11;
/// Largest table.
enum uint ansMaxSize = 1u << ansMaxLog;
/// Smallest accuracy log.
enum uint ansMinLog = 5;

/// One decoding cell.
struct AnsCell
{
    ushort newState;
    ubyte  symbol;
    ubyte  nbBits;
}

/// Decoding table.
struct AnsDecTable
{
    uint log;
    AnsCell[ansMaxSize] cells;
}

/// Per-symbol encoding constants.
struct AnsSymbolTT
{
    int deltaNbBits;
    int deltaFindState;
}

/// Encoding table.
struct AnsEncTable
{
    uint log;
    ushort[ansMaxSize] stateTable;
    AnsSymbolTT[256] symbolTT;
}

private ErrorInfo corrupt(string m) pure nothrow @nogc
{
    return ErrorInfo(ErrorKind.corruptInput, m);
}

// ------------------------------------------------------------------ //
// Decoding

/// Parse a table description (zstd's format, 4-bit accuracy log first)
/// from the start of `src` into `norm`. Returns the bytes it occupies.
Result!size_t readAnsDescription(scope const(ubyte)[] src, uint maxLog,
    uint maxSymbols, ref short[256] norm, out uint log,
    out uint symbolCount) pure nothrow @nogc
{
    enum msg = "invalid ZPH table description";
    auto br = BitReader(src);
    uint v;
    if (!br.readBits(4, v))
        return failure!size_t(ErrorKind.corruptInput, msg);
    const acc = v + ansMinLog;
    if (acc > maxLog || acc > ansMaxLog)
        return failure!size_t(ErrorKind.corruptInput,
            "ZPH table accuracy log too large");
    norm[] = 0;
    log = acc;

    int remaining = (1 << acc) + 1;
    int threshold = 1 << acc;
    uint nbBits = acc + 1;
    uint sym = 0;
    bool prevZero = false;
    while (remaining > 1)
    {
        if (prevZero)
        {
            while (true)
            {
                if (!br.readBits(2, v))
                    return failure!size_t(ErrorKind.corruptInput, msg);
                sym += v;
                if (sym > maxSymbols)
                    return failure!size_t(ErrorKind.corruptInput, msg);
                if (v != 3)
                    break;
            }
            prevZero = false;
        }
        const maxv = (2 * threshold - 1) - remaining;
        uint low;
        if (!br.readBits(nbBits - 1, low))
            return failure!size_t(ErrorKind.corruptInput, msg);
        int count;
        if (cast(int) low < maxv)
            count = cast(int) low;
        else
        {
            uint hi;
            if (!br.readBits(1, hi))
                return failure!size_t(ErrorKind.corruptInput, msg);
            const full = cast(int)(low | (hi << (nbBits - 1)));
            count = full >= threshold ? full - maxv : full;
        }
        count--;
        remaining -= count < 0 ? -count : count;
        if (remaining < 1 || sym >= maxSymbols)
            return failure!size_t(ErrorKind.corruptInput, msg);
        norm[sym++] = cast(short) count;
        prevZero = count == 0;
        while (remaining < threshold)
        {
            nbBits--;
            threshold >>= 1;
        }
    }
    symbolCount = sym;
    return success(br.bytesConsumed);
}

/// Build the decoding table for `norm[0 .. symbolCount]`.
ErrorInfo buildAnsDecTable(ref AnsDecTable t, scope const(short)[] norm,
    uint symbolCount, uint log) pure nothrow @nogc
{
    if (log < ansMinLog || log > ansMaxLog || symbolCount > 256
        || symbolCount > norm.length)
        return corrupt("bad ZPH table parameters");
    const size = 1u << log;
    t.log = log;

    ushort[256] next;
    int high = cast(int) size - 1;
    foreach (s; 0 .. symbolCount)
    {
        if (norm[s] == -1)
        {
            t.cells[high--].symbol = cast(ubyte) s;
            next[s] = 1;
        }
        else
            next[s] = cast(ushort) norm[s];
    }
    const step = (size >> 1) + (size >> 3) + 3;
    const mask = size - 1;
    uint pos = 0;
    foreach (s; 0 .. symbolCount)
    {
        if (norm[s] <= 0)
            continue;
        foreach (i; 0 .. cast(uint) norm[s])
        {
            t.cells[pos].symbol = cast(ubyte) s;
            pos = (pos + step) & mask;
            while (cast(int) pos > high)
                pos = (pos + step) & mask;
        }
    }
    if (pos != 0)
        return corrupt("ZPH table counts do not fill the table");
    foreach (u; 0 .. size)
    {
        const s = t.cells[u].symbol;
        const ns = next[s]++;
        const nb = log - cast(uint) bsr(cast(uint) ns);
        t.cells[u].nbBits = cast(ubyte) nb;
        t.cells[u].newState = cast(ushort)((cast(uint) ns << nb) - size);
    }
    return noError;
}

// ------------------------------------------------------------------ //
// Encoding

/// Accuracy log for `srcSize` symbols whose largest is `maxSymbol`
/// (zstd's heuristic), between `ansMinLog` and `maxLog`.
uint chooseAnsLog(uint maxLog, size_t srcSize, uint maxSymbol)
    pure nothrow @nogc
{
    const minBitsSrc = (srcSize > 0 ? cast(uint) bsr(srcSize) : 0) + 1;
    const minBitsSym = (maxSymbol > 0 ? cast(uint) bsr(maxSymbol) : 0) + 2;
    const minBits = minBitsSrc < minBitsSym ? minBitsSrc : minBitsSym;
    const lg = srcSize > 1 ? cast(uint) bsr(srcSize - 1) : 0;
    const maxBitsSrc = lg > 2 ? lg - 2 : 0;
    uint tl = maxLog;
    if (maxBitsSrc < tl)
        tl = maxBitsSrc;
    if (minBits > tl)
        tl = minBits;
    if (tl < ansMinLog)
        tl = ansMinLog;
    if (tl > maxLog)
        tl = maxLog;
    return tl;
}

/// Normalize `counts[0 .. symbolCount]` (summing to `total`) to
/// `1 << log`, giving every present symbol at least one cell. The slots
/// left over after rounding go, one at a time, where they save the most
/// bits (or cost the fewest).
ErrorInfo normalizeAnsCounts(scope const(uint)[] counts, uint symbolCount,
    size_t total, uint log, ref short[256] norm) pure nothrow @nogc
{
    const size = 1u << log;
    uint present = 0;
    foreach (s; 0 .. symbolCount)
        if (counts[s] != 0)
            present++;
    if (present > size || total == 0)
        return ErrorInfo(ErrorKind.internal, "ZPH alphabet exceeds table");
    norm[] = 0;
    uint sum = 0;
    foreach (s; 0 .. symbolCount)
    {
        if (counts[s] == 0)
            continue;
        uint v = cast(uint)((cast(ulong) counts[s] * size) / total);
        if (v < 1)
            v = 1;
        norm[s] = cast(short) v;
        sum += v;
    }
    // A symbol seen `c` times with `n` cells costs `c * log2(size / n)`:
    // log2((n + 1) / n) is close to 2 / (2n + 1), log2(n / (n - 1)) to
    // 2 / (2n - 1). Counts fit 32 bits and cells 12, so no overflow.
    while (sum != size)
    {
        const grow = sum < size;
        uint best = uint.max;
        ulong bestNum = 0, bestDen = 1;
        foreach (s; 0 .. symbolCount)
        {
            const n = norm[s];
            if (n == 0 || (!grow && n == 1))
                continue;
            const ulong num = counts[s];
            const ulong den = grow ? 2 * n + 1 : 2 * n - 1;
            const better = grow ? num * bestDen > bestNum * den
                : num * bestDen < bestNum * den;
            if (best == uint.max || better)
            {
                best = s;
                bestNum = num;
                bestDen = den;
            }
        }
        if (best == uint.max)
            return ErrorInfo(ErrorKind.internal, "ZPH normalization failed");
        norm[best] += grow ? 1 : -1;
        sum += grow ? 1 : -1;
    }
    return noError;
}

/// Serialize the description of `norm[0 .. symbolCount]`. The last
/// symbol must be non-zero. Returns the bytes written.
Result!size_t writeAnsDescription(scope const(short)[] norm,
    uint symbolCount, uint log, scope ubyte[] dst) pure nothrow @nogc
{
    ulong acc = 0;
    uint nbits = 0;
    size_t pos = 0;
    bool overflow = false;

    void put(uint value, uint n) pure nothrow @nogc @safe
    {
        acc |= cast(ulong) value << nbits;
        nbits += n;
        while (nbits >= 8)
        {
            if (pos >= dst.length)
            {
                overflow = true;
                return;
            }
            dst[pos++] = cast(ubyte)(acc & 0xFF);
            acc >>= 8;
            nbits -= 8;
        }
    }

    put(log - ansMinLog, 4);
    int remaining = (1 << log) + 1;
    int threshold = 1 << log;
    uint nb = log + 1;
    uint sym = 0;
    bool prevZero = false;
    while (remaining > 1)
    {
        if (prevZero)
        {
            const start = sym;
            while (sym < symbolCount && norm[sym] == 0)
                sym++;
            uint n0 = sym - start;
            while (n0 >= 3)
            {
                put(3, 2);
                n0 -= 3;
            }
            put(n0, 2);
            prevZero = false;
        }
        if (sym >= symbolCount)
            return failure!size_t(ErrorKind.internal, "bad ZPH counts");
        int count = norm[sym++];
        const maxv = (2 * threshold - 1) - remaining;
        remaining -= count < 0 ? -count : count;
        count++;
        if (count >= threshold)
            count += maxv;
        put(cast(uint) count, count < maxv ? nb - 1 : nb);
        prevZero = count == 1;
        if (remaining < 1)
            return failure!size_t(ErrorKind.internal, "bad ZPH counts");
        while (remaining < threshold)
        {
            nb--;
            threshold >>= 1;
        }
    }
    if (nbits > 0)
    {
        if (pos >= dst.length)
            overflow = true;
        else
            dst[pos++] = cast(ubyte)(acc & 0xFF);
    }
    if (overflow)
        return failure!size_t(ErrorKind.internal,
            "ZPH description buffer too small");
    return success(pos);
}

/// Build the encoding table for `norm[0 .. symbolCount]`.
ErrorInfo buildAnsEncTable(ref AnsEncTable ct, scope const(short)[] norm,
    uint symbolCount, uint log) pure nothrow @nogc
{
    if (log < ansMinLog || log > ansMaxLog || symbolCount > 256)
        return ErrorInfo(ErrorKind.internal, "bad ZPH table parameters");
    const size = 1u << log;
    const mask = size - 1;
    const step = (size >> 1) + (size >> 3) + 3;
    ct.log = log;

    ubyte[ansMaxSize] tableSymbol;
    uint[257] cumul;
    int high = cast(int) size - 1;
    foreach (u; 1 .. symbolCount + 1)
    {
        if (norm[u - 1] == -1)
        {
            cumul[u] = cumul[u - 1] + 1;
            tableSymbol[high--] = cast(ubyte)(u - 1);
        }
        else
            cumul[u] = cumul[u - 1] + (norm[u - 1] > 0 ? norm[u - 1] : 0);
    }
    uint position = 0;
    foreach (s; 0 .. symbolCount)
    {
        if (norm[s] <= 0)
            continue;
        foreach (i; 0 .. cast(uint) norm[s])
        {
            tableSymbol[position] = cast(ubyte) s;
            position = (position + step) & mask;
            while (cast(int) position > high)
                position = (position + step) & mask;
        }
    }
    if (position != 0)
        return ErrorInfo(ErrorKind.internal, "ZPH counts do not fill table");
    foreach (u; 0 .. size)
    {
        const s = tableSymbol[u];
        ct.stateTable[cumul[s]++] = cast(ushort)(size + u);
    }
    int total = 0;
    foreach (s; 0 .. 256)
    {
        const n = s < symbolCount ? norm[s] : 0;
        if (n == 0)
        {
            ct.symbolTT[s].deltaNbBits = cast(int)(((log + 1) << 16) - size);
            ct.symbolTT[s].deltaFindState = 0;
        }
        else if (n == -1 || n == 1)
        {
            ct.symbolTT[s].deltaNbBits = cast(int)((log << 16) - size);
            ct.symbolTT[s].deltaFindState = total - 1;
            total++;
        }
        else
        {
            const maxBitsOut = log - cast(uint) bsr(cast(uint)(n - 1));
            const minStatePlus = cast(uint) n << maxBitsOut;
            ct.symbolTT[s].deltaNbBits =
                cast(int)((maxBitsOut << 16) - minStatePlus);
            ct.symbolTT[s].deltaFindState = total - n;
            total += n;
        }
    }
    return noError;
}

/// State for the first symbol encoded (no bits).
uint ansInitState(ref const AnsEncTable ct, uint symbol) pure nothrow @nogc
{
    const tt = ct.symbolTT[symbol];
    const nb = cast(uint)(tt.deltaNbBits + (1 << 15)) >> 16;
    const st = (nb << 16) - cast(uint) tt.deltaNbBits;
    return ct.stateTable[cast(int)(st >> nb) + tt.deltaFindState];
}

/// Encode `symbol`, emitting the bits of the previous state.
void ansEncode(ref ZstdBackBitWriter w, ref const AnsEncTable ct,
    ref uint state, uint symbol) pure nothrow @nogc
{
    const tt = ct.symbolTT[symbol];
    const nb = (state + cast(uint) tt.deltaNbBits) >> 16;
    w.writeBits(state, nb);
    state = ct.stateTable[cast(int)(state >> nb) + tt.deltaFindState];
}

/// Write a final state (`log` bits).
void ansFlush(ref ZstdBackBitWriter w, uint log, uint state)
    pure nothrow @nogc
{
    w.writeBits(state, log);
}

// ------------------------------------------------------------------ //
// Prices

/// Bit cost unit: prices are in 1/256 bit.
enum uint priceOne = 256;

/// `log2(x) * 256` for `x >= 1`, rounded down, integers only.
uint log2Price(ulong x) pure nothrow @nogc
{
    if (x <= 1)
        return 0;
    const b = cast(uint) bsr(x);
    // Mantissa in Q16, in [1, 2).
    ulong m = b >= 16 ? x >> (b - 16) : x << (16 - b);
    uint f = 0;
    foreach (i; 0 .. 8)
    {
        m = (m * m) >> 16;
        f <<= 1;
        if (m >= (2UL << 16))
        {
            m >>= 1;
            f |= 1;
        }
    }
    return b * priceOne + f;
}

/// Bits (in 1/256) to code `counts` with table `norm` of `1 << log`
/// cells. Every counted symbol must have a non-zero `norm`.
ulong ansCodedCost(scope const(uint)[] counts, uint symbolCount,
    scope const(short)[] norm, uint log) pure nothrow @nogc
{
    ulong c = 0;
    const full = log * priceOne;
    foreach (s; 0 .. symbolCount)
    {
        if (counts[s] == 0)
            continue;
        const n = norm[s] < 0 ? 1 : norm[s];
        c += cast(ulong) counts[s] * (full - log2Price(cast(uint) n));
    }
    return c;
}

// ------------------------------------------------------------------ //
// Tests

version (unittest)
{
    import zipd.compressor.zstd_bitstream : ZstdBackBitReader;

    /// Encode `syms` with one state, decode them back.
    private void roundTrip(scope const(ubyte)[] syms, uint maxLog)
    {
        uint[256] cnt;
        uint maxSym = 0;
        foreach (s; syms)
        {
            cnt[s]++;
            if (s > maxSym)
                maxSym = s;
        }
        const log = chooseAnsLog(maxLog, syms.length, maxSym);
        short[256] norm;
        assert(normalizeAnsCounts(cnt[], maxSym + 1, syms.length, log,
            norm).ok);
        ubyte[600] desc;
        auto dw = writeAnsDescription(norm[], maxSym + 1, log, desc[]);
        assert(dw.ok);
        short[256] back;
        uint log2, nsym;
        auto dr = readAnsDescription(desc[0 .. dw.value], ansMaxLog, 256,
            back, log2, nsym);
        assert(dr.ok && dr.value == dw.value && log2 == log);
        assert(back[0 .. nsym] == norm[0 .. nsym]);

        auto et = new AnsEncTable;
        auto dt = new AnsDecTable;
        assert(buildAnsEncTable(*et, norm[], maxSym + 1, log).ok);
        assert(buildAnsDecTable(*dt, back[], nsym, log).ok);

        auto buf = new ubyte[syms.length * 2 + 16];
        auto w = ZstdBackBitWriter(buf);
        uint st = ansInitState(*et, syms[$ - 1]);
        foreach_reverse (s; syms[0 .. $ - 1])
            ansEncode(w, *et, st, s);
        ansFlush(w, log, st);
        auto n = w.finish();
        assert(n.ok);

        auto rd = ZstdBackBitReader.create(buf[0 .. n.value]).value;
        uint x;
        assert(rd.readBits(log, x));
        foreach (i, s; syms)
        {
            const c = dt.cells[x];
            assert(c.symbol == s);
            if (i + 1 < syms.length)
            {
                uint b;
                assert(rd.readBits(c.nbBits, b));
                x = c.newState + b;
            }
        }
        assert(rd.isFinished());
    }
}

@safe unittest
{
    roundTrip(cast(const(ubyte)[]) "abracadabra, abracadabra, alakazam!", 11);
    ubyte[5000] skew;
    foreach (i, ref b; skew)
        b = cast(ubyte)(i % 7 == 0 ? i & 0xFF : i % 3);
    roundTrip(skew[], 11);
    foreach (ref b; skew)
        b &= 31;
    roundTrip(skew[], 6);
    ubyte[3000] all;
    foreach (i, ref b; all)
        b = cast(ubyte)(i * 31 + (i >> 3));
    roundTrip(all[], 11);
    // A single symbol owns the whole table and costs nothing.
    ubyte[100] one = 42;
    roundTrip(one[], 11);
}

@safe unittest
{
    assert(log2Price(1) == 0);
    assert(log2Price(2) == 256);
    assert(log2Price(1024) == 10 * 256);
    // log2(3) = 1.58496 -> 405.75
    assert(log2Price(3) == 405);
    assert(log2Price(1UL << 40) == 40 * 256);
}

@safe unittest
{
    short[256] n;
    uint log, ns;
    ubyte[1] junk = [0xFF];
    assert(!readAnsDescription(junk[], ansMaxLog, 256, n, log, ns).ok);
}
