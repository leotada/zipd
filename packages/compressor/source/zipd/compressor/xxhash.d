/**
 * XXH64 (seed-configurable), used for the ZSTD frame content checksum.
 *
 * RFC 8878 stores the low 32 bits of XXH64(content, seed = 0) in
 * little-endian order after the last block of a frame.
 */
module zipd.compressor.xxhash;

import core.bitop : rol;
import std.bitmanip : littleEndianToNative;

@safe:

private enum ulong prime1 = 0x9E3779B185EBCA87UL;
private enum ulong prime2 = 0xC2B2AE3D27D4EB4FUL;
private enum ulong prime3 = 0x165667B19E3779F9UL;
private enum ulong prime4 = 0x85EBCA77C2B2AE63UL;
private enum ulong prime5 = 0x27D4EB2F165667C5UL;

private ulong rd64(scope const(ubyte)[] p) pure nothrow @nogc
{
    pragma(inline, true);
    return rd64At(p, 0);
}

private ulong rd64At(scope const(ubyte)[] p, size_t at) pure nothrow @nogc
{
    pragma(inline, true);
    const ubyte[8] b = p[at .. at + 8];
    return littleEndianToNative!ulong(b);
}

private ulong rd32(scope const(ubyte)[] p) pure nothrow @nogc
{
    pragma(inline, true);
    const ubyte[4] b = p[0 .. 4];
    return littleEndianToNative!uint(b);
}

private ulong round(ulong acc, ulong input) pure nothrow @nogc
{
    pragma(inline, true);
    acc += input * prime2;
    acc = rol(acc, 31);
    return acc * prime1;
}

private ulong mergeRound(ulong acc, ulong val) pure nothrow @nogc
{
    acc ^= round(0, val);
    return acc * prime1 + prime4;
}

/// Streaming XXH64 accumulator. Chunk boundaries do not affect the result.
struct Xxh64
{
    private ulong[4] v;
    private ubyte[32] tail;
    private size_t tailLen;
    private ulong total;
    private ulong seed;

    /// Reset with `seed`.
    void reset(ulong seed = 0) pure nothrow @nogc
    {
        this.seed = seed;
        v[0] = seed + prime1 + prime2;
        v[1] = seed + prime2;
        v[2] = seed;
        v[3] = seed - prime1;
        tailLen = 0;
        total = 0;
    }

    /// Consume `data`.
    void put(scope const(ubyte)[] data) pure nothrow @nogc
    {
        if (total == 0 && tailLen == 0 && v[0] == 0 && v[1] == 0
            && v[2] == 0 && v[3] == 0)
            reset(seed); // default-initialised struct
        total += data.length;
        if (tailLen + data.length < 32)
        {
            tail[tailLen .. tailLen + data.length] = data[];
            tailLen += data.length;
            return;
        }
        if (tailLen > 0)
        {
            const fill = 32 - tailLen;
            tail[tailLen .. 32] = data[0 .. fill];
            consumeStripeAt(tail[], 0);
            data = data[fill .. $];
            tailLen = 0;
        }
        size_t pos = 0;
        if (data.length >= 32)
        {
            ulong v0 = v[0];
            ulong v1 = v[1];
            ulong v2 = v[2];
            ulong v3 = v[3];
            immutable size_t lim = data.length - 32;
            while (pos <= lim)
            {
                v0 = round(v0, rd64At(data, pos));
                v1 = round(v1, rd64At(data, pos + 8));
                v2 = round(v2, rd64At(data, pos + 16));
                v3 = round(v3, rd64At(data, pos + 24));
                pos += 32;
            }
            v[0] = v0;
            v[1] = v1;
            v[2] = v2;
            v[3] = v3;
        }
        immutable size_t rem = data.length - pos;
        if (rem > 0)
            tail[0 .. rem] = data[pos .. $];
        tailLen = rem;
    }

    private void consumeStripeAt(scope const(ubyte)[] s, size_t at) pure nothrow @nogc
    {
        pragma(inline, true);
        v[0] = round(v[0], rd64At(s, at));
        v[1] = round(v[1], rd64At(s, at + 8));
        v[2] = round(v[2], rd64At(s, at + 16));
        v[3] = round(v[3], rd64At(s, at + 24));
    }

    /// Final 64-bit hash (does not modify the accumulator).
    ulong finish() const pure nothrow @nogc
    {
        Xxh64 self = this;
        if (self.total == 0 && self.tailLen == 0 && self.v[0] == 0
            && self.v[1] == 0 && self.v[2] == 0 && self.v[3] == 0)
            self.reset(self.seed);
        ulong h;
        if (self.total >= 32)
        {
            h = rol(self.v[0], 1) + rol(self.v[1], 7)
                + rol(self.v[2], 12) + rol(self.v[3], 18);
            h = mergeRound(h, self.v[0]);
            h = mergeRound(h, self.v[1]);
            h = mergeRound(h, self.v[2]);
            h = mergeRound(h, self.v[3]);
        }
        else
            h = self.seed + prime5;
        h += self.total;

        const(ubyte)[] p = self.tail[0 .. self.tailLen];
        while (p.length >= 8)
        {
            h ^= round(0, rd64(p));
            h = rol(h, 27) * prime1 + prime4;
            p = p[8 .. $];
        }
        if (p.length >= 4)
        {
            h ^= rd32(p) * prime1;
            h = rol(h, 23) * prime2 + prime3;
            p = p[4 .. $];
        }
        foreach (b; p)
        {
            h ^= b * prime5;
            h = rol(h, 11) * prime1;
        }
        h ^= h >> 33;
        h *= prime2;
        h ^= h >> 29;
        h *= prime3;
        h ^= h >> 32;
        return h;
    }

    /// Low 32 bits of the hash, as stored in a ZSTD frame trailer.
    uint finishLow32() const pure nothrow @nogc
    {
        return cast(uint)(finish() & 0xFFFF_FFFFu);
    }
}

/// One-shot XXH64.
ulong xxh64(scope const(ubyte)[] data, ulong seed = 0) pure nothrow @nogc
{
    Xxh64 x;
    x.reset(seed);
    x.put(data);
    return x.finish();
}

/// One-shot low 32 bits of XXH64 (seed 0).
uint xxh64Low32(scope const(ubyte)[] data) pure nothrow @nogc
{
    return cast(uint)(xxh64(data) & 0xFFFF_FFFFu);
}

@safe unittest
{
    assert(xxh64(cast(const(ubyte)[]) "") == 0xEF46DB3751D8E999UL);
    assert(xxh64(cast(const(ubyte)[]) "a") == 0xD24EC4F1A98C6E5BUL);
    assert(xxh64(cast(const(ubyte)[]) "abc") == 0x44BC2CF5AD770999UL);
    assert(xxh64Low32(cast(const(ubyte)[]) "") == 0x51D8E999u);
}

@safe unittest
{
    // Streaming equals one-shot for every split point, across lengths
    // straddling the 4/8/32-byte boundaries.
    ubyte[100] data;
    foreach (i, ref b; data)
        b = cast(ubyte)(i * 37 + 11);
    foreach (len; [0, 1, 3, 4, 7, 8, 31, 32, 33, 63, 64, 65, 100])
    {
        const want = xxh64(data[0 .. len]);
        foreach (split; 0 .. len + 1)
        {
            Xxh64 x;
            x.reset();
            x.put(data[0 .. split]);
            x.put(data[split .. len]);
            assert(x.finish() == want);
        }
    }
}
