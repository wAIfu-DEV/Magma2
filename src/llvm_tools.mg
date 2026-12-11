mod llvm_tools

use "std:fs" fs
use "std:path" path
use "std:process" proc
use "std:strings" strings

# Tool executables run on the same platform as Magma, regardless of the
# target passed to Clang or LLVM.
pub executable(name str) !$str:
    compiler := try proc.executablePath()
    defer compiler.free()
    directory := try path.parent(compiler)
    defer directory.free()

    host := "linux"
    suffix := ""
    if path.separator() == 92:
        host = "windows"
        suffix = ".exe"
    ..
    filename := try strings.concat(name, suffix)
    defer filename.free()
    bundled := try path.join([]str(directory, "bin", host, filename))
    onerror bundled.free()

    info, metadataError := fs.metadata(bundled)
    if not metadataError.nok() && info.kind().isFile():
        ret move bundled
    ..
    nested := try path.join([]str(directory, "bin", host, "bin", filename))
    onerror nested.free()
    nestedInfo, nestedError := fs.metadata(nested)
    if not nestedError.nok() && nestedInfo.kind().isFile():
        bundled.free()
        ret move nested
    ..
    fallback := try strings.copy(name)
    nested.free()
    bundled.free()
    ret move fallback
..
