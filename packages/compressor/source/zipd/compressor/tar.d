/**
 * Pure-D `@safe` streaming USTAR / GNU-longname / PAX `tar` packer and
 * extractor.
 *
 * Designed to feed `zipd`'s streaming compressor directly without creating
 * temporary `.tar` files on disk, and to extract `.tar.*` streams safely
 * (rejecting path traversal, NUL bytes, and symlink escapes).
 */
module zipd.compressor.tar;

import std.algorithm.sorting : sort;
import std.path : baseName, buildPath, dirName;
import std.stdio : File;

import zipd.compressor.errors : Result, ErrorKind, ErrorInfo,
    success, failure, noError;
import zipd.compressor.unsafe : DirEntryInfo, isDirectory, isSymlinkPath,
    makeDirRecurse, listDirEntries, rootDirMeta, readSymlinkTarget,
    createSymlink, setFileModeNoThrow, readInto, writeAll;

@safe:

enum size_t tarBlockSize = 512;

enum TarType : ubyte
{
    regular    = '0',
    regularAlt = '\0',
    hardlink   = '1',
    symlink    = '2',
    charDev    = '3',
    blockDev   = '4',
    directory  = '5',
    fifo       = '6',
    gnuLongName = 'L',
    gnuLongLink = 'K',
    paxExtended = 'x',
    paxGlobal   = 'g',
}

private struct TarEntrySpec
{
    string fullPath;
    string archivePath;
    string linkTarget;
    TarType type;
    ulong size;
    uint mode;
    long mtime;
}

/// Streaming tar archive generator over a directory tree.
struct TarPacker
{
    private TarEntrySpec[] entries;
    private size_t nextEntry;
    private ubyte[] pending;
    private size_t pendingPos;
    private File currentFile;
    private bool fileOpen;
    private ulong remainingFileBytes;
    private size_t remainingPadBytes;
    private size_t eofBytesRemaining;
    private bool finished;

    /// Initialize a streaming packer rooted at `rootDir`.
    static ErrorInfo open(string rootDir, out TarPacker p) @safe
    {
        if (!isDirectory(rootDir))
            return ErrorInfo(ErrorKind.io, "input is not a directory");

        string cleanRoot = stripTrailingSlashes(rootDir);
        string rootBase = baseName(cleanRoot);
        if (rootBase == "." || rootBase == "/" || rootBase == "\\" || rootBase.length == 0)
            rootBase = "";

        if (rootBase.length > 0)
        {
            uint rMode;
            long rMtime;
            rootDirMeta(cleanRoot, rMode, rMtime);
            p.entries ~= TarEntrySpec(
                cleanRoot,
                rootBase ~ "/",
                "",
                TarType.directory,
                0,
                rMode,
                rMtime,
            );
        }

        DirEntryInfo[] raw;
        try
            raw = listDirEntries(cleanRoot);
        catch (Exception e)
            return ErrorInfo(ErrorKind.io, "cannot list directory: " ~ e.msg);

        TarEntrySpec[] children;
        children.reserve(raw.length);
        foreach (e; raw)
        {
            string rel = relativeSubpath(cleanRoot, e.path);
            if (rel.length == 0)
                continue;
            string archPath = rootBase.length > 0 ? rootBase ~ "/" ~ rel : rel;

            if (e.isSymlink)
            {
                string target;
                try
                    target = readSymlinkTarget(e.path);
                catch (Exception)
                    return ErrorInfo(ErrorKind.io, "cannot read symlink: " ~ e.path);
                children ~= TarEntrySpec(
                    e.path,
                    archPath,
                    target,
                    TarType.symlink,
                    0,
                    e.mode,
                    e.mtime,
                );
            }
            else if (e.isDir)
            {
                if (archPath[$ - 1] != '/')
                    archPath ~= '/';
                children ~= TarEntrySpec(
                    e.path,
                    archPath,
                    "",
                    TarType.directory,
                    0,
                    e.mode,
                    e.mtime,
                );
            }
            else if (e.isFile)
            {
                children ~= TarEntrySpec(
                    e.path,
                    archPath,
                    "",
                    TarType.regular,
                    e.size,
                    e.mode,
                    e.mtime,
                );
            }
        }

        sort!((a, b) => a.archivePath < b.archivePath)(children);
        p.entries ~= children;
        return noError;
    }

