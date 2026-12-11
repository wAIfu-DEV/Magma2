mod comperr

# Compilation errors helper
# @author devan

use "std:errors" errs
use "std:writer" wr
use "std:fmt" fmt
use "std:cast" cast
use "std:strings" strgs

use "origin" origin
use "global" gl
use "filectx" fctx
use "std:io" io

pub enum Severity u8(
    INFO,
    WARNING,
    ERROR,
    _END,
)

global SevToRepr := [Severity._END]str(
    Severity.INFO="INFO"
    Severity.WARNING="WARN"
    Severity.ERROR="ERROR"
)

pub RelatedLocation(
    file fctx.FileCtx*
    position origin.FilePos
    next RelatedLocation*
)

pub CompErr(
    file fctx.FileCtx*
    org origin.Origin
    spanLength u64
    hasSourceSpan bool
    sourceStart u64
    sourceEnd u64
    relatedFile fctx.FileCtx*
    relatedPos origin.FilePos
    relatedMore RelatedLocation*
    code str
    msg str
    help str
    sev Severity
)

diagnosticByteWidth(content str, offset u64) u64:
    if offset >= content.countBytes():
        ret 1
    ..
    first := strgs.byteAt(content, offset)
    if (first & 0x80) == 0:
        ret 1
    elif (first & 0xE0) == 0xC0:
        ret 2
    elif (first & 0xF0) == 0xE0:
        ret 3
    elif (first & 0xF8) == 0xF0:
        ret 4
    ..
    ret 1
..

diagnosticByteOffset(content str, column u64) u64:
    offset u64 = 0
    for _ := 0 to column:
        if offset >= content.countBytes():
            ret content.countBytes()
        ..
        offset = offset + diagnosticByteWidth(content, offset)
    ..
    ret offset
..

isDiagnosticWordByte(value u8) bool:
    ret (value >= 48 && value <= 57) || (value >= 65 && value <= 90) || (value >= 97 && value <= 122) || value == 95 || value >= 128
..

diagnosticTokenEnd(content str, start u64) u64:
    size := content.countBytes()
    if start >= size:
        ret start
    ..
    first := strgs.byteAt(content, start)
    if first == 34 || first == 39 || first == 96:
        offset := start + 1
        escaped := false
        loop offset < size:
            current := strgs.byteAt(content, offset)
            width := diagnosticByteWidth(content, offset)
            offset = offset + width
            if escaped:
                escaped = false
            elif current == 92:
                escaped = true
            elif current == first:
                ret offset
            ..
        ..
        ret offset
    ..
    if isDiagnosticWordByte(first):
        offset := start + diagnosticByteWidth(content, start)
        loop offset < size:
            current := strgs.byteAt(content, offset)
            if not isDiagnosticWordByte(current):
                break
            ..
            offset = offset + diagnosticByteWidth(content, offset)
        ..
        ret offset
    ..
    if start + 1 < size:
        second := strgs.byteAt(content, start + 1)
        if (first == 61 && second == 61) || (first == 33 && second == 61) || (first == 60 && (second == 61 || second == 60)) || (first == 62 && (second == 61 || second == 62)) || (first == 38 && second == 38) || (first == 124 && second == 124) || (first == 58 && second == 61) || (first == 46 && second == 46):
            ret start + 2
        ..
    ..
    ret start + diagnosticByteWidth(content, start)
..

writeRelatedLocation(w wr.Writer, file fctx.FileCtx*, position origin.FilePos) !void:
    if file == none:
        ret
    ..
    w.write("related location: ")
    w.write(file.path)
    w.write(":l")
    w.writeUint64(position.line+1)
    w.write(":c")
    w.writeUint64(position.column)
    w.writeLn("")
    try writeFileLine(w, file, position.line-1)
    try writeDiagnosticFileLine(w, file, position, 0, false, 0, 0)
    try writeFileLine(w, file, position.line+1)
..

pub addRelatedLocation(diagnostic CompErr*, file fctx.FileCtx*, position origin.FilePos) !void:
    if file == none:
        ret
    ..
    if diagnostic.relatedFile == file && diagnostic.relatedPos.line == position.line && diagnostic.relatedPos.column == position.column:
        ret
    ..
    current := diagnostic.relatedMore
    previous RelatedLocation* = none
    loop current != none:
        if current.file == file && current.position.line == position.line && current.position.column == position.column:
            ret
        ..
        previous = current
        current = current.next
    ..
    node := try ctx.alloc.allocT[RelatedLocation](1)
    unsafe: *node = RelatedLocation(file=file, position=position, next=none) ..
    if previous == none:
        diagnostic.relatedMore = node
    else:
        unsafe: previous.next = node ..
    ..
..

pub freeRelatedLocations(diagnostic CompErr*) void:
    current := diagnostic.relatedMore
    diagnostic.relatedMore = none
    loop current != none:
        next := current.next
        ctx.alloc.free(current)
        current = next
    ..
..

