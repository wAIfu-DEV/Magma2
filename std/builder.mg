mod builder
# Efficiently constructs owned strings from incrementally appended values.

use "std:allocator" as alc
use "std:strings" as strings
use "std:slices" as slices
use "std:memory" as mem
use "std:cast" as cast
use "std:errors" as errors
use "std:checked" as checked
use "std:writer" as writer
use "std:strconv" as strconv

const FLAG_OWNED u8 = 1
const FLAG_INLINE u8 = 2

Segment(
    value str
    flags u8
)

# Accumulates string fragments before producing one owned string.
pub Builder impl writer.Writer(
    allocator alc.Allocator
    segments ptr
    count u64
    capacity u64
    totalBytes u64
    direct bool
)

# Creates an empty builder that allocates segment storage on its first append.
# @complexity O(1), excluding allocator cost
# @ownership Release with Builder.free.
# @example
#   output := try builder.new()
pub new() !$Builder:
    ret Builder(allocator=ctx.alloc, segments=none, count=0, capacity=0, totalBytes=0, direct=false)
..

# Creates a builder that copies each append into a contiguous byte buffer.
# Borrowed inputs only need to remain valid for the duration of the append.
pub newDirect() !$Builder:
    ret Builder(allocator=ctx.alloc, segments=none, count=0, capacity=0, totalBytes=0, direct=true)
..

# Creates an empty builder and reserves the requested number of segments.
# @complexity O(1), excluding allocator cost
# @ownership Release with Builder.free.
# @example
#   output := try builder.newWithCapacity(8)
pub newWithCapacity(chunkCapacity u64) !$Builder:
    a := ctx.alloc
    if chunkCapacity == 0:
        throw errors.invalidArgument("builder capacity must be positive")
    ..
    ret Builder(
        allocator=a,
        segments=try a.allocT[Segment](chunkCapacity),
        count=0,
        capacity=chunkCapacity,
        totalBytes=0,
        direct=false,
    )
..

Builder.ensureCapacity() !void:
    if this.count < this.capacity:
        ret
    ..
    if this.capacity == 0:
        this.segments = try this.allocator.allocT[Segment](8)
        this.capacity = 8
        ret
    ..
    newCapacity := try checked.uMul(this.capacity, 2)
    segmentPtr Segment* = cast.reinterpret[Segment](this.segments)
    newSegments Segment* = try this.allocator.reallocT[Segment](segmentPtr, newCapacity)
    this.segments = newSegments
    this.capacity = newCapacity
..

Builder.appendDirect(s str) !void:
    byteCount := s.countBytes()
    if byteCount == 0: ret ..
    newTotal := try checked.uAdd(this.totalBytes, byteCount)
    if newTotal > this.capacity:
        capacity := try checked.uMul(this.capacity, 2)
        if capacity < 256: capacity = 256 ..
        if capacity < newTotal: capacity = newTotal ..
        if this.segments == none:
            this.segments = try this.allocator.alloc(capacity)
        else:
            this.segments = try this.allocator.realloc(this.segments, capacity)
        ..
        this.capacity = capacity
    ..
    # SAFETY: capacity covers the old contents and the entire appended range.
    unsafe:
        destination := cast.utop(cast.ptou(this.segments) + this.totalBytes)
        mem.copy(strings.toPtr(s), destination, byteCount)
    ..
    this.totalBytes = newTotal
..

Builder.addBorrowed(s str) !void:
    if this.direct:
        try this.appendDirect(s)
        ret
    ..
    byteCount u64 = s.countBytes()
    newTotal := try checked.uAdd(this.totalBytes, byteCount)
    try this.ensureCapacity()
    # SAFETY: ensureCapacity guarantees segments has capacity for count + 1.
    unsafe:
        segments Segment* = this.segments
        segment := Segment(value=s, flags=0)
        segments[this.count] = segment
    ..
    this.count = this.count + 1
    this.totalBytes = newTotal
..

Builder.addOwned(s $str) !void:
    if this.direct:
        defer s.free()
        try this.appendDirect(s)
        ret
    ..
    onerror s.free()
    byteCount u64 = s.countBytes()
    newTotal := try checked.uAdd(this.totalBytes, byteCount)
    try this.ensureCapacity()
    # SAFETY: ensureCapacity guarantees an unoccupied slot at count; the flag
    # records that releaseCopies owns the transferred string in that slot.
    unsafe:
        segments Segment* = this.segments
        segment := Segment(value=move s, flags=FLAG_OWNED)
        segments[this.count] = segment
    ..
    this.count = this.count + 1
    this.totalBytes = newTotal
..

Builder.addByte(b u8) !void:
    try this.appendCopy(strings.fromPtrNoCopy(addrof b, 1))
..

# Appends a decimal unsigned integer using temporary stack storage.
Builder.appendUint(value u64) !void:
    buffer := [20]u8
    text := try strconv.formatUintInto(value, slices.fromPtr(addrof buffer[0], 20))
    try this.appendCopy(text)
..

