mod main

# Entrypoint of the frontend, responsible for orchestration and flag handling
# @author devan - Overall architecture
# @author codex (GPT6 Luna) - Cache and lowering

use "std:io" io
use "std:abort" abort
use "std:memory" mem
use "std:atomic" atomic
use "std:json" js
use "std:hash_map" hm
use "std:wake" wake
use "std:adaptive_spinlock" adsl
use "std:read_write_lock" rwlock
use "std:builder" builder
use "std:fs" fs
use "std:cast" cast
use "std:path" path
use "std:percent" percent
use "std:slices" slices
use "std:time" time
use "std:thread" thread
use "std:thread_pool" thread_pool
use "std:allocator" alc
use "std:debug_alloc" debug_alloc
use "std:executor" executor
use "std:cpu" cpu
use "std:context" context
use "std:heap" heap
use "std:flag" flag
use "std:errors" errors
use "std:process" proc
use "std:strings" strings
use "std:strconv" strconv
use "std:fmt" fmt
use "std:sort" sort
use "std:list" ls
use "std:stable_list" stable
use "std:future" fut
use "std:net/address" net_address
use "std:net/tcp" tcp
use "std:websocket" websocket

use "src/helper/logger" log
use "src/shared/token_types" tkt
use "src/shared/comperr" comperr
use "src/shared/origin" org
use "src/shared/node_types" nt
use "src/decl_resolver" dclr
use "src/make_absolute" mk_abs
use "src/compiler_version" compiler_version
use "src/llvm_cache" llvm_cache
use "src/llvm_cache_fingerprint" llvm_cache_fingerprint
use "src/safety_cache" safety_cache
use "src/llvm_lowering" llvm_lowering
use "src/modding_catalog" modding_catalog
use "src/compiler_backend" backend
use "src/compiler_platform" platform
use "src/compiler_known" compiler_known
use "src/tool_versions" tools
use "src/compiler_helpers" helpers
use "src/compiler_timings" timings
use "src/shared/global" gl
use "src/shared/filectx" fctx
use "src/lexer" lx
use "src/open_file" opf
use "src/parser" parser
use "src/node_printer" node_printer
use "src/pipeline" pipe
use "src/compiler_options" options
use "src/compiler_runtime" runtime
use "src/lsp" lsp
use "src/compiler_driver" driver

