mod example_mod

use "std:modding" as modding
use "std:io" as io
use "std:context_default" context
use "std:errors" errors
use "std:heap" heap
use "std:executor" executor

# Filled by the host's hook callback before replacementTransform is called.
global originalTransform noctx fn(u32) u32

printHookableFunctions(catalog modding.Catalog) !void:
    iterator := catalog.iterator()
    loop iterator.hasData():
        record := try iterator.next()
        try io.print(record.name)
        try io.print(" : ")
        try io.printLn(record.signature)
    ..
..

noctx replacementTransform(value u32) u32:
    original := originalTransform(value)
    ret original + 1
..

modMain(api modding.ModApi*, catalogBytes u8*, catalogSize u64) !void:
    catalog := try modding.open(api, catalogBytes, catalogSize)

    try printHookableFunctions(catalog)

    installedHook := try catalog.hook("transform", replacementTransform, addrof originalTransform)
..

@export_name("magma_mod_init")
noctx magma_mod_init(api modding.ModApi*, catalogBytes u8*, catalogSize u64, imageBase u64) void:
    ctx = .(
        alloc=heap.allocator(),
        exec=executor.singleThread(),
    )

    err := modMain(api, catalogBytes, catalogSize)
    if err.nok():
        errors.printUncaught(err)
    ..
..
