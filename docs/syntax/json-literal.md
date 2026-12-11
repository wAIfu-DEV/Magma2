# JSON literal

JSON literals construct owned values through the standard JSON module. The module can use any import alias; the literal syntax remains `json`.

```magma
use "std:json" as js

makeConfig() !$js.Value:
    ret try json {
        name: "Magma",
        enabled: true,
        retryLimit: 3,
        flags: [true, false],
        metadata: {},
    }
..
```

The `json` prefix is contextual and is recognized when followed by an object, array, or scalar form. Ordinary module calls such as `js.array()` remain regular expressions. Object keys may be identifiers or string literals. Commas or newlines separate entries, and a trailing comma is accepted. Nested scalar literals convert to JSON strings, numbers, booleans, and null. Other expressions must already have type `js.Value`; use `move` when transferring a named owned value into the JSON structure.

Object and array construction can fail while allocating, so use `try` where the surrounding function propagates errors. A root string also requires `try`; booleans, numbers, and null do not.

```magma
text := try json "hello"
enabled := json true
emptyObject := try json {}
emptyArray := try json []
emptyArrayAgain := js.array()
```

Construction uses the `objectWith` and `arrayWith` helpers in `std/json`. Those helpers consume their input container and inserted value, and release the container if insertion fails.
