# Implicit numeric conversions

## Summary

The type checker permits an implicit numeric conversion only when every value
of the source type is representable by the target type.

## Rules

- Integer widening is allowed when the source range fits in the target range.
  This includes `i32` to `i64`, `u32` to `i64`, and `u32` to `u64`.
- A signed integer cannot implicitly convert to an unsigned integer.
- An unsigned integer can convert to a signed integer only when the signed
  target has more bits, such as `u32` to `i64`.
- Floating-point widening is allowed, such as `f32` to `f64`.
- Narrowing conversions and integer/floating-point conversions require an
  explicit cast.
- Pointer types are not numeric types and do not participate in these rules.

Unsuffixed numeric literals begin as compile-time `intAny` or `floatAny`
values. They are not concrete runtime types and do not implicitly convert a
value that already has a numeric type.

An expected numeric type resolves a constant literal or a constant arithmetic
expression. For example, `size == 0 - 1` checks `0 - 1` using `size`'s type.
The literal values must fit the selected type. Uncontextualized numeric
variables such as `x := 0` are errors and need an explicit type or cast.
Untyped numeric constants also cannot infer generic type parameters by
themselves.

`intAny` and `floatAny` are checker-only states. They may remain unresolved
inside compile-time-only expressions, such as integer array lengths, but must
be resolved before a value is stored, returned, passed to runtime code, or
lowered to IR. The checker reports unresolved numeric variables and expressions;
the lowering and cache layers reject either internal type if one escapes.

## Technical details

`src/link_checker.mg` (`isImplicitNumericConversion`, `isCompatible`) implements
the type-to-type rules. The helper follows aliases and enum backing types via
`numericInfo`. Explicit casts are checked separately by the cast-expression
checker.
