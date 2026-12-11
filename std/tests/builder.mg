mod main

use "std:allocator" as allocator
use "std:builder" as builder
use "std:errors" as errors
use "std:heap" as heap
use "std:strings" as strings
use "std:writer" as writer

pub main() !void:
    a allocator.Allocator = heap.allocator()
    value := try builder.new()
    defer value.free()
    if value.isEmpty() == false || value.byteCount() != 0:
        throw errors.failure("new builder is not empty")
    ..
    if value.segments != none || value.capacity != 0:
        throw errors.failure("new builder allocated segment storage")
    ..
    try value.appendBorrowed("checked ")
    if value.segments == none || value.capacity == 0:
        throw errors.failure("first append did not allocate segment storage")
    ..
    try value.appendCopy("builder")
    owned := try strings.copy("!")
    try value.appendOwned(move owned)
    if value.byteCount() != 16 || value.isEmpty():
        throw errors.failure("builder byte count changed")
    ..
    result := try value.build()
    defer result.free()
    if strings.compare(result, "checked builder!") == false:
        throw errors.failure("builder behavior changed")
    ..
    resultPtr u8* = strings.toPtr(result)
    # SAFETY: strings.alloc reserves a trailing terminator after countBytes.
    unsafe:
        if resultPtr[result.countBytes()] != 0:
            throw errors.failure("built string is not null terminated")
        ..
    ..
    try value.reset()
    if value.isEmpty() == false || value.byteCount() != 0:
        throw errors.failure("builder reset changed")
    ..
    output := value.protoBorrow[writer.Writer]()
    if true:
        temporary := try strings.copy("writer copy")
        defer temporary.free()
        writeCount := try output.write(temporary)
        if writeCount != 11:
            throw errors.failure("builder writer count changed")
        ..
    ..
    written := try value.build()
    defer written.free()
    if strings.compare(written, "writer copy") == false:
        throw errors.failure("builder writer did not copy input")
    ..
    try value.reset()
    try value.addBorrowed("borrowed")
    value.releaseCopies()
    try value.reset()
    try value.appendBorrowed("[")
    child := try builder.new()
    defer child.free()
    if true:
        shortText := try strings.copy("12345678")
        defer shortText.free()
        try child.appendCopy(shortText)
    ..
    try child.addByte(58)
    try child.appendUint(0)
    try child.addByte(58)
    try child.appendUint(18446744073709551615)
    childText := try child.build()
    try value.appendOwned(move childText)
    try child.reset()
    try value.appendBorrowed("]")
    transferred := try value.build()
    defer transferred.free()
    if strings.compare(transferred, "[12345678:0:18446744073709551615]") == false:
        throw errors.failure("inline segments changed the output")
    ..
..
