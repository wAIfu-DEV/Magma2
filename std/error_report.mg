mod error_report

use "std:errors" as errors

pub noctx printTrace(e error) void:
    errors.printTrace(e)
..

pub noctx printUncaught(e error) void:
    errors.printUncaught(e)
..
