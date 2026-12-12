mod safety_cache

# Whole-graph cache for successful safety checks. The cache entry is a candidate
# loaded early; callers must validate its graph fingerprint before using it.

use "std:builder" builder
use "std:errors" errs
use "std:fs" fs
use "std:hash" hash
use "std:path" path
use "std:sha1" sha1
use "std:slices" slices
use "std:strconv" strconv
use "std:strings" strings
use "std:future" fut
use "std:time" time

use "shared/filectx" fctx
use "shared/global" gl

const SCHEMA str = "magma-safety-cache-v2"

pub Config(
    cwd str
    targetTriple str
    moddingFeature bool
    naked bool
    safetyFeaturesEnabled bool
    cacheEnabled bool
)

ProbeWork(
    rootPath str
    compilerVersion str
    strictChecking bool
    config Config
)

pub configFromGlobals() Config:
    ret Config(
        cwd=gl.cwd,
        targetTriple=gl.targetTriple,
        moddingFeature=gl.MODDING_FEATURE,
        naked=gl.naked,
        safetyFeaturesEnabled=gl.SAFETY_FEATURES_ENABLED,
        cacheEnabled=gl.FEATURE_SAFETY_CACHE && gl.compilerFingerprint != "",
    )
..

pub CacheResult(
    hit bool
    failed bool
    diagnostics str
)

pub CacheProbe(
    future fut.Future[str]
    pending bool
)

pub CacheProbe.awaitCandidate() !$str:
    if not this.pending: ret try strings.alloc(0) ..
    this.pending = false
    unsafe: ret try awaitProbe(move this.future) ..
..

pub CacheProbe.close() void:
    if not this.pending:
        ret
    ..
    this.pending = false
    unsafe:
        ignored := discardProbe(move this.future)
        ignored = ignored
    ..
..

pub freeResult(result CacheResult*) void:
    unsafe: result.diagnostics.free() ..
..

hexByte(value u8) u8:
    if value < 10: ret value + 48 ..
    ret value - 10 + 97
..

digestHex(input u8[]) !$str:
    digest := try sha1.sum(input)
    defer slices.free(digest)
    output := try strings.alloc(40)
    data := strings.toPtr(output)
    unsafe:
        for i u64 = 0 to 20:
            byte := digest[i]
            data[i * 2] = hexByte(byte >> 4)
            data[i * 2 + 1] = hexByte(byte & 15)
        ..
    ..
    ret move output
..

digestString(value str) !$str:
    input u8[] = slices.fromPtr(strings.toPtr(value), value.countBytes())
    ret try digestHex(input)
..

appendField(out builder.Builder*, value str) !void:
    length := try strconv.formatUint(value.countBytes())
    defer length.free()
    try out.appendCopy(length)
    try out.appendBorrowed(":")
    try out.appendCopy(value)
    try out.appendBorrowed(";")
..

appendNumber(out builder.Builder*, value u64) !void:
    text := try strconv.formatUint(value)
    defer text.free()
    try appendField(out, text)
..

graphFingerprint(files fctx.FileArray, config Config) !$str:
    data := try builder.new()
    defer data.free()
    try appendField(addrof data, SCHEMA)
    try appendField(addrof data, config.targetTriple)
    try appendField(addrof data, boolText(config.moddingFeature))
    try appendField(addrof data, boolText(config.naked))
    try appendField(addrof data, boolText(config.safetyFeaturesEnabled))
    try appendNumber(addrof data, files.count())
    for i := 0 to files.count():
        file := try files.get(i)
        digest := try digestString(file.content)
        onerror digest.free()
        try appendField(addrof data, file.path)
        try appendField(addrof data, digest)
        digest.free()
    ..
    serialized := try data.build()
    defer serialized.free()
    input u8[] = slices.fromPtr(strings.toPtr(serialized), serialized.countBytes())
    ret try digestHex(input)
..

boolText(value bool) str:
    if value: ret "true" ..
    ret "false"
..

cacheDirectory(config Config) !$str:
    ret try path.join([]str(config.cwd, ".magma"))
..

