/**
 * Audited unsafe shim.
 *
 * This is the **only** module in the new compressor packages allowed to
 * use `@trusted`. Each wrapper here exists because the underlying
 * Phobos / druntime API is currently `@system` or template-inferred to
 * `@system` in our usage.
 *
 * Rules for additions:
 *   1. The wrapper must be a thin pass-through. No business logic.
 *   2. Each wrapper must carry a comment explaining the safety
 *      argument: why the caller-visible behavior is memory-safe.
 *   3. No pointer arithmetic. No `cast`s that strip `const`/`shared`.
 *      No GC tricks. No reinterpretation of bytes.
 *   4. If a future Phobos / druntime release makes the wrapped API
 *      genuinely `@safe`, delete the wrapper.
 */
module zipd.compressor.unsafe;

import std.stdio : File;

@safe:

/**
 * Read up to `dst.length` bytes from `f` into `dst`.
 *
 * Returns the slice of `dst` that was actually filled.
 *
 * Safety: `File.rawRead` writes only into the provided buffer and
 * returns a slice of that same buffer. We pass an owned `ubyte[]`
 * slice in and return a slice strictly inside it. No pointer escape,
 * no aliasing of foreign memory.
 */
ubyte[] readInto(ref File f, return scope ubyte[] dst) @trusted
{
    return f.rawRead(dst);
}

/**
 * Write `data` to `f`.
 *
 * Safety: `File.rawWrite` only reads the bytes inside `data`. We do
 * not retain any reference to `data` past the call. No memory escapes
 * into the file handle.
 */
void writeAll(ref File f, scope const(ubyte)[] data) @trusted
{
    f.rawWrite(data);
}

/**
 * Flush `f` to the OS.
 *
 * Safety: `File.flush` performs a syscall on the underlying handle and
 * does not touch caller memory.
 */
void flush(ref File f) @trusted
{
    f.flush();
}

/**
 * Atomically rename `from` to `to`.
 *
 * Safety: `std.file.rename` performs a single rename(2) syscall on
 * two strings; it does not retain or alias them after returning.
 */
void renameFile(scope const(char)[] from, scope const(char)[] to) @trusted
{
    import std.file : rename;
    rename(from, to);
}

/**
 * Best-effort delete of `path`. Errors are swallowed.
 *
 * Safety: `std.file.remove` is a syscall on a string; nothing escapes.
 * We catch `Exception` because a missing file is not an error in the
 * call sites that use this (cleanup of a partial output).
 */
void removeFileNoThrow(scope const(char)[] path) @trusted nothrow
{
    import std.file : remove;
    try
        remove(path);
    catch (Exception)
    {
    }
}

version (unittest)
{
    /// Number of entries in `dir`.
    ///
    /// Safety: iterates a directory by name; only counts leave.
    size_t entryCount(string dir) @trusted
    {
        import std.file : dirEntries, SpanMode;
        size_t n;
        foreach (e; dirEntries(dir, SpanMode.shallow))
            n++;
        return n;
    }

    /// Remove `dir` and its contents.
    ///
    /// Safety: file system calls on a string; nothing escapes.
    void removeTree(string dir) @trusted
    {
        import std.file : rmdirRecurse;
        rmdirRecurse(dir);
    }
}

/**
 * Return the size of `f` in bytes, or 0 if the size cannot be
 * determined (e.g., pipes, for which Phobos reports `ulong.max`).
 *
 * Safety: `File.size` queries the OS; no caller memory is touched.
 */
ulong fileSize(ref File f) @trusted nothrow
{
    try
    {
        const n = f.size;
        return n == ulong.max ? 0 : n;
    }
    catch (Exception)
        return 0;
}

/**
 * The process's standard output as a `File`.
 *
 * Safety: copies a reference-counted handle; the global itself is never
 * reassigned by this program.
 */
File standardOutput() @trusted
{
    import std.stdio : stdout;
    return stdout;
}

/**
 * Print GC statistics to standard error.
 *
 * Safety: both calls only return plain counters by value.
 */
void writeGcStats() @trusted nothrow
{
    import core.memory : GC;
    import std.stdio : stderr;
    try
    {
        auto ps = GC.profileStats();
        auto s = GC.stats();
        stderr.writefln("[DEBUG] GC usage: %d bytes used in heap, %d bytes free",
            s.usedSize, s.freeSize);
        stderr.writefln("[DEBUG] GC profile: %d collections, max pause: %s, total pause: %s",
            ps.numCollections, ps.maxPauseTime, ps.totalPauseTime);
    }
    catch (Exception)
    {
    }
}

