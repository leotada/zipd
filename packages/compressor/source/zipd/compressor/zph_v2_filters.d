/**
 * Reversibly invertible block pre-filters (BCJ x86-64, BCJ ARM64, Delta-1/2/4/8)
 * and false-positive-resistant filter detector for ZPH v2 (`ZPH_V2_SPEC.md` §4.3 & §10.3).
 *
 * Every filter is an exact bijection on arbitrary byte sequences of any length and offset.
 * Pure @safe D compatible with -preview=dip1000.
 */
module zipd.compressor.zph_v2_filters;

import core.bitop : popcnt;
import zipd.compressor.zph_ans : log2Price;
import zipd.compressor.zph_table : load32LE, store32LE, zphPriceOne;
import zipd.compressor.zph_v2_format : ZphV2Filter;

@safe:

private bool hasZeroByte64(ulong x) pure nothrow @nogc
{
    pragma(inline, true);
    return ((x - 0x0101_0101_0101_0101uL) & ~x & 0x8080_8080_8080_8080uL) != 0;
}

private void applyBcjX86(
    bool encode,
    scope const(ubyte)[] src,
    scope ubyte[] dst,
    ulong baseIp) pure nothrow @nogc
{
    immutable size_t n = src.length;
    immutable bool inPlace = (src is dst[0 .. n]);
    uint cooldown = 0;
    size_t i = 0;
    while (i + 5 <= n)
    {
        if (cooldown == 0)
        {
            while (i + 32 <= n)
            {
                immutable ubyte[32] blk = src[i .. i + 32];
                ubyte hit = 0;
                static foreach (k; 0 .. 32)
                    hit |= cast(ubyte)((blk[k] & 0xFEu) == 0xE8u);
                if (hit != 0)
                    break;
                if (!inPlace)
                    dst[i .. i + 32] = blk[];
                i += 32;
            }
            while (i + 8 <= n)
            {
                immutable ubyte[8] blk8 = src[i .. i + 8];
                immutable ulong w = cast(ulong) blk8[0]
                    | (cast(ulong) blk8[1] << 8)
                    | (cast(ulong) blk8[2] << 16)
                    | (cast(ulong) blk8[3] << 24)
                    | (cast(ulong) blk8[4] << 32)
                    | (cast(ulong) blk8[5] << 40)
                    | (cast(ulong) blk8[6] << 48)
                    | (cast(ulong) blk8[7] << 56);
                if (hasZeroByte64((w & 0xFEFE_FEFE_FEFE_FEFEuL) ^ 0xE8E8_E8E8_E8E8_E8E8uL))
                    break;
                if (!inPlace)
                    dst[i .. i + 8] = blk8[];
                i += 8;
            }
            if (i + 5 > n)
                break;
        }
        immutable ubyte op = src[i];
        immutable ubyte msb = src[i + 4];
        if (cooldown == 0 && (op == 0xE8 || op == 0xE9)
            && (msb == 0x00 || msb == 0xFF))
        {
            immutable uint srcVal = load32LE(src, i + 1);
            immutable uint v25 = srcVal & 0x01FF_FFFFu;
            immutable uint ip = cast(uint)((baseIp + i + 5) & 0x01FF_FFFFu);
            immutable uint d25 = (encode ? (v25 + ip) : (v25 - ip)) & 0x01FF_FFFFu;
            immutable uint outVal = (d25 & 0x00FF_FFFFu)
                | ((d25 & 0x0100_0000u) ? 0xFF00_0000u : 0x0000_0000u);
            dst[i] = op;
            store32LE(dst, i + 1, outVal);
            i += 5;
        }
        else
        {
            dst[i] = op;
            if (op == 0xE8 || op == 0xE9)
                cooldown = 3;
            else if (cooldown > 0)
                --cooldown;
            ++i;
        }
    }
    while (i < n)
    {
        dst[i] = src[i];
        ++i;
    }
}

