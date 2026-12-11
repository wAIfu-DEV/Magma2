mod debug_alloc
# Thread-safe allocation tracking wrapper with leak inspection and invalid-free rejection.

use "std:allocator" as allocator
use "std:errors" as errors
use "std:memory" as memory
use "std:cast" as cast
use "std:adaptive_spinlock" as adaptive_spinlock

const DEFAULT_CAPACITY u64 = 256
const TOMBSTONE u64 = 18446744073709551615

Entry(
    pointer u8*
    size u64
    id u64
    active bool
)

# Construction options for a debug allocator.
pub Options(
    initialCapacity u64
    canGrow bool
    rejectUntrackedFree bool
)

# Snapshot of allocation counters. allocationBytes and reallocationBytes are
# cumulative requested sizes; metadata bytes describe the current tracking table
# and are not included in liveBytes.
pub Stats(
    liveAllocations u64
    peakAllocations u64
    liveBytes u64
    peakBytes u64
    metadataBytes u64
    lastAllocationId u64
    allocationCalls u64
    allocationBytes u64
    reallocationCalls u64
    reallocationBytes u64
    freeCalls u64
    rejectedFrees u64
    rejectedReallocations u64
)

# One currently live allocation.
pub Leak(
    pointer u8*
    size u64
    id u64
)

# Owned tracking state wrapping a borrowed target allocator.
pub DebugAllocator impl allocator.Allocator(
    target allocator.Allocator*
    entries Entry*
    slots u64*
    capacityValue u64
    slotCapacity u64
    freeHint u64
    count u64
    nextIdValue u64
    options Options
    liveBytesValue u64
    peakCount u64
    peakBytesValue u64
    allocationCallsValue u64
    allocationBytesValue u64
    reallocationCallsValue u64
    reallocationBytesValue u64
    freeCallsValue u64
    rejectedFreesValue u64
    rejectedReallocationsValue u64
    guard adaptive_spinlock.AdaptiveSpinLock
)

findEntry(debug DebugAllocator*, pointer u8*) Entry*:
    if pointer == none || debug.slotCapacity == 0:
        ret none
    ..
    slot := (cast.ptou(pointer) ^ (cast.ptou(pointer) >> 17) ^ (cast.ptou(pointer) >> 31)) % debug.slotCapacity
    probes u64 = 0
    unsafe:
        loop probes < debug.slotCapacity:
            value := debug.slots[slot]
            if value == 0:
                ret none
            ..
            if value != TOMBSTONE:
                index := value - 1
                if debug.entries[index].active && debug.entries[index].pointer == pointer:
                    ret addrof debug.entries[index]
                ..
            ..
            slot = (slot + 1) % debug.slotCapacity
            probes = probes + 1
        ..
    ..
    ret none
..

insertSlot(slots u64*, slotCapacity u64, pointer u8*, entryIndex u64) void:
    slot := (cast.ptou(pointer) ^ (cast.ptou(pointer) >> 17) ^ (cast.ptou(pointer) >> 31)) % slotCapacity
    firstTombstone u64 = slotCapacity
    probes u64 = 0
    unsafe:
        loop probes < slotCapacity:
            value := slots[slot]
            if value == TOMBSTONE && firstTombstone == slotCapacity:
                firstTombstone = slot
            ..
            if value == 0:
                if firstTombstone != slotCapacity: slot = firstTombstone ..
                slots[slot] = entryIndex + 1
                ret
            ..
            slot = (slot + 1) % slotCapacity
            probes = probes + 1
        ..
        if firstTombstone != slotCapacity:
            slots[firstTombstone] = entryIndex + 1
        ..
    ..
..

removeSlot(debug DebugAllocator*, pointer u8*, entryIndex u64) void:
    slot := (cast.ptou(pointer) ^ (cast.ptou(pointer) >> 17) ^ (cast.ptou(pointer) >> 31)) % debug.slotCapacity
    probes u64 = 0
    unsafe:
        loop probes < debug.slotCapacity:
            value := debug.slots[slot]
            if value == 0:
                ret
            ..
            if value == entryIndex + 1:
                debug.slots[slot] = TOMBSTONE
                ret
            ..
            slot = (slot + 1) % debug.slotCapacity
            probes = probes + 1
        ..
    ..
..