    /// Fill `dst` with up to `dst.length` bytes of the tar stream.
    /// Returns the number of bytes written (0 at EOF).
    Result!size_t readIntoBuf(ubyte[] dst) @safe
    {
        if (finished || dst.length == 0)
            return success(cast(size_t) 0);
        auto res = readUpTo(dst.length);
        if (!res.ok)
            return failure!size_t(res.error.kind, res.error.message);
        size_t n = res.value.length;
        if (n > 0)
            dst[0 .. n] = res.value[];
        return success(n);
    }

    /// Read up to `limit` bytes of the tar stream. Returns an empty slice at EOF.
    Result!(ubyte[]) readUpTo(size_t limit) @safe
    {
        if (finished || limit == 0)
            return success(new ubyte[0]);

        size_t cap = limit < 1024 * 1024 ? limit : 1024 * 1024;
        auto buf = new ubyte[cap];
        size_t pos = 0;

        while (pos < limit && !finished)
        {
            if (pos == buf.length)
            {
                size_t nextCap = buf.length > limit / 2 ? limit : buf.length * 2;
                buf.length = nextCap;
            }

            // 1. Drain pending header / padding / EOF bytes.
            if (pendingPos < pending.length)
            {
                const avail = pending.length - pendingPos;
                const space = limit - pos;
                const take = avail < space ? avail : space;
                if (pos + take > buf.length)
                    buf.length = pos + take;
                buf[pos .. pos + take] = pending[pendingPos .. pendingPos + take];
                pendingPos += take;
                pos += take;
                if (pendingPos == pending.length)
                {
                    pending = null;
                    pendingPos = 0;
                }
                continue;
            }

            // 2. Drain open regular file payload.
            if (fileOpen)
            {
                if (remainingFileBytes > 0)
                {
                    const space = limit - pos;
                    const want = remainingFileBytes < space
                        ? cast(size_t) remainingFileBytes : space;
                    if (pos + want > buf.length)
                        buf.length = pos + want;
                    ubyte[] got;
                    try
                        got = readInto(currentFile, buf[pos .. pos + want]);
                    catch (Exception)
                    {
                        closeCurrentFile();
                        return failure!(ubyte[])(ErrorKind.io, "failed reading file in directory");
                    }
                    if (got.length == 0)
                    {
                        // File shrank while reading: pad the remaining declared bytes with 0
                        // so the tar stream stays structurally valid, or fail? Fail cleanly.
                        closeCurrentFile();
                        return failure!(ubyte[])(ErrorKind.io, "file truncated while archiving");
                    }
                    pos += got.length;
                    remainingFileBytes -= got.length;
                    continue;
                }
                closeCurrentFile();
                if (remainingPadBytes > 0)
                {
                    pending = new ubyte[remainingPadBytes];
                    pendingPos = 0;
                    remainingPadBytes = 0;
                    continue;
                }
            }

            // 3. Emit EOF trailer blocks.
            if (eofBytesRemaining > 0)
            {
                const space = limit - pos;
                const take = eofBytesRemaining < space ? eofBytesRemaining : space;
                if (pos + take > buf.length)
                    buf.length = pos + take;
                buf[pos .. pos + take] = 0;
                pos += take;
                eofBytesRemaining -= take;
                if (eofBytesRemaining == 0)
                    finished = true;
                continue;
            }

            // 4. Advance to next entry or start EOF trailer.
            if (nextEntry >= entries.length)
            {
                eofBytesRemaining = tarBlockSize * 2;
                continue;
            }

            const entry = entries[nextEntry++];
            auto hdr = buildEntryHeaders(entry);
            pending = hdr;
            pendingPos = 0;

            if (entry.type == TarType.regular && entry.size > 0)
            {
                try
                    currentFile = File(entry.fullPath, "rb");
                catch (Exception)
                    return failure!(ubyte[])(ErrorKind.io, "cannot open file: " ~ entry.fullPath);
                fileOpen = true;
                remainingFileBytes = entry.size;
                const rem = cast(size_t)(entry.size % tarBlockSize);
                remainingPadBytes = rem == 0 ? 0 : (tarBlockSize - rem);
            }
        }

        return success(buf[0 .. pos]);
    }