private void applyBcjArm64(
    bool encode,
    scope const(ubyte)[] src,
    scope ubyte[] dst,
    ulong baseIp) pure nothrow @nogc
{
    immutable size_t n = src.length;
    size_t i = 0;
    while (i + 4 <= n)
    {
        immutable uint insn = load32LE(src, i);
        if ((insn & 0xFC00_0000u) == 0x9400_0000u)
        {
            immutable uint imm = insn & 0x03FF_FFFFu;
            immutable uint pc = cast(uint)((baseIp + i) >> 2);
            immutable uint outImm = (encode ? (imm + pc) : (imm - pc)) & 0x03FF_FFFFu;
            store32LE(dst, i, 0x9400_0000u | outImm);
        }
        else
        {
            store32LE(dst, i, insn);
        }
        i += 4;
    }
    while (i < n)
    {
        dst[i] = src[i];
        ++i;
    }
}

private void applyDeltaEncode(size_t S)(
    scope const(ubyte)[] src,
    scope ubyte[] dst) pure nothrow @nogc
{
    immutable size_t n = src.length;
    if (n > S)
    {
        // Reverse iteration also supports identical src/dst slices safely.
        foreach_reverse (i; S .. n)
            dst[i] = cast(ubyte)(src[i] - src[i - S]);
    }
    immutable size_t head = n < S ? n : S;
    foreach (i; 0 .. head)
        dst[i] = src[i];
}

private void applyDeltaDecode(size_t S)(
    scope const(ubyte)[] src,
    scope ubyte[] dst) pure nothrow @nogc
{
    immutable size_t n = src.length;
    immutable size_t head = n < S ? n : S;
    foreach (i; 0 .. head)
        dst[i] = src[i];
    foreach (i; S .. n)
        dst[i] = cast(ubyte)(src[i] + dst[i - S]);
}

/// Applies forward pre-filter `filter` to `src`, writing `src.length` bytes into `dst`.
void applyV2FilterEncode(
    ZphV2Filter filter,
    scope const(ubyte)[] src,
    scope ubyte[] dst,
    ulong baseIp) pure nothrow @nogc
{
    assert(dst.length >= src.length);
    if (src.length == 0)
        return;

    final switch (filter)
    {
        case ZphV2Filter.none:
            if (src !is dst[0 .. src.length])
                dst[0 .. src.length] = src[];
            break;
        case ZphV2Filter.bcjX86:
            applyBcjX86(true, src, dst, baseIp);
            break;
        case ZphV2Filter.bcjArm64:
            applyBcjArm64(true, src, dst, baseIp);
            break;
        case ZphV2Filter.delta1:
            applyDeltaEncode!1(src, dst);
            break;
        case ZphV2Filter.delta2:
            applyDeltaEncode!2(src, dst);
            break;
        case ZphV2Filter.delta4:
            applyDeltaEncode!4(src, dst);
            break;
        case ZphV2Filter.delta8:
            applyDeltaEncode!8(src, dst);
            break;
    }
}

/// Applies exact inverse filter `filter` to `src`, restoring `src.length` bytes into `dst`.
void applyV2FilterDecode(
    ZphV2Filter filter,
    scope const(ubyte)[] src,
    scope ubyte[] dst,
    ulong baseIp) pure nothrow @nogc
{
    assert(dst.length >= src.length);
    if (src.length == 0)
        return;

    final switch (filter)
    {
        case ZphV2Filter.none:
            if (src !is dst[0 .. src.length])
                dst[0 .. src.length] = src[];
            break;
        case ZphV2Filter.bcjX86:
            applyBcjX86(false, src, dst, baseIp);
            break;
        case ZphV2Filter.bcjArm64:
            applyBcjArm64(false, src, dst, baseIp);
            break;
        case ZphV2Filter.delta1:
            applyDeltaDecode!1(src, dst);
            break;
        case ZphV2Filter.delta2:
            applyDeltaDecode!2(src, dst);
            break;
        case ZphV2Filter.delta4:
            applyDeltaDecode!4(src, dst);
            break;
        case ZphV2Filter.delta8:
            applyDeltaDecode!8(src, dst);
            break;
    }
}

// ------------------------------------------------------------------ //
// Filter Detection Heuristic

private void markSketch(ref ulong[16] bits, uint val) pure nothrow @nogc
{
    uint h = (val * 0x9E37_79B1u) ^ (val >> 16);
    h *= 0x85EB_CA77u;
    immutable uint bit = (h >> 22) & 1023u;
    bits[bit >> 6] |= 1uL << (bit & 63u);
}

