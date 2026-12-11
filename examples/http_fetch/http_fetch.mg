mod main

use "std:http" http


main(args str[]) !void:
    if args.count() < 2:
        throw "expects one URL argument"
    ..

    url str
    bounded 1 < args.count():
        url = args[1]
    ..

    
..