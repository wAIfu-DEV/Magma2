mod compiler_driver

# Compiler invocation, frontend pipeline, and backend orchestration.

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

use "helper/logger" log
use "shared/token_types" tkt
use "shared/comperr" comperr
use "shared/origin" org
use "shared/node_types" nt
use "decl_resolver" dclr
use "make_absolute" mk_abs
use "llvm_cache" llvm_cache
use "llvm_cache_fingerprint" llvm_cache_fingerprint
use "safety_cache" safety_cache
use "llvm_lowering" llvm_lowering
use "modding_catalog" modding_catalog
use "compiler_backend" backend
use "compiler_platform" platform
use "compiler_known" compiler_known
use "tool_versions" tools
use "compiler_helpers" helpers
use "compiler_timings" timings
use "shared/global" gl
use "shared/filectx" fctx
use "lexer" lx
use "open_file" opf
use "parser" parser
use "node_printer" node_printer
use "pipeline" pipe
use "compiler_options" options
use "compiler_runtime" runtime
use "lsp" lsp

cleanupBackendResolveFuture(value $fut.Future[error]) void:
    result, awaitError := value.await()
    result = result
    awaitError = awaitError
..

# The LSP keeps this parsed invocation and reuses it for sequential analyses.
pub mainWithCancellation(flags options.CompilerFlags, cancellation abort.Signal) !u32:
    ret try mainWithOptions(flags, cancellation, true)
..

# The MinGW linker adds .exe when the executable basename has no suffix.
resolveLinkOutput(output str, emitExecutable bool) !$str:
    if emitExecutable && platform.isWindows():
        extension := try path.extension(output)
        defer extension.free()
        if extension == "":
            ret try strings.concat(output, ".exe")
        ..
    ..
    ret try strings.copy(output)
..

resolveStdRoot(cwd str, configuredRoot str, lspMode bool) !$str:
    if configuredRoot != "":
        ret try path.join([]str(cwd, configuredRoot))
    ..

    localRoot := try path.join([]str(cwd, "std"))
    if not lspMode:
        ret move localRoot
    ..
    onerror localRoot.free()

    corePath := try path.join([]str(localRoot, "core.mg"))
    defer corePath.free()
    info, metadataError := fs.metadata(corePath)
    if metadataError.ok() && info.kind().isFile():
        ret move localRoot
    ..

    # Editors can launch the server with a working directory outside the project.
    executable := try proc.executablePath()
    defer executable.free()
    directory := try path.parent(executable)
    defer directory.free()
    bundledRoot := try path.join([]str(directory, "std"))
    localRoot.free()
    ret move bundledRoot
..

pub mainWithOptions(flags options.CompilerFlags, cancellation abort.Signal, lspMode bool) !u32:
    ret try mainWithInput(flags, cancellation, lspMode, "", "", "", 0, none)
..

# Entry seam for an LSP analysis using the unsaved root document snapshot.
pub mainWithDocument(flags options.CompilerFlags, cancellation abort.Signal, sourcePath str, sourceText str, uri str, version i64, connection lsp.LspConnection*) !u32:
    ret try mainWithInput(flags, cancellation, true, sourcePath, sourceText, uri, version, connection)
..

mainWithInput(flags options.CompilerFlags, cancellation abort.Signal, lspMode bool, sourcePath str, sourceText str, sourceUri str, documentVersion i64, connection lsp.LspConnection*) !u32:
    sessionAllocator := ctx.alloc
    generation lsp.LspGeneration* = none
    if lspMode:
        generation = try lsp.newLspGeneration(sessionAllocator)
        ctx.alloc = generation.allocator()
    ..
    defer:
        if generation != none:
            ctx.alloc = sessionAllocator
            generation.release()
        ..
    ..
    if lspMode && connection != none:
        connection.analysis.analysisPhase = "initializing globals"
    ..

    lsp.sampleLspAnalysisStage(connection, documentVersion, "analysis-start")

    try cancellation.check()
    startTicks := time.ticks()
    emitExecutable := flags.emit == "exe"
    emitLLVM := flags.emit == "llvm"
    emitDLL := flags.emit == "dll"
    cores := cpu.coreCount()
    if flags.threadCnt != 0:
        cores = flags.threadCnt
    ..

