# Native mods (prototype)

## Enable mod support

Mod support is opt-in with `--modding-feature`. It is disabled by default, and
`--naked` disables it even when both flags are supplied. The current runtime
supports x86-64 Linux (`.so`) and Windows (`.dll`).

At startup, before the program's Magma `main`, the runtime checks for libraries
in a `mods/` directory relative to the process working directory. If it finds
none, it returns without opening the executable or reading the catalog. If it
finds libraries, it reads the catalog embedded at the end of the executable,
loads each library, and calls its exported `magma_mod_init` function. Libraries
remain loaded for the process lifetime.

## Mod entrypoint and hook API

Magma mods can import `std:modding`. Open the borrowed catalog once, iterate
records with `hasData` and `next`, and hook a name through the typed
`Catalog.hook` method. Names and signatures are non-owning Magma `str` views.
The C ABI remains at the exported entrypoint boundary:

```mg
use "std:modding" as modding
use "std:io" as io
use "std:context_default" context
use "std:errors" errors

printHooks(catalog modding.Catalog) !void:
    hooks := catalog.iterator()
    loop hooks.hasData():
        hook := try hooks.next()
        try io.print(hook.name)
        try io.print(" : ")
        try io.printLn(hook.signature)
    ..
..

modMain(api modding.ModApi*, data u8*, size u64) !void:
    catalog := try modding.open(api, data, size)
    try printHooks(catalog)
    # catalog.hook("target-symbol", replacement, addrof original)
..

@export_name("magma_mod_init")
noctx magma_mod_init(api modding.ModApi*, data u8*, size u64, imageBase u64) void:
    # The C entrypoint has no Magma context. This mod-local context is for
    # contextful helpers such as std:io during initialization.
    ctx = context.newNull()
    initError := modMain(api, data, size)
    if initError.nok():
        errors.printUncaught(initError)
    ..
..
```

[`example_mod.mg`](../examples/modding/example_mod.mg) prints each catalog
entry and installs a typed hook.

Native mods can include [`magma_mod.h`](../include/magma_mod.h) and export the
same entrypoint with a C ABI:

Include [`magma_mod.h`](../include/magma_mod.h) and export the entrypoint:

```c
void magma_mod_init(const MagmaModApi *api,
                    const unsigned char *catalog,
                    size_t catalog_size,
                    uintptr_t image_base);
```

The catalog contains a little-endian `u32` record count, followed by that many
records. Each record contains a null-terminated function symbol name, a
null-terminated ABI-oriented signature, a little-endian `u64` RVA relative to
`image_base`, and a `u8` detour span. For example, a no-context function might
have the signature `noctx fn(value: u32) -> u32`; contextful functions include
their hidden `ctx: ptr` argument, and methods include their receiver. Generic
specializations report their concrete argument and return types. The
executable ends with an `u64` file offset to the catalog and the eight-byte
`MGMODC02` marker. The catalog pointer and bytes remain valid while the host
process runs.

The header provides allocation-free catalog helpers. Use
`magma_mod_hook_by_name` for the common case; it validates the catalog passed
to the entrypoint, finds the exact symbol, and asks the host to install the
hook:

```c
static uint32_t (*original_update)(uint32_t value);

static uint32_t replacement_update(uint32_t value) {
  return original_update(value) + 1;
}

/* In magma_mod_init: */
int installed = magma_mod_hook_by_name(
    api, catalog, catalog_size, "catalog-symbol-name",
    (void *)replacement_update, (void **)&original_update);
```

For custom selection logic, `magma_mod_catalog_open` creates a non-owning
catalog view, `magma_mod_catalog_next` enumerates records, and
`magma_mod_catalog_find` looks up an exact symbol and returns its RVA and patch
span. Returned names, signatures, and views refer to the entrypoint's catalog
bytes.

This is a native ABI. A replacement must use the target's exact lowered
signature and calling convention. Ordinary Magma functions may receive a
hidden context pointer; methods also receive a receiver. `noctx` functions do
not receive Magma's hidden context. Match the actual lowered arguments, not
only the source-level parameters.

For a contextful target, the catalog signature starts with `ctx: ptr`, for
example `fn(ctx: ptr, value: u32) -> u32`. The detour does not consume or alter
that argument: the host's context pointer reaches the replacement, and the
trampoline receives it when the replacement calls the original. In Magma, use
an ordinary contextful function type for both the replacement and original
slot; the compiler supplies the hidden pointer automatically:

```mg
global originalUpdate fn(u32) u32

fn replacementUpdate(value u32) u32:
    result := originalUpdate(value)
    ret result + 1
..

# In magma_mod_init, after opening the catalog:
installed modding.Hook, hookError error = catalog.hook(
    "catalog-symbol-name", replacementUpdate, addrof originalUpdate)
```

The equivalent C function includes the hidden pointer explicitly and must
forward it to the original trampoline:

```c
static uint32_t (*original_update)(void *magma_context, uint32_t value);

static uint32_t replacement_update(void *magma_context, uint32_t value) {
  return original_update(magma_context, value) + 1;
}
```

The hook API does not compare the replacement's type with the catalog
signature. A `noctx`/contextful mismatch shifts the machine-level arguments and
can cause undefined behavior. The context is host-owned and opaque; using it
with context-dependent Magma APIs assumes the mod and host use a compatible
Magma context ABI. The mod-local context initialized in `magma_mod_init` is
separate; it is for initialization work and does not replace the context passed
to a contextful hook. Signatures name user-defined aggregate types but do not
include their definitions or provide a stable cross-build ID. Mods should be
built for the exact host build and check both target names and signatures.

`api->hook` returns nonzero on success and writes a callable original
trampoline to the supplied pointer. The runtime supports one replacement per
target. A later attempt to hook an already patched target fails; hooks do not
chain. There is no unhook or live-unload API. Keep the library loaded for the
host's lifetime.

## Which functions can be hooked

The compiler does not change function lowering or disable inlining. A call is
intercepted only if it reaches the function's emitted entrypoint; inlined copies
are unaffected. The post-link analyzer lists only emitted x86-64 entries where
it can decode a complete, safe instruction span of at least 14 bytes. Entries
that are too short, or whose detour span contains unsupported relative
control-flow or RIP-relative references, are omitted. A function absent from
the catalog cannot be hooked by this runtime.

The runtime installs a 14-byte absolute entry jump and copies the displaced
instructions into an executable trampoline before jumping back to the original
function. It trusts the build-time catalog's instruction analysis. A hook can
still fail if memory protection or executable-memory allocation fails.

Native mods execute in the host process with its privileges; they are trusted
code, not sandboxed plugins.
