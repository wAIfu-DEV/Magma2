# Example Magma mod

[`example_mod.mg`](example_mod.mg) uses `std:modding` to hook the cataloged
function named `transform`. Its signature must be
`noctx fn(value: u32) -> u32`. The replacement calls the original through the
trampoline and returns the result plus one. Set the name passed to
`Catalog.hook` to the exact symbol in the host's embedded catalog. At startup,
the example also prints every hookable symbol and its signature by iterating
the catalog.

The host passes the API table and catalog bytes directly to the exported
`magma_mod_init` function. `modding.open` validates the catalog once, and
`Catalog.hook` finds the exact name and requests the hook. Each catalog record
exposes the target's signature so the replacement's parameter and return types
can be matched before installing the hook.

Because the exported C entrypoint is `noctx`, the example initializes a
mod-local null context and delegates catalog printing and hook setup to the
contextful `modMain`. This initialization context is separate from the host
context forwarded to contextful hooked functions.

For contextful targets, use ordinary Magma function types for the replacement
and original slot. The hidden host context pointer is forwarded automatically;
the `ctx: ptr` shown in the catalog is part of the lowered ABI, not a source
parameter. The hook API does not verify that the replacement matches the
catalog signature, so a `noctx` mismatch can corrupt the call.

## Build the host

Enable mod support when building the host:

```sh
./magma --modding-feature --output build/host path/to/host.mg
```

Only emitted functions that the compiler can currently patch appear in the
catalog. A function may be absent if it was inlined, removed, too short, or
starts with instructions the detour cannot relocate.

## Build and install the mod

Linux:

```sh
mkdir -p mods
./magma --emit dll --output mods/example.so examples/modding/example_mod.mg
./build/host
```

Windows, using the x86-64 MinGW target:

```sh
mkdir -p mods
./magma --target x86_64-w64-windows-gnu --emit dll \
  --output mods/example.dll examples/modding/example_mod.mg
build/host.exe
```

Run the host from the directory containing `mods/`. The runtime keeps the mod
library and catalog storage alive for the process lifetime; the current
prototype has no unload operation or hook chaining.

[`example_mod.c`](example_mod.c) is a C equivalent for callers that prefer the
header-based API. The Magma version imports the same catalog and hook helpers
from `std:modding`.