# ------------- #
# FLAG HANDLING #
# ------------- #

    logLevel log.LogLevel = .DEFAULT
    if flags.verbose:
        logLevel = .VERBOSE
    elif flags.debug:
        logLevel = .DEBUG
    ..

    gl.logger = log.new(gl.stdout.writer(), logLevel)

# --------- #
# DATA INIT #
# --------- #

    if lspMode:
        tkt.resetKwMap()
        dclr.resetResolver()
    ..
    try gl.initGlobal()

    gl.prettyDiagnostics = not flags.uglyDiag && not lspMode
    lsp.sampleLspAnalysisStage(connection, documentVersion, "after-global-init")
    gl.pipelineCancellation = cancellation
    gl.LSP_MODE = lspMode

    if lspMode && connection != none:
        gl.openDocumentTextProvider = lsp.loadLspDocumentText
        gl.openDocumentTextContext = connection
        gl.frontendDiagnosticsPublisher = lsp.publishFrontendDiagnosticsCallback
        gl.frontendDiagnosticsPublisherContext = connection
    ..

    gl.naked = flags.naked
    gl.MODDING_FEATURE = flags.moddingFeature && not flags.naked && emitExecutable
    gl.DLL_OUTPUT = emitDLL

    if flags.target == "":
        gl.targetTriple = platform.DEFAULT_TARGET_TRIPLE
    else:
        gl.targetTriple = flags.target
    ..

    if emitDLL && not (platform.matches("linux") || platform.isWindows()):
        throw errors.invalidArgument("--emit dll currently supports Linux and Windows targets")
    ..

    try modding_catalog.validateTarget(gl.MODDING_FEATURE, gl.targetTriple)
    compiler_known.initialize()

    try gl.startLog(.DEBUG)
        .writeLn("# DATA INIT")
        .end()

    # initialize required pipeline data
    try tkt.initKwMap()
    pipe.setupRunner()  # used to prevent circular deps in pipeline
                        # since parser calls
                        # TODO: delete the concept of circular deps

# ---------- #
# INPUT FILE #
# ---------- #

    try gl.startLog(.DEBUG)
        .writeLn("# INPUT FILE")
        .end()

    gl.cwd = try fs.currentDir()
    gl.stdLibRoot = try resolveStdRoot(gl.cwd, flags.stdRoot, lspMode)

    # startLog returns a writer and locks the stdout for other threads until .end is called
    # this keeps printed lines uninterrupted by concurrent writes
    try gl.startLog(.DEBUG)
        .write("CWD ")
        .writeLn(gl.cwd)
        .end()

    inputPath := flags.input
    if sourcePath != "":
        inputPath = sourcePath
    ..
    absolute str
    if sourcePath != "":
        absolute = try strings.copy(inputPath)
    else:
        absolute = try mk_abs.makeAbsolute(inputPath, "")
    ..
    defer absolute.free()
    gl.mainUniqueName = try strings.copy(absolute)

    try gl.startLog(.DEBUG)
        .write("PATH ")
        .writeLn(absolute)
        .end()

    fileCtx fctx.FileCtx
    if sourcePath != "":
        fileCtx = try opf.openFileWithText(absolute, sourceText)
    else:
        fileCtx = try opf.openFile(absolute)
    ..
    f := addrof fileCtx

    if true:
        gl.lockFiles.lock()
        defer gl.lockFiles.unlock()
        try gl.files.setBorrowed(absolute, f)
    ..

    try gl.startLog(.DEBUG)
        .write("SETUP ")
        .writeUint64(time.elapsedUs(startTicks))
        .writeLn("µs")
        .end()

