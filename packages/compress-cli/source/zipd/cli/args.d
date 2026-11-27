/**
 * Argument parser for `zipd`. Hand-written, `@safe`, no external deps.
 */
module zipd.cli.args;

import zipd.compressor.errors : Result, ErrorKind, success, failure;
import zipd.compressor.settings : CompressionSettings, CompressMode,
    CodecId, ContainerKind;

@safe:

enum Command : ubyte
{
    none,
    compress,
    decompress,
    test,
    info,
}

struct Options
{
    Command             command;
    string              input;
    string              output;
    bool                useStdout;
    bool                force;
    bool                quiet;
    bool                verbose;
    bool                debugMode;
    bool                storeName;
    bool                extract;
    bool                explicitMode;
    bool                explicitCodec;
    CompressionSettings settings;
}

/// Default compression level for the CLI when `--level` is not given.
private enum uint defaultCliLevel = 1;

Result!Options parseArgs(scope string[] argv) @safe
{
    Options o;
    bool explicitLevel;
    if (argv.length < 2)
        return failure!Options(ErrorKind.invalidArgs,
            "missing command (try `zipd compress <input> -o <output>`)");

    switch (argv[1])
    {
        case "compress":   case "c": o.command = Command.compress;   break;
        case "decompress": case "d": o.command = Command.decompress; break;
        case "test":       case "t": o.command = Command.test;       break;
        case "info":                  o.command = Command.info;       break;
        case "-h": case "--help": case "help":
            return success(o); // Command.none prints the help
        default:
            return failure!Options(ErrorKind.invalidArgs,
                "unknown command");
    }

    for (size_t i = 2; i < argv.length; i++)
    {
        const a = argv[i];
        switch (a)
        {
            case "-o":
                if (++i >= argv.length)
                    return failure!Options(ErrorKind.invalidArgs,
                        "-o requires an argument");
                o.output = argv[i];
                break;
            case "--stdout":
                o.useStdout = true;
                break;
            case "--force":
                o.force = true;
                break;
            case "--quiet":
                o.quiet = true;
                break;
            case "--verbose":
                o.verbose = true;
                break;
            case "--debug":
                o.debugMode = true;
                break;
            case "--name":
                o.storeName = true;
                break;
            case "-x":
            case "--extract":
                o.extract = true;
                break;
            case "--store":
                o.settings.mode = CompressMode.store;
                o.explicitMode = true;
                break;
            case "--codec":
                if (++i >= argv.length)
                    return failure!Options(ErrorKind.invalidArgs,
                        "--codec requires an argument");
                switch (argv[i])
                {
                    case "zstd":
                        o.settings.codec = CodecId.zstd;
                        o.settings.container = ContainerKind.zstd;
                        break;
                    case "zph":
                        o.settings.codec = CodecId.zph;
                        o.settings.container = ContainerKind.zph;
                        break;
                    case "deflate": case "gzip":
                        o.settings.codec = CodecId.deflate;
                        o.settings.container = ContainerKind.gzip;
                        break;
                    default:
                        return failure!Options(ErrorKind.invalidArgs,
                            "unknown codec (expected deflate, gzip, zstd or zph)");
                }
                o.explicitCodec = true;
                break;
            case "--level":
                if (++i >= argv.length)
                    return failure!Options(ErrorKind.invalidArgs,
                        "--level requires an argument");
                {
                    auto p = parseUint(argv[i]);
                    if (!p.ok)
                        return failure!Options(p.error.kind, p.error.message);
                    o.settings.level = p.value;
                    explicitLevel = true;
                }
                break;
            case "--threads":
                if (++i >= argv.length)
                    return failure!Options(ErrorKind.invalidArgs,
                        "--threads requires an argument");
                {
                    auto p = parseUint(argv[i]);
                    if (!p.ok)
                        return failure!Options(p.error.kind, p.error.message);
                    o.settings.threads = p.value;
                }
                break;
            case "--chunk-size":
                if (++i >= argv.length)
                    return failure!Options(ErrorKind.invalidArgs,
                        "--chunk-size requires an argument");
                {
                    auto p = parseSize(argv[i]);
                    if (!p.ok)
                        return failure!Options(p.error.kind, p.error.message);
                    o.settings.chunkSize = p.value;
                }
                break;
            case "--max-memory":
                if (++i >= argv.length)
                    return failure!Options(ErrorKind.invalidArgs,
                        "--max-memory requires an argument");
                {
                    auto p = parseSize(argv[i]);
                    if (!p.ok)
                        return failure!Options(p.error.kind, p.error.message);
                    o.settings.maxMemory = p.value;
                }
                break;
            default:
                if (a.length > 0 && a[0] == '-')
                    return failure!Options(ErrorKind.invalidArgs,
                        "unknown option");
                if (o.input.length == 0)
                    o.input = a;
                else
                    return failure!Options(ErrorKind.invalidArgs,
                        "unexpected positional argument");
        }
    }

    if (o.useStdout && o.output.length > 0)
        return failure!Options(ErrorKind.invalidArgs,
            "--stdout and -o are mutually exclusive");

    if (o.input.length == 0)
        return failure!Options(ErrorKind.invalidArgs, "missing <input>");
    if (o.command == Command.compress || o.command == Command.decompress)
    {
        if (o.command == Command.decompress && o.extract && !o.useStdout && o.output.length == 0)
            o.output = ".";
        if (!o.useStdout && o.output.length == 0)
            return failure!Options(ErrorKind.invalidArgs,
                "missing -o <output> (or pass --stdout)");
    }

    // A `.zst` or `.zph` output name selects its codec unless --codec
    // was given.
    if (o.command == Command.compress && !o.explicitCodec
        && o.output.length > 4)
    {
        const ext = o.output[$ - 4 .. $];
        if (ext == ".zst")
        {
            o.settings.codec = CodecId.zstd;
            o.settings.container = ContainerKind.zstd;
        }
        else if (ext == ".zph")
        {
            o.settings.codec = CodecId.zph;
            o.settings.container = ContainerKind.zph;
        }
    }

    if (!explicitLevel)
        o.settings.level = defaultCliLevel;

    o.settings.storeName = o.storeName;
    return success(o);
}

