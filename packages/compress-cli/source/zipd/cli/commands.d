/**
 * `zipd` command dispatch.
 */
module zipd.cli.commands;

import std.format : format;

import zipd.compressor;
import zipd.compressor.unsafe : writeStdoutLine, writeStderrErrorLine,
    readWholeFile, isDirectory;
import zipd.compressor.scheduler : effectiveThreads;
import zipd.cli.args : Options, Command, helpText;
import zipd.cli.exitcode;

@safe:

int run(Options o) @safe
{
    final switch (o.command)
    {
        case Command.none:       return runHelp(o);
        case Command.compress:   return runCompress(o);
        case Command.decompress: return runDecompress(o);
        case Command.test:       return runTest(o);
        case Command.info:       return runInfo(o);
    }
}

int runHelp(Options) @safe
{
    safePrint(helpText);
    return exitOk;
}

/// Refuse to replace an existing output unless `--force` was given.
private bool outputAllowed(Options o) @safe
{
    if (o.useStdout || o.force || !outputOccupied(o.output))
        return true;
    safeError("output exists (use --force to overwrite)");
    return false;
}

private int fail(ErrorInfo e) @safe
{
    safeError(e.message);
    return exitCodeFor(e.kind);
}

int runCompress(Options o) @safe
{
    import core.time : MonoTime;

    if (!outputAllowed(o))
        return exitIo;
    // Standard output carries data, so nothing else may be printed there.
    const talk = !o.quiet && !o.useStdout;
    if (o.verbose && talk)
        safeFmt("zipd: compressing %s -> %s (mode=%s, level=%s, threads=%s, chunk=%s)",
            o.input, o.output,
            cast(int) o.settings.mode, o.settings.level,
            effectiveThreads(o.settings.threads),
            effectiveChunkSize(o.settings));

    const start = MonoTime.currTime;
    const isDirInput = isDirectory(o.input);
    auto r = isDirInput
        ? (o.useStdout ? compressDirectoryToStdout(o.input, o.settings)
                       : compressDirectory(o.input, o.output, o.settings))
        : (o.useStdout ? compressToStdout(o.input, o.settings)
                       : compressFile(o.input, o.output, o.settings));
    if (!r.ok)
        return fail(r.error);
    if (talk)
        safeFmt("zipd: %s bytes -> %s bytes (%s blocks)",
            r.value.inputBytes, r.value.outputBytes, r.value.blocks);
    if (o.verbose && talk)
        safeFmt("zipd: %s ms", (MonoTime.currTime - start).total!"msecs");
    return exitOk;
}

int runDecompress(Options o) @safe
{
    import core.time : MonoTime;

    const bool extractDir = !o.useStdout && (o.extract
        || isDirectory(o.output)
        || (o.output.length > 0 && (o.output[$ - 1] == '/' || o.output[$ - 1] == '\\')));

    if (!extractDir && !outputAllowed(o))
        return exitIo;
    const start = MonoTime.currTime;
    auto r = extractDir
        ? decompressToDirectory(o.input, o.output, o.settings.threads, o.settings.maxMemory)
        : (o.useStdout
            ? decompressToStdout(o.input, o.settings.threads, o.settings.maxMemory)
            : decompressFile(o.input, o.output, o.settings.threads, o.settings.maxMemory));
    if (!r.ok)
        return fail(r.error);
    if (!o.quiet && !o.useStdout)
    {
        safeFmt("zipd: decompressed %s bytes (%s members)",
            r.value.outputBytes, r.value.blocks);
        if (o.verbose)
            safeFmt("zipd: %s ms", (MonoTime.currTime - start).total!"msecs");
    }
    return exitOk;
}

int runTest(Options o) @safe
{
    auto r = testFile(o.input, o.settings.threads, o.settings.maxMemory);
    if (!r.ok)
        return fail(r.error);
    if (!o.quiet)
        safeFmt("zipd: %s OK (%s bytes)", o.input, r.value.outputBytes);
    return exitOk;
}

int runInfo(Options o) @safe
{
    import zipd.compressor.gzip : parseGzipHeader;
    import zipd.compressor.zstd_dec : zstdInspect;
    import zipd.compressor.zstd_frame : isZstdMagic;
    import zipd.compressor.zph_dec : zphInspect;
    import zipd.compressor.zph_format : isZphMagic;

    ubyte[] bytes;
    try
        bytes = readWholeFile(o.input);
    catch (Exception)
    {
        safeError("cannot read input");
        return exitIo;
    }
    if (isZphMagic(bytes))
    {
        auto zi = zphInspect(bytes);
        if (!zi.ok)
            return fail(zi.error);
        const z = zi.value;
        safeFmt("zph: frames=%s blocks=%s (raw=%s rle=%s) window=%s content=%s checksums=%s",
            z.frames, z.blocks, z.rawBlocks, z.rleBlocks,
            1UL << z.maxWindowLog, z.contentSize, z.checksums);
        return exitOk;
    }
    if (isZstdMagic(bytes))
    {
        auto zi = zstdInspect(bytes);
        if (!zi.ok)
            return fail(zi.error);
        const z = zi.value;
        safeFmt("zstd: frames=%s skippable=%s blocks=%s window=%s content=%s checksums=%s dictionary=%s",
            z.frames, z.skippableFrames, z.blocks, z.maxWindow,
            z.contentSizeKnown ? format("%s", z.contentSize) : "unknown",
            z.checksums, z.dictFrames);
        return exitOk;
    }
    auto h = parseGzipHeader(bytes);
    if (!h.ok)
        return fail(ErrorInfo(h.error.kind, h.error.message));
    auto d = decodeTo(bytes, (scope const(ubyte)[]) => true);
    if (!d.ok)
        return fail(d.error);
    safeFmt("gzip: members=%s content=%s header=%s bytes flags=0x%02x os=%s name=%s",
        d.value.blocks, d.value.outputBytes,
        h.value.headerSize, h.value.flags, h.value.os,
        printable(h.value.name));
    return exitOk;
}

/// File names come from untrusted input: keep control bytes (terminal
/// escapes, newlines) and non-ASCII bytes out of the output.
private string printable(scope const(ubyte)[] name) pure @safe
{
    string s;
    foreach (b; name)
        s ~= b >= 0x20 && b < 0x7F ? cast(char) b : '?';
    return s;
}

@safe unittest
{
    immutable ubyte[] name = ['a', 0x1B, '[', 0xFF, '.', 't'];
    assert(printable(name) == "a?[?.t");
}

// --------------- safe stdio wrappers (delegated to unsafe shim) ---------------

private void safePrint(scope const(char)[] s) @safe
{
    writeStdoutLine(s);
}

private void safeError(scope const(char)[] s) @safe
{
    writeStderrErrorLine(s);
}

private void safeFmt(Args...)(string fmt, Args args) @safe
{
    string s;
    try
        s = format(fmt, args);
    catch (Exception)
        return;
    writeStdoutLine(s);
}
