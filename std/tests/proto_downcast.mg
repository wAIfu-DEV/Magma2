mod main

use "std:core" core
use "std:debug_alloc" debug_alloc
use "std:errors" errors
use "std:fake_alloc" fake
use "std:heap" heap
use "std:llvm" low
use "std:stable_list" stable

proto Node(
)

First impl Node(
    value u64
)

Second impl Node(
    value u64
)

Wide impl Node(
    first u128
    second u128
    third u128
)

checkBorrow(node Node*, expected First*) !void:
    borrowed, failure := node.implBorrow[First]()
    if expected == none:
        if failure.ok():
            throw "implBorrow accepted a different concrete type"
        ..
        if failure.code() != errors.ERR_INVALID_TYPE || borrowed != none:
            throw "implBorrow returned the wrong failure result"
        ..
    else:
        if failure.nok() || borrowed != expected:
            throw "implBorrow lost the original implementation address"
        ..
    ..
..

checkCopy(node Node*, expected u64, matches bool) !void:
    value, failure := node.impl[First]()
    if matches:
        if failure.nok() || value.value != expected:
            throw "impl lost the original implementation value"
        ..
    else:
        if failure.ok():
            throw "impl accepted a different concrete type"
        ..
        if failure.code() != errors.ERR_INVALID_TYPE || value.value != 0:
            throw "impl returned the wrong failure result"
        ..
    ..
..

checkDowncasts() !void:
    if sizeof Node != 2 * sizeof ptr:
        throw "proto descriptor does not have two-pointer layout"
    ..
    first := First(value=42)
    second := Second(value=7)
    borrowedFirst := first.protoBorrow[Node]()
    borrowedSecond := second.protoBorrow[Node]()
    try checkBorrow(addrof borrowedFirst, addrof first)
    try checkBorrow(addrof borrowedSecond, none)
    try checkCopy(addrof borrowedFirst, 42, true)
    try checkCopy(addrof borrowedSecond, 0, false)

    boxedFirst := try first.proto[Node]()
    boxedSecond := try second.proto[Node]()
    borrowedBox := try boxedFirst.implBorrow[First]()
    if borrowedBox.value != 42:
        throw "implBorrow lost the boxed implementation value"
    ..
    aliasOfBox := borrowedBox.protoBorrow[Node]()
    if boxedFirst != aliasOfBox || boxedFirst == borrowedFirst:
        throw "proto equality did not preserve implementation identity"
    ..
    try checkBorrow(addrof boxedSecond, none)
    try checkCopy(addrof boxedFirst, 42, true)
    try checkCopy(addrof boxedSecond, 0, false)
..

Tracked impl Node(
    value u64
)

global trackedDrops u64

default destr Tracked.free() void:
    trackedDrops = trackedDrops + this.value
..

makeTrackedBox() !$Node:
    concrete := Tracked(value=1)
    ret try concrete.proto[Node]()
..

checkBoxDrop() !void:
    original := ctx.alloc
    tracker := try debug_alloc.newDefault(original)
    defer tracker.destroy()

    ctx.alloc = tracker.allocator()
    boxed, problem := makeTrackedBox()
    ctx.alloc = original
    if problem.nok():
        throw problem
    ..
    borrowed := try boxed.implBorrow[Tracked]()
    if borrowed.value != 1 || trackedDrops != 0:
        throw "proto conversion did not transfer the concrete value"
    ..

    # Leaving the nested scope drops the moved owner while the tracker is live.
    dropTrackedBox(move boxed)
    if tracker.leakCount() != 0 || tracker.stats().freeCalls != 1 || trackedDrops != 1:
        throw "proto box did not drop through its originating allocator"
    ..

    ctx.alloc = fake.allocator()
    failed, expected := makeTrackedBox()
    ctx.alloc = original
    if expected.ok() || trackedDrops != 2:
        throw "failed proto conversion did not preserve the source cleanup"
    ..
..

dropTrackedBox(boxed $Node) void:
..

BoxHolder impl Node(
    node $Node
)

dropHolder() !void:
    holder := BoxHolder(node=try makeTrackedBox())
..

dropBoxedHolder() !void:
    holder := BoxHolder(node=try makeTrackedBox())
    boxed := try holder.proto[Node]()
..

transferHolderField() !void:
    holder := BoxHolder(node=try makeTrackedBox())
    holder.node = try makeTrackedBox()
    dropTrackedBox(move holder.node)
..

checkAggregateDrop() !void:
    before := trackedDrops
    try dropHolder()
    try dropBoxedHolder()
    try transferHolderField()
    if trackedDrops != before + 4:
        throw "scope exit did not clean up the aggregate's proto field"
    ..
..

checkStoredBoxDrop() !void:
    before := trackedDrops
    list := try stable.new[Node](ctx.alloc, dropTrackedBox)
    onerror list.free()
    try list.push(try makeTrackedBox())
    list.free()
    if trackedDrops != before + 1:
        throw "stable list did not release the boxed element"
    ..
..

checkBoxStorage() !void:
    original := heap.allocator()
    tracker := try debug_alloc.newDefault(original)
    defer tracker.destroy()

    ctx.alloc = tracker.allocator()
    implementation, allocationError := core.allocPrototypeBox(32, 64)
    ctx.alloc = original
    if allocationError.nok():
        throw allocationError
    ..

    aligned := low.ptrToInt(implementation) % 64 == 0
    core.freePrototypeBox(implementation)
    if not aligned || tracker.leakCount() != 0 || tracker.stats().freeCalls != 1:
        throw "proto box lost its alignment or original allocator"
    ..

    ctx.alloc = fake.allocator()
    failedImplementation, expectedError := core.allocPrototypeBox(32, 64)
    ctx.alloc = original
    if expectedError.ok() || failedImplementation != none:
        throw "proto box did not propagate allocation failure"
    ..
..

check() !void:
    try checkDowncasts()
    try checkBoxStorage()
    try checkBoxDrop()
    try checkAggregateDrop()
    try checkStoredBoxDrop()
..

ext testExit exit(status i32) void

main() void:
    failure := check()
    if failure.nok():
        errors.printUncaught(failure)
        testExit(1)
    ..
..