# ---------------------- #
# MULTITHREADED PIPELINE #
# ---------------------- #

    try gl.startLog(.DEBUG)
        .writeLn("# MULTITHREADED PIPELINE")
        .end()

    pipelineStartTick := time.ticks()

    # Futures use the selected executor: caller-thread execution at -t1, thread pool otherwise.
    safetyCacheProbe safety_cache.CacheProbe
    if lspMode == false:
        try gl.startLog(.DEBUG)
            .writeLn("## LSP: SAFETY CACHE PROBE")
            .end()

        safetyCacheProbe = try safety_cache.startProbe(absolute, gl.compilerFingerprint, flags.strictChecking, safety_cache.configFromGlobals())
    ..
    defer safetyCacheProbe.close()

    if lspMode && connection != none:
        connection.analysis.analysisPhase = "lexing and parsing"
    ..

    try gl.startLog(.DEBUG)
        .writeLn("## PIPELINE START")
        .end()

    try gl.startLog(.DEBUG)
        .writeLn("## MAIN PIPELINE WAIT")
        .end()

    pipelineFuture, pipelineStartError := pipe.pipelineAsync(f, cancellation)
    if pipelineStartError.nok():
        throw pipelineStartError
    ..

    toolVersionFuture, toolStartError := tools.startToolVersionProbe(not lspMode)
    if toolStartError.nok():
        helpers.discardErrorFuture(move pipelineFuture)
        throw toolStartError
    ..

    gl.lockPipelines.lock()
    registered bool, registerError error = helpers.registerRootPipeline(absolute, pipelineFuture)
    gl.lockPipelines.unlock()

    if registerError.nok():
        helpers.discardErrorFuture(move pipelineFuture)
        tools.discardToolVersionFuture(move toolVersionFuture)
        throw registerError
    ..

    pipeErr error, pipeFutureError error = pipelineFuture.await()
    toolVersions := try tools.awaitToolVersionsIfActive(move toolVersionFuture)
    defer toolVersions.free()
    lsp.sampleLspAnalysisStage(connection, documentVersion, "after-lex-parse")

    if lspMode && connection != none && not cancellation.isAborted():
        try lsp.publishFrontendDiagnostics(connection, sourceUri, documentVersion, f)
    ..

    try gl.startLog(.DEBUG)
        .writeLn("## ALL PIPELINES WAIT")
        .end()

    # once main pipe is done, it waits for other pipes to finish
    loop gl.runningPipelines.load() > 0:
        thread.yield() # yields to OS scheduler
    ..

    try gl.startLog(.DEBUG)
        .writeLn("## WAIT END")
        .end()

    if pipeFutureError.nok():
        throw pipeFutureError
    ..
    if pipeErr.nok():
        throw pipeErr
    ..
    try cancellation.check()

    pipelineElapsedMs := time.elapsedMs(pipelineStartTick)

