/**
 * `zipd` entry point.
 */
module app;

import zipd.compressor.unsafe : writeStderrErrorLine, writeGcStats;
import zipd.cli.args : parseArgs;
import zipd.cli.commands : run;
import zipd.cli.exitcode : exitInvalidArgs, exitCodeFor;

version (Symgc_druntime_hooks)
{
    import symgc.gcobj : _d_register_sdc_gc;
    // Keep symgc linked and selectable via `--DRT-gcopt=gc:sdcq`, while
    // defaulting to conservative GC until the 16T concurrent allocation
    // overlap bug in `sdcq` is resolved.
    extern(C) __gshared string[] rt_options = ["gcopt=gc:conservative"];
    export extern(C) __gshared const(void)* _symgc_anchor = &_d_register_sdc_gc;
}

int main(string[] argv) @safe
{
    auto parsed = parseArgs(argv);
    if (!parsed.ok)
    {
        writeStderrErrorLine(parsed.error.message);
        return exitCodeFor(parsed.error.kind);
    }

    auto result = run(parsed.value);

    if (parsed.value.debugMode)
        writeGcStats();

    return result;
}