private uint countSketch(ref const(ulong[16]) bits) pure nothrow @nogc
{
    uint total = 0;
    foreach (w; bits)
        total += popcnt(cast(uint) w) + popcnt(cast(uint)(w >> 32));
    return total;
}

private ulong order0SampleCost(scope const(uint[256]) counts, size_t total)
    pure nothrow @nogc
{
    if (total == 0)
        return 0;
    immutable ulong full = log2Price(total);
    ulong cost = 0;
    foreach (c; counts)
    {
        if (c == 0)
            continue;
        immutable ulong p = log2Price(c);
        cost += cast(ulong) c * (full > p ? full - p : 0);
    }
    return cost;
}

private ulong deltaSampleCost(size_t S)(scope const(ubyte)[] sample) pure nothrow @nogc
{
    uint[256] counts;
    immutable size_t n = sample.length;
    immutable size_t head = n < S ? n : S;
    foreach (i; 0 .. head)
        ++counts[sample[i]];
    foreach (i; S .. n)
        ++counts[cast(ubyte)(sample[i] - sample[i - S])];
    return order0SampleCost(counts, n);
}

/// Selects the best filter for `block` starting at `baseIp` in the frame.
ZphV2Filter detectV2Filter(scope const(ubyte)[] block, ulong baseIp) pure nothrow @nogc
{
    if (block.length < 64)
        return ZphV2Filter.none;

    immutable size_t probeLen = block.length > 65_536 ? 65_536 : block.length;
    scope const(ubyte)[] probe = block[0 .. probeLen];

    // 1. Probe x86-64 BCJ using 1024-bit hash sketch over relative vs converted targets.
    {
        ulong[16] skV25;
        ulong[16] skD25;
        size_t sites = 0;
        uint cooldown = 0;
        size_t i = 0;
        while (i + 5 <= probe.length)
        {
            immutable ubyte op = probe[i];
            immutable ubyte msb = probe[i + 4];
            if (cooldown == 0 && (op == 0xE8 || op == 0xE9)
                && (msb == 0x00 || msb == 0xFF))
            {
                immutable uint v25 = load32LE(probe, i + 1) & 0x01FF_FFFFu;
                immutable uint ip = cast(uint)((baseIp + i + 5) & 0x01FF_FFFFu);
                immutable uint d25 = (v25 + ip) & 0x01FF_FFFFu;
                markSketch(skV25, v25);
                markSketch(skD25, d25);
                ++sites;
                i += 5;
            }
            else
            {
                if (op == 0xE8 || op == 0xE9)
                    cooldown = 3;
                else if (cooldown > 0)
                    --cooldown;
                ++i;
            }
        }
        immutable size_t minSites = probe.length / 256 < 8 ? 8 : probe.length / 256;
        if (sites >= minSites)
        {
            immutable uint uniqV = countSketch(skV25);
            immutable uint uniqD = countSketch(skD25);
            if (uniqD * 100u <= uniqV * 85u)
                return ZphV2Filter.bcjX86;
        }
    }

    // 2. Probe ARM64 BCJ using 1024-bit hash sketch over BL targets.
    {
        ulong[16] skOrig;
        ulong[16] skConv;
        size_t sites = 0;
        for (size_t i = 0; i + 4 <= probe.length; i += 4)
        {
            immutable uint insn = load32LE(probe, i);
            if ((insn & 0xFC00_0000u) == 0x9400_0000u)
            {
                immutable uint imm = insn & 0x03FF_FFFFu;
                immutable uint pc = cast(uint)((baseIp + i) >> 2);
                immutable uint conv = (imm + pc) & 0x03FF_FFFFu;
                markSketch(skOrig, imm);
                markSketch(skConv, conv);
                ++sites;
            }
        }
        immutable size_t minArm = probe.length / 512 < 8 ? 8 : probe.length / 512;
        if (sites >= minArm)
        {
            immutable uint uniqOrig = countSketch(skOrig);
            immutable uint uniqConv = countSketch(skConv);
            if (uniqConv * 100u <= uniqOrig * 85u)
                return ZphV2Filter.bcjArm64;
        }
    }

    // 3. Probe Delta-1/2/4/8 via Order-0 Shannon cost on up to 8 KiB prefix.
    immutable size_t sampleLen = block.length < 8192 ? block.length : 8192;
    scope const(ubyte)[] sample = block[0 .. sampleLen];

    uint[256] baseCounts;
    foreach (b; sample)
        ++baseCounts[b];
    immutable ulong baseCost = order0SampleCost(baseCounts, sampleLen);

    static immutable ZphV2Filter[4] deltaModes = [
        ZphV2Filter.delta1,
        ZphV2Filter.delta2,
        ZphV2Filter.delta4,
        ZphV2Filter.delta8,
    ];
    immutable ulong[4] deltaCosts = [
        deltaSampleCost!1(sample),
        deltaSampleCost!2(sample),
        deltaSampleCost!4(sample),
        deltaSampleCost!8(sample),
    ];

    ulong bestCost = baseCost;
    ZphV2Filter bestFilter = ZphV2Filter.none;
    foreach (idx; 0 .. 4)
    {
        if (deltaCosts[idx] < bestCost)
        {
            bestCost = deltaCosts[idx];
            bestFilter = deltaModes[idx];
        }
    }

    immutable ulong minGain = cast(ulong) sampleLen * (zphPriceOne / 16); // >= 0.0625 b/B
    if (bestFilter != ZphV2Filter.none &&
        bestCost * 100u <= baseCost * 96u &&
        baseCost - bestCost >= minGain)
        return bestFilter;

    return ZphV2Filter.none;
}