private Result!uint parseUint(scope string s) pure nothrow @nogc @safe
{
    if (s.length == 0)
        return failure!uint(ErrorKind.invalidArgs, "empty integer");
    uint v = 0;
    foreach (c; s)
    {
        if (c < '0' || c > '9')
            return failure!uint(ErrorKind.invalidArgs, "not an integer");
        const d = cast(uint)(c - '0');
        if (v > (uint.max - d) / 10)
            return failure!uint(ErrorKind.invalidArgs, "integer overflow");
        v = v * 10 + d;
    }
    return success(v);
}

/// Parse a byte count with an optional binary suffix: `K`, `KB`, `KiB`
/// and likewise for M and G, in any case.
private Result!size_t parseSize(scope string s) pure nothrow @nogc @safe
{
    if (s.length == 0)
        return failure!size_t(ErrorKind.invalidArgs, "empty size");
    size_t n = 0;
    while (n < s.length && s[n] >= '0' && s[n] <= '9')
        n++;
    if (n == 0)
        return failure!size_t(ErrorKind.invalidArgs, "missing size value");
    size_t v = 0;
    foreach (c; s[0 .. n])
    {
        const d = cast(size_t)(c - '0');
        if (v > (size_t.max - d) / 10)
            return failure!size_t(ErrorKind.invalidArgs, "size overflow");
        v = v * 10 + d;
    }

    const suffix = s[n .. $];
    size_t mult = 1;
    if (suffix.length > 0)
    {
        switch (suffix[0] | 0x20)
        {
            case 'k': mult = 1024; break;
            case 'm': mult = 1024 * 1024; break;
            case 'g': mult = 1024 * 1024 * 1024; break;
            default:
                return failure!size_t(ErrorKind.invalidArgs, "not a size");
        }
        const tail = suffix[1 .. $];
        const ok = tail.length == 0
            || (tail.length == 1 && (tail[0] | 0x20) == 'b')
            || (tail.length == 2 && (tail[0] | 0x20) == 'i'
                && (tail[1] | 0x20) == 'b');
        if (!ok)
            return failure!size_t(ErrorKind.invalidArgs, "not a size");
    }
    if (v != 0 && mult > size_t.max / v)
        return failure!size_t(ErrorKind.invalidArgs, "size overflow");
    return success(v * mult);
}

@safe unittest
{
    assert(parseSize("123").value == 123);
    assert(parseSize("4k").value == 4096 && parseSize("4KB").value == 4096);
    assert(parseSize("2MiB").value == 2 << 20 && parseSize("1gib").value == 1 << 30);
    foreach (bad; ["", "k", "4x", "4ki", "4kbb", "18446744073709551616",
                   "18446744073709551615k"])
        assert(!parseSize(bad).ok);
}

enum string helpText =
"zipd - safe high-level D compressor (gzip, zstd and zph)

Usage:
  zipd compress   <input> -o <output> [options]
  zipd decompress <input> -o <output> [options]
  zipd test       <input>
  zipd info       <input>