# ----------------------------- #
# SYNC SEMANTIC AND TYPE CHECKS #
# ----------------------------- #

    try gl.startLog(.DEBUG)
        .writeLn("# SEMANTIC CHECKS")
        .end()

    checkStart := time.ticks()
    if lspMode && connection != none:
        connection.analysis.analysisPhase = "semantic checking"
    ..

    semanticErr := try pipe.checkGraph(f, flags.strictChecking, cancellation)
    checkElapsedMs := time.elapsedMs(checkStart)
    lsp.sampleLspAnalysisStage(connection, documentVersion, "after-semantic-check")

    if lspMode && connection != none:
        connection.analysis.analysisPhase = "collecting checked graph"
    ..

    checkedFiles := try pipe.collectCheckedGraph(f, cancellation)
    lsp.sampleLspAnalysisStage(connection, documentVersion, "after-graph-collection")
    defer checkedFiles.free(ctx.alloc)

    if lspMode && connection != none && not cancellation.isAborted():
        for i := 0 to checkedFiles.count():
            checkedFile := try checkedFiles.get(i)
            try lsp.publishDiagnosticsForFile(connection, checkedFile)
        ..
        connection.analysis.analysisPhase = "caching AST"
        try lsp.cacheLspAst(connection, f, documentVersion, generation)
        lsp.sampleLspAnalysisStage(connection, documentVersion, "after-cache-replacement")
    ..

    if semanticErr.nok():
        throw semanticErr
    ..
    try cancellation.check()

    # LSP analysis ends with the checked in-memory graph. It does not use the
    # CLI safety or backend pipeline.
    if lspMode:
        if connection != none && not cancellation.isAborted():
            connection.analysis.analysisPhase = "queueing safety"
            connection.analysis.astLock.readLock()
            retainedRoot := connection.analysis.cachedFile
            connection.analysis.astLock.readUnlock()
            try lsp.queueLspSafety(connection, absolute, sourceUri, documentVersion, retainedRoot, checkedFiles, flags.strictChecking, safety_cache.configFromGlobals(), generation)
            lsp.sampleLspAnalysisStage(connection, documentVersion, "after-safety-queue")
        ..
        ret 0
    ..

    # Start cache resolution before safety checking. The backend lookup task
    # only reads the completed checked graph and cache; safety checking works
    # on the same graph without changing its cache fingerprints.
    backendStartTick := time.ticks()
    cacheVersion := try helpers.getCacheVersion(addrof toolVersions)
    defer cacheVersion.free()
    targetCacheVersion := try strings.concat(cacheVersion, gl.targetTriple)
    defer targetCacheVersion.free()
    cache := try llvm_cache.open(gl.cwd, targetCacheVersion, gl.targetTriple, gl.compilerFingerprint == "")
    defer cache.close()

    if flags.explainCache:
        try gl.startLog(.DEFAULT).write("LLVM cache: ").writeLn(cache.root).end()
    ..

    pendingModules := try stable.new[backend.BackendWork](ctx.alloc, none)
    defer pendingModules.free()

    cacheLookupElapsedMs u64 = 0
    lookupFutures := try stable.new[fut.Future[error]](ctx.alloc, cleanupBackendResolveFuture)
    defer lookupFutures.free()

    try lookupFutures.push(fut.Future[error](state=none, task=executor.Awaitable[u64, executor.RawTask](value=0, context=none, awaitRaw=none)))
    lookupFutureSlot := try lookupFutures.get(0)
    lookupFuture := try backend.resolveCacheLookupsAsync(checkedFiles, addrof cache, flags.explainCache, f.path, flags.debug, addrof pendingModules, addrof cacheLookupElapsedMs)
    unsafe: *lookupFutureSlot = move lookupFuture ..

    safetyElapsedMs u64 = 0
    if lspMode == false:
        safetyConfig := safety_cache.configFromGlobals()
        safetyStart := time.ticks()
        safetyCacheCandidate := try safetyCacheProbe.awaitCandidate()
        defer safetyCacheCandidate.free()
        safetyCacheResult := try safety_cache.validate(safetyCacheCandidate, checkedFiles, safetyConfig)
        defer safety_cache.freeResult(addrof safetyCacheResult)
        safetyErr error = errors.ok()
        safetyDiagnostics := try strings.alloc(0)
        defer safetyDiagnostics.free()
        if safetyCacheResult.hit:
            try gl.startLog(.DEBUG).writeLn("SAFETY CACHE HIT").end()
            if safetyCacheResult.diagnostics.countBytes() > 0:
                try gl.startLog(.DEFAULT).write(safetyCacheResult.diagnostics).end()
            ..
            if safetyCacheResult.failed:
                safetyErr = errors.failure("ownership safety checking failed")
            ..
        else:
            if gl.FEATURE_SAFETY_CACHE:
                try gl.startLog(.DEBUG).writeLn("SAFETY CACHE MISS").end()
            ..
            safetyErr = try pipe.checkSafetyFilesGraph(checkedFiles, flags.strictChecking, addrof safetyDiagnostics, false)
            if safetyDiagnostics.countBytes() > 0:
                try gl.startLog(.DEFAULT).write(safetyDiagnostics).end()
            ..
            cacheStoreError := safety_cache.store(absolute, gl.compilerFingerprint, flags.strictChecking, safetyErr.nok(), safetyDiagnostics, checkedFiles, safetyConfig)
            if cacheStoreError.nok():
                try gl.startLog(.DEBUG).writeLn("SAFETY CACHE STORE FAILED").end()
            ..
        ..
        safetyElapsedMs = time.elapsedMs(safetyStart)
        if safetyErr.nok():
            throw safetyErr
        ..
    ..
    try cancellation.check()

    try gl.startLog(.DEBUG)
        .writeLn("after semcheck")
        .end()