    private void closeCurrentFile() @safe
    {
        if (!fileOpen)
            return;
        try
            currentFile.close();
        catch (Exception)
        {
        }
        fileOpen = false;
    }
}

/// Streaming tar extractor that writes entries safely under `destDir`.
struct TarExtractor
{
    private string destDir;
    private ubyte[tarBlockSize] blockBuf;
    private size_t blockLen;
    private bool inFile;
    private File outFile;
    private string currentFilePath;
    private uint currentFileMode;
    private ulong remainingFileBytes;
    private size_t remainingPadBytes;
    private bool readingLongName;
    private bool readingLongLink;
    private bool readingPax;
    private ubyte[] metaBuf;
    private ulong metaRemaining;
    private size_t metaPad;
    private string pendingLongName;
    private string pendingLongLink;
    private string pendingPaxPath;
    private string pendingPaxLink;
    private bool hasPaxSize;
    private ulong pendingPaxSize;
    private size_t consecutiveZeroBlocks;
    private bool archiveDone;
    private bool[string] extractedSymlinks;
    private ErrorInfo lastError;
    size_t entriesExtracted;

    static ErrorInfo open(string destDir, out TarExtractor ex) @safe
    {
        try
            makeDirRecurse(destDir);
        catch (Exception)
            return ErrorInfo(ErrorKind.io, "cannot create destination directory");

        ex.destDir = stripTrailingSlashes(destDir);
        if (ex.destDir.length == 0)
            ex.destDir = "/";
        return noError;
    }

    ErrorInfo error() const pure nothrow @safe
    {
        return lastError;
    }

    /// Sink callback compatible with `decodeTo`.
    bool push(scope const(ubyte)[] data) @safe
    {
        size_t i = 0;
        while (i < data.length)
        {
            if (archiveDone)
                return true;

            // Stream regular file payload directly to disk.
            if (inFile && remainingFileBytes > 0)
            {
                const avail = data.length - i;
                const take = remainingFileBytes < avail
                    ? cast(size_t) remainingFileBytes : avail;
                try
                    writeAll(outFile, data[i .. i + take]);
                catch (Exception)
                {
                    closeOutFile();
                    lastError = ErrorInfo(ErrorKind.io, "failed writing extracted file");
                    return false;
                }
                i += take;
                remainingFileBytes -= take;
                if (remainingFileBytes == 0)
                {
                    closeOutFile();
                    setFileModeNoThrow(currentFilePath, currentFileMode);
                    inFile = false;
                }
                continue;
            }

            // Skip alignment padding after file payload or metadata block.
            if (remainingPadBytes > 0)
            {
                const avail = data.length - i;
                const skip = remainingPadBytes < avail ? remainingPadBytes : avail;
                i += skip;
                remainingPadBytes -= skip;
                continue;
            }

            // Collect metadata payload (GNU longname/longlink or PAX).
            if ((readingLongName || readingLongLink || readingPax) && metaRemaining > 0)
            {
                const avail = data.length - i;
                const take = metaRemaining < avail ? cast(size_t) metaRemaining : avail;
                metaBuf ~= data[i .. i + take];
                i += take;
                metaRemaining -= take;
                if (metaRemaining == 0)
                {
                    finishMetaBlock();
                    remainingPadBytes = metaPad;
                    metaPad = 0;
                }
                continue;
            }

            // Assemble 512-byte tar header block.
            const need = tarBlockSize - blockLen;
            const avail = data.length - i;
            const take = need < avail ? need : avail;
            blockBuf[blockLen .. blockLen + take] = data[i .. i + take];
            blockLen += take;
            i += take;

            if (blockLen == tarBlockSize)
            {
                blockLen = 0;
                if (!processHeaderBlock(blockBuf))
                    return false;
            }
        }
        return true;
    }

