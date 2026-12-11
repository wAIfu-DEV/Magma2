mod lsp

# LSP session, transport, document, and editor feature implementation.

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
use "std:utf8" utf8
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
use "compiler_version" compiler_version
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

LspServerTask(
    port u16
    flags options.CompilerFlags
    analyze fn(options.CompilerFlags, abort.Signal, str, str, str, i64, LspConnection*) !u32
    failure error
)

pub LspDocument(
    path str
    text str
    version i64
)

pub LspDocumentStore(
    documents hm.HashMap[LspDocument]
    pathToUri hm.HashMap[str]
)

pub LspAnalysisRequest(
    uri str
    path str
    text str
    version i64
)

HoverResolution(
    declaration dclr.Decl*
    position org.FilePos
)

pub LspSafetyRequest(
    uri str
    path str
    version i64
    files fctx.FileArray
    generation LspGeneration*
    allocator alc.Allocator
    strictChecking bool
    config safety_cache.Config
)

destr LspSafetyRequest.free() void:
    this.uri.free()
    this.path.free()
    this.config.cwd.free()
    this.config.targetTriple.free()
    if this.files.data != none:
        this.files.free(this.allocator)
    ..
    if this.generation != none:
        this.generation.release()
    ..
..

pub LspGeneration(
    references atomic.U32
    allocations debug_alloc.DebugAllocator*
)

pub newLspGeneration(backing alc.Allocator) !$LspGeneration*:
    generation LspGeneration* = try backing.allocT[LspGeneration](1)
    onerror backing.free(generation)
    allocationsPtr debug_alloc.DebugAllocator* = try backing.allocT[debug_alloc.DebugAllocator](1)
    onerror backing.free(allocationsPtr)
    options := debug_alloc.Options(initialCapacity=256, canGrow=true, rejectUntrackedFree=true)
    allocations := try debug_alloc.new(backing, options)
    unsafe: *allocationsPtr = move allocations ..
    unsafe:
        *generation = LspGeneration(references=atomic.newU32(1), allocations=allocationsPtr)
    ..
    ret generation
..

pub LspGeneration.allocator() alc.Allocator:
    allocationsPtr := this.allocations
    unsafe:
        ret debug_alloc.allocatorView(allocationsPtr)
    ..
..

pub LspGeneration.retain() void:
    this.references.fetchAdd(1)
..

pub LspGeneration.release() void:
    previousReferences := this.references.fetchSubAcqRel(1)
    if previousReferences > 1:
        ret
    ..
    # Cache replacement occurs only after the AST write lock excludes readers;
    # safety requests hold separate references until their graph work is done.
    this.allocations.freeAllTracked()
    backingPtr := this.allocations.target
    backing alc.Allocator
    unsafe: backing = *backingPtr ..
    unsafe: this.allocations.destroy() ..
    backing.free(this.allocations)
    backing.free(this)
..

# The active generation may still back compiler globals when the LSP session
# ends. Drop tracking metadata and leave its blocks for process teardown.
pub LspGeneration.abandon() void:
    previousReferences := this.references.fetchSubAcqRel(1)
    if previousReferences > 1:
        ret
    ..
    backingPtr := this.allocations.target
    backing alc.Allocator
    unsafe: backing = *backingPtr ..
    unsafe: this.allocations.destroy() ..
    backing.free(this.allocations)
    backing.free(this)
..

destr LspAnalysisRequest.free() void:
    this.uri.free()
    this.path.free()
    this.text.free()
..

newLspAnalysisRequest(uri str, path str, text str, version i64) !$LspAnalysisRequest:
    ownedUri := try strings.copy(uri)
    onerror ownedUri.free()
    ownedPath := try strings.copy(path)
    onerror ownedPath.free()
    ownedText := try strings.copy(text)
    onerror ownedText.free()
    ret LspAnalysisRequest(uri=move ownedUri, path=move ownedPath, text=move ownedText, version=version)
..

LspCompletionRequest(
    idJson str
    uri str
    version i64
    line u64
    character u64
    cancelled bool
)

destr LspCompletionRequest.free() void:
    this.idJson.free()
    this.uri.free()
..

freeLspCompletionRequest(request $LspCompletionRequest) void:
    request.free()
..

pub LspAnalysisState(
    lock adsl.AdaptiveSpinLock
    astLock rwlock.ReadWriteLock
    cachedFile fctx.FileCtx*
    cachedGeneration LspGeneration*
    cachedVersion i64
    hoverDecls hm.HashMap[dclr.Decl*]
    completionDecls dclr.DeclArray
    completionRequests ls.List[LspCompletionRequest]
    wake wake.Wake
    pending LspAnalysisRequest
    hasPending bool
    stopping bool
    activeController abort.Controller
    activeUri str
    analysisPhase str
    safetyWake wake.Wake
    pendingSafety LspSafetyRequest
    hasPendingSafety bool
)

pub LspConnection(
    client websocket.Client*
    sendLock adsl.AdaptiveSpinLock*
    analysis LspAnalysisState*
    documents LspDocumentStore*
    debugAllocator debug_alloc.DebugAllocator*
)

LspWorkerSet(
    state LspAnalysisState*
    analysisWorker thread.Thread
    hasAnalysisWorker bool
    safetyWorker thread.Thread
    hasSafetyWorker bool
)

LspSession(
    client websocket.Client
    documents LspDocumentStore
    analysisState $LspAnalysisState*
    allocator alc.Allocator
)

LspRuntime(
    pool thread_pool.ThreadPool
    debugAllocator debug_alloc.DebugAllocator*
)

pub LspAnalysisTask(
    flags options.CompilerFlags
    analyze fn(options.CompilerFlags, abort.Signal, str, str, str, i64, LspConnection*) !u32
    state LspAnalysisState*
    connection LspConnection*
    exec executor.Executor
    allocator alc.Allocator
)

pub LspSafetyTask(
    state LspAnalysisState*
    connection LspConnection*
    failure error
    allocator alc.Allocator
)

lspSafetyWorkerRun(task LspSafetyTask*) !bool:
    ctx = context.new(task.allocator, executor.singleThread())
    loop true:
        task.state.lock.lock()
        loop not task.state.hasPendingSafety && not task.state.stopping:
            task.state.lock.unlock()
            waited bool, waitError error = task.state.safetyWake.wait()
            if waitError.nok():
                task.state.lock.lock()
                task.state.stopping = true
                break
            ..
            task.state.lock.lock()
        ..
        if task.state.stopping && not task.state.hasPendingSafety:
            task.state.lock.unlock()
            break
        ..
        request := takePendingLspSafetyRequest(task.state)
        task.state.pendingSafety = mem.zeroValue[LspSafetyRequest]()
        task.state.hasPendingSafety = false
        task.state.lock.unlock()
        onerror request.free()

        candidate str = ""
        hasDiagnostics bool = false
        safetyErr error = errors.ok()
        cacheHit bool = false
        cacheFailed bool = false
        cacheCandidate, probeError := safety_cache.startProbe(request.path, compiler_version.VERSION, request.strictChecking, request.config)
        if probeError.ok():
            candidateResult, candidateError := cacheCandidate.awaitCandidate()
            if candidateError.ok():
                candidate = move candidateResult
                onerror candidate.free()
                validatedCacheResult, validationError := safety_cache.validate(candidate, request.files, request.config)
                if validationError.ok() && validatedCacheResult.hit:
                    cacheHit = true
                    cacheFailed = validatedCacheResult.failed
                    if cacheFailed:
                        safetyErr = errors.failure("ownership safety checking failed")
                    ..
                    hasDiagnostics = validatedCacheResult.diagnostics.countBytes() > 0
                ..
                if validationError.ok():
                    safety_cache.freeResult(addrof validatedCacheResult)
                ..
            else:
                candidateResult.free()
                candidate = try strings.alloc(0)
            ..
        else:
            candidate = try strings.alloc(0)
        ..
        candidate.free()
        if not cacheHit:
            safetyOutcome := try pipe.checkSafetyFilesGraphResult(request.files, request.strictChecking, true)
            safetyErr = safetyOutcome.failure
            hasDiagnostics = safetyOutcome.diagnostics.countBytes() > 0
            storedDiagnostics, diagnosticsCopyError := strings.copy(safetyOutcome.diagnostics)
            if diagnosticsCopyError.nok():
                safetyOutcome.free()
                throw diagnosticsCopyError
            ..
            safetyOutcome.free()
            cacheStoreError := safety_cache.store(request.path, compiler_version.VERSION, request.strictChecking, safetyErr.nok(), storedDiagnostics, request.files, request.config)
            storedDiagnostics.free()
            if cacheStoreError.nok():
                cacheStoreError = errors.ok()
            ..
        ..
        task.state.lock.lock()
        rootCurrent bool = false
        if task.connection.documents.documents.contains(request.uri):
            currentRoot, currentError := task.connection.documents.documents.get(request.uri)
            rootCurrent = currentError.ok() && currentRoot.version == request.version
        ..
        task.state.lock.unlock()
        if rootCurrent && (hasDiagnostics || cacheHit && cacheFailed):
            if cacheHit && cacheFailed:
                rootFile := try request.files.get(0)
                try rootFile.addFrontendDiagnostic("SAFETY", "ownership safety checking failed", "", 1, org.FilePos(line=0, column=0))
            ..
            # Safety output is retained in the checker for open files; publish each
            # checked editor document after the pass, guarded by its current version.
            for i := 0 to request.files.count():
                file := try request.files.get(i)
                try publishDiagnosticsForFile(task.connection, file)
            ..
        ..
        if task.connection.debugAllocator != none:
            safetyDetail str = ""
            if safetyErr.nok():
                safetyDetail = safetyErr.message()
            ..
            sampleError := printLspAllocatorSample(task.connection.debugAllocator, cast.itou(request.version), "safety", safetyDetail, safetyErr, task.connection.sendLock)
            sampleError = errors.ok()
        ..
        request.free()
        request = mem.zeroValue[LspSafetyRequest]()
    ..
    ret true
..

lspSafetyWorkerEntry(task LspSafetyTask*) u64:
    ctx = context.new(task.allocator, executor.singleThread())
    result bool, runError error = lspSafetyWorkerRun(task)
    if runError.nok():
        task.failure = runError
    ..
    ret 0
..

