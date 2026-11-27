/**
 * ZPH v2 4-state Interleaved Forward-LSB tANS (FSE-style) entropy codec.
 *
 * Uses 12-bit probability scaling (probLog in 5..12, max 16 KiB total L1d LUT),
 * byte-aligned normalized table descriptions shared with zph_table, 4-byte packed
 * decoder LUT entries (zero multiplications on decode), pre-baked ctxMap O1 LUTs,
 * and a Reverse-LSB bitwriter paired with a sequential forward-LE 64-bit load reader.
 *
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_tans;

import core.bitop : bsr;
import zipd.compressor.errors;
import zipd.compressor.zph_table;

@safe:

enum uint tansMinLog = zphMinLog; // 5
enum uint tansMaxLog = zphMaxLog; // 12
enum uint tansMaxLutEntries = zphMaxLutEntries; // 4096 (16 KiB at 4 B/cell)
enum uint tansMaxTables = 16;
enum size_t tansO1ParallelThreshold = 64;
enum uint tansO1NumTables = 8;
enum uint tansO1CtxShift = 5; // top 3 bits of prev byte -> 0..7

/// Maximum allowed `probLog` for a family of `numTables` tables (<= 16 KiB L1d).
alias tansMaxLogForTables = zphMaxLogForTables;
alias chooseTansLog = chooseTableLog;
alias normalizeTansCounts = normalizeCounts;
alias tansCodedCost = tableCodedCost;

/// Decoder LUT container supporting 1..16 interleaved sub-tables sharing probLog.
/// Each 32-bit packed cell stores `[31..24: nbBits, 23..16: symbol, 15..0: newStateIdx]`.
struct TansDecTable
{
    uint[tansMaxLutEntries] lut;
    uint probLog = 0;
    uint tableMask = 0;
    uint numTables = 0;
    uint initCtxOffset = 0;
    bool o1Baked = false;

    void reset() pure nothrow @nogc
    {
        probLog = 0;
        tableMask = 0;
        numTables = 0;
        initCtxOffset = 0;
        o1Baked = false;
    }
}

pragma(inline, true)
private uint packTansCell(ushort newStateIdx, ubyte symbol, ubyte nbBits) pure nothrow @nogc
{
    return cast(uint) newStateIdx
        | (cast(uint) symbol << 16)
        | (cast(uint) nbBits << 24);
}

pragma(inline, true)
private uint cellNewState(uint c) pure nothrow @nogc
{
    return c & 0xFFFFu;
}

pragma(inline, true)
private ubyte cellSymbol(uint c) pure nothrow @nogc
{
    return cast(ubyte)(c >> 16);
}

pragma(inline, true)
private uint cellNbBits(uint c) pure nothrow @nogc
{
    return c >> 24;
}

/// Encoder per-symbol transform tuple (max probLog <= 12 avoids 16-bit overflow).
struct TansSymbolTT
{
    int deltaNbBits = 0;
    int deltaFindState = 0;
}

/// Encoder table container matching TansDecTable sub-table layout.
struct TansEncTable
{
    ushort[tansMaxLutEntries] stateTable;
    TansSymbolTT[256][tansMaxTables] symTT;
    uint probLog = 0;
    uint numTables = 0;

    void reset() pure nothrow @nogc
    {
        probLog = 0;
        numTables = 0;
    }
}

private uint highbit32(uint v) pure nothrow @nogc
{
    assert(v > 0);
    return cast(uint) bsr(v);
}

pragma(inline, true)
private ulong load64LE(scope const(ubyte)[] s, size_t p) pure nothrow @nogc
{
    immutable ubyte[8] b = s[p .. p + 8];
    return cast(ulong) b[0]
        | (cast(ulong) b[1] << 8)
        | (cast(ulong) b[2] << 16)
        | (cast(ulong) b[3] << 24)
        | (cast(ulong) b[4] << 32)
        | (cast(ulong) b[5] << 40)
        | (cast(ulong) b[6] << 48)
        | (cast(ulong) b[7] << 56);
}

private void shiftLeftSlice(scope ubyte[] buf, size_t dstPos, size_t srcPos, size_t len) pure nothrow @nogc
{
    assert(dstPos <= srcPos);
    assert(srcPos + len <= buf.length);
    if (dstPos == srcPos)
        return;
    foreach (i; 0 .. len)
        buf[dstPos + i] = buf[srcPos + i];
}

/// Validates and builds one RLE decoder sub-table inside `dt`.
ErrorInfo buildTansDecRleTable(
    ref TansDecTable dt,
    uint tableIdx,
    uint probLog,
    ubyte rleSym) pure nothrow @nogc
{
    if (probLog < tansMinLog || probLog > tansMaxLog)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS probLog out of range");
    if (tableIdx >= tansMaxTables)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS tableIdx exceeds limit");
    immutable uint tableSize = 1u << probLog;
    immutable size_t base = cast(size_t) tableIdx << probLog;
    if (base + tableSize > tansMaxLutEntries)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS LUT exceeds 4096 entries");
    if (dt.numTables > 0 && dt.probLog != probLog)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS family probLog mismatch");

    dt.probLog = probLog;
    dt.tableMask = tableSize - 1;
    dt.initCtxOffset = 0;
    dt.o1Baked = false;
    if (dt.numTables <= tableIdx)
        dt.numTables = tableIdx + 1;

    foreach (u; 0 .. tableSize)
        dt.lut[base + u] = packTansCell(cast(ushort) u, rleSym, 0);
    return noError;
}

/// Validates normalized counts and builds decoder LUT sub-table `tableIdx`.
ErrorInfo buildTansDecTable(
    ref TansDecTable dt,
    uint tableIdx,
    scope const(ushort)[] norm,
    uint symbolCount,
    uint probLog) pure nothrow @nogc
{
    if (probLog < tansMinLog || probLog > tansMaxLog)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS probLog out of range");
    if (tableIdx >= tansMaxTables)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS tableIdx exceeds limit");
    if (symbolCount == 0 || symbolCount > 256 || norm.length < symbolCount)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS invalid symbolCount");

    immutable uint tableSize = 1u << probLog;
    immutable size_t base = cast(size_t) tableIdx << probLog;
    if (base + tableSize > tansMaxLutEntries)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS LUT exceeds 4096 entries");
    if (dt.numTables > 0 && dt.probLog != probLog)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS family probLog mismatch");

    uint sum = 0;
    uint present = 0;
    ubyte singleSym = 0;
    foreach (s; 0 .. symbolCount)
    {
        immutable uint f = norm[s];
        sum += f;
        if (f != 0)
        {
            ++present;
            singleSym = cast(ubyte) s;
        }
    }
    if (sum != tableSize)
        return ErrorInfo(ErrorKind.corruptInput, "tANS normalized sum mismatch");

    if (present == 1)
        return buildTansDecRleTable(dt, tableIdx, probLog, singleSym);

    dt.probLog = probLog;
    dt.tableMask = tableSize - 1;
    dt.initCtxOffset = 0;
    dt.o1Baked = false;
    if (dt.numTables <= tableIdx)
        dt.numTables = tableIdx + 1;

    ubyte[tansMaxLutEntries] tableSymbol = void;
    uint pos = 0;
    immutable uint step = (tableSize >> 1) + (tableSize >> 3) + 3;
    immutable uint mask = tableSize - 1;
    foreach (s; 0 .. symbolCount)
    {
        immutable uint f = norm[s];
        foreach (_; 0 .. f)
        {
            tableSymbol[pos] = cast(ubyte) s;
            pos = (pos + step) & mask;
        }
    }
    if (pos != 0)
        return ErrorInfo(ErrorKind.internal, "tANS spread invariant broken");

    ushort[256] symbolNext = void;
    foreach (s; 0 .. symbolCount)
        symbolNext[s] = norm[s];

    foreach (u; 0 .. tableSize)
    {
        immutable ubyte sym = tableSymbol[u];
        immutable uint nextState = symbolNext[sym]++;
        immutable uint nbBits = probLog - highbit32(nextState);
        immutable ushort newStateIdx = cast(ushort)((nextState << nbBits) - tableSize);
        dt.lut[base + u] = packTansCell(newStateIdx, sym, cast(ubyte) nbBits);
    }

    return noError;
}

/// Validates normalized counts and builds encoder sub-table `tableIdx`.
ErrorInfo buildTansEncTable(
    ref TansEncTable et,
    uint tableIdx,
    scope const(ushort)[] norm,
    uint symbolCount,
    uint probLog) pure nothrow @nogc
{
    if (probLog < tansMinLog || probLog > tansMaxLog)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS probLog out of range");
    if (tableIdx >= tansMaxTables)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS tableIdx exceeds limit");
    if (symbolCount == 0 || symbolCount > 256 || norm.length < symbolCount)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS invalid symbolCount");

    immutable uint tableSize = 1u << probLog;
    immutable size_t base = cast(size_t) tableIdx << probLog;
    if (base + tableSize > tansMaxLutEntries)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS enc table exceeds 4096 entries");
    if (et.numTables > 0 && et.probLog != probLog)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS encoder family probLog mismatch");

    uint sum = 0;
    uint present = 0;
    ubyte singleSym = 0;
    foreach (s; 0 .. symbolCount)
    {
        immutable uint f = norm[s];
        sum += f;
        if (f != 0)
        {
            ++present;
            singleSym = cast(ubyte) s;
        }
    }
    if (sum != tableSize)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS normalized sum mismatch");

    et.probLog = probLog;
    if (et.numTables <= tableIdx)
        et.numTables = tableIdx + 1;

    foreach (i; 0 .. 256)
        et.symTT[tableIdx][i] = TansSymbolTT(0, 0);

    if (present == 1)
    {
        et.symTT[tableIdx][singleSym] = TansSymbolTT(
            -cast(int) tableSize,
            -cast(int) tableSize);
        foreach (u; 0 .. tableSize)
            et.stateTable[base + u] = cast(ushort)(tableSize + u);
        return noError;
    }

    uint[256] cumul = void;
    uint acc = 0;
    foreach (s; 0 .. symbolCount)
    {
        cumul[s] = acc;
        immutable uint f = norm[s];
        if (f != 0)
        {
            immutable uint maxBitsOut = probLog - highbit32(f);
            immutable uint minStatePlus = f << maxBitsOut;
            et.symTT[tableIdx][s].deltaNbBits = cast(int)((maxBitsOut << 16) - minStatePlus);
            et.symTT[tableIdx][s].deltaFindState = cast(int) acc - cast(int) f;
        }
        acc += f;
    }

    ubyte[tansMaxLutEntries] tableSymbol = void;
    uint pos = 0;
    immutable uint step = (tableSize >> 1) + (tableSize >> 3) + 3;
    immutable uint mask = tableSize - 1;
    foreach (s; 0 .. symbolCount)
    {
        foreach (_; 0 .. norm[s])
        {
            tableSymbol[pos] = cast(ubyte) s;
            pos = (pos + step) & mask;
        }
    }

    uint[256] cumulNext = void;
    cumulNext[0 .. symbolCount] = cumul[0 .. symbolCount];
    foreach (u; 0 .. tableSize)
    {
        immutable ubyte sym = tableSymbol[u];
        et.stateTable[base + cumulNext[sym]++] = cast(ushort)(tableSize + u);
    }

    return noError;
}

/**
 * Reverse-LSB bitwriter writing backward from the end of a destination buffer.
 *
 * Bits written LAST sit at the lowest bit indices of the serialized slice (starting at
 * `startPadBits` inside byte 0), so a sequential forward little-endian `load64LE` reader
 * consumes bits LSB-first without byte reversal or bit-order reversal.
 */
struct RevLsbBitWriter
{
    size_t pos = 0;
    size_t minPos = 0;
    ulong bitContainer = 0;
    uint bitCount = 0;
    bool overflow = false;

    void init(size_t bufLen, size_t headerReserve) pure nothrow @nogc
    {
        pos = bufLen;
        minPos = headerReserve;
        bitContainer = 0;
        bitCount = 0;
        overflow = bufLen < headerReserve;
    }

    /// Writes the low `n` bits (0 <= n <= 32) immediately preceding all prior bits.
    pragma(inline, true)
    void writeBits(scope ubyte[] dst, ulong value, uint n) pure nothrow @nogc
    {
        if (n == 0 || overflow)
            return;
        assert(n <= 32);
        immutable ulong mask = (1uL << n) - 1;
        bitContainer = (bitContainer << n) | (value & mask);
        bitCount += n;
        while (bitCount >= 8)
        {
            bitCount -= 8;
            if (pos <= minPos)
            {
                overflow = true;
                return;
            }
            dst[--pos] = cast(ubyte)(bitContainer >> bitCount);
            bitContainer &= (1uL << bitCount) - 1;
        }
    }