    /// Finalize extraction and verify no entry was truncated.
    ErrorInfo finish() @safe
    {
        if (!lastError.ok)
            return lastError;
        if (inFile)
        {
            closeOutFile();
            return ErrorInfo(ErrorKind.corruptInput, "truncated file in tar archive");
        }
        if (blockLen != 0 || remainingFileBytes != 0 || metaRemaining != 0)
            return ErrorInfo(ErrorKind.corruptInput, "truncated tar archive");
        return noError;
    }

    private void closeOutFile() @safe
    {
        try
            outFile.close();
        catch (Exception)
        {
        }
    }

    private void finishMetaBlock() @safe
    {
        // Trim trailing NULs from GNU longname/longlink.
        size_t end = metaBuf.length;
        while (end > 0 && metaBuf[end - 1] == 0)
            end--;
        string text = cast(string) metaBuf[0 .. end].idup;

        if (readingLongName)
            pendingLongName = text;
        else if (readingLongLink)
            pendingLongLink = text;
        else if (readingPax)
            parsePaxRecords(text);

        readingLongName = false;
        readingLongLink = false;
        readingPax = false;
        metaBuf = null;
    }

    private void parsePaxRecords(string text) @safe
    {
        size_t pos = 0;
        while (pos < text.length)
        {
            size_t sp = pos;
            while (sp < text.length && text[sp] != ' ')
                sp++;
            if (sp >= text.length)
                break;
            size_t recLen = 0;
            foreach (c; text[pos .. sp])
            {
                if (c < '0' || c > '9')
                {
                    recLen = 0;
                    break;
                }
                recLen = recLen * 10 + cast(size_t)(c - '0');
            }
            if (recLen == 0 || pos + recLen > text.length)
                break;
            string kv = text[sp + 1 .. pos + recLen];
            if (kv.length > 0 && kv[$ - 1] == '\n')
                kv = kv[0 .. $ - 1];
            size_t eq = 0;
            while (eq < kv.length && kv[eq] != '=')
                eq++;
            if (eq < kv.length)
            {
                const k = kv[0 .. eq];
                const v = kv[eq + 1 .. $];
                if (k == "path")
                    pendingPaxPath = v;
                else if (k == "linkpath")
                    pendingPaxLink = v;
                else if (k == "size")
                {
                    ulong sz = 0;
                    bool valid = v.length > 0;
                    foreach (c; v)
                    {
                        if (c < '0' || c > '9')
                        {
                            valid = false;
                            break;
                        }
                        sz = sz * 10 + cast(ulong)(c - '0');
                    }
                    if (valid)
                    {
                        pendingPaxSize = sz;
                        hasPaxSize = true;
                    }
                }
            }
            pos += recLen;
        }
    }