/**
 * Read the entire contents of `path` into a freshly allocated buffer.
 *
 * Safety: `std.file.read` returns a freshly GC-allocated `void[]`
 * owned by the caller; the cast to `ubyte[]` is a header reinterpretation
 * of the same allocation. No aliasing of caller memory.
 */
ubyte[] readWholeFile(string path) @trusted
{
    import std.file : read;
    return cast(ubyte[]) read(path);
}

/**
 * Write `line` followed by '\n' to standard output. Errors are
 * swallowed (a CLI cannot do anything meaningful if stdout is broken).
 *
 * Safety: `stdout.writeln` only reads from `line`; we do not retain it.
 */
void writeStdoutLine(scope const(char)[] line) @trusted nothrow
{
    import std.stdio : stdout;
    try
    {
        stdout.writeln(line);
    }
    catch (Exception)
    {
    }
}

/**
 * Write `"zipd: error: " ~ line ~ '\n'` to standard error.
 *
 * Safety: `stderr.writeln` only reads from `line`; we do not retain it.
 */
void writeStderrErrorLine(scope const(char)[] line) @trusted nothrow
{
    import std.stdio : stderr;
    try
    {
        stderr.writeln("zipd: error: ", line);
    }
    catch (Exception)
    {
    }
}

// ------------------------------------------------------------------ //
// Threading shim. Used only by `zipd.compressor.scheduler`.
// Each wrapper exists because `core.thread` / `core.sync` are
// `@system`. The scheduler observes the discipline that:
//   1. shared mutable state is only touched while the matching
//      mutex is held;
//   2. delegates passed to `spawnThread` outlive the spawned thread
//      (joined via `joinThread` before the captured state is freed).

import core.thread : Thread;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;

/// Logical CPU count, or 1 if it cannot be determined.
///
/// Safety: `std.parallelism.totalCPUs` reads a process-global integer
/// initialized at module ctor time. No caller memory is touched.
size_t cpuCount() @trusted nothrow
{
    try
    {
        import std.parallelism : totalCPUs;
        const n = totalCPUs;
        return n < 1 ? 1 : cast(size_t) n;
    }
    catch (Exception)
        return 1;
}

/// Allocate a new mutex.
///
/// Safety: returns a fresh GC-allocated `Mutex` instance; no aliasing
/// of caller memory.
Mutex newMutex() @trusted
{
    return new Mutex;
}

/// Allocate a new condition variable bound to `m`.
///
/// Safety: returns a fresh GC-allocated `Condition` referencing the
/// caller-provided `Mutex`. The mutex is retained for the lifetime of
/// the condition; this is a normal D reference, not pointer arithmetic.
Condition newCondition(Mutex m) @trusted
{
    return new Condition(m);
}

/// Lock `m`.
///
/// Safety: `Mutex.lock_nothrow` is a syscall on the underlying OS
/// primitive; no caller memory is touched.
void mutexLock(Mutex m) @trusted nothrow
{
    m.lock_nothrow();
}

/// Unlock `m`.
///
/// Safety: same as `mutexLock`.
void mutexUnlock(Mutex m) @trusted nothrow
{
    m.unlock_nothrow();
}

/// Wait on `c`. Caller must hold the bound mutex.
///
/// Safety: `Condition.wait` releases and re-acquires the bound mutex
/// around an OS wait. No caller memory is touched.
void condWait(Condition c) @trusted nothrow
{
    try
        c.wait();
    catch (Exception)
    {
        // Spurious failure to wait degrades into a busy-spin in the
        // caller's loop, which still makes forward progress because
        // the predicate is rechecked.
    }
}

/// Wake one waiter on `c`. Caller must hold the bound mutex.
///
/// Safety: same as `condWait`.
void condNotifyOne(Condition c) @trusted nothrow
{
    try
        c.notify();
    catch (Exception)
    {
    }
}

/// Wake all waiters on `c`. Caller must hold the bound mutex.
///
/// Safety: same as `condWait`.
void condNotifyAll(Condition c) @trusted nothrow
{
    try
        c.notifyAll();
    catch (Exception)
    {
    }
}

/// Spawn a thread that runs `dg`. Returns the started `Thread`.
///
/// Safety: the delegate body is `@safe nothrow`; we cast away the
/// safety attributes only to satisfy `core.thread.Thread`'s
/// `@system` constructor signature. The body itself remains `@safe`.
/// The caller is responsible for joining the thread before the state
/// captured by `dg` is freed.
Thread spawnThread(scope void delegate() @safe nothrow dg) @trusted
{
    void delegate() raw = cast(void delegate()) dg;
    auto t = new Thread(raw);
    t.isDaemon = false;
    t.start();
    return t;
}