lspAnalysisWorkerEntry(task LspAnalysisTask*) u64:
    ctx = context.new(task.allocator, task.exec)
    analysisNumber u64 = 0
    loop true:
        task.state.lock.lock()
        loop not task.state.hasPending && task.state.completionRequests.count() == 0 && not task.state.stopping:
            task.state.lock.unlock()
            waited bool, waitError error = task.state.wake.wait()
            if waitError.nok():
                task.state.lock.lock()
                task.state.stopping = true
                break
            ..
            task.state.lock.lock()
        ..
        if task.state.stopping && not task.state.hasPending:
            task.state.lock.unlock()
            break
        ..
        if completionReady(task.state):
            completion, popError := task.state.completionRequests.popLeft()
            task.state.lock.unlock()
            if popError.ok():
                defer completion.free()
                if not completion.cancelled:
                    responseError := sendCompletionAtCursor(task.connection, completion.idJson, completion.uri, completion.version, completion.line, completion.character)
                    if responseError.nok():
                        fallbackError := sendRpcError(task.connection, completion.idJson, -32603, "Completion failed")
                    ..
                ..
            ..
            continue
        ..
        request := takePendingLspAnalysisRequest(task.state)
        task.state.pending = mem.zeroValue[LspAnalysisRequest]()
        task.state.hasPending = false
        defer request.free()
        controller, controllerError := abort.new()
        if controllerError.nok():
            task.state.lock.unlock()
            continue
        ..
        task.state.activeController = move controller
        activeUri, activeUriError := strings.copy(request.uri)
        if activeUriError.nok():
            failedController abort.Controller
            unsafe:
                failedController = move task.state.activeController
            ..
            task.state.activeController = abort.Controller(state=none)
            task.state.lock.unlock()
            failedController.close()
            continue
        ..
        task.state.activeUri = move activeUri
        task.state.analysisPhase = "starting"
        task.state.lock.unlock()

        result u32, analysisError error = task.analyze(task.flags, task.state.activeController.signal(), request.path, request.text, request.uri, request.version, task.connection)
        task.state.lock.lock()
        completedController abort.Controller
        unsafe:
            completedController = move task.state.activeController
        ..
        task.state.activeController = abort.Controller(state=none)
        task.state.activeUri.free()
        task.state.activeUri = ""
        task.state.lock.unlock()
        completedController.close()
        analysisNumber = analysisNumber + 1
        if task.connection.debugAllocator != none:
            phase str = "analysis"
            failureDetail str = ""
            if analysisError.nok():
                phase = "analysis-error"
                task.state.lock.lock()
                failureDetail = task.state.analysisPhase
                task.state.lock.unlock()
            ..
            sampleError := printLspAllocatorSample(task.connection.debugAllocator, analysisNumber, phase, failureDetail, analysisError, task.connection.sendLock)
            sampleError = errors.ok()
        ..
    ..
    ret 0
..

destr LspDocument.free() void:
    this.path.free()
    this.text.free()
..

newLspDocument(path str, text str, version i64) !$LspDocument:
    ownedPath := try strings.copy(path)
    onerror ownedPath.free()
    ownedText := try strings.copy(text)
    onerror ownedText.free()
    ret LspDocument(path=move ownedPath, text=move ownedText, version=version)
..

storeLspDocument(documents hm.HashMap[LspDocument]*, uri str, document $LspDocument) !bool:
    try documents.set(uri, move document)
    ret true
..

storeLspPathUri(pathToUri hm.HashMap[str]*, path str, uri $str) !bool:
    try pathToUri.set(path, move uri)
    ret true
..

notifyLspAnalysis(wakeSignal wake.Wake*) !bool:
    try wakeSignal.notify()
    ret true
..

freeLspDocument(document $LspDocument) void:
    document.free()
..

freeLspUri(uri $str) void:
    uri.free()
..

newLspDocumentStore() !$LspDocumentStore:
    documents := try hm.new[LspDocument](16, freeLspDocument)
    pathToUri, pathMapError := hm.new[str](16, freeLspUri)
    if pathMapError.nok():
        documents.free()
        throw pathMapError
    ..
    ret LspDocumentStore(documents=move documents, pathToUri=move pathToUri)
..

newLspAnalysisState() !$LspAnalysisState*:
    completionRequests := try ls.new[LspCompletionRequest](ctx.alloc, freeLspCompletionRequest)
    onerror completionRequests.free()
    signal := try wake.new(wake.semaphore())
    safetySignal, safetyWakeError := wake.new(wake.semaphore())
    if safetyWakeError.nok():
        signalFreeError := signal.free()
        signalFreeError = signalFreeError
        throw safetyWakeError
    ..
    hoverDecls, hoverMapError := hm.new[dclr.Decl*](32, none)
    if hoverMapError.nok():
        signalFreeError := signal.free()
        safetySignalFreeError := safetySignal.free()
        signalFreeError = signalFreeError
        safetySignalFreeError = safetySignalFreeError
        throw hoverMapError
    ..
    value := LspAnalysisState(
        lock=adsl.new(),
        astLock=rwlock.new(),
        cachedFile=none,
        cachedGeneration=none,
        cachedVersion=0,
        hoverDecls=move hoverDecls,
        completionDecls=dclr.emptyDeclArray(),
        completionRequests=move completionRequests,
        wake=move signal,
        pending=mem.zeroValue[LspAnalysisRequest](),
        hasPending=false,
        stopping=false,
        activeController=abort.Controller(state=none),
        activeUri="",
        analysisPhase="idle",
        safetyWake=move safetySignal,
        pendingSafety=mem.zeroValue[LspSafetyRequest](),
        hasPendingSafety=false,
    )
    state, allocationError := ctx.alloc.allocT[LspAnalysisState](1)
    if allocationError.nok():
        try value.free()
        throw allocationError
    ..
    unsafe:
        *state = move value
    ..
    ret state
..

freeLspAnalysisState(state LspAnalysisState*) !void:
    try state.free()
    ctx.alloc.free(state)
..

takePendingLspAnalysisRequest(state LspAnalysisState*) $LspAnalysisRequest:
    unsafe: ret move state.pending ..
..

takePendingLspSafetyRequest(state LspAnalysisState*) $LspSafetyRequest:
    unsafe: ret move state.pendingSafety ..
..

destr LspAnalysisState.free() !void:
    this.completionRequests.free()
    if this.hasPending:
        this.pending.free()
        this.hasPending = false
    ..
    if this.hasPendingSafety:
        this.pendingSafety.free()
        this.hasPendingSafety = false
    ..
    this.activeUri = ""
    if this.cachedGeneration != none:
        # These index blocks share the cached generation allocator. Leave them
        # with the generation at shutdown; compiler globals may still borrow
        # that allocator until the analysis worker exits.
        this.hoverDecls = mem.zeroValue[hm.HashMap[dclr.Decl*]]()
        this.completionDecls = dclr.emptyDeclArray()
        this.cachedGeneration.abandon()
        this.cachedGeneration = none
    else:
        this.hoverDecls.free()
        if this.completionDecls.data != none:
            ctx.alloc.free(this.completionDecls.data)
        ..
        this.completionDecls = dclr.emptyDeclArray()
    ..
    try this.wake.free()
    try this.safetyWake.free()
..

destr LspDocumentStore.free() void:
    this.documents.free()
    this.pathToUri.free()
..

LspConnection.sendText(message str) !void:
    this.sendLock.lock()
    defer this.sendLock.unlock()
    try this.client.sendText(message)
..

sendRpcResult(connection LspConnection*, idJson str, resultJson str) !void:
    output := try builder.newWithCapacity(idJson.countBytes() + resultJson.countBytes() + 40)
    defer output.free()
    try output.appendBorrowed("{\"jsonrpc\":\"2.0\",\"id\":")
    try output.appendBorrowed(idJson)
    try output.appendBorrowed(",\"result\":")
    try output.appendBorrowed(resultJson)
    try output.appendBorrowed("}")
    payload := try output.build()
    defer payload.free()
    try connection.sendText(payload)
..

initializeResultJson() !$str:
    result := try json {
        capabilities: {
            textDocumentSync: {openClose: true, change: 1},
            hoverProvider: true,
            definitionProvider: true,
            completionProvider: {resolveProvider: false, triggerCharacters: ["."]},
            documentSymbolProvider: true,
        },
    }
    defer result.free()
    ret try result.serializeToJson()
..

sendRpcError(connection LspConnection*, idJson str, code i64, message str) !void:
    errorValue := try json {code: js.numberInt(code), message: try js.string(message)}
    defer errorValue.free()
    errorJson := try errorValue.serializeToJson()
    defer errorJson.free()
    output := try builder.newWithCapacity(idJson.countBytes() + errorJson.countBytes() + 36)
    defer output.free()
    try output.appendBorrowed("{\"jsonrpc\":\"2.0\",\"id\":")
    try output.appendBorrowed(idJson)
    try output.appendBorrowed(",\"error\":")
    try output.appendBorrowed(errorJson)
    try output.appendBorrowed("}")
    payload := try output.build()
    defer payload.free()
    try connection.sendText(payload)
..