// ------------------------------------------------------------------ //
// Unit Tests

@safe unittest
{
    // 1. Exhaustive bijection proof across all filters, edge lengths, adversarial bytes, and large baseIp.
    static immutable ZphV2Filter[7] allFilters = [
        ZphV2Filter.none,
        ZphV2Filter.bcjX86,
        ZphV2Filter.bcjArm64,
        ZphV2Filter.delta1,
        ZphV2Filter.delta2,
        ZphV2Filter.delta4,
        ZphV2Filter.delta8,
    ];
    static immutable size_t[13] lengths = [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 4099];
    static immutable ulong[4] ips = [0, 12345, 0x01FF_FFFCuL, 0x1_2345_6789uL];

    uint rng = 0x7F4A_7C15u;
    foreach (n; lengths)
    {
        ubyte[] orig = new ubyte[n];
        ubyte[] adv = new ubyte[n];
        foreach (i; 0 .. n)
        {
            rng = rng * 1664525u + 1013904223u;
            orig[i] = cast(ubyte)(rng >> 24);
            // Adversarial sequence dense in E8/E9/00/FF and 94..97 opcodes
            final switch (i % 5)
            {
                case 0: adv[i] = (i & 1) ? 0xE8 : 0xE9; break;
                case 1: adv[i] = cast(ubyte)(0x94 + (i & 3)); break;
                case 2: adv[i] = cast(ubyte)(rng >> 16); break;
                case 3: adv[i] = 0x00; break;
                case 4: adv[i] = ((i / 5) & 1) ? 0x00 : 0xFF; break;
            }
        }

        ubyte[] encoded = new ubyte[n];
        ubyte[] decoded = new ubyte[n];

        foreach (baseIp; ips)
        {
            foreach (f; allFilters)
            {
                applyV2FilterEncode(f, orig, encoded, baseIp);
                applyV2FilterDecode(f, encoded, decoded, baseIp);
                assert(decoded == orig);

                applyV2FilterEncode(f, adv, encoded, baseIp);
                applyV2FilterDecode(f, encoded, decoded, baseIp);
                assert(decoded == adv);
            }
        }
    }

    // 1b. Overlapping BCJ x86-64 collision torture test (incl. in-place round-trip)
    static immutable ubyte[6] bcjAlphabet = [0xE8, 0xE9, 0x00, 0xFF, 0x01, 0xFA];
    ubyte[] bcjTorture = new ubyte[2048];
    foreach (i; 0 .. bcjTorture.length)
    {
        rng = rng * 1664525u + 1013904223u;
        bcjTorture[i] = bcjAlphabet[(rng >> 24) % bcjAlphabet.length];
    }
    static immutable ubyte[12] explicitOverlap = [
        0xE9, 0xF7, 0xE8, 0xFB, 0xFA, 0xFF, 0xFF, 0xE8, 0xE9, 0x00, 0x00, 0xFF
    ];
    bcjTorture[0 .. explicitOverlap.length] = explicitOverlap[];

    ubyte[] tWork = new ubyte[bcjTorture.length];
    ubyte[] tDec = new ubyte[bcjTorture.length];
    foreach (baseIp; ips)
    {
        applyV2FilterEncode(ZphV2Filter.bcjX86, bcjTorture, tWork, baseIp);
        applyV2FilterDecode(ZphV2Filter.bcjX86, tWork, tDec, baseIp);
        assert(tDec == bcjTorture);

        // In-place safety check (`src is dst`)
        tWork[] = bcjTorture[];
        applyV2FilterEncode(ZphV2Filter.bcjX86, tWork, tWork, baseIp);
        applyV2FilterDecode(ZphV2Filter.bcjX86, tWork, tWork, baseIp);
        assert(tWork == bcjTorture);
    }
}