findFreeEntry(debug DebugAllocator*) Entry*:
    for i u64 = debug.freeHint to debug.capacityValue:
        # SAFETY: entries is allocated for capacityValue Entry objects.
        unsafe:
            if debug.entries[i].active == false:
                debug.freeHint = i
                ret addrof debug.entries[i]
            ..
        ..
    ..
    for i u64 = 0 to debug.freeHint:
        unsafe:
            if debug.entries[i].active == false:
                debug.freeHint = i
                ret addrof debug.entries[i]
            ..
        ..
    ..
    ret none
..

grow(debug DebugAllocator*) !void:
    target := debug.target
    if debug.options.canGrow == false:
        throw errors.outOfMemory("debug allocator tracking capacity exhausted")
    ..
    maxU64 u64 = 0 - 1
    if debug.capacityValue > maxU64 / 2:
        throw errors.wouldOverflow("debug allocator tracking capacity overflow")
    ..
    newCapacity := debug.capacityValue * 2
    if debug.slotCapacity > maxU64 / 2:
        throw errors.wouldOverflow("debug allocator index capacity overflow")
    ..
    newSlotCapacity := debug.slotCapacity * 2
    if sizeof Entry != 0 && newCapacity > maxU64 / sizeof Entry:
        throw errors.wouldOverflow("debug allocator metadata size overflow")
    ..
    newEntries := try target.allocT[Entry](newCapacity)
    onerror target.free(newEntries)
    newSlots := try target.allocT[u64](newSlotCapacity)
    onerror target.free(newSlots)
    memory.set(newEntries, newCapacity * sizeof Entry, 0)
    memory.set(newSlots, newSlotCapacity * sizeof u64, 0)
    i u64 = 0
    writeIndex u64 = 0
    loop i < debug.capacityValue:
        # SAFETY: both metadata arrays have their recorded capacities; writeIndex
        # never exceeds the number of active entries already visited.
        unsafe:
            if debug.entries[i].active:
                newEntries[writeIndex] = debug.entries[i]
                insertSlot(newSlots, newSlotCapacity, debug.entries[i].pointer, writeIndex)
                writeIndex = writeIndex + 1
            ..
        ..
        i = i + 1
    ..
    target.free(debug.entries)
    target.free(debug.slots)
    debug.entries = newEntries
    debug.slots = newSlots
    debug.capacityValue = newCapacity
    debug.slotCapacity = newSlotCapacity
    debug.freeHint = writeIndex
..

reserveEntry(debug DebugAllocator*) !Entry*:
    entry := findFreeEntry(debug)
    if entry != none && debug.count + 1 <= debug.slotCapacity / 2:
        ret entry
    ..
    try grow(debug)
    ret findFreeEntry(debug)
..

record(debug DebugAllocator*, entry Entry*, pointer u8*, size u64, id u64) void:
    entry.pointer = pointer
    entry.size = size
    entry.id = id
    entry.active = true
    index := (cast.ptou(entry) - cast.ptou(debug.entries)) / sizeof Entry
    debug.freeHint = index + 1
    if debug.freeHint >= debug.capacityValue: debug.freeHint = 0 ..
    insertSlot(debug.slots, debug.slotCapacity, pointer, index)
    debug.count = debug.count + 1
    debug.liveBytesValue = debug.liveBytesValue + size
    if debug.count > debug.peakCount:
        debug.peakCount = debug.count
    ..
    if debug.liveBytesValue > debug.peakBytesValue:
        debug.peakBytesValue = debug.liveBytesValue
    ..
..

debugAlloc(raw ptr, byteCount u64) !u8*:
    debug DebugAllocator*
    # SAFETY: allocator callbacks receive the DebugAllocator installed by allocator().
    unsafe:
        debug = raw
    ..
    if byteCount == 0:
        throw errors.invalidArgument("debug allocation size must be greater than zero")
    ..
    entry := try reserveEntry(debug)
    target := debug.target
    pointer := try target.alloc(byteCount)
    id := debug.nextIdValue + 1
    debug.nextIdValue = id
    record(debug, entry, pointer, byteCount, id)
    debug.allocationCallsValue = debug.allocationCallsValue + 1
    debug.allocationBytesValue = debug.allocationBytesValue + byteCount
    ret pointer
..

