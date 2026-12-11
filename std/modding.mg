mod modding

# Magma-facing helpers around the native mod entrypoint ABI.
use "std:errors" as errors

pub ModApi(
    context ptr
    hook noctx fn(ptr, u8*, ptr, ptr*) i32
)

# A borrowed view over the catalog passed to magma_mod_init.
pub Catalog(
    api ModApi*
    data u8*
    size u64
    hookCount u32
)

# Decoded record. The strings borrow the host's catalog storage.
pub Hook(
    name str
    signature str
    rva u64
    patchSpan u8
)

# Mutable cursor borrowing the catalog's bytes.
pub HookIterator(
    catalog Catalog
    cursor u8*
    remaining u32
)

noctx errorValue(code u32, message str) error:
    messageLength u16 = @llvm("trunc", message.__byteCount, u16)
    ret error(__message=message.__data, __code=code, __traceSlot=0, __messageLength=messageLength)
..

noctx pointerOffset(pointer ptr, offset u64) ptr:
    offsetI64 i64 = @llvm("bitcast", offset, i64)
    ret @llvm("offset", pointer, offsetI64, ptr)
..

noctx pointerAddress(pointer ptr) u64:
    ret @llvm("ptrtoint", pointer, u64)
..

noctx readU32LE(data u8*) u32:
    result u32 = 0
    for index u32 = 0 to 4:
        byte u32 = data[index]
        result = result | (byte << (index * 8))
    ..
    ret result
..

noctx readU64LE(data u8*) u64:
    result u64 = 0
    for index u64 = 0 to 8:
        byte u64 = data[index]
        result = result | (byte << (index * 8))
    ..
    ret result
..

noctx catalogString(data u8*, start u64, length u64) str:
    returnData u8* = pointerOffset(data, start)
    ret str(__data=returnData, __byteCount=length, __allocatorImpl=none, __allocatorVtable=none)
..

pub noctx HookIterator.hasData() bool:
    ret this.remaining != 0
..

# Decodes the next record. Catalog.open validates the whole range first;
# next still checks bounds so a corrupted or modified catalog fails safely.
pub noctx HookIterator.next() !Hook:
    if this.remaining == 0:
        throw errorValue(errors.ERR_OUT_OF_BOUNDS, "catalog iterator is exhausted")
    ..

    catalog := this.catalog
    baseAddress := pointerAddress(catalog.data)
    cursorAddress := pointerAddress(this.cursor)
    if cursorAddress < baseAddress:
        throw errorValue(errors.ERR_FAIL, "catalog iterator cursor is invalid")
    ..
    offset := cursorAddress - baseAddress
    if offset >= catalog.size:
        throw errorValue(errors.ERR_FAIL, "catalog record is truncated")
    ..

    nameStart := offset
    loop offset < catalog.size && catalog.data[offset] != 0:
        offset = offset + 1
    ..
    if offset >= catalog.size:
        throw errorValue(errors.ERR_FAIL, "catalog record has an unterminated name")
    ..
    nameLength := offset - nameStart
    signatureStart := offset + 1
    offset = signatureStart
    loop offset < catalog.size && catalog.data[offset] != 0:
        offset = offset + 1
    ..
    if offset >= catalog.size:
        throw errorValue(errors.ERR_FAIL, "catalog record has an unterminated signature")
    ..
    signatureLength := offset - signatureStart
    recordOffset := offset + 1
    if recordOffset > catalog.size || catalog.size - recordOffset < 9:
        throw errorValue(errors.ERR_FAIL, "catalog record is truncated")
    ..

    value := Hook(
        name=catalogString(catalog.data, nameStart, nameLength),
        signature=catalogString(catalog.data, signatureStart, signatureLength),
        rva=readU64LE(pointerOffset(catalog.data, recordOffset)),
        patchSpan=catalog.data[recordOffset + 8],
    )
    this.cursor = pointerOffset(catalog.data, recordOffset + 9)
    this.remaining = this.remaining - 1
    ret value
..

# Opens and validates the non-owning view supplied to magma_mod_init.
pub noctx open(api ModApi*, data u8*, size u64) !Catalog:
    if api == none || api.hook == none || data == none || size < 4:
        throw errorValue(errors.ERR_INVALID_ARG, "invalid mod API or catalog bytes")
    ..
    hookCount := readU32LE(data)
    result := Catalog(api=api, data=data, size=size, hookCount=hookCount)
    cursor := result.iterator()
    for index u32 = 0 to hookCount:
        ignored := try cursor.next()
    ..
    baseAddress := pointerAddress(data)
    cursorAddress := pointerAddress(cursor.cursor)
    if cursorAddress < baseAddress || cursorAddress - baseAddress != size:
        throw errorValue(errors.ERR_FAIL, "catalog has trailing or malformed bytes")
    ..
    ret result
..

# Creates a cursor borrowing this catalog's storage.
pub noctx Catalog.iterator() HookIterator:
    catalog Catalog = *this
    ret HookIterator(
        catalog=catalog,
        cursor=pointerOffset(catalog.data, 4),
        remaining=catalog.hookCount,
    )
..

noctx sameString(left str, right str) bool:
    if left.__data == none || right.__data == none || left.__byteCount != right.__byteCount:
        ret false
    ..
    for index u64 = 0 to left.__byteCount:
        if left.__data[index] != right.__data[index]:
            ret false
        ..
    ..
    ret true
..

# Looks up an exact symbol name.
pub noctx Catalog.find(name str) !Hook:
    hooks := this.iterator()
    loop hooks.hasData():
        hook := try hooks.next()
        if sameString(hook.name, name):
            ret hook
        ..
    ..
    throw errorValue(errors.ERR_NOT_FOUND, "hookable function was not found in the catalog")
..

# Installs a typed replacement and stores the original trampoline in original.
pub noctx Catalog.hook[Fn](name str, replacement Fn, original Fn*) !Hook:
    if this.api == none || this.api.hook == none || original == none:
        throw errorValue(errors.ERR_INVALID_ARG, "invalid mod API or original-function slot")
    ..
    target := try this.find(name)
    replacementPointer ptr = @llvm("bitcast", replacement, ptr)
    originalPointer ptr* = @llvm("bitcast", original, ptr*)
    if this.api.hook(this.api.context, target.name.__data, replacementPointer, originalPointer) == 0:
        throw errorValue(errors.ERR_FAIL, "host failed to install the hook")
    ..
    ret target
..