writeFileLine(w wr.Writer, f fctx.FileCtx*, lnIdx i64) !void:
    if lnIdx < 0:
        ret
    ..
    i := cast.itou(lnIdx)

    bound := f.lineIdx.count()
    if i >= bound || i+1 >= bound:
        ret
    ..

    lineStartIdx := try f.lineIdx.get(i)
    lineEndIdx := try f.lineIdx.get(i+1)

    length := lineEndIdx - lineStartIdx - 1
    if lineStartIdx == lineEndIdx || lineStartIdx+1 == lineEndIdx:
        length = 0
    ..

    # get view of file contents
    # TODO: add strings.view for borrowing substrings
    contentPtr := strgs.toPtr(f.content)
    contentPtr = cast.reinterpret[u8](cast.utop(cast.ptou(contentPtr) + lineStartIdx)) # TODO: make this less unbearable
    content := strgs.fromPtrNoCopy(contentPtr, length)

    w.writeInt64(lnIdx+1)
    w.write("| ")

    if content.countBytes() > 0:
        w.writeLn(content)
    else:
        w.writeLn("")
    ..
..

sourcePositionAtOffset(f fctx.FileCtx*, offset u64) !origin.FilePos:
    lineIndex u64 = 0
    loop true:
        if lineIndex + 1 >= f.lineIdx.count():
            break
        ..
        nextStart := try f.lineIdx.get(lineIndex + 1)
        if offset < nextStart:
            break
        ..
        lineIndex = lineIndex + 1
    ..
    lineStart := try f.lineIdx.get(lineIndex)
    column u64 = 1
    byteOffset := lineStart
    loop byteOffset < offset:
        byteOffset = byteOffset + diagnosticByteWidth(f.content, byteOffset)
        column = column + 1
    ..
    ret origin.FilePos(line=cast.u64to32(lineIndex), column=cast.u64to32(column))
..

writeDiagnosticFileLine(w wr.Writer, f fctx.FileCtx*, position origin.FilePos, spanLength u64, hasSourceSpan bool, sourceStart u64, sourceEnd u64) !void:
    if position.line + 1 >= f.lineIdx.count():
        ret
    ..
    lineStart := try f.lineIdx.get(position.line)
    lineEnd := try f.lineIdx.get(position.line + 1)
    length := lineEnd - lineStart - 1
    if lineStart == lineEnd || lineStart + 1 == lineEnd:
        length = 0
    ..
    contentPtr := strgs.toPtr(f.content)
    contentPtr = cast.reinterpret[u8](cast.utop(cast.ptou(contentPtr) + lineStart))
    content := strgs.fromPtrNoCopy(contentPtr, length)
    try w.writeUint64(position.line + 1)
    try w.write("| ")

    startByte u64
    endByte u64
    if hasSourceSpan:
        if sourceStart < lineStart || sourceStart > lineStart + length:
            try w.writeLn(content)
            ret
        ..
        startByte = sourceStart - lineStart
        endByte = sourceEnd - lineStart
    else:
        # Lexer token columns are one-based; string slices use zero-based offsets.
        displayColumn u64 = cast.u32to64(position.column)
        if displayColumn > 0:
            displayColumn = displayColumn - 1
        ..
        if displayColumn >= length:
            try w.writeLn(content)
            ret
        ..
        startByte = diagnosticByteOffset(content, displayColumn)
        if spanLength == 0:
            endByte = diagnosticTokenEnd(content, startByte)
        else:
            endByte = diagnosticByteOffset(content, displayColumn + spanLength)
        ..
    ..
    if not gl.prettyDiagnostics || not io.stdoutIsTerminal():
        try w.writeLn(content)
        ret
    ..
    if endByte < startByte:
        endByte = startByte
    ..
    if endByte > length:
        endByte = length
    ..
    before := try strgs.view(content, 0, startByte)
    marked := try strgs.view(content, startByte, endByte)
    after := try strgs.view(content, endByte, length)
    try w.write(before)

    # Emit ANSI red only for diagnostics written to a TTY.
    escape u8 = 27
    escapeText := strgs.fromPtrNoCopy(addrof escape, 1)
    try w.write(escapeText)
    try w.write("[31m")
    try w.write(marked)
    try w.write(escapeText)
    try w.write("[0m")
    try w.writeLn(after)
..

CompErr.writeTo(w wr.Writer) !void:
    displayPosition := this.org.position
    if this.hasSourceSpan:
        displayPosition = try sourcePositionAtOffset(this.file, this.sourceStart)
    ..
    w.write(this.file.path)
    w.write(":l")
    w.writeUint64(displayPosition.line+1)
    w.write(":c")
    w.writeUint64(displayPosition.column)
    w.write(" [")
    w.write(this.code)
    w.write("] ")
    w.writeLn(this.msg)

    try writeFileLine(w, this.file, displayPosition.line - 1)
    try writeDiagnosticFileLine(w, this.file, displayPosition, this.spanLength, this.hasSourceSpan, this.sourceStart, this.sourceEnd)
    try writeFileLine(w, this.file, displayPosition.line + 1)

    if this.help != "":
        w.write("help: ")
        w.writeLn(this.help)
    ..
    if this.relatedFile != none:
        try writeRelatedLocation(w, this.relatedFile, this.relatedPos)
    ..
    related := this.relatedMore
    loop related != none:
        try writeRelatedLocation(w, related.file, related.position)
        related = related.next
    ..
    w.writeLn("")
..

CompErr.log() void:
    this.writeTo(gl.logger.writer)
..
