mod open_file

# Opens and does some pre-processing on magma source files 
# @author devan

use "std:file" file
use "std:strings" strgs

use "shared/filectx" fctx

parseFirstLn(line str) !$str:
    idx, e := strgs.find(line, "mod ")
    if e.nok():
        throw "first line of .mg file must start with 'mod <module-name>'"
    ..
    modName := try strgs.trimPrefix(line, "mod ")
    defer modName.free()

    trimmed := try strgs.trim(modName)
    ret move trimmed
..

pub openFile(path str) !$fctx.FileCtx:
    f := try file.open(path, file.mode().read())
    defer f.close()

    rd := try f.reader()
    content := try rd.read(f.count()) # TODO: add readall util
    defer content.free()
    ret try openFileContent(path, content, false)
..

# Builds a file context from editor-owned text. The context copies the text so
# the caller can replace its document snapshot as soon as this returns.
pub openFileWithText(path str, content str) !$fctx.FileCtx:
    ret try openFileContent(path, content, true)
..

openFileContent(path str, content str, collectDiagnostics bool) !$fctx.FileCtx:
    firstLineEnd := content.countBytes()
    newline := strgs.byteAt("\n", 0)
    for i := 0 to content.countBytes():
        if strgs.byteAt(content, i) == newline:
            firstLineEnd = i
            break
        ..
    ..
    firstLn := try strgs.view(content, 0, firstLineEnd)
    modName := try parseFirstLn(firstLn)
    ownedPath, pathCopyError := strgs.copy(path)
    if pathCopyError.nok():
        modName.free()
        throw pathCopyError
    ..
    fc fctx.FileCtx, contextError error = fctx.new()
    if contextError.nok():
        modName.free()
        ownedPath.free()
        throw contextError
    ..
    fc.path = move ownedPath
    fc.modName = move modName
    fc.content = try strgs.copy(content)
    if collectDiagnostics:
        try fc.enableFrontendDiagnostics()
    ..

    # register every line start idx
    # use for compiler errors
    fc.lineIdx.pushRight(0)
    for cIdx := 0 to fc.content.countBytes():
        if strgs.byteAt(fc.content, cIdx) == newline:
            fc.lineIdx.pushRight(cIdx+1)
        ..
    ..
    fc.lineIdx.pushRight(fc.content.countBytes())

    ret fc
..
