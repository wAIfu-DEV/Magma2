# Prototype declaration

## Summary

`proto Name [(impl PrototypeTypes...)] (method(args...) ReturnType, ...)`; individual requirements may be prefixed `noctx`.

## Syntax shape

```text
proto Name [(impl PrototypeTypes...)] (method(args...) ReturnType, ...)
```

The syntax line is schematic: replace placeholders such as `Type`, `expr`, and `body` with actual source types, expressions, and bodies.

## Example

Describe required methods once, then implement the prototype on concrete types:

```mg
proto Drawable (draw(canvas Canvas*) void)
```

These are source fragments; any referenced types, functions, and variables must be declared in the surrounding module.

## How to use it

Use a prototype to specify required methods shared by implementing types. Keep requirements nongeneric; declare generic ordinary methods separately.

## Converting values

Use `try value.proto[P]()` to move a concrete implementation into an owned
`$P`. The conversion allocates through `ctx.alloc`. Failed allocation
leaves an addressable source available for its normal cleanup. Successful
conversion transfers the source to the box. Use `move` when transferring the
resulting owner to another local, field, or owned argument.

Use `value.protoBorrow[P]()` or `pointer.protoBorrow[P]()` to borrow an
existing implementation without allocating. Keep the backing implementation
live for the duration of the borrow. A type with an explicit destructor needs
a default destructor for boxing so its cleanup can run automatically.

A boxed proto drops its implementation at scope exit. The box retains the
allocator descriptor and frees through it even if the current context has
changed. Keep the allocator implementation alive until the box is released,
including the backing storage of an arena allocator.

## Technical details

`src/parser.mg` (`parseProtoDecl`). Prototype requirements are signatures; generic methods are rejected, and each method receives an implicit `this` receiver. The AST stores this as `GlobalStmt.Proto` in `src/shared/node_types.mg`.
