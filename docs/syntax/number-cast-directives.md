# Number cast directives

```mg
@cast_number_safe(Source, Destination, value)
@cast_number_lossy(Source, Destination, value)
@cast_number_trunc(Source, Destination, value)
@cast_number_ext(Source, Destination, value)
```

The operand must have the declared source type. Untyped numeric literals use the source type as context. The expression has the destination type.

| Directive | Accepted conversions |
| --- | --- |
| `@cast_number_safe` | Integer to integer, integer to float, and float to float when every source value is exactly representable in the destination format. |
| `@cast_number_lossy` | Integer to integer, integer to float, and float to float. Integer conversions keep the low bits when narrowing and extend according to source signedness when widening. Equal-width integer conversions preserve the bit pattern. Floating-point results may round or overflow. |
| `@cast_number_trunc` | Integer to strictly narrower integer. Discards high bits. |
| `@cast_number_ext` | Integer to strictly wider integer. Sign-extends signed sources and zero-extends unsigned sources. |

The compiler rejects float-to-integer conversions for all four directives. It validates the types and selects the conversion at compile time, after generic specialization when applicable. These directives are available in executable expressions. Module-level constant initializers require Magma’s supported constant expressions.

```mg
narrow := @cast_number_trunc(u64, i32, bits)
exact := @cast_number_safe(i32, f64, count)
rounded := @cast_number_lossy(i64, f32, total)
```
