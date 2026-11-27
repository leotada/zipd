/**
 * Forward LSB-first 64-bit ExtraBits reader and writer for ZPH v2
 * (`ZPH_V2_SPEC.md` §8.1 & §10.2).
 *
 * Pure `@safe nothrow @nogc`, with no unsafe blocks or `bswap`.
 * The fast-path guard requires at least 16 bytes remaining so `readPairFast`
 * (advancing up to 5 bytes) followed by `readOneFast` (loading 8 bytes)
 * never exceeds slice bounds.
 */
module zipd.compressor.zph_extrabits;

import zipd.compressor.errors : Result, ErrorKind, success, failure;

@safe:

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

/// Forward LSB-first bit writer producing streams for `ExtraBitsReader`.
struct ExtraBitsWriter
{
    private ubyte[] buf;
    private size_t pos;
    private ulong bitBuf;
    private uint bitCount;
    private bool overflow;

    this(return scope ubyte[] output) pure nothrow @nogc return scope
    {
        this.buf = output;
    }

    /// Append the low `nBits` (0..31) of `value`.
    pragma(inline, true)
    void writeBits(uint value, uint nBits) pure nothrow @nogc scope
    {
        assert(nBits <= 31);
        if (nBits == 0)
            return;
        bitBuf |= (cast(ulong) value & ((1UL << nBits) - 1)) << bitCount;
        bitCount += nBits;
        if (bitCount >= 32)
        {
            if (pos + 4 <= buf.length)
            {
                buf[pos]     = cast(ubyte)(bitBuf & 0xFF);
                buf[pos + 1] = cast(ubyte)((bitBuf >> 8) & 0xFF);
                buf[pos + 2] = cast(ubyte)((bitBuf >> 16) & 0xFF);
                buf[pos + 3] = cast(ubyte)((bitBuf >> 24) & 0xFF);
                pos += 4;
                bitBuf >>= 32;
                bitCount -= 32;
            }
            else
            {
                while (bitCount >= 8)
                {
                    if (pos >= buf.length)
                    {
                        overflow = true;
                        bitBuf = 0;
                        bitCount = 0;
                        return;
                    }
                    buf[pos++] = cast(ubyte)(bitBuf & 0xFF);
                    bitBuf >>= 8;
                    bitCount -= 8;
                }
            }
        }
    }

    /// Flush remaining bits with zero high-order padding. Returns byte length.
    Result!size_t finish() pure nothrow @nogc scope
    {
        while (!overflow && bitCount >= 8)
        {
            if (pos >= buf.length)
            {
                overflow = true;
                bitBuf = 0;
                bitCount = 0;
                break;
            }
            buf[pos++] = cast(ubyte)(bitBuf & 0xFF);
            bitBuf >>= 8;
            bitCount -= 8;
        }
        if (!overflow && bitCount > 0)
        {
            if (pos >= buf.length)
                overflow = true;
            else
            {
                buf[pos++] = cast(ubyte)(bitBuf & 0xFF);
                bitBuf = 0;
                bitCount = 0;
            }
        }
        if (overflow)
            return failure!size_t(ErrorKind.internal,
                "extrabits output buffer overflow");
        return success(pos);
    }
}

/// Forward LSB-first 64-bit bit reader over a borrowed byte slice.
struct ExtraBitsReader
{
    private const(ubyte)[] src;
    private size_t pos;
    private uint bitOff;

    this(return scope const(ubyte)[] input) pure nothrow @nogc return scope
    {
        this.src = input;
    }

    /// True when at least 16 bytes remain, guaranteeing `readPairFast`
    /// followed by `readOneFast` stay within slice bounds.
    pragma(inline, true)
    bool hasFastRoom() const pure nothrow @nogc scope
    {
        return pos + 16 <= src.length;
    }

    /// Read two bitfields `(n1, n2)` (`n1 <= 24`, `n2 <= 24`,
    /// `n1 + n2 <= 48`) using a single 64-bit load. Requires `hasFastRoom`.
    pragma(inline, true)
    void readPairFast(uint n1, out uint v1, uint n2, out uint v2)
        pure nothrow @nogc scope
    {
        assert(n1 <= 24 && n2 <= 24 && n1 + n2 <= 48);
        assert(hasFastRoom());
        const ulong w = load64LE(src, pos) >> bitOff;
        v1 = n1 == 0 ? 0 : cast(uint)(w & ((1UL << n1) - 1));
        v2 = n2 == 0 ? 0 : cast(uint)((w >> n1) & ((1UL << n2) - 1));
        const uint tot = bitOff + n1 + n2;
        pos += tot >> 3;
        bitOff = tot & 7;
    }

    /// Read one bitfield `n` (`n <= 31`) using a 64-bit load. Requires at
    /// least 8 bytes remaining (`pos + 8 <= src.length`).
    pragma(inline, true)
    void readOneFast(uint n, out uint v) pure nothrow @nogc scope
    {
        assert(n <= 31);
        assert(pos + 8 <= src.length);
        const ulong w = load64LE(src, pos) >> bitOff;
        v = n == 0 ? 0 : cast(uint)(w & ((1UL << n) - 1));
        const uint tot = bitOff + n;
        pos += tot >> 3;
        bitOff = tot & 7;
    }