publishEmptyDiagnostics(connection LspConnection*, uriValue js.Value) !void:
    uriJson := try uriValue.serializeToJson()
    defer uriJson.free()
    output := try builder.newWithCapacity(uriJson.countBytes() + 120)
    defer output.free()
    try output.appendBorrowed("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":")
    try output.appendBorrowed(uriJson)
    try output.appendBorrowed(",\"diagnostics\":[]}}")
    payload := try output.build()
    defer payload.free()
    try connection.sendText(payload)
..

publishEmptyDiagnosticsAtVersion(connection LspConnection*, uri str, version i64) !void:
    params := try js.object()
    defer params.free()
    paramsObject := try params.asObject()
    try paramsObject.setString("uri", uri)
    try paramsObject.setInt("version", version)
    try paramsObject.set("diagnostics", try js.array())
    paramsJson := try params.serializeToJson()
    defer paramsJson.free()
    output := try builder.newWithCapacity(paramsJson.countBytes() + 80)
    defer output.free()
    try output.appendBorrowed("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":")
    try output.appendBorrowed(paramsJson)
    try output.appendBorrowed("}")
    payload := try output.build()
    defer payload.free()
    try connection.sendText(payload)
..

pub publishFrontendDiagnostics(connection LspConnection*, uri str, version i64, file fctx.FileCtx*) !void:
    connection.analysis.lock.lock()
    if not connection.documents.documents.contains(uri):
        connection.analysis.lock.unlock()
        ret
    ..
    currentDocument, documentError := connection.documents.documents.get(uri)
    if documentError.nok() || currentDocument.version != version:
        connection.analysis.lock.unlock()
        ret
    ..
    connection.analysis.lock.unlock()
    diagnosticArray := try js.array()
    defer diagnosticArray.free()
    diagnostics := try diagnosticArray.asArray()
    for i := 0 to file.frontendDiagnostics.count():
        sourceDiagnostic := try file.frontendDiagnostics.get(i)
        diagnostic := try json {
            source: "Magma",
            code: try js.string(sourceDiagnostic.code),
            message: try js.string(sourceDiagnostic.message),
            severity: js.numberInt(cast.utoi(cast.u8to64(sourceDiagnostic.severity))),
            range: {
                start: {
                    line: js.numberInt(cast.utoi(cast.u32to64(sourceDiagnostic.position.line))),
                    character: js.numberInt(cast.utoi(cast.u32to64(sourceDiagnostic.position.column))),
                },
                end: {
                    line: js.numberInt(cast.utoi(cast.u32to64(sourceDiagnostic.position.line))),
                    character: js.numberInt(cast.utoi(cast.u32to64(sourceDiagnostic.position.column))),
                },
            },
        }
        try diagnostics.append(move diagnostic)
    ..
    uriValue := try js.string(uri)
    defer uriValue.free()
    uriJson := try uriValue.serializeToJson()
    defer uriJson.free()
    versionValue := js.numberInt(version)
    defer versionValue.free()
    versionJson := try versionValue.serializeToJson()
    defer versionJson.free()
    diagnosticsJson := try diagnosticArray.serializeToJson()
    defer diagnosticsJson.free()
    params := try builder.newWithCapacity(uriJson.countBytes() + versionJson.countBytes() + diagnosticsJson.countBytes() + 48)
    defer params.free()
    try params.appendBorrowed("{\"uri\":")
    try params.appendBorrowed(uriJson)
    try params.appendBorrowed(",\"version\":")
    try params.appendBorrowed(versionJson)
    try params.appendBorrowed(",\"diagnostics\":")
    try params.appendBorrowed(diagnosticsJson)
    try params.appendBorrowed("}")
    paramsJson := try params.build()
    defer paramsJson.free()
    output := try builder.newWithCapacity(paramsJson.countBytes() + 80)
    defer output.free()
    try output.appendBorrowed("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":")
    try output.appendBorrowed(paramsJson)
    try output.appendBorrowed("}")
    payload := try output.build()
    defer payload.free()
    try connection.sendText(payload)
..

pub publishDiagnosticsForFile(connection LspConnection*, file fctx.FileCtx*) !void:
    connection.analysis.lock.lock()
    onerror connection.analysis.lock.unlock()
    if not connection.documents.pathToUri.contains(file.path):
        connection.analysis.lock.unlock()
        ret
    ..
    uri, uriError := connection.documents.pathToUri.get(file.path)
    if uriError.nok():
        connection.analysis.lock.unlock()
        ret
    ..
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok() || not strings.compare(document.text, file.content):
        connection.analysis.lock.unlock()
        ret
    ..
    ownedUri, uriCopyError := strings.copy(uri)
    if uriCopyError.nok():
        connection.analysis.lock.unlock()
        throw uriCopyError
    ..
    version := document.version
    connection.analysis.lock.unlock()
    defer ownedUri.free()
    try publishFrontendDiagnostics(connection, ownedUri, version, file)
..

pub publishFrontendDiagnosticsCallback(providerContext ptr, file fctx.FileCtx*) !void:
    connection := cast.reinterpret[LspConnection](providerContext)
    try publishDiagnosticsForFile(connection, file)
..

tryExpressionNode(node nt.Node*) !nt.Expr*:
    ret try node.implBorrow[nt.Expr]()
..

pub cacheLspAst(connection LspConnection*, file fctx.FileCtx*, version i64, generation LspGeneration*) !void:
    cachedFile fctx.FileCtx* = try ctx.alloc.allocT[fctx.FileCtx](1)
    unsafe:
        *cachedFile = *file
    ..
    cachedPath, pathCopyError := strings.copy(file.path)
    if pathCopyError.nok():
        ctx.alloc.free(cachedFile)
        throw pathCopyError
    ..
    unsafe:
        cachedFile.path = move cachedPath
    ..
    hoverDecls, hoverMapError := hm.new[dclr.Decl*](32, none)
    if hoverMapError.nok():
        unsafe:
            cachedFile.path.free()
        ..
        ctx.alloc.free(cachedFile)
        throw hoverMapError
    ..
    completionDecls := dclr.emptyDeclArray()
    completionSeen, completionMapError := hm.new[bool](64, none)
    if completionMapError.nok():
        hoverDecls.free()
        unsafe:
            cachedFile.path.free()
        ..
        ctx.alloc.free(cachedFile)
        throw completionMapError
    ..
    onerror:
        hoverDecls.free()
        completionSeen.free()
        if completionDecls.data != none:
            ctx.alloc.free(completionDecls.data)
        ..
        unsafe:
            cachedFile.path.free()
        ..
        ctx.alloc.free(cachedFile)
    ..
    sampleLspAnalysisStage(connection, version, "cache-completion-index-start")
    if cachedFile.module != none:
        for i := 0 to cachedFile.module.decls.count():
            declaration := try cachedFile.module.decls.get(i)
            if declaration.owner.scope == 0:
                try addCompletionDecl(addrof completionDecls, addrof completionSeen, cachedFile.module, declaration)
            ..
        ..
    ..
    sampleLspAnalysisStage(connection, version, "cache-completion-index-done")
    sampleLspAnalysisStage(connection, version, "cache-hover-index-start")
    for i := 0 to cachedFile.astNodes.count():
        node := try cachedFile.astNodes.get(i)
        expression, expressionError := tryExpressionNode(node)
        if expressionError.nok():
            continue
        ..
        resolution := resolveHoverExpression(expression)
        if resolution.declaration != none:
            try addCompletionDecl(addrof completionDecls, addrof completionSeen, cachedFile.module, resolution.declaration)
            key := try hoverPositionKey(resolution.position)
            insertError := hoverDecls.set(key, move resolution.declaration)
            key.free()
            if insertError.nok():
                throw insertError
            ..
        ..
    ..
    sampleLspAnalysisStage(connection, version, "cache-hover-index-done")
    sampleLspAnalysisStage(connection, version, "cache-seen-free-start")
    completionSeen.free()
    sampleLspAnalysisStage(connection, version, "cache-seen-free-done")
    sampleLspAnalysisStage(connection, version, "cache-write-lock-start")
    connection.analysis.astLock.writeLock()
    sampleLspAnalysisStage(connection, version, "cache-write-lock-acquired")
    oldHoverDecls hm.HashMap[dclr.Decl*]
    oldCompletionDecls dclr.DeclArray
    oldGeneration LspGeneration*
    sampleLspAnalysisStage(connection, version, "cache-retain-start")
    generation.retain()
    sampleLspAnalysisStage(connection, version, "cache-retain-done")
    unsafe:
        oldGeneration = connection.analysis.cachedGeneration
        connection.analysis.cachedFile = cachedFile
        connection.analysis.cachedGeneration = generation
        connection.analysis.cachedVersion = version
        oldHoverDecls = move connection.analysis.hoverDecls
        connection.analysis.hoverDecls = move hoverDecls
        oldCompletionDecls = move connection.analysis.completionDecls
        connection.analysis.completionDecls = move completionDecls
    ..
    sampleLspAnalysisStage(connection, version, "cache-swap-done")
    connection.analysis.astLock.writeUnlock()
    # The declaration pointers belong to the old generation, but the map
    # backing storage uses the current allocator and must be freed here.
    oldHoverDecls.free()
    oldCompletionDecls = dclr.emptyDeclArray()
    if oldGeneration != none:
        oldGeneration.release()
    ..
..

pub queueLspSafety(connection LspConnection*, rootPath str, uri str, version i64, retainedRoot fctx.FileCtx*, files fctx.FileArray, strictChecking bool, config safety_cache.Config, generation LspGeneration*) !void:
    copiedFiles := fctx.emptyFileArray()
    onerror copiedFiles.free(ctx.alloc)
    for i := 0 to files.count():
        file := try files.get(i)
        if strings.compare(file.path, rootPath):
            file = retainedRoot
        ..
        try copiedFiles.pushRight(ctx.alloc, file)
    ..
    request := LspSafetyRequest(
        uri=try strings.copy(uri),
        path=try strings.copy(rootPath),
        version=version,
        files=move copiedFiles,
        generation=generation,
        allocator=ctx.alloc,
        strictChecking=strictChecking,
        config=safety_cache.Config(
            cwd=try strings.copy(config.cwd),
            targetTriple=try strings.copy(config.targetTriple),
            moddingFeature=config.moddingFeature,
            naked=config.naked,
            safetyFeaturesEnabled=config.safetyFeaturesEnabled,
            cacheEnabled=config.cacheEnabled,
        ),
    )
    generation.retain()
    connection.analysis.lock.lock()
    onerror connection.analysis.lock.unlock()
    if connection.analysis.stopping:
        connection.analysis.lock.unlock()
        request.free()
        ret
    ..
    unsafe:
        if connection.analysis.hasPendingSafety:
            connection.analysis.pendingSafety.free()
        ..
        connection.analysis.pendingSafety = move request
        connection.analysis.hasPendingSafety = true
    ..
    try connection.analysis.safetyWake.notify()
    connection.analysis.lock.unlock()
..

invalidateCachedAstForPath(connection LspConnection*, sourcePath str) void:
    connection.analysis.astLock.writeLock()
    if connection.analysis.cachedFile != none && strings.compare(connection.analysis.cachedFile.path, sourcePath):
        connection.analysis.cachedVersion = -1
    ..
    connection.analysis.astLock.writeUnlock()
..

keywordHoverText(repr str) str:
    if repr == "mod": ret "`mod name` declares the source file's module and must be its first line." ..
    if repr == "use": ret "`use \"path\" as alias` imports a module under a local alias." ..
    if repr == "pub": ret "`pub` exports the following declaration or imported namespace." ..
    if repr == "global": ret "`global` gives a top-level variable process-wide storage." ..
    if repr == "ret": ret "`ret expression` returns from the current function." ..
    if repr == "throw": ret "`throw expression` returns a failing error from a throwing function." ..
    if repr == "try": ret "`try expression` propagates an error from a throwing call." ..
    if repr == "if": ret "`if condition:` begins a conditional block, closed by `..`." ..
    if repr == "elif": ret "`elif condition:` adds a branch to the current conditional chain." ..
    if repr == "else": ret "`else:` adds the fallback branch to the current conditional." ..
    if repr == "loop": ret "`loop condition:` repeats while its condition is true." ..
    if repr == "for": ret "`for index := start to bound:` iterates to an exclusive upper bound." ..
    if repr == "defer": ret "`defer expression` runs cleanup when the current scope exits." ..
    if repr == "unsafe": ret "`unsafe:` marks operations whose validity the compiler cannot prove." ..
    if repr == "move": ret "`move value` transfers ownership from a named place." ..
    if repr == "this": ret "`this` is the receiver available inside a method." ..
    if repr == "none": ret "`none` is the null-like value for pointers and function pointers." ..
    if repr == "true" || repr == "false": ret "Boolean literal." ..
    ret ""
..

findKeywordHover(file fctx.FileCtx*, line u64, character u64) !$str:
    for i := 0 to file.tokens.count():
        token := try file.tokens.get(i)
        if cast.u32to64(token.pos.line) != line:
            continue
        ..
        start := cast.u32to64(token.pos.column)
        width := token.repr.countBytes()
        if character < start || character > start + width:
            continue
        ..
        if token.kwType != tkt.KwType.NONE || token.repr == "move" || token.repr == "this":
            hover := keywordHoverText(token.repr)
            if hover != "":
                ret try strings.copy(hover)
            ..
        ..
    ..
    ret try strings.alloc(0)
..

resolveHoverExpression(expression nt.Expr*) HoverResolution:
    local := nt.loadExpressionNode(expression)
    match local as value:
    case nt.Expr.Named:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    case nt.Expr.EnumVariant:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    case nt.Expr.DirectCall:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    case nt.Expr.TemplatedDirectCall:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    case nt.Expr.InferredStructConstructor:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    case nt.Expr.VarDef:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    case nt.Expr.VarDefAssign:
        ret HoverResolution(declaration=value.decl, position=value.sourcePos)
    else:
        ret HoverResolution(declaration=none, position=org.FilePos(line=0, column=0))
    ..
..

hoverPositionKey(position org.FilePos) !$str:
    line := try strconv.formatUint(cast.u32to64(position.line))
    defer line.free()
    column := try strconv.formatUint(cast.u32to64(position.column))
    defer column.free()
    key := try strings.concat(line, ":")
    defer key.free()
    ret try strings.concat(key, column)
..

declarationKindName(declaration dclr.Decl*) str:
    match declaration.kind as kind:
    case dclr.DeclKind.Module:
        ret "module"
    case dclr.DeclKind.Variable:
        ret "variable"
    case dclr.DeclKind.Argument:
        ret "parameter"
    case dclr.DeclKind.Function:
        ret "function"
    case dclr.DeclKind.Field:
        ret "field"
    case dclr.DeclKind.Struct:
        ret "struct"
    case dclr.DeclKind.Alias:
        ret "type alias"
    case dclr.DeclKind.Union:
        ret "union"
    case dclr.DeclKind.Enum:
        ret "enum"
    case dclr.DeclKind.Proto:
        ret "protocol"
    case dclr.DeclKind.UnionVariant:
        ret "union variant"
    case dclr.DeclKind.EnumVariant:
        ret "enum variant"
    case dclr.DeclKind.TypeParameter:
        ret "type parameter"
    ..
    ret "declaration"
..


addCompletionDecl(declarations dclr.DeclArray*, seen hm.HashMap[bool]*, module dclr.Module*, declaration dclr.Decl*) !void:
    if declaration == none || declaration.module != module || declaration.isImplicitContext || declaration.methodOwnerType != none:
        ret
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Field:
        ret
    case dclr.DeclKind.EnumVariant:
        ret
    case dclr.DeclKind.UnionVariant:
        ret
    else:
    ..
    name := dclr.declarationName(declaration)
    if name == "" || name == "?":
        ret
    ..
    dot, dotError := strings.findByte(name, 46)
    if dotError.ok() || seen.contains(name):
        ret
    ..
    try seen.set(name, true)
    try declarations.pushRight(ctx.alloc, declaration)
..

appendHoverType(output builder.Builder*, value nt.Type*, depth u64) !void:
    if value == none:
        try output.appendBorrowed("<unknown>")
        ret
    ..
    if depth > 16:
        try output.appendBorrowed("…")
        ret
    ..
    match value as typeValue:
    case nt.Type.Named:
        if typeValue.name == none:
            try output.appendBorrowed("<unresolved>")
        else:
            match nt.loadNameNode(typeValue.name) as name:
            case nt.Name.Simple:
                try output.appendBorrowed(name.name)
            case nt.Name.Composite:
                for i := 0 to name.names.count():
                    if i != 0: try output.appendBorrowed(".") ..
                    try output.appendBorrowed(try name.names.get(i))
                ..
            ..
        ..
    case nt.Type.Pointer:
        try appendHoverType(output, typeValue.toType, depth + 1)
        try output.appendBorrowed("*")
    case nt.Type.Slice:
        try appendHoverType(output, typeValue.ofType, depth + 1)
        try output.appendBorrowed("[]")
    case nt.Type.Owned:
        try output.appendBorrowed("$")
        try appendHoverType(output, typeValue.ofType, depth + 1)
    case nt.Type.Throwing:
        try output.appendBorrowed("!")
        try appendHoverType(output, typeValue.ofType, depth + 1)
    case nt.Type.Templated:
        try appendHoverType(output, typeValue.owner, depth + 1)
        try output.appendBorrowed("[")
        for i := 0 to typeValue.args.count():
            if i != 0: try output.appendBorrowed(", ") ..
            try appendHoverType(output, try typeValue.args.get(i), depth + 1)
        ..
        try output.appendBorrowed("]")
    case nt.Type.Function:
        if typeValue.noContext: try output.appendBorrowed("noctx ") ..
        try output.appendBorrowed("fn(")
        for i := 0 to typeValue.args.count():
            if i != 0: try output.appendBorrowed(", ") ..
            try appendHoverType(output, try typeValue.args.get(i), depth + 1)
        ..
        try output.appendBorrowed(") -> ")
        try appendHoverType(output, typeValue.returnType, depth + 1)
    case nt.Type.CompilerKnown:
        try output.appendBorrowed("compiler_known(")
        try output.appendBorrowed(typeValue.name)
        try output.appendBorrowed(")")
    case nt.Type.IntAny:
        try output.appendBorrowed("intAny")
    case nt.Type.FloatAny:
        try output.appendBorrowed("floatAny")
    case nt.Type.Void:
        try output.appendBorrowed("void")
    ..
..

semanticHover(declaration dclr.Decl*) !$str:
    output := try builder.new()
    defer output.free()
    try output.appendBorrowed("**")
    try output.appendBorrowed(declarationKindName(declaration))
    try output.appendBorrowed("** `")
    try output.appendBorrowed(dclr.declarationName(declaration))
    try output.appendBorrowed("`")
    if declaration.declType != none:
        try output.appendBorrowed("\n\nType: `")
        try appendHoverType(addrof output, declaration.declType, 0)
        try output.appendBorrowed("`")
    ..
    if declaration.module != none:
        try output.appendBorrowed("\n\nDefined in `")
        try output.appendBorrowed(declaration.module.path)
        try output.appendBorrowed("`.")
    ..
    ret try output.build()
..

declarationAtCursor(file fctx.FileCtx*, hoverDecls hm.HashMap[dclr.Decl*], line u64, character u64) !dclr.Decl*:
    position org.FilePos
    found bool = false
    for i := 0 to file.tokens.count():
        token := try file.tokens.get(i)
        if cast.u32to64(token.pos.line) != line:
            continue
        ..
        start := cast.u32to64(token.pos.column)
        width := token.repr.countBytes()
        if character < start || character > start + width:
            continue
        ..
        position = token.pos
        found = true
        break
    ..
    if not found:
        ret none
    ..
    key := try hoverPositionKey(position)
    defer key.free()
    if not hoverDecls.contains(key):
        ret none
    ..
    ret try hoverDecls.get(key)
..

findSemanticHover(file fctx.FileCtx*, hoverDecls hm.HashMap[dclr.Decl*], line u64, character u64) !$str:
    declaration, declarationError := declarationAtCursor(file, hoverDecls, line, character)
    if declarationError.nok() || declaration == none:
        ret try strings.alloc(0)
    ..
    ret try semanticHover(declaration)
..

documentHover(connection LspConnection*, uri str, line u64, character u64) !$str:
    connection.analysis.lock.lock()
    if not connection.documents.documents.contains(uri):
        connection.analysis.lock.unlock()
        ret try strings.alloc(0)
    ..
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok():
        connection.analysis.lock.unlock()
        ret try strings.alloc(0)
    ..
    snapshotPath, snapshotPathError := strings.copy(document.path)
    if snapshotPathError.nok():
        connection.analysis.lock.unlock()
        throw snapshotPathError
    ..
    snapshotVersion := document.version
    connection.analysis.lock.unlock()

    connection.analysis.astLock.readLock()
    cachedFile := connection.analysis.cachedFile
    cachedVersion := connection.analysis.cachedVersion
    if cachedFile == none || cachedVersion != snapshotVersion || not strings.compare(cachedFile.path, snapshotPath):
        connection.analysis.astLock.readUnlock()
        snapshotPath.free()
        ret try strings.alloc(0)
    ..
    hover, hoverError := findKeywordHover(cachedFile, line, character)
    if hoverError.nok():
        connection.analysis.astLock.readUnlock()
        snapshotPath.free()
        throw hoverError
    ..
    onerror hover.free()
    if hover.countBytes() == 0:
        hoverResult, semanticHoverError := findSemanticHover(cachedFile, connection.analysis.hoverDecls, line, character)
        if semanticHoverError.nok():
            connection.analysis.astLock.readUnlock()
            snapshotPath.free()
            throw semanticHoverError
        ..
        hover.free()
        hover = move hoverResult
    ..
    connection.analysis.astLock.readUnlock()
    snapshotPath.free()
    ret move hover
..

sendDefinitionAtCursor(connection LspConnection*, idJson str, uri str, line u64, character u64) !void:
    connection.analysis.lock.lock()
    if not connection.documents.documents.contains(uri):
        connection.analysis.lock.unlock()
        try sendRpcResult(connection, idJson, "null")
        ret
    ..
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok():
        connection.analysis.lock.unlock()
        try sendRpcResult(connection, idJson, "null")
        ret
    ..
    snapshotPath, pathCopyError := strings.copy(document.path)
    if pathCopyError.nok():
        connection.analysis.lock.unlock()
        throw pathCopyError
    ..
    snapshotVersion := document.version
    connection.analysis.lock.unlock()
    defer snapshotPath.free()

    connection.analysis.astLock.readLock()
    cachedFile := connection.analysis.cachedFile
    if cachedFile == none || connection.analysis.cachedVersion != snapshotVersion || not strings.compare(cachedFile.path, snapshotPath):
        connection.analysis.astLock.readUnlock()
        try sendRpcResult(connection, idJson, "null")
        ret
    ..
    declaration, declarationError := declarationAtCursor(cachedFile, connection.analysis.hoverDecls, line, character)
    if declarationError.nok():
        connection.analysis.astLock.readUnlock()
        throw declarationError
    ..
    if declaration == none:
        connection.analysis.astLock.readUnlock()
        try sendRpcResult(connection, idJson, "null")
        ret
    ..
    resultJson, resultError := definitionResultJson(declaration)
    connection.analysis.astLock.readUnlock()
    if resultError.nok():
        throw resultError
    ..
    defer resultJson.free()
    try sendRpcResult(connection, idJson, resultJson)
..

sendHoverResult(connection LspConnection*, idJson str, hover str) !void:
    if hover.countBytes() == 0:
        try sendRpcResult(connection, idJson, "null")
        ret
    ..
    result := try json {
        contents: {
            kind: "markdown",
            value: try js.string(hover),
        },
    }
    defer result.free()
    resultJson := try result.serializeToJson()
    defer resultJson.free()
    try sendRpcResult(connection, idJson, resultJson)
..

uriHexDigit(value u8) u8:
    if value < 10: ret value + 48 ..
    ret value - 10 + 65
..

pathToFileUri(sourcePath str) !$str:
    output := try builder.newWithCapacity(sourcePath.countBytes() + 16)
    defer output.free()
    if sourcePath.countBytes() > 0 && strings.byteAt(sourcePath, 0) == 47:
        try output.appendBorrowed("file://")
    else:
        try output.appendBorrowed("file:///")
    ..
    source := strings.toPtr(sourcePath)
    unsafe:
        for i u64 = 0 to sourcePath.countBytes():
            byte := source[i]
            unreserved := (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte == 45 || byte == 46 || byte == 95 || byte == 126
            if unreserved || byte == 47 || byte == 58:
                try output.addByte(byte)
            else:
                try output.addByte(37)
                try output.addByte(uriHexDigit(byte >> 4))
                try output.addByte(uriHexDigit(byte & 15))
            ..
        ..
    ..
    ret try output.build()
..

definitionResultJson(declaration dclr.Decl*) !$str:
    if declaration == none || declaration.module == none:
        ret try strings.copy("null")
    ..
    uri := try pathToFileUri(declaration.module.path)
    defer uri.free()
    nameWidth := dclr.declarationName(declaration).countBytes()
    endColumn := cast.u32to64(declaration.sourcePos.column) + nameWidth
    result := try json {
        uri: try js.string(uri),
        range: {
            start: {
                line: js.numberInt(cast.utoi(cast.u32to64(declaration.sourcePos.line))),
                character: js.numberInt(cast.utoi(cast.u32to64(declaration.sourcePos.column))),
            },
            end: {
                line: js.numberInt(cast.utoi(cast.u32to64(declaration.sourcePos.line))),
                character: js.numberInt(cast.utoi(endColumn)),
            },
        },
    }
    defer result.free()
    resultJson := try result.serializeToJson()
    ret move resultJson
..

documentSymbolKind(declaration dclr.Decl*) i64:
    match declaration.kind as kind:
    case dclr.DeclKind.Module:
        ret 3
    case dclr.DeclKind.Variable:
        ret 13
    case dclr.DeclKind.Argument:
        ret 13
    case dclr.DeclKind.Function:
        ret 12
    case dclr.DeclKind.Field:
        ret 8
    case dclr.DeclKind.Struct:
        ret 23
    case dclr.DeclKind.Alias:
        ret 26
    case dclr.DeclKind.Union:
        ret 10
    case dclr.DeclKind.Enum:
        ret 10
    case dclr.DeclKind.Proto:
        ret 11
    case dclr.DeclKind.UnionVariant:
        ret 22
    case dclr.DeclKind.EnumVariant:
        ret 22
    case dclr.DeclKind.TypeParameter:
        ret 26
    ..
    ret 13
..

declarationRange(declaration dclr.Decl*) !$js.Value:
    position := declaration.sourcePos
    nameWidth := dclr.declarationName(declaration).countBytes()
    endColumn := cast.u32to64(position.column) + nameWidth
    ret try json {
        start: {
            line: js.numberInt(cast.utoi(cast.u32to64(position.line))),
            character: js.numberInt(cast.utoi(cast.u32to64(position.column))),
        },
        end: {
            line: js.numberInt(cast.utoi(cast.u32to64(position.line))),
            character: js.numberInt(cast.utoi(endColumn)),
        },
    }
..

documentSymbolValue(declaration dclr.Decl*) !$js.Value:
    symbol := try js.object()
    onerror symbol.free()
    symbolObject := try symbol.asObject()
    try symbolObject.setString("name", dclr.declarationName(declaration))
    try symbolObject.setInt("kind", documentSymbolKind(declaration))
    try symbolObject.setString("detail", declarationKindName(declaration))
    try symbolObject.set("range", try declarationRange(declaration))
    try symbolObject.set("selectionRange", try declarationRange(declaration))
    ret move symbol
..

documentSymbolsJson(file fctx.FileCtx*) !$str:
    symbolsValue := try js.array()
    onerror symbolsValue.free()
    symbols := try symbolsValue.asArray()
    if file.module != none:
        for i := 0 to file.module.decls.count():
            if symbols.count() >= 500:
                break
            ..
            declaration := try file.module.decls.get(i)
            if declaration.isImplicitContext || declaration.owner.scope != 0:
                continue
            ..
            symbol := try documentSymbolValue(declaration)
            try symbols.append(move symbol)
        ..
    ..
    serialized := try symbolsValue.serializeToJson()
    symbolsValue.free()
    ret move serialized
..

sendDocumentSymbols(connection LspConnection*, idJson str, uri str) !void:
    connection.analysis.lock.lock()
    if not connection.documents.documents.contains(uri):
        connection.analysis.lock.unlock()
        try sendRpcResult(connection, idJson, "[]")
        ret
    ..
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok():
        connection.analysis.lock.unlock()
        try sendRpcResult(connection, idJson, "[]")
        ret
    ..
    snapshotPath, pathCopyError := strings.copy(document.path)
    if pathCopyError.nok():
        connection.analysis.lock.unlock()
        throw pathCopyError
    ..
    snapshotVersion := document.version
    connection.analysis.lock.unlock()
    defer snapshotPath.free()
    connection.analysis.astLock.readLock()
    cachedFile := connection.analysis.cachedFile
    if cachedFile == none || connection.analysis.cachedVersion != snapshotVersion || not strings.compare(cachedFile.path, snapshotPath):
        connection.analysis.astLock.readUnlock()
        try sendRpcResult(connection, idJson, "[]")
        ret
    ..
    resultJson, resultError := documentSymbolsJson(cachedFile)
    connection.analysis.astLock.readUnlock()
    if resultError.nok():
        throw resultError
    ..
    defer resultJson.free()
    try sendRpcResult(connection, idJson, resultJson)
..

completionKind(declaration dclr.Decl*) i64:
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        ret 3
    case dclr.DeclKind.Field:
        ret 5
    case dclr.DeclKind.Variable:
        ret 6
    case dclr.DeclKind.Struct:
        ret 22
    case dclr.DeclKind.Union:
        ret 22
    case dclr.DeclKind.Enum:
        ret 13
    case dclr.DeclKind.EnumVariant:
        ret 20
    case dclr.DeclKind.UnionVariant:
        ret 20
    case dclr.DeclKind.Alias:
        ret 7
    case dclr.DeclKind.Proto:
        ret 8
    case dclr.DeclKind.Module:
        ret 9
    case dclr.DeclKind.TypeParameter:
        ret 25
    else:
        ret 6
    ..
..

completionType(declaration dclr.Decl*) nt.Type*:
    if declaration.declType != none:
        ret declaration.declType
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Field:
        ret kind.type
    case dclr.DeclKind.Argument:
        ret kind.type
    case dclr.DeclKind.Variable:
        ret kind.type
    case dclr.DeclKind.EnumVariant:
        ret kind.type
    case dclr.DeclKind.UnionVariant:
        ret kind.unionType
    case dclr.DeclKind.Alias:
        ret kind.target
    else:
        ret none
    ..
..

completionDetail(declaration dclr.Decl*) !$str:
    if declaration == none:
        ret try strings.copy("module")
    ..
    itemType := completionType(declaration)
    if itemType == none:
        ret try strings.copy(declarationKindName(declaration))
    ..
    output := try builder.new()
    defer output.free()
    try appendHoverType(addrof output, itemType, 0)
    ret try output.build()
..

addCompletionSignature(item js.Value, declaration dclr.Decl*) !void:
    if declaration == none:
        ret
    ..
    match declaration.kind as function:
    case dclr.DeclKind.Function:
        output := try builder.new()
        defer output.free()
        try output.appendBorrowed("```magma\n")
        if declaration.declType != none:
            match declaration.declType as signature:
            case nt.Type.Function:
                if signature.noContext:
                    try output.appendBorrowed("noctx ")
                ..
            else:
            ..
        ..
        if declaration.isDestructor:
            try output.appendBorrowed("destr ")
        ..
        try output.appendBorrowed(function.name)
        if function.typeParams.count() != 0:
            try output.appendBorrowed("[")
            for i := 0 to function.typeParams.count():
                if i != 0: try output.appendBorrowed(", ") ..
                try output.appendBorrowed(dclr.declarationName(try function.typeParams.get(i)))
            ..
            try output.appendBorrowed("]")
        ..
        try output.appendBorrowed("(")
        hasArgument := false
        for i := 0 to function.args.count():
            argument := try function.args.get(i)
            if argument.isImplicitContext:
                continue
            ..
            match argument.kind as parameter:
            case dclr.DeclKind.Argument:
                if hasArgument: try output.appendBorrowed(", ") ..
                hasArgument = true
                try output.appendBorrowed(parameter.name)
                try output.appendBorrowed(" ")
                try appendHoverType(addrof output, parameter.type, 0)
                if parameter.boundedCount != "":
                    try output.appendBorrowed(" bounded ")
                    try output.appendBorrowed(parameter.boundedCount)
                ..
            else:
            ..
        ..
        try output.appendBorrowed(") ")
        try appendHoverType(addrof output, function.returnType, 0)
        try output.appendBorrowed("\n```")
        signatureText := try output.build()
        defer signatureText.free()
        itemObject := try item.asObject()
        try itemObject.set("documentation", try json {
            kind: "markdown",
            value: try js.string(signatureText),
        })
    else:
    ..
..

completionPrefix(file fctx.FileCtx*, line u64, character u64) !$str:
    if line >= file.lineIdx.count() || file.lineIdx.count() - line < 2:
        ret try strings.alloc(0)
    ..
    lineStart := try file.lineIdx.get(line)
    lineEnd := try file.lineIdx.get(line + 1)
    lineText := try strings.view(file.content, lineStart, lineEnd)
    relativeOffset, offsetError := lspLineByteOffset(lineText, character)
    if offsetError.nok():
        ret try strings.alloc(0)
    ..
    offset := lineStart + relativeOffset
    for i := 0 to file.tokens.count():
        token := try file.tokens.get(i)
        if token.type != tkt.TkType.NAME || token.sourceStart < lineStart || token.sourceStart >= offset || offset > token.sourceEnd:
            continue
        ..
        ret try strings.substring(file.content, token.sourceStart, offset)
    ..
    ret try strings.alloc(0)
..

compareMemberCandidates(left nt.MemberCandidate, right nt.MemberCandidate) i64:
    leftDestructor := left.declaration != none && left.declaration.isDestructor
    rightDestructor := right.declaration != none && right.declaration.isDestructor
    if leftDestructor && not rightDestructor:
        if strings.byteAt(right.name, 0) > 126: ret -1 ..
        ret 1
    ..
    if rightDestructor && not leftDestructor:
        if strings.byteAt(left.name, 0) > 126: ret 1 ..
        ret -1
    ..
    length := left.name.countBytes()
    if right.name.countBytes() < length:
        length = right.name.countBytes()
    ..
    for i := 0 to length:
        lhs := strings.byteAt(left.name, i)
        rhs := strings.byteAt(right.name, i)
        if lhs < rhs: ret -1 ..
        if lhs > rhs: ret 1 ..
    ..
    if left.name.countBytes() < right.name.countBytes(): ret -1 ..
    if left.name.countBytes() > right.name.countBytes(): ret 1 ..
    ret 0
..

utf16Length(text str) !u64:
    characters u64 = 0
    codepoints := utf8.iterator(text)
    loop codepoints.hasData():
        point := try codepoints.next()
        characters = characters + 1
        if point.value > 65535: characters = characters + 1 ..
    ..
    ret characters
..

lspLineByteOffset(text str, character u64) !u64:
    units u64 = 0
    offset u64 = 0
    codepoints := utf8.iterator(text)
    loop codepoints.hasData() && units < character:
        point := try codepoints.next()
        offset = offset + cast.u8to64(point.width)
        units = units + 1
        if point.value > 65535: units = units + 1 ..
    ..
    if units != character:
        throw errors.invalidArgument("completion position is outside the line")
    ..
    ret offset
..

memberCompletionAt(file fctx.FileCtx*, line u64, character u64) !$str:
    if line + 1 >= file.lineIdx.count():
        ret try strings.alloc(0)
    ..
    lineStart := try file.lineIdx.get(line)
    lineEnd := try file.lineIdx.get(line + 1)
    lineText := try strings.view(file.content, lineStart, lineEnd)
    relativeOffset, offsetError := lspLineByteOffset(lineText, character)
    if offsetError.nok():
        ret try strings.alloc(0)
    ..
    offset := lineStart + relativeOffset
    candidates := nt.emptyNodeArray[nt.MemberCandidate]()
    selected := nt.SourceSpan(sourceStart=0, sourceEnd=0)
    selectedDotEnd u64 = 0
    for i := 0 to file.astNodes.count():
        node := try file.astNodes.get(i)
        expression, expressionError := tryExpressionNode(node)
        if expressionError.nok():
            continue
        ..
        match expression as access:
        case nt.Expr.MemberAccess:
            span := access.memberSpan
            if access.dotEnd > selectedDotEnd && access.dotEnd >= lineStart && access.dotEnd <= offset && offset <= span.sourceEnd && span.sourceEnd <= lineEnd:
                selected = span
                selectedDotEnd = access.dotEnd
                candidates = access.memberCandidates
            ..
        else:
        ..
    ..
    if selected.sourceStart == 0:
        # Dot triggers only offer members at a parsed member-access site.
        if relativeOffset > 0 && strings.byteAt(lineText, relativeOffset - 1) == 46:
            ret try strings.copy("{\"isIncomplete\":false,\"items\":[]}")
        ..
        ret try strings.alloc(0)
    ..

    prefixEnd := offset
    if prefixEnd < selected.sourceStart:
        prefixEnd = selected.sourceStart
    ..
    prefix := try strings.view(file.content, selected.sourceStart, prefixEnd)
    filtered := try ls.new[nt.MemberCandidate](ctx.alloc, none)
    defer filtered.free()
    for i := 0 to candidates.count():
        candidate := try candidates.get(i)
        if prefix != "":
            index, prefixError := strings.find(candidate.name, prefix)
            if prefixError.nok() || index != 0:
                continue
            ..
        ..
        try filtered.pushRight(candidate)
    ..
    sort.quick[nt.MemberCandidate](filtered.view(), compareMemberCandidates)
    startCharacter := try utf16Length(try strings.view(file.content, lineStart, selected.sourceStart))
    endCharacter := try utf16Length(try strings.view(file.content, lineStart, selected.sourceEnd))
    itemsValue := try js.array()
    defer itemsValue.free()
    items := try itemsValue.asArray()
    for i := 0 to filtered.count():
        if i == 200: break ..
        candidate := try filtered.get(i)
        label := try strings.copy(candidate.name)
        defer label.free()
        kind i64 = 9
        detail := try completionDetail(candidate.declaration)
        defer detail.free()
        if candidate.declaration != none:
            kind = completionKind(candidate.declaration)
            if candidate.declaration.methodOwnerType != none:
                kind = 2
            ..
        ..
        if candidate.declaration != none && candidate.declaration.isDestructor:
            label.free()
            label = try strings.concat("~", candidate.name)
        ..
        item := try json {
            label: try js.string(label),
            sortText: try js.string(label),
            filterText: try js.string(candidate.name),
            kind: js.numberInt(kind),
            detail: try js.string(detail),
            labelDetails: {description: try js.string(detail)},
            textEdit: {
                newText: try js.string(candidate.name),
                range: {
                    start: {line: js.numberInt(cast.utoi(line)), character: js.numberInt(cast.utoi(startCharacter))},
                    end: {line: js.numberInt(cast.utoi(line)), character: js.numberInt(cast.utoi(endCharacter))},
                },
            },
        }
        onerror item.free()
        try addCompletionSignature(item, candidate.declaration)
        try items.append(move item)
    ..
    ret try serializeCompletionList(itemsValue, filtered.count() > items.count())
..

completionListJson(file fctx.FileCtx*, declarations dclr.DeclArray, line u64, character u64) !$str:
    memberResult := try memberCompletionAt(file, line, character)
    if memberResult != "":
        ret move memberResult
    ..
    memberResult.free()
    prefix := try completionPrefix(file, line, character)
    defer prefix.free()
    itemsValue := try js.array()
    defer itemsValue.free()
    items := try itemsValue.asArray()
    seen := try hm.new[bool](16, none)
    defer seen.free()
    incomplete := false
    for i := 0 to declarations.count():
        declaration := try declarations.get(i)
        name := dclr.declarationName(declaration)
        if prefix.countBytes() > 0:
            found, findError := strings.find(name, prefix)
            if findError.nok() || found != 0:
                continue
            ..
        ..
        if items.count() >= 200:
            incomplete = true
            break
        ..
        try seen.setBorrowed(name, true)
        detail := try completionDetail(declaration)
        defer detail.free()
        item := try json {
            label: try js.string(name),
            kind: js.numberInt(completionKind(declaration)),
            detail: try js.string(detail),
            labelDetails: {description: try js.string(detail)},
        }
        onerror item.free()
        try addCompletionSignature(item, declaration)
        try items.append(move item)
    ..
    for i := 0 to file.explicitImportAliases.count():
        aliasName := try file.explicitImportAliases.get(i)
        if seen.contains(aliasName):
            continue
        ..
        if prefix != "":
            found, findError := strings.find(aliasName, prefix)
            if findError.nok() || found != 0:
                continue
            ..
        ..
        if items.count() >= 200:
            incomplete = true
            break
        ..
        item := try json {
            label: try js.string(aliasName),
            kind: js.numberInt(9),
            detail: try js.string("module"),
        }
        try items.append(move item)
    ..
    ret try serializeCompletionList(itemsValue, incomplete)
..

serializeCompletionList(itemsValue js.Value, incomplete bool) !$str:
    incompleteValue := js.bool(incomplete)
    defer incompleteValue.free()
    incompleteJson := try incompleteValue.serializeToJson()
    defer incompleteJson.free()
    itemsJson := try itemsValue.serializeToJson()
    defer itemsJson.free()
    output := try builder.newWithCapacity(itemsJson.countBytes() + 48)
    defer output.free()
    try output.appendBorrowed("{\"isIncomplete\":")
    try output.appendBorrowed(incompleteJson)
    try output.appendBorrowed(",\"items\":")
    try output.appendBorrowed(itemsJson)
    try output.appendBorrowed("}")
    ret try output.build()
..

completionReady(state LspAnalysisState*) bool:
    request, requestError := state.completionRequests.get(0)
    if requestError.nok():
        ret false
    ..
    ret request.cancelled || not state.hasPending || request.version != state.pending.version || not strings.compare(request.uri, state.pending.uri)
..

enqueueCompletion(connection LspConnection*, idJson str, uri str, line u64, character u64) !bool:
    connection.analysis.lock.lock()
    defer connection.analysis.lock.unlock()
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok() || connection.analysis.stopping:
        ret false
    ..
    ownedId := try strings.copy(idJson)
    onerror ownedId.free()
    ownedUri := try strings.copy(uri)
    onerror ownedUri.free()
    try connection.analysis.wake.notify()
    request := LspCompletionRequest(idJson=move ownedId, uri=move ownedUri, version=document.version, line=line, character=character, cancelled=false)
    try connection.analysis.completionRequests.pushRight(move request)
    ret true
..

queueCompletionAtCursor(connection LspConnection*, idJson str, uri str, line u64, character u64) !void:
    if not (try enqueueCompletion(connection, idJson, uri, line, character)):
        try sendRpcResult(connection, idJson, "{\"isIncomplete\":false,\"items\":[]}")
    ..
..

markCompletionCancelled(connection LspConnection*, idJson str) bool:
    connection.analysis.lock.lock()
    defer connection.analysis.lock.unlock()
    requests := connection.analysis.completionRequests.view()
    for i := 0 to requests.count():
        if not requests[i].cancelled && strings.compare(requests[i].idJson, idJson):
            requests[i].cancelled = true
            ret true
        ..
    ..
    ret false
..

cancelQueuedCompletion(connection LspConnection*, params js.Value) !void:
    object := try params.asObject()
    id := try object.get("id")
    serialized := try id.serializeToJson()
    defer serialized.free()
    if markCompletionCancelled(connection, serialized):
        try sendRpcError(connection, serialized, -32800, "Request cancelled")
    ..
..

cancelAllQueuedCompletions(connection LspConnection*) !void:
    loop true:
        connection.analysis.lock.lock()
        request, error := connection.analysis.completionRequests.popLeft()
        connection.analysis.lock.unlock()
        if error.nok():
            ret
        ..
        defer request.free()
        if not request.cancelled:
            try sendRpcError(connection, request.idJson, -32800, "Request cancelled")
        ..
    ..
..

sendCompletionAtCursor(connection LspConnection*, idJson str, uri str, version i64, line u64, character u64) !void:
    connection.analysis.lock.lock()
    if not connection.documents.documents.contains(uri):
        connection.analysis.lock.unlock()
        try sendRpcResult(connection, idJson, "{\"isIncomplete\":false,\"items\":[]}")
        ret
    ..
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok() || document.version != version:
        connection.analysis.lock.unlock()
        try sendRpcResult(connection, idJson, "{\"isIncomplete\":false,\"items\":[]}")
        ret
    ..
    snapshotPath, pathCopyError := strings.copy(document.path)
    if pathCopyError.nok():
        connection.analysis.lock.unlock()
        throw pathCopyError
    ..
    connection.analysis.lock.unlock()
    defer snapshotPath.free()

    connection.analysis.astLock.readLock()
    cachedFile := connection.analysis.cachedFile
    if cachedFile == none || connection.analysis.cachedVersion != version || not strings.compare(cachedFile.path, snapshotPath):
        connection.analysis.astLock.readUnlock()
        try sendRpcResult(connection, idJson, "{\"isIncomplete\":false,\"items\":[]}")
        ret
    ..
    resultJson, resultError := completionListJson(cachedFile, connection.analysis.completionDecls, line, character)
    connection.analysis.astLock.readUnlock()
    if resultError.nok():
        throw resultError
    ..
    defer resultJson.free()
    try sendRpcResult(connection, idJson, resultJson)
..

documentPath(uri str) !$str:
    prefixIndex, prefixError := strings.find(uri, "file://")
    if prefixError.nok() || prefixIndex != 0:
        throw errors.invalidArgument("LSP document URI must use the file scheme")
    ..
    encodedPath := try strings.trimPrefix(uri, "file://")
    defer encodedPath.free()
    decodedBytes := try percent.decode(encodedPath)
    defer slices.free(decodedBytes)
    decoded := try strings.fromPtr(slices.toPtr(decodedBytes), slices.count(decodedBytes))
    defer decoded.free()
    normalized := try path.normalize(decoded)
    if path.isAbsolute(normalized):
        ret move normalized
    ..
    defer normalized.free()
    cwd := try fs.currentDir()
    defer cwd.free()
    ret try path.join([]str(cwd, normalized))
..

pub loadLspDocumentText(providerContext ptr, sourcePath str) !$str:
    connection := cast.reinterpret[LspConnection](providerContext)
    connection.analysis.lock.lock()
    onerror connection.analysis.lock.unlock()
    if not connection.documents.pathToUri.contains(sourcePath):
        connection.analysis.lock.unlock()
        throw errors.outOfBounds("document is not open in the editor")
    ..
    uri, uriError := connection.documents.pathToUri.get(sourcePath)
    if uriError.nok():
        connection.analysis.lock.unlock()
        throw uriError
    ..
    document, documentError := connection.documents.documents.get(uri)
    if documentError.nok():
        connection.analysis.lock.unlock()
        throw documentError
    ..
    content, contentError := strings.copy(document.text)
    if contentError.nok():
        connection.analysis.lock.unlock()
        throw contentError
    ..
    connection.analysis.lock.unlock()
    ret move content
..

queueDocumentText(connection LspConnection*, uri str, text str, version i64) !void:
    ownedPath := try documentPath(uri)
    defer ownedPath.free()
    connection.analysis.lock.lock()
    onerror connection.analysis.lock.unlock()
    if connection.analysis.stopping:
        connection.analysis.lock.unlock()
        ret
    ..
    if connection.documents.documents.contains(uri):
        previous := try connection.documents.documents.get(uri)
        if version <= previous.version:
            connection.analysis.lock.unlock()
            ret
        ..
        if connection.documents.pathToUri.contains(previous.path):
            previousUri := try connection.documents.pathToUri.get(previous.path)
            if strings.compare(previousUri, uri):
                try connection.documents.pathToUri.delete(previous.path)
            ..
        ..
    ..
    document := try newLspDocument(ownedPath, text, version)
    request, requestError := newLspAnalysisRequest(uri, ownedPath, text, version)
    if requestError.nok():
        freeLspDocument(move document)
        throw requestError
    ..
    documentStored bool, documentStoreError error = storeLspDocument(addrof connection.documents.documents, uri, move document)
    if documentStoreError.nok():
        request.free()
        throw documentStoreError
    ..
    ownedUri, uriCopyError := strings.copy(uri)
    if uriCopyError.nok():
        request.free()
        discardedDocument LspDocument, takeError error = connection.documents.documents.take(uri)
        if takeError.ok(): freeLspDocument(move discardedDocument) ..
        throw uriCopyError
    ..
    pathStored bool, pathStoreError error = storeLspPathUri(addrof connection.documents.pathToUri, request.path, move ownedUri)
    if pathStoreError.nok():
        request.free()
        discardedDocument LspDocument, takeError error = connection.documents.documents.take(uri)
        if takeError.ok(): freeLspDocument(move discardedDocument) ..
        throw pathStoreError
    ..
    invalidateCachedAstForPath(connection, request.path)
    if connection.analysis.hasPending:
        unsafe:
            connection.analysis.pending.free()
        ..
    ..
    connection.analysis.pending = move request
    connection.analysis.hasPending = true
    if connection.analysis.activeController.state != none:
        connection.analysis.activeController.abort()
    ..
    wakeNotified bool, wakeError error = notifyLspAnalysis(addrof connection.analysis.wake)
    if wakeError.nok():
        unsafe:
            connection.analysis.pending.free()
            connection.analysis.pending = mem.zeroValue[LspAnalysisRequest]()
        ..
        connection.analysis.hasPending = false
        connection.analysis.lock.unlock()
        throw wakeError
    ..
    connection.analysis.lock.unlock()
..

documentUri(params js.Value) !js.Value:
    paramsObject := try params.asObject()
    textDocument, textDocumentError := paramsObject.get("textDocument")
    if textDocumentError.nok():
        throw textDocumentError
    ..
    documentObject := try textDocument.asObject()
    ret try documentObject.get("uri")
..

closeDocument(connection LspConnection*, uri str) !void:
    connection.analysis.lock.lock()
    onerror connection.analysis.lock.unlock()
    if connection.documents.documents.contains(uri):
        document := try connection.documents.documents.get(uri)
        invalidateCachedAstForPath(connection, document.path)
        if connection.documents.pathToUri.contains(document.path):
            previousUri := try connection.documents.pathToUri.get(document.path)
            if strings.compare(previousUri, uri):
                try connection.documents.pathToUri.delete(document.path)
            ..
        ..
        try connection.documents.documents.delete(uri)
    ..
    if connection.analysis.hasPending && strings.compare(connection.analysis.pending.uri, uri):
        unsafe:
            connection.analysis.pending.free()
            connection.analysis.hasPending = false
        ..
    ..
    if connection.analysis.hasPendingSafety && strings.compare(connection.analysis.pendingSafety.uri, uri):
        unsafe:
            connection.analysis.pendingSafety.free()
            connection.analysis.pendingSafety = mem.zeroValue[LspSafetyRequest]()
            connection.analysis.hasPendingSafety = false
        ..
    ..
    if strings.compare(connection.analysis.activeUri, uri) && connection.analysis.activeController.state != none:
        connection.analysis.activeController.abort()
    ..
    connection.analysis.lock.unlock()
..

handleLspMessage(connection LspConnection*, payload str) !bool:
    request, parseError := js.parse(payload)
    if parseError.nok():
        try sendRpcError(connection, "null", -32700, "Parse error")
        ret false
    ..
    defer request.free()
    requestObject, objectError := request.asObject()
    if objectError.nok():
        try sendRpcError(connection, "null", -32600, "Invalid Request")
        ret false
    ..
    methodValue, methodError := requestObject.get("method")
    if methodError.nok():
        try sendRpcError(connection, "null", -32600, "Invalid Request")
        ret false
    ..
    method, methodStringError := methodValue.asString()
    if methodStringError.nok():
        try sendRpcError(connection, "null", -32600, "Invalid Request")
        ret false
    ..
    idValue, idError := requestObject.get("id")
    hasID := idError.ok()
    idJson := try strings.copy("null")
    onerror idJson.free()
    if hasID:
        serializedId := try idValue.serializeToJson()
        idJson.free()
        idJson = move serializedId
    ..
    if method == "initialize":
        if hasID:
            resultJson := try initializeResultJson()
            defer resultJson.free()
            try sendRpcResult(connection, idJson, resultJson)
        ..
    elif method == "textDocument/hover":
        if hasID:
            params := try requestObject.get("params")
            uriValue := try documentUri(params)
            uri := try uriValue.asString()
            paramsObject := try params.asObject()
            position := try paramsObject.get("position")
            positionObject := try position.asObject()
            line := try positionObject.get("line")
            character := try positionObject.get("character")
            lineNumber := try line.asInt()
            characterNumber := try character.asInt()
            if lineNumber < 0 || characterNumber < 0:
                try sendRpcError(connection, idJson, -32602, "Invalid params")
            else:
                hover := try documentHover(connection, uri, cast.itou(lineNumber), cast.itou(characterNumber))
                defer hover.free()
                try sendHoverResult(connection, idJson, hover)
            ..
        ..
    elif method == "textDocument/definition":
        if hasID:
            params := try requestObject.get("params")
            uriValue := try documentUri(params)
            uri := try uriValue.asString()
            paramsObject := try params.asObject()
            position := try paramsObject.get("position")
            positionObject := try position.asObject()
            line := try positionObject.get("line")
            character := try positionObject.get("character")
            lineNumber := try line.asInt()
            characterNumber := try character.asInt()
            if lineNumber < 0 || characterNumber < 0:
                try sendRpcError(connection, idJson, -32602, "Invalid params")
            else:
                try sendDefinitionAtCursor(connection, idJson, uri, cast.itou(lineNumber), cast.itou(characterNumber))
            ..
        ..
    elif method == "textDocument/completion":
        if hasID:
            params := try requestObject.get("params")
            uriValue := try documentUri(params)
            uri := try uriValue.asString()
            paramsObject := try params.asObject()
            position := try paramsObject.get("position")
            positionObject := try position.asObject()
            line := try positionObject.get("line")
            character := try positionObject.get("character")
            lineNumber := try line.asInt()
            characterNumber := try character.asInt()
            if lineNumber < 0 || characterNumber < 0:
                try sendRpcError(connection, idJson, -32602, "Invalid params")
            else:
                try queueCompletionAtCursor(connection, idJson, uri, cast.itou(lineNumber), cast.itou(characterNumber))
            ..
        ..
    elif method == "textDocument/documentSymbol":
        if hasID:
            params := try requestObject.get("params")
            uriValue := try documentUri(params)
            uri := try uriValue.asString()
            try sendDocumentSymbols(connection, idJson, uri)
        ..
    elif method == "$/cancelRequest":
        params, paramsError := requestObject.get("params")
        if paramsError.ok():
            cancellationError := cancelQueuedCompletion(connection, params)
        ..
    elif method == "initialized" || method == "textDocument/didSave":
        idJson.free()
        ret false
    elif method == "shutdown":
        try cancelAllQueuedCompletions(connection)
        if hasID:
            try sendRpcResult(connection, idJson, "null")
        ..
    elif method == "exit":
        idJson.free()
        ret true
    elif method == "textDocument/didOpen":
        params, paramsError := requestObject.get("params")
        if paramsError.ok():
            paramsObject := try params.asObject()
            document := try paramsObject.get("textDocument")
            documentObject := try document.asObject()
            uriValue := try documentObject.get("uri")
            textValue := try documentObject.get("text")
            versionValue := try documentObject.get("version")
            try publishEmptyDiagnosticsAtVersion(connection, try uriValue.asString(), try versionValue.asInt())
            try queueDocumentText(connection, try uriValue.asString(), try textValue.asString(), try versionValue.asInt())
        ..
    elif method == "textDocument/didChange":
        params, paramsError := requestObject.get("params")
        if paramsError.ok():
            # Full document sync: every change entry carries a complete text
            # snapshot, so the final entry is authoritative.
            paramsObject := try params.asObject()
            textDocument := try paramsObject.get("textDocument")
            documentObject := try textDocument.asObject()
            uri := try documentObject.get("uri")
            version := try documentObject.get("version")
            changes := try paramsObject.get("contentChanges")
            changesArray := try changes.asArray()
            if changesArray.count() > 0:
                change := try changesArray.get(changesArray.count() - 1)
                changeObject := try change.asObject()
                text := try changeObject.get("text")
                try publishEmptyDiagnosticsAtVersion(connection, try uri.asString(), try version.asInt())
                try queueDocumentText(connection, try uri.asString(), try text.asString(), try version.asInt())
            ..
        ..
    elif method == "textDocument/didClose":
        params, paramsError := requestObject.get("params")
        if paramsError.ok():
            uri := try documentUri(params)
            uriText := try uri.asString()
            try closeDocument(connection, uriText)
            try publishEmptyDiagnostics(connection, uri)
        ..
    else:
        if hasID:
            try sendRpcError(connection, idJson, -32601, "Method not found")
        ..
    ..
    idJson.free()
    ret false
..

printLspAllocatorReport(debugAllocator debug_alloc.DebugAllocator*) !void:
    if debugAllocator.target == none:
        ret
    ..
    stats := debugAllocator.stats()
    output := gl.stdout.writer()
    try output.writeRaw("LSP debug allocator: live=")
    try output.writeUint64(stats.liveAllocations)
    try output.writeRaw(" allocations, live=")
    try output.writeUint64(stats.liveBytes)
    try output.writeRaw(" bytes, peak=")
    try output.writeUint64(stats.peakBytes)
    try output.writeRaw(" bytes, rejected frees=")
    try output.writeUint64(stats.rejectedFrees)
    try output.writeRaw(" rejected reallocations=")
    try output.writeUint64(stats.rejectedReallocations)
    try output.writeRaw(", peak allocations=")
    try output.writeUint64(stats.peakAllocations)
    try output.writeRaw(", allocation calls=")
    try output.writeUint64(stats.allocationCalls)
    try output.writeRaw(", free calls=")
    try output.writeUint64(stats.freeCalls)
    try output.writeRaw("\nOutstanding tracked allocations:\n")
    for i := 0 to stats.liveAllocations:
        leak, leakError := debugAllocator.leak(i)
        if leakError.nok():
            break
        ..
        try output.writeRaw("  #")
        try output.writeUint64(i)
        try output.writeRaw(" id=")
        try output.writeUint64(leak.id)
        try output.writeRaw(" @")
        try output.writeUint64(cast.ptou(leak.pointer))
        try output.writeRaw(": ")
        try output.writeUint64(leak.size)
        try output.writeRaw(" bytes\n")
    ..
    try gl.stdout.flush()
    ret
..

printLspAllocatorSample(debugAllocator debug_alloc.DebugAllocator*, analysisNumber u64, phase str, detail str, failure error, outputLock adsl.AdaptiveSpinLock*) !void:
    stats := debugAllocator.stats()
    outputLock.lock()
    defer outputLock.unlock()
    output := gl.stdout.writer()
    try output.writeRaw("LSP allocator sample [")
    try output.writeRaw(phase)
    try output.writeRaw("] #")
    try output.writeUint64(analysisNumber)
    try output.writeRaw(" error-code=")
    try output.writeUint64(cast.u32to64(failure.code()))
    if detail.countBytes() > 0:
        try output.writeRaw(": ")
        try output.writeRaw(detail)
    ..
    if failure.nok():
        trace := errors.trace(failure)
        traceDepth u64 = 0
        loop not trace.isEmpty() && traceDepth < 12:
            try output.writeRaw("\n  at ")
            try output.writeRaw(trace.function())
            try output.writeRaw(" (")
            try output.writeRaw(trace.file())
            try output.writeRaw(":")
            try output.writeUint64(cast.u32to64(trace.line()))
            try output.writeRaw(":")
            try output.writeUint64(cast.u32to64(trace.column()))
            try output.writeRaw(")")
            trace = trace.next()
            traceDepth = traceDepth + 1
        ..
    ..
    try output.writeRaw(": live allocations=")
    try output.writeUint64(stats.liveAllocations)
    try output.writeRaw(", live bytes=")
    try output.writeUint64(stats.liveBytes)
    try output.writeRaw(", peak bytes=")
    try output.writeUint64(stats.peakBytes)
    try output.writeRaw(", peak allocations=")
    try output.writeUint64(stats.peakAllocations)
    try output.writeRaw(", last allocation id=")
    try output.writeUint64(stats.lastAllocationId)
    try output.writeRaw("\n")
    try gl.stdout.flush()
    ret
..

pub sampleLspAnalysisStage(connection LspConnection*, documentVersion i64, phase str) void:
    if connection == none || connection.debugAllocator == none:
        ret
    ..
    sampleError := printLspAllocatorSample(connection.debugAllocator, cast.itou(documentVersion), phase, "", errors.ok(), connection.sendLock)
    sampleError = errors.ok()
..

closeLspThreadPool(pool thread_pool.ThreadPool*) !bool:
    try pool.closeIfActive()
    ret true
..

joinLspWorker(worker thread.Thread*) !void:
    # The owning LspWorkerSet is responsible for exclusivity and exactly-once
    # joining; this helper crosses the pointer boundary explicitly.
    unsafe:
        try worker.join()
    ..
..

printLspAllocatorReportResult(debugAllocator debug_alloc.DebugAllocator*) !bool:
    try printLspAllocatorReport(debugAllocator)
    ret true
..

LspWorkerSet.stopAndJoin() !void:
    if this.state == none:
        ret
    ..
    state := this.state
    state.lock.lock()
    unsafe:
        state.stopping = true
        if state.hasPending:
            state.pending.free()
            state.pending = mem.zeroValue[LspAnalysisRequest]()
            state.hasPending = false
        ..
        if state.hasPendingSafety:
            state.pendingSafety.free()
            state.pendingSafety = mem.zeroValue[LspSafetyRequest]()
            state.hasPendingSafety = false
        ..
    ..
    if state.activeController.state != none:
        state.activeController.abort()
    ..
    state.lock.unlock()

    cleanupError := errors.ok()
    analysisWakeError := state.wake.notify()
    if analysisWakeError.nok() && cleanupError.ok(): cleanupError = analysisWakeError ..
    safetyWakeError := state.safetyWake.notify()
    if safetyWakeError.nok() && cleanupError.ok(): cleanupError = safetyWakeError ..
    if this.hasAnalysisWorker:
        joinError := joinLspWorker(addrof this.analysisWorker)
        this.hasAnalysisWorker = false
        if joinError.nok() && cleanupError.ok(): cleanupError = joinError ..
    ..
    if this.hasSafetyWorker:
        joinError := joinLspWorker(addrof this.safetyWorker)
        this.hasSafetyWorker = false
        if joinError.nok() && cleanupError.ok(): cleanupError = joinError ..
    ..
    if cleanupError.nok(): throw cleanupError ..
..

destr LspWorkerSet.close() !void:
    try this.stopAndJoin()
..

destr LspSession.close() !void:
    cleanupError := errors.ok()
    clientError := this.client.close()
    if clientError.nok() && cleanupError.ok(): cleanupError = clientError ..
    stateAddress := cast.reinterpret[u8](this.analysisState)
    stateError := this.analysisState.free()
    this.allocator.free(cast.reinterpret[LspAnalysisState](stateAddress))
    if stateError.nok() && cleanupError.ok(): cleanupError = stateError ..
    this.documents.free()
    if cleanupError.nok(): throw cleanupError ..
..

stopAndJoinLspAnalysisWorker(state LspAnalysisState*, worker $thread.Thread) !void:
    state.lock.lock()
    state.stopping = true
    if state.activeController.state != none:
        state.activeController.abort()
    ..
    state.lock.unlock()
    notifyError := state.wake.notify()
    notifyError = notifyError
    try worker.join()
..

destr LspRuntime.close() !void:
    cleanupError := errors.ok()
    poolError := this.pool.closeIfActive()
    if poolError.nok(): cleanupError = poolError ..
    if this.debugAllocator != none && this.debugAllocator.target != none:
        debugAllocatorAddress := cast.reinterpret[u8](this.debugAllocator)
        reportError := printLspAllocatorReport(this.debugAllocator)
        this.debugAllocator.destroy()
        heap.free(debugAllocatorAddress)
        if reportError.nok() && cleanupError.ok(): cleanupError = reportError ..
    ..
    if cleanupError.nok(): throw cleanupError ..
..

runLspServer(port u16, flags options.CompilerFlags, analyze fn(options.CompilerFlags, abort.Signal, str, str, str, i64, LspConnection*) !u32) !void:
    debugAllocatorPtr debug_alloc.DebugAllocator* = none
    if flags.lspDebugAlloc:
        rawAllocatorPtr, rawAllocatorError := heap.alloc(sizeof debug_alloc.DebugAllocator)
        if rawAllocatorError.nok(): throw rawAllocatorError ..
        debugAllocatorPtr = cast.reinterpret[debug_alloc.DebugAllocator](rawAllocatorPtr)
        allocatorValue, allocatorError := debug_alloc.newDefault(heap.allocator())
        if allocatorError.nok():
            heap.free(rawAllocatorPtr)
            throw allocatorError
        ..
        unsafe: *debugAllocatorPtr = move allocatorValue ..
        ctx.alloc = debugAllocatorPtr.allocator()
    ..
    pool, poolError := runtime.initializeThreadPool(flags.threadCnt)
    if poolError.nok():
        if debugAllocatorPtr != none:
            debugAllocatorPtr.destroy()
            heap.free(cast.reinterpret[u8](debugAllocatorPtr))
        ..
        throw poolError
    ..
    runtimeOwner := LspRuntime(pool=move pool, debugAllocator=debugAllocatorPtr)
    debugAllocatorPtr = none
    defer runtimeOwner.close()

    if runtimeOwner.pool.state != none:
        ctx.exec = runtimeOwner.pool.executor()
    else:
        ctx.exec = executor.singleThread()
    ..
    try serveLspConnections(port, flags, runtimeOwner.debugAllocator, analyze)
..

newLspSession(connection $websocket.Client) !$LspSession:
    documents, documentsError := newLspDocumentStore()
    if documentsError.nok():
        closeError := connection.close()
        closeError = closeError
        throw documentsError
    ..
    analysisState, stateError := newLspAnalysisState()
    if stateError.nok():
        documents.free()
        closeError := connection.close()
        closeError = closeError
        throw stateError
    ..
    ret LspSession(
        client=move connection,
        documents=move documents,
        analysisState=move analysisState,
        allocator=ctx.alloc,
    )
..

serveLspSession(connection $websocket.Client, flags options.CompilerFlags, debugAllocatorPtr debug_alloc.DebugAllocator*, analyze fn(options.CompilerFlags, abort.Signal, str, str, str, i64, LspConnection*) !u32) !void:
    session := try newLspSession(move connection)
    defer session.close()
    sendLockStorage := adsl.new()
    lspConnection := LspConnection(
        client=addrof session.client,
        sendLock=addrof sendLockStorage,
        analysis=session.analysisState,
        documents=addrof session.documents,
        debugAllocator=debugAllocatorPtr,
    )
    analysisTask := LspAnalysisTask(flags=flags, state=session.analysisState, connection=addrof lspConnection, exec=ctx.exec, allocator=ctx.alloc, analyze=analyze)
    analysisWorker, analysisSpawnError := thread.new[LspAnalysisTask](lspAnalysisWorkerEntry, addrof analysisTask)
    if analysisSpawnError.nok(): throw analysisSpawnError ..

    safetyTask := LspSafetyTask(state=session.analysisState, connection=addrof lspConnection, failure=errors.ok(), allocator=ctx.alloc)
    safetyWorker, safetySpawnError := thread.new[LspSafetyTask](lspSafetyWorkerEntry, addrof safetyTask)
    if safetySpawnError.nok():
        try stopAndJoinLspAnalysisWorker(session.analysisState, move analysisWorker)
        throw safetySpawnError
    ..
    workers := LspWorkerSet(
        state=session.analysisState,
        analysisWorker=move analysisWorker,
        hasAnalysisWorker=true,
        safetyWorker=move safetyWorker,
        hasSafetyWorker=true,
    )
    defer workers.close()

    loop true:
        message, receiveError := session.client.receive()
        if receiveError.nok():
            break
        ..
        if message.kind == websocket.MESSAGE_TEXT:
            shouldExit, handlerError := handleLspMessage(addrof lspConnection, message.data)
            if handlerError.nok():
                message.close()
                break
            ..
            message.close()
            if shouldExit:
                break
            ..
        else:
            message.close()
            break
        ..
    ..
    try workers.stopAndJoin()
    if safetyTask.failure.nok(): throw safetyTask.failure ..
..

serveLspConnections(port u16, flags options.CompilerFlags, debugAllocatorPtr debug_alloc.DebugAllocator*, analyze fn(options.CompilerFlags, abort.Signal, str, str, str, i64, LspConnection*) !u32) !void:
    listener := try tcp.listen(net_address.loopbackIpv4(port), 64)
    defer listener.close()
    options := websocket.defaultOptions()
    loop true:
        stream, acceptError := listener.accept()
        if acceptError.nok():
            throw acceptError
        ..
        connection, upgradeError := websocket.accept(move stream, options)
        if upgradeError.nok():
            continue
        ..
        try serveLspSession(move connection, flags, debugAllocatorPtr, analyze)
        ret
    ..
..

lspServerEntry(task LspServerTask*) u64:
    ctx = context.new(heap.allocator(), executor.singleThread())
    runError := runLspServer(task.port, task.flags, task.analyze)
    if runError.nok():
        task.failure = runError
    ..
    ret 0
..


pub runLspServerThreaded(flags options.CompilerFlags, analyze fn(options.CompilerFlags, abort.Signal, str, str, str, i64, LspConnection*) !u32) !void:
    task := LspServerTask(port=cast.u64to16(flags.lspPort), flags=flags, analyze=analyze, failure=errors.ok())
    worker := try thread.new[LspServerTask](lspServerEntry, addrof task)
    try worker.join()
    if task.failure.nok():
        throw task.failure
    ..
..
