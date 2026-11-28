# Magma's safety model

This guide explains what the current compiler checks, what it only reports as a
warning, and what remains the programmer's responsibility. It is about the
implementation in this repository; the word “safe” should not be read as a
promise that every pointer, resource, or concurrent access is checked.

## In brief

Magma has a path-sensitive ownership checker for values and aggregate fields it
recognizes as owning resources. It rejects some uses after ownership has been
transferred, warns about likely leaks and lifetime problems, and can call a
marked default destructor automatically at scope exit. It also has explicit
error propagation and deferred cleanup.

Magma does **not currently provide general Rust-style lifetime and alias
checking** or automatic bounds checks on pointer and slice indexing. The
ownership checker includes limited borrow-origin and pointer-escape analysis,
but it is a heuristic, not a lifetime or alias proof. `unsafe` and `bounded`
blocks do not turn unchecked operations into verified operations.

| Area | Current behavior |
| --- | --- |
| Static types | The linker/checker rejects incompatible types and invalid operations. |
| Ownership | Tracks recognized owners, aggregate fields, and control-flow moves. A use after a recognized move is an error. |
| Leaks and uncertain ownership | Usually diagnosed as warnings; these warnings do not fail compilation. |
| Cleanup | `defer` runs registered work at scope exit. A marked default `destr` method is called automatically for a still-live local or argument at scope exit. |
| Errors | `try` propagates a throwing call's error from a throwing function and runs active cleanup on that path. |
| Pointer and slice bounds | Indexing is lowered to pointer arithmetic and memory access without a runtime bounds check. |
| Lifetimes and aliasing | Limited borrow-origin, escape, and selected alias checks run; many lifetimes and aliases remain unchecked. A pointer or slice can still outlive or conflict with its storage. |
| `unsafe` | Currently relaxes certain typed-pointer compatibility checks; it is not required for every pointer operation and does not disable all checks. |
| `bounded` | Checks the types of its predicates/extents, then lowers to its body. It does not prove the predicates or add runtime checks. |

## Ownership and resource cleanup

Types can use the `$` qualifier to mark an owned value. A parameter of type
`$T` accepts ownership; passing a resource-owning value to such a parameter is
treated as a transfer. `move value` also makes a transfer explicit in an
expression. After a recognized transfer, the checker rejects a later use of
that tracked local:

```magma
consume(buffer $Buffer) void:
    buffer.release()
..

example() void:
    buffer := makeBuffer()
    consume(move buffer)
    # A later use of buffer is an ownership error when Buffer is tracked.
..
```

The checker tracks strings and types for which it finds a method marked
`destr`, including fields of tracked aggregates. It analyzes branches and loop
paths, cleanup expressions registered with `defer`, and selected borrow origins
and pointer escapes. These checks are intentionally narrower than a general
borrow checker: they do not establish that every reference is valid for its
whole lifetime, nor prevent all mutable aliasing or dangling pointers.

If a type has a marked default `destr` method, the compiler calls it for a
still-live local or argument when its scope exits, including while propagating
an error. Ownership transferred or explicitly destroyed earlier is not
destroyed again. Types without a default destructor are not automatically
cleaned up; use `defer` for explicit cleanup:

```magma
example() !void:
    file := try openFile("data.txt")
    defer file.close()
    try process(file)
..
```

Deferred expressions are evaluated when cleanup runs, in reverse registration
order. They run on ordinary scope exit and on error propagation. A deferred
block can perform several cleanup steps. `onerror` is for work that should run
only on a failing exit; it also runs before a propagated error leaves the
function. The compiler rejects `try` inside a deferred expression or block.

The ownership checker recognizes calls to known destructors when accounting
for a value. An arbitrary function that happens to release a resource may not
be recognized as consuming that owner. A marked `destr` method is also the
mechanism for automatic scope cleanup; `defer` remains useful for explicit
cleanup and for types without a default destructor.

## Which ownership findings stop compilation?

The checker currently reports `OWNERSHIP_USE_AFTER_MOVE`, partial moves from a
value with a default destructor, and transferring a value while its deferred
destructor is still pending as errors. A number of other findings are
warnings, including:

