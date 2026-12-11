mod builder_paged
# Accumulates text in 4 KiB chunks and flattens it when built.

use "std:allocator" alc
use "std:strings" strings
use "std:slices" slices
use "std:memory" mem
use "std:cast" cast
use "std:checked" checked
use "std:strconv" strconv

const PAGE_BYTES u64 = 4096

Chunk(
    next Chunk*
    used u64
    capacity u64
    data ptr
)

pub Builder(
    allocator alc.Allocator
    first Chunk*
    last Chunk*
    totalBytes u64
)

pub new() !$Builder:
    ret Builder(allocator=ctx.alloc, first=none, last=none, totalBytes=0)
..

# Both constructors use the same byte-copying chunk storage.
pub newDirect() !$Builder:
    ret try new()
..

Builder.linkChunk(chunk Chunk*) void:
    if this.last == none:
        this.first = chunk
    else:
        unsafe: this.last.next = chunk ..
    ..
    this.last = chunk
..

Builder.appendCopy(value str) !void:
    length := value.countBytes()
    if length == 0: ret ..
    total := try checked.uAdd(this.totalBytes, length)
    chunk := this.last
    remaining u64 = 0
    if chunk != none:
        unsafe: remaining = chunk.capacity - chunk.used ..
    ..
    if length > remaining:
        capacity := PAGE_BYTES
        if length > capacity: capacity = length ..
        allocation := try this.allocator.alloc(try checked.uAdd(sizeof Chunk, capacity))
        # The payload shares the allocation immediately after the chunk header.
        unsafe:
            chunk = cast.reinterpret[Chunk](allocation)
            data := cast.utop(cast.ptou(allocation) + sizeof Chunk)
            *chunk = Chunk(next=none, used=0, capacity=capacity, data=data)
            this.linkChunk(chunk)
        ..
    ..
    unsafe:
        destination := cast.utop(cast.ptou(chunk.data) + chunk.used)
        mem.copy(strings.toPtr(value), destination, length)
        chunk.used = chunk.used + length
    ..
    this.totalBytes = total
..

# Copies input immediately, so the caller can release it after the append.
Builder.appendBorrowed(value str) !void:
    try this.appendCopy(value)
..

# Consumes the source string after copying its bytes.
Builder.appendOwned(value $str) !void:
    defer value.free()
    try this.appendCopy(value)
..

Builder.addByte(value u8) !void:
    try this.appendCopy(strings.fromPtrNoCopy(addrof value, 1))
..

Builder.appendUint(value u64) !void:
    buffer := [20]u8
    text := try strconv.formatUintInto(value, slices.fromPtr(addrof buffer[0], 20))
    try this.appendCopy(text)
..

Builder.build() !$str:
    result := try strings.alloc(this.totalBytes)
    chunk := this.first
    destination := cast.ptou(strings.toPtr(result))
    unsafe:
        loop chunk != none:
            mem.copy(chunk.data, cast.utop(destination), chunk.used)
            destination = destination + chunk.used
            chunk = chunk.next
        ..
    ..
    ret move result
..

destr Builder.free() void:
    chunk := this.first
    unsafe:
        loop chunk != none:
            next := chunk.next
            this.allocator.free(chunk)
            chunk = next
        ..
    ..
..