@safe unittest
{
    // 2. Filter detector validation & false-positive resistance
    // 2a. Synthetic x86-64 code with repeated CALLs to 3 functions
    ubyte[] x86 = new ubyte[2048];
    foreach (i, ref b; x86)
        b = cast(ubyte)((i * 29) ^ 0x55);
    immutable uint[3] targets = [0x0100_0100u, 0x0100_0420u, 0x00FF_FE00u];
    foreach (k; 0 .. 40)
    {
        immutable size_t pos = k * 37;
        immutable uint ip = cast(uint)(0x0100_0000u + pos + 5);
        immutable uint tgt = targets[k % 3];
        immutable uint rel = (tgt - ip) & 0xFFFF_FFFFu;
        x86[pos] = 0xE8;
        store32LE(x86, pos + 1, rel);
    }
    assert(detectV2Filter(x86, 0x0100_0000u) == ZphV2Filter.bcjX86);

    // 2b. Synthetic ARM64 code with repeated BL calls
    ubyte[] arm64 = new ubyte[2048];
    for (size_t i = 0; i < arm64.length; i += 4)
        store32LE(arm64, i, 0xD503_201Fu ^ cast(uint) i); // NOP-ish pattern
    immutable uint[3] armTargets = [0x0040_0000u, 0x0040_1000u, 0x003F_F000u];
    foreach (k; 0 .. 32)
    {
        immutable size_t pos = k * 48;
        immutable uint tgt = armTargets[k % 3];
        immutable uint relWords = ((tgt - cast(uint) pos) >> 2) & 0x03FF_FFFFu;
        store32LE(arm64, pos, 0x9400_0000u | relWords);
    }
    assert(detectV2Filter(arm64, 0) == ZphV2Filter.bcjArm64);

    // 2c. 16-bit smooth linear table -> delta2
    ubyte[] pcm16 = new ubyte[2048];
    for (size_t i = 0; i < 1024; ++i)
    {
        immutable ushort v = cast(ushort)(i * 19 + 1000);
        pcm16[i * 2] = cast(ubyte)(v & 0xFF);
        pcm16[i * 2 + 1] = cast(ubyte)(v >> 8);
    }
    assert(detectV2Filter(pcm16, 0) == ZphV2Filter.delta2);

    // 2d. 32-bit monotonic table -> delta4
    ubyte[] tbl32 = new ubyte[2048];
    for (size_t i = 0; i < 512; ++i)
        store32LE(tbl32, i * 4, cast(uint)(0x1234_0000u + i * 71u));
    assert(detectV2Filter(tbl32, 0) == ZphV2Filter.delta4);

    // 2e. UTF-16LE English prose + noise must never false-trigger BCJ
    ubyte[] utf16 = new ubyte[2048];
    for (size_t i = 0; i < utf16.length; i += 2)
    {
        utf16[i] = cast(ubyte)(' ' + ((i * 7) % 90));
        utf16[i + 1] = 0x00;
    }
    immutable fUtf = detectV2Filter(utf16, 0);
    assert(fUtf != ZphV2Filter.bcjX86 && fUtf != ZphV2Filter.bcjArm64);

    // Random noise must stay unfiltered
    ubyte[] noise = new ubyte[2048];
    uint rng = 0xCAFE_1234u;
    foreach (ref b; noise)
    {
        rng = rng * 1664525u + 1013904223u;
        b = cast(ubyte)(rng >> 24);
    }
    assert(detectV2Filter(noise, 0) == ZphV2Filter.none);
}