- an owned value that is not consumed on every exit path;
- a value that may have been moved on another branch;
- moving a borrowed value;
- replacing an existing owner by assignment;
- discarding an owned result;
- returning a pointer or slice that may refer to local storage.
- borrowed aggregate fields whose backing lifetime cannot be established or
  does not outlive the borrow.

Warnings are useful signals, but the compiler does not fail the build for
them. In particular, a successful compile does not prove that every resource
was released. Check and resolve these warnings in code review or your build
process.

The analysis covers ordinary non-generic functions and methods, plus concrete
function specializations. It tracks selected aggregate borrow origins and
analyzes some return, store, and call escape paths. Unknown or indirect call
effects and complicated control flow limit what it can infer. Lifetime findings
are warnings and heuristics, not a lifetime proof.

## Errors and `try`

A return type written `!T` can return either a `T` value or an error. `try`
requires a throwing call inside a throwing function. On success it yields the
ordinary value; on failure it runs active `onerror` handlers and `defer`
cleanup, then propagates the error to the caller.

You can instead destructure a throwing call into a value and an error, then
inspect the error yourself. That path does not automatically return on failure:

```magma
value, err := readValue()
if err.nok():
    # Handle the failure here.
..
```

Magma's error type includes a numeric code and message. Propagated errors also
record source locations in a bounded trace store; the trace can be truncated
when its storage is exhausted or reused. This trace is diagnostic context, not
a guarantee that every historical propagation site remains available.

## Pointers, slices, and bounds

`T*` is a pointer and `T[]` is a slice. A slice carries a pointer and a count,
but the current lowering of `owner[index]` extracts the pointer and emits
pointer arithmetic and a load/store. It does not compare the index against the
slice count. Pointer indexing has no length available to check in the first
place. Invalid indices, null pointers, dangling pointers, and invalid pointer
arithmetic can therefore cause undefined behavior or a crash.

The bounded forms do not change that behavior today:

```magma
bounded index < length, data by length:
    use(data[index])
..
```

The compiler checks that predicates have type `bool`, and that a pointer extent
uses a pointer and an integer count. It then emits the body without emitting
checks for those conditions or proving that they hold. A bounded parameter
annotation records an extent in the declaration, but does not currently add a
runtime bounds check. Treat these clauses as programmer-supplied documentation
and assumptions.

The compiler has a limited pointer-escape warning for some returned pointers
and slices. It is not comprehensive. Do not return an address into a local
variable or a slice backed by local array storage; ensure returned pointers
refer to storage that remains alive for every caller use.

## What `unsafe` means today

An `unsafe` expression or block makes a lexical region explicit. In the
current type checker, its concrete effect is narrow: it permits compatibility
between typed pointer types that would otherwise be rejected. The checker does
not require `unsafe` around every dereference, pointer index, or address-taking
operation. Nor does entering `unsafe` automatically suppress normal type
checking.

So `unsafe` is a useful marker for code that relies on pointer reinterpretation,
but it is not a boundary around all memory-unsafe operations. Review the actual
pointer, lifetime, alignment, and bounds assumptions wherever those operations
occur.

## Practical habits

1. Mark ownership in APIs with `$T`; use `move` when a transfer should be clear
   to a reader.
2. Register cleanup immediately after acquiring a resource with `defer`.
3. Treat ownership warnings as issues to resolve, even though they do not fail
   compilation.
4. Check indices explicitly before indexing when data can be malformed or
   externally supplied.
5. Keep raw-pointer assumptions local and document the required lifetime,
   alignment, and extent.
6. Do not rely on `bounded` or `unsafe` instead of runtime checks; add explicit
   checks where inputs can be invalid.

## Implementation map

- `src/link_checker.mg` performs name resolution, type checking, and validation
  of `unsafe` and `bounded` constructs.
- `src/safety_checker.mg` tracks ownership flow, known destructor calls, and a
  limited set of pointer escapes. It classifies some findings as warnings.
- `src/llvm_lowering.mg` emits cleanup paths and lowers pointer/slice indexing;
  bounded blocks lower to their body without runtime predicate checks.