debugFree(raw ptr, pointer u8*) void:
    if pointer == none:
        ret
    ..
    debug DebugAllocator*
    # SAFETY: allocator callbacks receive the DebugAllocator installed by allocator().
    unsafe:
        debug = raw
    ..
    entry := findEntry(debug, pointer)
    target := debug.target
    if entry == none:
        debug.rejectedFreesValue = debug.rejectedFreesValue + 1
        # When untracked frees are allowed, preserve ordinary allocator
        # behavior for blocks obtained before this wrapper was installed.
        if debug.options.rejectUntrackedFree == false:
            target.free(pointer)
            debug.freeCallsValue = debug.freeCallsValue + 1
        ..
        ret
    ..
    size := entry.size
    index := (cast.ptou(entry) - cast.ptou(debug.entries)) / sizeof Entry
    removeSlot(debug, pointer, index)
    target.free(pointer)
    entry.pointer = none
    entry.size = 0
    entry.id = 0
    entry.active = false
    if index < debug.freeHint: debug.freeHint = index ..
    debug.count = debug.count - 1
    debug.liveBytesValue = debug.liveBytesValue - size
    debug.freeCallsValue = debug.freeCallsValue + 1
..

debugRealloc(raw ptr, pointer u8*, byteCount u64) !u8*:
    debug DebugAllocator*
    # SAFETY: allocator callbacks receive the DebugAllocator installed by allocator().
    unsafe:
        debug = raw
    ..
    if pointer == none:
        ret try debugAlloc(raw, byteCount)
    ..
    if byteCount == 0:
        throw errors.invalidArgument("debug allocation size must be greater than zero")
    ..
    entry := findEntry(debug, pointer)
    if entry == none:
        debug.rejectedReallocationsValue = debug.rejectedReallocationsValue + 1
        if debug.options.rejectUntrackedFree == false:
            replacement := try debug.target.realloc(pointer, byteCount)
            debug.reallocationCallsValue = debug.reallocationCallsValue + 1
            debug.reallocationBytesValue = debug.reallocationBytesValue + byteCount
            ret replacement
        ..
        throw errors.invalidArgument("block is not tracked by debug allocator")
    ..
    oldSize := entry.size
    target := debug.target
    replacement := try target.realloc(pointer, byteCount)
    index := (cast.ptou(entry) - cast.ptou(debug.entries)) / sizeof Entry
    removeSlot(debug, pointer, index)
    entry.pointer = replacement
    entry.size = byteCount
    insertSlot(debug.slots, debug.slotCapacity, replacement, index)
    if byteCount >= oldSize:
        debug.liveBytesValue = debug.liveBytesValue + (byteCount - oldSize)
    else:
        debug.liveBytesValue = debug.liveBytesValue - (oldSize - byteCount)
    ..
    if debug.liveBytesValue > debug.peakBytesValue:
        debug.peakBytesValue = debug.liveBytesValue
    ..
    debug.reallocationCallsValue = debug.reallocationCallsValue + 1
    debug.reallocationBytesValue = debug.reallocationBytesValue + byteCount
    ret replacement
..

DebugAllocator.alloc(byteCount u64) !$u8*:
    this.guard.lock()
    defer this.guard.unlock()
    ret try debugAlloc(this, byteCount)
..

DebugAllocator.realloc(pointer ptr, byteCount u64) !$u8*:
    this.guard.lock()
    defer this.guard.unlock()
    ret try debugRealloc(this, cast.reinterpret[u8](pointer), byteCount)
..

DebugAllocator.free(pointer ptr) void:
    this.guard.lock()
    defer this.guard.unlock()
    debugFree(this, cast.reinterpret[u8](pointer))
..

# Creates a debug allocator with explicit tracking behavior.
pub new(target allocator.Allocator, options Options) !$DebugAllocator:
    if options.initialCapacity == 0:
        throw errors.invalidArgument("debug allocator capacity must be greater than zero")
    ..
    maxU64 u64 = 0 - 1
    if sizeof Entry != 0 && options.initialCapacity > maxU64 / sizeof Entry:
        throw errors.wouldOverflow("debug allocator metadata size overflow")
    ..
    if options.initialCapacity > maxU64 / 2:
        throw errors.wouldOverflow("debug allocator index capacity overflow")
    ..
    entries := try target.allocT[Entry](options.initialCapacity)
    onerror target.free(entries)
    memory.set(entries, options.initialCapacity * sizeof Entry, 0)
    slotCapacity := options.initialCapacity * 2
    slots := try target.allocT[u64](slotCapacity)
    onerror target.free(slots)
    memory.set(slots, slotCapacity * sizeof u64, 0)
    targetPtr := try target.allocT[allocator.Allocator](1)
    onerror target.free(targetPtr)
    unsafe:
        *targetPtr = target
    ..
    ret DebugAllocator(
        target=targetPtr,
        entries=entries,
        slots=slots,
        capacityValue=options.initialCapacity,
        slotCapacity=slotCapacity,
        freeHint=0,
        count=0,
        nextIdValue=0,
        options=options,
        liveBytesValue=0,
        peakCount=0,
        peakBytesValue=0,
        allocationCallsValue=0,
        allocationBytesValue=0,
        reallocationCallsValue=0,
        reallocationBytesValue=0,
        freeCallsValue=0,
        rejectedFreesValue=0,
        rejectedReallocationsValue=0,
        guard=adaptive_spinlock.new(),
    )