entryPath(rootPath str, compilerVersion str, options str, config Config) !$str:
    keyBuilder := try builder.new()
    defer keyBuilder.free()
    try appendField(addrof keyBuilder, rootPath)
    try appendField(addrof keyBuilder, compilerVersion)
    try appendField(addrof keyBuilder, SCHEMA)
    try appendField(addrof keyBuilder, options)
    keyText := try keyBuilder.build()
    defer keyText.free()
    key := try digestString(keyText)
    defer key.free()
    directory := try cacheDirectory(config)
    defer directory.free()
    filename := try strings.concat("safety-", key)
    defer filename.free()
    ret try path.join([]str(directory, filename))
..

runProbe(work ProbeWork*) !$str:
    if not work.config.cacheEnabled:
        ret try strings.alloc(0)
    ..
    options := try strings.concat("strict=", boolText(work.strictChecking))
    defer options.free()
    target := try entryPath(work.rootPath, work.compilerVersion, options, work.config)
    defer target.free()
    candidate str, readError error = fs.readFile(target)
    if readError.nok():
        candidate.free()
        ret try strings.alloc(0)
    ..
    ret move candidate
..

pub awaitProbe(value $fut.Future[str]) !$str:
    ret try value.await()
..

pub discardProbe(value $fut.Future[str]) !void:
    candidate := try awaitProbe(move value)
    candidate.free()
    ret
..

pub startProbe(rootPath str, compilerVersion str, strictChecking bool, config Config) !$CacheProbe:
    future := try fut.new[str, ProbeWork](ctx.exec, runProbe, ProbeWork(rootPath=rootPath, compilerVersion=compilerVersion, strictChecking=strictChecking, config=config))
    ret CacheProbe(future=move future, pending=true)
..

recordHeader(candidateDigest str) !$str:
    prefix := try strings.concat(SCHEMA, "\n")
    defer prefix.free()
    withDigest := try strings.concat(prefix, candidateDigest)
    defer withDigest.free()
    ret try strings.concat(withDigest, "\n")
..

record(candidateDigest str, failed bool, diagnostics str) !$str:
    header := try recordHeader(candidateDigest)
    defer header.free()
    status str = "0"
    if failed: status = "1" ..
    statusLine := try strings.concat(status, "\n")
    defer statusLine.free()
    withStatus := try strings.concat(header, statusLine)
    defer withStatus.free()
    ret try strings.concat(withStatus, diagnostics)
..

pub validate(candidate str, files fctx.FileArray, config Config) !$CacheResult:
    if not config.cacheEnabled || candidate.countBytes() == 0:
        ret CacheResult(hit=false, failed=false, diagnostics=try strings.alloc(0))
    ..
    actual := try graphFingerprint(files, config)
    defer actual.free()
    expected := try recordHeader(actual)
    defer expected.free()
    headerLength := expected.countBytes()
    if candidate.countBytes() < headerLength + 2:
        ret CacheResult(hit=false, failed=false, diagnostics=try strings.alloc(0))
    ..
    actualHeader := try strings.substring(candidate, 0, headerLength)
    defer actualHeader.free()
    if not strings.compare(actualHeader, expected):
        ret CacheResult(hit=false, failed=false, diagnostics=try strings.alloc(0))
    ..
    status := strings.byteAt(candidate, headerLength)
    if (status != 48 && status != 49) || strings.byteAt(candidate, headerLength + 1) != 10:
        ret CacheResult(hit=false, failed=false, diagnostics=try strings.alloc(0))
    ..
    cachedDiagnostics := try strings.substring(candidate, headerLength + 2, candidate.countBytes())
    ret CacheResult(hit=true, failed=status == 49, diagnostics=move cachedDiagnostics)
..

pub store(rootPath str, compilerVersion str, strictChecking bool, failed bool, diagnostics str, files fctx.FileArray, config Config) !void:
    if not config.cacheEnabled:
        ret
    ..
    digest := try graphFingerprint(files, config)
    defer digest.free()
    contents := try record(digest, failed, diagnostics)
    defer contents.free()
    options := try strings.concat("strict=", boolText(strictChecking))
    defer options.free()
    target := try entryPath(rootPath, compilerVersion, options, config)
    defer target.free()
    directory := try cacheDirectory(config)
    defer directory.free()
    try fs.makeDirs(directory)
    suffix := try strconv.formatUint(time.ticks())
    defer suffix.free()
    temporary := try strings.concat(target, ".tmp-")
    defer temporary.free()
    tempPath := try strings.concat(temporary, suffix)
    defer tempPath.free()
    try fs.writeFile(tempPath, contents)
    try fs.replace(tempPath, target)
    ret
..