    private bool processHeaderBlock(ref const ubyte[tarBlockSize] blk) @safe
    {
        if (isAllZero(blk))
        {
            consecutiveZeroBlocks++;
            if (consecutiveZeroBlocks >= 2)
                archiveDone = true;
            return true;
        }
        consecutiveZeroBlocks = 0;

        if (!verifyChecksum(blk))
        {
            lastError = ErrorInfo(ErrorKind.corruptInput, "invalid tar header checksum");
            return false;
        }

        const TarType type = cast(TarType) blk[156];
        auto szRes = parseTarNumber(blk[124 .. 136]);
        if (!szRes.ok)
        {
            lastError = ErrorInfo(ErrorKind.corruptInput, "invalid tar entry size");
            return false;
        }
        ulong size = szRes.value;
        if (hasPaxSize)
        {
            size = pendingPaxSize;
            hasPaxSize = false;
            pendingPaxSize = 0;
        }

        auto modeRes = parseTarNumber(blk[100 .. 108]);
        const uint mode = modeRes.ok ? cast(uint)(modeRes.value & 0x0FFF) : 0x1A4;

        // Meta-headers: GNU 'L'/'K' and PAX 'x'/'g'.
        if (type == TarType.gnuLongName || type == TarType.gnuLongLink
            || type == TarType.paxExtended || type == TarType.paxGlobal)
        {
            if (size > 16 * 1024 * 1024)
            {
                lastError = ErrorInfo(ErrorKind.corruptInput, "tar metadata header too large");
                return false;
            }
            if (size == 0)
                return true;
            readingLongName = (type == TarType.gnuLongName);
            readingLongLink = (type == TarType.gnuLongLink);
            readingPax = (type == TarType.paxExtended);
            metaBuf = null;
            metaRemaining = size;
            const rem = cast(size_t)(size % tarBlockSize);
            metaPad = rem == 0 ? 0 : (tarBlockSize - rem);
            return true;
        }

        string rawName = readCString(blk[0 .. 100]);
        string prefix = readCString(blk[345 .. 500]);
        if (prefix.length > 0)
            rawName = prefix ~ "/" ~ rawName;
        if (pendingLongName.length > 0)
        {
            rawName = pendingLongName;
            pendingLongName = "";
        }
        if (pendingPaxPath.length > 0)
        {
            rawName = pendingPaxPath;
            pendingPaxPath = "";
        }

        string linkTarget = readCString(blk[157 .. 257]);
        if (pendingLongLink.length > 0)
        {
            linkTarget = pendingLongLink;
            pendingLongLink = "";
        }
        if (pendingPaxLink.length > 0)
        {
            linkTarget = pendingPaxLink;
            pendingPaxLink = "";
        }

        auto cleanRes = sanitizeArchivePath(rawName);
        if (!cleanRes.ok)
        {
            lastError = cleanRes.error;
            return false;
        }
        const string relPath = cleanRes.value;
        if (relPath.length == 0)
        {
            // e.g. "." entry: skip payload if any.
            const rem = cast(size_t)(size % tarBlockSize);
            remainingPadBytes = rem == 0 ? 0 : (tarBlockSize - rem);
            return true;
        }

        if (!ancestorsSafe(relPath))
        {
            lastError = ErrorInfo(ErrorKind.corruptInput,
                "tar entry traverses through a symlink");
            return false;
        }

        const string targetPath = buildPath(destDir, relPath);

        if (type == TarType.directory)
        {
            try
                makeDirRecurse(targetPath);
            catch (Exception)
            {
                lastError = ErrorInfo(ErrorKind.io, "cannot create directory: " ~ targetPath);
                return false;
            }
            setFileModeNoThrow(targetPath, mode);
            entriesExtracted++;
            return true;
        }

        if (type == TarType.symlink)
        {
            const parent = dirName(targetPath);
            try
            {
                if (parent.length > 0)
                    makeDirRecurse(parent);
                createSymlink(linkTarget, targetPath);
            }
            catch (Exception)
            {
                lastError = ErrorInfo(ErrorKind.io, "cannot create symlink: " ~ targetPath);
                return false;
            }
            extractedSymlinks[relPath] = true;
            entriesExtracted++;
            return true;
        }

        if (type == TarType.regular || type == TarType.regularAlt)
        {
            const parent = dirName(targetPath);
            try
            {
                if (parent.length > 0)
                    makeDirRecurse(parent);
                outFile = File(targetPath, "wb");
            }
            catch (Exception)
            {
                lastError = ErrorInfo(ErrorKind.io, "cannot create file: " ~ targetPath);
                return false;
            }
            currentFilePath = targetPath;
            currentFileMode = mode;
            entriesExtracted++;

            if (size == 0)
            {
                closeOutFile();
                setFileModeNoThrow(targetPath, mode);
                return true;
            }
            inFile = true;
            remainingFileBytes = size;
            const rem = cast(size_t)(size % tarBlockSize);
            remainingPadBytes = rem == 0 ? 0 : (tarBlockSize - rem);
            return true;
        }

        // Skip unsupported special entries (FIFO, devices, etc.) safely.
        const rem = cast(size_t)(size % tarBlockSize);
        remainingPadBytes = rem == 0 ? 0 : (tarBlockSize - rem);
        return true;
    }

    private bool ancestorsSafe(string relPath) @safe
    {
        size_t pos = 0;
        while (pos < relPath.length)
        {
            if (relPath[pos] == '/')
            {
                const prefix = relPath[0 .. pos];
                if (prefix in extractedSymlinks)
                    return false;
                if (isSymlinkPath(buildPath(destDir, prefix)))
                    return false;
            }
            pos++;
        }
        return true;
    }
}