Options:
  --level N         Compression level 1..9 (default 1;
                    ignored with --store)
  --threads N       Worker count for compress/decompress/test 0..128,
                    0 = auto (default)
  --chunk-size SIZE Independent block/frame size, e.g. 256k, 1m, 64m
                    (0 = auto per codec: 1m gzip/zstd, 64m-128m zph)
  --max-memory SIZE MT decompression memory budget, e.g. 512m, 2g (default 2g)
  --codec NAME      deflate (gzip, default), zstd, or zph (experimental
                    hybrid format, see ZPH_FORMAT.md); a .zst or .zph
                    output implies its codec
  --store           Store without compressing
  --stdout          Write to stdout (mutually exclusive with -o)
  --force           Overwrite output
  --name            Store original filename in gzip FNAME field
  -x, --extract     Extract tar archive into -o <dir> (default '.')
  --quiet           Only print errors
  --verbose         Print settings and timing
  --debug           Print Garbage Collector usage statistics at the end
";

@safe unittest
{
    auto r = parseArgs(["zipd", "compress", "in.txt", "-o", "out.gz"]);
    assert(r.ok);
    assert(r.value.command == Command.compress);
    assert(r.value.input == "in.txt");
    assert(r.value.output == "out.gz");
}

@safe unittest
{
    auto r = parseArgs(["zipd", "compress", "--stdout", "-o", "x", "in"]);
    assert(!r.ok);
    assert(r.error.kind == ErrorKind.invalidArgs);
}

@safe unittest
{
    auto r = parseArgs(["zipd", "compress", "in", "-o", "out", "--chunk-size", "4m"]);
    assert(r.ok);
    assert(r.value.settings.chunkSize == 4 * 1024 * 1024);
}

@safe unittest
{
    auto r = parseArgs(["zipd", "compress", "in", "-o", "out.zst"]);
    assert(r.ok && r.value.settings.codec == CodecId.zstd);
    r = parseArgs(["zipd", "compress", "in", "-o", "out.zst", "--codec", "gzip"]);
    assert(r.ok && r.value.settings.codec == CodecId.deflate);
    r = parseArgs(["zipd", "compress", "in", "-o", "out", "--codec", "zstd"]);
    assert(r.ok && r.value.settings.container == ContainerKind.zstd);
    assert(!parseArgs(["zipd", "compress", "in", "-o", "o", "--codec", "x"]).ok);
    r = parseArgs(["zipd", "compress", "in", "-o", "out.zph"]);
    assert(r.ok && r.value.settings.container == ContainerKind.zph);
    assert(r.value.settings.level == 1);
    r = parseArgs(["zipd", "compress", "in", "-o", "out", "--codec", "zph"]);
    assert(r.ok && r.value.settings.codec == CodecId.zph);
}

@safe unittest
{
    // Default level is 1; --level wins.
    auto level(string[] extra...) @safe
    {
        return parseArgs(["zipd", "compress", "in"] ~ extra).value.settings.level;
    }
    assert(level("-o", "out.gz") == 1);
    assert(level("-o", "out.zst") == 1);
    assert(level("-o", "out.zph") == 1);
    assert(level("--stdout", "--codec", "zstd") == 1);
    assert(level("--stdout", "--codec", "zph") == 1);
    assert(level("-o", "out.zst", "--codec", "gzip") == 1);
    assert(level("-o", "out.zst", "--level", "6") == 6);
    assert(level("-o", "out.zph", "--level", "6") == 6);
    assert(level("--level", "9", "-o", "out.zst") == 9);
}

@safe unittest
{
    auto h = parseArgs(["zipd", "--help"]);
    assert(h.ok && h.value.command == Command.none);
    assert(!parseArgs(["zipd", "test"]).ok);
}

@safe unittest
{
    auto r = parseArgs(["zipd", "decompress", "in.gz", "-o", "out"]);
    assert(r.ok);
    assert(r.value.command == Command.decompress);

    r = parseArgs(["zipd", "decompress", "in.zph", "-o", "out",
        "--threads", "4", "--max-memory", "512m"]);
    assert(r.ok);
    assert(r.value.settings.threads == 4);
    assert(r.value.settings.maxMemory == 512 * 1024 * 1024);

    r = parseArgs(["zipd", "test", "in.zph", "--threads", "4",
        "--max-memory", "256m"]);
    assert(r.ok);
    assert(r.value.command == Command.test);
    assert(r.value.settings.threads == 4);
    assert(r.value.settings.maxMemory == 256 * 1024 * 1024);

    r = parseArgs(["zipd", "decompress", "in.tar.zph", "-x"]);
    assert(r.ok && r.value.extract && r.value.output == ".");
}