    /// Flushes remaining partial bits with `startPadBits` zero LSBs and returns `startPadBits` (0..7).
    ubyte finish(scope ubyte[] dst) pure nothrow @nogc
    {
        if (overflow)
            return 0;
        if (bitCount == 0)
            return 0;
        immutable ubyte padBits = cast(ubyte)(8 - bitCount);
        if (pos <= minPos)
        {
            overflow = true;
            return 0;
        }
        dst[--pos] = cast(ubyte)(bitContainer << padBits);
        bitContainer = 0;
        bitCount = 0;
        return padBits;
    }
}

pragma(inline, true)
private uint tansInitState(ref const(TansEncTable) et, uint tableIdx, ubyte sym) pure nothrow @nogc
{
    immutable size_t base = cast(size_t) tableIdx << et.probLog;
    const tt = et.symTT[tableIdx][sym];
    immutable int nbBits = (tt.deltaNbBits + (1 << 15)) >> 16;
    immutable int initState = (nbBits << 16) - tt.deltaNbBits;
    immutable size_t idx = cast(size_t)((initState >> nbBits) + tt.deltaFindState);
    return et.stateTable[base + idx];
}

pragma(inline, true)
private uint tansEncodeStep(
    ref const(TansEncTable) et,
    uint tableIdx,
    uint state,
    ubyte sym,
    ref RevLsbBitWriter bw,
    scope ubyte[] dst) pure nothrow @nogc
{
    immutable size_t base = cast(size_t) tableIdx << et.probLog;
    const tt = et.symTT[tableIdx][sym];
    immutable int nbBitsOut = (cast(int) state + tt.deltaNbBits) >> 16;
    if (nbBitsOut > 0)
        bw.writeBits(dst, state & ((1u << nbBitsOut) - 1), cast(uint) nbBitsOut);
    immutable size_t idx = cast(size_t)((cast(int) state >> nbBitsOut) + tt.deltaFindState);
    return et.stateTable[base + idx];
}

private bool readBitsSafe(
    scope const(ubyte)[] src,
    ref size_t bytePos,
    ref uint bitPos,
    uint nbBits,
    out uint val) pure nothrow @nogc
{
    if (nbBits == 0)
    {
        val = 0;
        return true;
    }
    immutable size_t startBit = (bytePos << 3) + bitPos;
    immutable size_t endBit = startBit + nbBits;
    if (endBit > (src.length << 3))
    {
        val = 0;
        return false;
    }

    uint acc = 0;
    uint got = 0;
    size_t bp = bytePos;
    uint bit = bitPos;
    while (got < nbBits)
    {
        immutable uint avail = 8 - bit;
        immutable uint take = nbBits - got < avail ? nbBits - got : avail;
        immutable uint chunk = (src[bp] >> bit) & ((1u << take) - 1);
        acc |= chunk << got;
        got += take;
        bit += take;
        if (bit == 8)
        {
            bit = 0;
            ++bp;
        }
    }
    bytePos = bp;
    bitPos = bit;
    val = acc;
    return true;
}

private void writeRevInitStates(
    ref RevLsbBitWriter bw,
    scope ubyte[] dst,
    scope const(uint)[] states,
    uint lanes,
    uint probLog,
    uint tableSize) pure nothrow @nogc
{
    foreach_reverse (l; 0 .. lanes)
        bw.writeBits(dst, states[l] - tableSize, probLog);
}

private bool finalizeRevStreamAt(
    ref RevLsbBitWriter bw,
    scope ubyte[] dst,
    size_t padOffset,
    out size_t totalWritten) pure nothrow @nogc
{
    totalWritten = 0;
    immutable ubyte padBits = bw.finish(dst);
    if (bw.overflow)
        return false;
    immutable size_t payloadStart = padOffset + 1;
    if (bw.pos < payloadStart)
        return false;
    dst[padOffset] = padBits;
    immutable size_t streamLen = dst.length - bw.pos;
    shiftLeftSlice(dst, payloadStart, bw.pos, streamLen);
    totalWritten = payloadStart + streamLen;
    return true;
}

private ErrorInfo readAndValidateStreamPrefix(
    scope const(ubyte)[] src,
    size_t padOffset,
    out uint bitPos,
    out size_t payloadOffset) pure nothrow @nogc
{
    bitPos = 0;
    payloadOffset = padOffset + 1;
    if (padOffset >= src.length)
        return ErrorInfo(ErrorKind.corruptInput, "tANS missing padding header");
    immutable ubyte padBits = src[padOffset];
    if (padBits >= 8)
        return ErrorInfo(ErrorKind.corruptInput, "tANS invalid start padBits");
    if (payloadOffset >= src.length)
        return ErrorInfo(ErrorKind.corruptInput, "tANS truncated payload");
    if (padBits > 0 && (src[payloadOffset] & ((1u << padBits) - 1)) != 0)
        return ErrorInfo(ErrorKind.corruptInput, "tANS non-zero leading padding bits");
    bitPos = padBits;
    return noError;
}

// =========================================================================
// 1. Order-0 Single-Table 4-State Interleaved Encode / Decode
// =========================================================================

/// Encodes `src` using sub-table `tableIdx` of pre-built `et` into `dst` as `[padBits, bitstream...]`.
Result!size_t tansEncodeWithTable(
    scope const(ubyte)[] src,
    ref const(TansEncTable) et,
    scope ubyte[] dst,
    uint tableIdx = 0) pure nothrow @nogc
{
    if (src.length == 0)
        return success!size_t(0);
    if (et.probLog < tansMinLog || et.probLog > tansMaxLog || tableIdx >= et.numTables)
        return failure!size_t(ErrorKind.invalidArgs, "tANS invalid encoder table or tableIdx");
    if (dst.length < 2)
        return failure!size_t(ErrorKind.invalidArgs, "tANS output buffer too small");

    RevLsbBitWriter bw;
    bw.init(dst.length, 1);

    immutable uint probLog = et.probLog;
    immutable uint tableSize = 1u << probLog;
    immutable uint lanes = src.length < 4 ? cast(uint) src.length : 4;
    uint[4] st = void;

    foreach_reverse (i; src.length - lanes .. src.length)
        st[i & 3] = tansInitState(et, tableIdx, src[i]);

    if (src.length > lanes)
    {
        size_t i = src.length - lanes;
        while ((i & 3) != 0)
        {
            --i;
            st[i & 3] = tansEncodeStep(et, tableIdx, st[i & 3], src[i], bw, dst);
        }

        if (i >= 4 && !bw.overflow)
        {
            uint s0 = st[0];
            uint s1 = st[1];
            uint s2 = st[2];
            uint s3 = st[3];
            immutable size_t base = cast(size_t) tableIdx << probLog;
            scope const symTT = et.symTT[tableIdx][];
            scope const stateTbl = et.stateTable[base .. base + tableSize];
            ulong bc = bw.bitContainer;
            uint bn = bw.bitCount;
            size_t wp = bw.pos;
            immutable size_t minP = bw.minPos;

            while (i >= 4 && wp >= minP + 8)
            {
                {
                    const tt = symTT[src[i - 1]];
                    immutable uint nb = cast(uint)((cast(int) s3 + tt.deltaNbBits) >> 16);
                    bc = (bc << nb) | (s3 & ((1uL << nb) - 1));
                    bn += nb;
                    s3 = stateTbl[cast(size_t)((cast(int) s3 >> nb) + tt.deltaFindState)];
                }
                {
                    const tt = symTT[src[i - 2]];
                    immutable uint nb = cast(uint)((cast(int) s2 + tt.deltaNbBits) >> 16);
                    bc = (bc << nb) | (s2 & ((1uL << nb) - 1));
                    bn += nb;
                    s2 = stateTbl[cast(size_t)((cast(int) s2 >> nb) + tt.deltaFindState)];
                }
                {
                    const tt = symTT[src[i - 3]];
                    immutable uint nb = cast(uint)((cast(int) s1 + tt.deltaNbBits) >> 16);
                    bc = (bc << nb) | (s1 & ((1uL << nb) - 1));
                    bn += nb;
                    s1 = stateTbl[cast(size_t)((cast(int) s1 >> nb) + tt.deltaFindState)];
                }
                {
                    const tt = symTT[src[i - 4]];
                    immutable uint nb = cast(uint)((cast(int) s0 + tt.deltaNbBits) >> 16);
                    bc = (bc << nb) | (s0 & ((1uL << nb) - 1));
                    bn += nb;
                    s0 = stateTbl[cast(size_t)((cast(int) s0 >> nb) + tt.deltaFindState)];
                }
                while (bn >= 8)
                {
                    bn -= 8;
                    dst[--wp] = cast(ubyte)(bc >> bn);
                }
                bc &= (1uL << bn) - 1;
                i -= 4;
            }

            st[0] = s0;
            st[1] = s1;
            st[2] = s2;
            st[3] = s3;
            bw.bitContainer = bc;
            bw.bitCount = bn;
            bw.pos = wp;
        }

        while (i > 0)
        {
            --i;
            st[i & 3] = tansEncodeStep(et, tableIdx, st[i & 3], src[i], bw, dst);
        }
    }

    writeRevInitStates(bw, dst, st[], lanes, probLog, tableSize);

    size_t outLen = 0;
    if (!finalizeRevStreamAt(bw, dst, 0, outLen))
        return failure!size_t(ErrorKind.invalidArgs, "tANS output buffer too small");
    return success!size_t(outLen);
}

Result!size_t tansEncode(scope const(ubyte)[] src, scope ubyte[] dst) pure nothrow @nogc
{
    if (src.length == 0)
        return success!size_t(0);

    uint[256] counts;
    foreach (b; src)
        ++counts[b];

    uint maxSym = 0;
    uint presentCount = 0;
    ubyte rleSym = 0;
    foreach (s; 0 .. 256)
    {
        if (counts[s] != 0)
        {
            maxSym = cast(uint) s;
            rleSym = cast(ubyte) s;
            ++presentCount;
        }
    }

    // Pure single-symbol RLE uses a compact 2-byte frame `[0x80, rleSym]`.
    if (presentCount == 1)
    {
        if (dst.length < 2)
            return failure!size_t(ErrorKind.invalidArgs, "tANS output buffer too small");
        dst[0] = 0x80;
        dst[1] = rleSym;
        return success!size_t(2);
    }

    immutable uint symCount = maxSym + 1;
    immutable uint probLog = chooseTansLog(tansMaxLog, src.length, maxSym, presentCount);
    ushort[256] norm = void;
    auto nErr = normalizeTansCounts(counts[], symCount, src.length, probLog, norm[]);
    if (!nErr.ok)
        return Result!size_t(0, nErr);

    if (dst.length < 3)
        return failure!size_t(ErrorKind.invalidArgs, "tANS output buffer too small");
    dst[0] = 0x00;

    auto tdRes = writeTableDesc(norm[], symCount, probLog, dst[1 .. $]);
    if (!tdRes.ok)
        return Result!size_t(0, tdRes.error);
    immutable size_t hdrLen = 1 + tdRes.value;

    TansEncTable et;
    auto bErr = buildTansEncTable(et, 0, norm[], symCount, probLog);
    if (!bErr.ok)
        return Result!size_t(0, bErr);

    auto pRes = tansEncodeWithTable(src, et, dst[hdrLen .. $]);
    if (!pRes.ok)
        return pRes;
    return success!size_t(hdrLen + pRes.value);
}