// ------------------------------------------------------------------ //
// USTAR / GNU / PAX helpers

private ubyte[] buildEntryHeaders(const ref TarEntrySpec e) @safe
{
    ubyte[] outBytes;

    // Emit GNU longlink ('K') if linkTarget exceeds 100 bytes.
    string linkField = e.linkTarget;
    if (e.linkTarget.length > 100)
    {
        outBytes ~= buildGnuLongHeader("././@LongLink", e.linkTarget, TarType.gnuLongLink);
        linkField = e.linkTarget[0 .. 100];
    }

    // Try USTAR prefix/name split; fall back to GNU longname ('L').
    string prefixField;
    string nameField;
    if (!splitUstarPath(e.archivePath, prefixField, nameField))
    {
        outBytes ~= buildGnuLongHeader("././@LongLink", e.archivePath, TarType.gnuLongName);
        nameField = e.archivePath.length > 100 ? e.archivePath[0 .. 100] : e.archivePath;
        prefixField = "";
    }

    ubyte[tarBlockSize] hdr;
    hdr[] = 0;
    copyField(hdr[0 .. 100], nameField);
    writeOctal(hdr[100 .. 108], e.mode & 0x0FFF);
    writeOctal(hdr[108 .. 116], 0); // uid
    writeOctal(hdr[116 .. 124], 0); // gid
    writeTarSize(hdr[124 .. 136], e.size);
    writeOctal(hdr[136 .. 148], e.mtime >= 0 ? cast(ulong) e.mtime : 0);
    hdr[148 .. 156] = ' ';
    hdr[156] = cast(ubyte) e.type;
    copyField(hdr[157 .. 257], linkField);
    hdr[257 .. 263] = cast(const(ubyte)[]) "ustar\0";
    hdr[263 .. 265] = cast(const(ubyte)[]) "00";
    writeOctal(hdr[329 .. 337], 0); // devmajor
    writeOctal(hdr[337 .. 345], 0); // devminor
    copyField(hdr[345 .. 500], prefixField);
    finalizeChecksum(hdr);

    outBytes ~= hdr[];
    return outBytes;
}

private ubyte[] buildGnuLongHeader(string marker, string text, TarType kind) @safe
{
    const ulong payloadLen = text.length + 1; // include NUL terminator
    ubyte[tarBlockSize] hdr;
    hdr[] = 0;
    copyField(hdr[0 .. 100], marker);
    writeOctal(hdr[100 .. 108], 0x1A4);
    writeOctal(hdr[108 .. 116], 0);
    writeOctal(hdr[116 .. 124], 0);
    writeTarSize(hdr[124 .. 136], payloadLen);
    writeOctal(hdr[136 .. 148], 0);
    hdr[148 .. 156] = ' ';
    hdr[156] = cast(ubyte) kind;
    hdr[257 .. 263] = cast(const(ubyte)[]) "ustar\0";
    hdr[263 .. 265] = cast(const(ubyte)[]) "00";
    finalizeChecksum(hdr);

    const rem = cast(size_t)(payloadLen % tarBlockSize);
    const pad = rem == 0 ? 0 : (tarBlockSize - rem);
    auto res = new ubyte[tarBlockSize + cast(size_t) payloadLen + pad];
    res[0 .. tarBlockSize] = hdr[];
    res[tarBlockSize .. tarBlockSize + text.length] = cast(const(ubyte)[]) text;
    res[tarBlockSize + text.length .. $] = 0;
    return res;
}

private bool splitUstarPath(string path, out string prefix, out string name) pure nothrow @safe
{
    if (path.length <= 100)
    {
        prefix = "";
        name = path;
        return true;
    }
    if (path.length > 256)
        return false;
    // Search for a '/' where prefix <= 155 and suffix <= 100 (and non-empty).
    size_t start = path.length > 101 ? path.length - 101 : 0;
    size_t end = path.length > 155 ? 155 : path.length - 1;
    for (size_t i = end; i > start; i--)
    {
        if (path[i] == '/')
        {
            const p = path[0 .. i];
            const n = path[i + 1 .. $];
            if (p.length <= 155 && n.length > 0 && n.length <= 100)
            {
                prefix = p;
                name = n;
                return true;
            }
        }
    }
    return false;
}

