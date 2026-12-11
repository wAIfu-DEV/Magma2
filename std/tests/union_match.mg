mod main

use "std:allocator" allocator

union Payload(
    Number(value u64)
    Empty
)

main() !void:
    value := try ctx.alloc.allocT[Payload](1)
    defer ctx.alloc.free(value)

    unsafe:
        *value = Payload.Number(42)
        match value as narrowed:
        case Payload.Empty:
            throw "owned pointer matched the wrong union variant"
        else:
            match narrowed as number:
            case Payload.Number:
                if number.value != 42:
                    throw "owned pointer match lost the union payload"
                ..
            else:
                throw "default arm lost the owned union pointer"
            ..
        ..
    ..
..
