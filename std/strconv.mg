mod strconv
# Parses numbers and formats primitive values as owned strings.

use "std:allocator" as alc
use "std:strings" as strings
use "std:errors" as errors
use "std:cast" as cast
use "std:slices" as slices

# Parses a non-empty decimal string as u64.
# @complexity O(N)
# @throws invalidArgument for non-digits, empty input, or overflow
# @example
#   value := try strconv.parseUint("184")
pub parseUint(s str) !u64:
    n := s.countBytes()
    if n == 0:
        throw errors.invalidArgument("empty unsigned integer")
    ..
    value u64 = 0
    for i u64 = 0 to n:
        c := strings.byteAt(s, i)
        if c < 48 || c > 57:
            throw errors.invalidArgument("invalid unsigned integer")
        ..
        digit := cast.u8to64(c - 48)
        if value > 1844674407370955161 || (value == 1844674407370955161 && digit > 5):
            throw errors.wouldOverflow("unsigned integer overflow")
        ..
        value = value * 10 + digit
    ..
    ret value
..

# Parses exactly `true` or `false`.
# @complexity O(N)
# @throws invalidArgument for every other spelling
# @example
#   enabled := try strconv.parseBool("true")
pub parseBool(s str) !bool:
    if strings.compare(s, "true"):
        ret true
    elif strings.compare(s, "false"):
        ret false
    ..
    throw errors.invalidArgument("invalid boolean")
..

# Formats an unsigned integer as an owned decimal string.
# @complexity O(log₁₀(value)); O(1) for zero
# @ownership Release the returned string with a.
# @example
#   text := try strconv.formatUint(a, 42)
pub formatUint(value u64) !$str:
    buffer := [20]u8
    ret try strings.copy(try formatUintInto(value, slices.fromPtr(addrof buffer[0], 20)))
..

# Formats value into caller-owned storage and borrows the written suffix.
# The buffer must have room for 20 bytes.
pub formatUintInto(value u64, buffer u8[]) !str:
    if buffer.count() < 20:
        throw errors.invalidArgument("decimal buffer must have at least 20 bytes")
    ..
    remaining := value
    i u64 = 20

    
    loop true:
        i = i - 1
        bounded i < buffer.count():
            buffer[i] = cast.u64to8((remaining % 10) + 48)
        ..
        remaining = remaining / 10
        if remaining == 0:
            break
        ..
    ..
    # JESUS CHRIST
    unsafe:
        base := addrof buffer[i]
        ret strings.fromPtrNoCopy(base, 20 - i)
    ..
..