pub main(args str[]) !u32:
    ctx = context.new(alc.null(), executor.null())

    allocator := heap.allocator()
    ctx.alloc = allocator

    flags := options.CompilerFlags(
        threadCnt=0
        optLevel=3
        timings=false
        timingsPerFile=false
        debug=false
        verbose=false
        explainCache=false
        version=false
        run=false
        output=""
        input=""
        stdRoot=""
        emit="exe"
        target=""
        help=false
        naked=false
        moddingFeature=false
        strictChecking=false
        lsp=false
        lspPort=9234
        lspDebugAlloc=false
        uglyDiag=false
    )

    flagsParser := try flag.new(allocator, "magma")
    defer flagsParser.free()

    flagsParser.unsigned("threads",        't', addrof flags.threadCnt,      "maximum allowed concurrent threads for compilation, default -t0 (cpu core count)")
    flagsParser.unsigned("opt",            'O', addrof flags.optLevel,       "optimization level used by LLVM for executable and IR output, default is -O3")
    flagsParser.boolean( "timings",        'T', addrof flags.timings,        "prints timings for each steps of the compilation")
    flagsParser.boolean( "timings-per-file", 0, addrof flags.timingsPerFile, "prints lex, parse and check timings for each file")
    flagsParser.boolean( "debug",          'd', addrof flags.debug,          "prints additional debug logs")
    flagsParser.boolean( "verbose",        'V', addrof flags.verbose,        "prints more logs than --debug")
    flagsParser.boolean( "explain-cache",    0, addrof flags.explainCache,   "prints the cache decision and miss reason for each module")
    flagsParser.boolean( "version",        'v', addrof flags.version,        "prints the compiler's version, does not proceed with compilation")
    flagsParser.boolean( "run",            'r', addrof flags.run,            "runs the executable after compilation")
    flagsParser.string(  "output",         'o', addrof flags.output,         "path to the output the compiler will write to")
    flagsParser.string(  "input",          'i', addrof flags.input,          "path to the input magma file, alternative to positional arg")
    flagsParser.string(  "std",              0, addrof flags.stdRoot,        "path to the standard library")
    flagsParser.string(  "emit",           'e', addrof flags.emit,           "what type of output the compiler should write ('exe','dll','llvm') default is 'exe'")
    flagsParser.string(  "target",           0, addrof flags.target,         "target triple used by Clang and LLVM")
    flagsParser.boolean( "help",           'h', addrof flags.help,           "prints the available args for magma")
    flagsParser.boolean( "naked",          'n', addrof flags.naked,          "removes implictly linked system libraries from the base language")
    flagsParser.boolean( "moddable",         0, addrof flags.moddingFeature, "enables runtime native mod support, see std:modding")
    flagsParser.boolean( "strict-checking",  0, addrof flags.strictChecking, "shows warnings for safety findings whose state is ambiguous")
    flagsParser.boolean( "lsp",              0, addrof flags.lsp, "starts the WebSocket language server")
    flagsParser.unsigned("lsp-port",         0, addrof flags.lspPort, "loopback TCP port for the WebSocket language server")
    flagsParser.boolean( "lsp-debug-alloc",  0, addrof flags.lspDebugAlloc, "tracks LSP allocations and reports outstanding allocations on exit")
    flagsParser.boolean( "ugly-diag",        0, addrof flags.uglyDiag,   "disables source-line diagnostic highlighting")

    flagRes := try flagsParser.parse(args)
    defer flagRes.free()

    emitExecutable := flags.emit == "exe"
    emitLLVM := flags.emit == "llvm"
    emitDLL := flags.emit == "dll"
    if emitExecutable == false && emitLLVM == false && emitDLL == false:
        throw errors.invalidArgument("--emit must be either 'exe', 'dll', or 'llvm'")
    ..
    if flags.run && not emitExecutable:
        throw errors.invalidArgument("--run can only be used with --emit exe")
    ..
    if flags.lspDebugAlloc && not flags.lsp:
        throw errors.invalidArgument("--lsp-debug-alloc requires --lsp")
    ..

    gl.stdout = try io.stdout()
    gl.stdin = try io.stdin()
    defer gl.stdout.flush()
    if flags.version:
        try gl.stdout.writeLn(compiler_version.VERSION)
        ret 0
    ..
    if flags.help || args.count() == 1:
        try flagsParser.writeUsage(gl.stdout.writer())
        ret 0
    ..

    fingerprint, fingerprintError := llvm_cache.executableFingerprint()
    defer fingerprint.free()
    if fingerprintError.ok():
        gl.compilerFingerprint = fingerprint
    ..

    if flags.lsp:
        if flags.lspPort == 0 || flags.lspPort > 65535:
            throw errors.invalidArgument("--lsp-port must be between 1 and 65535")
        ..
        try lsp.runLspServerThreaded(flags, driver.mainWithDocument)
        ret 0
    ..

    posArgs := flagRes.positionals()
    if posArgs.count() <= 1 && flags.input == "":
        throw errors.invalidArgument("missing positional argument or --input flag for the input magma file")
    ..
    if posArgs.count() > 2:
        throw errors.invalidArgument("cannot have more than 1 positional argument")
    ..
    if flags.input == "":
        unsafe:
            flags.input = posArgs[1]
        ..
    ..

    pool := try runtime.initializeThreadPool(flags.threadCnt)
    defer pool.closeIfActive()
    if pool.state != none:
        ctx.exec = pool.executor()
    else:
        ctx.exec = executor.singleThread()
    ..

    ret try driver.mainWithOptions(flags, abort.Signal(state=none), false)
..