# ------------- #
# BITCODE CACHE #
# ------------- #

    try gl.startLog(.DEBUG)
        .writeLn("after resolve cache")
        .end()

    lookupResult, lookupFutureError := lookupFutureSlot.await()
    if lookupFutureError.nok():
        throw lookupFutureError
    ..
    if lookupResult.nok():
        throw lookupResult
    ..
# ----------------------- #
# IR LOWERING AND BACKEND #
# ----------------------- #

    loweringTimings := try backend.lowerPendingModules(checkedFiles, addrof pendingModules, addrof cache, flags.optLevel, flags.debug, flags.verbose, f.path, flags.debug, flags.timings)
    loweringElapsedMs := loweringTimings.loweringMs
    assemblyWaitElapsedMs := loweringTimings.assemblyWaitMs

    if flags.output == "":
        if emitLLVM:
            flags.output = "out.ll"
        elif emitDLL:
            if platform.isWindows():
                flags.output = "out.dll"
            else:
                flags.output = "out.so"
            ..
        elif platform.isWindows():
            flags.output = "out.exe"
        else:
            flags.output = "out"
        ..
    ..

    requestedOutput := try path.join([]str(gl.cwd, flags.output))
    defer requestedOutput.free()
    linkOutput := try resolveLinkOutput(requestedOutput, emitExecutable)
    defer linkOutput.free()
    linkStartTick := time.ticks()

    if emitLLVM:
        try llvm_cache.linkModulesToIR(addrof cache, checkedFiles, flags.optLevel, linkOutput)
    else:
        try llvm_cache.linkModules(addrof cache, checkedFiles, flags.optLevel, cores, linkOutput, not emitDLL, emitDLL)
    ..
    
    if gl.MODDING_FEATURE && not gl.naked && emitExecutable:
        try modding_catalog.finalize(linkOutput, cache.root, gl.targetTriple, checkedFiles)
    ..
    linkElapsedMs := time.elapsedMs(linkStartTick)

    try gl.startLog(.DEBUG)
        .writeLn("after link modules")
        .end()

    elapsedTotalMs := time.elapsedMs(startTicks)
    backendElapsedMs := time.elapsedMs(backendStartTick)
    measuredMs := pipelineElapsedMs + checkElapsedMs
    if safetyElapsedMs > backendElapsedMs:
        measuredMs = measuredMs + safetyElapsedMs
    else:
        measuredMs = measuredMs + backendElapsedMs
    ..
    unmeasuredMs := elapsedTotalMs - measuredMs

    if flags.timings:
        try timings.printTimings(pipelineElapsedMs, checkElapsedMs, safetyElapsedMs, cacheLookupElapsedMs, loweringElapsedMs, assemblyWaitElapsedMs, linkElapsedMs, unmeasuredMs, elapsedTotalMs, addrof pendingModules)
    ..
    if flags.timingsPerFile:
        try timings.printTimingsPerFile(f)
    ..

    if flags.run:
        try gl.stdout.flush()
        runCode := try proc.exec(linkOutput, []str())
        ret runCode
    ..

    ret pipeErr.code()
..

