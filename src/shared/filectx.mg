mod filectx

use "token_types" tkt

use "std:list" ls
use "std:allocator" alc
use "std:stable_list" stable
use "std:hash_map" hm
use "std:slices" slc
use "std:memory" mem
use "std:strings" strings
use "node_types" nt
use "../decl_resolver" dclr
use "origin" org

pub FrontendDiagnostic(
    code str
    message str
    help str
    severity u8
    position org.FilePos
)

destr FrontendDiagnostic.free() void:
    this.code.free()
    this.message.free()
    this.help.free()
..

freeFrontendDiagnostic(diagnostic $FrontendDiagnostic) void:
    diagnostic.free()
..

pub freeFrontendDiagnostics(diagnostics ls.List[FrontendDiagnostic]*) void:
    diagnostics.free()
..

pub FileArray(
    data FileCtx**
    length u64
    capacity u64
)

pub emptyFileArray() FileArray:
    ret FileArray(data=none, length=0, capacity=0)
..
pub FileArray.count() u64:
    ret this.length
..

pub FileArray.get(index u64) !FileCtx*:
    if index >= this.length:
        throw "file array index is out of bounds"
    ..
    unsafe:
        ret this.data[index]
    ..
..

pub FileArray.pushRight(a alc.Allocator, value FileCtx*) !void:
    newLength := this.length + 1
    if this.length == this.capacity:
        newCapacity u64 = 4
        if this.capacity != 0:
            newCapacity = this.capacity * 2
        ..
        if this.data == none:
            this.data = try a.allocT[FileCtx*](newCapacity)
        else:
            this.data = try a.reallocT[FileCtx*](this.data, newCapacity)
        ..
        this.capacity = newCapacity
    ..
    unsafe:
        this.data[this.length] = value
    ..
    this.length = newLength
..

pub FileArray.free(a alc.Allocator) void:
    if this.data != none:
        a.free(this.data)
    ..
    this.data = none
    this.length = 0
    this.capacity = 0
..

dropAstNode(node $nt.Node) void:
..

pub FileCtx(
    content str
    path str

    lexingUs u64
    parsingUs u64
    checkingUs u64

    module dclr.Module*

    modID str
    modName str
    uniqueName str
    
    imports ls.List[str]
    nativeLibs ls.List[str]
    bundles ls.List[str]
    importAlias hm.HashMap[str]
    explicitImportAliases ls.List[str]
    publicImportAliases ls.List[str]
    lineIdx ls.List[u64]
    tokens ls.List[tkt.Token]
    syntheticStrings ls.List[str]

    astNodes stable.StableList[nt.Node]
    astRoot nt.Root
    specializations nt.SpecializationPointerArray
    structSpecializations hm.HashMap[nt.Specialization*]*
    frontendDiagnostics ls.List[FrontendDiagnostic]
    collectDiagnostics bool
)

const UNSET str = "unset"

pub new() !$FileCtx:
    ret FileCtx(
        content=UNSET,
        path=UNSET,

        lexingUs=0,
        parsingUs=0,
        checkingUs=0,

        module=none,

        modID=UNSET,
        modName=UNSET,
        uniqueName=UNSET,

        # TODO: remove allocator taking from List
        imports=try ls.new[str](ctx.alloc, none),
        nativeLibs=try ls.new[str](ctx.alloc, none),
        bundles=try ls.new[str](ctx.alloc, none),

        importAlias=try hm.new[str](4, none),
        explicitImportAliases=try ls.new[str](ctx.alloc, none),
        publicImportAliases=try ls.new[str](ctx.alloc, none),
        lineIdx=try ls.new[u64](ctx.alloc, none),
        tokens=mem.zeroValue[ls.List[tkt.Token]](), # is overwritten by pipeline, no access before
        syntheticStrings=try ls.new[str](ctx.alloc, none),
        astNodes=try stable.new[nt.Node](ctx.alloc, dropAstNode),
        astRoot=nt.Root(statements=nt.emptyNodeArray[nt.GlobalStmt*]()),
        specializations=nt.emptySpecializationArray(),
        structSpecializations=none,
        frontendDiagnostics=mem.zeroValue[ls.List[FrontendDiagnostic]](),
        collectDiagnostics=false,
    )
..

pub FileCtx.addFrontendDiagnostic(code str, message str, help str, severity u8, position org.FilePos) !void:
    diagnostic := FrontendDiagnostic(
        code=try strings.copy(code),
        message=try strings.copy(message),
        help=try strings.copy(help),
        severity=severity,
        position=position,
    )
    try this.frontendDiagnostics.pushRight(move diagnostic)
..

pub FileCtx.enableFrontendDiagnostics() !void:
    if this.collectDiagnostics:
        ret
    ..
    this.frontendDiagnostics = try ls.new[FrontendDiagnostic](ctx.alloc, freeFrontendDiagnostic)
    this.collectDiagnostics = true
..