# Appends a borrowed segment, or copies it immediately in direct mode.
# @ownership In segmented mode, s must remain valid until build or reset completes.
# @example
#   try output.appendBorrowed("prefix: ")
Builder.appendBorrowed(s str) !void:
    try this.addBorrowed(s)
..

# Transfers an owned string into the builder.
# @complexity Amortized O(1)
# @ownership Direct mode releases s after copying. Segmented mode keeps s until reset or free.
# @example
#   try output.appendOwned(ownedText)
Builder.appendOwned(s $str) !void:
    try this.addOwned(move s)
..

# Copies and appends a string, making the segment independent of s.
# @complexity O(N), where N is the string byte length
# @example
#   try output.appendCopy(temporaryText)
Builder.appendCopy(s str) !void:
    if this.direct:
        try this.appendDirect(s)
        ret
    ..
    byteCount := s.countBytes()
    if byteCount == 0:
        ret
    ..
    newTotal := try checked.uAdd(this.totalBytes, byteCount)
    try this.ensureCapacity()
    # SAFETY: the slot is reserved. Inline bytes fit in the pointer-sized
    # payload, which buildToBuff reads as bytes without dereferencing it.
    unsafe:
        segments Segment* = this.segments
        if byteCount <= sizeof ptr:
            payload ptr = none
            mem.copy(strings.toPtr(s), addrof payload, byteCount)
            segments[this.count] = Segment(value=strings.fromPtrNoCopy(payload, byteCount), flags=FLAG_INLINE)
        else:
            owned str = try strings.copy(s)
            segments[this.count] = Segment(value=move owned, flags=FLAG_OWNED)
        ..
    ..
    this.count = this.count + 1
    this.totalBytes = newTotal
..

# Writes bytes by copying them into an owned segment.
# Writer does not communicate the lifetime of its input, so retaining a
# borrowed segment here would allow the bytes to become invalid before build.
# @complexity O(N), where N is the string byte length
Builder.writeRaw(bytes str) !u64:
    try this.appendCopy(bytes)
    ret bytes.countBytes()
..

# Concatenates all segments into a newly allocated owned string.
# Building does not clear the builder or release copied segments.
# @complexity O(N), where N is the total output byte length
# @ownership Release the returned string with the builder's allocator.
# @example
#   text := try output.build()
Builder.build() !$str:
    if this.totalBytes == 0:
        ret try strings.alloc(0)
    ..
    result str = try strings.alloc(this.totalBytes)
    onerror result.free()
    slc u8[] = slices.fromPtr(strings.toPtr(result), result.countBytes())

    try this.buildToBuff(slc)
    ret move result
..

Builder.buildToBuff(buff u8[]) !void:
    if buff.count() < this.byteCount():
        throw errors.wouldOverflow("buildToBuff would overflow buffer")
    ..

    if this.direct:
        if this.totalBytes > 0:
            unsafe: mem.copy(this.segments, slices.toPtr(buff), this.totalBytes) ..
        ..
        ret
    ..

    out u8* = cast.reinterpret[u8](slices.toPtr(buff))
    offset u64 = 0
    i u64 = 0

    # SAFETY: segments contains count initialized entries, totalBytes is their
    # checked byte sum, and result has exactly totalBytes writable bytes.
    unsafe:
        segments Segment* = this.segments
        loop i < this.count:
            seg Segment = segments[i]
            s := seg.value

            byteCount := s.countBytes()
            destination := cast.utop(cast.ptou(out) + offset)
            if (seg.flags & FLAG_INLINE) != 0:
                payload := strings.toPtr(s)
                mem.copy(addrof payload, destination, byteCount)
            else:
                mem.copy(strings.toPtr(s), destination, byteCount)
            ..
            offset = offset + byteCount
            i = i + 1
        ..
    ..
..

# Returns the byte length of the string that build would produce.
# @complexity O(1)
Builder.byteCount() u64:
    ret this.totalBytes
..

# Reports whether the builder has no segments or, in direct mode, no bytes.
# @complexity O(1)
Builder.isEmpty() bool:
    if this.direct: ret this.totalBytes == 0 ..
    ret this.count == 0
..

Builder.releaseCopies() void:
    # SAFETY: slots below count are initialized; FLAG_OWNED is the occupancy
    # bit for strings owned uniquely by this builder.
    unsafe:
        segments Segment* = this.segments
        for i u64 = 0 to this.count:
            if (segments[i].flags & FLAG_OWNED) != 0:
                segments[i].value.free()
            ..
        ..
    ..
..

# Releases copied and transferred segments while retaining segment capacity.
# @complexity O(S), where S is the number of segments
# @example
#   try output.reset()
Builder.reset() !void:
    this.releaseCopies()
    this.count = 0
    this.totalBytes = 0
..

# Releases all owned segments and the builder's segment storage.
# @complexity O(S), where S is the number of segments
# @example
#   output.free()
destr Builder.free() void:
    this.releaseCopies()
    if this.segments != none:
        this.allocator.free(this.segments)
    ..
    this.count = 0
    this.capacity = 0
    this.totalBytes = 0
..

destr Builder.buildFinal() !$str:
    defer this.free()
    ret try this.build()
..

Builder.writer() writer.Writer:
    ret this.protoBorrow()
..
