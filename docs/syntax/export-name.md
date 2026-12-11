# `@export_name`

## Summary

`@export_name` gives a top-level function a stable native symbol name. In a
`--emit dll` build, that function is exported from the resulting shared library.
The function remains an ordinary Magma function internally; the annotation
does not add a call-time check or change its body lowering.

## Syntax

```mg
@export_name("symbol_name", "C")
noctx functionName(argument Type, ...) ReturnType:
    # body
..
```

Native exports must be concrete module-level functions declared `noctx`.
Methods, generic functions, variables, external declarations, and types cannot
be exported. The optional second string currently accepts only `"C"` and
defaults to that ABI. The function uses the target's normal C calling
convention. Use C-compatible argument and return types when calling it from
native code; this feature does not generate ABI conversion wrappers.

## Example

```mg
mod math_plugin

@export_name("magma_add", "C")
noctx add(left u32, right u32) u32:
    ret left + right
..
```

Build it as a shared library:

```sh
./magma --emit dll --output libmath_plugin.so math_plugin.mg
```

Linux builds produce shared objects (`.so`); Windows targets produce DLLs
(`.dll`). The compiler uses the existing ThinLTO shared-library link pipeline.
Only functions annotated with `@export_name` are exported; other Magma
functions remain internal to the library.
