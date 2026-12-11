# Type information expression

`typeinfo Header` returns a `TypeInfo*`. The core records `TypeInfo` and
`FieldInfo` are available through the implicit core import.

```magma
Header(
    version u8
    length u32
)

headerSize() u64:
    info := typeinfo Header
    ret info.size
..
```

A descriptor provides the type name, size, alignment, and a slice of struct
fields in declaration order. Each field provides its name, type descriptor
pointer, offset, size, and alignment. Sizes, alignments, and offsets are in
bytes. A non-struct descriptor has an empty field slice.

An explicit `typeinfo` expression requests a descriptor. The compiler also
emits the descriptors referenced by its fields. Requests for the same
canonical type share a descriptor, including requests through aliases.
Evaluating the expression and following field type pointers require no
runtime allocation. Descriptors, field arrays, and name bytes reside in static
constant storage. Magma currently exposes them through ordinary pointers, so
callers must only read through those pointers.