..

# Creates a growing debug allocator with 256 initial entries that rejects
# untracked frees.
pub newDefault(target allocator.Allocator) !$DebugAllocator:
    options := Options(initialCapacity=DEFAULT_CAPACITY, canGrow=true, rejectUntrackedFree=true)
    ret try new(target, options)
..

# Returns a non-owning allocator view. DebugAllocator must remain at a stable
# address and outlive the returned value.
DebugAllocator.allocator() allocator.Allocator:
    ret this.protoBorrow()
..

# Builds a borrowed allocator view from an explicit stable implementation
# pointer. This is useful when the DebugAllocator is stored as a pointer field
# inside another owner.
pub noctx allocatorView(debug DebugAllocator*) allocator.Allocator:
    ret debug.protoBorrow()
..

DebugAllocator.stats() Stats:
    this.guard.lock()
    defer this.guard.unlock()
    ret Stats(
        liveAllocations=this.count,
        peakAllocations=this.peakCount,
        liveBytes=this.liveBytesValue,
        peakBytes=this.peakBytesValue,
        metadataBytes=this.capacityValue * sizeof Entry + this.slotCapacity * sizeof u64,
        lastAllocationId=this.nextIdValue,
        allocationCalls=this.allocationCallsValue,
        allocationBytes=this.allocationBytesValue,
        reallocationCalls=this.reallocationCallsValue,
        reallocationBytes=this.reallocationBytesValue,
        freeCalls=this.freeCallsValue,
        rejectedFrees=this.rejectedFreesValue,
        rejectedReallocations=this.rejectedReallocationsValue,
    )
..

DebugAllocator.leakCount() u64:
    this.guard.lock()
    defer this.guard.unlock()
    ret this.count
..

# Frees every currently tracked user allocation. The owner must first ensure no
# live pointers are still in use. Tracking metadata remains valid until destroy.
DebugAllocator.freeAllTracked() void:
    this.guard.lock()
    defer this.guard.unlock()
    target := this.target
    unsafe:
        for i u64 = 0 to this.capacityValue:
            if this.entries[i].active:
                removeSlot(this, this.entries[i].pointer, i)
                target.free(this.entries[i].pointer)
                this.entries[i].pointer = none
                this.entries[i].size = 0
                this.entries[i].id = 0
                this.entries[i].active = false
            ..
        ..
    ..
    this.count = 0
    this.liveBytesValue = 0
    this.freeHint = 0
..

# Returns the live allocation at a dense leak index from zero to leakCount - 1.
DebugAllocator.leak(index u64) !Leak:
    this.guard.lock()
    defer this.guard.unlock()
    if index >= this.count:
        throw errors.outOfBounds("debug allocator leak index is out of bounds")
    ..
    seen u64 = 0
    # SAFETY: entries points to capacityValue initialized metadata records.
    unsafe:
        for i u64 = 0 to this.capacityValue:
            if this.entries[i].active:
                if seen == index:
                    ret Leak(pointer=this.entries[i].pointer, size=this.entries[i].size, id=this.entries[i].id)
                ..
                seen = seen + 1
            ..
        ..
    ..
    throw errors.outOfBounds("debug allocator leak index is out of bounds")
..

# Releases tracking metadata. Live user allocations are intentionally left
# untouched so their pointers are not invalidated implicitly.
destr DebugAllocator.destroy() void:
    # The guard serializes in-flight operations. The owner must still stop all
    # allocator users before destroying the state.
    this.guard.lock()
    defer this.guard.unlock()
    target := this.target
    if this.entries != none:
        target.free(this.entries)
    ..
    if this.slots != none:
        target.free(this.slots)
    ..
    if this.target != none:
        target.free(this.target)
    ..
    this.target = none
    this.entries = none
    this.slots = none
    this.capacityValue = 0
    this.slotCapacity = 0
..
