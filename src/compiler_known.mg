mod compiler_known

# Resolves compiler-owned type names to primitive types for the selected ABI.
use "compiler_platform" platform

global initialized bool = false
global longType str = "i64"
global unsignedLongType str = "u64"
global pointerType str = "u64"
global sizeType str = "u64"
global ptrdiffType str = "i64"
global wcharType str = "i32"

# Cache the ABI decisions once after the driver selects the target triple.
pub initialize() void:
    isWindows := platform.isWindows()
    is32Bit := platform.is32BitTarget()

    if isWindows || is32Bit:
        longType = "i32"
        unsignedLongType = "u32"
    else:
        longType = "i64"
        unsignedLongType = "u64"
    ..

    if is32Bit:
        pointerType = "u32"
        sizeType = "u32"
        ptrdiffType = "i32"
    else:
        pointerType = "u64"
        sizeType = "u64"
        ptrdiffType = "i64"
    ..

    if isWindows:
        wcharType = "u16"
    else:
        wcharType = "i32"
    ..
    initialized = true
..

# Keep lookups cheap; callers initialize this profile once during driver setup.
pub resolve(name str) str:
    if initialized == false:
        initialize()
    ..
    if name == "c.char" || name == "c.signed_char": ret "i8" ..
    if name == "c.unsigned_char": ret "u8" ..
    if name == "c.short": ret "i16" ..
    if name == "c.unsigned_short": ret "u16" ..
    if name == "c.int": ret "i32" ..
    if name == "c.unsigned_int": ret "u32" ..
    if name == "c.long": ret longType ..
    if name == "c.unsigned_long": ret unsignedLongType ..
    if name == "c.long_long": ret "i64" ..
    if name == "c.unsigned_long_long": ret "u64" ..
    if name == "c.pointer": ret pointerType ..
    if name == "c.size_t" || name == "c.uintptr_t": ret sizeType ..
    if name == "c.ptrdiff_t" || name == "c.intptr_t": ret ptrdiffType ..
    if name == "c.time_t": ret "i64" ..
    if name == "c.wchar_t": ret wcharType ..
    ret ""
..