    /// Read three bitfields `(n1, n2, n3)` (`n_i <= 31`) using a single
    /// 64-bit load when `n1 + n2 + n3 <= 56`, otherwise falling back to
    /// `readPairFast` + `readOneFast`. Requires `hasFastRoom`.
    pragma(inline, true)
    void readTripleFast(uint n1, out uint v1, uint n2, out uint v2,
        uint n3, out uint v3) pure nothrow @nogc scope
    {
        assert(n1 <= 31 && n2 <= 31 && n3 <= 31);
        assert(hasFastRoom());
        if (n1 + n2 + n3 <= 56)
        {
            const ulong w = load64LE(src, pos) >> bitOff;
            v1 = n1 == 0 ? 0 : cast(uint)(w & ((1UL << n1) - 1));
            v2 = n2 == 0 ? 0 : cast(uint)((w >> n1) & ((1UL << n2) - 1));
            v3 = n3 == 0 ? 0 : cast(uint)((w >> (n1 + n2)) & ((1UL << n3) - 1));
            const uint tot = bitOff + n1 + n2 + n3;
            pos += tot >> 3;
            bitOff = tot & 7;
        }
        else
        {
            readPairFast(n1, v1, n2, v2);
            readOneFast(n3, v3);
        }
    }

    /// Safe byte-by-byte bit reader for the end of the stream.
    bool readBitsSafe(uint n, out uint v) pure nothrow @nogc scope
    {
        assert(n <= 31);
        if (n == 0)
        {
            v = 0;
            return true;
        }
        if (pos >= src.length)
            return false;
        const uint availFirst = 8 - bitOff;
        if (n <= availFirst)
        {
            v = cast(uint)((src[pos] >> bitOff) & ((1u << n) - 1));
            const uint nextOff = bitOff + n;
            pos += nextOff >> 3;
            bitOff = nextOff & 7;
            return true;
        }
        ulong acc = cast(ulong)(src[pos] >> bitOff);
        uint have = availFirst;
        size_t p = pos + 1;
        while (have + 8 <= n)
        {
            if (p >= src.length)
                return false;
            acc |= cast(ulong) src[p++] << have;
            have += 8;
        }
        uint nextOff = 0;
        if (have < n)
        {
            if (p >= src.length)
                return false;
            const uint rem = n - have;
            acc |= cast(ulong)(src[p] & ((1u << rem) - 1)) << have;
            nextOff = rem;
        }
        pos = p;
        bitOff = nextOff;
        v = cast(uint) acc;
        return true;
    }

    /// True iff all bytes were consumed and any trailing padding bits are 0.
    bool isFinished() const pure nothrow @nogc scope
    {
        return (bitOff == 0 && pos == src.length)
            || (bitOff > 0 && pos + 1 == src.length && (src[pos] >> bitOff) == 0);
    }
}

@safe unittest
{
    // Round-trip across 0..26 bit values crossing fast-path and safe tail.
    ubyte[512] storage;
    uint[60] vals;
    uint[60] bits;
    uint x = 0x9E37_79B9;
    auto w = ExtraBitsWriter(storage[]);
    foreach (i; 0 .. 20)
    {
        const uint b1 = (i * 5) % 20;
        const uint b2 = (i * 7 + 1) % 19;
        const uint b3 = (i * 11 + 3) % 27;
        x = x * 1664525 + 1013904223;
        const uint v1 = b1 == 0 ? 0 : (x & ((1u << b1) - 1));
        x = x * 1664525 + 1013904223;
        const uint v2 = b2 == 0 ? 0 : (x & ((1u << b2) - 1));
        x = x * 1664525 + 1013904223;
        const uint v3 = b3 == 0 ? 0 : (x & ((1u << b3) - 1));
        vals[3 * i + 0] = v1; bits[3 * i + 0] = b1;
        vals[3 * i + 1] = v2; bits[3 * i + 1] = b2;
        vals[3 * i + 2] = v3; bits[3 * i + 2] = b3;
        w.writeBits(v1, b1);
        w.writeBits(v2, b2);
        w.writeBits(v3, b3);
    }
    auto fin = w.finish();
    assert(fin.ok);
    const stream = storage[0 .. fin.value];

    // Mixed fast-path + tail read.
    auto r = ExtraBitsReader(stream);
    bool usedFast = false, usedTail = false;
    foreach (i; 0 .. 20)
    {
        uint g1, g2, g3;
        if (r.hasFastRoom())
        {
            usedFast = true;
            r.readPairFast(bits[3 * i], g1, bits[3 * i + 1], g2);
            r.readOneFast(bits[3 * i + 2], g3);
        }
        else
        {
            usedTail = true;
            assert(r.readBitsSafe(bits[3 * i], g1));
            assert(r.readBitsSafe(bits[3 * i + 1], g2));
            assert(r.readBitsSafe(bits[3 * i + 2], g3));
        }
        assert(g1 == vals[3 * i] && g2 == vals[3 * i + 1]
            && g3 == vals[3 * i + 2]);
    }
    assert(usedFast && usedTail && r.isFinished());

    // Pure safe read must also match and reject non-zero trailing pad or truncation.
    auto rs = ExtraBitsReader(stream);
    foreach (k; 0 .. 60)
    {
        uint g;
        assert(rs.readBitsSafe(bits[k], g) && g == vals[k]);
    }
    assert(rs.isFinished());

    if (fin.value > 0)
    {
        // Truncation check.
        auto rtrunc = ExtraBitsReader(stream[0 .. $ - 1]);
        bool failed = false;
        foreach (k; 0 .. 60)
        {
            uint g;
            if (!rtrunc.readBitsSafe(bits[k], g))
            {
                failed = true;
                break;
            }
        }
        assert(failed || !rtrunc.isFinished());
    }

    // Non-zero trailing padding rejection (1-bit stream with bit 7 set).
    immutable ubyte[1] badPad = [0x81];
    auto rp = ExtraBitsReader(badPad[]);
    uint gv;
    assert(rp.readBitsSafe(1, gv) && gv == 1);
    assert(!rp.isFinished());

    // Overflow check on tiny buffer.
    ubyte[1] tiny;
    auto wt = ExtraBitsWriter(tiny[]);
    wt.writeBits(0x3FFFF, 18);
    assert(!wt.finish().ok);
}
