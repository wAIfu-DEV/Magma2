mod main
use "std:cast" as cast
use "std:errors" as errors
truncateNumber[T, K](value T) K:
    ret @cast_number_trunc(T, K, value)
..

keepCount[T](value T, count u32) u32:
    ret count
..

pub main() !void:
    value u64 = 42
    pointer ptr = addrof value
    typed u64* = cast.reinterpret[u64](pointer)
    if *typed != 42 || cast.utop(cast.ptou(pointer)) != pointer:
        throw errors.failure("pointer cast behavior changed")
    ..
    if cast.itou(-1) != 0 - 1 || cast.utoi(7) != 7:
        throw errors.failure("signed cast behavior changed")
    ..
    if cast.u128to64(cast.u64to128(42)) != 42 || cast.i128to64(cast.i64to128(-42)) != -42:
        throw errors.failure("wide cast behavior changed")
    ..
    if cast.itof(-4) != -4.0 || cast.utof(4) != 4.0 || cast.ftoi(-4.0) != -4 || cast.ftou(4.0) != 4:
        throw errors.failure("float cast behavior changed")
    ..
    if cast.i32to64(-7) != -7 || cast.i16to64(-7) != -7 || cast.i8to64(-7) != -7:
        throw errors.failure("signed widening changed")
    ..
    if cast.u32to64(7) != 7 || cast.u16to64(7) != 7 || cast.u8to64(7) != 7:
        throw errors.failure("unsigned widening changed")
    ..
    if cast.u32toi32(7) != 7:
        throw errors.failure("same-width signed conversion changed")
    ..
    if cast.i64to32(-7) != -7 || cast.i64to16(-7) != -7 || cast.i64to8(258) != 2:
        throw errors.failure("signed narrowing changed")
    ..
    if cast.u64to32(7) != 7 || cast.u64to16(65537) != 1 || cast.u64to8(258) != 2:
        throw errors.failure("cast behavior changed")
    ..
    bits u64 = 4294967295
    if truncateNumber[u64, i32](bits) != -1 || @cast_number_lossy(u64, i32, bits) != -1:
        throw errors.failure("number cast lost the low bits during narrowing")
    ..
    if @cast_number_ext(i8, i32, -1) != -1 || @cast_number_ext(u8, i32, 255) != 255:
        throw errors.failure("number extension ignored source signedness")
    ..
    if @cast_number_safe(i32, f64, -2147483648) != -2147483648.0:
        throw errors.failure("safe integer-to-float cast changed the value")
    ..
    if @cast_number_lossy(u64, f32, 16777217) != 16777216.0:
        throw errors.failure("lossy integer-to-float cast rounded incorrectly")
    ..
    if @cast_number_safe(f32, f64, 1.5) != 1.5 || @cast_number_lossy(f64, f32, 1.00000001) != 1.0:
        throw errors.failure("floating-point number cast changed the expected value")
    ..
    inferred i32 = cast.numLossy(bits)
    if inferred != -1:
        throw errors.failure("number cast did not infer its destination from the variable type")
    ..
    if keepCount(bits, cast.numLossy(bits)) != 4294967295:
        throw errors.failure("number cast did not infer its destination from the parameter type")
    ..
    nested := cast.numLossy[u64, i32](cast.numLossy[u32, u64](4294967295))
    if nested != -1:
        throw errors.failure("nested casts did not keep separate generic bindings")
    ..
..