private void copyField(ubyte[] dst, string s) pure nothrow @safe
{
    const n = s.length < dst.length ? s.length : dst.length;
    dst[0 .. n] = cast(const(ubyte)[]) s[0 .. n];
}

private void writeOctal(ubyte[] dst, ulong val) pure nothrow @safe
{
    if (dst.length == 0)
        return;
    dst[$ - 1] = 0;
    size_t i = dst.length - 1;
    while (i > 0)
    {
        i--;
        dst[i] = cast(ubyte)('0' + (val & 7));
        val >>= 3;
    }
}

private void writeTarSize(ubyte[] dst, ulong val) pure nothrow @safe
{
    // Octal fits up to 8 GiB - 1 (11 octal digits = 33 bits).
    if (val < (1UL << 33))
    {
        writeOctal(dst, val);
        return;
    }
    // GNU base-256 extension for >= 8 GiB.
    dst[] = 0;
    dst[0] = 0x80;
    for (size_t i = dst.length - 1; i > 0 && val > 0; i--)
    {
        dst[i] = cast(ubyte)(val & 0xFF);
        val >>= 8;
    }
}

private void finalizeChecksum(ref ubyte[tarBlockSize] hdr) pure nothrow @safe
{
    uint sum = 0;
    foreach (b; hdr)
        sum += b;
    // Checksum field is 6 octal digits, NUL, space.
    writeOctal(hdr[148 .. 155], sum);
    hdr[155] = ' ';
}

private bool verifyChecksum(ref const ubyte[tarBlockSize] hdr) pure nothrow @safe
{
    auto expected = parseTarNumber(hdr[148 .. 156]);
    if (!expected.ok)
        return false;
    uint unsignedSum = 0;
    int signedSum = 0;
    foreach (idx, b; hdr)
    {
        const ubyte v = (idx >= 148 && idx < 156) ? cast(ubyte) ' ' : b;
        unsignedSum += v;
        signedSum += cast(byte) v;
    }
    return expected.value == unsignedSum || cast(long) expected.value == signedSum;
}

private Result!ulong parseTarNumber(scope const(ubyte)[] field) pure nothrow @safe
{
    if (field.length == 0)
        return failure!ulong(ErrorKind.corruptInput, "empty tar numeric field");

    // GNU base-256 encoding (high bit set on first byte).
    if ((field[0] & 0x80) != 0)
    {
        ulong v = field[0] & 0x3F;
        foreach (b; field[1 .. $])
            v = (v << 8) | b;
        return success(v);
    }

    size_t i = 0;
    while (i < field.length && (field[i] == ' ' || field[i] == 0))
        i++;
    if (i == field.length)
        return success(0UL);

    ulong v = 0;
    for (; i < field.length; i++)
    {
        const b = field[i];
        if (b == 0 || b == ' ')
            break;
        if (b < '0' || b > '7')
            return failure!ulong(ErrorKind.corruptInput, "invalid octal digit in tar");
        v = (v << 3) | cast(ulong)(b - '0');
    }
    return success(v);
}

private string readCString(scope const(ubyte)[] field) pure nothrow @safe
{
    size_t n = 0;
    while (n < field.length && field[n] != 0)
        n++;
    return cast(string) field[0 .. n].idup;
}

private bool isAllZero(ref const ubyte[tarBlockSize] blk) pure nothrow @safe
{
    foreach (b; blk)
        if (b != 0)
            return false;
    return true;
}

private string stripTrailingSlashes(string p) pure nothrow @safe
{
    while (p.length > 1 && (p[$ - 1] == '/' || p[$ - 1] == '\\'))
        p = p[0 .. $ - 1];
    return p;
}