private void tansDecodeOrder0Chunk(uint pLog)(
    ref const(TansDecTable) dt,
    scope const(ubyte)[] stream,
    ref size_t bytePos,
    ref uint bitPos,
    scope ubyte[] dst,
    size_t full4,
    ref size_t step,
    ref uint s0,
    ref uint s1,
    ref uint s2,
    ref uint s3) pure nothrow @nogc
{
    enum uint mask = (1u << pLog) - 1;
    static assert(mask < tansMaxLutEntries);

    size_t lBytePos = bytePos;
    uint lBitPos = bitPos;
    size_t lStep = step;
    uint ls0 = s0;
    uint ls1 = s1;
    uint ls2 = s2;
    uint ls3 = s3;

    scope ubyte[] dOut = dst[0 .. full4 << 2];
    size_t outPos = lStep << 2;

    while (lStep + 16 <= full4 && lBytePos + 136 <= stream.length)
    {
        scope const(ubyte)[] w = stream[lBytePos .. lBytePos + 136];
        ubyte[64] outBuf = void;
        uint relBit = lBitPos;

        foreach (k; 0 .. 16)
        {
            immutable size_t wIdx = (relBit >> 3) & 127;
            immutable ulong chunk = load64LE(w, wIdx) >> (relBit & 7);

            immutable uint c0 = dt.lut[ls0 & mask];
            immutable uint c1 = dt.lut[ls1 & mask];
            immutable uint c2 = dt.lut[ls2 & mask];
            immutable uint c3 = dt.lut[ls3 & mask];

            immutable uint nb0 = cellNbBits(c0);
            immutable uint nb1 = cellNbBits(c1);
            immutable uint nb2 = cellNbBits(c2);
            immutable uint nb3 = cellNbBits(c3);

            immutable uint b0 = cast(uint) chunk & ((1u << nb0) - 1);
            immutable uint bp1 = nb0;
            immutable uint b1 = cast(uint)(chunk >> bp1) & ((1u << nb1) - 1);
            immutable uint bp2 = bp1 + nb1;
            immutable uint b2 = cast(uint)(chunk >> bp2) & ((1u << nb2) - 1);
            immutable uint bp3 = bp2 + nb2;
            immutable uint b3 = cast(uint)(chunk >> bp3) & ((1u << nb3) - 1);

            relBit += bp2 + (nb2 + nb3);

            ls0 = cellNewState(c0) + b0;
            ls1 = cellNewState(c1) + b1;
            ls2 = cellNewState(c2) + b2;
            ls3 = cellNewState(c3) + b3;

            immutable size_t oBase = k << 2;
            outBuf[oBase + 0] = cellSymbol(c0);
            outBuf[oBase + 1] = cellSymbol(c1);
            outBuf[oBase + 2] = cellSymbol(c2);
            outBuf[oBase + 3] = cellSymbol(c3);
        }

        dOut[outPos .. outPos + 64] = outBuf[];
        outPos += 64;
        lStep += 16;
        lBytePos += relBit >> 3;
        lBitPos = relBit & 7;
    }

    bytePos = lBytePos;
    bitPos = lBitPos;
    step = lStep;
    s0 = ls0;
    s1 = ls1;
    s2 = ls2;
    s3 = ls3;
}

private void tansDecodeSubChunk(
    ref const(TansDecTable) dt,
    uint tableIdx,
    scope const(ubyte)[] stream,
    ref size_t bytePos,
    ref uint bitPos,
    scope ubyte[] dst,
    size_t full4,
    ref size_t step,
    ref uint s0,
    ref uint s1,
    ref uint s2,
    ref uint s3) pure nothrow @nogc
{
    immutable uint mask = dt.tableMask;
    immutable size_t tblBase = cast(size_t) tableIdx << dt.probLog;
    enum size_t lutMask = tansMaxLutEntries - 1;

    size_t lBytePos = bytePos;
    uint lBitPos = bitPos;
    size_t lStep = step;
    uint ls0 = s0;
    uint ls1 = s1;
    uint ls2 = s2;
    uint ls3 = s3;

    scope ubyte[] dOut = dst[0 .. full4 << 2];
    size_t outPos = lStep << 2;

    while (lStep + 16 <= full4 && lBytePos + 136 <= stream.length)
    {
        scope const(ubyte)[] w = stream[lBytePos .. lBytePos + 136];
        ubyte[64] outBuf = void;
        uint relBit = lBitPos;

        foreach (k; 0 .. 16)
        {
            immutable size_t wIdx = (relBit >> 3) & 127;
            immutable ulong chunk = load64LE(w, wIdx) >> (relBit & 7);

            immutable uint c0 = dt.lut[(tblBase | (ls0 & mask)) & lutMask];
            immutable uint c1 = dt.lut[(tblBase | (ls1 & mask)) & lutMask];
            immutable uint c2 = dt.lut[(tblBase | (ls2 & mask)) & lutMask];
            immutable uint c3 = dt.lut[(tblBase | (ls3 & mask)) & lutMask];

            immutable uint nb0 = cellNbBits(c0);
            immutable uint nb1 = cellNbBits(c1);
            immutable uint nb2 = cellNbBits(c2);
            immutable uint nb3 = cellNbBits(c3);

            immutable uint b0 = cast(uint) chunk & ((1u << nb0) - 1);
            immutable uint bp1 = nb0;
            immutable uint b1 = cast(uint)(chunk >> bp1) & ((1u << nb1) - 1);
            immutable uint bp2 = bp1 + nb1;
            immutable uint b2 = cast(uint)(chunk >> bp2) & ((1u << nb2) - 1);
            immutable uint bp3 = bp2 + nb2;
            immutable uint b3 = cast(uint)(chunk >> bp3) & ((1u << nb3) - 1);

            relBit += bp2 + (nb2 + nb3);

            ls0 = cellNewState(c0) + b0;
            ls1 = cellNewState(c1) + b1;
            ls2 = cellNewState(c2) + b2;
            ls3 = cellNewState(c3) + b3;

            immutable size_t oBase = k << 2;
            outBuf[oBase + 0] = cellSymbol(c0);
            outBuf[oBase + 1] = cellSymbol(c1);
            outBuf[oBase + 2] = cellSymbol(c2);
            outBuf[oBase + 3] = cellSymbol(c3);
        }

        dOut[outPos .. outPos + 64] = outBuf[];
        outPos += 64;
        lStep += 16;
        lBytePos += relBit >> 3;
        lBitPos = relBit & 7;
    }

    bytePos = lBytePos;
    bitPos = lBitPos;
    step = lStep;
    s0 = ls0;
    s1 = ls1;
    s2 = ls2;
    s3 = ls3;
}

