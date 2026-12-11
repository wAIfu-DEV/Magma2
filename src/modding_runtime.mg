mod modding_runtime

# Runtime side of native mod loading. This module intentionally uses no
# standard-library modules; the target-specific submodules contain only OS
# imports and the shared code below owns catalog decoding and patching.

@platform("linux")
use "modding_runtime/linux" as native

@platform("windows")
use "modding_runtime/windows" as native

MagmaModApi(
    context ptr
    hook noctx fn(ptr, u8*, ptr, ptr*) i32
)

ModRuntimeState(
    catalog ptr
    catalogSize u64
    imageBase u64
    api MagmaModApi
)

noctx pointerAddress(value ptr) u64:
    unsafe: ret @llvm("ptrtoint", value, u64) ..
..

noctx pointerFromAddress(value u64) ptr:
    unsafe: ret @llvm("inttoptr", value, ptr) ..
..

noctx pointerOffset(value ptr, offset u64) ptr:
    unsafe:
        offsetI64 i64 = @llvm("bitcast", offset, i64)
        ret @llvm("offset", value, offsetI64, ptr)
    ..
..

noctx u8ToU64(value u8) u64:
    unsafe: ret @llvm("zext", value, u64) ..
..

noctx u64ToU8(value u64) u8:
    unsafe: ret @llvm("trunc", value, u8) ..
..

noctx byteAt(data ptr, offset u64) u8:
    unsafe:
        bytes u8* = data
        ret bytes[offset]
    ..
..

noctx catalogU64(data ptr, offset u64) u64:
    result u64 = 0
    unsafe:
        bytes u8* = data
        for i u64 = 0 to 8:
            byte u64 = bytes[offset + i]
            result = result | (byte << (i * 8))
        ..
    ..
    ret result
..

noctx equalCStringAt(data ptr, offset u64, count u64, name u8*) bool:
    if name == none:
        ret false
    ..
    unsafe:
        bytes u8* = data
        for i u64 = 0 to count:
            if bytes[offset + i] != name[i]:
                ret false
            ..
        ..
        ret name[count] == 0
    ..
..

noctx findTarget(statePointer ptr, name u8*, rva u64*, patchLength u8*) bool:
    state ModRuntimeState* = none
    unsafe:
        state = @llvm("reinterpret", statePointer, ModRuntimeState*)
    ..
    if state.catalog == none || state.catalogSize < 4:
        ret false
    ..
    count u64 = byteAt(state.catalog, 0)
    byte1 u64 = byteAt(state.catalog, 1)
    byte2 u64 = byteAt(state.catalog, 2)
    byte3 u64 = byteAt(state.catalog, 3)
    count = count | (byte1 << 8)
    count = count | (byte2 << 16)
    count = count | (byte3 << 24)
    at u64 = 4
    for i u64 = 0 to count:
        if at >= state.catalogSize:
            ret false
        ..
        nameStart := at
        loop at < state.catalogSize && byteAt(state.catalog, at) != 0:
            at = at + 1
        ..
        if at >= state.catalogSize:
            ret false
        ..
        nameLength := at - nameStart
        record := at + 1
        loop record < state.catalogSize && byteAt(state.catalog, record) != 0:
            record = record + 1
        ..
        if record >= state.catalogSize:
            ret false
        ..
        record = record + 1
        if record > state.catalogSize || state.catalogSize - record < 9:
            ret false
        ..
        if equalCStringAt(state.catalog, nameStart, nameLength, name):
            *rva = catalogU64(state.catalog, record)
            *patchLength = byteAt(state.catalog, record + 8)
            ret *patchLength >= 14
        ..
        at = record + 9
    ..
    ret false
..

noctx writeAbsoluteJump(destination ptr, address u64) void:
    unsafe:
        bytes u8* = destination
        bytes[0] = 0xff
        bytes[1] = 0x25
        bytes[2] = 0
        bytes[3] = 0
        bytes[4] = 0
        bytes[5] = 0
        for i u64 = 0 to 8:
            bytes[6 + i] = u64ToU8(address >> (i * 8))
        ..
    ..
..

noctx copyBytes(destination ptr, source ptr, count u64) void:
    unsafe:
        out u8* = destination
        input u8* = source
        for i u64 = 0 to count:
            out[i] = input[i]
        ..
    ..
..

noctx installHook(statePointer ptr, name u8*, replacement ptr, original ptr*) i32:
    if name == none || replacement == none || original == none:
        ret 0
    ..
    rva u64 = 0
    patchLength u8 = 0
    if not findTarget(statePointer, name, addrof rva, addrof patchLength):
        ret 0
    ..
    state ModRuntimeState* = none
    unsafe:
        state = @llvm("reinterpret", statePointer, ModRuntimeState*)
    ..
    target := pointerFromAddress(state.imageBase + rva)
    unsafe:
        targetBytes u8* = target
        if targetBytes[0] == 0xff && targetBytes[1] == 0x25:
            ret 0
        ..
    ..
    span := u8ToU64(patchLength)
    trampoline := native.allocateExecutable(span + 14)
    if trampoline == none:
        ret 0
    ..
    copyBytes(trampoline, target, span)
    writeAbsoluteJump(pointerOffset(trampoline, span), pointerAddress(target) + span)
    protection := native.makeWritable(target, span)
    if protection == 0:
        native.freeExecutable(trampoline, span + 14)
        ret 0
    ..
    writeAbsoluteJump(target, pointerAddress(replacement))
    unsafe:
        targetBytes u8* = target
        for i u64 = 14 to span:
            targetBytes[i] = 0x90
        ..
    ..
    native.flushInstructionCache(target, span)
    native.restoreProtection(target, span, protection)
    unsafe: *original = trampoline ..
    ret 1
..

noctx loadOne(statePointer ptr, path u8*) void:
    handle := native.loadLibrary(path)
    if handle == none:
        ret
    ..
    symbol := native.findSymbol(handle, "magma_mod_init".__data)
    if symbol == none:
        ret
    ..
    initializer noctx fn(ptr, ptr, u64, u64) void = none
    unsafe:
        initializer = @llvm("reinterpret", symbol, noctx fn(ptr, ptr, u64, u64) void)
    ..
    state ModRuntimeState* = none
    unsafe:
        state = @llvm("reinterpret", statePointer, ModRuntimeState*)
    ..
    initializer(addrof state.api, state.catalog, state.catalogSize, state.imageBase)
..

pub noctx initialize() void:
    if not native.hasMods():
        ret
    ..
    statePointer := native.allocateData(sizeof ModRuntimeState)
    if statePointer == none:
        ret
    ..
    unsafe:
        state ModRuntimeState* = @llvm("reinterpret", statePointer, ModRuntimeState*)
        state.catalog = none
        state.catalogSize = 0
        state.imageBase = 0
        state.api.context = statePointer
        state.api.hook = installHook
        if not native.readCatalog(addrof state.catalog, addrof state.catalogSize):
            native.freeData(statePointer)
            ret
        ..
        state.imageBase = native.imageBase(installHook)
    ..
    native.visitMods(loadOne, statePointer)
..