private string relativeSubpath(string root, string full) pure nothrow @safe
{
    string f = full;
    if (f.length > root.length && f[0 .. root.length] == root)
    {
        f = f[root.length .. $];
        if (f.length > 0 && (f[0] == '/' || f[0] == '\\'))
            f = f[1 .. $];
    }
    // Normalize '\' to '/' for portable tar archives.
    char[] norm;
    foreach (i, c; f)
    {
        if (c == '\\')
        {
            if (norm is null)
                norm = f.dup;
            norm[i] = '/';
        }
    }
    return norm is null ? f : norm.idup;
}

/// Normalize an archive member path and reject traversal / absolute paths.
Result!string sanitizeArchivePath(string raw) pure @safe
{
    if (raw.length == 0)
        return failure!string(ErrorKind.corruptInput, "empty tar entry path");
    foreach (c; raw)
    {
        if (c == 0)
            return failure!string(ErrorKind.corruptInput, "NUL byte in tar entry path");
    }
    if (raw[0] == '/' || raw[0] == '\\')
        return failure!string(ErrorKind.corruptInput, "absolute path in tar archive");
    if (raw.length >= 2 && raw[1] == ':')
        return failure!string(ErrorKind.corruptInput, "drive-prefixed path in tar archive");

    string[] cleanParts;
    size_t start = 0;
    for (size_t i = 0; i <= raw.length; i++)
    {
        if (i == raw.length || raw[i] == '/' || raw[i] == '\\')
        {
            const seg = raw[start .. i];
            start = i + 1;
            if (seg.length == 0 || seg == ".")
                continue;
            if (seg == "..")
                return failure!string(ErrorKind.corruptInput,
                    "path traversal ('..') in tar archive");
            cleanParts ~= seg;
        }
    }
    if (cleanParts.length == 0)
        return success("");

    string joined = cleanParts[0];
    foreach (p; cleanParts[1 .. $])
        joined ~= "/" ~ p;
    return success(joined);
}

@safe unittest
{
    assert(sanitizeArchivePath("Unity/Assets/foo.cs").value == "Unity/Assets/foo.cs");
    assert(sanitizeArchivePath("./Unity/./a/").value == "Unity/a");
    assert(sanitizeArchivePath(".").value == "");
    assert(!sanitizeArchivePath("/etc/passwd").ok);
    assert(!sanitizeArchivePath("Unity/../../etc/passwd").ok);
    assert(!sanitizeArchivePath("C:\\Windows").ok);
}

@safe unittest
{
    import std.file : tempDir, mkdirRecurse, write, read, exists, rmdirRecurse;

    const base = buildPath(tempDir(), "zipd-tar-test");
    if (exists(base))
        rmdirRecurse(base);
    const srcRoot = buildPath(base, "myfolder");
    const subDir = buildPath(srcRoot, "sub");
    const dstDir = buildPath(base, "extracted");
    mkdirRecurse(subDir);
    immutable ubyte[] binPayload = [1, 2, 3, 4, 5];
    write(buildPath(srcRoot, "a.txt"), "hello tar world!");
    write(buildPath(subDir, "b.bin"), binPayload);

    TarPacker packer;
    assert(TarPacker.open(srcRoot, packer).ok);

    ubyte[] stream;
    while (true)
    {
        auto chunk = packer.readUpTo(333); // odd chunk size to stress framing
        assert(chunk.ok);
        if (chunk.value.length == 0)
            break;
        stream ~= chunk.value;
    }
    assert(stream.length >= 1024 && stream.length % tarBlockSize == 0);

    TarExtractor ex;
    assert(TarExtractor.open(dstDir, ex).ok);
    // Feed in odd-sized slices too.
    size_t pos = 0;
    while (pos < stream.length)
    {
        const end = pos + 173 < stream.length ? pos + 173 : stream.length;
        assert(ex.push(stream[pos .. end]));
        pos = end;
    }
    assert(ex.finish().ok);
    assert(cast(const(char)[]) read(buildPath(dstDir, "myfolder", "a.txt")) == "hello tar world!");
    assert(cast(const(ubyte)[]) read(buildPath(dstDir, "myfolder", "sub", "b.bin")) == binPayload);

    rmdirRecurse(base);
}