/// Decodes `src` (`[padBits, bitstream...]`) using sub-table `tableIdx` of pre-built `dt`.
Result!size_t tansDecodeWithTable(
    scope const(ubyte)[] src,
    size_t expectedOutSize,
    ref const(TansDecTable) dt,
    scope ubyte[] dst,
    uint tableIdx = 0) pure nothrow @nogc
{
    if (expectedOutSize == 0)
    {
        if (src.length != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS non-empty input for empty output");
        return success!size_t(0);
    }
    if (dst.length < expectedOutSize)
        return failure!size_t(ErrorKind.invalidArgs, "tANS destination buffer too small");
    if (dt.probLog < tansMinLog || dt.probLog > tansMaxLog || tableIdx >= dt.numTables)
        return failure!size_t(ErrorKind.invalidArgs, "tANS invalid decoder table or tableIdx");

    uint bitPos = 0;
    size_t payloadOffset = 0;
    auto pErr = readAndValidateStreamPrefix(src, 0, bitPos, payloadOffset);
    if (!pErr.ok)
        return Result!size_t(0, pErr);

    scope const(ubyte)[] stream = src[payloadOffset .. $];
    size_t bytePos = 0;
    immutable uint probLog = dt.probLog;
    immutable uint mask = dt.tableMask;
    immutable size_t tblBase = cast(size_t) tableIdx << probLog;
    enum size_t lutMask = tansMaxLutEntries - 1;

    immutable uint lanes = expectedOutSize < 4 ? cast(uint) expectedOutSize : 4;
    uint[4] st = 0;
    foreach (l; 0 .. lanes)
    {
        if (!readBitsSafe(stream, bytePos, bitPos, probLog, st[l]))
            return failure!size_t(ErrorKind.corruptInput, "tANS truncated initial states");
    }

    immutable size_t updCount = expectedOutSize > 4 ? expectedOutSize - 4 : 0;
    immutable size_t full4 = updCount >> 2;
    size_t step = 0;

    if (full4 >= 16)
    {
        uint s0 = st[0], s1 = st[1], s2 = st[2], s3 = st[3];
        if (tableIdx == 0)
        {
            switch (probLog)
            {
                case 5:  tansDecodeOrder0Chunk!5 (dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 6:  tansDecodeOrder0Chunk!6 (dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 7:  tansDecodeOrder0Chunk!7 (dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 8:  tansDecodeOrder0Chunk!8 (dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 9:  tansDecodeOrder0Chunk!9 (dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 10: tansDecodeOrder0Chunk!10(dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 11: tansDecodeOrder0Chunk!11(dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                case 12: tansDecodeOrder0Chunk!12(dt, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
                default: break;
            }
        }
        else
        {
            tansDecodeSubChunk(dt, tableIdx, stream, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3);
        }
        st[0] = s0; st[1] = s1; st[2] = s2; st[3] = s3;
    }

    // Remaining single-symbol state updates up to updCount.
    foreach (i; (step << 2) .. updCount)
    {
        immutable uint lane = cast(uint)(i & 3);
        immutable uint cell = dt.lut[(tblBase | (st[lane] & mask)) & lutMask];
        dst[i] = cellSymbol(cell);
        uint bits = 0;
        if (!readBitsSafe(stream, bytePos, bitPos, cellNbBits(cell), bits))
            return failure!size_t(ErrorKind.corruptInput, "tANS truncated stream");
        st[lane] = cellNewState(cell) + bits;
    }

    // Final `lanes` symbols emit with zero bit reads.
    foreach (i; updCount .. expectedOutSize)
    {
        immutable uint lane = cast(uint)(i & 3);
        dst[i] = cellSymbol(dt.lut[(tblBase | (st[lane] & mask)) & lutMask]);
    }

    if (bytePos != stream.length || bitPos != 0)
        return failure!size_t(ErrorKind.corruptInput, "tANS trailing unconsumed bits");

    return success!size_t(expectedOutSize);
}

Result!size_t tansDecode(
    scope const(ubyte)[] src,
    size_t expectedOutSize,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (expectedOutSize == 0)
    {
        if (src.length != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS non-empty input for empty output");
        return success!size_t(0);
    }
    if (dst.length < expectedOutSize)
        return failure!size_t(ErrorKind.invalidArgs, "tANS destination buffer too small");
    if (src.length < 2)
        return failure!size_t(ErrorKind.corruptInput, "tANS truncated header");

    immutable ubyte hdr = src[0];
    if (hdr == 0x80)
    {
        if (src.length != 2)
            return failure!size_t(ErrorKind.corruptInput, "tANS trailing bytes after RLE frame");
        dst[0 .. expectedOutSize] = src[1];
        return success!size_t(expectedOutSize);
    }
    if (hdr != 0x00)
        return failure!size_t(ErrorKind.corruptInput, "tANS unknown Order-0 header flag");

    ushort[256] norm = void;
    uint probLog = 0;
    uint symCount = 0;
    auto tdRes = readTableDesc(src[1 .. $], tansMaxLog, 256, norm[], probLog, symCount);
    if (!tdRes.ok)
        return Result!size_t(0, tdRes.error);
    immutable size_t hdrLen = 1 + tdRes.value;

    TansDecTable dt;
    auto bErr = buildTansDecTable(dt, 0, norm[], symCount, probLog);
    if (!bErr.ok)
        return Result!size_t(0, bErr);

    return tansDecodeWithTable(src[hdrLen .. $], expectedOutSize, dt, dst);
}

// =========================================================================
// 2. Context-Indexed Multi-Table 4-State Interleaved Encode / Decode
// =========================================================================

private ErrorInfo writeCtxTableFamily(
    scope const(ushort[256])[] norms,
    uint numTables,
    uint probLog,
    scope ubyte[] dst,
    out size_t written) pure nothrow @nogc
{
    written = 0;
    if (numTables <= 8)
    {
        auto res = writeFamilyDesc(norms[0 .. numTables], 256, probLog, dst);
        if (!res.ok)
            return res.error;
        written = res.value;
        return noError;
    }

    // 9..16 tables: pack as two consecutive FamilyDesc chunks (max 8 tables each).
    auto r1 = writeFamilyDesc(norms[0 .. 8], 256, probLog, dst);
    if (!r1.ok)
        return r1.error;
    auto r2 = writeFamilyDesc(norms[8 .. numTables], 256, probLog, dst[r1.value .. $]);
    if (!r2.ok)
        return r2.error;
    written = r1.value + r2.value;
    return noError;
}

private ErrorInfo readAndBuildCtxTableFamily(
    scope const(ubyte)[] src,
    uint numTables,
    ref TansDecTable dt,
    out size_t tdLen) pure nothrow @nogc
{
    tdLen = 0;
    ushort[256][tansMaxTables] norms = void;
    ubyte[8] rleSyms = void;
    uint probLog = 0;
    ubyte rleMask = 0;

    dt.reset();

    immutable uint firstBatch = numTables <= 8 ? numTables : 8;
    auto r1 = readFamilyDesc(src, firstBatch, 256, norms[0 .. firstBatch], probLog, rleMask, rleSyms[]);
    if (!r1.ok)
        return r1.error;
    if ((cast(size_t) numTables << probLog) > tansMaxLutEntries)
        return ErrorInfo(ErrorKind.corruptInput, "tANS context probLog exceeds LUT budget");

    foreach (t; 0 .. firstBatch)
    {
        if (rleMask & (1u << t))
        {
            auto e = buildTansDecRleTable(dt, t, probLog, rleSyms[t]);
            if (!e.ok)
                return e;
        }
        else
        {
            auto e = buildTansDecTable(dt, t, norms[t][], 256, probLog);
            if (!e.ok)
                return e;
        }
    }

    size_t consumed = r1.value;
    if (numTables > 8)
    {
        immutable uint secondBatch = numTables - 8;
        uint probLog2 = 0;
        ubyte rleMask2 = 0;
        auto r2 = readFamilyDesc(
            src[consumed .. $],
            secondBatch,
            256,
            norms[8 .. numTables],
            probLog2,
            rleMask2,
            rleSyms[]);
        if (!r2.ok)
            return r2.error;
        if (probLog2 != probLog)
            return ErrorInfo(ErrorKind.corruptInput, "tANS context family probLog mismatch");
        foreach (k; 0 .. secondBatch)
        {
            if (rleMask2 & (1u << k))
            {
                auto e = buildTansDecRleTable(dt, 8 + k, probLog, rleSyms[k]);
                if (!e.ok)
                    return e;
            }
            else
            {
                auto e = buildTansDecTable(dt, 8 + k, norms[8 + k][], 256, probLog);
                if (!e.ok)
                    return e;
            }
        }
        consumed += r2.value;
    }

    tdLen = consumed;
    return noError;
}

/// Encodes `src` using context slice `ctx` and pre-built `et` into `dst` as `[padBits, bitstream...]`.
Result!size_t tansEncodeCtxWithTable(
    scope const(ubyte)[] src,
    scope const(ubyte)[] ctx,
    ref const(TansEncTable) et,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (ctx.length != src.length)
        return failure!size_t(ErrorKind.invalidArgs, "tANS ctx length mismatch");
    if (src.length == 0)
        return success!size_t(0);
    if (et.probLog < tansMinLog || et.probLog > tansMaxLog ||
        et.numTables == 0 || et.numTables > tansMaxTables ||
        (cast(size_t) et.numTables << et.probLog) > tansMaxLutEntries)
        return failure!size_t(ErrorKind.invalidArgs, "tANS invalid ctx encoder table");
    foreach (t; ctx)
    {
        if (t >= et.numTables)
            return failure!size_t(ErrorKind.invalidArgs, "tANS ctx out of range");
    }
    if (dst.length < 2)
        return failure!size_t(ErrorKind.invalidArgs, "tANS output buffer too small");

    RevLsbBitWriter bw;
    bw.init(dst.length, 1);

    immutable uint probLog = et.probLog;
    immutable uint tableSize = 1u << probLog;
    immutable uint lanes = src.length < 4 ? cast(uint) src.length : 4;
    uint[4] st = void;

    foreach_reverse (i; src.length - lanes .. src.length)
        st[i & 3] = tansInitState(et, ctx[i], src[i]);

    if (src.length > lanes)
    {
        foreach_reverse (i; 0 .. src.length - lanes)
            st[i & 3] = tansEncodeStep(et, ctx[i], st[i & 3], src[i], bw, dst);
    }

    writeRevInitStates(bw, dst, st[], lanes, probLog, tableSize);

    size_t outLen = 0;
    if (!finalizeRevStreamAt(bw, dst, 0, outLen))
        return failure!size_t(ErrorKind.invalidArgs, "tANS output buffer too small");
    return success!size_t(outLen);
}

Result!size_t tansEncodeCtx(
    scope const(ubyte)[] src,
    scope const(ubyte)[] ctx,
    uint numTables,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (ctx.length != src.length)
        return failure!size_t(ErrorKind.invalidArgs, "tANS ctx length mismatch");
    if (tansMaxLogForTables(numTables) == 0)
        return failure!size_t(ErrorKind.invalidArgs, "tANS invalid numTables");
    if (numTables == 1)
    {
        foreach (t; ctx)
            if (t != 0)
                return failure!size_t(ErrorKind.invalidArgs, "tANS ctx out of range");
        return tansEncode(src, dst);
    }
    if (src.length == 0)
        return success!size_t(0);

    uint[256][tansMaxTables] counts;
    size_t[tansMaxTables] totals;
    foreach (i, b; src)
    {
        immutable uint t = ctx[i];
        if (t >= numTables)
            return failure!size_t(ErrorKind.invalidArgs, "tANS ctx out of range");
        ++counts[t][b];
        ++totals[t];
    }

    uint activeTables = 0;
    uint sumPresent = 0;
    uint maxSym = 0;
    foreach (t; 0 .. numTables)
    {
        if (totals[t] == 0)
        {
            counts[t][0] = 1;
            totals[t] = 1;
        }
        else
        {
            ++activeTables;
        }
        foreach (s; 0 .. 256)
        {
            if (counts[t][s] != 0)
            {
                if (s > maxSym)
                    maxSym = cast(uint) s;
                if (totals[t] > 1 || counts[t][s] > 1)
                    ++sumPresent;
            }
        }
    }

    immutable uint maxLog = tansMaxLogForTables(numTables);
    immutable size_t avgSize = activeTables > 0 ? src.length / activeTables : src.length;
    immutable uint avgPresent = activeTables > 0 ? cast(uint)(sumPresent / activeTables) : 1;
    immutable uint probLog = chooseTansLog(maxLog, avgSize, maxSym, avgPresent < 1 ? 1 : avgPresent);

    ushort[256][tansMaxTables] norms = void;
    TansEncTable et;
    foreach (t; 0 .. numTables)
    {
        auto nErr = normalizeTansCounts(counts[t][], 256, totals[t], probLog, norms[t][]);
        if (!nErr.ok)
            return Result!size_t(0, nErr);
        auto bErr = buildTansEncTable(et, t, norms[t][], 256, probLog);
        if (!bErr.ok)
            return Result!size_t(0, bErr);
    }

    size_t tdLen = 0;
    auto tdErr = writeCtxTableFamily(norms[], numTables, probLog, dst, tdLen);
    if (!tdErr.ok)
        return Result!size_t(0, tdErr);

    auto pRes = tansEncodeCtxWithTable(src, ctx, et, dst[tdLen .. $]);
    if (!pRes.ok)
        return pRes;
    return success!size_t(tdLen + pRes.value);
}

private void tansDecodeCtxChunk(uint pLog)(
    ref const(TansDecTable) dt,
    scope const(ubyte)[] stream,
    scope const(ubyte)[] ctx,
    ref size_t bytePos,
    ref uint bitPos,
    scope ubyte[] dst,
    size_t full4,
    ref size_t step,
    ref uint s0,
    ref uint s1,
    ref uint s2,
    ref uint s3) pure nothrow @nogc
{
    enum uint mask = (1u << pLog) - 1;
    enum size_t lutMask = tansMaxLutEntries - 1;

    size_t lBytePos = bytePos;
    uint lBitPos = bitPos;
    size_t lStep = step;
    uint ls0 = s0;
    uint ls1 = s1;
    uint ls2 = s2;
    uint ls3 = s3;

    scope ubyte[] dOut = dst[0 .. full4 << 2];
    scope const(ubyte)[] cIn = ctx[0 .. full4 << 2];
    size_t outPos = lStep << 2;

    while (lStep + 16 <= full4 && lBytePos + 136 <= stream.length)
    {
        scope const(ubyte)[] w = stream[lBytePos .. lBytePos + 136];
        scope const(ubyte)[] c = cIn[outPos .. outPos + 64];
        ubyte[64] outBuf = void;
        uint relBit = lBitPos;

        foreach (k; 0 .. 16)
        {
            immutable size_t wIdx = (relBit >> 3) & 127;
            immutable ulong chunk = load64LE(w, wIdx) >> (relBit & 7);
            immutable size_t oBase = k << 2;

            immutable size_t i0 = ((cast(size_t) c[oBase + 0] << pLog) | (ls0 & mask)) & lutMask;
            immutable size_t i1 = ((cast(size_t) c[oBase + 1] << pLog) | (ls1 & mask)) & lutMask;
            immutable size_t i2 = ((cast(size_t) c[oBase + 2] << pLog) | (ls2 & mask)) & lutMask;
            immutable size_t i3 = ((cast(size_t) c[oBase + 3] << pLog) | (ls3 & mask)) & lutMask;

            immutable uint cell0 = dt.lut[i0];
            immutable uint cell1 = dt.lut[i1];
            immutable uint cell2 = dt.lut[i2];
            immutable uint cell3 = dt.lut[i3];

            immutable uint nb0 = cellNbBits(cell0);
            immutable uint nb1 = cellNbBits(cell1);
            immutable uint nb2 = cellNbBits(cell2);
            immutable uint nb3 = cellNbBits(cell3);

            immutable uint b0 = cast(uint) chunk & ((1u << nb0) - 1);
            immutable uint bp1 = nb0;
            immutable uint b1 = cast(uint)(chunk >> bp1) & ((1u << nb1) - 1);
            immutable uint bp2 = bp1 + nb1;
            immutable uint b2 = cast(uint)(chunk >> bp2) & ((1u << nb2) - 1);
            immutable uint bp3 = bp2 + nb2;
            immutable uint b3 = cast(uint)(chunk >> bp3) & ((1u << nb3) - 1);

            relBit += bp2 + (nb2 + nb3);

            ls0 = cellNewState(cell0) + b0;
            ls1 = cellNewState(cell1) + b1;
            ls2 = cellNewState(cell2) + b2;
            ls3 = cellNewState(cell3) + b3;

            outBuf[oBase + 0] = cellSymbol(cell0);
            outBuf[oBase + 1] = cellSymbol(cell1);
            outBuf[oBase + 2] = cellSymbol(cell2);
            outBuf[oBase + 3] = cellSymbol(cell3);
        }

        dOut[outPos .. outPos + 64] = outBuf[];
        outPos += 64;
        lStep += 16;
        lBytePos += relBit >> 3;
        lBitPos = relBit & 7;
    }

    bytePos = lBytePos;
    bitPos = lBitPos;
    step = lStep;
    s0 = ls0;
    s1 = ls1;
    s2 = ls2;
    s3 = ls3;
}

/// Decodes `[padBits, bitstream...]` using context slice `ctx` and pre-built `dt`.
Result!size_t tansDecodeCtxWithTable(
    scope const(ubyte)[] src,
    scope const(ubyte)[] ctx,
    ref const(TansDecTable) dt,
    scope ubyte[] dst) pure nothrow @nogc
{
    immutable size_t expectedOutSize = ctx.length;
    if (expectedOutSize == 0)
    {
        if (src.length != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS non-empty input for empty ctx");
        return success!size_t(0);
    }
    if (dst.length < expectedOutSize)
        return failure!size_t(ErrorKind.invalidArgs, "tANS destination buffer too small");
    if (dt.probLog < tansMinLog || dt.probLog > tansMaxLog ||
        dt.numTables == 0 || dt.numTables > tansMaxTables ||
        (cast(size_t) dt.numTables << dt.probLog) > tansMaxLutEntries)
        return failure!size_t(ErrorKind.invalidArgs, "tANS invalid ctx decoder table");
    foreach (t; ctx)
    {
        if (t >= dt.numTables)
            return failure!size_t(ErrorKind.invalidArgs, "tANS ctx out of range");
    }

    uint bitPos = 0;
    size_t payloadOffset = 0;
    auto pErr = readAndValidateStreamPrefix(src, 0, bitPos, payloadOffset);
    if (!pErr.ok)
        return Result!size_t(0, pErr);

    scope const(ubyte)[] stream = src[payloadOffset .. $];
    size_t bytePos = 0;
    immutable uint probLog = dt.probLog;
    immutable uint mask = dt.tableMask;

    immutable uint lanes = expectedOutSize < 4 ? cast(uint) expectedOutSize : 4;
    uint[4] st = 0;
    foreach (l; 0 .. lanes)
    {
        if (!readBitsSafe(stream, bytePos, bitPos, probLog, st[l]))
            return failure!size_t(ErrorKind.corruptInput, "tANS truncated initial states");
    }

    immutable size_t updCount = expectedOutSize > 4 ? expectedOutSize - 4 : 0;
    immutable size_t full4 = updCount >> 2;
    size_t step = 0;

    if (full4 >= 16)
    {
        uint s0 = st[0], s1 = st[1], s2 = st[2], s3 = st[3];
        switch (probLog)
        {
            case 5:  tansDecodeCtxChunk!5 (dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 6:  tansDecodeCtxChunk!6 (dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 7:  tansDecodeCtxChunk!7 (dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 8:  tansDecodeCtxChunk!8 (dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 9:  tansDecodeCtxChunk!9 (dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 10: tansDecodeCtxChunk!10(dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 11: tansDecodeCtxChunk!11(dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            case 12: tansDecodeCtxChunk!12(dt, stream, ctx, bytePos, bitPos, dst, full4, step, s0, s1, s2, s3); break;
            default: break;
        }
        st[0] = s0; st[1] = s1; st[2] = s2; st[3] = s3;
    }

    foreach (i; (step << 2) .. updCount)
    {
        immutable uint lane = cast(uint)(i & 3);
        immutable size_t idx = ((cast(size_t) ctx[i] << probLog) | (st[lane] & mask)) & (tansMaxLutEntries - 1);
        immutable uint cell = dt.lut[idx];
        dst[i] = cellSymbol(cell);
        uint bits = 0;
        if (!readBitsSafe(stream, bytePos, bitPos, cellNbBits(cell), bits))
            return failure!size_t(ErrorKind.corruptInput, "tANS truncated ctx stream");
        st[lane] = cellNewState(cell) + bits;
    }

    foreach (i; updCount .. expectedOutSize)
    {
        immutable uint lane = cast(uint)(i & 3);
        immutable size_t idx = ((cast(size_t) ctx[i] << probLog) | (st[lane] & mask)) & (tansMaxLutEntries - 1);
        dst[i] = cellSymbol(dt.lut[idx]);
    }

    if (bytePos != stream.length || bitPos != 0)
        return failure!size_t(ErrorKind.corruptInput, "tANS trailing unconsumed ctx bits");

    return success!size_t(expectedOutSize);
}

Result!size_t tansDecodeCtx(
    scope const(ubyte)[] src,
    scope const(ubyte)[] ctx,
    uint numTables,
    scope ubyte[] dst) pure nothrow @nogc
{
    immutable size_t expectedOutSize = ctx.length;
    if (tansMaxLogForTables(numTables) == 0)
        return failure!size_t(ErrorKind.invalidArgs, "tANS invalid numTables");
    if (expectedOutSize == 0)
    {
        if (src.length != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS non-empty input for empty ctx");
        return success!size_t(0);
    }
    if (dst.length < expectedOutSize)
        return failure!size_t(ErrorKind.invalidArgs, "tANS destination buffer too small");
    foreach (t; ctx)
    {
        if (t >= numTables)
            return failure!size_t(ErrorKind.invalidArgs, "tANS ctx out of range");
    }
    if (numTables == 1)
        return tansDecode(src, expectedOutSize, dst);

    TansDecTable dt;
    size_t tdLen = 0;
    auto tdErr = readAndBuildCtxTableFamily(src, numTables, dt, tdLen);
    if (!tdErr.ok)
        return Result!size_t(0, tdErr);

    return tansDecodeCtxWithTable(src[tdLen .. $], ctx, dt, dst);
}

// =========================================================================
// 3. Batch Order-1 (2, 4, or 8 tables via pre-baked ctxMap, 4 quarters)
// =========================================================================

private bool isO1ValidNumTables(uint n) pure nothrow @nogc
{
    return n == 2 || n == 4 || n == 8;
}

private ErrorInfo bakeO1Impl(
    ref TansDecTable dt,
    scope const(ubyte)[] ctxMap,
    bool allowRebake) pure nothrow @nogc
{
    if (ctxMap.length != 256)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS O1 ctxMap must have 256 entries");
    if (!isO1ValidNumTables(dt.numTables) ||
        dt.probLog < tansMinLog ||
        dt.probLog > tansMaxLogForTables(dt.numTables))
        return ErrorInfo(ErrorKind.invalidArgs, "tANS O1 bake requires 2/4/8-table dt within probLog budget");
    if (!allowRebake && dt.o1Baked)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS O1 table already baked");

    immutable uint pLog = dt.probLog;
    immutable uint mask = dt.tableMask;
    immutable uint nTables = dt.numTables;
    foreach (c; ctxMap)
    {
        if (c >= nTables)
            return ErrorInfo(ErrorKind.corruptInput, "tANS O1 ctxMap entry out of range");
    }

    immutable size_t totalEntries = cast(size_t) nTables << pLog;
    foreach (i; 0 .. totalEntries)
    {
        immutable uint c = dt.lut[i];
        immutable ubyte sym = cellSymbol(c);
        immutable uint nextState = cellNewState(c) & mask;
        immutable ushort bakedNext = cast(ushort)((cast(uint) ctxMap[sym] << pLog) | nextState);
        dt.lut[i] = packTansCell(bakedNext, sym, cast(ubyte) cellNbBits(c));
    }

    dt.initCtxOffset = cast(uint) ctxMap[0] << pLog;
    dt.o1Baked = true;
    return noError;
}

/// Bakes a 256-entry `ctxMap` (values < `dt.numTables` in `{2,4,8}`) into `dt.lut`.
ErrorInfo bakeTansO1CtxMap(
    ref TansDecTable dt,
    scope const(ubyte)[] ctxMap) pure nothrow @nogc
{
    return bakeO1Impl(dt, ctxMap, false);
}

/// Re-bakes a new `ctxMap` into `dt` (allowing `coding == repeat && reuseMap == 0`).
ErrorInfo rebakeTansO1CtxMap(
    ref TansDecTable dt,
    scope const(ubyte)[] ctxMap) pure nothrow @nogc
{
    return bakeO1Impl(dt, ctxMap, true);
}

/// Bakes the default BatchO1 context map (`prev >> 5`) into an 8-table `dt`.
ErrorInfo bakeTansO1Default(ref TansDecTable dt) pure nothrow @nogc
{
    ubyte[256] defMap = void;
    foreach (s; 0 .. 256)
        defMap[s] = cast(ubyte)(s >> tansO1CtxShift);
    return bakeTansO1CtxMap(dt, defMap[]);
}

/// Encodes `src` using pre-built BatchO1 encoder table `et` (`2/4/8` tables) and explicit `ctxMap`.
Result!size_t tansEncodeO1WithTable(
    scope const(ubyte)[] src,
    ref const(TansEncTable) et,
    scope const(ubyte)[] ctxMap,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (ctxMap.length != 256)
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 ctxMap must have 256 entries");
    if (src.length == 0)
        return success!size_t(0);
    if (!isO1ValidNumTables(et.numTables) ||
        et.probLog < tansMinLog ||
        et.probLog > tansMaxLogForTables(et.numTables))
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 invalid encoder table");
    foreach (c; ctxMap)
    {
        if (c >= et.numTables)
            return failure!size_t(ErrorKind.invalidArgs, "tANS O1 ctxMap entry out of range");
    }
    if (dst.length < 2)
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 output buffer too small");

    RevLsbBitWriter bw;
    bw.init(dst.length, 1);
    immutable uint probLog = et.probLog;
    immutable uint tableSize = 1u << probLog;

    if (src.length < tansO1ParallelThreshold)
    {
        immutable ubyte lastPrev = src.length > 1 ? src[$ - 2] : 0;
        uint st = tansInitState(et, ctxMap[lastPrev], src[$ - 1]);
        if (src.length > 1)
        {
            foreach_reverse (i; 0 .. src.length - 1)
            {
                immutable ubyte p = i > 0 ? src[i - 1] : 0;
                st = tansEncodeStep(et, ctxMap[p], st, src[i], bw, dst);
            }
        }
        bw.writeBits(dst, st - tableSize, probLog);
    }
    else
    {
        immutable size_t q = src.length >> 2;
        immutable size_t q0 = 0;
        immutable size_t q1 = q;
        immutable size_t q2 = q * 2;
        immutable size_t q3 = q * 3;

        // Initialize final state of quarters 0, 1, 2 at index q - 1.
        uint[4] st = void;
        st[0] = tansInitState(et, ctxMap[src[q0 + q - 2]], src[q0 + q - 1]);
        st[1] = tansInitState(et, ctxMap[src[q1 + q - 2]], src[q1 + q - 1]);
        st[2] = tansInitState(et, ctxMap[src[q2 + q - 2]], src[q2 + q - 1]);

        // Initialize final state of quarter 3 at `src.length - 1`, then step back to `q3 + q - 1`.
        st[3] = tansInitState(et, ctxMap[src[$ - 2]], src[$ - 1]);
        immutable size_t q3LastAligned = q3 + q - 1;
        if (src.length - 1 > q3LastAligned)
        {
            foreach_reverse (j; q3LastAligned .. src.length - 1)
                st[3] = tansEncodeStep(et, ctxMap[src[j - 1]], st[3], src[j], bw, dst);
        }

        // Reverse interleaved updates from k = q - 2 down to 0 (lane 3 -> 2 -> 1 -> 0).
        foreach_reverse (k; 0 .. q - 1)
        {
            immutable ubyte p3 = k > 0 ? src[q3 + k - 1] : 0;
            immutable ubyte p2 = k > 0 ? src[q2 + k - 1] : 0;
            immutable ubyte p1 = k > 0 ? src[q1 + k - 1] : 0;
            immutable ubyte p0 = k > 0 ? src[q0 + k - 1] : 0;

            st[3] = tansEncodeStep(et, ctxMap[p3], st[3], src[q3 + k], bw, dst);
            st[2] = tansEncodeStep(et, ctxMap[p2], st[2], src[q2 + k], bw, dst);
            st[1] = tansEncodeStep(et, ctxMap[p1], st[1], src[q1 + k], bw, dst);
            st[0] = tansEncodeStep(et, ctxMap[p0], st[0], src[q0 + k], bw, dst);
        }

        writeRevInitStates(bw, dst, st[], 4, probLog, tableSize);
    }

    size_t outLen = 0;
    if (!finalizeRevStreamAt(bw, dst, 0, outLen))
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 output buffer too small");
    return success!size_t(outLen);
}

/// Encodes `src` using pre-built BatchO1 encoder table `et` and default `prev >> 5` context.
Result!size_t tansEncodeO1WithTable(
    scope const(ubyte)[] src,
    ref const(TansEncTable) et,
    scope ubyte[] dst) pure nothrow @nogc
{
    ubyte[256] defMap = void;
    foreach (s; 0 .. 256)
        defMap[s] = cast(ubyte)(s >> tansO1CtxShift);
    return tansEncodeO1WithTable(src, et, defMap[], dst);
}

Result!size_t tansEncodeO1(scope const(ubyte)[] src, scope ubyte[] dst) pure nothrow @nogc
{
    if (src.length == 0)
        return success!size_t(0);

    uint[256][tansO1NumTables] counts;
    size_t[tansO1NumTables] totals;

    if (src.length < tansO1ParallelThreshold)
    {
        ubyte prev = 0;
        foreach (b; src)
        {
            immutable uint t = prev >> tansO1CtxShift;
            ++counts[t][b];
            ++totals[t];
            prev = b;
        }
    }
    else
    {
        immutable size_t q = src.length >> 2;
        immutable size_t[4] starts = [0, q, q * 2, q * 3];
        immutable size_t[4] ends = [q, q * 2, q * 3, src.length];
        foreach (lane; 0 .. 4)
        {
            ubyte prev = 0;
            foreach (b; src[starts[lane] .. ends[lane]])
            {
                immutable uint t = prev >> tansO1CtxShift;
                ++counts[t][b];
                ++totals[t];
                prev = b;
            }
        }
    }

    uint activeTables = 0;
    uint sumPresent = 0;
    uint maxSym = 0;
    foreach (t; 0 .. tansO1NumTables)
    {
        if (totals[t] == 0)
        {
            counts[t][0] = 1;
            totals[t] = 1;
        }
        else
        {
            ++activeTables;
        }
        foreach (s; 0 .. 256)
        {
            if (counts[t][s] != 0)
            {
                if (s > maxSym)
                    maxSym = cast(uint) s;
                if (totals[t] > 1 || counts[t][s] > 1)
                    ++sumPresent;
            }
        }
    }

    immutable uint maxLog = tansMaxLogForTables(tansO1NumTables); // 9 -> 8 * 512 = 4096
    immutable size_t avgSize = activeTables > 0 ? src.length / activeTables : src.length;
    immutable uint avgPresent = activeTables > 0 ? cast(uint)(sumPresent / activeTables) : 1;
    immutable uint probLog = chooseTansLog(maxLog, avgSize, maxSym, avgPresent < 1 ? 1 : avgPresent);

    ushort[256][tansO1NumTables] norms = void;
    TansEncTable et;
    foreach (t; 0 .. tansO1NumTables)
    {
        auto nErr = normalizeTansCounts(counts[t][], 256, totals[t], probLog, norms[t][]);
        if (!nErr.ok)
            return Result!size_t(0, nErr);
        auto bErr = buildTansEncTable(et, t, norms[t][], 256, probLog);
        if (!bErr.ok)
            return Result!size_t(0, bErr);
    }

    auto tdRes = writeFamilyDesc(norms[], 256, probLog, dst);
    if (!tdRes.ok)
        return Result!size_t(0, tdRes.error);
    immutable size_t tdLen = tdRes.value;

    auto pRes = tansEncodeO1WithTable(src, et, dst[tdLen .. $]);
    if (!pRes.ok)
        return pRes;
    return success!size_t(tdLen + pRes.value);
}

private void tansDecodeO1Chunk(
    ref const(TansDecTable) dt,
    scope const(ubyte)[] stream,
    ref size_t bytePos,
    ref uint bitPos,
    scope ubyte[] dst,
    size_t q,
    size_t qSteps,
    ref size_t k,
    ref uint s0,
    ref uint s1,
    ref uint s2,
    ref uint s3) pure nothrow @nogc
{
    enum uint lutMask = tansMaxLutEntries - 1;

    size_t lBytePos = bytePos;
    uint lBitPos = bitPos;
    size_t lk = k;
    uint ls0 = s0;
    uint ls1 = s1;
    uint ls2 = s2;
    uint ls3 = s3;

    scope ubyte[] d0 = dst[0 .. qSteps];
    scope ubyte[] d1 = dst[q .. q + qSteps];
    scope ubyte[] d2 = dst[q * 2 .. q * 2 + qSteps];
    scope ubyte[] d3 = dst[q * 3 .. q * 3 + qSteps];

    while (lk + 16 <= qSteps && lBytePos + 136 <= stream.length)
    {
        scope const(ubyte)[] w = stream[lBytePos .. lBytePos + 136];
        ubyte[16] out0 = void;
        ubyte[16] out1 = void;
        ubyte[16] out2 = void;
        ubyte[16] out3 = void;
        uint relBit = lBitPos;

        foreach (t; 0 .. 16)
        {
            immutable size_t wIdx = (relBit >> 3) & 127;
            immutable ulong chunk = load64LE(w, wIdx) >> (relBit & 7);

            immutable uint c0 = dt.lut[ls0 & lutMask];
            immutable uint c1 = dt.lut[ls1 & lutMask];
            immutable uint c2 = dt.lut[ls2 & lutMask];
            immutable uint c3 = dt.lut[ls3 & lutMask];

            immutable uint nb0 = cellNbBits(c0);
            immutable uint nb1 = cellNbBits(c1);
            immutable uint nb2 = cellNbBits(c2);
            immutable uint nb3 = cellNbBits(c3);

            immutable uint b0 = cast(uint) chunk & ((1u << nb0) - 1);
            immutable uint bp1 = nb0;
            immutable uint b1 = cast(uint)(chunk >> bp1) & ((1u << nb1) - 1);
            immutable uint bp2 = bp1 + nb1;
            immutable uint b2 = cast(uint)(chunk >> bp2) & ((1u << nb2) - 1);
            immutable uint bp3 = bp2 + nb2;
            immutable uint b3 = cast(uint)(chunk >> bp3) & ((1u << nb3) - 1);

            relBit += bp2 + (nb2 + nb3);

            ls0 = cellNewState(c0) + b0;
            ls1 = cellNewState(c1) + b1;
            ls2 = cellNewState(c2) + b2;
            ls3 = cellNewState(c3) + b3;

            out0[t] = cellSymbol(c0);
            out1[t] = cellSymbol(c1);
            out2[t] = cellSymbol(c2);
            out3[t] = cellSymbol(c3);
        }

        d0[lk .. lk + 16] = out0[];
        d1[lk .. lk + 16] = out1[];
        d2[lk .. lk + 16] = out2[];
        d3[lk .. lk + 16] = out3[];
        lk += 16;
        lBytePos += relBit >> 3;
        lBitPos = relBit & 7;
    }

    bytePos = lBytePos;
    bitPos = lBitPos;
    k = lk;
    s0 = ls0;
    s1 = ls1;
    s2 = ls2;
    s3 = ls3;
}

/// Decodes BatchO1 stream (`[padBits, bitstream...]`) using pre-built & baked `2/4/8`-table `dt`.
Result!size_t tansDecodeO1WithTable(
    scope const(ubyte)[] src,
    size_t expectedOutSize,
    ref const(TansDecTable) dt,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (expectedOutSize == 0)
    {
        if (src.length != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 non-empty input for empty output");
        return success!size_t(0);
    }
    if (dst.length < expectedOutSize)
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 destination buffer too small");
    if (!isO1ValidNumTables(dt.numTables) ||
        dt.probLog < tansMinLog ||
        dt.probLog > tansMaxLogForTables(dt.numTables))
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 invalid decoder table");
    if (!dt.o1Baked)
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 decoder table must be baked with ctxMap");

    uint bitPos = 0;
    size_t payloadOffset = 0;
    auto pErr = readAndValidateStreamPrefix(src, 0, bitPos, payloadOffset);
    if (!pErr.ok)
        return Result!size_t(0, pErr);

    scope const(ubyte)[] stream = src[payloadOffset .. $];
    size_t bytePos = 0;
    immutable uint probLog = dt.probLog;
    immutable uint lutMask = (dt.numTables << probLog) - 1;
    immutable uint initOff = dt.initCtxOffset;

    if (expectedOutSize < tansO1ParallelThreshold)
    {
        uint rawInit = 0;
        if (!readBitsSafe(stream, bytePos, bitPos, probLog, rawInit))
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 truncated short init state");
        uint st = initOff | rawInit;
        foreach (i; 0 .. expectedOutSize - 1)
        {
            immutable uint cell = dt.lut[st & lutMask];
            dst[i] = cellSymbol(cell);
            uint bits = 0;
            if (!readBitsSafe(stream, bytePos, bitPos, cellNbBits(cell), bits))
                return failure!size_t(ErrorKind.corruptInput, "tANS O1 truncated short stream");
            st = cellNewState(cell) + bits;
        }
        dst[expectedOutSize - 1] = cellSymbol(dt.lut[st & lutMask]);
        if (bytePos != stream.length || bitPos != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 trailing bits in short stream");
        return success!size_t(expectedOutSize);
    }

    uint[4] st = 0;
    foreach (l; 0 .. 4)
    {
        if (!readBitsSafe(stream, bytePos, bitPos, probLog, st[l]))
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 truncated initial states");
    }

    immutable size_t q = expectedOutSize >> 2;
    immutable size_t qSteps = q - 1;
    immutable size_t q0 = 0;
    immutable size_t q1 = q;
    immutable size_t q2 = q * 2;
    immutable size_t q3 = q * 3;

    uint s0 = initOff | st[0];
    uint s1 = initOff | st[1];
    uint s2 = initOff | st[2];
    uint s3 = initOff | st[3];
    size_t k = 0;

    if (qSteps >= 16)
        tansDecodeO1Chunk(dt, stream, bytePos, bitPos, dst, q, qSteps, k, s0, s1, s2, s3);

    foreach (stepK; k .. qSteps)
    {
        immutable uint c0 = dt.lut[s0 & lutMask];
        immutable uint c1 = dt.lut[s1 & lutMask];
        immutable uint c2 = dt.lut[s2 & lutMask];
        immutable uint c3 = dt.lut[s3 & lutMask];

        dst[q0 + stepK] = cellSymbol(c0);
        dst[q1 + stepK] = cellSymbol(c1);
        dst[q2 + stepK] = cellSymbol(c2);
        dst[q3 + stepK] = cellSymbol(c3);

        uint b0 = 0, b1 = 0, b2 = 0, b3 = 0;
        if (!readBitsSafe(stream, bytePos, bitPos, cellNbBits(c0), b0) ||
            !readBitsSafe(stream, bytePos, bitPos, cellNbBits(c1), b1) ||
            !readBitsSafe(stream, bytePos, bitPos, cellNbBits(c2), b2) ||
            !readBitsSafe(stream, bytePos, bitPos, cellNbBits(c3), b3))
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 truncated stream");

        s0 = cellNewState(c0) + b0;
        s1 = cellNewState(c1) + b1;
        s2 = cellNewState(c2) + b2;
        s3 = cellNewState(c3) + b3;
    }

    // Emit final symbols of quarters 0, 1, 2 without bit reads.
    dst[q0 + qSteps] = cellSymbol(dt.lut[s0 & lutMask]);
    dst[q1 + qSteps] = cellSymbol(dt.lut[s1 & lutMask]);
    dst[q2 + qSteps] = cellSymbol(dt.lut[s2 & lutMask]);

    // Decode quarter 3's aligned end + up to 3 remainder bytes.
    foreach (j; q3 + qSteps .. expectedOutSize - 1)
    {
        immutable uint c3 = dt.lut[s3 & lutMask];
        dst[j] = cellSymbol(c3);
        uint b3 = 0;
        if (!readBitsSafe(stream, bytePos, bitPos, cellNbBits(c3), b3))
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 truncated Q3 tail");
        s3 = cellNewState(c3) + b3;
    }
    dst[expectedOutSize - 1] = cellSymbol(dt.lut[s3 & lutMask]);

    if (bytePos != stream.length || bitPos != 0)
        return failure!size_t(ErrorKind.corruptInput, "tANS O1 trailing unconsumed bits");

    return success!size_t(expectedOutSize);
}

Result!size_t tansDecodeO1(
    scope const(ubyte)[] src,
    size_t expectedOutSize,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (expectedOutSize == 0)
    {
        if (src.length != 0)
            return failure!size_t(ErrorKind.corruptInput, "tANS O1 non-empty input for empty output");
        return success!size_t(0);
    }
    if (dst.length < expectedOutSize)
        return failure!size_t(ErrorKind.invalidArgs, "tANS O1 destination buffer too small");

    TansDecTable dt;
    size_t tdLen = 0;
    auto tdErr = readAndBuildCtxTableFamily(src, tansO1NumTables, dt, tdLen);
    if (!tdErr.ok)
        return Result!size_t(0, tdErr);

    auto bakeErr = bakeTansO1Default(dt);
    if (!bakeErr.ok)
        return Result!size_t(0, bakeErr);

    return tansDecodeO1WithTable(src[tdLen .. $], expectedOutSize, dt, dst);
}

// =========================================================================
// 4. 1-State Context Inline Codec + Public Table Parsing Helpers
// =========================================================================

/// Encodes `src` using a single tANS state and context slice `ctx` into `[padBits, bitstream...]`.
Result!size_t tansEncode1StateCtxWithTable(
    scope const(ubyte)[] src,
    scope const(ubyte)[] ctx,
    ref const(TansEncTable) et,
    scope ubyte[] dst) pure nothrow @nogc
{
    if (ctx.length != src.length)
        return failure!size_t(ErrorKind.invalidArgs, "tANS 1-state ctx length mismatch");
    if (src.length == 0)
        return success!size_t(0);
    if (et.probLog < tansMinLog || et.probLog > tansMaxLog ||
        et.numTables == 0 || et.numTables > tansMaxTables ||
        (cast(size_t) et.numTables << et.probLog) > tansMaxLutEntries)
        return failure!size_t(ErrorKind.invalidArgs, "tANS 1-state invalid encoder table");
    foreach (t; ctx)
    {
        if (t >= et.numTables)
            return failure!size_t(ErrorKind.invalidArgs, "tANS 1-state ctx out of range");
    }
    if (dst.length < 2)
        return failure!size_t(ErrorKind.invalidArgs, "tANS 1-state output buffer too small");

    RevLsbBitWriter bw;
    bw.init(dst.length, 1);

    immutable uint probLog = et.probLog;
    immutable uint tableSize = 1u << probLog;
    uint st = tansInitState(et, ctx[$ - 1], src[$ - 1]);
    if (src.length > 1)
    {
        foreach_reverse (i; 0 .. src.length - 1)
            st = tansEncodeStep(et, ctx[i], st, src[i], bw, dst);
    }
    bw.writeBits(dst, st - tableSize, probLog);

    size_t outLen = 0;
    if (!finalizeRevStreamAt(bw, dst, 0, outLen))
        return failure!size_t(ErrorKind.invalidArgs, "tANS 1-state output buffer too small");
    return success!size_t(outLen);
}

/// Pure integer-field 1-state tANS inline decoder state (`-preview=dip1000` friendly).
struct Tans1DecState
{
    size_t bytePos = 0;
    uint bitPos = 0;
    uint state = 0;
    uint tableMask = 0;
    uint probLog = 0;
    uint numTables = 0;

    /// Validates `[padBits, bitstream...]` header and reads initial state.
    /// `payloadOffset` points into caller's `srcWithPad` slice (`stream = srcWithPad[payloadOffset .. $]`).
    ErrorInfo init(
        scope const(ubyte)[] srcWithPad,
        ref const(TansDecTable) dt,
        out size_t payloadOffset) pure nothrow @nogc
    {
        payloadOffset = 0;
        bytePos = 0;
        bitPos = 0;
        state = 0;
        if (dt.probLog < tansMinLog || dt.probLog > tansMaxLog ||
            dt.numTables == 0 || dt.numTables > tansMaxTables ||
            (cast(size_t) dt.numTables << dt.probLog) > tansMaxLutEntries)
            return ErrorInfo(ErrorKind.invalidArgs, "tANS 1-state invalid decoder table");

        auto pErr = readAndValidateStreamPrefix(srcWithPad, 0, bitPos, payloadOffset);
        if (!pErr.ok)
            return pErr;

        scope const(ubyte)[] stream = srcWithPad[payloadOffset .. $];
        if (!readBitsSafe(stream, bytePos, bitPos, dt.probLog, state))
            return ErrorInfo(ErrorKind.corruptInput, "tANS 1-state truncated initial state");

        tableMask = dt.tableMask;
        probLog = dt.probLog;
        numTables = dt.numTables;
        return noError;
    }

    /// Decodes one symbol from sub-table `tableIdx`. Pass `readNextBits = false` on final symbol.
    pragma(inline, true)
    bool step(
        scope const(ubyte)[] stream,
        ref const(TansDecTable) dt,
        uint tableIdx,
        bool readNextBits,
        out ubyte sym) pure nothrow @nogc
    {
        if (tableIdx >= numTables)
        {
            sym = 0;
            return false;
        }
        immutable size_t idx = ((cast(size_t) tableIdx << probLog) | (state & tableMask))
            & (tansMaxLutEntries - 1);
        immutable uint cell = dt.lut[idx];
        sym = cellSymbol(cell);
        if (!readNextBits)
            return true;
        uint bits = 0;
        if (!readBitsSafe(stream, bytePos, bitPos, cellNbBits(cell), bits))
            return false;
        state = cellNewState(cell) + bits;
        return true;
    }

    bool isFinished(scope const(ubyte)[] stream) const pure nothrow @nogc
    {
        return bytePos == stream.length && bitPos == 0;
    }
}

/// Parses a single serialized table description and builds sub-table 0 inside `dt`.
ErrorInfo readAndBuildTansSingleTable(
    scope const(ubyte)[] src,
    uint maxSymbols,
    uint maxLog,
    ref TansDecTable dt,
    out size_t consumed) pure nothrow @nogc
{
    consumed = 0;
    dt.reset();
    ushort[256] norm = void;
    uint probLog = 0;
    uint symCount = 0;
    auto tdRes = readTableDesc(src, maxLog, maxSymbols, norm[], probLog, symCount);
    if (!tdRes.ok)
        return tdRes.error;
    auto bErr = buildTansDecTable(dt, 0, norm[], symCount, probLog);
    if (!bErr.ok)
        return bErr;
    consumed = tdRes.value;
    return noError;
}

/// Parses a `{2, 4, 8}` family table description and builds all sub-tables inside `dt`.
ErrorInfo readAndBuildTansFamilyTables(
    scope const(ubyte)[] src,
    uint numTables,
    uint maxSymbols,
    ref TansDecTable dt,
    out ubyte rleMask,
    scope ubyte[] rleSyms,
    out size_t consumed) pure nothrow @nogc
{
    consumed = 0;
    rleMask = 0;
    dt.reset();
    if (numTables != 2 && numTables != 4 && numTables != 8)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS family requires 2, 4, or 8 tables");
    if (maxSymbols == 0 || maxSymbols > 256 || rleSyms.length < numTables)
        return ErrorInfo(ErrorKind.invalidArgs, "tANS family invalid buffer sizes");

    ushort[256][8] norms = void;
    uint probLog = 0;
    auto r = readFamilyDesc(src, numTables, maxSymbols, norms[0 .. numTables],
        probLog, rleMask, rleSyms);
    if (!r.ok)
        return r.error;

    foreach (t; 0 .. numTables)
    {
        if (rleMask & (1u << t))
        {
            auto e = buildTansDecRleTable(dt, t, probLog, rleSyms[t]);
            if (!e.ok)
                return e;
        }
        else
        {
            auto e = buildTansDecTable(dt, t, norms[t][], maxSymbols, probLog);
            if (!e.ok)
                return e;
        }
    }

    consumed = r.value;
    return noError;
}

// =========================================================================
// Unit Tests & Deterministic Fuzzing
// =========================================================================

@safe unittest
{
    // 1. RLE sub-table preserves any state and decodes identity-mapped zero-bit symbols
    foreach (pLog; tansMinLog .. tansMaxLog + 1)
    {
        immutable uint tableSize = 1u << pLog;
        ushort[256] norm = 0;
        norm[42] = cast(ushort) tableSize;

        TansDecTable dt;
        assert(buildTansDecTable(dt, 0, norm[], 256, pLog).ok);
        TansEncTable et;
        assert(buildTansEncTable(et, 0, norm[], 256, pLog).ok);

        foreach (u; 0 .. tableSize)
        {
            immutable uint cell = dt.lut[u];
            assert(cellSymbol(cell) == 42);
            assert(cellNbBits(cell) == 0);
            assert(cellNewState(cell) == u);
        }

        // Roundtrip RLE encode/decode across lengths
        foreach (len; [1, 2, 3, 4, 5, 17, 64, 500])
        {
            ubyte[] src = new ubyte[len];
            src[] = 42;
            ubyte[] comp = new ubyte[len + 128];
            auto er = tansEncode(src, comp);
            assert(er.ok);
            ubyte[] dec = new ubyte[len];
            auto dr = tansDecode(comp[0 .. er.value], len, dec);
            assert(dr.ok && dr.value == len);
            assert(dec == src);
        }
    }
}

@safe unittest
{
    // 2. Empty and boundary Order-0 round-trips (0..100, plus larger skewed & uniform)
    assert(tansEncode([], []).ok);
    assert(tansDecode([], 0, []).ok);
    assert(!tansDecode([0], 0, []).ok);

    // Exhaustive sizes 1..90 with skewed pattern
    foreach (n; 1 .. 90)
    {
        ubyte[] src = new ubyte[n];
        foreach (i; 0 .. n)
            src[i] = cast(ubyte)((i % 7 == 0) ? (i & 31) : ('A' + (i & 3)));
        ubyte[] comp = new ubyte[n * 2 + 256];
        auto er = tansEncode(src, comp);
        assert(er.ok);
        ubyte[] dec = new ubyte[n];
        auto dr = tansDecode(comp[0 .. er.value], n, dec);
        assert(dr.ok && dr.value == n);
        assert(dec == src);
    }

    // Large 64 KiB + odd tail skewed Order-0
    enum size_t bigN = 65541;
    ubyte[] big = new ubyte[bigN];
    uint rng = 0x12345678u;
    foreach (i; 0 .. bigN)
    {
        rng = rng * 1664525u + 1013904223u;
        big[i] = ((rng & 31) == 0) ? cast(ubyte)(rng >> 24) : cast(ubyte)('a' + ((rng >> 16) & 7));
    }
    ubyte[] bigComp = new ubyte[bigN * 2 + 1024];
    auto bigEr = tansEncode(big, bigComp);
    assert(bigEr.ok && bigEr.value < bigN);
    ubyte[] bigDec = new ubyte[bigN];
    auto bigDr = tansDecode(bigComp[0 .. bigEr.value], bigN, bigDec);
    assert(bigDr.ok && bigDr.value == bigN);
    assert(bigDec == big);

    // 256-symbol pseudo-random uniform data (expansion guard)
    ubyte[] unif = new ubyte[4099];
    foreach (i; 0 .. unif.length)
    {
        rng = rng * 1664525u + 1013904223u;
        unif[i] = cast(ubyte)(rng >> 24);
    }
    ubyte[] uComp = new ubyte[unif.length * 2 + 1024];
    auto uEr = tansEncode(unif, uComp);
    assert(uEr.ok);
    ubyte[] uDec = new ubyte[unif.length];
    auto uDr = tansDecode(uComp[0 .. uEr.value], unif.length, uDec);
    assert(uDr.ok && uDr.value == unif.length);
    assert(uDec == unif);
}

@safe unittest
{
    // 3. Context-indexed multi-table round-trips (numTables = 2, 8, 16)
    uint rng = 0xCAFEBABEu;
    foreach (numTables; [2u, 8u, 16u])
    {
        foreach (n; [1, 3, 4, 5, 19, 100, 12003])
        {
            ubyte[] src = new ubyte[n];
            ubyte[] ctx = new ubyte[n];
            foreach (i; 0 .. n)
            {
                rng = rng * 1664525u + 1013904223u;
                immutable uint t = (rng >> 28) % numTables;
                ctx[i] = cast(ubyte) t;
                // Context 0 strictly RLE when t == 0, others skewed
                src[i] = (t == 0) ? 99 : cast(ubyte)(t * 11 + ((rng >> 20) & 7));
            }
            ubyte[] comp = new ubyte[n * 2 + 4096];
            auto er = tansEncodeCtx(src, ctx, numTables, comp);
            assert(er.ok);
            ubyte[] dec = new ubyte[n];
            auto dr = tansDecodeCtx(comp[0 .. er.value], ctx, numTables, dec);
            assert(dr.ok && dr.value == n);
            assert(dec == src);
        }
    }
}

@safe unittest
{
    // 4. BatchO1 round-trips across short path (<64) and 4-quarter remainders (0..3)
    uint rng = 0x9E3779B9u;
    foreach (n; [0, 1, 2, 3, 4, 5, 17, 63, 64, 65, 66, 67, 68, 127, 128, 259, 4097, 32771])
    {
        ubyte[] src = new ubyte[n];
        ubyte prev = 0;
        foreach (i; 0 .. n)
        {
            rng = rng * 1664525u + 1013904223u;
            // Context-dependent distribution (some buckets sparse, some skewed)
            ubyte sym = ((prev >> 5) == 0 && (rng & 7) != 0)
                ? cast(ubyte)('0' + (rng & 3))
                : cast(ubyte)('A' + ((rng >> 8) & 15) + ((prev >> 5) * 3));
            src[i] = sym;
            prev = sym;
        }
        ubyte[] comp = new ubyte[n * 2 + 4096];
        auto er = tansEncodeO1(src, comp);
        assert(er.ok);
        ubyte[] dec = new ubyte[n];
        auto dr = tansDecodeO1(comp[0 .. er.value], n, dec);
        assert(dr.ok && dr.value == n);
        assert(dec == src);
    }
}

@safe unittest
{
    // 5. Strict validation and deterministic mutation fuzzing (550+ mutations)
    enum size_t n = 1027;
    ubyte[] src = new ubyte[n];
    foreach (i; 0 .. n)
        src[i] = cast(ubyte)((i % 5 == 0) ? (i & 63) : ('z' - (i & 3)));

    ubyte[] c0 = new ubyte[n * 2 + 512];
    auto e0 = tansEncode(src, c0);
    assert(e0.ok);
    const s0 = c0[0 .. e0.value];

    ubyte[] co1 = new ubyte[n * 2 + 4096];
    auto eo1 = tansEncodeO1(src, co1);
    assert(eo1.ok);
    const so1 = co1[0 .. eo1.value];

    ubyte[] outBuf = new ubyte[n + 16];

    // Truncations must all fail cleanly
    foreach (tLen; 0 .. s0.length)
        assert(!tansDecode(s0[0 .. tLen], n, outBuf).ok);
    foreach (tLen; 0 .. so1.length)
        assert(!tansDecodeO1(so1[0 .. tLen], n, outBuf).ok);

    // Appended trailing byte must fail
    ubyte[] withExtra = s0.dup ~ cast(ubyte) 0;
    assert(!tansDecode(withExtra, n, outBuf).ok);

    // Wrong expectedOutSize must fail
    assert(!tansDecode(s0, n + 1, outBuf).ok);
    assert(!tansDecode(s0, n - 1, outBuf).ok);
    assert(!tansDecodeO1(so1, n + 1, outBuf).ok);

    // Deterministic fuzz mutations across both Order-0 and BatchO1 streams
    uint rng = 0xDEADBEEFu;
    ubyte[] mut0 = new ubyte[s0.length];
    foreach (_; 0 .. 300)
    {
        mut0[] = s0[];
        rng = rng * 1664525u + 1013904223u;
        immutable size_t pos = rng % mut0.length;
        mut0[pos] ^= cast(ubyte)(1 + ((rng >> 16) % 255));
        cast(void) tansDecode(mut0, n, outBuf);
    }

    ubyte[] mutO1 = new ubyte[so1.length];
    foreach (_; 0 .. 300)
    {
        mutO1[] = so1[];
        rng = rng * 1664525u + 1013904223u;
        immutable size_t pos = rng % mutO1.length;
        mutO1[pos] ^= cast(ubyte)(1 + ((rng >> 16) % 255));
        cast(void) tansDecodeO1(mutO1, n, outBuf);
    }
}

@safe unittest
{
    // 6. Custom arbitrary 256-entry ctxMap pre-baked O1 LUT (with ctxMap[0] != 0)
    ubyte[256] cmap;
    foreach (s; 0 .. 256)
    {
        if (s >= '0' && s <= '9')
            cmap[s] = 2;
        else if (s >= 'a' && s <= 'z')
            cmap[s] = 6;
        else if (s >= 'A' && s <= 'Z')
            cmap[s] = 1;
        else if (s >= 128)
            cmap[s] = 4;
        else if (s == 0)
            cmap[s] = 5; // non-zero initial context offset test
        else
            cmap[s] = 7;
    }

    uint rng = 0x51A7E213u;
    foreach (n; [1, 2, 17, 63, 64, 65, 67, 129, 16387])
    {
        ubyte[] src = new ubyte[n];
        ubyte prev = 0;
        foreach (i; 0 .. n)
        {
            rng = rng * 1664525u + 1013904223u;
            immutable uint c = cmap[prev];
            ubyte sym;
            if (c == 2)
                sym = cast(ubyte)('a' + (rng & 7));
            else if (c == 6)
                sym = cast(ubyte)('0' + (rng & 3));
            else if (c == 5)
                sym = 'A';
            else if (c == 1)
                sym = cast(ubyte)(128 + ((rng >> 8) & 15));
            else
                sym = cast(ubyte)(' ' + ((rng >> 4) & 7));
            src[i] = sym;
            prev = sym;
        }

        uint[256][tansO1NumTables] counts;
        size_t[tansO1NumTables] totals;
        if (n < tansO1ParallelThreshold)
        {
            ubyte p = 0;
            foreach (b; src)
            {
                ++counts[cmap[p]][b];
                ++totals[cmap[p]];
                p = b;
            }
        }
        else
        {
            immutable size_t q = n >> 2;
            immutable size_t[4] starts = [0, q, q * 2, q * 3];
            immutable size_t[4] ends = [q, q * 2, q * 3, n];
            foreach (lane; 0 .. 4)
            {
                ubyte p = 0;
                foreach (b; src[starts[lane] .. ends[lane]])
                {
                    ++counts[cmap[p]][b];
                    ++totals[cmap[p]];
                    p = b;
                }
            }
        }

        foreach (t; 0 .. tansO1NumTables)
        {
            if (totals[t] == 0)
            {
                counts[t][0] = 1;
                totals[t] = 1;
            }
        }

        immutable uint probLog = 9;
        ushort[256][tansO1NumTables] norms = void;
        TansEncTable et;
        TansDecTable dt;
        foreach (t; 0 .. tansO1NumTables)
        {
            assert(normalizeTansCounts(counts[t][], 256, totals[t], probLog, norms[t][]).ok);
            assert(buildTansEncTable(et, t, norms[t][], 256, probLog).ok);
            assert(buildTansDecTable(dt, t, norms[t][], 256, probLog).ok);
        }

        ubyte[] comp = new ubyte[n * 2 + 256];
        auto er = tansEncodeO1WithTable(src, et, cmap[], comp);
        assert(er.ok);

        // Unbaked dt must be rejected cleanly
        ubyte[] dec = new ubyte[n];
        assert(!tansDecodeO1WithTable(comp[0 .. er.value], n, dt, dec).ok);

        assert(bakeTansO1CtxMap(dt, cmap[]).ok);
        // Double-bake must fail cleanly
        assert(!bakeTansO1CtxMap(dt, cmap[]).ok);

        auto dr = tansDecodeO1WithTable(comp[0 .. er.value], n, dt, dec);
        assert(dr.ok && dr.value == n);
        assert(dec == src);
    }
}

@safe unittest
{
    // 7. Sub-table tableIdx > 0, Ctx WithTable, O1 kLog=1/2 + rebake, and 1-state inline codec.
    // 7a. Sub-table tableIdx=2 inside 4-table dt + pos-independent decode
    ushort[256][4] fNorms;
    TansEncTable fEt;
    TansDecTable fDt;
    foreach (t; 0 .. 4)
    {
        uint[256] cnt;
        foreach (s; 0 .. 32)
            cnt[s] = s == t ? 200u : 5u;
        assert(normalizeTansCounts(cnt[], 32, 200 + 31 * 5, 10, fNorms[t][]).ok);
        assert(buildTansEncTable(fEt, t, fNorms[t][], 32, 10).ok);
        assert(buildTansDecTable(fDt, t, fNorms[t][], 32, 10).ok);
    }
    ubyte[] subSrc = new ubyte[259];
    foreach (i, ref b; subSrc)
        b = cast(ubyte)((i % 7 == 0) ? 2 : (i & 15));
    ubyte[] subComp = new ubyte[1024];
    auto sEr = tansEncodeWithTable(subSrc, fEt, subComp, 2);
    assert(sEr.ok);
    ubyte[] subDec = new ubyte[subSrc.length];
    auto sDr = tansDecodeWithTable(subComp[0 .. sEr.value], subSrc.length, fDt, subDec, 2);
    assert(sDr.ok && sDr.value == subSrc.length && subDec == subSrc);

    // 7b. tansEncodeCtxWithTable / tansDecodeCtxWithTable round-trip
    ubyte[] ctxArr = new ubyte[subSrc.length];
    foreach (i; 0 .. ctxArr.length)
        ctxArr[i] = cast(ubyte)(i & 3);
    auto cEr = tansEncodeCtxWithTable(subSrc, ctxArr, fEt, subComp);
    assert(cEr.ok);
    auto cDr = tansDecodeCtxWithTable(subComp[0 .. cEr.value], ctxArr, fDt, subDec);
    assert(cDr.ok && cDr.value == subSrc.length && subDec == subSrc);

    // 7c. BatchO1 kLog=1 (2 tables) and kLog=2 (4 tables) + rebakeTansO1CtxMap
    foreach (uint numTbl; [2u, 4u])
    {
        immutable uint probLog = tansMaxLogForTables(numTbl);
        uint[256][4] cntO1;
        ubyte[256] mapA;
        ubyte[256] mapB;
        foreach (s; 0 .. 256)
        {
            mapA[s] = cast(ubyte)(s % numTbl);
            mapB[s] = cast(ubyte)((s * 3 + 1) % numTbl);
        }
        TansEncTable etO1;
        TansDecTable dtO1;
        foreach (t; 0 .. numTbl)
        {
            foreach (s; 0 .. 32)
                cntO1[t][s] = (s & (numTbl - 1)) == t ? 120u : 4u;
            ushort[256] nm;
            assert(normalizeTansCounts(cntO1[t][], 32, 32 * 4 + (32 / numTbl) * 116, probLog, nm[]).ok);
            assert(buildTansEncTable(etO1, t, nm[], 32, probLog).ok);
            assert(buildTansDecTable(dtO1, t, nm[], 32, probLog).ok);
        }
        foreach (n; [1, 3, 64, 65, 259])
        {
            ubyte[] dIn = new ubyte[n];
            foreach (i; 0 .. n)
                dIn[i] = cast(ubyte)((i * 5 + 3) & 31);
            ubyte[] cBuf = new ubyte[n * 2 + 128];
            ubyte[] dOut = new ubyte[n];

            auto eA = tansEncodeO1WithTable(dIn, etO1, mapA[], cBuf);
            assert(eA.ok);
            assert(bakeTansO1CtxMap(dtO1, mapA[]).ok);
            auto dA = tansDecodeO1WithTable(cBuf[0 .. eA.value], n, dtO1, dOut);
            assert(dA.ok && dA.value == n && dOut == dIn);

            auto eB = tansEncodeO1WithTable(dIn, etO1, mapB[], cBuf);
            assert(eB.ok);
            assert(rebakeTansO1CtxMap(dtO1, mapB[]).ok);
            auto dB = tansDecodeO1WithTable(cBuf[0 .. eB.value], n, dtO1, dOut);
            assert(dB.ok && dB.value == n && dOut == dIn);
            // Reset unbaked state for next length iteration.
            dtO1.reset();
            foreach (t; 0 .. numTbl)
            {
                ushort[256] nm;
                assert(normalizeTansCounts(cntO1[t][], 32, 32 * 4 + (32 / numTbl) * 116, probLog, nm[]).ok);
                assert(buildTansDecTable(dtO1, t, nm[], 32, probLog).ok);
            }
        }
    }

    // 7d. 1-state inline codec round-trip (N = 1, 2, 19, 300) + truncation rejection
    foreach (n; [1, 2, 19, 300])
    {
        ubyte[] sIn = new ubyte[n];
        ubyte[] cIn = new ubyte[n];
        foreach (i; 0 .. n)
        {
            sIn[i] = cast(ubyte)((i * 7) & 31);
            cIn[i] = cast(ubyte)((i * 3) & 3);
        }
        ubyte[] cOut = new ubyte[n * 2 + 64];
        auto e1 = tansEncode1StateCtxWithTable(sIn, cIn, fEt, cOut);
        assert(e1.ok);

        Tans1DecState st1;
        size_t payOff = 0;
        assert(st1.init(cOut[0 .. e1.value], fDt, payOff).ok);
        scope const(ubyte)[] stream = cOut[payOff .. e1.value];
        ubyte[] sOut = new ubyte[n];
        foreach (i; 0 .. n)
        {
            ubyte sym = 0;
            assert(st1.step(stream, fDt, cIn[i], i + 1 < n, sym));
            sOut[i] = sym;
        }
        assert(st1.isFinished(stream) && sOut == sIn);
    }

    // 7e. readAndBuildTansSingleTable / readAndBuildTansFamilyTables reusing dirty dt
    ubyte[512] tblWire;
    auto tw = writeTableDesc(fNorms[0][], 32, 10, tblWire[]);
    assert(tw.ok);
    size_t cons = 0;
    assert(readAndBuildTansSingleTable(tblWire[0 .. tw.value], 32, 12, fDt, cons).ok);
    assert(cons == tw.value && fDt.numTables == 1 && fDt.probLog == 10);

    auto fw = writeFamilyDesc(fNorms[0 .. 4], 32, 10, tblWire[]);
    assert(fw.ok);
    ubyte rm = 0;
    ubyte[4] rsy;
    assert(readAndBuildTansFamilyTables(tblWire[0 .. fw.value], 4, 32, fDt, rm, rsy[], cons).ok);
    assert(cons == fw.value && fDt.numTables == 4 && rm == 0);
}