/// Join a previously-spawned thread.
///
/// Safety: `Thread.join` blocks the caller until the target thread
/// terminates. No caller memory is touched.
void joinThread(Thread t) @trusted
{
    t.join();
}

// ------------------------------------------------------------------ //
// Filesystem / directory traversal shim. Used by `zipd.compressor.tar`.

/// Metadata for one filesystem entry returned by `listDirEntries`.
struct DirEntryInfo
{
    string path;
    bool   isDir;
    bool   isFile;
    bool   isSymlink;
    ulong  size;
    uint   mode;
    long   mtime;
}

/// True if `path` exists and is a directory (follows symlinks only if
/// `std.file.isDir` does, so callers should check `isSymlinkPath` first
/// when walking trees).
///
/// Safety: `std.file.exists` and `std.file.isDir` only read `path`.
bool isDirectory(string path) @trusted nothrow
{
    import std.file : exists, isDir;
    try
        return exists(path) && isDir(path);
    catch (Exception)
        return false;
}

/// True if `path` is a symbolic link.
///
/// Safety: `std.file.isSymlink` performs an lstat syscall on `path`.
bool isSymlinkPath(string path) @trusted nothrow
{
    import std.file : isSymlink;
    try
        return isSymlink(path);
    catch (Exception)
        return false;
}

/// Create `path` and any missing parent directories.
///
/// Safety: `std.file.mkdirRecurse` only reads `path` and creates directories.
void makeDirRecurse(string path) @trusted
{
    import std.file : mkdirRecurse;
    mkdirRecurse(path);
}

/// Collect all entries under `root` in breadth-first order without
/// following symbolic links.
///
/// Safety: `std.file.dirEntries` yields `DirEntry` values whose strings
/// are GC-allocated; we copy only plain value fields into `DirEntryInfo`.
DirEntryInfo[] listDirEntries(string root) @trusted
{
    import std.file : dirEntries, SpanMode;
    DirEntryInfo[] outEntries;
    foreach (e; dirEntries(root, SpanMode.breadth, false))
    {
        DirEntryInfo info;
        info.path = e.name;
        info.isSymlink = e.isSymlink;
        info.isDir = !info.isSymlink && e.isDir;
        info.isFile = !info.isSymlink && e.isFile;
        info.size = info.isFile ? e.size : 0;
        version (Posix)
            info.mode = e.attributes & 0x0FFF;
        else
            info.mode = info.isDir ? 0x1ED : 0x1A4; // 0755 : 0644
        try
            info.mtime = e.timeLastModified.toUnixTime();
        catch (Exception)
            info.mtime = 0;
        outEntries ~= info;
    }
    return outEntries;
}

/// Query mode and mtime for `root` itself.
///
/// Safety: `std.file.getAttributes` and `timeLastModified` only read `path`.
void rootDirMeta(string path, out uint mode, out long mtime) @trusted nothrow
{
    import std.file : getAttributes, timeLastModified;
    mode = 0x1ED; // 0755
    mtime = 0;
    try
    {
        version (Posix)
            mode = getAttributes(path) & 0x0FFF;
        mtime = timeLastModified(path).toUnixTime();
    }
    catch (Exception)
    {
    }
}

/// Read the target of symbolic link `path`.
///
/// Safety: `std.file.readLink` returns a fresh GC-allocated string.
string readSymlinkTarget(string path) @trusted
{
    version (Posix)
    {
        import std.file : readLink;
        return readLink(path);
    }
    else
        throw new Exception("symlinks not supported on this platform");
}

/// Create a symbolic link at `linkPath` pointing to `target`.
///
/// Safety: `std.file.symlink` performs a symlink(2) syscall on two strings.
void createSymlink(string target, string linkPath) @trusted
{
    version (Posix)
    {
        import std.file : symlink;
        symlink(target, linkPath);
    }
    else
        throw new Exception("symlinks not supported on this platform");
}

/// Best-effort set POSIX permission bits on `path`.
///
/// Safety: `std.file.setAttributes` performs a chmod(2) syscall.
void setFileModeNoThrow(string path, uint mode) @trusted nothrow
{
    version (Posix)
    {
        import std.file : setAttributes;
        try
            setAttributes(path, mode & 0x0FFF);
        catch (Exception)
        {
        }
    }
}
