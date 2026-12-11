mod llvm_lowering

# LLVM type and symbol spelling for the checked Magma AST. Function bodies are
# emitted by the expression/control-flow lowering routines built on this file.
# @author devan - Original architecture
# @author codex (GPT6 Luna) - Implementation

use "std:hash" hash
use "std:strings" strings
use "std:errors" errs
use "std:strconv" strconv
use "std:builder_paged" builder
use "std:fs" fs
use "std:path" path
use "std:cast" cast
use "std:slices" slices
use "std:list" ls
use "std:array" arr
use "std:hash_map" hm
use "std:utf8" utf8
use "shared/filectx" fctx
use "shared/origin" org
use "shared/comperr" comperr
use "shared/token_types" tokens
use "shared/global" gl
use "compiler_version" compilerVersion
use "compiler_known" known
use "compiler_platform" platform
use "shared/node_types" nt
use "decl_resolver" dclr
use "link_checker" checker

# Experimental ABI path for throwing functions that return a struct. Keep this
# compile-time switch so both ABIs can be benchmarked from the same source.
const FEATURE_THROWING_STRUCT_OUT_POINTER bool = true
const FEATURE_FORWARD_THROWING_STRUCT_RETURN bool = true
const ERR_UNRESOLVED_NUMERIC_LOWERING u32 = 0x7FFFFF01
const ERR_MISSING_LOWERING_TYPE_PARAMETER u32 = 0x7FFFFF02

LoweringDiagnosticSite(
    position org.FilePos
    hasSourceSpan bool
    sourceStart u64
    sourceEnd u64
)

unresolvedNumericLoweringError() error:
    message str = "numeric expression reached LLVM lowering without a concrete type"
    ret error(
        __message=message.__data,
        __code=ERR_UNRESOLVED_NUMERIC_LOWERING,
        __traceSlot=0,
        __messageLength=cast.u64to16(message.countBytes()),
    )
..


freeLoweredArgument(value $str) void:
    value.free()
..

LoweredCallArgument(
    type nt.Type*
    operand str
)

destr LoweredCallArgument.free() void:
    this.operand.free()
..

freeLoweredCallArgument(argument $LoweredCallArgument) void:
    argument.free()
..


loweredConcreteType(state LoweringState*, type nt.Type*) !$nt.Type*:
    if type == none:
        throw "missing checked type in LLVM specialization lowering"
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as kind:
            case dclr.DeclKind.TypeParameter:
                for i := 0 to state.genericTypeParams.count():
                    parameter := try state.genericTypeParams.get(i)
                    if parameter == value.decl:
                        if i >= state.genericTypeArgs.count():
                            throw "generic lowering state has fewer types than parameters"
                        ..
                        ret try state.genericTypeArgs.get(i)
                    ..
                ..
                parameterName := kind.name
                throw error(
                    __message=parameterName.__data,
                    __code=ERR_MISSING_LOWERING_TYPE_PARAMETER,
                    __traceSlot=0,
                    __messageLength=cast.u64to16(parameterName.countBytes()),
                )
            else:
                ret type
            ..
        ..
        ret type
    case nt.Type.Pointer:
        inner := try loweredConcreteType(state, value.toType)
        if inner == value.toType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Pointer(toType=inner))
    case nt.Type.Slice:
        inner := try loweredConcreteType(state, value.ofType)
        if inner == value.ofType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Slice(ofType=inner))
    case nt.Type.Owned:
        inner := try loweredConcreteType(state, value.ofType)
        if inner == value.ofType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Owned(ofType=inner))
    case nt.Type.Throwing:
        inner := try loweredConcreteType(state, value.ofType)
        if inner == value.ofType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Throwing(ofType=inner))
    case nt.Type.Templated:
        args := nt.emptyTypeArray()
        # The owner identifies the generic declaration. Only its arguments
        # participate in substitution; rewriting the owner can turn a valid
        # application into an invalid type node.
        changed := false
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            concrete := try loweredConcreteType(state, argument)
            changed = changed || concrete != argument
            try args.pushRight(ctx.alloc, concrete)
        ..
        if not changed:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Templated(owner=value.owner, args=move args))
    case nt.Type.Function:
        args := nt.emptyTypeArray()
        changed := false
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            concrete := try loweredConcreteType(state, argument)
            changed = changed || concrete != argument
            try args.pushRight(ctx.alloc, concrete)
        ..
        concreteReturn := try loweredConcreteType(state, value.returnType)
        changed = changed || concreteReturn != value.returnType
        if not changed:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Function(args=move args, returnType=concreteReturn, noContext=value.noContext))
    else:
        ret type
    ..
..

storeLoweredType(value nt.Type) !nt.Type*:
    storage := try ctx.alloc.alloc(sizeof nt.Type)
    concrete := cast.reinterpret[nt.Type](storage)
    unsafe:
        *concrete = value
    ..
    ret concrete
..

lowerCallArguments(state LoweringState*, args nt.NodeArray[nt.Expr*], signature CallArgumentSignature) !$ls.List[LoweredCallArgument]:
    backing := try arr.newWithSize[LoweredCallArgument](ctx.alloc, 0, 0, args.count())
    values := ls.fromArray[LoweredCallArgument](ctx.alloc, move backing, freeLoweredCallArgument)
    onerror values.free()
    for i := 0 to args.count():
        argument := try lowerCallArgument(state, try args.get(i), signature, i)
        try values.pushRight(move argument)
    ..
    ret move values
..

lowerCallArgument(state LoweringState*, expression nt.Expr*, signature CallArgumentSignature, index u64) !$LoweredCallArgument:
    expressionTypeNode := try expressionType(expression)
    actualType := expressionTypeNode
    operand $str
    if state.tryContextDepth != 0 && isThrowingType(expressionTypeNode):
        actualType = try throwingValueType(expressionTypeNode)
        operand = try emitTry(state, expression, "")
    else:
        operand = try emitExpr(state, expression)
    ..
    formalType, formalError := callFormalArgumentType(state, signature, index)
    if formalError.nok():
        operand.free()
        throw formalError
    ..
    callType := actualType
    if formalType != none:
        converted, conversionError := convertCallArgument(state, operand, actualType, formalType, addrof callType)
        if conversionError.nok():
            operand.free()
            throw conversionError
        ..
        if converted.countBytes() != 0:
            operand.free()
            operand = move converted
        else:
            converted.free()
        ..
    ..
    ret LoweredCallArgument(type=callType, operand=move operand)
..

loweredCallFormalType(state LoweringState*, type nt.Type*, typeParams dclr.DeclArray, typeArgs nt.NodeArray[nt.Type*], depth u64) !$nt.Type*:
    if type == none || depth > 64:
        ret type
    ..
    match type as value:
    case nt.Type.Named:
        for i := 0 to typeParams.count():
            if try typeParams.get(i) == value.decl:
                ret try loweredConcreteType(state, try typeArgs.get(i))
            ..
        ..
        ret try loweredConcreteType(state, type)
    case nt.Type.Pointer:
        inner := try loweredCallFormalType(state, value.toType, typeParams, typeArgs, depth + 1)
        if inner == value.toType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Pointer(toType=inner))
    case nt.Type.Slice:
        inner := try loweredCallFormalType(state, value.ofType, typeParams, typeArgs, depth + 1)
        if inner == value.ofType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Slice(ofType=inner))
    case nt.Type.Owned:
        inner := try loweredCallFormalType(state, value.ofType, typeParams, typeArgs, depth + 1)
        if inner == value.ofType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Owned(ofType=inner))
    case nt.Type.Throwing:
        inner := try loweredCallFormalType(state, value.ofType, typeParams, typeArgs, depth + 1)
        if inner == value.ofType:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Throwing(ofType=inner))
    case nt.Type.Templated:
        arguments := nt.emptyTypeArray()
        changed := false
        for i := 0 to value.args.count():
            prior := try value.args.get(i)
            concrete := try loweredCallFormalType(state, prior, typeParams, typeArgs, depth + 1)
            changed = changed || concrete != prior
            try arguments.pushRight(ctx.alloc, concrete)
        ..
        if not changed:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Templated(owner=value.owner, args=move arguments))
    case nt.Type.Function:
        arguments := nt.emptyTypeArray()
        changed := false
        for i := 0 to value.args.count():
            prior := try value.args.get(i)
            concrete := try loweredCallFormalType(state, prior, typeParams, typeArgs, depth + 1)
            changed = changed || concrete != prior
            try arguments.pushRight(ctx.alloc, concrete)
        ..
        result := try loweredCallFormalType(state, value.returnType, typeParams, typeArgs, depth + 1)
        changed = changed || result != value.returnType
        if not changed:
            ret type
        ..
        ret try storeLoweredType(nt.Type.Function(args=move arguments, returnType=result, noContext=value.noContext))
    else:
        ret type
    ..
..

functionTypeForCall(type nt.Type*) !nt.Type*:
    if type == none:
        ret none
    ..
    match type as value:
    case nt.Type.Function:
        ret type
    case nt.Type.Pointer:
        ret try functionTypeForCall(value.toType)
    case nt.Type.Owned:
        ret try functionTypeForCall(value.ofType)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declarationKind:
            case dclr.DeclKind.Alias:
                ret try functionTypeForCall(declarationKind.target)
            else:
                ret none
            ..
        ..
        ret none
    else:
        ret none
    ..
..

callFormalArgumentType(state LoweringState*, signature CallArgumentSignature, argumentIndex u64) !$nt.Type*:
    formal nt.Type* = none
    if signature.functionType != none:
        callable := try functionTypeForCall(signature.functionType)
        if callable != none:
            match callable as function:
            case nt.Type.Function:
                formalIndex := argumentIndex + signature.receiverOffset
                if formalIndex < function.args.count():
                    formal = try function.args.get(formalIndex)
                ..
            else:
                callable = callable
            ..
        ..
    elif signature.declaration != none:
        match signature.declaration.kind as function:
        case dclr.DeclKind.Function:
            formalIndex := argumentIndex + signature.receiverOffset
            if formalIndex < function.args.count():
                argument := try function.args.get(formalIndex)
                match argument.kind as argumentKind:
                case dclr.DeclKind.Argument:
                    formal = argumentKind.type
                else:
                    formal = argument.declType
                ..
            ..
        else:
            signature.declaration = signature.declaration
        ..
    ..
    if formal == none:
        ret none
    ..
    ret try loweredCallFormalType(state, formal, signature.typeParams, signature.typeArgs, 0)
..

declarationName(declaration dclr.Decl*) str:
    name str
    match declaration.kind as kind:
    case dclr.DeclKind.Module:
        name = kind.name
    case dclr.DeclKind.Variable:
        name = kind.name
    case dclr.DeclKind.Argument:
        name = kind.name
    case dclr.DeclKind.Field:
        name = kind.name
    case dclr.DeclKind.Function:
        name = kind.name
    case dclr.DeclKind.Struct:
        name = kind.name
    case dclr.DeclKind.Alias:
        name = kind.name
    case dclr.DeclKind.Union:
        name = kind.name
    case dclr.DeclKind.Enum:
        name = kind.name
    case dclr.DeclKind.Proto:
        name = kind.name
    case dclr.DeclKind.UnionVariant:
        name = kind.name
    case dclr.DeclKind.EnumVariant:
        name = kind.name
    case dclr.DeclKind.TypeParameter:
        name = kind.name
    ..
    ret name
..

appendNamedIdentity(out builder.Builder*, declaration dclr.Decl*) !void:
    try out.appendBorrowed("m")
    try out.appendUint(hash.string(declaration.module.path))
    try out.appendBorrowed("_")
    try out.appendBorrowed(declarationName(declaration))
..

namedIdentity(declaration dclr.Decl*) !$str:
    out := try builder.new()
    defer out.free()
    try appendNamedIdentity(addrof out, declaration)
    ret try out.build()
..

pub symbolName(declaration dclr.Decl*) !$str:
    ret try namedIdentity(declaration)
..

# LLVM type layouts need declaration identity, not just the source spelling.
# A union variant and a top-level type may share a name in the same module.
appendTypeIdentity(out builder.Builder*, declaration dclr.Decl*) !void:
    try appendNamedIdentity(out, declaration)
    try out.appendBorrowed("_d")
    try out.appendUint(declaration.id)
..

typeIdentity(declaration dclr.Decl*) !$str:
    out := try builder.new()
    defer out.free()
    try appendTypeIdentity(addrof out, declaration)
    ret try out.build()
..

appendNameKey(out builder.Builder*, name nt.Name*) !void:
    if name == none:
        try out.appendBorrowed("<unresolved>")
        ret
    ..
    node := nt.loadNameNode(name)
    match addrof node as value:
    case nt.Name.Simple:
        try out.appendBorrowed("S")
        try out.appendCopy(value.name)
    case nt.Name.Composite:
        try out.appendBorrowed("C")
        for i := 0 to value.names.count():
            part := try value.names.get(i)
            try out.appendUint(part.countBytes())
            try out.appendBorrowed(":")
            try out.appendCopy(part)
        ..
    ..
..

appendTypeKey(out builder.Builder*, type nt.Type*, depth u64) !void:
    if type == none || depth > 128:
        throw "invalid or excessively nested generic type argument"
    ..
    node := nt.loadTypeNode(type)
    match addrof node as value:
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declarationKind:
            case dclr.DeclKind.Alias:
                # Aliases are synonyms. Key specializations by their target
                # type so callers that use an alias and its spelled target
                # agree on the same checked specialization.
                try appendTypeKey(out, declarationKind.target, depth + 1)
            else:
                if value.decl.module == none || dclr.isImplicitCoreModule(value.decl.module):
                    try out.appendBorrowed("B")
                    try out.appendOwned(try typeName(type))
                else:
                    try out.appendBorrowed("N")
                    try appendTypeIdentity(out, value.decl)
                ..
            ..
        else:
            try out.appendBorrowed("N")
            try appendNameKey(out, value.name)
        ..
    case nt.Type.Pointer:
        try out.appendBorrowed("P")
        try appendTypeKey(out, value.toType, depth + 1)
    case nt.Type.Templated:
        try out.appendBorrowed("T")
        try appendTypeKey(out, value.owner, depth + 1)
        for i := 0 to value.args.count():
            typeArgument := try value.args.get(i)
            try appendTypeKey(out, typeArgument, depth + 1)
            try out.appendBorrowed(";")
        ..
    case nt.Type.Slice:
        try out.appendBorrowed("L")
        try appendTypeKey(out, value.ofType, depth + 1)
    case nt.Type.Owned:
        try out.appendBorrowed("O")
        try appendTypeKey(out, value.ofType, depth + 1)
    case nt.Type.Throwing:
        try out.appendBorrowed("E")
        try appendTypeKey(out, value.ofType, depth + 1)
    case nt.Type.Function:
        try out.appendBorrowed("F")
        if value.noContext:
            try out.appendBorrowed("N")
        else:
            try out.appendBorrowed("C")
        ..
        for i := 0 to value.args.count():
            argumentType := try value.args.get(i)
            try appendTypeKey(out, argumentType, depth + 1)
            try out.appendBorrowed(";")
        ..
        try appendTypeKey(out, value.returnType, depth + 1)
    case nt.Type.CompilerKnown:
        throw "unresolved compiler-known type used in specialization identity"
    case nt.Type.IntAny:
        throw unresolvedNumericLoweringError()
    case nt.Type.FloatAny:
        throw unresolvedNumericLoweringError()
    case nt.Type.Void:
        try out.appendBorrowed("V")
    ..
..

appendSpecializationArgs(out builder.Builder*, typeArgs nt.NodeArray[nt.Type*]) !void:
    try out.appendBorrowed("_")
    for i := 0 to typeArgs.count():
        typeArgument := try typeArgs.get(i)
        try appendTypeKey(out, typeArgument, 0)
        try out.appendBorrowed("_")
    ..
..

pub specializationSymbol(declaration dclr.Decl*, typeArgs nt.NodeArray[nt.Type*]) !$str:
    if declaration == none || declaration.module == none:
        throw "generic specialization has no linked declaration or module"
    ..
    base $str
    match declaration.kind as declarationKind:
    case dclr.DeclKind.Struct:
        base = try typeIdentity(declaration)
    else:
        base = try namedIdentity(declaration)
    ..
    defer base.free()
    canonical := try builder.new()
    defer canonical.free()
    try canonical.appendBorrowed(base)
    try appendSpecializationArgs(addrof canonical, typeArgs)
    canonicalText := try canonical.build()
    defer canonicalText.free()
    resultBuilder := try builder.new()
    defer resultBuilder.free()
    try resultBuilder.appendBorrowed(base)
    try resultBuilder.appendBorrowed("_g")
    try resultBuilder.appendUint(hash.string(canonicalText))
    ret try resultBuilder.build()
..

structSpecializationKey(template dclr.Decl*, typeArgs nt.NodeArray[nt.Type*]) !$str:
    canonical := try builder.new()
    defer canonical.free()
    try appendTypeIdentity(addrof canonical, template)
    try appendSpecializationArgs(addrof canonical, typeArgs)
    ret try canonical.build()
..

# Publish immutable indexes before launching lowering tasks.
pub indexStructSpecializations(files fctx.FileArray) !void:
    for fileIndex := 0 to files.count():
        file := try files.get(fileIndex)
        for i := 0 to file.specializations.count():
            specialization := try file.specializations.get(i)
            if specialization.isFunction:
                continue
            ..
            if file.structSpecializations == none:
                index := try hm.new[nt.Specialization*](8, none)
                onerror index.free()
                storage := try ctx.alloc.allocT[hm.HashMap[nt.Specialization*]](1)
                unsafe: *storage = move index ..
                file.structSpecializations = storage
            ..
            key := try structSpecializationKey(specialization.template, specialization.typeArgs)
            defer key.free()
            if not file.structSpecializations.contains(key):
                try file.structSpecializations.setBorrowed(key, specialization)
            ..
        ..
    ..
..

pub freeStructSpecializationIndexes(files fctx.FileArray) void:
    for fileIndex := 0 to files.count():
        file, failure := files.get(fileIndex)
        if failure.nok():
            continue
        ..
        if file.structSpecializations != none:
            unsafe file.structSpecializations.free()
            ctx.alloc.free(file.structSpecializations)
            file.structSpecializations = none
        ..
    ..
..

findStructSpecialization(template dclr.Decl*, key str) !nt.Specialization*:
    provider := try gl.files.get(template.module.path)
    if provider.structSpecializations != none && provider.structSpecializations.contains(key):
        ret try provider.structSpecializations.get(key)
    ..
    ret none
..

loweredSpecializationSymbol(state LoweringState*, declaration dclr.Decl*, typeArgs nt.NodeArray[nt.Type*]) !$str:
    concreteArgs := nt.emptyTypeArray()
    for i := 0 to typeArgs.count():
        concrete := try loweredConcreteType(state, try typeArgs.get(i))
        try concreteArgs.pushRight(ctx.alloc, concrete)
    ..
    symbol := try specializationSymbol(declaration, concreteArgs)
    ret move symbol
..

namedTypeName(declaration dclr.Decl*) !$str:
    out := try builder.new()
    defer out.free()
    try out.appendBorrowed("%")
    try appendTypeIdentity(addrof out, declaration)
    ret try out.build()
..

pub typeName(type nt.Type*) !$str:
    if type == none:
        throw "cannot lower an unresolved type"
    ..
    match type as value:
    case nt.Type.Pointer:
        ret "ptr"
    case nt.Type.Slice:
        ret "%type.slice"
    case nt.Type.Owned:
        ret try typeName(value.ofType)
    case nt.Type.Throwing:
        inner := try typeName(value.ofType)
        defer inner.free()
        if strings.compare(inner, "void"):
            ret "{ %type.error }"
        ..
        out := try builder.new()
        defer out.free()
        try out.appendBorrowed("{ %type.error, ")
        try out.appendBorrowed(inner)
        try out.appendBorrowed(" }")
        ret try out.build()
    case nt.Type.Function:
        ret "ptr"
    case nt.Type.CompilerKnown:
        throw "unresolved compiler-known type reached LLVM lowering"
    case nt.Type.IntAny:
        throw unresolvedNumericLoweringError()
    case nt.Type.FloatAny:
        throw unresolvedNumericLoweringError()
    case nt.Type.Void:
        ret "void"
    case nt.Type.Named:
        if value.primitive != nt.PrimitiveType.Unresolved:
            ret try primitiveTypeName(value.primitive)
        ..
        if value.decl == none:
            if value.name != none:
                match nt.loadNameNode(value.name) as unresolvedName:
                case nt.Name.Simple:
                    throw try strings.concat("named type has no checked primitive or linked declaration: ", unresolvedName.name)
                else:
                    throw "composite type has no linked declaration"
                ..
            ..
            throw "named type has no checked primitive or linked declaration"
        ..
        match value.decl.kind as declarationKind:
        case dclr.DeclKind.Alias:
            ret try typeName(declarationKind.target)
        case dclr.DeclKind.Enum:
            ret try typeName(declarationKind.backing)
        case dclr.DeclKind.Struct:
            ret try namedTypeName(value.decl)
        case dclr.DeclKind.Union:
            ret try namedTypeName(value.decl)
        case dclr.DeclKind.UnionVariant:
            ret try namedTypeName(value.decl)
        case dclr.DeclKind.Proto:
            ret try namedTypeName(try coreRuntimeFunction("prototype"))
        case dclr.DeclKind.Function:
            ret "ptr"
        case dclr.DeclKind.TypeParameter:
            throw try strings.concat("unsubstituted type parameter reached LLVM lowering: ", declarationKind.name)
        else:
            throw "declaration does not name a lowerable type"
        ..
    case nt.Type.Templated:
        ownerDecl := try structDeclaration(value.owner)
        identity := try specializationSymbol(ownerDecl, value.args)
        defer identity.free()
        ret try strings.concat("%", identity)
    else:
        throw "unsupported type node reached LLVM lowering"
    ..
..

loweredBorrowType(type nt.Type*) nt.Type*:
    if type == none:
        ret none
    ..
    match type as value:
    case nt.Type.Owned:
        ret loweredBorrowType(value.ofType)
    else:
        ret type
    ..
..

loweredPointerTarget(type nt.Type*, depth u64) nt.Type*:
    if type == none || depth > 32:
        ret none
    ..
    match type as value:
    case nt.Type.Owned:
        ret loweredPointerTarget(value.ofType, depth + 1)
    case nt.Type.Pointer:
        ret value.toType
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret loweredPointerTarget(declaration.target, depth + 1)
            else:
                ret none
            ..
        ..
        ret none
    else:
        ret none
    ..
..

primitiveTypeName(primitive nt.PrimitiveType) !$str:
    if primitive == nt.PrimitiveType.Pointer || primitive == nt.PrimitiveType.None: ret "ptr" ..
    if primitive == nt.PrimitiveType.Void: ret "void" ..
    if primitive == nt.PrimitiveType.Bool: ret "i1" ..
    if primitive == nt.PrimitiveType.I8 || primitive == nt.PrimitiveType.U8: ret "i8" ..
    if primitive == nt.PrimitiveType.I16 || primitive == nt.PrimitiveType.U16: ret "i16" ..
    if primitive == nt.PrimitiveType.I32 || primitive == nt.PrimitiveType.U32: ret "i32" ..
    if primitive == nt.PrimitiveType.I64 || primitive == nt.PrimitiveType.U64: ret "i64" ..
    if primitive == nt.PrimitiveType.I128 || primitive == nt.PrimitiveType.U128: ret "i128" ..
    if primitive == nt.PrimitiveType.F16: ret "half" ..
    if primitive == nt.PrimitiveType.F32: ret "float" ..
    if primitive == nt.PrimitiveType.F64: ret "double" ..
    if primitive == nt.PrimitiveType.F128: ret "fp128" ..
    if primitive == nt.PrimitiveType.String: ret "%type.str" ..
    if primitive == nt.PrimitiveType.Error: ret "%type.error" ..
    if primitive == nt.PrimitiveType.Slice: ret "%type.slice" ..
    throw "unresolved primitive type reached LLVM lowering"
..

CleanupAction(
    kind u8
    statement nt.Stmt*
    declaration dclr.Decl*
)

DeferFrame(
    parent DeferFrame*
    actions ls.List[CleanupAction]
    activeCount u64
    savedCount u64
)

DeferCountSnapshot(
    frame DeferFrame*
    activeCount u64
)

loweredTypeName(state LoweringState*, type nt.Type*) !$str:
    if type == none:
        throw "lowering state received a null type"
    ..
    concrete := try loweredConcreteType(state, type)
    match type as value:
    case nt.Type.Owned:
        ret try loweredTypeName(state, value.ofType)
    case nt.Type.Throwing:
        inner := try loweredTypeName(state, value.ofType)
        defer inner.free()
        if strings.compare(inner, "void"):
            ret try strings.copy("{ %type.error }")
        ..
        prefix := try strings.concat("{ %type.error, ", inner)
        defer prefix.free()
        ret try strings.concat(prefix, " }")
    else:
        ret try typeName(concrete)
    ..
..

defaultDestructorForType(type nt.Type*, depth u64) dclr.Decl*:
    if type == none || depth > 32 || not gl.SAFETY_FEATURES_ENABLED:
        ret none
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            if value.decl.defaultDestructorDecl != none:
                ret value.decl.defaultDestructorDecl
            ..
            match value.decl.kind as declarationKind:
            case dclr.DeclKind.Alias:
                ret defaultDestructorForType(declarationKind.target, depth + 1)
            else:
                ret none
            ..
        ..
        ret none
    case nt.Type.Templated:
        ret defaultDestructorForType(value.owner, depth + 1)
    case nt.Type.Owned:
        if nt.isPrototypeValue(value.ofType, 0):
            destructor, destructorError := coreRuntimeFunction("prototype.free")
            if destructorError.ok():
                ret destructor
            ..
        ..
        ret defaultDestructorForType(value.ofType, depth + 1)
    case nt.Type.Throwing:
        ret defaultDestructorForType(value.ofType, depth + 1)
    else:
        ret none
    ..
..

hasAutomaticDestructor(type nt.Type*) bool:
    ret defaultDestructorForType(type, 0) != none || (gl.SAFETY_FEATURES_ENABLED && nt.hasBoxedPrototypeField(type, 0))
..

declarationValueType(declaration dclr.Decl*) nt.Type*:
    if declaration == none: ret none ..
    match declaration.kind as kind:
    case dclr.DeclKind.Variable: ret kind.type
    case dclr.DeclKind.Argument: ret kind.type
    else: ret declaration.declType
    ..
..

functionArgumentDeclarations(declaration dclr.Decl*) dclr.DeclArray:
    if declaration == none: ret dclr.emptyDeclArray() ..
    match declaration.kind as kind:
    case dclr.DeclKind.Function: ret kind.args
    else: ret dclr.emptyDeclArray()
    ..
..

invalidateAutomaticDestruction(state LoweringState*, expression nt.Expr*) !void:
    if expression == none:
        ret
    ..
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Named:
        declaration := value.decl
        if declaration != none && hasAutomaticDestructor(declarationValueType(declaration)):
            try state.output.appendBorrowed("  store i1 false, ptr %destructor.live")
            try state.output.appendUint(declaration.id)
            try state.output.appendBorrowed("\n")
        ..
    else:
        ret
    ..
..

invalidateAutomaticDestructionForCall(state LoweringState*, target dclr.Decl*, receiver nt.Expr*) !void:
    if target == none || not target.defaultDestructor || receiver == none:
        ret
    ..
    receiverNode := nt.loadExpressionNode(receiver)
    match addrof receiverNode as access:
    case nt.Expr.MemberAccess:
        receiver = access.owner
    else:
        receiverNode = receiverNode
    ..
    try invalidateAutomaticDestruction(state, receiver)
..

statementDestructorDeclaration(statement nt.Stmt*) dclr.Decl*:
    if statement == none: ret none ..
    match statement as value:
    case nt.Stmt.Expression:
        expressionNode := nt.loadExpressionNode(value.expr)
        match addrof expressionNode as expression:
        case nt.Expr.VarDef:
            if hasAutomaticDestructor(expression.type): ret expression.decl ..
        case nt.Expr.VarDefAssign:
            if hasAutomaticDestructor(expression.type): ret expression.decl ..
        case nt.Expr.VarDefAssignDestructure:
            if hasAutomaticDestructor(declarationValueType(expression.valueDecl)): ret expression.valueDecl ..
        else:
            ret none
        ..
    else:
        ret none
    ..
    ret none
..

TypeLayout(
    size u64
    alignment u64
)

UnionVariantInfo(
    unionDecl dclr.Decl*
    tag u64
)

MatchBinding(
    declaration dclr.Decl*
    pointerId u64
    pointerKind u8
    isPointer bool
    parent MatchBinding*
)

ReflectionEmission(
    output builder.Builder*
    seen hm.HashMap[bool]*
)

DestructureErrorTarget(errorSlot str, endLabel str)

LoweringState(
    reflection ReflectionEmission*
    output builder.Builder*
    entryAllocas builder.Builder*
    entryInitializers builder.Builder*
    entryValueInitializers builder.Builder*
    returnType nt.Type*
    nextValue u64
    nextBlock u64
    breakTarget str
    continueTarget str
    deferFrame DeferFrame*
    loopDeferBoundary DeferFrame*
    functionArguments dclr.DeclArray
    hasContext bool
    hasLocalContext bool
    localContextId u64
    currentBlock str
    matchBindings MatchBinding*
    genericTypeArgs nt.NodeArray[nt.Type*]
    genericTypeParams dclr.DeclArray
    tryContextDepth u64
    destructureErrorTarget DestructureErrorTarget*
    tracePushSymbol str
    traceFunction str
    traceFile str
    traceNamespaceHash u64
    traceGlobals builder.Builder*
    nextTraceSite u64
)

CallArgumentSignature(
    typeParams dclr.DeclArray
    declaration dclr.Decl*
    functionType nt.Type*
    typeArgs nt.NodeArray[nt.Type*]
    receiverOffset u64
)

# Fixed-size storage belongs in the entry block. Keeping allocation separate
# from initialization lets the store remain on the control-flow path where the
# value becomes live, while LLVM sees a canonical static alloca.
appendAlloca(out builder.Builder*, resultPrefix str, resultId str, type str, count str, alignment str) !void:
    try out.appendBorrowed("  ")
    try out.appendBorrowed(resultPrefix)
    try out.appendCopy(resultId)
    try out.appendBorrowed(" = alloca ")
    try out.appendCopy(type)
    if count.countBytes() > 0:
        try out.appendBorrowed(", i64 ")
        try out.appendCopy(count)
    ..
    if alignment.countBytes() > 0:
        try out.appendBorrowed(", align ")
        try out.appendBorrowed(alignment)
    ..
    try out.appendBorrowed("\n")
..

appendEntryAlloca(state LoweringState*, resultPrefix str, resultId str, type str, count str, alignment str) !void:
    try appendAlloca(state.entryAllocas, resultPrefix, resultId, type, count, alignment)
..

ErrorOperand(
    text str
    valueId u64
    isValue bool
)

appendErrorOperand(out builder.Builder*, operand ErrorOperand) !void:
    if operand.isValue:
        try out.appendBorrowed("%v")
        try out.appendUint(operand.valueId)
    else:
        try out.appendCopy(operand.text)
    ..
..

appendTraceGlobalString(out builder.Builder*, prefix str, namespace u64, value str) !void:
    try out.appendBorrowed(prefix)
    try out.appendUint(namespace)
    try out.appendBorrowed(" = private unnamed_addr constant [")
    try out.appendUint(value.countBytes() + 1)
    try out.appendBorrowed(" x i8] c\"")
    try appendLLVMBytes(out, value)
    try out.appendBorrowed("\\00\", align 1\n")
..

appendTraceSiteName(out builder.Builder*, namespace u64, serial u64) !void:
    try out.appendBorrowed("@.magma.trace.site.")
    try out.appendUint(namespace)
    try out.appendBorrowed(".")
    try out.appendUint(serial)
..

appendTracePush(state LoweringState*, errorValue ErrorOperand, position org.FilePos) !u64:
    functionLength := state.traceFunction.countBytes()
    fileLength := state.traceFile.countBytes()
    serial := state.nextTraceSite
    state.nextTraceSite = serial + 1
    namespace := state.traceNamespaceHash
    if serial == 0:
        try appendTraceGlobalString(state.traceGlobals, "@.magma.trace.function.", namespace, state.traceFunction)
        try appendTraceGlobalString(state.traceGlobals, "@.magma.trace.file.", namespace, state.traceFile)
    ..
    try appendTraceSiteName(state.traceGlobals, namespace, serial)
    try state.traceGlobals.appendBorrowed(" = private constant { ptr, i64, ptr, i64, i32, i32 } { ptr getelementptr inbounds ([")
    try state.traceGlobals.appendUint(functionLength + 1)
    try state.traceGlobals.appendBorrowed(" x i8], ptr @.magma.trace.function.")
    try state.traceGlobals.appendUint(namespace)
    try state.traceGlobals.appendBorrowed(", i64 0, i64 0), i64 ")
    try state.traceGlobals.appendUint(functionLength)
    try state.traceGlobals.appendBorrowed(", ptr getelementptr inbounds ([")
    try state.traceGlobals.appendUint(fileLength + 1)
    try state.traceGlobals.appendBorrowed(" x i8], ptr @.magma.trace.file.")
    try state.traceGlobals.appendUint(namespace)
    try state.traceGlobals.appendBorrowed(", i64 0, i64 0), i64 ")
    try state.traceGlobals.appendUint(fileLength)
    try state.traceGlobals.appendBorrowed(", i32 ")
    try state.traceGlobals.appendUint(position.line)
    try state.traceGlobals.appendBorrowed(", i32 ")
    try state.traceGlobals.appendUint(position.column)
    try state.traceGlobals.appendBorrowed(" }\n")
    updatedErrorId := state.nextValue
    state.nextValue = updatedErrorId + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendUint(updatedErrorId)
    try state.output.appendBorrowed(" = call %type.error @")
    try state.output.appendCopy(state.tracePushSymbol)
    try state.output.appendBorrowed("(%type.error ")
    try appendErrorOperand(state.output, errorValue)
    try state.output.appendBorrowed(", ptr ")
    try appendTraceSiteName(state.output, namespace, serial)
    try state.output.appendBorrowed(")\n")
    ret updatedErrorId
..

setCurrentBlock(state LoweringState*, label str) !void:
    updated := try strings.copy(label)
    state.currentBlock = move updated
..

implicitContextDeclaration(declaration dclr.Decl*) !dclr.Decl*:
    if declaration == none:
        ret none
    ..
    ret declaration.implicitContextDecl
..

implicitContextTypeName(declaration dclr.Decl*) !$str:
    context := try implicitContextDeclaration(declaration)
    if context == none:
        throw "function has no implicit context binding"
    ..
    ret try typeName(context.declType)
..

appendFunctionContextSlot(entryAllocas builder.Builder*, entryInitializers builder.Builder*, declaration dclr.Decl*, hasContext bool) !$u64:
    if hasContext:
        ret 0
    ..
    context := try implicitContextDeclaration(declaration)
    if context == none:
        ret 0
    ..
    if not declaration.implicitContextNeedsSlot:
        ret 0
    ..
    contextType := try implicitContextTypeName(declaration)
    defer contextType.free()
    id := try strconv.formatUint(context.id)
    defer id.free()
    try appendAlloca(entryAllocas, "%slot", id, contextType, "", "")
    try entryInitializers.appendBorrowed("  store ")
    try entryInitializers.appendCopy(contextType)
    try entryInitializers.appendBorrowed(" zeroinitializer, ptr %slot")
    try entryInitializers.appendCopy(id)
    try entryInitializers.appendBorrowed("\n")
    ret context.id
..

appendContextPointer(out builder.Builder*, state LoweringState*) !void:
    if state.hasContext:
        try out.appendBorrowed("%ctx.in")
    elif state.hasLocalContext:
        try out.appendBorrowed("%slot")
        try out.appendUint(state.localContextId)
    else:
        try out.appendBorrowed("@magma.context.root")
    ..
..

newLoopSlotList() !$ls.List[u64]:
    ret try ls.new[u64](ctx.alloc, none)
..

appendLocalSlotAlloca(state LoweringState*, declaration dclr.Decl*, type nt.Type*, seen ls.List[u64]*) !void:
    if declaration == none || type == none:
        ret
    ..
    for i := 0 to seen.count():
        if try seen.get(i) == declaration.id:
            ret
        ..
    ..
    try seen.pushRight(declaration.id)
    lowered := try loweredTypeName(state, type)
    defer lowered.free()
    id := try strconv.formatUint(declaration.id)
    defer id.free()
    try appendEntryAlloca(state, "%slot", id, lowered, "", "")
    if hasAutomaticDestructor(type):
        try appendEntryAlloca(state, "%destructor.live", id, "i1", "", "")
        try state.entryInitializers.appendBorrowed("  store i1 false, ptr %destructor.live")
        try state.entryInitializers.appendCopy(id)
        try state.entryInitializers.appendBorrowed("\n")
    ..
..

appendArgumentDestructorState(entryAllocas builder.Builder*, entryInitializers builder.Builder*, declaration dclr.Decl*, type nt.Type*) !void:
    if declaration == none || not hasAutomaticDestructor(type):
        ret
    ..
    id := try strconv.formatUint(declaration.id)
    defer id.free()
    try appendAlloca(entryAllocas, "%destructor.live", id, "i1", "", "")
    try entryInitializers.appendBorrowed("  store i1 true, ptr %destructor.live")
    try entryInitializers.appendCopy(id)
    try entryInitializers.appendBorrowed("\n")
..

emitForLoopIndexAllocas(state LoweringState*, statement nt.Stmt*, seen ls.List[u64]*) !void:
    if statement == none:
        ret
    ..
    match statement as value:
    case nt.Stmt.Body:
        for i := 0 to value.statements.count():
            try emitForLoopIndexAllocas(state, try value.statements.get(i), seen)
        ..
    case nt.Stmt.If:
        try emitForLoopIndexAllocas(state, value.body, seen)
        try emitForLoopIndexAllocas(state, value.next, seen)
    case nt.Stmt.Elif:
        try emitForLoopIndexAllocas(state, value.body, seen)
        try emitForLoopIndexAllocas(state, value.next, seen)
    case nt.Stmt.Else:
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.Loop:
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.ForLoop:
        indexNode := nt.loadExpressionNode(value.index)
        match addrof indexNode as index:
        case nt.Expr.VarDefAssign:
            if index.decl == none:
                throw "for-loop index has no linked declaration"
            ..
            try appendLocalSlotAlloca(state, index.decl, index.type, seen)
        else:
            throw "for-loop index must be an initialized variable"
        ..
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.Defer:
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.OnError:
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.Unsafe:
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.Bounded:
        try emitForLoopIndexAllocas(state, value.body, seen)
    case nt.Stmt.Match:
        if value.bindingDecl != none:
            bindingType := try expressionType(value.expression)
            try appendLocalSlotAlloca(state, value.bindingDecl, bindingType, seen)
        ..
        for i := 0 to value.cases.count():
            item := try value.cases.get(i)
            try emitForLoopIndexAllocas(state, item.body, seen)
        ..
        try emitForLoopIndexAllocas(state, value.elseBody, seen)
    case nt.Stmt.Expression:
        expressionNode := nt.loadExpressionNode(value.expr)
        match addrof expressionNode as expressionValue:
        case nt.Expr.VarDef:
            try appendLocalSlotAlloca(state, expressionValue.decl, expressionValue.type, seen)
        case nt.Expr.VarDefAssign:
            if expressionValue.type == none:
                throw "initialized variable has no checked type during slot allocation"
            ..
            try appendLocalSlotAlloca(state, expressionValue.decl, expressionValue.type, seen)
        case nt.Expr.VarDefAssignDestructure:
            callType := try expressionType(expressionValue.call)
            innerType := try throwingValueType(callType)
            if expressionValue.valueDecl != none:
                try appendLocalSlotAlloca(state, expressionValue.valueDecl, innerType, seen)
            ..
            if expressionValue.errorDecl != none:
                try appendLocalSlotAlloca(state, expressionValue.errorDecl, expressionValue.errorDecl.declType, seen)
            ..
        else:
            expressionNode = expressionNode
        ..
    else:
        ret
    ..
..

isThrowingType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Throwing:
        ret true
    else:
        ret false
    ..
..

isThrowingVoidType(type nt.Type*) !bool:
    if type == none: ret false ..
    match type as value:
    case nt.Type.Throwing:
        ret try isVoidType(value.ofType)
    else:
        ret false
    ..
..

sameDeclarationIdentity(left dclr.Decl*, right dclr.Decl*) bool:
    if left == right: ret true ..
    if left == none || right == none: ret false ..
    if left.id == right.id:
        if left.module == none || right.module == none: ret false ..
        if left.module == right.module: ret true ..
        if strings.compare(left.module.path, right.module.path): ret true ..
    ..
    ret false
..

findMatchBinding(state LoweringState*, declaration dclr.Decl*) MatchBinding*:
    binding := state.matchBindings
    loop binding != none:
        if sameDeclarationIdentity(binding.declaration, declaration):
            ret binding
        ..
        binding = binding.parent
    ..
    ret none
..

throwingValueType(type nt.Type*) !nt.Type*:
    match type as value:
    case nt.Type.Throwing:
        ret value.ofType
    else:
        throw "throwing operation is inside a non-throwing function"
    ..
..

isStructType(type nt.Type*, depth u64) !bool:
    if type == none || depth > 64:
        ret false
    ..
    match type as value:
    case nt.Type.Owned:
        ret try isStructType(value.ofType, depth + 1)
    case nt.Type.Templated:
        ret try isStructType(value.owner, depth + 1)
    case nt.Type.Named:
        if value.decl == none:
            ret false
        ..
        match value.decl.kind as kind:
        case dclr.DeclKind.Struct:
            ret true
        case dclr.DeclKind.Alias:
            ret try isStructType(kind.target, depth + 1)
        else:
            ret false
        ..
    else:
        ret false
    ..
..

usesThrowingStructOutPointer(type nt.Type*) !bool:
    if FEATURE_THROWING_STRUCT_OUT_POINTER == false || type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Throwing:
        ret try isStructType(value.ofType, 0)
    else:
        ret false
    ..
..

functionReturnType(type nt.Type*) !$str:
    if try usesThrowingStructOutPointer(type):
        ret try strings.copy("%type.error")
    ..
    ret try typeName(type)
..

isVoidType(type nt.Type*) !bool:
    lowered := try typeName(type)
    defer lowered.free()
    ret strings.compare(lowered, "void")
..

expressionType(expression nt.Expr*) !nt.Type*:
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Literal:
        if value.type == none: throw "literal has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Zero:
        if value.type == none: throw "zero expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Named:
        if value.type == none: throw "named expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.EnumVariant:
        if value.type == none: throw "enum variant has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.InferredStructConstructor:
        if value.type == none: throw "inferred struct constructor has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.MemberAccess:
        if value.type == none: throw "member access has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Subscript:
        if value.type == none: throw "subscript has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Array:
        if value.type == none: throw "array expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.NumberCast:
        ret value.type
    case nt.Expr.InlineLLVM:
        if value.type == none: throw "inline LLVM expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.VarDef:
        if value.type == none: throw "variable definition has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.VarDefAssign:
        if value.type == none: throw "variable assignment has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.TypeInfo:
        if value.type == none: throw "typeinfo expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Sizeof:
        if value.type == none: throw "sizeof expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Unary:
        if value.type == none: throw "unary expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Move:
        if value.type == none: throw "move expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Binary:
        if value.type == none: throw "binary expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.DirectCall:
        if value.type == none: throw "direct call has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.TemplatedDirectCall:
        if value.type == none: throw "templated direct call has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.IndirectCall:
        if value.type == none: throw "indirect call has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.TemplatedIndirectCall:
        if value.type == none: throw "templated indirect call has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Try:
        if value.type == none: throw "try expression has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.GenericApply:
        if value.type == none: throw "generic application has no checked type in LLVM lowering" ..
        ret value.type
    case nt.Expr.Assign:
        if value.type == none: throw "assignment has no checked type in LLVM lowering" ..
        ret value.type
    else: throw "expression does not have a lowered value type"
    ..
..

expressionSourcePosition(expression nt.Expr*) !org.FilePos:
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.DirectCall: ret value.sourcePos
    case nt.Expr.TemplatedDirectCall: ret value.sourcePos
    case nt.Expr.IndirectCall: ret value.sourcePos
    case nt.Expr.TemplatedIndirectCall: ret value.sourcePos
    else: throw "error propagation site has no source position"
    ..
..

appendType(out builder.Builder*, type nt.Type*) !void:
    try out.appendOwned(try typeName(type))
..

stringGlobalName(value str) !$str:
    digest := try strconv.formatUint(hash.string(value))
    defer digest.free()
    prefix := try strings.concat(".magma.str.", digest)
    ret move prefix
..

llvmHexDigit(value u8) u8:
    if value < 10:
        ret value + 48
    ..
    ret value - 10 + 65
..

appendLLVMBytes(out builder.Builder*, value str) !void:
    for i := 0 to value.countBytes():
        byte := strings.byteAt(value, i)
        if byte >= 32 && byte <= 126 && byte != 34 && byte != 92:
            try out.addByte(byte)
        else:
            try out.addByte(92)
            try out.addByte(llvmHexDigit(byte >> 4))
            try out.addByte(llvmHexDigit(byte & 15))
        ..
    ..
..

emitOneStringGlobal(out builder.Builder*, value str) !void:
    length := value.countBytes() + 1
    try out.appendBorrowed("@")
    try out.appendOwned(try stringGlobalName(value))
    try out.appendBorrowed(" = private unnamed_addr constant [")
    try out.appendUint(length)
    try out.appendBorrowed(" x i8] c\"")
    try appendLLVMBytes(out, value)
    try out.appendBorrowed("\\00\", align 1\n")
..

reflectionSymbol(key str, suffix str) !$str:
    out := try builder.new()
    defer out.free()
    try out.appendBorrowed("@\".magma.typeinfo.")
    try appendLLVMBytes(addrof out, key)
    try out.appendBorrowed(".")
    try out.appendCopy(suffix)
    try out.appendBorrowed("\"")
    ret try out.build()
..

appendReflectionTypeName(out builder.Builder*, type nt.Type*) !void:
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                try appendReflectionTypeName(out, declaration.target)
            else:
                try out.appendCopy(declarationName(value.decl))
            ..
            ret
        ..
        if value.name != none:
            match value.name as name:
            case nt.Name.Simple:
                try out.appendCopy(name.name)
                ret
            else:
                type = type
            ..
        ..
    case nt.Type.Pointer:
        try appendReflectionTypeName(out, value.toType)
        try out.appendBorrowed("*")
        ret
    case nt.Type.Slice:
        try appendReflectionTypeName(out, value.ofType)
        try out.appendBorrowed("[]")
        ret
    case nt.Type.Templated:
        try appendReflectionTypeName(out, value.owner)
        try out.appendBorrowed("[")
        for i := 0 to value.args.count():
            if i != 0:
                try out.appendBorrowed(", ")
            ..
            try appendReflectionTypeName(out, try value.args.get(i))
        ..
        try out.appendBorrowed("]")
        ret
    case nt.Type.Owned:
        try out.appendBorrowed("$")
        try appendReflectionTypeName(out, value.ofType)
        ret
    case nt.Type.Throwing:
        try out.appendBorrowed("!")
        try appendReflectionTypeName(out, value.ofType)
        ret
    else:
        type = type
    ..
    try out.appendOwned(try typeName(type))
..

reflectionName(type nt.Type*) !$str:
    out := try builder.new()
    defer out.free()
    try appendReflectionTypeName(addrof out, type)
    ret try out.build()
..

emitReflectionName(globals builder.Builder*, record builder.Builder*, symbol str, name str) !void:
    try globals.appendCopy(symbol)
    try globals.appendBorrowed(" = private unnamed_addr constant [")
    try globals.appendUint(name.countBytes() + 1)
    try globals.appendBorrowed(" x i8] c\"")
    try appendLLVMBytes(globals, name)
    try globals.appendBorrowed("\\00\", align 1\n")

    try record.appendBorrowed("%type.str { ptr ")
    try record.appendCopy(symbol)
    try record.appendBorrowed(", i64 ")
    try record.appendUint(name.countBytes())
    try record.appendBorrowed(", ptr null, ptr null }")
..

const REFLECTION_FIELD_IR str = "{ %type.str, ptr, i64, i64, i64 }"

emitReflectionField(reflection ReflectionEmission*, fields builder.Builder*, key str, index u64, name str, type nt.Type*, offset u64) !u64:
    layout := try layoutOfType(type, 0)
    fieldOffset := fieldPlacement(offset, layout)
    descriptor := try emitTypeInfo(reflection, type)
    defer descriptor.free()
    indexText := try strconv.formatUint(index)
    defer indexText.free()
    nameSymbol := try reflectionSymbol(key, indexText)
    defer nameSymbol.free()

    if index != 0:
        try fields.appendBorrowed(", ")
    ..
    try fields.appendBorrowed(REFLECTION_FIELD_IR)
    try fields.appendBorrowed(" { ")
    try emitReflectionName(reflection.output, fields, nameSymbol, name)
    try fields.appendBorrowed(", ptr ")
    try fields.appendCopy(descriptor)
    try fields.appendBorrowed(", i64 ")
    try fields.appendUint(fieldOffset)
    try fields.appendBorrowed(", i64 ")
    try fields.appendUint(layout.size)
    try fields.appendBorrowed(", i64 ")
    try fields.appendUint(layout.alignment)
    try fields.appendBorrowed(" }")
    ret fieldOffset + layout.size
..

emitReflectionFields(reflection ReflectionEmission*, fields builder.Builder*, key str, type nt.Type*) !u64:
    offset u64 = 0
    match type as value:
    case nt.Type.Named:
        if value.decl == none:
            ret 0
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Struct:
            for i := 0 to declaration.fields.count():
                field := try declaration.fields.get(i)
                match field.kind as member:
                case dclr.DeclKind.Field:
                    offset = try emitReflectionField(reflection, fields, key, i, member.name, member.type, offset)
                else:
                    throw "non-field declaration in reflection layout"
                ..
            ..
            ret declaration.fields.count()
        else:
            ret 0
        ..
    case nt.Type.Templated:
        header := try specializedStructHeader(type)
        for i := 0 to header.fields.count():
            expression := nt.loadExpressionNode(try header.fields.get(i))
            match addrof expression as member:
            case nt.Expr.VarDef:
                offset = try emitReflectionField(reflection, fields, key, i, member.name, member.type, offset)
            else:
                throw "specialized structure contains a non-field"
            ..
        ..
        ret header.fields.count()
    else:
        ret 0
    ..
..

emitTypeInfo(reflection ReflectionEmission*, type nt.Type*) !$str:
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret try emitTypeInfo(reflection, declaration.target)
            else:
                type = type
            ..
        ..
    else:
        type = type
    ..

    keyBuilder := try builder.new()
    defer keyBuilder.free()
    try appendTypeKey(addrof keyBuilder, type, 0)
    key := try keyBuilder.build()
    defer key.free()
    symbol := try reflectionSymbol(key, "descriptor")
    onerror symbol.free()
    if reflection.seen.contains(key):
        ret move symbol
    ..
    try reflection.seen.setBorrowed(key, true)

    layout := try layoutOfType(type, 0)
    fields := try builder.new()
    defer fields.free()
    count := try emitReflectionFields(reflection, addrof fields, key, type)
    table := try reflectionSymbol(key, "fields")
    defer table.free()
    out := reflection.output
    if count != 0:
        try out.appendCopy(table)
        try out.appendBorrowed(" = private constant [")
        try out.appendUint(count)
        try out.appendBorrowed(" x ")
        try out.appendBorrowed(REFLECTION_FIELD_IR)
        try out.appendBorrowed("] [")
        try out.appendOwned(try fields.build())
        try out.appendBorrowed("]\n")
    ..
    name := try reflectionName(type)
    defer name.free()
    nameSymbol := try reflectionSymbol(key, "name")
    defer nameSymbol.free()
    record := try builder.new()
    defer record.free()
    try emitReflectionName(out, addrof record, nameSymbol, name)
    try out.appendCopy(symbol)
    try out.appendBorrowed(" = linkonce_odr constant { %type.str, i64, i64, %type.slice } { ")
    try out.appendOwned(try record.build())
    try out.appendBorrowed(", i64 ")
    try out.appendUint(layout.size)
    try out.appendBorrowed(", i64 ")
    try out.appendUint(layout.alignment)
    try out.appendBorrowed(", %type.slice ")
    if count == 0:
        try out.appendBorrowed("zeroinitializer")
    else:
        try out.appendBorrowed("{ ptr ")
        try out.appendCopy(table)
        try out.appendBorrowed(", i64 ")
        try out.appendUint(count)
        try out.appendBorrowed(" }")
    ..
    try out.appendBorrowed(" }\n")
    ret move symbol
..

emitStringGlobals(out builder.Builder*, file fctx.FileCtx*) !void:
    seen := try hm.new[bool](8, none)
    defer seen.free()
    for i := 0 to file.tokens.count():
        token := try file.tokens.get(i)
        if token.type != tokens.TkType.LIT_STR || seen.contains(token.repr):
            continue
        ..
        try seen.setBorrowed(token.repr, true)
        try emitOneStringGlobal(out, token.repr)
    ..
    for i := 0 to file.syntheticStrings.count():
        value := try file.syntheticStrings.get(i)
        if seen.contains(value):
            continue
        ..
        try seen.setBorrowed(value, true)
        try emitOneStringGlobal(out, value)
    ..
..

appendStringConstant(out builder.Builder*, value str) !void:
    try out.appendBorrowed("%type.str ")
    try out.appendOwned(try stringConstantValue(value))
..

stringConstantValue(value str) !$str:
    name := try stringGlobalName(value)
    defer name.free()
    length := try strconv.formatUint(value.countBytes() + 1)
    defer length.free()
    byteCount := try strconv.formatUint(value.countBytes())
    defer byteCount.free()
    first := try strings.concat("{ ptr getelementptr inbounds ([", length)
    defer first.free()
    second := try strings.concat(first, " x i8], ptr @")
    defer second.free()
    third := try strings.concat(second, name)
    defer third.free()
    fourth := try strings.concat(third, ", i64 0, i64 0), i64 ")
    defer fourth.free()
    fifth := try strings.concat(fourth, byteCount)
    defer fifth.free()
    ret try strings.concat(fifth, ", ptr null, ptr null }")
..

emitGlobalStructValue(out builder.Builder*, reflection ReflectionEmission*, constructor dclr.Decl*, args nt.NodeArray[nt.Expr*]) !void:
    match constructor.kind as constructorKind:
    case dclr.DeclKind.Struct:
        try out.appendBorrowed("{")
        for globalFieldIndex := 0 to constructorKind.fields.count():
            if globalFieldIndex != 0:
                try out.appendBorrowed(", ")
            ..
            field := try constructorKind.fields.get(globalFieldIndex)
            match field.kind as structField:
            case dclr.DeclKind.Field:
                try appendType(out, structField.type)
                try out.appendBorrowed(" ")
                fieldInitializer nt.Expr* = none
                for argumentIndex := 0 to args.count():
                    initializerArgument := try args.get(argumentIndex)
                    argumentNode := nt.loadExpressionNode(initializerArgument)
                    match addrof argumentNode as argument:
                    case nt.Expr.Assign:
                        if not argument.hasResolvedFieldIndex:
                            throw "global struct constructor has an unresolved field index"
                        ..
                        if argument.resolvedFieldIndex == globalFieldIndex:
                            fieldInitializer = argument.expr
                        ..
                    else:
                        if argumentIndex == globalFieldIndex:
                            fieldInitializer = initializerArgument
                        ..
                    ..
                ..
                if fieldInitializer != none:
                    try out.appendOwned(try emitConstantExpression(reflection, fieldInitializer))
                else:
                    try out.appendBorrowed("zeroinitializer")
                ..
            else:
                throw "struct constructor field has no field type"
            ..
        ..
        try out.appendBorrowed("}")
    else:
        throw "global constructor initializer must construct a struct"
    ..
..

emitGlobalArrayValue(out builder.Builder*, reflection ReflectionEmission*, symbol str, array nt.Expr.Array*, args nt.NodeArray[nt.Expr*]) !void:
    if array.length == none || not array.hasResolvedLength:
        throw "global array constructor has no checked fixed length"
    ..
    length := try strconv.formatUint(array.resolvedLength)
    defer length.free()
    elementType := try typeName(array.type)
    defer elementType.free()
    backingSymbol := try strings.concat(symbol, ".storage")
    defer backingSymbol.free()
    try out.appendBorrowed("{ ptr getelementptr inbounds ([")
    try out.appendCopy(length)
    try out.appendBorrowed(" x ")
    try out.appendCopy(elementType)
    try out.appendBorrowed("], ptr @")
    try out.appendCopy(backingSymbol)
    try out.appendBorrowed(", i64 0, i64 0), i64 ")
    try out.appendCopy(length)
    try out.appendBorrowed(" }\n@")
    try out.appendCopy(backingSymbol)
    try out.appendBorrowed(" = private global [")
    try out.appendCopy(length)
    try out.appendBorrowed(" x ")
    try out.appendCopy(elementType)
    lengthValue := array.resolvedLength
    if args.count() == 0:
        try out.appendBorrowed("] zeroinitializer")
        ret
    ..
    try out.appendBorrowed("] [")
    if array.resolvedIndices.count() != args.count():
        throw "checked global array constructor has an incomplete index map"
    ..
    for i := 0 to lengthValue:
        if i != 0:
            try out.appendBorrowed(", ")
        ..
        selected nt.Expr* = none
        for j := 0 to args.count():
            candidate := try args.get(j)
            candidateNode := nt.loadExpressionNode(candidate)
            candidateValue nt.Expr* = candidate
            candidateIndex := try array.resolvedIndices.get(j)
            match addrof candidateNode as assignment:
            case nt.Expr.Assign:
                candidateValue = assignment.expr
            case nt.Expr.VarDefAssign:
                candidateValue = assignment.assignment
            else:
                candidateNode = candidateNode
            ..
            if candidateIndex == i:
                selected = candidateValue
                break
            ..
        ..
        try out.appendCopy(elementType)
        try out.appendBorrowed(" ")
        if selected == none:
            try out.appendBorrowed("zeroinitializer")
        else:
            try out.appendOwned(try emitConstantExpression(reflection, selected))
        ..
    ..
    try out.appendBorrowed("]")
..

declarationNoContext(declaration dclr.Decl*) !bool:
    if declaration == none:
        throw "call declaration has no checked calling convention"
    ..
    ret try typeNoContext(declaration.declType)
..

declarationLinkName(declaration dclr.Decl*) !$str:
    if declaration == none:
        throw "function has no checked declaration"
    ..
    if declaration.externalName != "":
        ret try strings.copy(declaration.externalName)
    ..
    if declaration.exportName != "":
        ret try strings.copy(declaration.exportName)
    ..
    ret try symbolName(declaration)
..


methodReceiver(declaration dclr.Decl*) !dclr.Decl*:
    if declaration == none:
        throw "method has no checked declaration"
    ..
    ret declaration.receiverDecl
..

methodHasGenericOwner(declaration dclr.Decl*) !bool:
    if declaration == none:
        throw "generic method has no checked declaration"
    ..
    match declaration.methodOwnerType as ownerType:
    case nt.Type.Templated: ret true
    else: ret false
    ..
..

specializationParameters(specialization nt.Specialization*) !dclr.DeclArray:
    if specialization == none || specialization.template == none:
        throw "checked specialization has no template declaration"
    ..
    ret specialization.typeParams
..

typeNoContext(type nt.Type*) !bool:
    if type == none:
        throw "callable type is missing checked calling convention"
    ..
    match type as value:
    case nt.Type.Function:
        ret value.noContext
    case nt.Type.Pointer:
        match value.toType as pointed:
        case nt.Type.Function:
            ret pointed.noContext
        else:
            throw "indirect call target is not a checked function pointer"
        ..
    case nt.Type.Owned:
        ret try typeNoContext(value.ofType)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declarationKind:
            case dclr.DeclKind.Alias:
                ret try typeNoContext(declarationKind.target)
            else:
                throw "indirect call target has no checked function type"
            ..
        ..
        throw "indirect call target has an unresolved checked type"
    else:
        throw "indirect call target has no checked function type"
    ..
..

appendArgumentName(out builder.Builder*, declaration dclr.Decl*) !void:
    try out.appendBorrowed("%arg")
    try out.appendUint(declaration.id)
..

emitConstantStructConstructor(reflection ReflectionEmission*, declaration dclr.Decl*, args nt.NodeArray[nt.Expr*]) !$str:
    structure := declaration.kind
    fields dclr.DeclArray
    match structure as kind:
    case dclr.DeclKind.Struct:
        fields = kind.fields
    else:
        throw "constant constructor is not a structure"
    ..
    out := try builder.new()
    defer out.free()
    try out.appendBorrowed("{")
    for i := 0 to fields.count():
        fieldDecl := try fields.get(i)
        match fieldDecl.kind as field:
        case dclr.DeclKind.Field:
            if i != 0: try out.appendBorrowed(", ") ..
            selected nt.Expr* = none
            for j := 0 to args.count():
                candidate := try args.get(j)
                candidateNode := nt.loadExpressionNode(candidate)
                selectedFieldIndex := j
                match addrof candidateNode as assignment:
                case nt.Expr.Assign:
                    if not assignment.hasResolvedFieldIndex:
                        throw "constant struct constructor has an unresolved field index"
                    ..
                    selectedFieldIndex = assignment.resolvedFieldIndex
                    if selectedFieldIndex == i: selected = assignment.expr ..
                else:
                    if selectedFieldIndex == i: selected = candidate ..
                ..
            ..
            if selected == none: throw "constant structure field has no initializer" ..
            try out.appendOwned(try typeName(field.type))
            try out.appendBorrowed(" ")
            try out.appendOwned(try emitConstantExpression(reflection, selected))
        else:
            throw "constant structure contains a non-field declaration"
        ..
    ..
    try out.appendBorrowed("}")
    result := try out.build()
    ret move result
..

emitConstantExpression(reflection ReflectionEmission*, expression nt.Expr*) !$str:
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Zero:
        ret try strings.copy("zeroinitializer")
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number:
            ret try strings.copy(literal.value)
        case nt.Literal.HexNumber:
            ret try strings.copy(literal.value)
        case nt.Literal.Boolean:
            if literal.value:
                ret try strings.copy("1")
            ..
            ret try strings.copy("0")
        case nt.Literal.Char8:
            if literal.value.countBytes() != 1:
                throw "invalid 8-bit constant character"
            ..
            ret try strconv.formatUint(cast.u8to64(strings.byteAt(literal.value, 0)))
        case nt.Literal.Char32:
            input u8[] = slices.fromPtr(strings.toPtr(literal.value), literal.value.countBytes())
            codepoint := try utf8.decode(input)
            ret try strconv.formatUint(cast.u32to64(codepoint.value))
        case nt.Literal.None:
            ret try strings.copy("null")
        case nt.Literal.String:
            ret try stringConstantValue(literal.value)
        else:
            throw "unsupported compile-time constant in LLVM lowering"
        ..
    case nt.Expr.TypeInfo:
        ret try emitTypeInfo(reflection, value.operand)
    case nt.Expr.Sizeof:
        lowered := try typeName(value.operand)
        defer lowered.free()
        prefix := try strings.concat("ptrtoint (ptr getelementptr (", lowered)
        defer prefix.free()
        ret try strings.concat(prefix, ", ptr null, i64 1) to i64)")
    case nt.Expr.CompilerKnown:
        if value.resolvedValue == "":
            throw "compiler-known constant has no checked value"
        ..
        ret try strings.copy(value.resolvedValue)
    case nt.Expr.Move:
        ret try emitConstantExpression(reflection, value.operand)
    case nt.Expr.Assign:
        ret try emitConstantExpression(reflection, value.expr)
    case nt.Expr.VarDefAssign:
        ret try emitConstantExpression(reflection, value.assignment)
    case nt.Expr.IndirectCall:
        if value.callKind == nt.CallKind.StructConstructor && value.target != none:
            ret try emitConstantStructConstructor(reflection, value.target, value.args)
        ..
        throw "global constant call has no checked struct-constructor classification"
    case nt.Expr.TemplatedIndirectCall:
        if value.callKind == nt.CallKind.StructConstructor && value.target != none:
            ret try emitConstantStructConstructor(reflection, value.target, value.args)
        ..
        throw "global templated constant call has no checked struct-constructor classification"
    case nt.Expr.Named:
        if value.decl == none:
            throw "unresolved name in compile-time constant"
        ..
        match value.decl.kind as declarationKind:
        case dclr.DeclKind.Variable:
            if declarationKind.isConst && declarationKind.initializer != none:
                ret try emitConstantExpression(reflection, declarationKind.initializer)
            ..
            if declarationKind.isGlobal || (try isModuleVariable(value.decl)):
                symbol := try symbolName(value.decl)
                defer symbol.free()
                ret try strings.concat("@", symbol)
            ..
        case dclr.DeclKind.Function:
            symbol := try declarationLinkName(value.decl)
            defer symbol.free()
            ret try strings.concat("@", symbol)
        case dclr.DeclKind.EnumVariant:
            if value.decl.enumInitializer != none:
                ret try emitConstantExpression(reflection, value.decl.enumInitializer)
            ..
            ret try strconv.formatUint(value.decl.enumIndex)
        else:
            value = value
        ..
        throw "name is not a compile-time constant"
    case nt.Expr.EnumVariant:
        if value.decl == none:
            throw "unresolved enum variant in compile-time constant"
        ..
        ret try enumVariantValue(reflection, value.decl)
    case nt.Expr.InferredStructConstructor:
        if value.decl == none:
            throw "unresolved inferred struct constructor in compile-time constant"
        ..
        ret try emitConstantStructConstructor(reflection, value.decl, value.args)
    case nt.Expr.MemberAccess:
        declaration dclr.Decl* = none
        memberNode := nt.loadExpressionNode(value.member)
        match addrof memberNode as resolvedMember:
        case nt.Expr.Named:
            declaration = resolvedMember.decl
        else:
            throw "member constant has no checked name"
        ..
        if declaration == none:
            throw "unresolved member in compile-time constant"
        ..
        match declaration.kind as declarationKind:
        case dclr.DeclKind.Function:
            symbol := try declarationLinkName(declaration)
            defer symbol.free()
            ret try strings.concat("@", symbol)
        case dclr.DeclKind.Variable:
            if declarationKind.isGlobal || (try isModuleVariable(declaration)):
                symbol := try symbolName(declaration)
                defer symbol.free()
                ret try strings.concat("@", symbol)
            ..
        case dclr.DeclKind.EnumVariant:
            ret try enumVariantValue(reflection, declaration)
        else:
            declaration = declaration
        ..
        throw "member is not a compile-time constant"
    case nt.Expr.Subscript:
        throw "subscript expression is not a compile-time LLVM constant"
    case nt.Expr.Array:
        throw "array expression is not a compile-time LLVM constant"
    case nt.Expr.DirectCall:
        if value.callKind == nt.CallKind.StructConstructor && value.decl != none:
            ret try emitConstantStructConstructor(reflection, value.decl, value.args)
        ..
        throw "direct constant call has no checked struct-constructor classification"
    case nt.Expr.TemplatedDirectCall:
        if value.callKind == nt.CallKind.StructConstructor && value.decl != none:
            ret try emitConstantStructConstructor(reflection, value.decl, value.args)
        ..
        throw "templated direct constant call has no checked struct-constructor classification"
    case nt.Expr.GenericApply:
        throw "generic application is not a compile-time LLVM constant"
    case nt.Expr.Unary:
        throw "unary expression is not a compile-time LLVM constant"
    case nt.Expr.Binary:
        throw "binary expression is not a compile-time LLVM constant"
    else:
        throw "global initializer is not a supported LLVM constant"
    ..
..

enumVariantValue(reflection ReflectionEmission*, declaration dclr.Decl*) !$str:
    if declaration == none:
        throw "enum variant has no checked declaration"
    ..
    if declaration.enumInitializer != none:
        ret try emitConstantExpression(reflection, declaration.enumInitializer)
    ..
    ret try strconv.formatUint(declaration.enumIndex)
..

emitResolvedCall(state LoweringState*, position org.FilePos, kind nt.CallKind, target dclr.Decl*, owner nt.Expr*, resultType nt.Type*, args nt.NodeArray[nt.Expr*], typeArgs nt.NodeArray[nt.Type*]) !$str:
    result, loweringError := emitResolvedCallImpl(state, kind, target, owner, resultType, args, typeArgs)
    if loweringError.nok():
        if loweringError.code() == ERR_MISSING_LOWERING_TYPE_PARAMETER:
            file := try gl.files.get(state.traceFile)
            site := LoweringDiagnosticSite(position=position, hasSourceSpan=false, sourceStart=0, sourceEnd=0)
            try logMissingLoweringTypeParameter(file, site, loweringError)
            throw errs.failure("LLVM lowering stopped after reporting an unresolved generic type parameter")
        ..
        throw loweringError
    ..
    ret move result
..

emitResolvedCallImpl(state LoweringState*, kind nt.CallKind, target dclr.Decl*, owner nt.Expr*, resultType nt.Type*, args nt.NodeArray[nt.Expr*], typeArgs nt.NodeArray[nt.Type*]) !$str:
    if kind == nt.CallKind.ProtoImpl || kind == nt.CallKind.ProtoImplBorrow:
        ret try emitProtoImplementation(state, owner, resultType)
    ..
    if kind == nt.CallKind.ProtoView || kind == nt.CallKind.ProtoViewBorrow:
        ret try emitProtoView(state, owner, resultType, kind == nt.CallKind.ProtoView)
    ..
    if kind == nt.CallKind.ProtoMethod:
        ret try emitProtoMethodCall(state, owner, resultType, args)
    ..
    if kind == nt.CallKind.StaticMethod:
        ret try emitStaticMethodCall(state, owner, resultType, args, typeArgs)
    ..
    if kind == nt.CallKind.ArrayConstructor:
        arrayNode := nt.loadExpressionNode(owner)
        match addrof arrayNode as array:
        case nt.Expr.Array:
            ret try emitArrayConstructor(state, array, args)
        else:
            throw "checked array-constructor call has no array type node"
        ..
    ..
    if kind == nt.CallKind.StructConstructor:
        if target == none:
            throw "checked struct constructor has no target declaration"
        ..
        ret try emitStructConstructor(state, resultType, target, args)
    ..
    if kind == nt.CallKind.UnionConstructor:
        if target == none:
            throw "checked union constructor has no target declaration"
        ..
        ret try emitUnionVariantConstructor(state, resultType, target, args)
    ..
    if kind == nt.CallKind.FunctionCall:
        if target == none:
            throw "checked function call has no target declaration"
        ..
        if typeArgs.count() != 0:
            specialization := try loweredSpecializationSymbol(state, target, typeArgs)
            defer specialization.free()
            signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=target, functionType=none, typeArgs=typeArgs, receiverOffset=0)
            ret try emitCallSymbol(state, resultType, specialization, args, signature, false, try declarationNoContext(target))
        ..
        match target.kind as functionKind:
        case dclr.DeclKind.Function:
            if functionKind.typeParams.count() != 0:
                throw "checked function call has no specialization arguments"
            ..
        else:
            throw "checked function call target is not a function"
        ..
        ret try emitCall(state, resultType, target, args)
    ..
    if kind == nt.CallKind.Indirect:
        callee := try emitExpr(state, owner)
        defer callee.free()
        signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=none, functionType=try expressionType(owner), typeArgs=nt.emptyTypeArray(), receiverOffset=0)
        ret try emitCallSymbol(state, resultType, callee, args, signature, true, try typeNoContext(try expressionType(owner)))
    ..
    throw "call reached LLVM lowering without a checked call classification"
..

emitExpr(state LoweringState*, expression nt.Expr*) !$str:
    match expression as value:
    case nt.Expr.Zero:
        ret try strings.copy("zeroinitializer")
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number:
            ret try strings.copy(literal.value)
        case nt.Literal.HexNumber:
            ret try strings.copy(literal.value)
        case nt.Literal.Boolean:
            if literal.value:
                ret try strings.copy("1")
            ..
            ret try strings.copy("0")
        case nt.Literal.String:
            name := try stringGlobalName(literal.value)
            defer name.free()
            arrayLength := literal.value.countBytes() + 1
            byteCount := literal.value.countBytes()
            firstId := try strconv.formatUint(state.nextValue)
            defer firstId.free()
            state.nextValue = state.nextValue + 1
            secondId := try strconv.formatUint(state.nextValue)
            defer secondId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(firstId)
            try state.output.appendBorrowed(" = insertvalue %type.str zeroinitializer, ptr getelementptr inbounds ([")
            try state.output.appendUint(arrayLength)
            try state.output.appendBorrowed(" x i8], ptr @")
            try state.output.appendCopy(name)
            try state.output.appendBorrowed(", i64 0, i64 0), 0\n  %v")
            try state.output.appendCopy(secondId)
            try state.output.appendBorrowed(" = insertvalue %type.str %v")
            try state.output.appendCopy(firstId)
            try state.output.appendBorrowed(", i64 ")
            try state.output.appendUint(byteCount)
            try state.output.appendBorrowed(", 1\n")
            ret try strings.concat("%v", secondId)
        case nt.Literal.Char8:
            if literal.value.countBytes() != 1:
                throw "invalid 8-bit character literal reached LLVM lowering"
            ..
            ret try strconv.formatUint(cast.u8to64(strings.byteAt(literal.value, 0)))
        case nt.Literal.Char32:
            input u8[] = slices.fromPtr(strings.toPtr(literal.value), literal.value.countBytes())
            codepoint := try utf8.decode(input)
            ret try strconv.formatUint(cast.u32to64(codepoint.value))
        case nt.Literal.None:
            ret try strings.copy("null")
        else:
            throw "unsupported literal in LLVM lowering"
        ..
    case nt.Expr.Array:
        ret try emitArrayConstructor(state, value, nt.emptyExpressionArray())
    case nt.Expr.Named:
        if value.decl == none:
            throw "unresolved name reached LLVM lowering"
        ..
        if value.decl.isImplicitContext:
            contextType := try typeName(value.type)
            defer contextType.free()
            contextId := try strconv.formatUint(state.nextValue)
            defer contextId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(contextId)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(contextType)
            try state.output.appendBorrowed(", ptr ")
            if state.hasContext:
                try state.output.appendBorrowed("%ctx.in")
            elif state.hasLocalContext:
                try state.output.appendBorrowed("%slot")
                try state.output.appendUint(state.localContextId)
            else:
                throw "implicit context binding has no storage in this function"
            ..
            try state.output.appendBorrowed("\n")
            ret try strings.concat("%v", contextId)
        ..
        binding := findMatchBinding(state, value.decl)
        if binding != none:
            if binding.isPointer:
                bindingId := try strconv.formatUint(binding.pointerId)
                defer bindingId.free()
                if binding.pointerKind == 1:
                    ret try strings.concat("%v", bindingId)
                ..
                loadedPointerId := try strconv.formatUint(state.nextValue)
                defer loadedPointerId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(loadedPointerId)
                try state.output.appendBorrowed(" = load ptr, ptr %slot")
                try state.output.appendCopy(bindingId)
                try state.output.appendBorrowed("\n")
                ret try strings.concat("%v", loadedPointerId)
            ..
            resultType := try typeName(value.type)
            defer resultType.free()
            bindingId := try strconv.formatUint(binding.pointerId)
            defer bindingId.free()
            loadedId := try strconv.formatUint(state.nextValue)
            defer loadedId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(loadedId)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(resultType)
            try state.output.appendBorrowed(", ptr ")
            if binding.pointerKind == 1:
                try state.output.appendBorrowed("%v")
            else:
                try state.output.appendBorrowed("%slot")
            ..
            try state.output.appendCopy(bindingId)
            try state.output.appendBorrowed("\n")
            ret try strings.concat("%v", loadedId)
        ..
        match value.decl.kind as declarationKind:
        case dclr.DeclKind.Argument:
            argumentType := try typeName(value.type)
            defer argumentType.free()
            loadedId := try strconv.formatUint(state.nextValue)
            defer loadedId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(loadedId)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(argumentType)
            try state.output.appendBorrowed(", ptr %slot")
            try state.output.appendUint(value.decl.id)
            try state.output.appendBorrowed("\n")
            ret try strings.concat("%v", loadedId)
        case dclr.DeclKind.Variable:
            if declarationKind.isConst && declarationKind.initializer != none:
                ret try emitConstantExpression(state.reflection, declarationKind.initializer)
            ..
            if declarationKind.isGlobal || (try isModuleVariable(value.decl)):
                symbol := try symbolName(value.decl)
                defer symbol.free()
                loadedType := try typeName(value.type)
                defer loadedType.free()
                tempId := try strconv.formatUint(state.nextValue)
                defer tempId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(tempId)
                try state.output.appendBorrowed(" = load ")
                try state.output.appendCopy(loadedType)
                try state.output.appendBorrowed(", ptr @")
                try state.output.appendCopy(symbol)
                try state.output.appendBorrowed("\n")
                ret try strings.concat("%v", tempId)
            ..
            localType := try typeName(value.type)
            defer localType.free()
            loadedId := try strconv.formatUint(state.nextValue)
            defer loadedId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(loadedId)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(localType)
            try state.output.appendBorrowed(", ptr %slot")
            try state.output.appendUint(value.decl.id)
            try state.output.appendBorrowed("\n")
            ret try strings.concat("%v", loadedId)
        case dclr.DeclKind.Function:
            symbol := try declarationLinkName(value.decl)
            defer symbol.free()
            ret try strings.concat("@", symbol)
        case dclr.DeclKind.EnumVariant:
            ret try enumVariantValue(state.reflection, value.decl)
        else:
            throw "LLVM value lowering currently supports variables, arguments, and functions"
        ..
    case nt.Expr.EnumVariant:
        if value.decl == none:
            throw "unresolved enum variant reached LLVM lowering"
        ..
        ret try enumVariantValue(state.reflection, value.decl)
    case nt.Expr.InferredStructConstructor:
        if value.decl == none:
            throw "unresolved inferred struct constructor reached LLVM lowering"
        ..
        ret try emitStructConstructor(state, value.type, value.decl, value.args)
    case nt.Expr.MemberAccess:
        memberNode := nt.loadExpressionNode(value.member)
        match addrof memberNode as memberValue:
        case nt.Expr.Named:
            if memberValue.decl == none:
                throw "member expression has no checked declaration in LLVM lowering"
            ..
            match memberValue.decl.kind as declarationKind:
            case dclr.DeclKind.Function:
                symbol := try declarationLinkName(memberValue.decl)
                defer symbol.free()
                ret try strings.concat("@", symbol)
            case dclr.DeclKind.EnumVariant:
                ret try enumVariantValue(state.reflection, memberValue.decl)
            case dclr.DeclKind.Variable:
                if declarationKind.isGlobal || (try isModuleVariable(memberValue.decl)):
                    symbol := try symbolName(memberValue.decl)
                    defer symbol.free()
                    resultType := try typeName(value.type)
                    defer resultType.free()
                    id := try strconv.formatUint(state.nextValue)
                    defer id.free()
                    state.nextValue = state.nextValue + 1
                    try state.output.appendBorrowed("  %v")
                    try state.output.appendCopy(id)
                    try state.output.appendBorrowed(" = load ")
                    try state.output.appendCopy(resultType)
                    try state.output.appendBorrowed(", ptr @")
                    try state.output.appendCopy(symbol)
                    try state.output.appendBorrowed("\n")
                    ret try strings.concat("%v", id)
                ..
            else:
                memberValue = memberValue
            ..
        else:
            throw "member access requires a resolved name"
        ..
        pointer := try emitLValuePointer(state, expression)
        defer pointer.free()
        resultType := try typeName(value.type)
        defer resultType.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = load ")
        try state.output.appendCopy(resultType)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    case nt.Expr.Subscript:
        if value.genericReference:
            ownerNode := nt.loadExpressionNode(value.owner)
            target dclr.Decl* = none
            match addrof ownerNode as ownerValue:
            case nt.Expr.Named:
                target = ownerValue.decl
            else:
                throw "generic function reference must name its target"
            ..
            if target == none:
                throw "generic function reference has no linked target"
            ..
            typeArgs := nt.emptyTypeArray()
            try typeArgs.pushRight(ctx.alloc, try loweredConcreteType(state, value.genericTypeArg))
            specialization := try specializationSymbol(target, typeArgs)
            defer specialization.free()
            ret try strings.concat("@", specialization)
        ..
        pointer := try emitLValuePointer(state, expression)
        defer pointer.free()
        subscriptResultType := try loweredTypeName(state, value.type)
        defer subscriptResultType.free()
        subscriptId := try strconv.formatUint(state.nextValue)
        defer subscriptId.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(subscriptId)
        try state.output.appendBorrowed(" = load ")
        try state.output.appendCopy(subscriptResultType)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", subscriptId)
    case nt.Expr.VarDef:
        if value.decl == none:
            throw "local variable has no linked declaration"
        ..
        localType := try loweredTypeName(state, value.type)
        defer localType.free()
        try state.output.appendBorrowed("  store ")
        try state.output.appendCopy(localType)
        try state.output.appendBorrowed(" zeroinitializer, ptr %slot")
        try state.output.appendUint(value.decl.id)
        try state.output.appendBorrowed("\n")
        ret try strings.copy("")
    case nt.Expr.VarDefAssign:
        if value.decl == none:
            throw "initialized local variable has no linked declaration"
        ..
        assigned := try emitExpr(state, value.assignment)
        defer assigned.free()
        localType := value.type
        if localType == none:
            match value.decl.kind as declarationKind:
            case dclr.DeclKind.Variable:
                localType = declarationKind.type
            else:
                localType = value.decl.declType
            ..
        ..
        if localType == none:
            assignedNode := nt.loadExpressionNode(value.assignment)
            match addrof assignedNode as arrayInitializer:
            case nt.Expr.Array:
                localType = try storeLoweredType(nt.Type.Slice(ofType=arrayInitializer.type))
                value.type = localType
                value.decl.declType = localType
                match value.decl.kind as declarationKind:
                case dclr.DeclKind.Variable:
                    declarationKind.type = localType
                else:
                    value.decl = value.decl
                ..
            else:
                localType = none
            ..
        ..
        if localType != none:
            assignedType := try expressionType(value.assignment)
            if try isThrowingVoidType(assignedType):
                aggregateType := try typeName(assignedType)
                defer aggregateType.free()
                errorId := try strconv.formatUint(state.nextValue)
                defer errorId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(errorId)
                try state.output.appendBorrowed(" = extractvalue ")
                try state.output.appendCopy(aggregateType)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(assigned)
                try state.output.appendBorrowed(", 0\n")
                assigned.free()
                assigned = try strings.concat("%v", errorId)
                assignedType = localType
            ..
            converted := try coerceIntegerValue(state, assigned, assignedType, localType)
            assigned.free()
            assigned = move converted
        ..
        resultType str
        if localType == none:
            assignedNode := nt.loadExpressionNode(value.assignment)
            match addrof assignedNode as initializer:
            case nt.Expr.Array:
                resultType = try strings.copy("%type.slice")
            else:
                throw "initialized local has no checked storage type"
            ..
        else:
            resultType = try loweredTypeName(state, localType)
        ..
        defer resultType.free()
        id := try strconv.formatUint(value.decl.id)
        defer id.free()
        try state.output.appendBorrowed("  store ")
        try state.output.appendCopy(resultType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(assigned)
        try state.output.appendBorrowed(", ptr %slot")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed("\n")
        if hasAutomaticDestructor(localType):
            try state.output.appendBorrowed("  store i1 true, ptr %destructor.live")
            try state.output.appendCopy(id)
            try state.output.appendBorrowed("\n")
        ..
        ret try strings.copy("")
    case nt.Expr.VarDefAssignDestructure:
        if value.valueDecl == none || value.errorDecl == none:
            throw "throwing-call destructure has unresolved local declarations"
        ..
        callType := try expressionType(value.call)
        if not isThrowingType(callType):
            throw "throwing-call destructure does not contain a throwing result"
        ..
        innerType := try throwingValueType(callType)
        loweredInnerType := try typeName(innerType)
        defer loweredInnerType.free()
        errorSlot := try strconv.formatUint(value.errorDecl.id)
        defer errorSlot.free()
        valueSlot := try strconv.formatUint(value.valueDecl.id)
        defer valueSlot.free()
        loweredErrorType := try typeName(value.errorDecl.declType)
        defer loweredErrorType.free()
        errorValueId := try strconv.formatUint(state.nextValue)
        defer errorValueId.free()
        state.nextValue = state.nextValue + 1
        errorCodeId := try strconv.formatUint(state.nextValue)
        defer errorCodeId.free()
        state.nextValue = state.nextValue + 1
        failedId := try strconv.formatUint(state.nextValue)
        defer failedId.free()
        state.nextValue = state.nextValue + 1
        payloadId := try strconv.formatUint(state.nextValue)
        defer payloadId.free()
        state.nextValue = state.nextValue + 1
        blockId := try strconv.formatUint(state.nextBlock)
        defer blockId.free()
        state.nextBlock = state.nextBlock + 1
        failedLabel := try strings.concat("destructure_failed_", blockId)
        defer failedLabel.free()
        successLabel := try strings.concat("destructure_success_", blockId)
        defer successLabel.free()
        endLabel := try strings.concat("destructure_end_", blockId)
        defer endLabel.free()
        throwingTypeName := try typeName(callType)
        defer throwingTypeName.free()
        try state.output.appendBorrowed("  store ")
        try state.output.appendCopy(loweredInnerType)
        try state.output.appendBorrowed(" zeroinitializer, ptr %slot")
        try state.output.appendCopy(valueSlot)
        try state.output.appendBorrowed("\n  store ")
        try state.output.appendCopy(loweredErrorType)
        try state.output.appendBorrowed(" zeroinitializer, ptr %slot")
        try state.output.appendCopy(errorSlot)
        try state.output.appendBorrowed("\n")
        aggregate := try emitDestructureCall(state, value.call, errorSlot, endLabel)
        defer aggregate.free()

        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(errorValueId)
        try state.output.appendBorrowed(" = extractvalue ")
        try state.output.appendCopy(throwingTypeName)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(aggregate)
        try state.output.appendBorrowed(", 0\n  %v")
        try state.output.appendCopy(errorCodeId)
        try state.output.appendBorrowed(" = extractvalue %type.error %v")
        try state.output.appendCopy(errorValueId)
        try state.output.appendBorrowed(", 1\n  %v")
        try state.output.appendCopy(failedId)
        try state.output.appendBorrowed(" = icmp ne i32 %v")
        try state.output.appendCopy(errorCodeId)
        try state.output.appendBorrowed(", 0\n  br i1 %v")
        try state.output.appendCopy(failedId)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(failedLabel)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(successLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(successLabel)
        try state.output.appendBorrowed(":\n  %v")
        try state.output.appendCopy(payloadId)
        try state.output.appendBorrowed(" = extractvalue ")
        try state.output.appendCopy(throwingTypeName)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(aggregate)
        try state.output.appendBorrowed(", 1\n  store ")
        try state.output.appendCopy(loweredInnerType)
        try state.output.appendBorrowed(" %v")
        try state.output.appendCopy(payloadId)
        try state.output.appendBorrowed(", ptr %slot")
        try state.output.appendCopy(valueSlot)
        if hasAutomaticDestructor(innerType):
            try state.output.appendBorrowed("\n  store i1 true, ptr %destructor.live")
            try state.output.appendCopy(valueSlot)
        ..
        try state.output.appendBorrowed("\n  br label %")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(failedLabel)
        try state.output.appendBorrowed(":\n  store ")
        try state.output.appendCopy(loweredErrorType)
        try state.output.appendBorrowed(" %v")
        try state.output.appendCopy(errorValueId)
        try state.output.appendBorrowed(", ptr %slot")
        try state.output.appendCopy(errorSlot)
        try state.output.appendBorrowed("\n  br label %")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, endLabel)
        ret try strings.copy("")
    case nt.Expr.Assign:
        assigned := try emitExpr(state, value.expr)
        defer assigned.free()
        targetType := try expressionType(value.assignee)
        sourceType := try expressionType(value.expr)
        assignedValue := try coerceIntegerValue(state, assigned, sourceType, targetType)
        defer assignedValue.free()
        resultType := try typeName(targetType)
        defer resultType.free()
        pointer := try emitLValuePointer(state, value.assignee)
        defer pointer.free()
        assigneeNode := nt.loadExpressionNode(value.assignee)
        match addrof assigneeNode as assignee:
        case nt.Expr.Named:
            if assignee.decl != none && hasAutomaticDestructor(declarationValueType(assignee.decl)):
                try emitAutomaticDestructor(state, assignee.decl)
            ..
        case nt.Expr.MemberAccess:
            if nt.hasBoxedPrototypeField(targetType, 0):
                try emitDestructorAt(state, targetType, pointer)
            ..
        else:
            assigneeNode = assigneeNode
        ..
        try state.output.appendBorrowed("  store ")
        try state.output.appendCopy(resultType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(assignedValue)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed("\n")
        match addrof assigneeNode as initialized:
        case nt.Expr.Named:
            if initialized.decl != none && hasAutomaticDestructor(declarationValueType(initialized.decl)):
                try state.output.appendBorrowed("  store i1 true, ptr %destructor.live")
                try state.output.appendUint(initialized.decl.id)
                try state.output.appendBorrowed("\n")
            ..
        else:
            assigneeNode = assigneeNode
        ..
        # Keep the deferred local alive through emission and return an
        # independent owned string. Moving assignedValue here would still run
        # its deferred free when this scope exits.
        ret try strings.copy(assignedValue)
    case nt.Expr.DirectCall:
        if value.decl != none && value.decl.defaultDestructor && value.args.count() > 0:
            try invalidateAutomaticDestructionForCall(state, value.decl, try value.args.get(0))
        ..
        ret try emitResolvedCall(state, value.sourcePos, value.callKind, value.decl, none, value.type, value.args, value.typeArgs)
    case nt.Expr.TemplatedDirectCall:
        if value.decl != none && value.decl.defaultDestructor && value.args.count() > 0:
            try invalidateAutomaticDestructionForCall(state, value.decl, try value.args.get(0))
        ..
        ret try emitResolvedCall(state, value.sourcePos, value.callKind, value.decl, none, value.type, value.args, value.typeArgs)
    case nt.Expr.IndirectCall:
        try invalidateAutomaticDestructionForCall(state, value.target, value.owner)
        ret try emitResolvedCall(state, value.sourcePos, value.callKind, value.target, value.owner, value.type, value.args, value.typeArgs)
    case nt.Expr.TemplatedIndirectCall:
        try invalidateAutomaticDestructionForCall(state, value.target, value.owner)
        ret try emitResolvedCall(state, value.sourcePos, value.callKind, value.target, value.owner, value.type, value.args, value.typeArgs)
    case nt.Expr.GenericApply:
        ownerNode := nt.loadExpressionNode(value.owner)
        match addrof ownerNode as ownerValue:
        case nt.Expr.Named:
            if ownerValue.decl == none:
                throw "generic application has no linked declaration"
            ..
            specialization := try loweredSpecializationSymbol(state, ownerValue.decl, value.typeArgs)
            defer specialization.free()
            ret try strings.concat("@", specialization)
        else:
            throw "unsupported generic function value"
        ..
    case nt.Expr.NumberCast:
        operand := try emitExpr(state, value.operand)
        if value.operation == nt.NumberCastOperation.IDENTITY:
            ret move operand
        ..
        defer operand.free()
        source := try loweredTypeName(state, value.sourceType)
        defer source.free()
        target := try loweredTypeName(state, value.type)
        defer target.free()
        ret try emitConversion(state, try nt.numberCastOpcode(value.operation), source, operand, target)
    case nt.Expr.InlineLLVM:
        ret try emitInlineLLVM(state, value.operation, value.type, value.args)
    case nt.Expr.Embed:
        content := try fs.readFile(value.path)
        defer content.free()
        arrayLength := try strconv.formatUint(content.countBytes() + 1)
        defer arrayLength.free()
        byteCount := content.countBytes()
        storageId := try strconv.formatUint(state.nextValue)
        defer storageId.free()
        state.nextValue = state.nextValue + 1
        pointerId := try strconv.formatUint(state.nextValue)
        defer pointerId.free()
        state.nextValue = state.nextValue + 1
        firstId := try strconv.formatUint(state.nextValue)
        defer firstId.free()
        state.nextValue = state.nextValue + 1
        secondId := try strconv.formatUint(state.nextValue)
        defer secondId.free()
        state.nextValue = state.nextValue + 1
        namespace := try strconv.formatUint(state.traceNamespaceHash)
        defer namespace.free()
        embedPrefix := try strings.concat(".magma.embed.", namespace)
        defer embedPrefix.free()
        embedSuffix := try strings.concat(".", storageId)
        defer embedSuffix.free()
        embedName := try strings.concat(embedPrefix, embedSuffix)
        defer embedName.free()
        try state.traceGlobals.appendBorrowed("@")
        try state.traceGlobals.appendCopy(embedName)
        try state.traceGlobals.appendBorrowed(" = private unnamed_addr constant [")
        try state.traceGlobals.appendCopy(arrayLength)
        try state.traceGlobals.appendBorrowed(" x i8] c\"")
        try appendLLVMBytes(state.traceGlobals, content)
        try state.traceGlobals.appendBorrowed("\\00\", align 1\n")
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(pointerId)
        try state.output.appendBorrowed(" = getelementptr inbounds [")
        try state.output.appendCopy(arrayLength)
        try state.output.appendBorrowed(" x i8], ptr @")
        try state.output.appendCopy(embedName)
        try state.output.appendBorrowed(", i64 0, i64 0\n  %v")
        try state.output.appendCopy(firstId)
        try state.output.appendBorrowed(" = insertvalue %type.str zeroinitializer, ptr %v")
        try state.output.appendCopy(pointerId)
        try state.output.appendBorrowed(", 0\n  %v")
        try state.output.appendCopy(secondId)
        try state.output.appendBorrowed(" = insertvalue %type.str %v")
        try state.output.appendCopy(firstId)
        try state.output.appendBorrowed(", i64 ")
        try state.output.appendUint(byteCount)
        try state.output.appendBorrowed(", 1\n")
        ret try strings.concat("%v", secondId)
    case nt.Expr.TypeInfo:
        concrete := try loweredConcreteType(state, value.operand)
        ret try emitTypeInfo(state.reflection, concrete)
    case nt.Expr.Sizeof:
        lowered := try loweredTypeName(state, value.operand)
        defer lowered.free()
        prefix := try strings.concat("ptrtoint (ptr getelementptr (", lowered)
        defer prefix.free()
        middle := try strings.concat(prefix, ", ptr null, i64 1) to i64)")
        ret move middle
    case nt.Expr.Move:
        operandType := try expressionType(value.operand)
        operand := nt.loadExpressionNode(value.operand)
        match addrof operand as place:
        case nt.Expr.MemberAccess:
            if nt.hasBoxedPrototypeField(operandType, 0):
                address := try emitLValuePointer(state, value.operand)
                defer address.free()
                typeText := try loweredTypeName(state, operandType)
                defer typeText.free()
                id := try strconv.formatUint(state.nextValue)
                defer id.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(id)
                try state.output.appendBorrowed(" = load ")
                try state.output.appendCopy(typeText)
                try state.output.appendBorrowed(", ptr ")
                try state.output.appendCopy(address)
                try state.output.appendBorrowed("\n  store ")
                try state.output.appendCopy(typeText)
                try state.output.appendBorrowed(" zeroinitializer, ptr ")
                try state.output.appendCopy(address)
                try state.output.appendBorrowed("\n")
                ret try strings.concat("%v", id)
            ..
        else:
        ..
        moved := try emitExpr(state, value.operand)
        onerror moved.free()
        try invalidateAutomaticDestruction(state, value.operand)
        ret move moved
    case nt.Expr.Try:
        lowered := try emitExplicitTry(state, value.call, "")
        ret move lowered
    case nt.Expr.Binary:
        ret try emitBinary(state, value.type, value.op, value.left, value.right, value.protoEquality, value.stringEquality, value.floatingPoint, value.unsignedOperation)
    case nt.Expr.Unary:
        if value.op == tokens.KwType.AMPERSAND || value.op == tokens.KwType.ADDROF:
            ret try emitLValuePointer(state, value.operand)
        elif value.op == tokens.KwType.ASTERIX:
            pointer := try emitExpr(state, value.operand)
            defer pointer.free()
            resultType := try typeName(value.type)
            defer resultType.free()
            id := try strconv.formatUint(state.nextValue)
            defer id.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(id)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(resultType)
            try state.output.appendBorrowed(", ptr ")
            try state.output.appendCopy(pointer)
            try state.output.appendBorrowed("\n")
            ret try strings.concat("%v", id)
        elif value.op == tokens.KwType.MINUS || value.op == tokens.KwType.NOT || value.op == tokens.KwType.TILDE:
            operand := try emitExpr(state, value.operand)
            defer operand.free()
            resultType := try typeName(value.type)
            defer resultType.free()
            id := try strconv.formatUint(state.nextValue)
            defer id.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(id)
            if value.op == tokens.KwType.MINUS:
                if value.floatingPoint:
                    try state.output.appendBorrowed(" = fneg ")
                    try state.output.appendCopy(resultType)
                    try state.output.appendBorrowed(" ")
                    try state.output.appendCopy(operand)
                else:
                    try state.output.appendBorrowed(" = sub ")
                    try state.output.appendCopy(resultType)
                    try state.output.appendBorrowed(" 0, ")
                    try state.output.appendCopy(operand)
                ..
            elif value.op == tokens.KwType.NOT:
                try state.output.appendBorrowed(" = xor i1 ")
                try state.output.appendCopy(operand)
                try state.output.appendBorrowed(", 1")
            else:
                try state.output.appendBorrowed(" = xor ")
                try state.output.appendCopy(resultType)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(operand)
                try state.output.appendBorrowed(", -1")
            ..
            try state.output.appendBorrowed("\n")
            prefix := try strings.concat("%v", id)
            ret move prefix
        ..
        throw "unsupported unary expression in LLVM lowering"
    else:
        throw "unsupported expression in LLVM lowering"
    ..
..

inlineOperand(state LoweringState*, args nt.NodeArray[nt.Expr*], index u64) !$str:
    if index >= args.count():
        throw "inline LLVM operation has too few operands"
    ..
    operand := try args.get(index)
    operandType := try expressionType(operand)
    match operandType as unresolved:
    case nt.Type.IntAny:
        throw "an inline LLVM runtime operand needs an explicit numeric type"
    case nt.Type.FloatAny:
        throw "an inline LLVM runtime operand needs an explicit numeric type"
    else:
        ret try emitExpr(state, operand)
    ..
..

inlineOperandType(args nt.NodeArray[nt.Expr*], index u64) !$str:
    if index >= args.count():
        throw "inline LLVM operation has too few operands"
    ..
    operand := try args.get(index)
    operandType := try expressionType(operand)
    match operandType as unresolved:
    case nt.Type.IntAny:
        throw "an inline LLVM runtime operand needs an explicit numeric type"
    case nt.Type.FloatAny:
        throw "an inline LLVM runtime operand needs an explicit numeric type"
    else:
        ret try typeName(operandType)
    ..
..

inlineStringArgument(args nt.NodeArray[nt.Expr*], index u64) !$str:
    if index >= args.count():
        throw "inline LLVM operation has too few operands"
    ..
    operand := nt.loadExpressionNode(try args.get(index))
    match addrof operand as value:
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.String:
            ret try strings.copy(literal.value)
        case nt.Literal.Number:
            ret try strings.copy(literal.value)
        case nt.Literal.HexNumber:
            ret try strings.copy(literal.value)
        else:
            throw "inline LLVM token operand must be a string or number literal"
        ..
    else:
        throw "inline LLVM token operand must be a compile-time literal"
    ..
..

emitInlineLLVM(state LoweringState*, operation str, resultType nt.Type*, args nt.NodeArray[nt.Expr*]) !$str:
    result := try typeName(resultType)
    defer result.free()
    if strings.compare(operation, "offset"):
        if args.count() != 2:
            throw "@llvm offset expects a pointer and byte offset"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        offset := try inlineOperand(state, args, 1)
        defer offset.free()
        offsetType := try inlineOperandType(args, 1)
        defer offsetType.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = getelementptr i8, ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(offsetType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(offset)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    elif strings.compare(operation, "ptrtoint") || strings.compare(operation, "inttoptr") || strings.compare(operation, "sext") || strings.compare(operation, "zext") || strings.compare(operation, "trunc") || strings.compare(operation, "bitcast") || strings.compare(operation, "sitofp") || strings.compare(operation, "uitofp") || strings.compare(operation, "fptosi") || strings.compare(operation, "fptoui") || strings.compare(operation, "reinterpret"):
        if args.count() != 1:
            throw "inline LLVM cast operation expects one operand"
        ..
        source := try inlineOperand(state, args, 0)
        defer source.free()
        sourceType := try inlineOperandType(args, 0)
        defer sourceType.free()
        if strings.compare(operation, "reinterpret") && strings.compare(sourceType, result):
            ret try strings.copy(source)
        ..
        opcode := operation
        if strings.compare(operation, "reinterpret"):
            if strings.compare(sourceType, "ptr"):
                opcode = "ptrtoint"
            elif strings.compare(result, "ptr"):
                opcode = "inttoptr"
            else:
                opcode = "bitcast"
            ..
        ..
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = ")
        try state.output.appendCopy(opcode)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(sourceType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(source)
        try state.output.appendBorrowed(" to ")
        try state.output.appendCopy(result)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    elif strings.compare(operation, "load_volatile"):
        if args.count() != 2:
            throw "@llvm load_volatile expects pointer and alignment"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        alignment := try inlineStringArgument(args, 1)
        defer alignment.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = load volatile ")
        try state.output.appendCopy(result)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", align ")
        try state.output.appendCopy(alignment)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    elif strings.compare(operation, "store_volatile"):
        if args.count() != 3:
            throw "@llvm store_volatile expects pointer, value, and alignment"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        value := try inlineOperand(state, args, 1)
        defer value.free()
        alignment := try inlineStringArgument(args, 2)
        defer alignment.free()
        valueType := try inlineOperandType(args, 1)
        defer valueType.free()
        try state.output.appendBorrowed("  store volatile ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(value)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", align ")
        try state.output.appendCopy(alignment)
        try state.output.appendBorrowed("\n")
        ret try strings.copy("")
    elif strings.compare(operation, "atomic_load"):
        if args.count() != 3:
            throw "@llvm atomic_load expects pointer, ordering, and alignment"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        ordering := try inlineStringArgument(args, 1)
        defer ordering.free()
        alignment := try inlineStringArgument(args, 2)
        defer alignment.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = load atomic ")
        try state.output.appendCopy(result)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(ordering)
        try state.output.appendBorrowed(", align ")
        try state.output.appendCopy(alignment)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    elif strings.compare(operation, "atomic_store"):
        if args.count() != 4:
            throw "@llvm atomic_store expects pointer, value, ordering, and alignment"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        value := try inlineOperand(state, args, 1)
        defer value.free()
        valueType := try inlineOperandType(args, 1)
        defer valueType.free()
        ordering := try inlineStringArgument(args, 2)
        defer ordering.free()
        alignment := try inlineStringArgument(args, 3)
        defer alignment.free()
        try state.output.appendBorrowed("  store atomic ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(value)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(ordering)
        try state.output.appendBorrowed(", align ")
        try state.output.appendCopy(alignment)
        try state.output.appendBorrowed("\n")
        ret try strings.copy("")
    elif strings.compare(operation, "atomic_rmw"):
        if args.count() != 5:
            throw "@llvm atomic_rmw expects pointer, value, operation, ordering, and alignment"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        value := try inlineOperand(state, args, 1)
        defer value.free()
        valueType := try inlineOperandType(args, 1)
        defer valueType.free()
        atomicOperation := try inlineStringArgument(args, 2)
        defer atomicOperation.free()
        ordering := try inlineStringArgument(args, 3)
        defer ordering.free()
        alignment := try inlineStringArgument(args, 4)
        defer alignment.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = atomicrmw ")
        try state.output.appendCopy(atomicOperation)
        try state.output.appendBorrowed(" ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(value)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(ordering)
        try state.output.appendBorrowed(", align ")
        try state.output.appendCopy(alignment)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    elif strings.compare(operation, "cmpxchg_old"):
        if args.count() != 6:
            throw "@llvm cmpxchg_old expects pointer, expected, desired, success order, failure order, and alignment"
        ..
        pointer := try inlineOperand(state, args, 0)
        defer pointer.free()
        expected := try inlineOperand(state, args, 1)
        defer expected.free()
        desired := try inlineOperand(state, args, 2)
        defer desired.free()
        valueType := try inlineOperandType(args, 1)
        defer valueType.free()
        successOrdering := try inlineStringArgument(args, 3)
        defer successOrdering.free()
        failureOrdering := try inlineStringArgument(args, 4)
        defer failureOrdering.free()
        alignment := try inlineStringArgument(args, 5)
        defer alignment.free()
        pairId := try strconv.formatUint(state.nextValue)
        defer pairId.free()
        state.nextValue = state.nextValue + 1
        oldId := try strconv.formatUint(state.nextValue)
        defer oldId.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(pairId)
        try state.output.appendBorrowed(" = cmpxchg ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(expected)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(desired)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(successOrdering)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(failureOrdering)
        try state.output.appendBorrowed(", align ")
        try state.output.appendCopy(alignment)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendCopy(oldId)
        try state.output.appendBorrowed(" = extractvalue { ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(", i1 } %v")
        try state.output.appendCopy(pairId)
        try state.output.appendBorrowed(", 0\n")
        ret try strings.concat("%v", oldId)
    elif strings.compare(operation, "asm_sideeffect") || strings.compare(operation, "sideeffect"):
        if strings.compare(operation, "asm_sideeffect"):
            if args.count() != 1:
                throw "@llvm asm_sideeffect expects one assembly string"
            ..
            assembly := try inlineStringArgument(args, 0)
            defer assembly.free()
            try state.output.appendBorrowed("  call void asm sideeffect \"")
            try state.output.appendCopy(assembly)
            try state.output.appendBorrowed("\", \"~{memory}\"()\n")
        else:
            if args.count() != 0:
                throw "@llvm sideeffect expects no operands"
            ..
            try state.output.appendBorrowed("  call void asm sideeffect \"\", \"~{memory}\"()\n")
        ..
        ret try strings.copy("")
    elif strings.compare(operation, "expect"):
        if args.count() != 2:
            throw "@llvm expect expects a value and expected value"
        ..
        ret try inlineOperand(state, args, 0)
    elif strings.compare(operation, "fence"):
        if args.count() != 1:
            throw "@llvm fence expects one ordering"
        ..
        ordering := try inlineStringArgument(args, 0)
        defer ordering.free()
        try state.output.appendBorrowed("  fence ")
        try state.output.appendCopy(ordering)
        try state.output.appendBorrowed("\n")
        ret try strings.copy("")
    elif strings.compare(operation, "assume"):
        if args.count() != 1:
            throw "@llvm assume expects one condition"
        ..
        condition := try inlineOperand(state, args, 0)
        defer condition.free()
        try state.output.appendBorrowed("  call void @llvm.assume(i1 ")
        try state.output.appendCopy(condition)
        try state.output.appendBorrowed(")\n")
        ret try strings.copy("")
    elif strings.compare(operation, "trap"):
        if args.count() != 0:
            throw "@llvm trap expects no operands"
        ..
        try state.output.appendBorrowed("  call void @llvm.trap()\n")
        ret try strings.copy("")
    elif strings.compare(operation, "bswap") || strings.compare(operation, "bitreverse") || strings.compare(operation, "ctpop") || strings.compare(operation, "ctlz") || strings.compare(operation, "cttz"):
        expectedCount u64 = 1
        if args.count() != expectedCount:
            throw "LLVM bit intrinsic received an invalid operand count"
        ..
        operand := try inlineOperand(state, args, 0)
        defer operand.free()
        operandType := try inlineOperandType(args, 0)
        defer operandType.free()
        intrinsicName := try strings.concat("@llvm.", operation)
        defer intrinsicName.free()
        intrinsicType := try strings.concat(intrinsicName, ".")
        defer intrinsicType.free()
        typedName := try strings.concat(intrinsicType, result)
        defer typedName.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = call ")
        try state.output.appendCopy(result)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(typedName)
        try state.output.appendBorrowed("(")
        try state.output.appendCopy(operandType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(operand)
        if strings.compare(operation, "ctlz") || strings.compare(operation, "cttz"):
            # false requests the defined result for a zero input: the full width.
            try state.output.appendBorrowed(", i1 false")
        ..
        try state.output.appendBorrowed(")\n")
        ret try strings.concat("%v", id)
    else:
        throw "unsupported inline LLVM operation"
    ..
..

structDeclaration(type nt.Type*) !dclr.Decl*:
    if type == none:
        throw "member access owner has no checked type"
    ..
    match type as value:
    case nt.Type.Owned:
        ret try structDeclaration(value.ofType)
    case nt.Type.Pointer:
        ret try structDeclaration(value.toType)
    case nt.Type.Templated:
        ret try structDeclaration(value.owner)
    case nt.Type.Named:
        if value.decl == none:
            throw "unresolved named type in LLVM field access"
        ..
        match value.decl.kind as declarationKind:
        case dclr.DeclKind.Struct:
            ret value.decl
        case dclr.DeclKind.Proto:
            ret value.decl
        case dclr.DeclKind.Union:
            ret value.decl
        case dclr.DeclKind.UnionVariant:
            ret value.decl
        case dclr.DeclKind.Alias:
            ret try structDeclaration(declarationKind.target)
        else:
            throw "member access owner is not a structure"
        ..
    else:
        throw "member access owner is not a structure"
    ..
..

templatedMemberOwner(type nt.Type*, depth u64) !nt.Type*:
    if type == none || depth > 64:
        ret none
    ..
    match type as value:
    case nt.Type.Owned:
        ret try templatedMemberOwner(value.ofType, depth + 1)
    case nt.Type.Pointer:
        ret try templatedMemberOwner(value.toType, depth + 1)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as kind:
            case dclr.DeclKind.Alias:
                ret try templatedMemberOwner(kind.target, depth + 1)
            else:
                ret none
            ..
        ..
        ret none
    case nt.Type.Templated:
        ret type
    else:
        ret none
    ..
..

alignOffset(value u64, alignment u64) u64:
    if alignment <= 1:
        ret value
    ..
    remainder := value % alignment
    if remainder == 0:
        ret value
    ..
    ret value + alignment - remainder
..

fieldPlacement(offset u64, layout TypeLayout) u64:
    ret alignOffset(offset, layout.alignment)
..

layoutFields(fields dclr.DeclArray, depth u64) !TypeLayout:
    offset u64 = 0
    maximumAlignment u64 = 1
    for i := 0 to fields.count():
        field := try fields.get(i)
        match field.kind as kind:
        case dclr.DeclKind.Field:
            fieldLayout := try layoutOfType(kind.type, depth + 1)
            if fieldLayout.alignment > maximumAlignment:
                maximumAlignment = fieldLayout.alignment
            ..
            offset = fieldPlacement(offset, fieldLayout)
            offset = offset + fieldLayout.size
        else:
            throw "non-field declaration in aggregate layout"
        ..
    ..
    ret TypeLayout(size=alignOffset(offset, maximumAlignment), alignment=maximumAlignment)
..

specializedStructHeader(type nt.Type*) !nt.Header*:
    match type as concreteType:
    case nt.Type.Templated:
        templateDecl := try structDeclaration(concreteType.owner)
        key := try structSpecializationKey(templateDecl, concreteType.args)
        defer key.free()
        specialization := try findStructSpecialization(templateDecl, key)
        if specialization != none && specialization.concreteHeader != none:
            ret specialization.concreteHeader
        ..
        throw "checked generic structure specialization is missing"
    else:
        throw "type is not a specialized structure"
    ..
..

layoutSpecializedHeader(header nt.Header*, depth u64) !TypeLayout:
    offset u64 = 0
    maximumAlignment u64 = 1
    for i := 0 to header.fields.count():
        expression := nt.loadExpressionNode(try header.fields.get(i))
        match addrof expression as field:
        case nt.Expr.VarDef:
            fieldLayout := try layoutOfType(field.type, depth + 1)
            if fieldLayout.alignment > maximumAlignment:
                maximumAlignment = fieldLayout.alignment
            ..
            offset = fieldPlacement(offset, fieldLayout)
            offset = offset + fieldLayout.size
        else:
            throw "specialized structure contains a non-field"
        ..
    ..
    ret TypeLayout(size=alignOffset(offset, maximumAlignment), alignment=maximumAlignment)
..

unionPayloadLayout(declaration dclr.Decl*, depth u64) !TypeLayout:
    match declaration.kind as unionKind:
    case dclr.DeclKind.Union:
        payloadSize u64 = 0
        payloadAlignment u64 = 1
        for i := 0 to unionKind.variants.count():
            variant := try unionKind.variants.get(i)
            match variant.kind as variantKind:
            case dclr.DeclKind.UnionVariant:
                variantLayout := try layoutFields(variantKind.fields, depth + 1)
                if variantLayout.size > payloadSize:
                    payloadSize = variantLayout.size
                ..
                if variantLayout.alignment > payloadAlignment:
                    payloadAlignment = variantLayout.alignment
                ..
            else:
                throw "union contains a non-variant declaration"
            ..
        ..
        ret TypeLayout(size=payloadSize, alignment=payloadAlignment)
    else:
        throw "aggregate is not a union"
    ..
..

unionVariantInfo(variantDecl dclr.Decl*) !UnionVariantInfo:
    if variantDecl == none || variantDecl.unionOwner == none:
        throw "union variant has no checked owner declaration"
    ..
    ret UnionVariantInfo(unionDecl=variantDecl.unionOwner, tag=variantDecl.unionTag)
..

cachedAggregateLayout(declaration dclr.Decl*) !TypeLayout:
    gl.lockAggregateLayouts.lock()
    defer gl.lockAggregateLayouts.unlock()
    for i := 0 to gl.aggregateLayouts.count():
        entry := try gl.aggregateLayouts.get(i)
        if sameDeclarationIdentity(entry.declaration, declaration):
            ret TypeLayout(size=entry.size, alignment=entry.alignment)
        ..
    ..
    ret TypeLayout(size=0, alignment=0)
..

cacheAggregateLayout(declaration dclr.Decl*, layout TypeLayout) !void:
    gl.lockAggregateLayouts.lock()
    defer gl.lockAggregateLayouts.unlock()
    for i := 0 to gl.aggregateLayouts.count():
        entry := try gl.aggregateLayouts.get(i)
        if sameDeclarationIdentity(entry.declaration, declaration):
            ret
        ..
    ..
    try gl.aggregateLayouts.pushRight(gl.AggregateLayout(declaration=declaration, size=layout.size, alignment=layout.alignment))
..

layoutOfType(type nt.Type*, depth u64) !TypeLayout:
    if type == none || depth > 64:
        throw "unsupported or excessively nested type layout"
    ..
    match type as value:
    case nt.Type.Pointer:
        ret try pointerTypeLayout()
    case nt.Type.Function:
        ret try pointerTypeLayout()
    case nt.Type.Slice:
        ret TypeLayout(size=16, alignment=8)
    case nt.Type.Owned:
        ret try layoutOfType(value.ofType, depth + 1)
    case nt.Type.Throwing:
        inner := try layoutOfType(value.ofType, depth + 1)
        alignment u64 = 8
        if inner.alignment > alignment:
            alignment = inner.alignment
        ..
        offset := alignOffset(16, inner.alignment) + inner.size
        ret TypeLayout(size=alignOffset(offset, alignment), alignment=alignment)
    case nt.Type.CompilerKnown:
        throw "unresolved compiler-known type reached LLVM layout"
    case nt.Type.IntAny:
        throw unresolvedNumericLoweringError()
    case nt.Type.FloatAny:
        throw unresolvedNumericLoweringError()
    case nt.Type.Named:
        if value.decl == none:
            simpleType := try typeName(type)
            defer simpleType.free()
            if strings.compare(simpleType, "ptr"):
                ret try pointerTypeLayout()
            elif strings.compare(simpleType, "i1") || strings.compare(simpleType, "i8"):
                ret TypeLayout(size=1, alignment=1)
            elif strings.compare(simpleType, "i16") || strings.compare(simpleType, "half"):
                ret TypeLayout(size=2, alignment=2)
            elif strings.compare(simpleType, "i32") || strings.compare(simpleType, "float"):
                ret TypeLayout(size=4, alignment=4)
            elif strings.compare(simpleType, "i64") || strings.compare(simpleType, "double"):
                ret TypeLayout(size=8, alignment=8)
            elif strings.compare(simpleType, "i128") || strings.compare(simpleType, "fp128"):
                ret TypeLayout(size=16, alignment=16)
            elif strings.compare(simpleType, "%type.str"):
                ret TypeLayout(size=32, alignment=8)
            elif strings.compare(simpleType, "%type.error"):
                ret TypeLayout(size=16, alignment=8)
            elif strings.compare(simpleType, "%type.slice"):
                ret TypeLayout(size=16, alignment=8)
            ..
            throw "unsupported unresolved named type layout"
        ..
        match value.decl.kind as declarationKind:
        case dclr.DeclKind.Alias:
            ret try layoutOfType(declarationKind.target, depth + 1)
        case dclr.DeclKind.Enum:
            ret try layoutOfType(declarationKind.backing, depth + 1)
        case dclr.DeclKind.Struct:
            cached := try cachedAggregateLayout(value.decl)
            if cached.alignment != 0:
                ret cached
            ..
            layout := try layoutFields(declarationKind.fields, depth + 1)
            try cacheAggregateLayout(value.decl, layout)
            ret layout
        case dclr.DeclKind.UnionVariant:
            cached := try cachedAggregateLayout(value.decl)
            if cached.alignment != 0:
                ret cached
            ..
            layout := try layoutFields(declarationKind.fields, depth + 1)
            try cacheAggregateLayout(value.decl, layout)
            ret layout
        case dclr.DeclKind.Proto:
            pointer := try pointerTypeLayout()
            ret TypeLayout(size=pointer.size * 2, alignment=pointer.alignment)
        case dclr.DeclKind.Union:
            cached := try cachedAggregateLayout(value.decl)
            if cached.alignment != 0:
                ret cached
            ..
            payload := try unionPayloadLayout(value.decl, depth + 1)
            alignment u64 = payload.alignment
            if alignment < 4:
                alignment = 4
            ..
            offset := alignOffset(4, payload.alignment) + payload.size
            layout := TypeLayout(size=alignOffset(offset, alignment), alignment=alignment)
            try cacheAggregateLayout(value.decl, layout)
            ret layout
        else:
            throw "declaration has no aggregate value layout"
        ..
    case nt.Type.Templated:
        header := try specializedStructHeader(type)
        ret try layoutSpecializedHeader(header, depth + 1)
    else:
        throw "unsupported type in aggregate layout"
    ..
..

pointerTypeLayout() !TypeLayout:
    pointerRepresentation := known.resolve("c.pointer")
    if strings.compare(pointerRepresentation, "u32"):
        ret TypeLayout(size=4, alignment=4)
    ..
    if strings.compare(pointerRepresentation, "u64"):
        ret TypeLayout(size=8, alignment=8)
    ..
    throw "compiler-known pointer type has an unsupported representation"
..

alignmentType(alignment u64) str:
    if alignment >= 16: ret "i128" ..
    if alignment >= 8: ret "i64" ..
    if alignment >= 4: ret "i32" ..
    if alignment >= 2: ret "i16" ..
    ret "i8"
..

emitUnionLayout(out builder.Builder*, declaration dclr.Decl*) !void:
    payload := try unionPayloadLayout(declaration, 0)
    alignment := alignmentType(payload.alignment)
    try out.appendBorrowed("%")
    try out.appendOwned(try typeIdentity(declaration))
    try out.appendBorrowed(" = type { i32, [0 x ")
    try out.appendCopy(alignment)
    try out.appendBorrowed("], [")
    try out.appendUint(payload.size)
    try out.appendBorrowed(" x i8] }\n")
..

fieldIndex(ownerType nt.Type*, field dclr.Decl*) !$u64:
    if ownerType == none || field == none:
        throw "field index requires checked owner and field declarations"
    ..
    _ := try structDeclaration(ownerType)
    ret field.fieldIndex
..

isModuleVariable(declaration dclr.Decl*) !bool:
    if declaration == none:
        ret false
    ..
    ret declaration.isModuleVariable
..

emitLValuePointer(state LoweringState*, expression nt.Expr*) !$str:
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Named:
        if value.decl == none:
            throw "unresolved assignment target"
        ..
        if value.decl.isImplicitContext:
            if state.hasContext:
                ret try strings.copy("%ctx.in")
            ..
            if state.hasLocalContext:
                id := try strconv.formatUint(state.localContextId)
                defer id.free()
                ret try strings.concat("%slot", id)
            ..
            throw "implicit context binding has no storage in this function"
        ..
        binding := findMatchBinding(state, value.decl)
        if binding != none:
            bindingId := try strconv.formatUint(binding.pointerId)
            defer bindingId.free()
            if binding.pointerKind == 1:
                ret try strings.concat("%v", bindingId)
            ..
            ret try strings.concat("%slot", bindingId)
        ..
        match value.decl.kind as declarationKind:
        case dclr.DeclKind.Variable:
            if declarationKind.isGlobal || (try isModuleVariable(value.decl)):
                symbol := try symbolName(value.decl)
                defer symbol.free()
                ret try strings.concat("@", symbol)
            ..
            id := try strconv.formatUint(value.decl.id)
            defer id.free()
            ret try strings.concat("%slot", id)
        case dclr.DeclKind.Argument:
            id := try strconv.formatUint(value.decl.id)
            defer id.free()
            ret try strings.concat("%slot", id)
        else:
            throw "name is not an assignable variable"
        ..
    case nt.Expr.Unary:
        if value.op != tokens.KwType.ASTERIX:
            throw "unary expression is not a dereference target"
        ..
        ret try emitExpr(state, value.operand)
    case nt.Expr.MemberAccess:
        if value.member == none:
            throw "member access has no resolved member"
        ..
        memberNode := nt.loadExpressionNode(value.member)
        field dclr.Decl* = none
        match addrof memberNode as memberValue:
        case nt.Expr.Named:
            field = memberValue.decl
        else:
            throw "member access does not resolve to a named field"
        ..
        if field == none:
            throw "member access has no checked field declaration in LLVM lowering"
        ..
        match field.kind as fieldKind:
        case dclr.DeclKind.Variable:
            if fieldKind.isGlobal || (try isModuleVariable(field)):
                symbol := try symbolName(field)
                defer symbol.free()
                ret try strings.concat("@", symbol)
            ..
        else:
            field = field
        ..
        ownerType := try loweredConcreteType(state, try expressionType(value.owner))
        if ownerType == none:
            fieldName := try symbolName(field)
            message str, messageError error = strings.concat("cannot lower member access with unresolved owner type: ", fieldName)
            if messageError.nok():
                fieldName.free()
                throw messageError
            ..
            fieldName.free()
            throw move message
        ..
        ownerTypeName := try typeName(ownerType)
        ownerTypeName.free()
        match ownerType as debugOwnerType:
        case nt.Type.Pointer:
            targetName := try typeName(debugOwnerType.toType)
            targetName.free()
        else:
        ..
        if ownerType == none:
            throw "member access owner has no checked type"
        ..
        index := try fieldIndex(ownerType, field)
        fieldOwnerType := ownerType
        loop true:
            match fieldOwnerType as ownerKind:
            case nt.Type.Owned:
                fieldOwnerType = ownerKind.ofType
            case nt.Type.Named:
                if ownerKind.decl != none:
                    match ownerKind.decl.kind as declarationKind:
                    case dclr.DeclKind.Alias:
                        fieldOwnerType = declarationKind.target
                    else:
                        break
                    ..
                else:
                    break
                ..
            else:
                break
            ..
        ..
        pointerOwner := false
        concreteOwnerType := fieldOwnerType
        match fieldOwnerType as ownerKind:
        case nt.Type.Pointer:
            concreteOwnerType = ownerKind.toType
            pointerOwner = true
        else:
            concreteOwnerType = fieldOwnerType
        ..
        ownerStorageType := try typeName(ownerType)
        defer ownerStorageType.free()
        structLlvmType str
        # Pointer aliases can remain represented as a named checked type even
        # after field lookup has followed their alias target. LLVM still stores
        # them as ptr, so load the pointer value and form the GEP from the
        # resolved structure declaration.
        if strings.compare(ownerStorageType, "ptr") && not pointerOwner:
            pointerOwner = true
            concreteStorageType := try typeName(concreteOwnerType)
            if strings.compare(concreteStorageType, "ptr"):
                concreteStorageType.free()
                specializedOwner := try templatedMemberOwner(ownerType, 0)
                if specializedOwner != none:
                    structLlvmType = try typeName(specializedOwner)
                else:
                    structure := try structDeclaration(ownerType)
                    match structure.kind as structureKind:
                    case dclr.DeclKind.Struct:
                        if structureKind.typeParams.count() != 0:
                            if structureKind.typeParams.count() != state.genericTypeArgs.count():
                                throw "generic member owner lost its checked specialization arguments"
                            ..
                            specializedSymbol := try specializationSymbol(structure, state.genericTypeArgs)
                            defer specializedSymbol.free()
                            structLlvmType = try strings.concat("%", specializedSymbol)
                        else:
                            identity := try typeIdentity(structure)
                            defer identity.free()
                            structLlvmType = try strings.concat("%", identity)
                        ..
                    else:
                        identity := try typeIdentity(structure)
                        defer identity.free()
                        structLlvmType = try strings.concat("%", identity)
                    ..
                ..
            else:
                structLlvmType = move concreteStorageType
            ..
        else:
            structLlvmType = try typeName(concreteOwnerType)
        ..
        defer structLlvmType.free()
        pointer str
        if pointerOwner:
            pointer = try emitExpr(state, value.owner)
        else:
            if try isAssignableExpression(value.owner):
                pointer = try emitLValuePointer(state, value.owner)
            else:
                ownerValue := try emitExpr(state, value.owner)
                defer ownerValue.free()
                slotType := try typeName(ownerType)
                defer slotType.free()
                slot := try strconv.formatUint(state.nextValue)
                defer slot.free()
                state.nextValue = state.nextValue + 1
                try appendEntryAlloca(state, "%tmp.slot", slot, slotType, "", "")
                try state.output.appendBorrowed("\n  store ")
                try state.output.appendCopy(slotType)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(ownerValue)
                try state.output.appendBorrowed(", ptr %tmp.slot")
                try state.output.appendCopy(slot)
                try state.output.appendBorrowed("\n")
                pointer = try strings.concat("%tmp.slot", slot)
            ..
        ..
        defer pointer.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = getelementptr ")
        try state.output.appendCopy(structLlvmType)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", i32 0, i32 ")
        try state.output.appendUint(index)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    case nt.Expr.Subscript:
        ownerNode := nt.loadExpressionNode(value.owner)
        match addrof ownerNode as ownerValue:
        case nt.Expr.Named:
        else:
        ..
        ownerType := try loweredConcreteType(state, try expressionType(value.owner))
        ownerTypeName := try typeName(ownerType)
        ownerTypeName.free()
        elementType nt.Type* = none
        pointer str
        match ownerType as ownerTypeValue:
        case nt.Type.Pointer:
            elementType = ownerTypeValue.toType
            pointer = try emitExpr(state, value.owner)
        case nt.Type.Slice:
            elementType = ownerTypeValue.ofType
            sliceValue := try emitExpr(state, value.owner)
            defer sliceValue.free()
            sliceId := try strconv.formatUint(state.nextValue)
            defer sliceId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(sliceId)
            try state.output.appendBorrowed(" = extractvalue %type.slice ")
            try state.output.appendCopy(sliceValue)
            try state.output.appendBorrowed(", 0\n")
            pointer = try strings.concat("%v", sliceId)
        case nt.Type.Named:
            subscriptTypeName := try typeName(ownerType)
            defer subscriptTypeName.free()
            if strings.compare(subscriptTypeName, "ptr"):
                elementType = try expressionType(expression)
                pointer = try emitExpr(state, value.owner)
            elif strings.compare(subscriptTypeName, "%type.slice"):
                elementType = try expressionType(expression)
                sliceValue := try emitExpr(state, value.owner)
                defer sliceValue.free()
                sliceId := try strconv.formatUint(state.nextValue)
                defer sliceId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(sliceId)
                try state.output.appendBorrowed(" = extractvalue %type.slice ")
                try state.output.appendCopy(sliceValue)
                try state.output.appendBorrowed(", 0\n")
                pointer = try strings.concat("%v", sliceId)
            else:
                throw "subscript owner must be a pointer or slice"
            ..
        case nt.Type.CompilerKnown:
            throw "unresolved compiler-known subscript owner reached LLVM lowering"
        case nt.Type.IntAny:
            throw unresolvedNumericLoweringError()
        case nt.Type.FloatAny:
            throw unresolvedNumericLoweringError()
        case nt.Type.Owned:
            match ownerTypeValue.ofType as ownedType:
            case nt.Type.Pointer:
                elementType = ownedType.toType
                pointer = try emitExpr(state, value.owner)
            case nt.Type.Slice:
                elementType = ownedType.ofType
                sliceValue := try emitExpr(state, value.owner)
                defer sliceValue.free()
                sliceId := try strconv.formatUint(state.nextValue)
                defer sliceId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(sliceId)
                try state.output.appendBorrowed(" = extractvalue %type.slice ")
                try state.output.appendCopy(sliceValue)
                try state.output.appendBorrowed(", 0\n")
                pointer = try strings.concat("%v", sliceId)
            else:
                throw "subscript owner must be a pointer or slice"
            ..
        else:
            unexpectedType := try typeName(ownerType)
            defer unexpectedType.free()
            if strings.compare(unexpectedType, "ptr"):
                elementType = try expressionType(expression)
                pointer = try emitExpr(state, value.owner)
            elif strings.compare(unexpectedType, "%type.slice"):
                elementType = try expressionType(expression)
                sliceValue := try emitExpr(state, value.owner)
                defer sliceValue.free()
                sliceId := try strconv.formatUint(state.nextValue)
                defer sliceId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(sliceId)
                try state.output.appendBorrowed(" = extractvalue %type.slice ")
                try state.output.appendCopy(sliceValue)
                try state.output.appendBorrowed(", 0\n")
                pointer = try strings.concat("%v", sliceId)
            else:
                throw try strings.concat("subscript owner must be a pointer or slice, got ", unexpectedType)
            ..
        ..
        defer pointer.free()
        elementType = try loweredConcreteType(state, elementType)
        loweredElement := try loweredTypeName(state, elementType)
        defer loweredElement.free()
        index := try emitExpr(state, value.index)
        defer index.free()
        normalizedIndex := try normalizeGepIndex(state, index, try expressionType(value.index))
        defer normalizedIndex.free()
        id := try strconv.formatUint(state.nextValue)
        defer id.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(id)
        try state.output.appendBorrowed(" = getelementptr ")
        try state.output.appendCopy(loweredElement)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(pointer)
        try state.output.appendBorrowed(", i64 ")
        try state.output.appendCopy(normalizedIndex)
        try state.output.appendBorrowed("\n")
        ret try strings.concat("%v", id)
    else:
        throw "expression is not assignable"
    ..
..

emitCall(state LoweringState*, returnType nt.Type*, declaration dclr.Decl*, args nt.NodeArray[nt.Expr*]) !$str:
    if declaration == none:
        throw "direct call has no resolved function declaration"
    ..
    symbol := try declarationLinkName(declaration)
    defer symbol.free()
    signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=declaration, functionType=none, typeArgs=nt.emptyTypeArray(), receiverOffset=0)
    ret try emitCallSymbol(state, returnType, symbol, args, signature, false, try declarationNoContext(declaration))
..

lowerArrayLength(state LoweringState*, array nt.Expr.Array*, args nt.NodeArray[nt.Expr*]) !$str:
    if array.inferLength:
        ret try strconv.formatUint(args.count())
    ..
    if array.length == none:
        throw "array constructor has no length"
    ..
    lengthValue := try emitExpr(state, array.length)
    defer lengthValue.free()
    sourceType := try typeName(try expressionType(array.length))
    defer sourceType.free()
    if strings.compare(sourceType, "i64"):
        ret try strings.copy(lengthValue)
    ..
    castId := try strconv.formatUint(state.nextValue)
    defer castId.free()
    state.nextValue = state.nextValue + 1
    opcode := "zext"
    if not checker.isUnsignedType(try expressionType(array.length)):
        opcode = "sext"
    ..
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(castId)
    try state.output.appendBorrowed(" = ")
    try state.output.appendCopy(opcode)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(sourceType)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(lengthValue)
    try state.output.appendBorrowed(" to i64\n")
    ret try strings.concat("%v", castId)
..

emitArrayConstructor(state LoweringState*, array nt.Expr.Array*, args nt.NodeArray[nt.Expr*]) !$str:
    elementType := try loweredTypeName(state, array.type)
    defer elementType.free()
    fixedLength := array.inferLength
    if fixedLength == false && array.length != none:
        lengthExpression := nt.loadExpressionNode(array.length)
        match addrof lengthExpression as lengthKind:
        case nt.Expr.Literal:
            fixedLength = true
        else:
            fixedLength = false
        ..
    ..
    lengthValue := try lowerArrayLength(state, array, args)
    defer lengthValue.free()
    storageId := try strconv.formatUint(state.nextValue)
    defer storageId.free()
    state.nextValue = state.nextValue + 1
    if fixedLength:
        try appendEntryAlloca(state, "%v", storageId, elementType, lengthValue, "")
    else:
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(storageId)
        try state.output.appendBorrowed(" = alloca ")
        try state.output.appendCopy(elementType)
        try state.output.appendBorrowed(", i64 ")
        try state.output.appendCopy(lengthValue)
        try state.output.appendBorrowed("\n")
    ..
    endPointerId := try strconv.formatUint(state.nextValue)
    defer endPointerId.free()
    state.nextValue = state.nextValue + 1
    beginAddressId := try strconv.formatUint(state.nextValue)
    defer beginAddressId.free()
    state.nextValue = state.nextValue + 1
    endAddressId := try strconv.formatUint(state.nextValue)
    defer endAddressId.free()
    state.nextValue = state.nextValue + 1
    byteCountId := try strconv.formatUint(state.nextValue)
    defer byteCountId.free()
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(endPointerId)
    try state.output.appendBorrowed(" = getelementptr ")
    try state.output.appendCopy(elementType)
    try state.output.appendBorrowed(", ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed(", i64 ")
    try state.output.appendCopy(lengthValue)
    try state.output.appendBorrowed("\n  %v")
    try state.output.appendCopy(beginAddressId)
    try state.output.appendBorrowed(" = ptrtoint ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed(" to i64\n  %v")
    try state.output.appendCopy(endAddressId)
    try state.output.appendBorrowed(" = ptrtoint ptr %v")
    try state.output.appendCopy(endPointerId)
    try state.output.appendBorrowed(" to i64\n  %v")
    try state.output.appendCopy(byteCountId)
    try state.output.appendBorrowed(" = sub i64 %v")
    try state.output.appendCopy(endAddressId)
    try state.output.appendBorrowed(", %v")
    try state.output.appendCopy(beginAddressId)
    try state.output.appendBorrowed("\n  call void @llvm.memset.p0.i64(ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed(", i8 0, i64 %v")
    try state.output.appendCopy(byteCountId)
    try state.output.appendBorrowed(", i1 false)\n")
    if array.resolvedIndices.count() != args.count():
        throw "checked array constructor has an incomplete index map"
    ..
    for i := 0 to args.count():
        argumentExpr := try args.get(i)
        indexValue := try strconv.formatUint(try array.resolvedIndices.get(i))
        defer indexValue.free()
        valueExpr := argumentExpr
        argumentNode := nt.loadExpressionNode(argumentExpr)
        match addrof argumentNode as argument:
        case nt.Expr.Assign:
            valueExpr = argument.expr
        else:
            valueExpr = argumentExpr
        ..
        pointerId := try strconv.formatUint(state.nextValue)
        defer pointerId.free()
        state.nextValue = state.nextValue + 1
        value := try emitExpr(state, valueExpr)
        defer value.free()
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(pointerId)
        try state.output.appendBorrowed(" = getelementptr ")
        try state.output.appendCopy(elementType)
        try state.output.appendBorrowed(", ptr %v")
        try state.output.appendCopy(storageId)
        try state.output.appendBorrowed(", i64 ")
        try state.output.appendCopy(indexValue)
        try state.output.appendBorrowed("\n  store ")
        try state.output.appendCopy(elementType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(value)
        try state.output.appendBorrowed(", ptr %v")
        try state.output.appendCopy(pointerId)
        try state.output.appendBorrowed("\n")
    ..
    pointerFieldId := try strconv.formatUint(state.nextValue)
    defer pointerFieldId.free()
    state.nextValue = state.nextValue + 1
    countFieldId := try strconv.formatUint(state.nextValue)
    defer countFieldId.free()
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(pointerFieldId)
    try state.output.appendBorrowed(" = insertvalue %type.slice zeroinitializer, ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed(", 0\n  %v")
    try state.output.appendCopy(countFieldId)
    try state.output.appendBorrowed(" = insertvalue %type.slice %v")
    try state.output.appendCopy(pointerFieldId)
    try state.output.appendBorrowed(", i64 ")
    try state.output.appendCopy(lengthValue)
    try state.output.appendBorrowed(", 1\n")
    ret try strings.concat("%v", countFieldId)
..

# Materialize an operand only when the caller needs to retain its spelling.
ownedValueOperand(id u64) !$str:
    buffer := [20]u8
    digits := try strconv.formatUintInto(id, slices.fromPtr(addrof buffer[0], 20))
    ret try strings.concat("%v", digits)
..

appendCallInstruction(state LoweringState*, resultType str, resultId u64, symbol str, loweredArguments ls.List[LoweredCallArgument]*, indirect bool, noContext bool, receiverType str, receiverValue str, outPointer bool, outPointerId str) !void:
    if strings.compare(resultType, "void"):
        try state.output.appendBorrowed("  ")
    else:
        try state.output.appendBorrowed("  %v")
        try state.output.appendUint(resultId)
        try state.output.appendBorrowed(" = ")
    ..
    try state.output.appendBorrowed("call ")
    try state.output.appendCopy(resultType)
    try state.output.appendBorrowed(" ")
    if not indirect: try state.output.appendBorrowed("@") ..
    try state.output.appendCopy(symbol)
    try state.output.appendBorrowed("(")
    hasArgument := false
    if outPointer:
        try state.output.appendBorrowed("ptr ")
        try state.output.appendCopy(outPointerId)
        hasArgument = true
    ..
    if not noContext:
        if hasArgument: try state.output.appendBorrowed(", ") ..
        try state.output.appendBorrowed("ptr ")
        try appendContextPointer(state.output, state)
        hasArgument = true
    ..
    if receiverType.countBytes() > 0:
        if hasArgument: try state.output.appendBorrowed(", ") ..
        try state.output.appendCopy(receiverType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(receiverValue)
        hasArgument = true
    ..
    for i := 0 to loweredArguments.count():
        if hasArgument: try state.output.appendBorrowed(", ") ..
        argument := try loweredArguments.get(i)
        try appendType(state.output, argument.type)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(argument.operand)
        hasArgument = true
    ..
    try state.output.appendBorrowed(")\n")
..

allocateCallResultSlot(state LoweringState*, payloadType str) !$str:
    slotId := try strconv.formatUint(state.nextValue)
    defer slotId.free()
    state.nextValue = state.nextValue + 1
    try appendEntryAlloca(state, "%result.out.", slotId, payloadType, "", "")
    ret try strings.concat("%result.out.", slotId)
..

emitCallSymbolWithReceiverToDestination(state LoweringState*, returnType nt.Type*, symbol str, args nt.NodeArray[nt.Expr*], signature CallArgumentSignature, indirect bool, noContext bool, receiverType str, receiverValue str, resultDestination str, forwardResult bool) !$str:
    outPointerResult := try usesThrowingStructOutPointer(returnType)
    if resultDestination.countBytes() > 0 && not outPointerResult:
        throw "aggregate return destination used with an incompatible throwing ABI"
    ..
    if forwardResult:
        if try usesThrowingStructOutPointer(state.returnType) == false:
            throw "aggregate return destination used with an incompatible throwing ABI"
        ..
        callPayloadType := try typeName(try throwingValueType(returnType))
        defer callPayloadType.free()
        destinationPayloadType := try typeName(try throwingValueType(state.returnType))
        defer destinationPayloadType.free()
        if strings.compare(callPayloadType, destinationPayloadType) == false:
            throw "aggregate return destination type does not match the call result"
        ..
    ..
    resultType := try typeName(returnType)
    defer resultType.free()
    if signature.declaration != none && signature.typeArgs.count() != 0:
        signature.typeParams = try checker.genericParams(signature.declaration)
    ..
    loweredArguments := try lowerCallArguments(state, args, signature)
    defer loweredArguments.free()
    if outPointerResult:
        payloadType := try throwingValueType(returnType)
        payloadLlvmType := try typeName(payloadType)
        defer payloadLlvmType.free()
        if resultDestination.countBytes() > 0:
            try state.output.appendBorrowed("  store ")
            try state.output.appendCopy(payloadLlvmType)
            try state.output.appendBorrowed(" zeroinitializer, ptr ")
            try state.output.appendCopy(resultDestination)
            try state.output.appendBorrowed("\n")
            resultId := state.nextValue
            try appendCallInstruction(state, "%type.error", resultId, symbol, addrof loweredArguments, indirect, noContext, receiverType, receiverValue, true, resultDestination)
            state.nextValue = state.nextValue + 1
            ret try ownedValueOperand(resultId)
        ..
        slotName := try allocateCallResultSlot(state, payloadLlvmType)
        defer slotName.free()
        try state.output.appendBorrowed("  store ")
        try state.output.appendCopy(payloadLlvmType)
        try state.output.appendBorrowed(" zeroinitializer, ptr ")
        try state.output.appendCopy(slotName)
        try state.output.appendBorrowed("\n")
        resultId := state.nextValue
        try appendCallInstruction(state, "%type.error", resultId, symbol, addrof loweredArguments, indirect, noContext, receiverType, receiverValue, true, slotName)
        state.nextValue = state.nextValue + 1
        errorWrapId := state.nextValue
        state.nextValue = state.nextValue + 1
        payloadId := state.nextValue
        state.nextValue = state.nextValue + 1
        aggregateId := state.nextValue
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendUint(errorWrapId)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(resultType)
        try state.output.appendBorrowed(" zeroinitializer, %type.error %v")
        try state.output.appendUint(resultId)
        try state.output.appendBorrowed(", 0\n  %v")
        try state.output.appendUint(payloadId)
        try state.output.appendBorrowed(" = load ")
        try state.output.appendCopy(payloadLlvmType)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(slotName)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendUint(aggregateId)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(resultType)
        try state.output.appendBorrowed(" %v")
        try state.output.appendUint(errorWrapId)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(payloadLlvmType)
        try state.output.appendBorrowed(" %v")
        try state.output.appendUint(payloadId)
        try state.output.appendBorrowed(", 1\n")
        ret try ownedValueOperand(aggregateId)
    ..
    if strings.compare(resultType, "void"):
        try appendCallInstruction(state, resultType, 0, symbol, addrof loweredArguments, indirect, noContext, receiverType, receiverValue, false, "")
        ret try strings.copy("")
    ..
    resultId := state.nextValue
    try appendCallInstruction(state, resultType, resultId, symbol, addrof loweredArguments, indirect, noContext, receiverType, receiverValue, false, "")
    state.nextValue = state.nextValue + 1
    ret try ownedValueOperand(resultId)
..

emitCallSymbolWithReceiver(state LoweringState*, returnType nt.Type*, symbol str, args nt.NodeArray[nt.Expr*], signature CallArgumentSignature, indirect bool, noContext bool, receiverType str, receiverValue str) !$str:
    ret try emitCallSymbolWithReceiverToDestination(state, returnType, symbol, args, signature, indirect, noContext, receiverType, receiverValue, "", false)
..

emitCallSymbol(state LoweringState*, returnType nt.Type*, symbol str, args nt.NodeArray[nt.Expr*], signature CallArgumentSignature, indirect bool, noContext bool) !$str:
    ret try emitCallSymbolWithReceiver(state, returnType, symbol, args, signature, indirect, noContext, "", "")
..

emitDirectCallToDestination(state LoweringState*, call nt.Expr*, destination str, forwardResult bool) !$str:
    node := nt.loadExpressionNode(call)
    match addrof node as value:
    case nt.Expr.DirectCall:
        if value.callKind != nt.CallKind.FunctionCall || value.decl == none:
            throw "aggregate return destination requires a resolved direct function call"
        ..
        if value.typeArgs.count() > 0:
            symbol := try loweredSpecializationSymbol(state, value.decl, value.typeArgs)
            defer symbol.free()
            signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=value.decl, functionType=none, typeArgs=value.typeArgs, receiverOffset=0)
            ret try emitCallSymbolWithReceiverToDestination(state, value.type, symbol, value.args, signature, false, try declarationNoContext(value.decl), "", "", destination, forwardResult)
        ..
        symbol := try declarationLinkName(value.decl)
        defer symbol.free()
        signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=value.decl, functionType=none, typeArgs=nt.emptyTypeArray(), receiverOffset=0)
        ret try emitCallSymbolWithReceiverToDestination(state, value.type, symbol, value.args, signature, false, try declarationNoContext(value.decl), "", "", destination, forwardResult)
    case nt.Expr.TemplatedDirectCall:
        if value.callKind != nt.CallKind.FunctionCall || value.decl == none:
            throw "aggregate return destination requires a resolved templated direct function call"
        ..
        symbol := try loweredSpecializationSymbol(state, value.decl, value.typeArgs)
        defer symbol.free()
        signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=value.decl, functionType=none, typeArgs=value.typeArgs, receiverOffset=0)
        ret try emitCallSymbolWithReceiverToDestination(state, value.type, symbol, value.args, signature, false, try declarationNoContext(value.decl), "", "", destination, forwardResult)
    case nt.Expr.IndirectCall:
        if value.callKind != nt.CallKind.FunctionCall || value.target == none:
            throw "aggregate return destination requires a resolved function target"
        ..
        symbol := try declarationLinkName(value.target)
        defer symbol.free()
        signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=value.target, functionType=none, typeArgs=nt.emptyTypeArray(), receiverOffset=0)
        ret try emitCallSymbolWithReceiverToDestination(state, value.type, symbol, value.args, signature, false, try declarationNoContext(value.target), "", "", destination, forwardResult)
    case nt.Expr.TemplatedIndirectCall:
        if value.callKind != nt.CallKind.FunctionCall || value.target == none:
            throw "aggregate return destination requires a resolved templated function target"
        ..
        symbol := try loweredSpecializationSymbol(state, value.target, value.typeArgs)
        defer symbol.free()
        signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=value.target, functionType=none, typeArgs=value.typeArgs, receiverOffset=0)
        ret try emitCallSymbolWithReceiverToDestination(state, value.type, symbol, value.args, signature, false, try declarationNoContext(value.target), "", "", destination, forwardResult)
    else:
        throw "aggregate return destination requires a direct function call"
    ..
..

forwardedTryCall(expression nt.Expr*) nt.Expr*:
    if expression == none:
        ret none
    ..
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Try:
        ret value.call
    case nt.Expr.Move:
        ret forwardedTryCall(value.operand)
    else:
        ret none
    ..
..

canForwardThrowingStructReturn(state LoweringState*, expression nt.Expr*) !bool:
    if FEATURE_FORWARD_THROWING_STRUCT_RETURN == false || expression == none || try usesThrowingStructOutPointer(state.returnType) == false:
        ret false
    ..
    call := forwardedTryCall(expression)
    if call == none:
        ret false
    ..
    callType := try expressionType(call)
    if not isThrowingType(callType):
        ret false
    ..
    callNode := nt.loadExpressionNode(call)
    match addrof callNode as callValue:
    case nt.Expr.DirectCall:
        ret callValue.callKind == nt.CallKind.FunctionCall
    case nt.Expr.TemplatedDirectCall:
        ret callValue.callKind == nt.CallKind.FunctionCall
    case nt.Expr.IndirectCall:
        ret callValue.callKind == nt.CallKind.FunctionCall
    case nt.Expr.TemplatedIndirectCall:
        ret callValue.callKind == nt.CallKind.FunctionCall
    else:
        ret false
    ..
..

emitProtoMethodCall(state LoweringState*, callOwner nt.Expr*, returnType nt.Type*, args nt.NodeArray[nt.Expr*]) !$str:
    callNode := nt.loadExpressionNode(callOwner)
    match addrof callNode as access:
    case nt.Expr.MemberAccess:
        memberNode := nt.loadExpressionNode(access.member)
        match addrof memberNode as member:
        case nt.Expr.Named:
            if member.decl == none:
                throw "unresolved protocol method in LLVM lowering"
            ..
            ownerType := loweredBorrowType(try expressionType(access.owner))
            pointerTarget := loweredPointerTarget(ownerType, 0)
            prototype := try structDeclaration(ownerType)
            match prototype.kind as protoKind:
            case dclr.DeclKind.Proto:
                if member.decl.methodOwnerType == none:
                    throw "resolved protocol method has no checked owner"
                ..
                if not sameDeclarationIdentity(try structDeclaration(member.decl.methodOwnerType), prototype):
                    throw "resolved protocol method belongs to a different prototype"
                ..
                methodIndex := member.decl.protoMethodIndex
                methodNoContext := member.decl.methodNoContext
                methodCount := try strconv.formatUint(PROTO_VTABLE_PREFIX_SLOTS + protoKind.methods.count())
                defer methodCount.free()
                indexText := try strconv.formatUint(PROTO_VTABLE_PREFIX_SLOTS + methodIndex)
                defer indexText.free()
                protoType := ownerType
                if pointerTarget != none:
                    protoType = pointerTarget
                ..
                protoTypeName := try typeName(protoType)
                defer protoTypeName.free()
                protoValue str
                if pointerTarget != none:
                    protoAddress := try emitExpr(state, access.owner)
                    defer protoAddress.free()
                    loadedId := try strconv.formatUint(state.nextValue)
                    defer loadedId.free()
                    state.nextValue = state.nextValue + 1
                    try state.output.appendBorrowed("  %v")
                    try state.output.appendCopy(loadedId)
                    try state.output.appendBorrowed(" = load ")
                    try state.output.appendCopy(protoTypeName)
                    try state.output.appendBorrowed(", ptr ")
                    try state.output.appendCopy(protoAddress)
                    try state.output.appendBorrowed("\n")
                    protoValue = try strings.concat("%v", loadedId)
                else:
                    protoValue = try emitExpr(state, access.owner)
                ..
                defer protoValue.free()
                vtableId := try strconv.formatUint(state.nextValue)
                defer vtableId.free()
                state.nextValue = state.nextValue + 1
                slotId := try strconv.formatUint(state.nextValue)
                defer slotId.free()
                state.nextValue = state.nextValue + 1
                functionId := try strconv.formatUint(state.nextValue)
                defer functionId.free()
                state.nextValue = state.nextValue + 1
                dataFieldId := try strconv.formatUint(state.nextValue)
                defer dataFieldId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(vtableId)
                try state.output.appendBorrowed(" = extractvalue ")
                try state.output.appendCopy(protoTypeName)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(protoValue)
                try state.output.appendBorrowed(", 0\n  %v")
                try state.output.appendCopy(slotId)
                try state.output.appendBorrowed(" = getelementptr [")
                try state.output.appendCopy(methodCount)
                try state.output.appendBorrowed(" x ptr], ptr %v")
                try state.output.appendCopy(vtableId)
                try state.output.appendBorrowed(", i32 0, i32 ")
                try state.output.appendCopy(indexText)
                try state.output.appendBorrowed("\n  %v")
                try state.output.appendCopy(functionId)
                try state.output.appendBorrowed(" = load ptr, ptr %v")
                try state.output.appendCopy(slotId)
                try state.output.appendBorrowed("\n  %v")
                try state.output.appendCopy(dataFieldId)
                try state.output.appendBorrowed(" = extractvalue ")
                try state.output.appendCopy(protoTypeName)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(protoValue)
                try state.output.appendBorrowed(", 1\n")
                functionValue := try strings.concat("%v", functionId)
                defer functionValue.free()
                implementationValue := try strings.concat("%v", dataFieldId)
                defer implementationValue.free()
                signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=member.decl, functionType=none, typeArgs=nt.emptyTypeArray(), receiverOffset=1)
                ret try emitCallSymbolWithReceiver(state, returnType, functionValue, args, signature, true, methodNoContext, "ptr", implementationValue)
            else:
                throw "member call owner is not a protocol value"
            ..
        else:
            throw "protocol call member is not a resolved name"
        ..
    else:
        throw "protocol call owner is not member access"
    ..
..

# Whether an expression names storage that can be passed to a pointer receiver.
# Calls on computed values still need a receiver address, but that address must
# point to a temporary containing the computed value rather than fail lowering.
isAssignableExpression(expression nt.Expr*) !bool:
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Named:
        if value.category == nt.ValueCategory.Unresolved: throw "expression has no checked value category in LLVM lowering" ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.MemberAccess:
        if value.category == nt.ValueCategory.Unresolved: throw "expression has no checked value category in LLVM lowering" ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.Subscript:
        if value.category == nt.ValueCategory.Unresolved: throw "expression has no checked value category in LLVM lowering" ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.Unary:
        if value.category == nt.ValueCategory.Unresolved:
            throw "expression has no checked value category in LLVM lowering"
        ..
        ret value.category == nt.ValueCategory.Place
    else:
        ret false
    ..
..

emitStaticMethodCall(state LoweringState*, callOwner nt.Expr*, returnType nt.Type*, args nt.NodeArray[nt.Expr*], typeArgs nt.NodeArray[nt.Type*]) !$str:
    callNode := nt.loadExpressionNode(callOwner)
    match addrof callNode as genericOwner:
    case nt.Expr.GenericApply:
        callOwner = genericOwner.owner
        callNode = nt.loadExpressionNode(callOwner)
    else:
        callNode = callNode
    ..
    match addrof callNode as access:
    case nt.Expr.MemberAccess:
        memberNode := nt.loadExpressionNode(access.member)
        match addrof memberNode as member:
        case nt.Expr.Named:
            declaration := member.decl
            if declaration == none:
                throw "static method call has no checked declaration in LLVM lowering"
            ..
            receiver := try methodReceiver(declaration)
            if receiver == none:
                throw "static method declaration has no receiver binding"
            ..
            receiverType nt.Type* = none
            match receiver.kind as receiverKind:
            case dclr.DeclKind.Argument:
                receiverType = receiverKind.type
            case dclr.DeclKind.Variable:
                receiverType = receiverKind.type
            else:
                throw "static method receiver has no value type"
            ..
            if receiverType == none:
                throw "static method receiver has no checked type"
            ..
            actualOwnerType := try expressionType(access.owner)
            receiverOwnerType := actualOwnerType
            ownerNeedsTry := state.tryContextDepth != 0 && isThrowingType(actualOwnerType)
            if ownerNeedsTry:
                receiverOwnerType = try throwingValueType(actualOwnerType)
            ..
            concreteReceiverType := try loweredConcreteType(state, receiverOwnerType)
            ownerIsPointer := loweredPointerTarget(concreteReceiverType, 0) != none
            match receiverType as formalReceiverKind:
            case nt.Type.Pointer:
                if not ownerIsPointer:
                    concreteReceiverType = try storeLoweredType(nt.Type.Pointer(toType=concreteReceiverType))
                ..
            else:
                concreteReceiverType = concreteReceiverType
            ..
            if concreteReceiverType == none:
                throw "static method receiver type is unresolved in this specialization"
            ..
            receiverValue str
            match receiverType as receiverTypeKind:
            case nt.Type.Pointer:
                if ownerIsPointer:
                    if ownerNeedsTry:
                        receiverValue = try emitTry(state, access.owner, "")
                    else:
                        receiverValue = try emitExpr(state, access.owner)
                    ..
                else:
                    addressableReceiver := false
                    if not ownerNeedsTry:
                        addressableReceiver = try isAssignableExpression(access.owner)
                    ..
                    if addressableReceiver:
                        receiverValue = try emitLValuePointer(state, access.owner)
                    else:
                        receiverContents str
                        if ownerNeedsTry:
                            receiverContents = try emitTry(state, access.owner, "")
                        else:
                            receiverContents = try emitExpr(state, access.owner)
                        ..
                        defer receiverContents.free()
                        receiverLlvmType := try typeName(receiverOwnerType)
                        defer receiverLlvmType.free()
                        slot := try strconv.formatUint(state.nextValue)
                        defer slot.free()
                        state.nextValue = state.nextValue + 1
                        try appendEntryAlloca(state, "%tmp.slot", slot, receiverLlvmType, "", "")
                        try state.output.appendBorrowed("\n  store ")
                        try state.output.appendCopy(receiverLlvmType)
                        try state.output.appendBorrowed(" ")
                        try state.output.appendCopy(receiverContents)
                        try state.output.appendBorrowed(", ptr %tmp.slot")
                        try state.output.appendCopy(slot)
                        try state.output.appendBorrowed("\n")
                        receiverValue = try strings.concat("%tmp.slot", slot)
                    ..
                ..
            else:
                receiverValue = try emitExpr(state, access.owner)
            ..
            defer receiverValue.free()
            symbol str
            match declaration.kind as methodKind:
            case dclr.DeclKind.Function:
                if typeArgs.count() != 0:
                    symbol = try loweredSpecializationSymbol(state, declaration, typeArgs)
                else:
                    if methodKind.typeParams.count() != 0:
                        throw "generic method call reached LLVM lowering without checked type arguments"
                    ..
                    symbol = try declarationLinkName(declaration)
                ..
            else:
                throw "static method declaration is not a function"
            ..
            defer symbol.free()
            receiverLlvmType := try typeName(concreteReceiverType)
            defer receiverLlvmType.free()
            noContext := try declarationNoContext(declaration)
            signature := CallArgumentSignature(typeParams=dclr.emptyDeclArray(), declaration=declaration, functionType=none, typeArgs=typeArgs, receiverOffset=1)
            ret try emitCallSymbolWithReceiver(state, returnType, symbol, args, signature, false, noContext, receiverLlvmType, receiverValue)
        else:
            throw "static method call member is not a resolved name"
        ..
    else:
        throw "static method call owner is not member access"
    ..
..

emitProtoImplementation(state LoweringState*, callExpression nt.Expr*, resultType nt.Type*) !$str:
    callNode := nt.loadExpressionNode(callExpression)
    match addrof callNode as genericCall:
    case nt.Expr.GenericApply:
        callNode = nt.loadExpressionNode(genericCall.owner)
    else:
        callNode = callNode
    ..
    match addrof callNode as access:
    case nt.Expr.MemberAccess:
        sourceType := try expressionType(access.owner)
        sourceValue := try emitExpr(state, access.owner)
        defer sourceValue.free()
        aggregateType nt.Type* = sourceType
        aggregateValue := try strings.copy(sourceValue)
        defer aggregateValue.free()
        match sourceType as sourceKind:
        case nt.Type.Pointer:
            aggregateType = sourceKind.toType
            aggregateTypeName := try loweredTypeName(state, aggregateType)
            defer aggregateTypeName.free()
            loadedId := try strconv.formatUint(state.nextValue)
            defer loadedId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(loadedId)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(aggregateTypeName)
            try state.output.appendBorrowed(", ptr ")
            try state.output.appendCopy(sourceValue)
            try state.output.appendBorrowed("\n")
            aggregateValue.free()
            aggregateValue = try strings.concat("%v", loadedId)
        else:
            aggregateType = aggregateType
        ..
        sourceTypeName := try loweredTypeName(state, aggregateType)
        defer sourceTypeName.free()
        innerResult := try throwingValueType(resultType)
        implementationDecl := try structDeclaration(innerResult)
        prototypeDecl := try structDeclaration(aggregateType)
        expectedVTable := try protoVTableSymbol(implementationDecl, prototypeDecl)
        defer expectedVTable.free()
        expectedOwnedVTable := try ownedProtoVTableSymbol(implementationDecl, prototypeDecl)
        defer expectedOwnedVTable.free()
        resultAggregateType := try typeName(resultType)
        defer resultAggregateType.free()

        checkBlock := try strings.copy(state.currentBlock)
        defer checkBlock.free()
        blockId := try strconv.formatUint(state.nextBlock)
        defer blockId.free()
        state.nextBlock = state.nextBlock + 1
        successLabel := try strings.concat("proto_impl_success_", blockId)
        defer successLabel.free()
        endLabel := try strings.concat("proto_impl_end_", blockId)
        defer endLabel.free()
        vtableId := state.nextValue
        borrowedMatch := vtableId + 1
        ownedMatch := vtableId + 2
        matchesId := vtableId + 3
        failureId := matchesId + 1
        state.nextValue = failureId + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendUint(vtableId)
        try state.output.appendBorrowed(" = extractvalue ")
        try state.output.appendCopy(sourceTypeName)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(aggregateValue)
        try state.output.appendBorrowed(", 0\n  %v")
        try state.output.appendUint(borrowedMatch)
        try state.output.appendBorrowed(" = icmp eq ptr %v")
        try state.output.appendUint(vtableId)
        try state.output.appendBorrowed(", @")
        try state.output.appendCopy(expectedVTable)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendUint(ownedMatch)
        try state.output.appendBorrowed(" = icmp eq ptr %v")
        try state.output.appendUint(vtableId)
        try state.output.appendBorrowed(", @")
        try state.output.appendCopy(expectedOwnedVTable)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendUint(matchesId)
        try state.output.appendBorrowed(" = or i1 %v")
        try state.output.appendUint(borrowedMatch)
        try state.output.appendBorrowed(", %v")
        try state.output.appendUint(ownedMatch)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendUint(failureId)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(resultAggregateType)
        try state.output.appendBorrowed(" zeroinitializer, %type.error { ptr null, i32 ")
        try state.output.appendUint(errs.ERR_INVALID_TYPE)
        try state.output.appendBorrowed(", i16 0, i16 0 }, 0\n  br i1 %v")
        try state.output.appendUint(matchesId)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(successLabel)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(successLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, successLabel)

        pointerId := try strconv.formatUint(state.nextValue)
        defer pointerId.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(pointerId)
        try state.output.appendBorrowed(" = extractvalue ")
        try state.output.appendCopy(sourceTypeName)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(aggregateValue)
        try state.output.appendBorrowed(", 1\n")
        innerTypeName := try loweredTypeName(state, innerResult)
        defer innerTypeName.free()
        payload str
        match innerResult as resultKind:
        case nt.Type.Pointer:
            payload = try strings.concat("%v", pointerId)
        else:
            loadedId := try strconv.formatUint(state.nextValue)
            defer loadedId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(loadedId)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(innerTypeName)
            try state.output.appendBorrowed(", ptr %v")
            try state.output.appendCopy(pointerId)
            try state.output.appendBorrowed("\n")
            payload = try strings.concat("%v", loadedId)
        ..
        defer payload.free()
        aggregateId := try strconv.formatUint(state.nextValue)
        defer aggregateId.free()
        resultId := try strconv.formatUint(state.nextValue + 1)
        defer resultId.free()
        state.nextValue = state.nextValue + 2
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(aggregateId)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(resultAggregateType)
        try state.output.appendBorrowed(" zeroinitializer, ")
        try state.output.appendCopy(innerTypeName)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(payload)
        try state.output.appendBorrowed(", 1\n  br label %")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed(":\n  %v")
        try state.output.appendCopy(resultId)
        try state.output.appendBorrowed(" = phi ")
        try state.output.appendCopy(resultAggregateType)
        try state.output.appendBorrowed(" [ %v")
        try state.output.appendUint(failureId)
        try state.output.appendBorrowed(", %")
        try state.output.appendCopy(checkBlock)
        try state.output.appendBorrowed(" ], [ %v")
        try state.output.appendCopy(aggregateId)
        try state.output.appendBorrowed(", %")
        try state.output.appendCopy(successLabel)
        try state.output.appendBorrowed(" ]\n")
        try setCurrentBlock(state, endLabel)
        ret try strings.concat("%v", resultId)
    else:
        throw "prototype implementation operation requires member access"
    ..
..

isAddressableExpression(expression nt.Expr*) !bool:
    node := nt.loadExpressionNode(expression)
    match addrof node as value:
    case nt.Expr.Named:
        if value.category == nt.ValueCategory.Unresolved:
            throw "named expression has no checked addressability"
        ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.MemberAccess:
        if value.category == nt.ValueCategory.Unresolved:
            throw "member expression has no checked addressability"
        ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.Subscript:
        if value.category == nt.ValueCategory.Unresolved:
            throw "subscript expression has no checked addressability"
        ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.Unary:
        if value.category == nt.ValueCategory.Unresolved:
            throw "unary expression has no checked addressability"
        ..
        ret value.category == nt.ValueCategory.Place
    else:
        ret false
    ..
..

emitProtoView(state LoweringState*, callExpression nt.Expr*, viewType nt.Type*, boxed bool) !$str:
    callNode := nt.loadExpressionNode(callExpression)
    match addrof callNode as call:
    case nt.Expr.MemberAccess:
        descriptorType := viewType
        if boxed:
            descriptorType = try throwingValueType(viewType)
        ..
        viewTypeName := try typeName(descriptorType)
        defer viewTypeName.free()
        # Pointer receivers already evaluate to the implementation address and
        # must not be replaced with the address of a local slot.
        receiverType := loweredBorrowType(try expressionType(call.owner))
        receiverPointer := loweredPointerTarget(receiverType, 0)
        implementation str
        if receiverPointer != none:
            implementation = try emitExpr(state, call.owner)
        else:
            if try isAddressableExpression(call.owner):
                implementation = try emitLValuePointer(state, call.owner)
            else:
                receiverValue := try emitExpr(state, call.owner)
                defer receiverValue.free()
                receiverTypeName := try loweredTypeName(state, receiverType)
                defer receiverTypeName.free()
                storageId := try strconv.formatUint(state.nextValue)
                defer storageId.free()
                state.nextValue = state.nextValue + 1
                try appendEntryAlloca(state, "%v", storageId, receiverTypeName, "", "")
                try state.entryInitializers.appendBorrowed("  store ")
                try state.entryInitializers.appendCopy(receiverTypeName)
                try state.entryInitializers.appendBorrowed(" zeroinitializer, ptr %v")
                try state.entryInitializers.appendCopy(storageId)
                try state.entryInitializers.appendBorrowed("\n")
                try state.output.appendBorrowed("\n  store ")
                try state.output.appendCopy(receiverTypeName)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(receiverValue)
                try state.output.appendBorrowed(", ptr %v")
                try state.output.appendCopy(storageId)
                try state.output.appendBorrowed("\n")
                implementation = try strings.concat("%v", storageId)
            ..
        ..
        defer implementation.free()
        vtableId := try strconv.formatUint(state.nextValue)
        defer vtableId.free()
        state.nextValue = state.nextValue + 1
        implementationId := try strconv.formatUint(state.nextValue)
        defer implementationId.free()
        state.nextValue = state.nextValue + 1
        implementationType := try expressionType(call.owner)
        implementationDecl := try structDeclaration(implementationType)
        prototypeDecl := try structDeclaration(descriptorType)
        vtable := try protoVTableSymbol(implementationDecl, prototypeDecl)
        defer vtable.free()
        if boxed:
            ret try emitBoxedProtoView(state, call.owner, receiverType, viewType, implementation, implementationDecl, prototypeDecl)
        ..
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(vtableId)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(viewTypeName)
        try state.output.appendBorrowed(" zeroinitializer, ptr @")
        try state.output.appendCopy(vtable)
        try state.output.appendBorrowed(", 0\n  %v")
        try state.output.appendCopy(implementationId)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(viewTypeName)
        try state.output.appendBorrowed(" %v")
        try state.output.appendCopy(vtableId)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(implementation)
        try state.output.appendBorrowed(", 1\n")
        ret try strings.concat("%v", implementationId)
    else:
        throw "prototype view operation has no implementation receiver"
    ..
..

coreRuntimeFunction(name str) !dclr.Decl*:
    corePath := try path.join([]str(gl.stdLibRoot, "core.mg"))
    defer corePath.free()
    coreModule := try dclr.getModuleFromPath(corePath)
    ret try coreModule.getDeclFromName(name)
..

emitBoxedProtoView(state LoweringState*, source nt.Expr*, sourceType nt.Type*, resultType nt.Type*, implementation str, implementationDecl dclr.Decl*, prototypeDecl dclr.Decl*) !$str:
    allocator := try coreRuntimeFunction("allocPrototypeBox")
    allocationSymbol := try declarationLinkName(allocator)
    defer allocationSymbol.free()
    sourceLayout := try layoutOfType(sourceType, 0)
    sourceName := try loweredTypeName(state, sourceType)
    defer sourceName.free()
    resultName := try loweredTypeName(state, resultType)
    defer resultName.free()
    descriptorName := try loweredTypeName(state, try throwingValueType(resultType))
    defer descriptorName.free()
    vtable := try ownedProtoVTableSymbol(implementationDecl, prototypeDecl)
    defer vtable.free()

    allocation := state.nextValue
    errorValue := allocation + 1
    errorCode := allocation + 2
    succeeded := allocation + 3
    failedResult := allocation + 4
    payload := allocation + 5
    loaded := allocation + 6
    descriptor := allocation + 7
    finalDescriptor := allocation + 8
    boxedResult := allocation + 9
    result := allocation + 10
    state.nextValue = result + 1
    label := try strconv.formatUint(state.nextBlock)
    defer label.free()
    state.nextBlock = state.nextBlock + 1
    successBlock := try strings.concat("proto_box_success_", label)
    defer successBlock.free()
    endBlock := try strings.concat("proto_box_end_", label)
    defer endBlock.free()
    allocationBlock := try strings.copy(state.currentBlock)
    defer allocationBlock.free()

    failureBlock := try strings.concat("proto_box_failure_", label)
    defer failureBlock.free()
    sourceOwnershipType := try expressionType(source)
    dropTemporary := hasAutomaticDestructor(sourceOwnershipType) && not (try isAddressableExpression(source))

    out := state.output
    try out.appendBorrowed("  %v")
    try out.appendUint(allocation)
    try out.appendBorrowed(" = call { %type.error, ptr } @")
    try out.appendCopy(allocationSymbol)
    try out.appendBorrowed("(ptr ")
    try appendContextPointer(out, state)
    try out.appendBorrowed(", i64 ")
    try out.appendUint(sourceLayout.size)
    try out.appendBorrowed(", i64 ")
    try out.appendUint(sourceLayout.alignment)
    try out.appendBorrowed(")\n  %v")
    try out.appendUint(errorValue)
    try out.appendBorrowed(" = extractvalue { %type.error, ptr } %v")
    try out.appendUint(allocation)
    try out.appendBorrowed(", 0\n  %v")
    try out.appendUint(errorCode)
    try out.appendBorrowed(" = extractvalue %type.error %v")
    try out.appendUint(errorValue)
    try out.appendBorrowed(", 1\n  %v")
    try out.appendUint(succeeded)
    try out.appendBorrowed(" = icmp eq i32 %v")
    try out.appendUint(errorCode)
    try out.appendBorrowed(", 0\n  %v")
    try out.appendUint(failedResult)
    try out.appendBorrowed(" = insertvalue ")
    try out.appendCopy(resultName)
    try out.appendBorrowed(" zeroinitializer, %type.error %v")
    try out.appendUint(errorValue)
    try out.appendBorrowed(", 0\n  br i1 %v")
    try out.appendUint(succeeded)
    try out.appendBorrowed(", label %")
    try out.appendCopy(successBlock)
    try out.appendBorrowed(", label %")
    if dropTemporary:
        try out.appendCopy(failureBlock)
    else:
        try out.appendCopy(endBlock)
    ..
    try out.appendBorrowed("\n")
    if dropTemporary:
        try out.appendCopy(failureBlock)
        try out.appendBorrowed(":\n")
        try setCurrentBlock(state, failureBlock)
        try emitDestructorAt(state, sourceOwnershipType, implementation)
        try out.appendBorrowed("  br label %")
        try out.appendCopy(endBlock)
        try out.appendBorrowed("\n")
    ..
    try out.appendCopy(successBlock)
    try out.appendBorrowed(":\n")
    try setCurrentBlock(state, successBlock)

    try out.appendBorrowed("  %v")
    try out.appendUint(payload)
    try out.appendBorrowed(" = extractvalue { %type.error, ptr } %v")
    try out.appendUint(allocation)
    try out.appendBorrowed(", 1\n  %v")
    try out.appendUint(loaded)
    try out.appendBorrowed(" = load ")
    try out.appendCopy(sourceName)
    try out.appendBorrowed(", ptr ")
    try out.appendCopy(implementation)
    try out.appendBorrowed("\n  store ")
    try out.appendCopy(sourceName)
    try out.appendBorrowed(" %v")
    try out.appendUint(loaded)
    try out.appendBorrowed(", ptr %v")
    try out.appendUint(payload)
    try out.appendBorrowed("\n")
    try invalidateAutomaticDestruction(state, source)

    try out.appendBorrowed("  %v")
    try out.appendUint(descriptor)
    try out.appendBorrowed(" = insertvalue ")
    try out.appendCopy(descriptorName)
    try out.appendBorrowed(" zeroinitializer, ptr @")
    try out.appendCopy(vtable)
    try out.appendBorrowed(", 0\n  %v")
    try out.appendUint(finalDescriptor)
    try out.appendBorrowed(" = insertvalue ")
    try out.appendCopy(descriptorName)
    try out.appendBorrowed(" %v")
    try out.appendUint(descriptor)
    try out.appendBorrowed(", ptr %v")
    try out.appendUint(payload)
    try out.appendBorrowed(", 1\n  %v")
    try out.appendUint(boxedResult)
    try out.appendBorrowed(" = insertvalue ")
    try out.appendCopy(resultName)
    try out.appendBorrowed(" zeroinitializer, ")
    try out.appendCopy(descriptorName)
    try out.appendBorrowed(" %v")
    try out.appendUint(finalDescriptor)
    try out.appendBorrowed(", 1\n  br label %")
    try out.appendCopy(endBlock)
    try out.appendBorrowed("\n")
    try out.appendCopy(endBlock)
    try out.appendBorrowed(":\n  %v")
    try out.appendUint(result)
    try out.appendBorrowed(" = phi ")
    try out.appendCopy(resultName)
    try out.appendBorrowed(" [ %v")
    try out.appendUint(failedResult)
    try out.appendBorrowed(", %")
    if dropTemporary:
        try out.appendCopy(failureBlock)
    else:
        try out.appendCopy(allocationBlock)
    ..
    try out.appendBorrowed(" ], [ %v")
    try out.appendUint(boxedResult)
    try out.appendBorrowed(", %")
    try out.appendCopy(successBlock)
    try out.appendBorrowed(" ]\n")
    try setCurrentBlock(state, endBlock)
    resultText := try strconv.formatUint(result)
    defer resultText.free()
    ret try strings.concat("%v", resultText)
..

constructorFieldType(ownerType nt.Type*, index u64, declaredType nt.Type*) !nt.Type*:
    match ownerType as concreteOwner:
    case nt.Type.Templated:
        header := try specializedStructHeader(ownerType)
        field := nt.loadExpressionNode(try header.fields.get(index))
        match addrof field as concreteField:
        case nt.Expr.VarDef:
            ret concreteField.type
        else:
            throw "specialized structure field has no checked type"
        ..
    else:
        ret declaredType
    ..
..

emitStructConstructor(state LoweringState*, resultType nt.Type*, declaration dclr.Decl*, args nt.NodeArray[nt.Expr*]) !$str:
    # Checked constructor expressions inside a generic body retain the source
    # template's type nodes. Resolve those against this emitted specialization
    # before asking for either the LLVM name or the owning declaration.
    concreteResultType := try loweredConcreteType(state, resultType)
    loweredType := try typeName(concreteResultType)
    defer loweredType.free()
    hasAggregate := false
    lastAggregateId u64 = 0
    for i := 0 to args.count():
        argumentExpr := try args.get(i)
        argumentValue := argumentExpr
        argumentNode := nt.loadExpressionNode(argumentExpr)
        fieldIndexValue u64 = i
        match addrof argumentNode as argument:
        case nt.Expr.Assign:
            argumentValue = argument.expr
            if not argument.hasResolvedFieldIndex:
                throw "struct constructor has an unresolved field index"
            ..
            fieldIndexValue = argument.resolvedFieldIndex
        else:
            fieldIndexValue = i
        ..
        value := try emitExpr(state, argumentValue)
        defer value.free()
        insertionValue := try strings.copy(value)
        defer insertionValue.free()
        valueTypeNode := try expressionType(argumentValue)
        structureDeclaration := try structDeclaration(concreteResultType)
        match structureDeclaration.kind as structureKind:
        case dclr.DeclKind.Struct:
            fieldDeclaration := try structureKind.fields.get(fieldIndexValue)
            match fieldDeclaration.kind as fieldKind:
            case dclr.DeclKind.Field:
                expectedFieldTypeNode := try constructorFieldType(concreteResultType, fieldIndexValue, fieldKind.type)
                expectedFieldType := try loweredTypeName(state, expectedFieldTypeNode)
                defer expectedFieldType.free()
                # Named integer types (u16/u64 and aliases) still need LLVM
                # integer coercion. Decide from their lowered widths instead
                # of skipping every named type here.
                coerced := try coerceIntegerValue(state, value, valueTypeNode, expectedFieldTypeNode)
                insertionValue.free()
                insertionValue = move coerced
                valueTypeNode = expectedFieldTypeNode
            else:
                throw "structure initializer field has no type"
            ..
        else:
            structureDeclaration = structureDeclaration
        ..
        valueType := try loweredTypeName(state, valueTypeNode)
        defer valueType.free()
        currentAggregateId := state.nextValue
        id := state.nextValue
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendUint(id)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(loweredType)
        try state.output.appendBorrowed(" ")
        if not hasAggregate:
            try state.output.appendBorrowed("zeroinitializer")
        else:
            try state.output.appendBorrowed("%v")
            try state.output.appendUint(lastAggregateId)
        ..
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(valueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(insertionValue)
        try state.output.appendBorrowed(", ")
        try state.output.appendUint(fieldIndexValue)
        try state.output.appendBorrowed("\n")
        lastAggregateId = currentAggregateId
        hasAggregate = true
    ..
    if args.count() == 0:
        ret try strings.copy("zeroinitializer")
    ..
    lastId := try strconv.formatUint(lastAggregateId)
    defer lastId.free()
    ret try strings.concat("%v", lastId)
..

emitUnionVariantConstructor(state LoweringState*, resultType nt.Type*, declaration dclr.Decl*, args nt.NodeArray[nt.Expr*]) !$str:
    info := try unionVariantInfo(declaration)
    unionType := try typeName(resultType)
    defer unionType.free()
    variantSymbol := try typeIdentity(declaration)
    defer variantSymbol.free()
    variantType := try strings.concat("%", variantSymbol)
    defer variantType.free()
    hasAggregate := false
    lastAggregateId u64 = 0
    match declaration.kind as variantKind:
    case dclr.DeclKind.UnionVariant:
        for i := 0 to args.count():
            argumentExpr := try args.get(i)
            argumentValue := argumentExpr
            argumentNode := nt.loadExpressionNode(argumentExpr)
            fieldIndexValue u64 = i
            match addrof argumentNode as argument:
            case nt.Expr.Assign:
                argumentValue = argument.expr
                if not argument.hasResolvedFieldIndex:
                    throw "union constructor has an unresolved field index"
                ..
                fieldIndexValue = argument.resolvedFieldIndex
            else:
                fieldIndexValue = i
            ..
            value := try emitExpr(state, argumentValue)
            defer value.free()
            valueType := try typeName(try expressionType(argumentValue))
            defer valueType.free()
            currentAggregateId := state.nextValue
            id := state.nextValue
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendUint(id)
            try state.output.appendBorrowed(" = insertvalue ")
            try state.output.appendCopy(variantType)
            try state.output.appendBorrowed(" ")
            if not hasAggregate:
                try state.output.appendBorrowed("zeroinitializer")
            else:
                try state.output.appendBorrowed("%v")
                try state.output.appendUint(lastAggregateId)
            ..
            try state.output.appendBorrowed(", ")
            try state.output.appendCopy(valueType)
            try state.output.appendBorrowed(" ")
            try state.output.appendCopy(value)
            try state.output.appendBorrowed(", ")
            try state.output.appendUint(fieldIndexValue)
            try state.output.appendBorrowed("\n")
            lastAggregateId = currentAggregateId
            hasAggregate = true
        ..
    else:
        throw "union constructor target is not a variant"
    ..
    storageId := try strconv.formatUint(state.nextValue)
    defer storageId.free()
    state.nextValue = state.nextValue + 1
    tagPointerId := try strconv.formatUint(state.nextValue)
    defer tagPointerId.free()
    state.nextValue = state.nextValue + 1
    payloadPointerId := try strconv.formatUint(state.nextValue)
    defer payloadPointerId.free()
    state.nextValue = state.nextValue + 1
    resultId := try strconv.formatUint(state.nextValue)
    defer resultId.free()
    state.nextValue = state.nextValue + 1
    try appendEntryAlloca(state, "%v", storageId, unionType, "", "")
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(tagPointerId)
    try state.output.appendBorrowed(" = getelementptr ")
    try state.output.appendCopy(unionType)
    try state.output.appendBorrowed(", ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed(", i32 0, i32 0\n  store i32 ")
    try state.output.appendUint(info.tag)
    try state.output.appendBorrowed(", ptr %v")
    try state.output.appendCopy(tagPointerId)
    try state.output.appendBorrowed("\n  %v")
    try state.output.appendCopy(payloadPointerId)
    try state.output.appendBorrowed(" = getelementptr ")
    try state.output.appendCopy(unionType)
    try state.output.appendBorrowed(", ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed(", i32 0, i32 2\n  store ")
    try state.output.appendCopy(variantType)
    try state.output.appendBorrowed(" ")
    if args.count() == 0:
        try state.output.appendBorrowed("zeroinitializer")
    else:
        try state.output.appendBorrowed("%v")
        try state.output.appendUint(lastAggregateId)
    ..
    try state.output.appendBorrowed(", ptr %v")
    try state.output.appendCopy(payloadPointerId)
    try state.output.appendBorrowed("\n  %v")
    try state.output.appendCopy(resultId)
    try state.output.appendBorrowed(" = load ")
    try state.output.appendCopy(unionType)
    try state.output.appendBorrowed(", ptr %v")
    try state.output.appendCopy(storageId)
    try state.output.appendBorrowed("\n")
    ret try strings.concat("%v", resultId)
..

canTryDirectOutPointerCall(call nt.Expr*) bool:
    node := nt.loadExpressionNode(call)
    match addrof node as value:
    case nt.Expr.DirectCall:
        ret value.callKind == nt.CallKind.FunctionCall && value.decl != none && not value.decl.defaultDestructor
    case nt.Expr.TemplatedDirectCall:
        ret value.callKind == nt.CallKind.FunctionCall && value.decl != none && not value.decl.defaultDestructor
    case nt.Expr.IndirectCall:
        ret value.callKind == nt.CallKind.FunctionCall && value.target != none && not value.target.defaultDestructor
    case nt.Expr.TemplatedIndirectCall:
        ret value.callKind == nt.CallKind.FunctionCall && value.target != none && not value.target.defaultDestructor
    else:
        ret false
    ..
..

emitTryCall(state LoweringState*, call nt.Expr*, destination str, forwardResult bool) !$str:
    if destination.countBytes() > 0:
        ret try emitDirectCallToDestination(state, call, destination, forwardResult)
    ..
    ret try emitExpr(state, call)
..

emitTryErrorReturn(state LoweringState*, errorValue ErrorOperand) !void:
    outPointerReturn := try usesThrowingStructOutPointer(state.returnType)
    if outPointerReturn:
        try state.output.appendBorrowed("  ret %type.error ")
        try appendErrorOperand(state.output, errorValue)
        try state.output.appendBorrowed("\n")
    else:
        returnType := try typeName(state.returnType)
        defer returnType.free()
        propagated := state.nextValue
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendUint(propagated)
        try state.output.appendBorrowed(" = insertvalue ")
        try state.output.appendCopy(returnType)
        try state.output.appendBorrowed(" zeroinitializer, %type.error ")
        try appendErrorOperand(state.output, errorValue)
        try state.output.appendBorrowed(", 0\n  ret ")
        try state.output.appendCopy(returnType)
        try state.output.appendBorrowed(" %v")
        try state.output.appendUint(propagated)
        try state.output.appendBorrowed("\n")
    ..
..

emitTryBranch(state LoweringState*, call nt.Expr*, errorValue ErrorOperand) !void:
    errorCodeId := state.nextValue
    state.nextValue = state.nextValue + 1
    failedId := state.nextValue
    state.nextValue = state.nextValue + 1
    branchId := state.nextBlock
    state.nextBlock = state.nextBlock + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendUint(errorCodeId)
    try state.output.appendBorrowed(" = extractvalue %type.error ")
    try appendErrorOperand(state.output, errorValue)
    try state.output.appendBorrowed(", 1\n  %v")
    try state.output.appendUint(failedId)
    try state.output.appendBorrowed(" = icmp ne i32 %v")
    try state.output.appendUint(errorCodeId)
    try state.output.appendBorrowed(", 0\n  br i1 %v")
    try state.output.appendUint(failedId)
    try state.output.appendBorrowed(", label %try_failed_")
    try state.output.appendUint(branchId)
    try state.output.appendBorrowed(", label %try_success_")
    try state.output.appendUint(branchId)
    try state.output.appendBorrowed("\ntry_failed_")
    try state.output.appendUint(branchId)
    try state.output.appendBorrowed(":\n")
    target := state.destructureErrorTarget
    if target != none:
        try state.output.appendBorrowed("  store %type.error ")
        try appendErrorOperand(state.output, errorValue)
        try state.output.appendBorrowed(", ptr %slot")
        try state.output.appendCopy(target.errorSlot)
        try state.output.appendBorrowed("\n  br label %")
        try state.output.appendCopy(target.endLabel)
        try state.output.appendBorrowed("\n")
    else:
        try emitTryFunctionExit(state, call, errorValue)
    ..
    try state.output.appendBorrowed("try_success_")
    try state.output.appendUint(branchId)
    try state.output.appendBorrowed(":\n")
    buffer := [20]u8
    digits := try strconv.formatUintInto(branchId, slices.fromPtr(addrof buffer[0], 20))
    state.currentBlock = try strings.concat("try_success_", digits)
..

emitTryFunctionExit(state LoweringState*, call nt.Expr*, errorValue ErrorOperand) !void:
    activeDefers := state.deferFrame
    snapshot := activeDefers
    loop snapshot != none:
        snapshot.savedCount = snapshot.activeCount
        snapshot = snapshot.parent
    ..
    try emitDefersUntil(state, none, true)
    if state.tracePushSymbol.countBytes() != 0:
        tracedError := try appendTracePush(state, errorValue, try expressionSourcePosition(call))
        try emitTryErrorReturn(state, ErrorOperand(text="", valueId=tracedError, isValue=true))
    else:
        try emitTryErrorReturn(state, errorValue)
    ..
    snapshot = activeDefers
    loop snapshot != none:
        snapshot.activeCount = snapshot.savedCount
        snapshot = snapshot.parent
    ..
    state.deferFrame = activeDefers
..

emitDestructureCall(state LoweringState*, call nt.Expr*, errorSlot str, endLabel str) !$str:
    target := DestructureErrorTarget(errorSlot=errorSlot, endLabel=endLabel)
    previousTarget := state.destructureErrorTarget
    state.destructureErrorTarget = addrof target
    state.tryContextDepth = state.tryContextDepth + 1
    defer:
        state.tryContextDepth = state.tryContextDepth - 1
        state.destructureErrorTarget = previousTarget
    ..
    ret try emitExpr(state, call)
..

emitExplicitTry(state LoweringState*, call nt.Expr*, resultDestination str) !$str:
    previousTarget := state.destructureErrorTarget
    state.destructureErrorTarget = none
    defer state.destructureErrorTarget = previousTarget
    ret try emitTry(state, call, resultDestination)
..

emitTry(state LoweringState*, call nt.Expr*, resultDestination str) !$str:
    callType := try expressionType(call)
    if not isThrowingType(callType):
        throw "try expression does not wrap a throwing call"
    ..
    if resultDestination.countBytes() > 0:
        ret try emitTryWithDestination(state, call, callType, resultDestination, "", true)
    ..
    if try usesThrowingStructOutPointer(callType) && canTryDirectOutPointerCall(call):
        payloadType := try typeName(try throwingValueType(callType))
        defer payloadType.free()
        slot := try allocateCallResultSlot(state, payloadType)
        defer slot.free()
        ret try emitTryWithDestination(state, call, callType, slot, payloadType, false)
    ..
    ret try emitTryWithDestination(state, call, callType, "", "", false)
..

emitTryWithDestination(state LoweringState*, call nt.Expr*, callType nt.Type*, destination str, payloadType str, forwardResult bool) !$str:
    state.tryContextDepth = state.tryContextDepth + 1
    callValue $str, callError error = emitTryCall(state, call, destination, forwardResult)
    state.tryContextDepth = state.tryContextDepth - 1
    if callError.nok():
        throw callError
    ..
    defer callValue.free()
    if destination.countBytes() > 0:
        try emitTryBranch(state, call, ErrorOperand(text=callValue, valueId=0, isValue=false))
        if forwardResult:
            ret ""
        ..
        resultId := state.nextValue
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendUint(resultId)
        try state.output.appendBorrowed(" = load ")
        try state.output.appendCopy(payloadType)
        try state.output.appendBorrowed(", ptr ")
        try state.output.appendCopy(destination)
        try state.output.appendBorrowed("\n")
        ret try ownedValueOperand(resultId)
    ..
    aggregateType := try typeName(callType)
    defer aggregateType.free()
    errorValueId := state.nextValue
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendUint(errorValueId)
    try state.output.appendBorrowed(" = extractvalue ")
    try state.output.appendCopy(aggregateType)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(callValue)
    try state.output.appendBorrowed(", 0\n")
    try emitTryBranch(state, call, ErrorOperand(text="", valueId=errorValueId, isValue=true))
    if try isVoidType(try throwingValueType(callType)):
        ret ""
    ..
    resultId := state.nextValue
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendUint(resultId)
    try state.output.appendBorrowed(" = extractvalue ")
    try state.output.appendCopy(aggregateType)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(callValue)
    try state.output.appendBorrowed(", 1\n")
    ret try ownedValueOperand(resultId)
..

emitThrow(state LoweringState*, expression nt.Expr*, position org.FilePos) !void:
    if not isThrowingType(state.returnType):
        throw "throw escaped semantic checking in a non-throwing function"
    ..
    thrown := try emitExpr(state, expression)
    defer thrown.free()
    thrownType := try expressionType(expression)
    loweredThrownType := try typeName(thrownType)
    defer loweredThrownType.free()
    if strings.compare(loweredThrownType, "%type.error"):
        try emitThrowReturn(state, ErrorOperand(text=thrown, valueId=0, isValue=false), position)
        ret
    ..
    if not strings.compare(loweredThrownType, "%type.str"):
        throw "throw requires an error or string value"
    ..
    messagePointerId := state.nextValue
    state.nextValue = state.nextValue + 1
    messageLengthId := state.nextValue
    state.nextValue = state.nextValue + 1
    tooLongId := state.nextValue
    state.nextValue = state.nextValue + 1
    clampedLengthId := state.nextValue
    state.nextValue = state.nextValue + 1
    shortLengthId := state.nextValue
    state.nextValue = state.nextValue + 1
    messageId := state.nextValue
    state.nextValue = state.nextValue + 1
    codeId := state.nextValue
    state.nextValue = state.nextValue + 1
    traceId := state.nextValue
    state.nextValue = state.nextValue + 1
    lengthFieldId := state.nextValue
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendUint(messagePointerId)
    try state.output.appendBorrowed(" = extractvalue %type.str ")
    try state.output.appendCopy(thrown)
    try state.output.appendBorrowed(", 0\n  %v")
    try state.output.appendUint(messageLengthId)
    try state.output.appendBorrowed(" = extractvalue %type.str ")
    try state.output.appendCopy(thrown)
    try state.output.appendBorrowed(", 1\n  %v")
    try state.output.appendUint(tooLongId)
    try state.output.appendBorrowed(" = icmp ugt i64 %v")
    try state.output.appendUint(messageLengthId)
    try state.output.appendBorrowed(", 65535\n  %v")
    try state.output.appendUint(clampedLengthId)
    try state.output.appendBorrowed(" = select i1 %v")
    try state.output.appendUint(tooLongId)
    try state.output.appendBorrowed(", i64 65535, i64 %v")
    try state.output.appendUint(messageLengthId)
    try state.output.appendBorrowed("\n  %v")
    try state.output.appendUint(shortLengthId)
    try state.output.appendBorrowed(" = trunc i64 %v")
    try state.output.appendUint(clampedLengthId)
    try state.output.appendBorrowed(" to i16\n  %v")
    try state.output.appendUint(messageId)
    try state.output.appendBorrowed(" = insertvalue %type.error zeroinitializer, ptr %v")
    try state.output.appendUint(messagePointerId)
    try state.output.appendBorrowed(", 0\n  %v")
    try state.output.appendUint(codeId)
    try state.output.appendBorrowed(" = insertvalue %type.error %v")
    try state.output.appendUint(messageId)
    try state.output.appendBorrowed(", i32 1, 1\n  %v")
    try state.output.appendUint(traceId)
    try state.output.appendBorrowed(" = insertvalue %type.error %v")
    try state.output.appendUint(codeId)
    try state.output.appendBorrowed(", i16 0, 2\n  %v")
    try state.output.appendUint(lengthFieldId)
    try state.output.appendBorrowed(" = insertvalue %type.error %v")
    try state.output.appendUint(traceId)
    try state.output.appendBorrowed(", i16 %v")
    try state.output.appendUint(shortLengthId)
    try state.output.appendBorrowed(", 3\n")
    try emitThrowReturn(state, ErrorOperand(text="", valueId=lengthFieldId, isValue=true), position)
..

emitThrowReturn(state LoweringState*, errorValue ErrorOperand, position org.FilePos) !void:
    if state.tracePushSymbol.countBytes() != 0:
        tracedError := try appendTracePush(state, errorValue, position)
        try emitDefersUntil(state, none, true)
        try emitTryErrorReturn(state, ErrorOperand(text="", valueId=tracedError, isValue=true))
    else:
        try emitDefersUntil(state, none, true)
        try emitTryErrorReturn(state, errorValue)
    ..
..

emitLogicalBinary(state LoweringState*, operation u8, leftExpr nt.Expr*, rightExpr nt.Expr*) !$str:
    left := try emitExpr(state, leftExpr)
    defer left.free()
    leftBlock := try strings.copy(state.currentBlock)
    defer leftBlock.free()
    id := try strconv.formatUint(state.nextBlock)
    defer id.free()
    state.nextBlock = state.nextBlock + 1
    rhsLabel := try strings.concat("logic_rhs_", id)
    defer rhsLabel.free()
    endLabel := try strings.concat("logic_end_", id)
    defer endLabel.free()
    try state.output.appendBorrowed("  br i1 ")
    try state.output.appendCopy(left)
    if operation == tokens.KwType.ANDAND:
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(rhsLabel)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(endLabel)
    else:
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(rhsLabel)
    ..
    try state.output.appendBorrowed("\n")
    try state.output.appendCopy(rhsLabel)
    try state.output.appendBorrowed(":\n")
    try setCurrentBlock(state, rhsLabel)
    right := try emitExpr(state, rightExpr)
    defer right.free()
    rightBlock := try strings.copy(state.currentBlock)
    defer rightBlock.free()
    try state.output.appendBorrowed("  br label %")
    try state.output.appendCopy(endLabel)
    try state.output.appendBorrowed("\n")
    try state.output.appendCopy(endLabel)
    try state.output.appendBorrowed(":\n")
    try setCurrentBlock(state, endLabel)
    resultId := try strconv.formatUint(state.nextValue)
    defer resultId.free()
    state.nextValue = state.nextValue + 1
    shortValue str
    if operation == tokens.KwType.ANDAND:
        shortValue = "false"
    else:
        shortValue = "true"
    ..
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(resultId)
    try state.output.appendBorrowed(" = phi i1 [ ")
    try state.output.appendCopy(shortValue)
    try state.output.appendBorrowed(", %")
    try state.output.appendCopy(leftBlock)
    try state.output.appendBorrowed(" ], [ ")
    try state.output.appendCopy(right)
    try state.output.appendBorrowed(", %")
    try state.output.appendCopy(rightBlock)
    try state.output.appendBorrowed(" ]\n")
    ret try strings.concat("%v", resultId)
..

emitProtoEquality(state LoweringState*, prototypeType nt.Type*, left str, right str, negate bool) !$str:
    lowered := try typeName(prototypeType)
    defer lowered.free()
    comparison0Id u64 = 0
    comparison1Id u64 = 0
    for protoFieldIndex u64 = 0 to 2:
        leftId := try strconv.formatUint(state.nextValue)
        defer leftId.free()
        state.nextValue = state.nextValue + 1
        rightId := try strconv.formatUint(state.nextValue)
        defer rightId.free()
        state.nextValue = state.nextValue + 1
        compareValueId := state.nextValue
        state.nextValue = state.nextValue + 1
        index := try strconv.formatUint(protoFieldIndex)
        defer index.free()
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(leftId)
        try state.output.appendBorrowed(" = extractvalue ")
        try state.output.appendCopy(lowered)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(left)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(index)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendCopy(rightId)
        try state.output.appendBorrowed(" = extractvalue ")
        try state.output.appendCopy(lowered)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(right)
        try state.output.appendBorrowed(", ")
        try state.output.appendCopy(index)
        try state.output.appendBorrowed("\n  %v")
        try state.output.appendUint(compareValueId)
        if protoFieldIndex == 0:
            try state.output.appendBorrowed(" = call i1 @")
            try state.output.appendOwned(try declarationLinkName(try coreRuntimeFunction("samePrototypeVTable")))
            try state.output.appendBorrowed("(ptr %v")
            try state.output.appendCopy(leftId)
            try state.output.appendBorrowed(", ptr %v")
            try state.output.appendCopy(rightId)
            try state.output.appendBorrowed(")\n")
            comparison0Id = compareValueId
        else:
            try state.output.appendBorrowed(" = icmp eq ptr %v")
            try state.output.appendCopy(leftId)
            try state.output.appendBorrowed(", %v")
            try state.output.appendCopy(rightId)
            try state.output.appendBorrowed("\n")
            comparison1Id = compareValueId
        ..
    ..
    combinedId := try strconv.formatUint(state.nextValue)
    defer combinedId.free()
    state.nextValue = state.nextValue + 1
    comparison0Number := try strconv.formatUint(comparison0Id)
    defer comparison0Number.free()
    comparison0 := try strings.concat("%v", comparison0Number)
    defer comparison0.free()
    comparison1Number := try strconv.formatUint(comparison1Id)
    defer comparison1Number.free()
    comparison1 := try strings.concat("%v", comparison1Number)
    defer comparison1.free()
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(combinedId)
    try state.output.appendBorrowed(" = and i1 ")
    try state.output.appendCopy(comparison0)
    try state.output.appendBorrowed(", ")
    try state.output.appendCopy(comparison1)
    try state.output.appendBorrowed("\n")
    if negate:
        negatedId := try strconv.formatUint(state.nextValue)
        defer negatedId.free()
        state.nextValue = state.nextValue + 1
        try state.output.appendBorrowed("  %v")
        try state.output.appendCopy(negatedId)
        try state.output.appendBorrowed(" = xor i1 %v")
        try state.output.appendCopy(combinedId)
        try state.output.appendBorrowed(", true\n")
        ret try strings.concat("%v", negatedId)
    ..
    ret try strings.concat("%v", combinedId)
..

emitBinary(state LoweringState*, result nt.Type*, operation u8, leftExpr nt.Expr*, rightExpr nt.Expr*, protoEquality bool, stringEquality bool, floatingPoint bool, unsignedOperation bool) !$str:
    if operation == tokens.KwType.ANDAND || operation == tokens.KwType.OROR:
        ret try emitLogicalBinary(state, operation, leftExpr, rightExpr)
    ..
    left := try emitExpr(state, leftExpr)
    defer left.free()
    right := try emitExpr(state, rightExpr)
    defer right.free()
    if operation == tokens.KwType.CMP_EQ || operation == tokens.KwType.CMP_NEQ:
        if stringEquality:
            leftDataId := try strconv.formatUint(state.nextValue)
            defer leftDataId.free()
            state.nextValue = state.nextValue + 1
            leftLengthId := try strconv.formatUint(state.nextValue)
            defer leftLengthId.free()
            state.nextValue = state.nextValue + 1
            rightDataId := try strconv.formatUint(state.nextValue)
            defer rightDataId.free()
            state.nextValue = state.nextValue + 1
            rightLengthId := try strconv.formatUint(state.nextValue)
            defer rightLengthId.free()
            state.nextValue = state.nextValue + 1
            bytesId := try strconv.formatUint(state.nextValue)
            defer bytesId.free()
            state.nextValue = state.nextValue + 1
            lengthId := try strconv.formatUint(state.nextValue)
            defer lengthId.free()
            state.nextValue = state.nextValue + 1
            nonEmptyId := try strconv.formatUint(state.nextValue)
            defer nonEmptyId.free()
            state.nextValue = state.nextValue + 1
            bytesEqualId := try strconv.formatUint(state.nextValue)
            defer bytesEqualId.free()
            state.nextValue = state.nextValue + 1
            branchId := try strconv.formatUint(state.nextBlock)
            defer branchId.free()
            state.nextBlock = state.nextBlock + 1
            lengthEqualLabel := try strings.concat("string_compare_length_equal_", branchId)
            defer lengthEqualLabel.free()
            bytesLabel := try strings.concat("string_compare_bytes_", branchId)
            defer bytesLabel.free()
            emptyLabel := try strings.concat("string_compare_empty_", branchId)
            defer emptyLabel.free()
            mismatchLabel := try strings.concat("string_compare_mismatch_", branchId)
            defer mismatchLabel.free()
            endLabel := try strings.concat("string_compare_end_", branchId)
            defer endLabel.free()
            equalId := try strconv.formatUint(state.nextValue)
            defer equalId.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(leftDataId)
            try state.output.appendBorrowed(" = extractvalue %type.str ")
            try state.output.appendCopy(left)
            try state.output.appendBorrowed(", 0\n  %v")
            try state.output.appendCopy(leftLengthId)
            try state.output.appendBorrowed(" = extractvalue %type.str ")
            try state.output.appendCopy(left)
            try state.output.appendBorrowed(", 1\n  %v")
            try state.output.appendCopy(rightDataId)
            try state.output.appendBorrowed(" = extractvalue %type.str ")
            try state.output.appendCopy(right)
            try state.output.appendBorrowed(", 0\n  %v")
            try state.output.appendCopy(rightLengthId)
            try state.output.appendBorrowed(" = extractvalue %type.str ")
            try state.output.appendCopy(right)
            try state.output.appendBorrowed(", 1\n  %v")
            try state.output.appendCopy(lengthId)
            try state.output.appendBorrowed(" = icmp eq i64 %v")
            try state.output.appendCopy(leftLengthId)
            try state.output.appendBorrowed(", %v")
            try state.output.appendCopy(rightLengthId)
            try state.output.appendBorrowed("\n  br i1 %v")
            try state.output.appendCopy(lengthId)
            try state.output.appendBorrowed(", label %")
            try state.output.appendCopy(lengthEqualLabel)
            try state.output.appendBorrowed(", label %")
            try state.output.appendCopy(mismatchLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(lengthEqualLabel)
            try state.output.appendBorrowed(":\n  %v")
            try state.output.appendCopy(nonEmptyId)
            try state.output.appendBorrowed(" = icmp ne i64 %v")
            try state.output.appendCopy(leftLengthId)
            try state.output.appendBorrowed(", 0\n  br i1 %v")
            try state.output.appendCopy(nonEmptyId)
            try state.output.appendBorrowed(", label %")
            try state.output.appendCopy(bytesLabel)
            try state.output.appendBorrowed(", label %")
            try state.output.appendCopy(emptyLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(bytesLabel)
            try state.output.appendBorrowed(":\n  %v")
            try state.output.appendCopy(bytesId)
            try state.output.appendBorrowed(" = call i32 @memcmp(ptr %v")
            try state.output.appendCopy(leftDataId)
            try state.output.appendBorrowed(", ptr %v")
            try state.output.appendCopy(rightDataId)
            try state.output.appendBorrowed(", i64 %v")
            try state.output.appendCopy(leftLengthId)
            try state.output.appendBorrowed(")\n  %v")
            try state.output.appendCopy(bytesEqualId)
            try state.output.appendBorrowed(" = icmp eq i32 %v")
            try state.output.appendCopy(bytesId)
            try state.output.appendBorrowed(", 0\n  br label %")
            try state.output.appendCopy(endLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(emptyLabel)
            try state.output.appendBorrowed(":\n  br label %")
            try state.output.appendCopy(endLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(mismatchLabel)
            try state.output.appendBorrowed(":\n  br label %")
            try state.output.appendCopy(endLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(endLabel)
            try state.output.appendBorrowed(":\n  %v")
            try state.output.appendCopy(equalId)
            try state.output.appendBorrowed(" = phi i1 [ %v")
            try state.output.appendCopy(bytesEqualId)
            try state.output.appendBorrowed(", %")
            try state.output.appendCopy(bytesLabel)
            try state.output.appendBorrowed(" ], [ true, %")
            try state.output.appendCopy(emptyLabel)
            try state.output.appendBorrowed(" ], [ false, %")
            try state.output.appendCopy(mismatchLabel)
            try state.output.appendBorrowed(" ]\n")
            try setCurrentBlock(state, endLabel)
            if operation == tokens.KwType.CMP_NEQ:
                id := try strconv.formatUint(state.nextValue)
                defer id.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(id)
                try state.output.appendBorrowed(" = xor i1 %v")
                try state.output.appendCopy(equalId)
                try state.output.appendBorrowed(", true\n")
                ret try strings.concat("%v", id)
            ..
            ret try strings.concat("%v", equalId)
        ..
    ..
    if protoEquality:
        ret try emitProtoEquality(state, try expressionType(leftExpr), left, right, operation == tokens.KwType.CMP_NEQ)
    ..
    resultType := try typeName(result)
    defer resultType.free()
    leftType := try expressionType(leftExpr)
    opcode str
    comparison := operation == tokens.KwType.CMP_EQ || operation == tokens.KwType.CMP_NEQ || operation == tokens.KwType.CMP_LT || operation == tokens.KwType.CMP_LTEQ || operation == tokens.KwType.CMP_GT || operation == tokens.KwType.CMP_GTEQ
    operandNodeType := leftType
    if not comparison:
        operandNodeType = result
    ..
    operandType := try typeName(operandNodeType)
    defer operandType.free()
    leftSourceType := try expressionType(leftExpr)
    rightSourceType := try expressionType(rightExpr)
    leftValue := try coerceIntegerValue(state, left, leftSourceType, operandNodeType)
    defer leftValue.free()
    rightValue := try coerceIntegerValue(state, right, rightSourceType, operandNodeType)
    defer rightValue.free()
    if floatingPoint:
        if operation == tokens.KwType.PLUS: opcode = "fadd"
        elif operation == tokens.KwType.MINUS: opcode = "fsub"
        elif operation == tokens.KwType.ASTERIX: opcode = "fmul"
        elif operation == tokens.KwType.SLASH: opcode = "fdiv"
        elif operation == tokens.KwType.PERCENT: opcode = "frem"
        elif operation == tokens.KwType.CMP_EQ: opcode = "fcmp oeq"
        elif operation == tokens.KwType.CMP_NEQ: opcode = "fcmp one"
        elif operation == tokens.KwType.CMP_LT: opcode = "fcmp olt"
        elif operation == tokens.KwType.CMP_LTEQ: opcode = "fcmp ole"
        elif operation == tokens.KwType.CMP_GT: opcode = "fcmp ogt"
        elif operation == tokens.KwType.CMP_GTEQ: opcode = "fcmp oge"
        else: throw "unsupported floating-point operator in LLVM lowering"
        ..
    elif operation == tokens.KwType.PLUS: opcode = "add"
    elif operation == tokens.KwType.MINUS: opcode = "sub"
    elif operation == tokens.KwType.ASTERIX: opcode = "mul"
    elif operation == tokens.KwType.SLASH:
        if unsignedOperation:
            opcode = "udiv"
        else:
            opcode = "sdiv"
        ..
    elif operation == tokens.KwType.PERCENT:
        if unsignedOperation:
            opcode = "urem"
        else:
            opcode = "srem"
        ..
    elif operation == tokens.KwType.AMPERSAND: opcode = "and"
    elif operation == tokens.KwType.PIPE: opcode = "or"
    elif operation == tokens.KwType.CARET: opcode = "xor"
    elif operation == tokens.KwType.SHIFT_L: opcode = "shl"
    elif operation == tokens.KwType.SHIFT_R:
        if unsignedOperation:
            opcode = "lshr"
        else:
            opcode = "ashr"
        ..
    elif operation == tokens.KwType.CMP_EQ: opcode = "icmp eq"
    elif operation == tokens.KwType.CMP_NEQ: opcode = "icmp ne"
    elif operation == tokens.KwType.CMP_LT:
        if unsignedOperation:
            opcode = "icmp ult"
        else:
            opcode = "icmp slt"
        ..
    elif operation == tokens.KwType.CMP_LTEQ:
        if unsignedOperation:
            opcode = "icmp ule"
        else:
            opcode = "icmp sle"
        ..
    elif operation == tokens.KwType.CMP_GT:
        if unsignedOperation:
            opcode = "icmp ugt"
        else:
            opcode = "icmp sgt"
        ..
    elif operation == tokens.KwType.CMP_GTEQ:
        if unsignedOperation:
            opcode = "icmp uge"
        else:
            opcode = "icmp sge"
        ..
    else:
        throw "unsupported binary operator in LLVM lowering"
    ..
    id := try strconv.formatUint(state.nextValue)
    defer id.free()
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(id)
    try state.output.appendBorrowed(" = ")
    try state.output.appendCopy(opcode)
    try state.output.appendBorrowed(" ")
    if comparison:
        try state.output.appendCopy(operandType)
    else:
        try state.output.appendCopy(resultType)
    ..
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(leftValue)
    try state.output.appendBorrowed(", ")
    try state.output.appendCopy(rightValue)
    try state.output.appendBorrowed("\n")
    ret try strings.concat("%v", id)
..

integerWidth(type nt.Type*) !u64:
    name := try typeName(type)
    defer name.free()
    ret integerWidthName(name)
..

integerWidthName(name str) u64:
    if strings.compare(name, "i1"): ret 1 ..
    if strings.compare(name, "i8"): ret 8 ..
    if strings.compare(name, "i16"): ret 16 ..
    if strings.compare(name, "i32"): ret 32 ..
    if strings.compare(name, "i64"): ret 64 ..
    if strings.compare(name, "i128"): ret 128 ..
    ret 0
..

floatWidthName(name str) u64:
    if strings.compare(name, "half"): ret 16 ..
    if strings.compare(name, "float"): ret 32 ..
    if strings.compare(name, "double"): ret 64 ..
    if strings.compare(name, "fp128"): ret 128 ..
    ret 0
..

# An empty result means the existing operand can be reused.
convertCallArgument(state LoweringState*, value str, source nt.Type*, target nt.Type*, callType nt.Type**) !$str:
    sourceInteger := checker.isIntegerType(source)
    targetInteger := checker.isIntegerType(target)
    sourceFloat := checker.isFloatType(source)
    targetFloat := checker.isFloatType(target)
    if (sourceInteger == false && sourceFloat == false) || (targetInteger == false && targetFloat == false):
        ret ""
    ..
    unsafe: *callType = target ..
    if sourceInteger && targetInteger:
        ret try convertIntegerValue(state, value, source, target)
    ..
    sourceName := try loweredTypeName(state, source)
    defer sourceName.free()
    targetName := try loweredTypeName(state, target)
    defer targetName.free()
    sourceWidth := integerWidthName(sourceName)
    if sourceFloat:
        sourceWidth = floatWidthName(sourceName)
    ..
    targetWidth := integerWidthName(targetName)
    if targetFloat:
        targetWidth = floatWidthName(targetName)
    ..
    if sourceWidth == 0 || targetWidth == 0:
        ret ""
    ..
    opcode str
    if sourceInteger && targetFloat:
        opcode = "sitofp"
        if checker.isUnsignedType(source): opcode = "uitofp" ..
    elif sourceFloat && targetInteger:
        opcode = "fptosi"
        if checker.isUnsignedType(target): opcode = "fptoui" ..
    elif sourceFloat && targetFloat:
        if sourceWidth < targetWidth:
            opcode = "fpext"
        elif sourceWidth > targetWidth:
            opcode = "fptrunc"
        else:
            ret ""
        ..
    else:
        ret ""
    ..
    ret try emitConversion(state, opcode, sourceName, value, targetName)
..

emitConversion(state LoweringState*, opcode str, sourceName str, value str, targetName str) !$str:
    id := state.nextValue
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendUint(id)
    try state.output.appendBorrowed(" = ")
    try state.output.appendBorrowed(opcode)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(sourceName)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(value)
    try state.output.appendBorrowed(" to ")
    try state.output.appendCopy(targetName)
    try state.output.appendBorrowed("\n")
    ret try ownedValueOperand(id)
..

convertIntegerValue(state LoweringState*, value str, source nt.Type*, target nt.Type*) !$str:
    if not checker.isIntegerType(source) || not checker.isIntegerType(target):
        ret ""
    ..
    sourceName := try loweredTypeName(state, source)
    defer sourceName.free()
    targetName := try loweredTypeName(state, target)
    defer targetName.free()
    sourceWidth := integerWidthName(sourceName)
    targetWidth := integerWidthName(targetName)
    if sourceWidth == 0 || targetWidth == 0 || sourceWidth == targetWidth:
        ret ""
    ..
    opcode str
    if sourceWidth > targetWidth:
        opcode = "trunc"
    elif checker.isUnsignedType(source):
        opcode = "zext"
    else:
        opcode = "sext"
    ..
    ret try emitConversion(state, opcode, sourceName, value, targetName)
..

coerceIntegerValue(state LoweringState*, value str, source nt.Type*, target nt.Type*) !$str:
    converted := try convertIntegerValue(state, value, source, target)
    if converted.countBytes() != 0:
        ret move converted
    ..
    converted.free()
    ret try strings.copy(value)
..

normalizeGepIndex(state LoweringState*, value str, source nt.Type*) !$str:
    sourceType := try loweredTypeName(state, source)
    defer sourceType.free()
    width := integerWidthName(sourceType)
    if width == 0:
        throw "LLVM subscript index is not an integer"
    ..
    if width >= 64:
        ret try strings.copy(value)
    ..
    operation := "sext"
    if checker.isUnsignedType(source):
        operation = "zext"
    ..
    id := try strconv.formatUint(state.nextValue)
    defer id.free()
    state.nextValue = state.nextValue + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(id)
    try state.output.appendBorrowed(" = ")
    try state.output.appendCopy(operation)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(sourceType)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(value)
    try state.output.appendBorrowed(" to i64\n")
    ret try strings.concat("%v", id)
..

lowerReturnValue(state LoweringState*, expression nt.Expr*) !$str:
    if expression == none:
        ret try strings.alloc(0)
    ..
    if try canForwardThrowingStructReturn(state, expression):
        forwarded := try emitExplicitTry(state, forwardedTryCall(expression), "%result.out")
        forwarded.free()
        ret try strings.alloc(0)
    ..
    value := try emitExpr(state, expression)
    targetType := state.returnType
    if isThrowingType(state.returnType):
        innerType nt.Type*, innerError error = throwingValueType(state.returnType)
        if innerError.nok():
            value.free()
            throw innerError
        ..
        targetType = innerType
    ..
    sourceType nt.Type*, expressionTypeError error = expressionType(expression)
    if expressionTypeError.nok():
        value.free()
        throw expressionTypeError
    ..
    sourceLlvmType str, sourceTypeError error = typeName(sourceType)
    if sourceTypeError.nok():
        value.free()
        throw sourceTypeError
    ..
    targetLlvmType str, targetTypeError error = typeName(targetType)
    if targetTypeError.nok():
        sourceLlvmType.free()
        value.free()
        throw targetTypeError
    ..
    defer sourceLlvmType.free()
    defer targetLlvmType.free()
    if strings.compare(sourceLlvmType, targetLlvmType):
        ret move value
    ..
    coerced str, conversionError error = coerceIntegerValue(state, value, sourceType, targetType)
    if conversionError.nok():
        value.free()
        throw conversionError
    ..
    value.free()
    ret move coerced
..

emitReturn(state LoweringState*, expression nt.Expr*) !void:
    outPointerReturn := try usesThrowingStructOutPointer(state.returnType)
    forwardedOutPointerReturn := try canForwardThrowingStructReturn(state, expression)
    resultType := try functionReturnType(state.returnType)
    defer resultType.free()
    value := try lowerReturnValue(state, expression)
    defer value.free()
    try emitDefersUntil(state, none, false)
    if isThrowingType(state.returnType):
        if expression == none:
            try state.output.appendBorrowed("  ret ")
            try state.output.appendCopy(resultType)
            try state.output.appendBorrowed(" zeroinitializer\n")
            ret
        ..
        inner := try throwingValueType(state.returnType)
        if try isVoidType(inner):
            try state.output.appendBorrowed("  ret { %type.error } zeroinitializer\n")
        elif outPointerReturn:
            if forwardedOutPointerReturn:
                try state.output.appendBorrowed("  ret %type.error zeroinitializer\n")
            else:
                valueType := try typeName(inner)
                defer valueType.free()
                try state.output.appendBorrowed("  store ")
                try state.output.appendCopy(valueType)
                try state.output.appendBorrowed(" ")
                try state.output.appendCopy(value)
                try state.output.appendBorrowed(", ptr %result.out\n  ret %type.error zeroinitializer\n")
            ..
        else:
            valueType := try typeName(inner)
            defer valueType.free()
            inserted := try strconv.formatUint(state.nextValue)
            defer inserted.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(inserted)
            try state.output.appendBorrowed(" = insertvalue ")
            try state.output.appendCopy(resultType)
            try state.output.appendBorrowed(" zeroinitializer, ")
            try state.output.appendCopy(valueType)
            try state.output.appendBorrowed(" ")
            try state.output.appendCopy(value)
            try state.output.appendBorrowed(", 1\n  ret ")
            try state.output.appendCopy(resultType)
            try state.output.appendBorrowed(" %v")
            try state.output.appendCopy(inserted)
            try state.output.appendBorrowed("\n")
        ..
    elif strings.compare(resultType, "void"):
        try state.output.appendBorrowed("  ret void\n")
    else:
        try state.output.appendBorrowed("  ret ")
        resultValueType := try typeName(state.returnType)
        defer resultValueType.free()
        try state.output.appendCopy(resultValueType)
        try state.output.appendBorrowed(" ")
        try state.output.appendCopy(value)
        try state.output.appendBorrowed("\n")
    ..
..

emitDeferred(state LoweringState*, statement nt.Stmt*, failing bool) !void:
    node := nt.loadStatementNode(statement)
    match addrof node as deferred:
    case nt.Stmt.Defer:
        if deferred.body != none:
            terminated := try emitStatement(state, deferred.body)
            if terminated:
                throw "control transfer from a deferred body is not supported"
            ..
        elif deferred.expr != none:
            result := try emitExpr(state, deferred.expr)
            result.free()
        ..
    case nt.Stmt.OnError:
        if not failing:
            ret
        ..
        if deferred.body != none:
            terminated := try emitStatement(state, deferred.body)
            if terminated:
                throw "control transfer from an onerror body is not supported"
            ..
        elif deferred.expr != none:
            result := try emitExpr(state, deferred.expr)
            result.free()
        ..
    else:
        throw "defer frame contains a non-defer statement"
    ..
..

emitDestructorAt(state LoweringState*, valueType nt.Type*, address str) !void:
    destructor := defaultDestructorForType(valueType, 0)
    if destructor != none:
        try state.output.appendBorrowed("  call void @")
        try state.output.appendOwned(try declarationLinkName(destructor))
        try state.output.appendBorrowed("(")
        if not (try declarationNoContext(destructor)):
            try state.output.appendBorrowed("ptr ")
            try appendContextPointer(state.output, state)
            try state.output.appendBorrowed(", ")
        ..
        try state.output.appendBorrowed("ptr ")
        try state.output.appendCopy(address)
        try state.output.appendBorrowed(")\n")
        ret
    ..

    declaration := try structDeclaration(valueType)
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        typeText := try loweredTypeName(state, valueType)
        defer typeText.free()
        index := kind.fields.count()
        loop index > 0:
            index = index - 1
            field := try kind.fields.get(index)
            match field.kind as member:
            case dclr.DeclKind.Field:
                if not nt.hasBoxedPrototypeField(member.type, 0):
                    continue
                ..
                id := try strconv.formatUint(state.nextValue)
                defer id.free()
                state.nextValue = state.nextValue + 1
                fieldAddress := try strings.concat("%v", id)
                defer fieldAddress.free()
                try state.output.appendBorrowed("  ")
                try state.output.appendCopy(fieldAddress)
                try state.output.appendBorrowed(" = getelementptr ")
                try state.output.appendCopy(typeText)
                try state.output.appendBorrowed(", ptr ")
                try state.output.appendCopy(address)
                try state.output.appendBorrowed(", i32 0, i32 ")
                try state.output.appendUint(index)
                try state.output.appendBorrowed("\n")
                try emitDestructorAt(state, member.type, fieldAddress)
            else:
                throw "checked structure contains a non-field declaration"
            ..
        ..
    else:
        throw "automatic destructor has no implementation"
    ..
..

emitAutomaticDestructor(state LoweringState*, declaration dclr.Decl*) !void:
    if declaration == none:
        throw "automatic destructor action has no owner declaration"
    ..
    id := try strconv.formatUint(declaration.id)
    defer id.free()
    conditionId := try strconv.formatUint(state.nextValue)
    defer conditionId.free()
    state.nextValue = state.nextValue + 1
    callLabel := try strconv.formatUint(state.nextBlock)
    defer callLabel.free()
    state.nextBlock = state.nextBlock + 1
    endLabel := try strconv.formatUint(state.nextBlock)
    defer endLabel.free()
    state.nextBlock = state.nextBlock + 1
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(conditionId)
    try state.output.appendBorrowed(" = load i1, ptr %destructor.live")
    try state.output.appendCopy(id)
    try state.output.appendBorrowed("\n  br i1 %v")
    try state.output.appendCopy(conditionId)
    try state.output.appendBorrowed(", label %destructor.call")
    try state.output.appendCopy(callLabel)
    try state.output.appendBorrowed(", label %destructor.end")
    try state.output.appendCopy(endLabel)
    try state.output.appendBorrowed("\ndestructor.call")
    try state.output.appendCopy(callLabel)
    try state.output.appendBorrowed(":\n  store i1 false, ptr %destructor.live")
    try state.output.appendCopy(id)
    try state.output.appendBorrowed("\n")
    address := try strings.concat("%slot", id)
    defer address.free()
    try emitDestructorAt(state, declarationValueType(declaration), address)
    try state.output.appendBorrowed("  br label %destructor.end")
    try state.output.appendCopy(endLabel)
    try state.output.appendBorrowed("\ndestructor.end")
    try state.output.appendCopy(endLabel)
    try state.output.appendBorrowed(":\n")
    current := try strings.concat("destructor.end", endLabel)
    defer current.free()
    try setCurrentBlock(state, current)
..

emitFrameDefers(state LoweringState*, frame DeferFrame*, failing bool) !void:
    index := frame.activeCount
    loop index > 0:
        index = index - 1
        frame.activeCount = index
        action := try frame.actions.get(index)
        if action.kind == 1:
            try emitAutomaticDestructor(state, action.declaration)
        else:
            try emitDeferred(state, action.statement, failing)
        ..
    ..
    frame.activeCount = 0
..

freeDeferFrame(frame DeferFrame*) void:
    # SAFETY: this stack frame created and exclusively owns its action list;
    # the pointer is discarded when the frame returns to emitBody.
    unsafe:
        frame.actions.free()
    ..
..

emitDefersUntil(state LoweringState*, boundary DeferFrame*, failing bool) !void:
    frame := state.deferFrame
    loop frame != boundary:
        if frame == none:
            throw "defer unwind boundary is not an active lexical scope"
        ..
        try emitFrameDefers(state, frame, failing)
        state.deferFrame = frame.parent
        frame = frame.parent
    ..
..

emitBody(state LoweringState*, statements nt.NodeArray[nt.Stmt*]) !bool:
    parentCounts := try ls.new[DeferCountSnapshot](ctx.alloc, none)
    defer parentCounts.free()
    parentFrame := state.deferFrame
    loop parentFrame != none:
        try parentCounts.pushRight(DeferCountSnapshot(frame=parentFrame, activeCount=parentFrame.activeCount))
        parentFrame = parentFrame.parent
    ..
    frame := DeferFrame(parent=state.deferFrame, actions=try ls.new[CleanupAction](ctx.alloc, none), activeCount=0, savedCount=0)
    defer freeDeferFrame(addrof frame)
    if state.deferFrame == none:
        for i := 0 to state.functionArguments.count():
            argument := try state.functionArguments.get(i)
            if hasAutomaticDestructor(declarationValueType(argument)):
                try frame.actions.pushRight(CleanupAction(kind=1, statement=none, declaration=argument))
                frame.activeCount = frame.activeCount + 1
            ..
        ..
    ..
    for i := 0 to statements.count():
        statement := try statements.get(i)
        node := nt.loadStatementNode(statement)
        match addrof node as candidate:
        case nt.Stmt.Defer:
            try frame.actions.pushRight(CleanupAction(kind=0, statement=statement, declaration=none))
        case nt.Stmt.OnError:
            try frame.actions.pushRight(CleanupAction(kind=0, statement=statement, declaration=none))
        else:
            declaration := statementDestructorDeclaration(statement)
            if declaration != none:
                try frame.actions.pushRight(CleanupAction(kind=1, statement=none, declaration=declaration))
            ..
        ..
    ..
    state.deferFrame = addrof frame
    terminated := false
    for i := 0 to statements.count():
        statement := try statements.get(i)
        node := nt.loadStatementNode(statement)
        match addrof node as candidate:
        case nt.Stmt.Defer:
            frame.activeCount = frame.activeCount + 1
            continue
        case nt.Stmt.OnError:
            frame.activeCount = frame.activeCount + 1
            continue
        else:
            if statementDestructorDeclaration(statement) != none:
                frame.activeCount = frame.activeCount + 1
            ..
            if try emitStatement(state, statement):
                terminated = true
                break
            ..
        ..
    ..
    if not terminated:
        try emitFrameDefers(state, addrof frame, false)
    ..
    state.deferFrame = frame.parent
    for i := 0 to parentCounts.count():
        snapshot := try parentCounts.get(i)
        snapshot.frame.activeCount = snapshot.activeCount
    ..
    ret terminated
..

emitStatement(state LoweringState*, statement nt.Stmt*) !bool:
    match statement as value:
    case nt.Stmt.Body:
        ret try emitBody(state, value.statements)
    case nt.Stmt.Expression:
        expressionNode := nt.loadExpressionNode(value.expr)
        match addrof expressionNode as expressionValue:
        case nt.Expr.Return:
            try emitReturn(state, expressionValue.expr)
            ret true
        case nt.Expr.Throw:
            try emitThrow(state, expressionValue.expr, expressionValue.sourcePos)
            ret true
        case nt.Expr.DirectCall:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
            ret false
        case nt.Expr.VarDef:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
            ret false
        case nt.Expr.VarDefAssign:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
            ret false
        case nt.Expr.Assign:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
            ret false
        case nt.Expr.Binary:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
            ret false
        else:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
            ret false
        ..
    case nt.Stmt.Unsafe:
        if value.body != none:
            ret try emitStatement(state, value.body)
        ..
        if value.expr != none:
            discarded := try emitExpr(state, value.expr)
            discarded.free()
        ..
        ret false
    case nt.Stmt.Bounded:
        ret try emitStatement(state, value.body)
    case nt.Stmt.LLVM:
        try state.output.appendCopy(value.text)
        try state.output.appendBorrowed("\n")
        ret false
    case nt.Stmt.If:
        mergeId := try strconv.formatUint(state.nextBlock)
        defer mergeId.free()
        state.nextBlock = state.nextBlock + 1
        mergeLabel := try strings.concat("if_end_", mergeId)
        defer mergeLabel.free()
        terminated := try emitIfChain(state, value.condition, value.body, value.next, mergeLabel)
        if terminated:
            ret true
        ..
        try state.output.appendCopy(mergeLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, mergeLabel)
        ret false
    case nt.Stmt.Loop:
        loopId := try strconv.formatUint(state.nextBlock)
        defer loopId.free()
        state.nextBlock = state.nextBlock + 1
        headerLabel := try strings.concat("loop_head_", loopId)
        defer headerLabel.free()
        bodyLabel := try strings.concat("loop_body_", loopId)
        defer bodyLabel.free()
        endLabel := try strings.concat("loop_end_", loopId)
        defer endLabel.free()
        try state.output.appendBorrowed("  br label %")
        try state.output.appendCopy(headerLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(headerLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, headerLabel)
        condition := try emitExpr(state, value.condition)
        defer condition.free()
        try state.output.appendBorrowed("  br i1 ")
        try state.output.appendCopy(condition)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(bodyLabel)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed("\n")
        try state.output.appendCopy(bodyLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, bodyLabel)
        oldBreak := state.breakTarget
        oldContinue := state.continueTarget
        oldBoundary := state.loopDeferBoundary
        state.breakTarget = endLabel
        state.continueTarget = headerLabel
        state.loopDeferBoundary = state.deferFrame
        bodyTerminated := try emitStatement(state, value.body)
        state.breakTarget = oldBreak
        state.continueTarget = oldContinue
        state.loopDeferBoundary = oldBoundary
        if not bodyTerminated:
            try state.output.appendBorrowed("  br label %")
            try state.output.appendCopy(headerLabel)
            try state.output.appendBorrowed("\n")
        ..
        try state.output.appendCopy(endLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, endLabel)
        ret false
    case nt.Stmt.ForLoop:
        indexNode := nt.loadExpressionNode(value.index)
        match addrof indexNode as indexValue:
        case nt.Expr.VarDefAssign:
            if indexValue.decl == none:
                throw "for-loop index has no linked declaration"
            ..
            indexType := try typeName(indexValue.type)
            defer indexType.free()
            indexId := try strconv.formatUint(indexValue.decl.id)
            defer indexId.free()
            indexInit := try emitExpr(state, indexValue.assignment)
            defer indexInit.free()
            initType := try expressionType(indexValue.assignment)
            initValue := try coerceIntegerValue(state, indexInit, initType, indexValue.type)
            defer initValue.free()
            try state.output.appendBorrowed("  store ")
            try state.output.appendCopy(indexType)
            try state.output.appendBorrowed(" ")
            try state.output.appendCopy(initValue)
            try state.output.appendBorrowed(", ptr %slot")
            try state.output.appendCopy(indexId)
            try state.output.appendBorrowed("\n")
            loopId := try strconv.formatUint(state.nextBlock)
            defer loopId.free()
            state.nextBlock = state.nextBlock + 1
            headerLabel := try strings.concat("for_head_", loopId)
            defer headerLabel.free()
            bodyLabel := try strings.concat("for_body_", loopId)
            defer bodyLabel.free()
            stepLabel := try strings.concat("for_step_", loopId)
            defer stepLabel.free()
            endLabel := try strings.concat("for_end_", loopId)
            defer endLabel.free()
            try state.output.appendBorrowed("  br label %")
            try state.output.appendCopy(headerLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(headerLabel)
            try state.output.appendBorrowed(":\n")
            try setCurrentBlock(state, headerLabel)
            indexTemp := try strconv.formatUint(state.nextValue)
            defer indexTemp.free()
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(indexTemp)
            try state.output.appendBorrowed(" = load ")
            try state.output.appendCopy(indexType)
            try state.output.appendBorrowed(", ptr %slot")
            try state.output.appendCopy(indexId)
            try state.output.appendBorrowed("\n")
            bound := try emitExpr(state, value.bound)
            defer bound.free()
            boundType := try expressionType(value.bound)
            boundTypeName := try typeName(boundType)
            defer boundTypeName.free()
            if strings.compare(indexType, boundTypeName) == false:
                throw "for-loop index and bound lower to different LLVM types"
            ..
            comparison := try strconv.formatUint(state.nextValue)
            defer comparison.free()
            state.nextValue = state.nextValue + 1
            compareOp := "icmp slt"
            if checker.isUnsignedType(indexValue.type):
                compareOp = "icmp ult"
            ..
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(comparison)
            try state.output.appendBorrowed(" = ")
            try state.output.appendCopy(compareOp)
            try state.output.appendBorrowed(" ")
            try state.output.appendCopy(indexType)
            try state.output.appendBorrowed(" %v")
            try state.output.appendCopy(indexTemp)
            try state.output.appendBorrowed(", ")
            try state.output.appendCopy(bound)
            try state.output.appendBorrowed("\n  br i1 %v")
            try state.output.appendCopy(comparison)
            try state.output.appendBorrowed(", label %")
            try state.output.appendCopy(bodyLabel)
            try state.output.appendBorrowed(", label %")
            try state.output.appendCopy(endLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(bodyLabel)
            try state.output.appendBorrowed(":\n")
            try setCurrentBlock(state, bodyLabel)
            oldBreak := state.breakTarget
            oldContinue := state.continueTarget
            oldBoundary := state.loopDeferBoundary
            state.breakTarget = endLabel
            state.continueTarget = stepLabel
            state.loopDeferBoundary = state.deferFrame
            bodyTerminated := try emitStatement(state, value.body)
            state.breakTarget = oldBreak
            state.continueTarget = oldContinue
            state.loopDeferBoundary = oldBoundary
            if not bodyTerminated:
                try state.output.appendBorrowed("  br label %")
                try state.output.appendCopy(stepLabel)
                try state.output.appendBorrowed("\n")
            ..
            try state.output.appendCopy(stepLabel)
            try state.output.appendBorrowed(":\n")
            try setCurrentBlock(state, stepLabel)
            updated := try strconv.formatUint(state.nextValue)
            defer updated.free()
            one := "1"
            state.nextValue = state.nextValue + 1
            try state.output.appendBorrowed("  %v")
            try state.output.appendCopy(updated)
            try state.output.appendBorrowed(" = add ")
            try state.output.appendCopy(indexType)
            try state.output.appendBorrowed(" %v")
            try state.output.appendCopy(indexTemp)
            try state.output.appendBorrowed(", ")
            try state.output.appendCopy(one)
            try state.output.appendBorrowed("\n  store ")
            try state.output.appendCopy(indexType)
            try state.output.appendBorrowed(" %v")
            try state.output.appendCopy(updated)
            try state.output.appendBorrowed(", ptr %slot")
            try state.output.appendCopy(indexId)
            try state.output.appendBorrowed("\n  br label %")
            try state.output.appendCopy(headerLabel)
            try state.output.appendBorrowed("\n")
            try state.output.appendCopy(endLabel)
            try state.output.appendBorrowed(":\n")
            try setCurrentBlock(state, endLabel)
        else:
            throw "for-loop index is not an initialized local"
        ..
        ret false
    case nt.Stmt.Match:
        ret try emitMatch(state, value)
    case nt.Stmt.Break:
        if strings.compare(state.breakTarget, ""):
            throw "break used outside a lowered loop"
        ..
        try emitDefersUntil(state, state.loopDeferBoundary, false)
        try state.output.appendBorrowed("  br label %")
        try state.output.appendCopy(state.breakTarget)
        try state.output.appendBorrowed("\n")
        ret true
    case nt.Stmt.Continue:
        if strings.compare(state.continueTarget, ""):
            throw "continue used outside a lowered loop"
        ..
        try emitDefersUntil(state, state.loopDeferBoundary, false)
        try state.output.appendBorrowed("  br label %")
        try state.output.appendCopy(state.continueTarget)
        try state.output.appendBorrowed("\n")
        ret true
    case nt.Stmt.Elif:
        mergeId := try strconv.formatUint(state.nextBlock)
        defer mergeId.free()
        state.nextBlock = state.nextBlock + 1
        mergeLabel := try strings.concat("if_end_", mergeId)
        defer mergeLabel.free()
        terminated := try emitIfChain(state, value.condition, value.body, value.next, mergeLabel)
        if terminated:
            ret true
        ..
        try state.output.appendCopy(mergeLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, mergeLabel)
        ret false
    case nt.Stmt.Else:
        ret try emitStatement(state, value.body)
    case nt.Stmt.Defer:
        ret false
    case nt.Stmt.OnError:
        ret false
    else:
        throw "unsupported statement in LLVM lowering"
    ..
..

emitIfChain(state LoweringState*, condition nt.Expr*, body nt.Stmt*, next nt.Stmt*, mergeLabel str) !bool:
    id := try strconv.formatUint(state.nextBlock)
    defer id.free()
    state.nextBlock = state.nextBlock + 1
    thenLabel := try strings.concat("if_then_", id)
    defer thenLabel.free()
    elseLabel := try strings.concat("if_else_", id)
    defer elseLabel.free()
    predicate := try emitExpr(state, condition)
    defer predicate.free()
    predicateType := try expressionType(condition)
    llvmPredicateType := try typeName(predicateType)
    defer llvmPredicateType.free()
    try state.output.appendBorrowed("  br ")
    try state.output.appendCopy(llvmPredicateType)
    try state.output.appendBorrowed(" ")
    try state.output.appendCopy(predicate)
    try state.output.appendBorrowed(", label %")
    try state.output.appendCopy(thenLabel)
    try state.output.appendBorrowed(", label %")
    try state.output.appendCopy(elseLabel)
    try state.output.appendBorrowed("\n")

    try state.output.appendCopy(thenLabel)
    try state.output.appendBorrowed(":\n")
    try setCurrentBlock(state, thenLabel)
    thenTerminated := try emitStatement(state, body)
    if not thenTerminated:
        try state.output.appendBorrowed("  br label %")
        try state.output.appendCopy(mergeLabel)
        try state.output.appendBorrowed("\n")
    ..
    try state.output.appendCopy(elseLabel)
    try state.output.appendBorrowed(":\n")
    try setCurrentBlock(state, elseLabel)
    elseTerminated := false
    if next == none:
        try state.output.appendBorrowed("  br label %")
        try state.output.appendCopy(mergeLabel)
        try state.output.appendBorrowed("\n")
    else:
        nextNode := nt.loadStatementNode(next)
        match addrof nextNode as following:
        case nt.Stmt.Elif:
            elseTerminated = try emitIfChain(state, following.condition, following.body, following.next, mergeLabel)
        case nt.Stmt.Else:
            elseTerminated = try emitStatement(state, following.body)
            if not elseTerminated:
                try state.output.appendBorrowed("  br label %")
                try state.output.appendCopy(mergeLabel)
                try state.output.appendBorrowed("\n")
            ..
        else:
            throw "conditional chain contains an invalid continuation"
        ..
    ..
    ret thenTerminated && elseTerminated
..

emitMatch(state LoweringState*, value nt.Stmt.Match*) !bool:
    matchType := try expressionType(value.expression)
    unionDecl := try structDeclaration(matchType)
    # The scrutinee representation can be a pointer even when a case binding
    # exposes the variant by value, as with an owned union pointer.
    ownerIsPointer := loweredPointerTarget(matchType, 0) != none
    isPointerMatch := value.pointerMode
    unionSymbol := try typeIdentity(unionDecl)
    defer unionSymbol.free()
    unionType := try strings.concat("%", unionSymbol)
    defer unionType.free()
    ownerPointer str
    if ownerIsPointer:
        ownerPointer = try emitExpr(state, value.expression)
    else:
        if try isAssignableExpression(value.expression):
            ownerPointer = try emitLValuePointer(state, value.expression)
        else:
            ownerValue := try emitExpr(state, value.expression)
            defer ownerValue.free()
            ownerLlvmType := try typeName(matchType)
            defer ownerLlvmType.free()
            slot := try strconv.formatUint(state.nextValue)
            defer slot.free()
            state.nextValue = state.nextValue + 1
            try appendEntryAlloca(state, "%tmp.slot", slot, ownerLlvmType, "", "")
            try state.output.appendBorrowed("\n  store ")
            try state.output.appendCopy(ownerLlvmType)
            try state.output.appendBorrowed(" ")
            try state.output.appendCopy(ownerValue)
            try state.output.appendBorrowed(", ptr %tmp.slot")
            try state.output.appendCopy(slot)
            try state.output.appendBorrowed("\n")
            ownerPointer = try strings.concat("%tmp.slot", slot)
        ..
    ..
    defer ownerPointer.free()
    tagPointerId := try strconv.formatUint(state.nextValue)
    defer tagPointerId.free()
    state.nextValue = state.nextValue + 1
    tagId := try strconv.formatUint(state.nextValue)
    defer tagId.free()
    state.nextValue = state.nextValue + 1
    payloadPointerValue := state.nextValue
    payloadPointerId := try strconv.formatUint(state.nextValue)
    defer payloadPointerId.free()
    state.nextValue = state.nextValue + 1
    matchId := try strconv.formatUint(state.nextBlock)
    defer matchId.free()
    state.nextBlock = state.nextBlock + 1
    mergeLabel := try strings.concat("match_end_", matchId)
    defer mergeLabel.free()
    defaultLabel := try strings.concat("match_default_", matchId)
    defer defaultLabel.free()
    try state.output.appendBorrowed("  %v")
    try state.output.appendCopy(tagPointerId)
    try state.output.appendBorrowed(" = getelementptr ")
    try state.output.appendCopy(unionType)
    try state.output.appendBorrowed(", ptr ")
    try state.output.appendCopy(ownerPointer)
    try state.output.appendBorrowed(", i32 0, i32 0\n  %v")
    try state.output.appendCopy(tagId)
    try state.output.appendBorrowed(" = load i32, ptr %v")
    try state.output.appendCopy(tagPointerId)
    try state.output.appendBorrowed("\n  %v")
    try state.output.appendCopy(payloadPointerId)
    try state.output.appendBorrowed(" = getelementptr ")
    try state.output.appendCopy(unionType)
    try state.output.appendBorrowed(", ptr ")
    try state.output.appendCopy(ownerPointer)
    try state.output.appendBorrowed(", i32 0, i32 2\n  switch i32 %v")
    try state.output.appendCopy(tagId)
    try state.output.appendBorrowed(", label %")
    try state.output.appendCopy(defaultLabel)
    try state.output.appendBorrowed(" [\n")
    for i := 0 to value.cases.count():
        item := try value.cases.get(i)
        if item.decl == none:
            throw "match arm has no checked variant declaration"
        ..
        variant := item.decl
        info := try unionVariantInfo(variant)
        armIndex := try strconv.formatUint(i)
        defer armIndex.free()
        casePrefix := try strings.concat("match_case_", matchId)
        defer casePrefix.free()
        caseLabel := try strings.concat(casePrefix, "_")
        defer caseLabel.free()
        fullCaseLabel := try strings.concat(caseLabel, armIndex)
        defer fullCaseLabel.free()
        try state.output.appendBorrowed("    i32 ")
        try state.output.appendUint(info.tag)
        try state.output.appendBorrowed(", label %")
        try state.output.appendCopy(fullCaseLabel)
        try state.output.appendBorrowed("\n")
    ..
    try state.output.appendBorrowed("  ]\n")
    allBranchesTerminated := true
    for i := 0 to value.cases.count():
        item := try value.cases.get(i)
        armIndex := try strconv.formatUint(i)
        defer armIndex.free()
        casePrefix := try strings.concat("match_case_", matchId)
        defer casePrefix.free()
        caseLabel := try strings.concat(casePrefix, "_")
        defer caseLabel.free()
        fullCaseLabel := try strings.concat(caseLabel, armIndex)
        defer fullCaseLabel.free()
        try state.output.appendCopy(fullCaseLabel)
        try state.output.appendBorrowed(":\n")
        try setCurrentBlock(state, fullCaseLabel)
        previousBindings := state.matchBindings
        binding MatchBinding
        if value.bindingDecl != none:
            if isPointerMatch:
                try state.output.appendBorrowed("  store ptr %v")
                try state.output.appendCopy(payloadPointerId)
                try state.output.appendBorrowed(", ptr %slot")
                try state.output.appendUint(value.bindingDecl.id)
                try state.output.appendBorrowed("\n")
            ..
            binding = MatchBinding(
                declaration=value.bindingDecl,
                pointerId=payloadPointerValue,
                pointerKind=1,
                isPointer=isPointerMatch,
                parent=previousBindings,
            )
            state.matchBindings = addrof binding
        ..
        terminated := try emitStatement(state, item.body)
        state.matchBindings = previousBindings
        if not terminated:
            allBranchesTerminated = false
            try state.output.appendBorrowed("  br label %")
            try state.output.appendCopy(mergeLabel)
            try state.output.appendBorrowed("\n")
        ..
    ..
    try state.output.appendCopy(defaultLabel)
    try state.output.appendBorrowed(":\n")
    try setCurrentBlock(state, defaultLabel)
    if value.elseBody != none:
        previousBindings := state.matchBindings
        binding MatchBinding
        if value.bindingDecl != none:
            bindingId := try strconv.formatUint(value.bindingDecl.id)
            defer bindingId.free()
            if ownerIsPointer:
                try state.output.appendBorrowed("  store ptr ")
                try state.output.appendCopy(ownerPointer)
                try state.output.appendBorrowed(", ptr %slot")
                try state.output.appendCopy(bindingId)
                try state.output.appendBorrowed("\n")
            else:
                loadedId := try strconv.formatUint(state.nextValue)
                defer loadedId.free()
                state.nextValue = state.nextValue + 1
                try state.output.appendBorrowed("  %v")
                try state.output.appendCopy(loadedId)
                try state.output.appendBorrowed(" = load ")
                try state.output.appendCopy(unionType)
                try state.output.appendBorrowed(", ptr ")
                try state.output.appendCopy(ownerPointer)
                try state.output.appendBorrowed("\n  store ")
                try state.output.appendCopy(unionType)
                try state.output.appendBorrowed(" %v")
                try state.output.appendCopy(loadedId)
                try state.output.appendBorrowed(", ptr %slot")
                try state.output.appendCopy(bindingId)
                try state.output.appendBorrowed("\n")
            ..
            binding = MatchBinding(
                declaration=value.bindingDecl,
                pointerId=value.bindingDecl.id,
                pointerKind=2,
                isPointer=ownerIsPointer,
                parent=previousBindings,
            )
            state.matchBindings = addrof binding
        ..
        terminated := try emitStatement(state, value.elseBody)
        state.matchBindings = previousBindings
        if not terminated:
            allBranchesTerminated = false
            try state.output.appendBorrowed("  br label %")
            try state.output.appendCopy(mergeLabel)
            try state.output.appendBorrowed("\n")
        ..
    else:
        try state.output.appendBorrowed("  unreachable\n")
    ..
    if allBranchesTerminated:
        ret true
    ..
    try state.output.appendCopy(mergeLabel)
    try state.output.appendBorrowed(":\n")
    try setCurrentBlock(state, mergeLabel)
    ret false
..

appendFunctionSignature(out builder.Builder*, declaration dclr.Decl*, returnType nt.Type*, isDefinition bool) !void:
    resultType := try functionReturnType(returnType)
    defer resultType.free()
    if isDefinition:
        try out.appendBorrowed("define ")
        if declaration.exportName != "":
            if platform.isWindows():
                try out.appendBorrowed("dso_local dllexport ")
            ..
        elif gl.DLL_OUTPUT && not platform.isWindows():
            try out.appendBorrowed("hidden ")
        ..
    else:
        try out.appendBorrowed("declare ")
    ..
    try out.appendCopy(resultType)
    try out.appendBorrowed(" @")
    try out.appendOwned(try declarationLinkName(declaration))
    try out.appendBorrowed("(")
    hasLeadingArgument := false
    if try usesThrowingStructOutPointer(returnType):
        try out.appendBorrowed("ptr")
        if isDefinition:
            try out.appendBorrowed(" %result.out")
        ..
        hasLeadingArgument = true
    ..
    noContext := try declarationNoContext(declaration)
    if not noContext:
        if hasLeadingArgument: try out.appendBorrowed(", ") ..
        try out.appendBorrowed("ptr")
        if isDefinition:
            try out.appendBorrowed(" %ctx.in")
        ..
        hasLeadingArgument = true
    ..
    receiver := try methodReceiver(declaration)
    if receiver != none:
        if hasLeadingArgument:
            try out.appendBorrowed(", ")
        ..
        match receiver.kind as receiverKind:
        case dclr.DeclKind.Argument:
            try appendType(out, receiverKind.type)
        case dclr.DeclKind.Variable:
            try appendType(out, receiverKind.type)
        else:
            throw "method receiver has no value type"
        ..
        if isDefinition:
            try out.appendBorrowed(" %arg")
            try out.appendUint(receiver.id)
        ..
        hasLeadingArgument = true
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        for i := 0 to kind.args.count():
            if hasLeadingArgument:
                try out.appendBorrowed(", ")
            ..
            argument := try kind.args.get(i)
            match argument.kind as argumentKind:
            case dclr.DeclKind.Argument:
                try appendType(out, argumentKind.type)
                if isDefinition:
                    try out.appendBorrowed(" ")
                    try appendArgumentName(out, argument)
                ..
                hasLeadingArgument = true
            else:
                throw "function argument has no argument declaration"
            ..
        ..
    else:
        throw "LLVM function signature requires a function declaration"
    ..
    try out.appendBorrowed(")")
    if isDefinition:
        try out.appendBorrowed(" {\nentry:\n")
    else:
        try out.appendBorrowed("\n")
    ..
..

sourceFunctionName(declaration dclr.Decl*) !str:
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        ret strings.fromPtrNoCopy(strings.toPtr(kind.name), kind.name.countBytes())
    else:
        throw "trace site does not belong to a function"
    ..
..

emitFunction(out builder.Builder*, reflection ReflectionEmission*, declaration dclr.Decl*, returnType nt.Type*, body nt.Stmt*, tracePushSymbol str) !void:
    try appendFunctionSignature(out, declaration, returnType, true)
    entryAllocas := try builder.new()
    defer entryAllocas.free()
    entryInitializers := try builder.new()
    defer entryInitializers.free()
    entryValueInitializers := try builder.new()
    defer entryValueInitializers.free()
    idBuffer := [20]u8
    idScratch := slices.fromPtr(addrof idBuffer[0], 20)
    receiver := try methodReceiver(declaration)
    if receiver != none:
        receiverType nt.Type* = none
        match receiver.kind as receiverKind:
        case dclr.DeclKind.Argument:
            receiverType = receiverKind.type
        case dclr.DeclKind.Variable:
            receiverType = receiverKind.type
        else:
            throw "method receiver has no value type"
        ..
        id := try strconv.formatUintInto(receiver.id, idScratch)
        argumentType := try typeName(receiverType)
        defer argumentType.free()
        try appendAlloca(addrof entryAllocas, "%slot", id, argumentType, "", "")
        try entryValueInitializers.appendBorrowed("  store ")
        try entryValueInitializers.appendCopy(argumentType)
        try entryValueInitializers.appendBorrowed(" %arg")
        try entryValueInitializers.appendCopy(id)
        try entryValueInitializers.appendBorrowed(", ptr %slot")
        try entryValueInitializers.appendCopy(id)
        try entryValueInitializers.appendBorrowed("\n")
    ..
    match declaration.kind as functionKind:
    case dclr.DeclKind.Function:
        for i := 0 to functionKind.args.count():
            argument := try functionKind.args.get(i)
            match argument.kind as argumentKind:
            case dclr.DeclKind.Argument:
                id := try strconv.formatUintInto(argument.id, idScratch)
                argumentType := try typeName(argumentKind.type)
                defer argumentType.free()
                try appendAlloca(addrof entryAllocas, "%slot", id, argumentType, "", "")
                try entryValueInitializers.appendBorrowed("  store ")
                try entryValueInitializers.appendCopy(argumentType)
                try entryValueInitializers.appendBorrowed(" %arg")
                try entryValueInitializers.appendCopy(id)
                try entryValueInitializers.appendBorrowed(", ptr %slot")
                try entryValueInitializers.appendCopy(id)
                try entryValueInitializers.appendBorrowed("\n")
                try appendArgumentDestructorState(addrof entryAllocas, addrof entryInitializers, argument, argumentKind.type)
            else:
                throw "function argument is not an argument declaration"
            ..
        ..
    else:
        throw "function definition has no function declaration"
    ..
    hasContext := not (try declarationNoContext(declaration))
    localContextId := try appendFunctionContextSlot(addrof entryAllocas, addrof entryInitializers, declaration, hasContext)
    traceFunction := ""
    traceNamespaceHash u64 = 0
    if tracePushSymbol.countBytes() != 0:
        traceFunction = try sourceFunctionName(declaration)
        symbolForTrace := try declarationLinkName(declaration)
        defer symbolForTrace.free()
        traceNamespaceHash = hash.string(symbolForTrace)
    ..
    traceGlobals := try builder.new()
    defer traceGlobals.free()
    bodyOutput := try builder.newDirect()
    defer bodyOutput.free()
    state := LoweringState(reflection=reflection, output=addrof bodyOutput, entryAllocas=addrof entryAllocas, entryInitializers=addrof entryInitializers, entryValueInitializers=addrof entryValueInitializers, returnType=returnType, nextValue=0, nextBlock=0, breakTarget="", continueTarget="", deferFrame=none, loopDeferBoundary=none, functionArguments=functionArgumentDeclarations(declaration), hasContext=hasContext, hasLocalContext=localContextId != 0, localContextId=localContextId, currentBlock="entry", matchBindings=none, genericTypeArgs=nt.emptyTypeArray(), genericTypeParams=dclr.emptyDeclArray(), tryContextDepth=0, destructureErrorTarget=none, tracePushSymbol=tracePushSymbol, traceFunction=traceFunction, traceFile=declaration.module.path, traceNamespaceHash=traceNamespaceHash, traceGlobals=addrof traceGlobals, nextTraceSite=0)
    loopSlots := try newLoopSlotList()
    defer loopSlots.free()
    try emitForLoopIndexAllocas(addrof state, body, addrof loopSlots)
    terminated := try emitStatement(addrof state, body)
    if not terminated:
        resultType := try typeName(returnType)
        defer resultType.free()
        if isThrowingType(returnType):
            if try usesThrowingStructOutPointer(returnType):
                try state.output.appendBorrowed("  ret %type.error zeroinitializer\n")
            else:
                try state.output.appendBorrowed("  ret ")
                try state.output.appendCopy(resultType)
                try state.output.appendBorrowed(" zeroinitializer\n")
            ..
        elif strings.compare(resultType, "void"):
            try state.output.appendBorrowed("  ret void\n")
        else:
            symbol := try declarationLinkName(declaration)
            defer symbol.free()
            throw try strings.concat("non-void function body does not end in a lowered return: ", symbol)
        ..
    ..
    try out.appendOwned(try entryAllocas.build())
    try out.appendOwned(try entryInitializers.build())
    try out.appendOwned(try entryValueInitializers.build())
    try out.appendOwned(try bodyOutput.build())
    try out.appendBorrowed("}\n")
    try out.appendOwned(try traceGlobals.build())
..

appendSpecializedSignature(out builder.Builder*, specialization nt.Specialization*, symbol str, isDefinition bool) !void:
    functionType := nt.loadTypeNode(specialization.concreteType)
    match addrof functionType as signature:
    case nt.Type.Function:
        resultType := try functionReturnType(signature.returnType)
        defer resultType.free()
        if isDefinition:
            try out.appendBorrowed("define ")
            if gl.DLL_OUTPUT && not platform.isWindows():
                try out.appendBorrowed("hidden ")
            ..
        else:
            try out.appendBorrowed("declare ")
        ..
        try out.appendCopy(resultType)
        try out.appendBorrowed(" @")
        try out.appendCopy(symbol)
        try out.appendBorrowed("(")
        hasLeadingArgument := false
        if try usesThrowingStructOutPointer(signature.returnType):
            try out.appendBorrowed("ptr")
            if isDefinition:
                try out.appendBorrowed(" %result.out")
            ..
            hasLeadingArgument = true
        ..
        noContext := try declarationNoContext(specialization.template)
        if not noContext:
            if hasLeadingArgument: try out.appendBorrowed(", ") ..
            try out.appendBorrowed("ptr")
            if isDefinition:
                try out.appendBorrowed(" %ctx.in")
            ..
            hasLeadingArgument = true
        ..
        receiver := try methodReceiver(specialization.template)
        if receiver != none:
            if hasLeadingArgument:
                try out.appendBorrowed(", ")
            ..
            match receiver.kind as receiverKind:
            case dclr.DeclKind.Argument:
                try appendType(out, receiverKind.type)
                if isDefinition:
                    try out.appendBorrowed(" %arg")
                    try out.appendUint(receiver.id)
                ..
                hasLeadingArgument = true
            case dclr.DeclKind.Variable:
                try appendType(out, receiverKind.type)
                if isDefinition:
                    try out.appendBorrowed(" %arg")
                    try out.appendUint(receiver.id)
                ..
                hasLeadingArgument = true
            else:
                throw "specialized method receiver has no value type"
            ..
        ..
        for i := 0 to specialization.concreteHeader.fields.count():
            if hasLeadingArgument:
                try out.appendBorrowed(", ")
            ..
            fieldPtr := try specialization.concreteHeader.fields.get(i)
            field := nt.loadExpressionNode(fieldPtr)
            match addrof field as argument:
            case nt.Expr.VarDef:
                try appendType(out, argument.type)
                if isDefinition:
                    if argument.decl == none:
                        throw "specialized argument has no declaration"
                    ..
                    try out.appendBorrowed(" ")
                    try appendArgumentName(out, argument.decl)
                ..
                hasLeadingArgument = true
            else:
                throw "specialized function header has a non-argument field"
            ..
        ..
        try out.appendBorrowed(")")
        if isDefinition:
            try out.appendBorrowed(" {\nentry:\n")
        else:
            try out.appendBorrowed("\n")
        ..
    else:
        throw "function specialization has a non-function concrete type"
    ..
..

emitSpecializedFunction(out builder.Builder*, reflection ReflectionEmission*, specialization nt.Specialization*, tracePushSymbol str) !void:
    if specialization.concreteHeader == none || specialization.concreteBody == none:
        throw "function specialization is missing its checked concrete body"
    ..
    symbol := try specializationSymbol(specialization.template, specialization.typeArgs)
    defer symbol.free()
    try appendSpecializedSignature(out, specialization, symbol, true)
    entryAllocas := try builder.new()
    defer entryAllocas.free()
    entryInitializers := try builder.new()
    defer entryInitializers.free()
    entryValueInitializers := try builder.new()
    defer entryValueInitializers.free()
    receiver := try methodReceiver(specialization.template)
    if receiver != none:
        receiverType nt.Type* = none
        match receiver.kind as receiverKind:
        case dclr.DeclKind.Argument:
            receiverType = receiverKind.type
        case dclr.DeclKind.Variable:
            receiverType = receiverKind.type
        else:
            throw "specialized method receiver has no value type"
        ..
        id := try strconv.formatUint(receiver.id)
        defer id.free()
        lowered := try typeName(receiverType)
        defer lowered.free()
        try appendAlloca(addrof entryAllocas, "%slot", id, lowered, "", "")
        try entryValueInitializers.appendBorrowed("  store ")
        try entryValueInitializers.appendCopy(lowered)
        try entryValueInitializers.appendBorrowed(" %arg")
        try entryValueInitializers.appendCopy(id)
        try entryValueInitializers.appendBorrowed(", ptr %slot")
        try entryValueInitializers.appendCopy(id)
        try entryValueInitializers.appendBorrowed("\n")
    ..
    for i := 0 to specialization.concreteHeader.fields.count():
        fieldPtr := try specialization.concreteHeader.fields.get(i)
        field := nt.loadExpressionNode(fieldPtr)
        match addrof field as argument:
        case nt.Expr.VarDef:
            id := try strconv.formatUint(argument.decl.id)
            defer id.free()
            lowered := try typeName(argument.type)
            defer lowered.free()
            try appendAlloca(addrof entryAllocas, "%slot", id, lowered, "", "")
            try entryValueInitializers.appendBorrowed("  store ")
            try entryValueInitializers.appendCopy(lowered)
            try entryValueInitializers.appendBorrowed(" %arg")
            try entryValueInitializers.appendCopy(id)
            try entryValueInitializers.appendBorrowed(", ptr %slot")
            try entryValueInitializers.appendCopy(id)
            try entryValueInitializers.appendBorrowed("\n")
            try appendArgumentDestructorState(addrof entryAllocas, addrof entryInitializers, argument.decl, argument.type)
        else:
            throw "specialized function argument is not a variable"
        ..
    ..
    traceGlobals := try builder.new()
    defer traceGlobals.free()
    functionType := nt.loadTypeNode(specialization.concreteType)
    match addrof functionType as signature:
    case nt.Type.Function:
        hasContext := not (try declarationNoContext(specialization.template))
        localContextId := try appendFunctionContextSlot(addrof entryAllocas, addrof entryInitializers, specialization.template, hasContext)
        traceFunction := ""
        traceNamespaceHash u64 = 0
        if tracePushSymbol.countBytes() != 0:
            traceFunction = try sourceFunctionName(specialization.template)
            traceNamespaceHash = hash.string(symbol)
        ..
        bodyOutput := try builder.newDirect()
        defer bodyOutput.free()
        state := LoweringState(reflection=reflection, output=addrof bodyOutput, entryAllocas=addrof entryAllocas, entryInitializers=addrof entryInitializers, entryValueInitializers=addrof entryValueInitializers, returnType=signature.returnType, nextValue=0, nextBlock=0, breakTarget="", continueTarget="", deferFrame=none, loopDeferBoundary=none, functionArguments=functionArgumentDeclarations(specialization.template), hasContext=hasContext, hasLocalContext=localContextId != 0, localContextId=localContextId, currentBlock="entry", matchBindings=none, genericTypeArgs=specialization.typeArgs, genericTypeParams=try specializationParameters(specialization), tryContextDepth=0, destructureErrorTarget=none, tracePushSymbol=tracePushSymbol, traceFunction=traceFunction, traceFile=specialization.template.module.path, traceNamespaceHash=traceNamespaceHash, traceGlobals=addrof traceGlobals, nextTraceSite=0)
        loopSlots := try newLoopSlotList()
        defer loopSlots.free()
        try emitForLoopIndexAllocas(addrof state, specialization.concreteBody, addrof loopSlots)
        terminated := try emitStatement(addrof state, specialization.concreteBody)
        if not terminated:
            if try isVoidType(signature.returnType):
                try state.output.appendBorrowed("  ret void\n")
            elif isThrowingType(signature.returnType):
                lowered := try typeName(signature.returnType)
                defer lowered.free()
                if try usesThrowingStructOutPointer(signature.returnType):
                    try state.output.appendBorrowed("  ret %type.error zeroinitializer\n")
                else:
                    try state.output.appendBorrowed("  ret ")
                    try state.output.appendCopy(lowered)
                    try state.output.appendBorrowed(" zeroinitializer\n")
                ..
            else:
                throw "specialized non-void function does not return a value"
            ..
        ..
        try out.appendOwned(try entryAllocas.build())
        try out.appendOwned(try entryInitializers.build())
        try out.appendOwned(try entryValueInitializers.build())
        try out.appendOwned(try bodyOutput.build())
        try out.appendBorrowed("}\n")
    else:
        throw "specialized function has a non-function type"
    ..
    try out.appendOwned(try traceGlobals.build())
..

emitSpecializedStruct(out builder.Builder*, specialization nt.Specialization*) !void:
    if specialization.concreteHeader == none:
        throw "structure specialization is missing its concrete header"
    ..
    try out.appendBorrowed("%")
    try out.appendOwned(try specializationSymbol(specialization.template, specialization.typeArgs))
    try out.appendBorrowed(" = type { ")
    for i := 0 to specialization.concreteHeader.fields.count():
        if i != 0:
            try out.appendBorrowed(", ")
        ..
        fieldPtr := try specialization.concreteHeader.fields.get(i)
        field := nt.loadExpressionNode(fieldPtr)
        match addrof field as member:
        case nt.Expr.VarDef:
            try appendType(out, member.type)
        else:
            throw "specialized structure field is not a variable"
        ..
    ..
    try out.appendBorrowed(" }\n")
..

emitStruct(out builder.Builder*, declaration dclr.Decl*) !void:
    if declaration == none:
        throw "structure has no linked declaration"
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        if kind.name == "prototype" && sameDeclarationIdentity(declaration, try coreRuntimeFunction("prototype")):
            ret
        ..
    else:
    ..
    try emitStructLayout(out, declaration)
..

emitStructLayout(out builder.Builder*, declaration dclr.Decl*) !void:
    try out.appendBorrowed("%")
    try out.appendOwned(try typeIdentity(declaration))
    try out.appendBorrowed(" = type { ")
    match declaration.kind as structure:
    case dclr.DeclKind.Struct:
        for i := 0 to structure.fields.count():
            if i != 0: try out.appendBorrowed(", ") ..
            field := try structure.fields.get(i)
            match field.kind as fieldValue:
            case dclr.DeclKind.Field: try appendType(out, fieldValue.type)
            else: throw "checked structure contains a non-field declaration"
            ..
        ..
    case dclr.DeclKind.UnionVariant:
        for i := 0 to structure.fields.count():
            if i != 0: try out.appendBorrowed(", ") ..
            field := try structure.fields.get(i)
            match field.kind as fieldValue:
            case dclr.DeclKind.Field: try appendType(out, fieldValue.type)
            else: throw "checked union variant contains a non-field declaration"
            ..
        ..
    else:
        throw "LLVM structure definition requires a checked aggregate declaration"
    ..
    try out.appendBorrowed(" }\n")
..

# The prefix contains cleanup followed by the canonical borrowed table.
const PROTO_VTABLE_PREFIX_SLOTS u64 = 2

protoVTableSymbol(implementation dclr.Decl*, prototype dclr.Decl*) !$str:
    implementationName := try symbolName(implementation)
    defer implementationName.free()
    prototypeName := try symbolName(prototype)
    defer prototypeName.free()
    prefix := try strings.concat("magma.vtable.", implementationName)
    defer prefix.free()
    joined := try strings.concat(prefix, ".")
    defer joined.free()
    ret try strings.concat(joined, prototypeName)
..

ownedProtoVTableSymbol(implementation dclr.Decl*, prototype dclr.Decl*) !$str:
    borrowed := try protoVTableSymbol(implementation, prototype)
    defer borrowed.free()
    ret try strings.concat(borrowed, ".owned")
..

emitProtoDropThunk(out builder.Builder*, implementation dclr.Decl*, tableSymbol str) !void:
    release := try coreRuntimeFunction("freePrototypeBox")
    try out.appendBorrowed("define weak_odr void @")
    try out.appendCopy(tableSymbol)
    try out.appendBorrowed(".drop(ptr %ctx.in, ptr %implementation) {\nentry:\n")
    destructor := implementation.defaultDestructorDecl
    match implementation.kind as implementationKind:
    case dclr.DeclKind.Proto:
        destructor = try coreRuntimeFunction("prototype.free")
    else:
    ..
    if destructor != none:
        try out.appendBorrowed("  call void @")
        try out.appendOwned(try declarationLinkName(destructor))
        try out.appendBorrowed("(")
        if not (try declarationNoContext(destructor)):
            try out.appendBorrowed("ptr %ctx.in, ")
        ..
        try out.appendBorrowed("ptr %implementation)\n")
    elif nt.hasBoxedPrototypeField(implementation.declType, 0):
        state LoweringState
        state.output = out
        state.hasContext = true
        try emitDestructorAt(addrof state, implementation.declType, "%implementation")
    ..
    try out.appendBorrowed("  call void @")
    try out.appendOwned(try declarationLinkName(release))
    try out.appendBorrowed("(ptr %ctx.in, ptr %implementation)\n  ret void\n}\n")
..

protoAdapterSymbol(source dclr.Decl*, target dclr.Decl*, methodIndex u64) !$str:
    sourceName := try symbolName(source)
    defer sourceName.free()
    targetName := try symbolName(target)
    defer targetName.free()
    index := try strconv.formatUint(methodIndex)
    defer index.free()
    prefix := try strings.concat("magma.proto.adapter.", sourceName)
    defer prefix.free()
    withTarget := try strings.concat(prefix, ".")
    defer withTarget.free()
    withMethod := try strings.concat(withTarget, targetName)
    defer withMethod.free()
    withIndex := try strings.concat(withMethod, ".")
    defer withIndex.free()
    ret try strings.concat(withIndex, index)
..

emitProtoAdapterThunk(out builder.Builder*, source dclr.Decl*, target dclr.Decl*, targetMethod dclr.Decl*, sourceMethod dclr.Decl*) !void:
    sourceKind := source.kind
    targetKind := targetMethod.kind
    match sourceKind as sourceProto:
    case dclr.DeclKind.Proto:
        match targetKind as method:
        case dclr.DeclKind.Function:
            sourceType := try typeName(source.declType)
            defer sourceType.free()
            outPointerResult := try usesThrowingStructOutPointer(method.returnType)
            resultType := try functionReturnType(method.returnType)
            defer resultType.free()
            sourceCount := PROTO_VTABLE_PREFIX_SLOTS + sourceProto.methods.count()
            sourceCountText := try strconv.formatUint(sourceCount)
            defer sourceCountText.free()
            sourceIndex := try strconv.formatUint(PROTO_VTABLE_PREFIX_SLOTS + sourceMethod.protoMethodIndex)
            defer sourceIndex.free()
            noContext := targetMethod.methodNoContext
            try out.appendBorrowed("define ")
            try out.appendCopy(resultType)
            try out.appendBorrowed(" @")
            try out.appendOwned(try protoAdapterSymbol(source, target, targetMethod.protoMethodIndex))
            try out.appendBorrowed("(")
            hasArg := false
            if outPointerResult:
                try out.appendBorrowed("ptr %result.out")
                hasArg = true
            ..
            if not noContext:
                if hasArg: try out.appendBorrowed(", ") ..
                try out.appendBorrowed("ptr %ctx.in")
                hasArg = true
            ..
            if hasArg: try out.appendBorrowed(", ") ..
            try out.appendBorrowed("ptr %this")
            for i := 0 to method.args.count():
                argument := try method.args.get(i)
                match argument.kind as argumentKind:
                case dclr.DeclKind.Argument:
                    try out.appendBorrowed(", ")
                    try out.appendOwned(try typeName(argumentKind.type))
                    try out.appendBorrowed(" %arg")
                    try out.appendUint(i)
                else:
                    throw "composed prototype method argument is not an argument"
                ..
            ..
            try out.appendBorrowed(") {\nentry:\n  %source.value = load ")
            try out.appendCopy(sourceType)
            try out.appendBorrowed(", ptr %this\n  %source.table = extractvalue ")
            try out.appendCopy(sourceType)
            try out.appendBorrowed(" %source.value, 0\n  %source.slot = getelementptr [")
            try out.appendCopy(sourceCountText)
            try out.appendBorrowed(" x ptr], ptr %source.table, i32 0, i32 ")
            try out.appendCopy(sourceIndex)
            try out.appendBorrowed("\n  %source.fn = load ptr, ptr %source.slot\n  %source.data = extractvalue ")
            try out.appendCopy(sourceType)
            try out.appendBorrowed(" %source.value, 1\n  ")
            isVoid := strings.compare(resultType, "void")
            if not isVoid: try out.appendBorrowed("%result = ") ..
            try out.appendBorrowed("call ")
            try out.appendCopy(resultType)
            try out.appendBorrowed(" %source.fn(")
            callHasArg := false
            if outPointerResult:
                try out.appendBorrowed("ptr %result.out")
                callHasArg = true
            ..
            if not sourceMethod.methodNoContext:
                if callHasArg: try out.appendBorrowed(", ") ..
                try out.appendBorrowed("ptr %ctx.in")
                callHasArg = true
            ..
            if callHasArg: try out.appendBorrowed(", ") ..
            try out.appendBorrowed("ptr %source.data")
            for i := 0 to method.args.count():
                argument := try method.args.get(i)
                match argument.kind as argumentKind:
                case dclr.DeclKind.Argument:
                    try out.appendBorrowed(", ")
                    try out.appendOwned(try typeName(argumentKind.type))
                    try out.appendBorrowed(" %arg")
                    try out.appendUint(i)
                else:
                    throw "composed prototype method argument is not an argument"
                ..
            ..
            try out.appendBorrowed(")\n  ret ")
            if isVoid:
                try out.appendBorrowed("void\n}\n")
            else:
                try out.appendCopy(resultType)
                try out.appendBorrowed(" %result\n}\n")
            ..
        else:
            throw "composed prototype target method is not a function"
        ..
    else:
        throw "composed prototype source is not a prototype"
    ..
..

checkedImplementationMethods(implementation dclr.Decl*, prototype dclr.Decl*) !dclr.DeclArray:
    for i := 0 to implementation.protoImplementations.count():
        record := try implementation.protoImplementations.get(i)
        if sameDeclarationIdentity(record.prototype, prototype):
            ret record.methods
        ..
    ..
    throw "checked prototype implementation method mapping is missing"
..

emitImplementationVTable(out builder.Builder*, implementation dclr.Decl*, prototype dclr.Decl*, definition bool, owned bool) !void:
    prototypeKind := prototype.kind
    match prototypeKind as methods:
    case dclr.DeclKind.Proto:
        methodCount := methods.methods.count()
        tableCount := PROTO_VTABLE_PREFIX_SLOTS + methodCount
        count := try strconv.formatUint(tableCount)
        defer count.free()
        tableSymbol str
        if owned:
            tableSymbol = try ownedProtoVTableSymbol(implementation, prototype)
        else:
            tableSymbol = try protoVTableSymbol(implementation, prototype)
        ..
        defer tableSymbol.free()
        try out.appendBorrowed("@")
        try out.appendCopy(tableSymbol)
        if definition:
            concreteMethods := try checkedImplementationMethods(implementation, prototype)
            try out.appendBorrowed(" = weak_odr ")
            if gl.DLL_OUTPUT && not platform.isWindows():
                try out.appendBorrowed("hidden ")
            ..
            try out.appendBorrowed("constant [")
            try out.appendCopy(count)
            try out.appendBorrowed(" x ptr] [")
            if owned:
                try out.appendBorrowed("ptr @")
                try out.appendCopy(tableSymbol)
                try out.appendBorrowed(".drop")
            else:
                try out.appendBorrowed("ptr null")
            ..
            try out.appendBorrowed(", ptr @")
            try out.appendOwned(try protoVTableSymbol(implementation, prototype))
            for i := 0 to methodCount:
                required := try methods.methods.get(i)
                requiredKind := required.kind
                match requiredKind as requiredMethod:
                case dclr.DeclKind.Function:
                    concreteMethod := try concreteMethods.get(i)
                    linkName str
                    match implementation.kind as implementationKind:
                    case dclr.DeclKind.Proto:
                        linkName = try protoAdapterSymbol(implementation, prototype, i)
                    else:
                        linkName = try declarationLinkName(concreteMethod)
                    ..
                    defer linkName.free()
                    try out.appendBorrowed(", ")
                    try out.appendBorrowed("ptr @")
                    try out.appendCopy(linkName)
                else:
                    throw "protocol vtable method is not a function"
                ..
            ..
            try out.appendBorrowed("]\n")
            if owned:
                try emitProtoDropThunk(out, implementation, tableSymbol)
            ..
        else:
            try out.appendBorrowed(" = external constant [")
            try out.appendCopy(count)
            try out.appendBorrowed(" x ptr]\n")
        ..
    else:
        throw "vtable target must be a protocol"
    ..
..

emitVTablesForImplementations(out builder.Builder*, file fctx.FileCtx*, imported bool) !void:
    file.module.declsLock.readLock()
    defer file.module.declsLock.readUnlock()
    for i := 0 to file.module.decls.count():
        implementation := try file.module.decls.get(i)
        implements nt.NodeArray[nt.Type*] = nt.emptyNodeArray[nt.Type*]()
        match implementation.kind as kind:
        case dclr.DeclKind.Struct:
            if kind.typeParams.count() != 0 || (imported && not implementation.isPublic):
                continue
            ..
            implements = kind.implements
        case dclr.DeclKind.Union:
            if imported && not implementation.isPublic:
                continue
            ..
            implements = kind.implements
        case dclr.DeclKind.Proto:
            if imported && not implementation.isPublic:
                continue
            ..
            implements = kind.implements
        else:
            continue
        ..
        for j := 0 to implements.count():
            prototypeType := try implements.get(j)
            prototype := try structDeclaration(prototypeType)
            try emitImplementationVTable(out, implementation, prototype, not imported, false)
            try emitImplementationVTable(out, implementation, prototype, not imported, true)
            if not imported:
                match implementation.kind as implementationKind:
                case dclr.DeclKind.Proto:
                    match prototype.kind as prototypeKind:
                    case dclr.DeclKind.Proto:
                        sourceMethods := try checkedImplementationMethods(implementation, prototype)
                        for methodIndex := 0 to sourceMethods.count():
                            sourceMethod := try sourceMethods.get(methodIndex)
                            targetMethod := try prototypeKind.methods.get(methodIndex)
                            try emitProtoAdapterThunk(out, implementation, prototype, targetMethod, sourceMethod)
                        ..
                    else:
                        throw "prototype composition target is not a prototype"
                    ..
                else:
                    implementation = implementation
                ..
            ..
        ..
    ..
..

emitUnionDefinition(out builder.Builder*, declaration dclr.Decl*) !void:
    match declaration.kind as unionKind:
    case dclr.DeclKind.Union:
        for i := 0 to unionKind.variants.count():
            try emitStruct(out, try unionKind.variants.get(i))
        ..
    else:
        throw "union layout emission requires a checked union declaration"
    ..
    try emitUnionLayout(out, declaration)
..

typeDefinitionAlreadyEmitted(file fctx.FileCtx*, declaration dclr.Decl*) !bool:
    if strings.compare(file.path, declaration.module.path):
        ret true
    ..
    if not declaration.isPublic:
        ret false
    ..
    for i := 0 to file.imports.count():
        importedPath := try file.imports.get(i)
        if strings.compare(importedPath, declaration.module.path):
            ret true
        ..
    ..
    ret false
..

emitReferencedType(out builder.Builder*, file fctx.FileCtx*, type nt.Type*, seen ls.List[dclr.Decl*]*, seenSpecializations hm.HashMap[bool]*) !void:
    if type == none:
        throw "missing checked type in referenced-type traversal"
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl == none:
            # Built-in scalar types have no declaration, but must still be
            # recognized by the ordinary checked-type lowering path.
            lowered := try typeName(type)
            defer lowered.free()
            ret
        ..
        declaration := value.decl
        for i := 0 to seen.count():
            if try seen.get(i) == declaration:
                ret
            ..
        ..
        try seen.pushRight(declaration)
        match declaration.kind as kind:
        case dclr.DeclKind.Alias:
            try emitReferencedType(out, file, kind.target, seen, seenSpecializations)
        case dclr.DeclKind.Enum:
            try emitReferencedType(out, file, kind.backing, seen, seenSpecializations)
        case dclr.DeclKind.Struct:
            if dclr.isImplicitCoreModule(declaration.module):
                ret
            ..
            if kind.typeParams.count() != 0:
                ret
            ..
            for i := 0 to kind.fields.count():
                field := try kind.fields.get(i)
                match field.kind as fieldKind:
                case dclr.DeclKind.Field:
                    try emitReferencedType(out, file, fieldKind.type, seen, seenSpecializations)
                else:
                    throw "checked structure contains a non-field declaration"
                ..
            ..
            if not (try typeDefinitionAlreadyEmitted(file, declaration)):
                try emitStruct(out, declaration)
            ..
        case dclr.DeclKind.Proto:
            for i := 0 to kind.methods.count():
                method := try kind.methods.get(i)
                match method.kind as methodKind:
                case dclr.DeclKind.Function:
                    try emitReferencedType(out, file, methodKind.returnType, seen, seenSpecializations)
                    for j := 0 to methodKind.args.count():
                        argument := try methodKind.args.get(j)
                        match argument.kind as argumentKind:
                        case dclr.DeclKind.Argument:
                            try emitReferencedType(out, file, argumentKind.type, seen, seenSpecializations)
                        else:
                            throw "protocol method contains a non-argument"
                        ..
                    ..
                else:
                    throw "protocol contains a non-function method"
                ..
            ..
        case dclr.DeclKind.Union:
            for variantIndex := 0 to kind.variants.count():
                variant := try kind.variants.get(variantIndex)
                match variant.kind as variantKind:
                case dclr.DeclKind.UnionVariant:
                    for fieldPosition := 0 to variantKind.fields.count():
                        field := try variantKind.fields.get(fieldPosition)
                        match field.kind as fieldKind:
                        case dclr.DeclKind.Field:
                            try emitReferencedType(out, file, fieldKind.type, seen, seenSpecializations)
                        else:
                            throw "checked union variant contains a non-field declaration"
                        ..
                    ..
                else:
                    throw "checked union contains a non-variant declaration"
                ..
            ..
            if not (try typeDefinitionAlreadyEmitted(file, declaration)):
                try emitUnionDefinition(out, declaration)
            ..
        case dclr.DeclKind.UnionVariant:
            try emitReferencedType(out, file, kind.unionType, seen, seenSpecializations)
        else:
            ret
        ..
    case nt.Type.Pointer:
        try emitReferencedType(out, file, value.toType, seen, seenSpecializations)
    case nt.Type.Slice:
        try emitReferencedType(out, file, value.ofType, seen, seenSpecializations)
    case nt.Type.Owned:
        try emitReferencedType(out, file, value.ofType, seen, seenSpecializations)
    case nt.Type.Throwing:
        try emitReferencedType(out, file, value.ofType, seen, seenSpecializations)
    case nt.Type.Function:
        try emitReferencedType(out, file, value.returnType, seen, seenSpecializations)
        for i := 0 to value.args.count():
            try emitReferencedType(out, file, value.args.get(i), seen, seenSpecializations)
        ..
    case nt.Type.Templated:
        template := try structDeclaration(value.owner)
        key := try structSpecializationKey(template, value.args)
        defer key.free()
        if seenSpecializations.contains(key):
            ret
        ..
        try seenSpecializations.setBorrowed(key, true)
        specialization := try findStructSpecialization(template, key)
        if specialization == none:
            symbol := try specializationSymbol(template, value.args)
            defer symbol.free()
            throw try strings.concat("referenced generic structure has no checked specialization: ", symbol)
        ..
        if not strings.compare(template.module.path, file.path):
            try emitSpecializedStruct(out, specialization)
        ..
        for specializedFieldIndex := 0 to specialization.concreteHeader.fields.count():
            fieldNode := nt.loadExpressionNode(try specialization.concreteHeader.fields.get(specializedFieldIndex))
            match addrof fieldNode as field:
            case nt.Expr.VarDef:
                try emitReferencedType(out, file, field.type, seen, seenSpecializations)
            else:
                throw "specialized structure contains a non-field"
            ..
        ..
    else:
        ret
    ..
..

headerIsTemplated(header nt.Header*) bool:
    match header.kind as kind:
    case nt.HeaderKind.Templated:
        ret true
    else:
        ret false
    ..
..

emitReferencedTypesFromModule(out builder.Builder*, requestingFile fctx.FileCtx*, sourceFile fctx.FileCtx*, publicOnly bool, seen ls.List[dclr.Decl*]*, seenSpecializations hm.HashMap[bool]*) !void:
    for i := 0 to sourceFile.astRoot.statements.count():
        statement := nt.loadGlobalStatementNode(try sourceFile.astRoot.statements.get(i))
        declaration dclr.Decl* = none
        isPublic := true
        match addrof statement as value:
        case nt.GlobalStmt.Struct:
            declaration = value.header.decl
            isPublic = value.isPublic
        case nt.GlobalStmt.Proto:
            declaration = try sourceFile.module.getDecl(value.id)
            isPublic = value.isPublic
        case nt.GlobalStmt.Union:
            declaration = try sourceFile.module.getDecl(value.id)
            isPublic = value.isPublic
        case nt.GlobalStmt.Function:
            if headerIsTemplated(value.header):
                continue
            ..
            if not publicOnly || value.isPublic:
                try emitReferencedType(out, requestingFile, value.retType, seen, seenSpecializations)
                for j := 0 to value.header.fields.count():
                    fieldNode := nt.loadExpressionNode(try value.header.fields.get(j))
                    match addrof fieldNode as argument:
                    case nt.Expr.VarDef:
                        try emitReferencedType(out, requestingFile, argument.type, seen, seenSpecializations)
                    else:
                        throw "function header contains a non-argument"
                    ..
                ..
            ..
            continue
        case nt.GlobalStmt.ExternalFunction:
            if not publicOnly || value.isPublic:
                try emitReferencedType(out, requestingFile, value.retType, seen, seenSpecializations)
                for j := 0 to value.header.fields.count():
                    fieldNode := nt.loadExpressionNode(try value.header.fields.get(j))
                    match addrof fieldNode as argument:
                    case nt.Expr.VarDef:
                        try emitReferencedType(out, requestingFile, argument.type, seen, seenSpecializations)
                    else:
                        throw "external function header contains a non-argument"
                    ..
                ..
            ..
            continue
        case nt.GlobalStmt.Method:
            method := nt.loadGlobalStatementNode(value.methodBody)
            match addrof method as methodValue:
            case nt.GlobalStmt.Function:
                if try methodHasGenericOwner(methodValue.header.decl):
                    continue
                ..
                if headerIsTemplated(methodValue.header):
                    continue
                ..
                try emitReferencedType(out, requestingFile, methodValue.retType, seen, seenSpecializations)
                for j := 0 to methodValue.header.fields.count():
                    fieldNode := nt.loadExpressionNode(try methodValue.header.fields.get(j))
                    match addrof fieldNode as argument:
                    case nt.Expr.VarDef:
                        try emitReferencedType(out, requestingFile, argument.type, seen, seenSpecializations)
                    else:
                        throw "method header contains a non-argument"
                    ..
                ..
            else:
                throw "method body is not a function"
            ..
            continue
        case nt.GlobalStmt.Variable:
            if not publicOnly || value.isPublic:
                try emitReferencedType(out, requestingFile, value.type, seen, seenSpecializations)
            ..
            continue
        else:
            continue
        ..
        if declaration == none || (publicOnly && not isPublic):
            continue
        ..
        try emitReferencedType(out, requestingFile, declaration.declType, seen, seenSpecializations)
    ..
..

emitGlobal(out builder.Builder*, reflection ReflectionEmission*, declaration dclr.Decl*, variableType nt.Type*, initializerExpr nt.Expr*, isGlobal bool, isConst bool) !void:
    # Every module-level variable has storage. The source modifier controls
    # mutability/visibility semantics, not whether a declaration has an LLVM
    # address.
    isGlobal = isGlobal
    symbol := try symbolName(declaration)
    defer symbol.free()
    if variableType == none:
        match declaration.kind as declarationKind:
        case dclr.DeclKind.Variable:
            variableType = declarationKind.type
        else:
            throw "global declaration has no checked type"
        ..
    ..
    loweredType := try typeName(variableType)
    defer loweredType.free()
    try out.appendBorrowed("@")
    try out.appendCopy(symbol)
    if gl.DLL_OUTPUT && not platform.isWindows():
        try out.appendBorrowed(" = hidden ")
        if isConst:
            try out.appendBorrowed("constant ")
        else:
            try out.appendBorrowed("global ")
        ..
    elif isConst:
        try out.appendBorrowed(" = constant ")
    else:
        try out.appendBorrowed(" = global ")
    ..
    try out.appendCopy(loweredType)
    try out.appendBorrowed(" ")
    if initializerExpr == none:
        try out.appendBorrowed("zeroinitializer")
    else:
        initializer := nt.loadExpressionNode(initializerExpr)
        match addrof initializer as initialValue:
        case nt.Expr.Zero:
            try out.appendBorrowed("zeroinitializer")
        case nt.Expr.Named:
            match initialValue.decl.kind as declarationKind:
            case dclr.DeclKind.Variable:
                if not declarationKind.isConst || declarationKind.initializer == none:
                    throw "global name initializer is not a constant variable"
                ..
                try out.appendOwned(try emitConstantExpression(reflection, declarationKind.initializer))
            case dclr.DeclKind.EnumVariant:
                try out.appendOwned(try enumVariantValue(reflection, initialValue.decl))
            else:
                throw "global name initializer is not an enum constant"
            ..
        case nt.Expr.Literal:
            match initialValue.literal as literal:
            case nt.Literal.Number:
                try out.appendCopy(literal.value)
            case nt.Literal.HexNumber:
                try out.appendCopy(literal.value)
            case nt.Literal.Boolean:
                if literal.value:
                    try out.appendBorrowed("1")
                else:
                    try out.appendBorrowed("0")
                ..
            case nt.Literal.String:
                try out.appendOwned(try stringConstantValue(literal.value))
            case nt.Literal.Char8:
                if literal.value.countBytes() != 1:
                    throw "invalid 8-bit global character literal"
                ..
                character := cast.u8to64(strings.byteAt(literal.value, 0))
                try out.appendUint(character)
            case nt.Literal.Char32:
                input u8[] = slices.fromPtr(strings.toPtr(literal.value), literal.value.countBytes())
                codepoint := try utf8.decode(input)
                character := cast.u32to64(codepoint.value)
                try out.appendUint(character)
            case nt.Literal.None:
                try out.appendBorrowed("null")
            else:
                throw "global literal initializer is not supported by LLVM lowering"
            ..
        case nt.Expr.TypeInfo:
            try out.appendOwned(try emitConstantExpression(reflection, initializerExpr))
        case nt.Expr.Sizeof:
            try out.appendOwned(try emitConstantExpression(reflection, initializerExpr))
        case nt.Expr.CompilerKnown:
            try out.appendOwned(try emitConstantExpression(reflection, initializerExpr))
        case nt.Expr.Array:
            if initialValue.length == none:
                throw "global array initializer must have a fixed length"
            ..
            length := try emitConstantExpression(reflection, initialValue.length)
            defer length.free()
            elementType := try typeName(initialValue.type)
            defer elementType.free()
            backingSymbol := try strings.concat(symbol, ".storage")
            defer backingSymbol.free()
            try out.appendBorrowed("{ ptr getelementptr inbounds ([")
            try out.appendCopy(length)
            try out.appendBorrowed(" x ")
            try out.appendCopy(elementType)
            try out.appendBorrowed("], ptr @")
            try out.appendCopy(backingSymbol)
            try out.appendBorrowed(", i64 0, i64 0), i64 ")
            try out.appendCopy(length)
            try out.appendBorrowed(" }")
            try out.appendBorrowed("\n@")
            try out.appendCopy(backingSymbol)
            try out.appendBorrowed(" = private global [")
            try out.appendCopy(length)
            try out.appendBorrowed(" x ")
            try out.appendCopy(elementType)
            try out.appendBorrowed("] zeroinitializer")
        case nt.Expr.DirectCall:
            if initialValue.callKind != nt.CallKind.StructConstructor:
                throw "global direct initializer is not a checked struct constructor"
            ..
            try emitGlobalStructValue(out, reflection, initialValue.decl, initialValue.args)
        case nt.Expr.IndirectCall:
            if initialValue.callKind == nt.CallKind.ArrayConstructor:
                ownerNode := nt.loadExpressionNode(initialValue.owner)
                match addrof ownerNode as array:
                case nt.Expr.Array:
                    try emitGlobalArrayValue(out, reflection, symbol, array, initialValue.args)
                else:
                    throw "checked array constructor has no array expression"
                ..
            elif initialValue.callKind == nt.CallKind.StructConstructor && initialValue.target != none:
                try emitGlobalStructValue(out, reflection, initialValue.target, initialValue.args)
            else:
                throw "global initializer has no checked constructor classification"
            ..
        case nt.Expr.TemplatedIndirectCall:
            if initialValue.callKind != nt.CallKind.StructConstructor || initialValue.target == none:
                throw "global templated initializer has no checked struct constructor"
            ..
            try emitGlobalStructValue(out, reflection, initialValue.target, initialValue.args)
        else:
            throw "global initializer must be a supported LLVM constant"
        ..
    ..
    try out.appendBorrowed("\n")
..

appendExternalGlobal(out builder.Builder*, declaration dclr.Decl*, variableType nt.Type*, isConst bool) !void:
    loweredType := try typeName(variableType)
    defer loweredType.free()
    try out.appendBorrowed("@")
    try out.appendOwned(try symbolName(declaration))
    if isConst:
        try out.appendBorrowed(" = external constant ")
    else:
        try out.appendBorrowed(" = external global ")
    ..
    try out.appendCopy(loweredType)
    try out.appendBorrowed("\n")
..

collectImportPaths(file fctx.FileCtx*, paths ls.List[str]*) !void:
    for importIndex := 0 to file.imports.count():
        importPath := try file.imports.get(importIndex)
        seen := false
        for pathIndex := 0 to paths.count():
            if strings.compare(try paths.get(pathIndex), importPath):
                seen = true
                break
            ..
        ..
        if seen:
            continue
        ..
        try paths.pushRight(importPath)
        dependency := try gl.files.get(importPath)
        try collectImportPaths(dependency, paths)
    ..
..

appendImportedDeclarations(out builder.Builder*, file fctx.FileCtx*) !void:
    # A generic specialization can expose concrete argument types owned by a
    # transitive import. Emit those layouts before signatures that mention
    # them; direct imports are emitted by the ordinary declaration pass below.
    seenTypes := try ls.new[dclr.Decl*](ctx.alloc, none)
    defer seenTypes.free()
    seenSpecializations := try hm.new[bool](8, none)
    defer seenSpecializations.free()
    importPaths := try ls.new[str](ctx.alloc, none)
    defer importPaths.free()
    try importPaths.pushRight(file.path)
    try collectImportPaths(file, addrof importPaths)
    try emitReferencedTypesFromModule(out, file, file, false, addrof seenTypes, addrof seenSpecializations)
    # Emit every direct import's named layouts before any imported signature.
    # Signatures can pass structs from a different direct import by value.
    for directImportIndex := 0 to file.imports.count():
        directImportPath := try file.imports.get(directImportIndex)
        directDependency := try gl.files.get(directImportPath)
        for statementIndex := 0 to directDependency.astRoot.statements.count():
            statement := nt.loadGlobalStatementNode(try directDependency.astRoot.statements.get(statementIndex))
            match addrof statement as importedType:
            case nt.GlobalStmt.Struct:
                if importedType.isPublic:
                    match importedType.header.kind as headerKind:
                    case nt.HeaderKind.Plain:
                        try emitStruct(out, importedType.header.decl)
                    case nt.HeaderKind.Templated:
                        continue
                    ..
                ..
            case nt.GlobalStmt.Union:
                if importedType.isPublic:
                    declaration := try directDependency.module.getDecl(importedType.id)
                    try emitUnionDefinition(out, declaration)
                ..
            else:
                continue
            ..
        ..
    ..
    # Resolve all transitive and generic layouts before emitting any imported
    # specialization signature that may pass those layouts by value.
    for importIndex := 0 to importPaths.count():
        importPath := try importPaths.get(importIndex)
        dependency := try gl.files.get(importPath)
        if strings.compare(dependency.path, file.path):
            try emitReferencedTypesFromModule(out, file, dependency, true, addrof seenTypes, addrof seenSpecializations)
            for specializationIndex := 0 to dependency.specializations.count():
                specialization := try dependency.specializations.get(specializationIndex)
                if not specialization.template.isPublic:
                    continue
                ..
                for typeIndex := 0 to specialization.typeArgs.count():
                    try emitReferencedType(out, file, specialization.typeArgs.get(typeIndex), addrof seenTypes, addrof seenSpecializations)
                ..
                try emitReferencedType(out, file, specialization.concreteType, addrof seenTypes, addrof seenSpecializations)
            ..
        ..
    ..
    for specializationIndex := 0 to file.specializations.count():
        specialization := try file.specializations.get(specializationIndex)
        for typeIndex := 0 to specialization.typeArgs.count():
            try emitReferencedType(out, file, specialization.typeArgs.get(typeIndex), addrof seenTypes, addrof seenSpecializations)
        ..
        try emitReferencedType(out, file, specialization.concreteType, addrof seenTypes, addrof seenSpecializations)
        # Specializations are owned and emitted by the module that defines
        # their template. A use in this module therefore needs a declaration
        # even when the generic template itself is not an imported public
        # function (methods are public by default).
        if specialization.isFunction && specialization.template.module != none && not strings.compare(specialization.template.module.path, file.path):
            symbol := try specializationSymbol(specialization.template, specialization.typeArgs)
            defer symbol.free()
            try appendSpecializedSignature(out, specialization, symbol, false)
        ..
    ..
    for importIndex := 0 to importPaths.count():
        importPath := try importPaths.get(importIndex)
        directImport := false
        for directIndex := 0 to file.imports.count():
            if strings.compare(try file.imports.get(directIndex), importPath):
                directImport = true
                break
            ..
        ..
        if directImport:
            continue
        ..
        dependency := try gl.files.get(importPath)
        if strings.compare(dependency.path, file.path):
            continue
        ..
        # Emit public layouts before signatures from transitive imports. A
        # function prototype may pass a struct by value, which LLVM cannot
        # validate while that named type is still opaque.
        try emitReferencedTypesFromModule(out, file, dependency, true, addrof seenTypes, addrof seenSpecializations)
        for statementIndex := 0 to dependency.astRoot.statements.count():
            statement := nt.loadGlobalStatementNode(try dependency.astRoot.statements.get(statementIndex))
            match addrof statement as dependencyStatement:
            case nt.GlobalStmt.Proto:
                for methodIndex := 0 to dependencyStatement.methods.count():
                    method := try dependencyStatement.methods.get(methodIndex)
                    try appendFunctionSignature(out, method.decl, method.returnType, false)
                ..
            case nt.GlobalStmt.Method:
                method := nt.loadGlobalStatementNode(dependencyStatement.methodBody)
                match addrof method as methodValue:
                case nt.GlobalStmt.Function:
                    if try methodHasGenericOwner(methodValue.header.decl):
                        continue
                    ..
                    match methodValue.header.kind as methodHeaderKind:
                    case nt.HeaderKind.Plain:
                        try appendFunctionSignature(out, methodValue.header.decl, methodValue.retType, false)
                    case nt.HeaderKind.Templated:
                        continue
                    ..
                else:
                    continue
                ..
            else:
                continue
            ..
        ..
        for specializationIndex := 0 to dependency.specializations.count():
            specialization := try dependency.specializations.get(specializationIndex)
            if specialization.isFunction && specialization.template.module != none && not strings.compare(specialization.template.module.path, file.path):
                for typeIndex := 0 to specialization.typeArgs.count():
                    try emitReferencedType(out, file, specialization.typeArgs.get(typeIndex), addrof seenTypes, addrof seenSpecializations)
                ..
                try emitReferencedType(out, file, specialization.concreteType, addrof seenTypes, addrof seenSpecializations)
                symbol := try specializationSymbol(specialization.template, specialization.typeArgs)
                defer symbol.free()
                try appendSpecializedSignature(out, specialization, symbol, false)
            ..
        ..
    ..
    for importIndex := 0 to file.imports.count():
        importPath := try file.imports.get(importIndex)
        dependency := try gl.files.get(importPath)
        try emitReferencedTypesFromModule(out, file, dependency, true, addrof seenTypes, addrof seenSpecializations)
        for specializationIndex := 0 to dependency.specializations.count():
            specialization := try dependency.specializations.get(specializationIndex)
            if specialization.template.isPublic:
                for typeIndex := 0 to specialization.typeArgs.count():
                    try emitReferencedType(out, file, specialization.typeArgs.get(typeIndex), addrof seenTypes, addrof seenSpecializations)
                ..
                try emitReferencedType(out, file, specialization.concreteType, addrof seenTypes, addrof seenSpecializations)
            ..
        ..
        if strings.compare(dependency.path, file.path):
            continue
        ..
        for statementIndex := 0 to dependency.astRoot.statements.count():
            statementPtr := try dependency.astRoot.statements.get(statementIndex)
            statement := nt.loadGlobalStatementNode(statementPtr)
            match addrof statement as dependencyType:
            case nt.GlobalStmt.Struct:
                continue
            case nt.GlobalStmt.Proto:
                if dependencyType.isPublic:
                    for methodIndex := 0 to dependencyType.methods.count():
                        method := try dependencyType.methods.get(methodIndex)
                        try appendFunctionSignature(out, method.decl, method.returnType, false)
                    ..
                ..
            case nt.GlobalStmt.Union:
                continue
            else:
                continue
            ..
        ..
        try emitVTablesForImplementations(out, dependency, true)
        for specializationIndex := 0 to dependency.specializations.count():
            specialization := try dependency.specializations.get(specializationIndex)
            if specialization.isFunction == false && specialization.template.isPublic:
                key := try structSpecializationKey(specialization.template, specialization.typeArgs)
                defer key.free()
                if not seenSpecializations.contains(key):
                    try emitSpecializedStruct(out, specialization)
                    try seenSpecializations.setBorrowed(key, true)
                ..
            ..
        ..
        for statementIndex := 0 to dependency.astRoot.statements.count():
            statementPtr := try dependency.astRoot.statements.get(statementIndex)
            statement := nt.loadGlobalStatementNode(statementPtr)
            match addrof statement as dependencyStatement:
            case nt.GlobalStmt.Function:
                if dependencyStatement.isPublic:
                    match dependencyStatement.header.kind as dependencyHeaderKind:
                    case nt.HeaderKind.Plain:
                        try appendFunctionSignature(out, dependencyStatement.header.decl, dependencyStatement.retType, false)
                    case nt.HeaderKind.Templated:
                        continue
                    ..
                ..
            case nt.GlobalStmt.ExternalFunction:
                if dependencyStatement.isPublic:
                    try appendFunctionSignature(out, dependencyStatement.header.decl, dependencyStatement.retType, false)
                ..
            case nt.GlobalStmt.Method:
                method := nt.loadGlobalStatementNode(dependencyStatement.methodBody)
                match addrof method as methodValue:
                case nt.GlobalStmt.Function:
                    if try methodHasGenericOwner(methodValue.header.decl):
                        continue
                    ..
                    match methodValue.header.kind as methodHeaderKind:
                    case nt.HeaderKind.Plain:
                        try appendFunctionSignature(out, methodValue.header.decl, methodValue.retType, false)
                    case nt.HeaderKind.Templated:
                        continue
                    ..
                else:
                    continue
                ..
            case nt.GlobalStmt.Variable:
                if dependencyStatement.isPublic:
                    declaration := try dependency.module.getDecl(dependencyStatement.id)
                    try appendExternalGlobal(out, declaration, dependencyStatement.type, dependencyStatement.isConst)
                ..
            else:
                continue
            ..
        ..
        for specializationIndex := 0 to dependency.specializations.count():
            specialization := try dependency.specializations.get(specializationIndex)
            if specialization.isFunction:
                symbol := try specializationSymbol(specialization.template, specialization.typeArgs)
                defer symbol.free()
                try appendSpecializedSignature(out, specialization, symbol, false)
            ..
        ..
    ..
..

appendMainArgumentsHelper(out builder.Builder*) !void:
    try out.appendBorrowed("declare i64 @strlen(ptr)\n")
    try out.appendBorrowed("define internal %type.slice @magma.argsToSlice(i32 %argc, ptr %argv, ptr %buffer) {\nentry:\n  %count = sext i32 %argc to i64\n  br label %loop\nloop:\n  %index = phi i64 [ 0, %entry ], [ %next, %body ]\n  %done = icmp eq i64 %index, %count\n  br i1 %done, label %finish, label %body\nbody:\n  %arg.slot = getelementptr ptr, ptr %argv, i64 %index\n  %arg = load ptr, ptr %arg.slot\n  %length = call i64 @strlen(ptr %arg)\n  %str0 = insertvalue %type.str zeroinitializer, ptr %arg, 0\n  %str1 = insertvalue %type.str %str0, i64 %length, 1\n  %str.slot = getelementptr %type.str, ptr %buffer, i64 %index\n  store %type.str %str1, ptr %str.slot\n  %next = add i64 %index, 1\n  br label %loop\nfinish:\n  %slice0 = insertvalue %type.slice zeroinitializer, ptr %buffer, 0\n  %slice1 = insertvalue %type.slice %slice0, i64 %count, 1\n  ret %type.slice %slice1\n}\n")
..

appendWindowsArgumentsHelper(out builder.Builder*) !void:
    try out.appendBorrowed("declare dllimport ptr @GetProcessHeap()\ndeclare dllimport ptr @HeapAlloc(ptr, i32, i64)\ndeclare dllimport i32 @HeapFree(ptr, i32, ptr)\ndeclare dllimport i32 @SetConsoleOutputCP(i32)\ndeclare dllimport i32 @WideCharToMultiByte(i32, i32, ptr, i32, ptr, i32, ptr, ptr)\n")
    try out.appendBorrowed("define internal i1 @magma.argsFromUtf16(i32 %argc, ptr %argv, ptr %buf) {\nentry:\n  %heap = call ptr @GetProcessHeap()\n  %argc64 = sext i32 %argc to i64\n  br label %loop\nloop:\n  %i = phi i64 [ 0, %entry ], [ %next, %store ]\n  %done = icmp eq i64 %i, %argc64\n  br i1 %done, label %success, label %convert\nconvert:\n  %arg.slot = getelementptr ptr, ptr %argv, i64 %i\n  %wide = load ptr, ptr %arg.slot\n  %size = call i32 @WideCharToMultiByte(i32 65001, i32 128, ptr %wide, i32 -1, ptr null, i32 0, ptr null, ptr null)\n  %size.ok = icmp sgt i32 %size, 0\n  br i1 %size.ok, label %allocate, label %fail\nallocate:\n  %size64 = zext i32 %size to i64\n  %bytes = call ptr @HeapAlloc(ptr %heap, i32 0, i64 %size64)\n  %allocated = icmp ne ptr %bytes, null\n  br i1 %allocated, label %encode, label %fail\nencode:\n  %written = call i32 @WideCharToMultiByte(i32 65001, i32 128, ptr %wide, i32 -1, ptr %bytes, i32 %size, ptr null, ptr null)\n  %encoded = icmp eq i32 %written, %size\n  br i1 %encoded, label %store, label %free.current\nfree.current:\n  call i32 @HeapFree(ptr %heap, i32 0, ptr %bytes)\n  br label %fail\nstore:\n  %length32 = sub i32 %size, 1\n  %length = zext i32 %length32 to i64\n  %elem = getelementptr %type.str, ptr %buf, i64 %i\n  %str0 = insertvalue %type.str zeroinitializer, ptr %bytes, 0\n  %str1 = insertvalue %type.str %str0, i64 %length, 1\n  store %type.str %str1, ptr %elem\n  %next = add i64 %i, 1\n  br label %loop\nfail:\n  br label %cleanup\ncleanup:\n  %j = phi i64 [ 0, %fail ], [ %j.next, %cleanup.body ]\n  %cleaned = icmp eq i64 %j, %i\n  br i1 %cleaned, label %failure, label %cleanup.body\ncleanup.body:\n  %old.elem = getelementptr %type.str, ptr %buf, i64 %j\n  %old = load %type.str, ptr %old.elem\n  %old.bytes = extractvalue %type.str %old, 0\n  call i32 @HeapFree(ptr %heap, i32 0, ptr %old.bytes)\n  %j.next = add i64 %j, 1\n  br label %cleanup\nfailure:\n  ret i1 false\nsuccess:\n  ret i1 true\n}\n")
    try out.appendBorrowed("define internal void @magma.freeUtf8Args(i32 %argc, ptr %buf) {\nentry:\n  %heap = call ptr @GetProcessHeap()\n  %argc64 = sext i32 %argc to i64\n  br label %loop\nloop:\n  %i = phi i64 [ 0, %entry ], [ %next, %body ]\n  %done = icmp eq i64 %i, %argc64\n  br i1 %done, label %finish, label %body\nbody:\n  %elem = getelementptr %type.str, ptr %buf, i64 %i\n  %arg = load %type.str, ptr %elem\n  %bytes = extractvalue %type.str %arg, 0\n  call i32 @HeapFree(ptr %heap, i32 0, ptr %bytes)\n  %next = add i64 %i, 1\n  br label %loop\nfinish:\n  ret void\n}\n")
..

appendUncaughtReporterCall(out builder.Builder*, file fctx.FileCtx*, errorValue str) !void:
    reporter := try dependencyFunction(file, "error_report", "printUncaught")
    try out.appendBorrowed("  call void @")
    try out.appendOwned(try declarationLinkName(reporter))
    try out.appendBorrowed("(")
    try out.appendCopy(errorValue)
    try out.appendBorrowed(")\n")
..

appendMainEntryPoint(out builder.Builder*, file fctx.FileCtx*, entry dclr.Decl*) !void:
    entryArgs dclr.DeclArray = dclr.emptyDeclArray()
    entryReturn nt.Type* = none
    match entry.kind as entryKind:
    case dclr.DeclKind.Function:
        entryArgs = entryKind.args
        entryReturn = entryKind.returnType
    else:
        throw "main entry point is not a function"
    ..
    if entryArgs.count() > 1:
        throw "main entry point accepts at most one str[] argument"
    ..
    windowsTarget := platform.isWindows()
    if windowsTarget:
        try appendWindowsArgumentsHelper(out)
    ..
    if entryArgs.count() == 1:
        argument := try entryArgs.get(0)
        validStringSlice := false
        match argument.declType as argumentSlice:
        case nt.Type.Slice:
            elementType := try typeName(argumentSlice.ofType)
            defer elementType.free()
            validStringSlice = strings.compare(elementType, "%type.str")
        else:
            validStringSlice = false
        ..
        if not validStringSlice:
            throw "main entry point argument must be str[]"
        ..
        if not windowsTarget:
            try appendMainArgumentsHelper(out)
        ..
    ..
    initializer := try dependencyFunction(file, "context_default", "newDefault")
    initializerReturn nt.Type* = none
    match initializer.kind as initializerKind:
    case dclr.DeclKind.Function:
        initializerReturn = initializerKind.returnType
    else:
        throw "default context initializer is not a function"
    ..
    initializerResult := try functionReturnType(initializerReturn)
    defer initializerResult.free()
    contextType := try typeName(try throwingValueType(initializerReturn))
    defer contextType.free()
    initializerOutPointer := try usesThrowingStructOutPointer(initializerReturn)
    initializerSymbol := try declarationLinkName(initializer)
    defer initializerSymbol.free()
    entrySymbol := try declarationLinkName(entry)
    defer entrySymbol.free()
    entryNoContext := try declarationNoContext(entry)
    entryResult := try typeName(entryReturn)
    defer entryResult.free()

    if windowsTarget:
        try out.appendBorrowed("define i32 @wmain(i32 %argc, ptr %argv) {\nentry:\n  %console.utf8 = call i32 @SetConsoleOutputCP(i32 65001)\n")
    else:
        try out.appendBorrowed("define i32 @main(i32 %argc, ptr %argv) {\nentry:\n")
    ..
    if initializerOutPointer:
        try out.appendBorrowed("  %ctx.value.out = alloca ")
        try out.appendCopy(contextType)
        try out.appendBorrowed("\n  store ")
        try out.appendCopy(contextType)
        try out.appendBorrowed(" zeroinitializer, ptr %ctx.value.out\n")
    ..
    try out.appendBorrowed("  %ctx.init = call ")
    try out.appendCopy(initializerResult)
    try out.appendBorrowed(" @")
    try out.appendCopy(initializerSymbol)
    try out.appendBorrowed("(")
    if initializerOutPointer:
        try out.appendBorrowed("ptr %ctx.value.out")
    ..
    try out.appendBorrowed(")\n")
    if not gl.naked:
        if initializerOutPointer:
            try out.appendBorrowed("  %ctx.code = extractvalue %type.error %ctx.init, 1\n")
        else:
            try out.appendBorrowed("  %ctx.error = extractvalue ")
            try out.appendCopy(initializerResult)
            try out.appendBorrowed(" %ctx.init, 0\n  %ctx.code = extractvalue %type.error %ctx.error, 1\n")
        ..
        try out.appendBorrowed("  %ctx.failed = icmp ne i32 %ctx.code, 0\n  br i1 %ctx.failed, label %ctx.failed.block, label %ctx.ready\nctx.failed.block:\n")
        if initializerOutPointer:
            try appendUncaughtReporterCall(out, file, "%type.error %ctx.init")
        else:
            try appendUncaughtReporterCall(out, file, "%type.error %ctx.error")
        ..
        try out.appendBorrowed("  ret i32 %ctx.code\nctx.ready:\n")
    ..
    if initializerOutPointer:
        try out.appendBorrowed("  %ctx.value = load ")
        try out.appendCopy(contextType)
        try out.appendBorrowed(", ptr %ctx.value.out\n")
    else:
        try out.appendBorrowed("  %ctx.value = extractvalue ")
        try out.appendCopy(initializerResult)
        try out.appendBorrowed(" %ctx.init, 1\n")
    ..
    try out.appendBorrowed("  store ")
    try out.appendCopy(contextType)
    try out.appendBorrowed(" %ctx.value, ptr @magma.context.root\n")
    if gl.MODDING_FEATURE && not gl.naked:
        runtimeInitializer := try dependencyFunction(file, "modding_runtime", "initialize")
        try out.appendBorrowed("  call void @")
        try out.appendOwned(try declarationLinkName(runtimeInitializer))
        try out.appendBorrowed("(")
        if not (try declarationNoContext(runtimeInitializer)):
            try out.appendBorrowed("ptr @magma.context.root")
        ..
        try out.appendBorrowed(")\n")
    ..
    if entryArgs.count() == 1:
        try out.appendBorrowed("  %magma.args.buffer = alloca %type.str, i32 %argc\n  %magma.args.buffer.end = getelementptr %type.str, ptr %magma.args.buffer, i32 %argc\n  %magma.args.buffer.start.int = ptrtoint ptr %magma.args.buffer to i64\n  %magma.args.buffer.end.int = ptrtoint ptr %magma.args.buffer.end to i64\n  %magma.args.buffer.bytes = sub i64 %magma.args.buffer.end.int, %magma.args.buffer.start.int\n  call void @llvm.memset.p0.i64(ptr %magma.args.buffer, i8 0, i64 %magma.args.buffer.bytes, i1 false)\n")
        if windowsTarget:
            try out.appendBorrowed("  %magma.args.ok = call i1 @magma.argsFromUtf16(i32 %argc, ptr %argv, ptr %magma.args.buffer)\n  br i1 %magma.args.ok, label %magma.args.ready, label %magma.args.failed\nmagma.args.failed:\n  ret i32 1\nmagma.args.ready:\n  %magma.args.count = sext i32 %argc to i64\n  %magma.args.slice0 = insertvalue %type.slice zeroinitializer, ptr %magma.args.buffer, 0\n  %magma.args = insertvalue %type.slice %magma.args.slice0, i64 %magma.args.count, 1\n")
        else:
            try out.appendBorrowed("  %magma.args = call %type.slice @magma.argsToSlice(i32 %argc, ptr %argv, ptr %magma.args.buffer)\n")
        ..
    ..
    entryThrows := isThrowingType(entryReturn)
    entryValueType := entryReturn
    if entryThrows:
        entryValueType = try throwingValueType(entryReturn)
    ..
    entryVoid := try isVoidType(entryValueType)
    if entryThrows || not entryVoid:
        try out.appendBorrowed("  %main.result = ")
    else:
        try out.appendBorrowed("  ")
    ..
    try out.appendBorrowed("call ")
    try out.appendCopy(entryResult)
    try out.appendBorrowed(" @")
    try out.appendCopy(entrySymbol)
    try out.appendBorrowed("(")
    hasArgument := false
    if not entryNoContext:
        try out.appendBorrowed("ptr @magma.context.root")
        hasArgument = true
    ..
    if entryArgs.count() == 1:
        if hasArgument: try out.appendBorrowed(", ") ..
        try out.appendBorrowed("%type.slice %magma.args")
    ..
    try out.appendBorrowed(")\n")
    if entryThrows:
        try out.appendBorrowed("  %main.error = extractvalue ")
        try out.appendCopy(entryResult)
        try out.appendBorrowed(" %main.result, 0\n  %main.code = extractvalue %type.error %main.error, 1\n  %main.failed = icmp ne i32 %main.code, 0\n  br i1 %main.failed, label %main.failed.block, label %main.success\nmain.failed.block:\n")
        if not gl.naked:
            try appendUncaughtReporterCall(out, file, "%type.error %main.error")
        ..
        if windowsTarget && entryArgs.count() == 1:
            try out.appendBorrowed("  call void @magma.freeUtf8Args(i32 %argc, ptr %magma.args.buffer)\n")
        ..
        try out.appendBorrowed("  ret i32 %main.code\nmain.success:\n")
        if windowsTarget && entryArgs.count() == 1:
            try out.appendBorrowed("  call void @magma.freeUtf8Args(i32 %argc, ptr %magma.args.buffer)\n")
        ..
        try out.appendBorrowed("  ret i32 0\n")
    else:
        if windowsTarget && entryArgs.count() == 1:
            try out.appendBorrowed("  call void @magma.freeUtf8Args(i32 %argc, ptr %magma.args.buffer)\n")
        ..
        try out.appendBorrowed("  ret i32 0\n")
    ..
    try out.appendBorrowed("}\n")
..

mainEntryPoint(file fctx.FileCtx*) !dclr.Decl*:
    for i := 0 to file.astRoot.statements.count():
        statement := nt.loadGlobalStatementNode(try file.astRoot.statements.get(i))
        match addrof statement as globalValue:
        case nt.GlobalStmt.Function:
            if strings.compare(globalValue.header.name, "main"):
                match globalValue.header.kind as headerKind:
                case nt.HeaderKind.Plain:
                    ret globalValue.header.decl
                case nt.HeaderKind.Templated:
                    throw "main entry point cannot be templated"
                ..
            ..
        else:
            continue
        ..
    ..
    ret none
..

dependencyFunction(file fctx.FileCtx*, moduleName str, functionName str) !dclr.Decl*:
    for i := 0 to file.imports.count():
        dependency := try gl.files.get(try file.imports.get(i))
        if not strings.compare(dependency.modName, moduleName):
            continue
        ..
        for j := 0 to dependency.astRoot.statements.count():
            statement := nt.loadGlobalStatementNode(try dependency.astRoot.statements.get(j))
            match addrof statement as globalValue:
            case nt.GlobalStmt.Function:
                if strings.compare(globalValue.header.name, functionName):
                    ret globalValue.header.decl
                ..
            else:
                continue
            ..
        ..
    ..
    throw try strings.concat("entry point runtime function is missing: ", functionName)
..

resolveTracePushSymbolIn(file fctx.FileCtx*, seen ls.List[str]*) !$str:
    for i := 0 to seen.count():
        prior := try seen.get(i)
        if strings.compare(prior, file.path):
            throw "core error trace recorder is missing"
        ..
    ..
    try seen.pushRight(file.path)
    declaration, localError := file.module.getDeclFromName("errorTracePush")
    if localError.ok():
        ret try declarationLinkName(declaration)
    ..
    for i := 0 to file.imports.count():
        dependency := try gl.files.get(try file.imports.get(i))
        foundSymbol, lookupError := resolveTracePushSymbolIn(dependency, seen)
        if lookupError.ok():
            ret move foundSymbol
        ..
    ..
    throw "core error trace recorder is missing"
..

resolveTracePushSymbol(file fctx.FileCtx*) !$str:
    seen := try ls.new[str](ctx.alloc, none)
    defer seen.free()
    ret try resolveTracePushSymbolIn(file, addrof seen)
..

mainContextType(file fctx.FileCtx*) !$str:
    initializer := try dependencyFunction(file, "context_default", "newDefault")
    match initializer.kind as initializerKind:
    case dclr.DeclKind.Function:
        ret try typeName(try throwingValueType(initializerKind.returnType))
    else:
        throw "default context initializer is not a function"
    ..
..

tryExpressionNode(node nt.Node*) !nt.Expr*:
    ret try node.implBorrow[nt.Expr]()
..

isUnresolvedNumericType(type nt.Type*) bool:
    match type as value:
    case nt.Type.IntAny:
        ret true
    case nt.Type.FloatAny:
        ret true
    else:
        ret false
    ..
..

isInlineDirectiveArgument(file fctx.FileCtx*, expression nt.Expr*) !bool:
    for i := 0 to file.astNodes.count():
        node := try file.astNodes.get(i)
        candidate, candidateError := tryExpressionNode(node)
        if candidateError.nok():
            continue
        ..
        match candidate as value:
        case nt.Expr.InlineLLVM:
            for j := 0 to value.args.count():
                if try value.args.get(j) == expression:
                    ret true
                ..
            ..
        else:
            continue
        ..
    ..
    ret false
..

loweringDiagnosticSite(file fctx.FileCtx*) !LoweringDiagnosticSite:
    site := LoweringDiagnosticSite(position=org.FilePos(line=0, column=0), hasSourceSpan=false, sourceStart=0, sourceEnd=0)
    for i := 0 to file.astNodes.count():
        node := try file.astNodes.get(i)
        expression, expressionError := tryExpressionNode(node)
        if expressionError.nok():
            continue
        ..
        if try isInlineDirectiveArgument(file, expression):
            continue
        ..
        expressionTypeValue, typeError := expressionType(expression)
        if typeError.nok() || not isUnresolvedNumericType(expressionTypeValue):
            continue
        ..
        match expression as source:
        case nt.Expr.Literal:
            site.position = source.sourcePos
            site.sourceStart = source.sourceStart
            site.sourceEnd = source.sourceEnd
            site.hasSourceSpan = source.sourceEnd > source.sourceStart
        case nt.Expr.Zero:
            site.position = source.sourcePos
        case nt.Expr.Named:
            site.position = source.sourcePos
        case nt.Expr.EnumVariant:
            site.position = source.sourcePos
        case nt.Expr.InferredStructConstructor:
            site.position = source.sourcePos
        case nt.Expr.VarDef:
            site.position = source.sourcePos
        case nt.Expr.VarDefAssign:
            site.position = source.sourcePos
        case nt.Expr.Binary:
            site.position = source.sourcePos
        case nt.Expr.DirectCall:
            site.position = source.sourcePos
        case nt.Expr.TemplatedDirectCall:
            site.position = source.sourcePos
        case nt.Expr.IndirectCall:
            site.position = source.sourcePos
            site.sourceStart = source.sourceStart
            site.sourceEnd = source.sourceEnd
            site.hasSourceSpan = source.sourceEnd > source.sourceStart
        case nt.Expr.TemplatedIndirectCall:
            site.position = source.sourcePos
            site.sourceStart = source.sourceStart
            site.sourceEnd = source.sourceEnd
            site.hasSourceSpan = source.sourceEnd > source.sourceStart
        case nt.Expr.Try:
            site.position = source.sourcePos
            site.sourceStart = source.sourceStart
            site.sourceEnd = source.sourceEnd
            site.hasSourceSpan = source.sourceEnd > source.sourceStart
        case nt.Expr.Assign:
            site.position = source.sourcePos
        case nt.Expr.Return:
            site.position = source.sourcePos
        case nt.Expr.Throw:
            site.position = source.sourcePos
        else:
            site = site
        ..
        ret site
    ..
    ret site
..

logLoweringDiagnostic(file fctx.FileCtx*, site LoweringDiagnosticSite, code str, message str, help str) !void:
    if file.collectDiagnostics:
        try file.addFrontendDiagnostic(code, message, help, 1, site.position)
        ret
    ..
    try gl.lockStdout.lock()
    defer gl.lockStdout.unlock()
    comperr.CompErr(
        file=file,
        org=org.Origin(filePath=file.path, position=site.position),
        spanLength=0,
        hasSourceSpan=site.hasSourceSpan,
        sourceStart=site.sourceStart,
        sourceEnd=site.sourceEnd,
        relatedFile=none,
        relatedPos=org.FilePos(line=0, column=0),
        relatedMore=none,
        code=code,
        msg=message,
        help=help,
        sev=comperr.Severity.ERROR,
    ).log()
..

logMissingLoweringTypeParameter(file fctx.FileCtx*, site LoweringDiagnosticSite, loweringError error) !void:
    message := try strings.concat("LLVM lowering could not resolve generic type parameter ", loweringError.message())
    defer message.free()
    try logLoweringDiagnostic(file, site, "LOWERING_TYPE_PARAMETER", message, "The compiler could not substitute a concrete type for this parameter.")
..

pub emitModule(file fctx.FileCtx*, isMainPackage bool, traceErrors bool) !$str:
    result, loweringError := emitModuleImpl(file, isMainPackage, traceErrors)
    if loweringError.nok():
        if loweringError.code() == ERR_UNRESOLVED_NUMERIC_LOWERING:
            site := try loweringDiagnosticSite(file)
            try logLoweringDiagnostic(file, site, "LOWERING_NUMERIC_TYPE", "numeric expression reached LLVM lowering without a concrete type", "Give the expression an explicit numeric type or use it where a numeric type is known.")
            throw errs.failure("LLVM lowering stopped after reporting an unresolved numeric type")
        ..
        if loweringError.code() == ERR_MISSING_LOWERING_TYPE_PARAMETER:
            site := LoweringDiagnosticSite(position=org.FilePos(line=0, column=0), hasSourceSpan=false, sourceStart=0, sourceEnd=0)
            try logMissingLoweringTypeParameter(file, site, loweringError)
            throw errs.failure("LLVM lowering stopped after reporting an unresolved generic type parameter")
        ..
        throw loweringError
    ..
    ret move result
..

emitModuleImpl(file fctx.FileCtx*, isMainPackage bool, traceErrors bool) !$str:
    traceSymbol str
    if traceErrors:
        traceSymbol = try resolveTracePushSymbol(file)
    else:
        traceSymbol = try strings.alloc(0)
    ..
    defer traceSymbol.free()
    entry dclr.Decl* = none
    if isMainPackage && not gl.DLL_OUTPUT:
        entry = try mainEntryPoint(file)
        if entry == none:
            throw "main package has no top-level main function"
        ..
    ..
    output := try builder.new()
    defer output.free()
    metadata := try builder.new()
    defer metadata.free()
    reflectedTypes := try hm.new[bool](8, none)
    defer reflectedTypes.free()
    reflection := ReflectionEmission(output=addrof metadata, seen=addrof reflectedTypes)
    try output.appendBorrowed("; Magma module\n")
    try output.appendBorrowed("target triple = \"")
    try output.appendCopy(gl.targetTriple)
    try output.appendBorrowed("\"\n")
    try output.appendBorrowed("%type.error = type { ptr, i32, i16, i16 }\n")
    try output.appendBorrowed("%type.str = type { ptr, i64, ptr, ptr }\n")
    try output.appendBorrowed("%type.slice = type { ptr, i64 }\n")
    try emitStructLayout(addrof output, try coreRuntimeFunction("prototype"))
    try output.appendBorrowed("declare i32 @memcmp(ptr, ptr, i64)\n")
    if entry == none:
        try output.appendBorrowed("@magma.context.root = external thread_local global ptr\n")
    ..
    try output.appendBorrowed("declare void @llvm.assume(i1 noundef)\n")
    try output.appendBorrowed("declare void @llvm.trap()\n")
    try output.appendBorrowed("declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)\n")
    try output.appendBorrowed("declare i16 @llvm.bswap.i16(i16)\n")
    try output.appendBorrowed("declare i32 @llvm.bswap.i32(i32)\n")
    try output.appendBorrowed("declare i64 @llvm.bswap.i64(i64)\n")
    try output.appendBorrowed("declare i8 @llvm.bitreverse.i8(i8)\n")
    try output.appendBorrowed("declare i16 @llvm.bitreverse.i16(i16)\n")
    try output.appendBorrowed("declare i32 @llvm.bitreverse.i32(i32)\n")
    try output.appendBorrowed("declare i64 @llvm.bitreverse.i64(i64)\n")
    try output.appendBorrowed("declare i8 @llvm.ctpop.i8(i8)\n")
    try output.appendBorrowed("declare i16 @llvm.ctpop.i16(i16)\n")
    try output.appendBorrowed("declare i32 @llvm.ctpop.i32(i32)\n")
    try output.appendBorrowed("declare i64 @llvm.ctpop.i64(i64)\n")
    try output.appendBorrowed("declare i32 @llvm.ctlz.i32(i32, i1 immarg)\n")
    try output.appendBorrowed("declare i64 @llvm.ctlz.i64(i64, i1 immarg)\n")
    try output.appendBorrowed("declare i32 @llvm.cttz.i32(i32, i1 immarg)\n")
    try output.appendBorrowed("declare i64 @llvm.cttz.i64(i64, i1 immarg)\n")
    try emitStringGlobals(addrof output, file)
    # Emit named layouts first; LLVM permits forward references, but this
    # ordering also makes the resulting text easier to inspect.
    for i := 0 to file.astRoot.statements.count():
        globalStatement := try file.astRoot.statements.get(i)
        statement := nt.loadGlobalStatementNode(globalStatement)
        match addrof statement as globalValue:
        case nt.GlobalStmt.Struct:
            match globalValue.header.kind as headerKind:
            case nt.HeaderKind.Plain:
                try emitStruct(addrof output, globalValue.header.decl)
            case nt.HeaderKind.Templated:
                continue
            ..
        case nt.GlobalStmt.Union:
            declaration := try file.module.getDecl(globalValue.id)
            try emitUnionDefinition(addrof output, declaration)
        else:
            continue
        ..
    ..
    try emitVTablesForImplementations(addrof output, file, false)
    for i := 0 to file.specializations.count():
        specialization := try file.specializations.get(i)
        if not specialization.isFunction:
            try emitSpecializedStruct(addrof output, specialization)
        ..
    ..
    try appendImportedDeclarations(addrof output, file)
    if entry != none:
        try output.appendBorrowed("@magma.context.root = thread_local global ")
        try output.appendOwned(try mainContextType(file))
        try output.appendBorrowed(" zeroinitializer\n")
    ..
    for i := 0 to file.astRoot.statements.count():
        globalStatement := try file.astRoot.statements.get(i)
        statement := nt.loadGlobalStatementNode(globalStatement)
        match addrof statement as globalValue:
        case nt.GlobalStmt.ExternalFunction:
            try appendFunctionSignature(addrof output, globalValue.header.decl, globalValue.retType, false)
        case nt.GlobalStmt.Function:
            # Templated declarations are emitted from their checked concrete
            # specialization records, not from the open template body.
            match globalValue.header.kind as headerKind:
            case nt.HeaderKind.Templated:
                continue
            case nt.HeaderKind.Plain:
                try emitFunction(addrof output, addrof reflection, globalValue.header.decl, globalValue.retType, globalValue.body, traceSymbol)
            ..
        case nt.GlobalStmt.Method:
            method := nt.loadGlobalStatementNode(globalValue.methodBody)
            match addrof method as methodValue:
            case nt.GlobalStmt.Function:
                    if try methodHasGenericOwner(methodValue.header.decl):
                        continue
                    ..
                match methodValue.header.kind as methodHeaderKind:
                case nt.HeaderKind.Templated:
                    continue
                case nt.HeaderKind.Plain:
                    try emitFunction(addrof output, addrof reflection, methodValue.header.decl, methodValue.retType, methodValue.body, traceSymbol)
                ..
            else:
                throw "method body is not a function"
            ..
        case nt.GlobalStmt.LLVM:
            try output.appendCopy(globalValue.text)
            try output.appendBorrowed("\n")
        case nt.GlobalStmt.Variable:
            declaration := try file.module.getDecl(globalValue.id)
            try emitGlobal(addrof output, addrof reflection, declaration, globalValue.type, globalValue.initializer, globalValue.isGlobal, globalValue.isConst)
        else:
            continue
        ..
    ..
    for i := 0 to file.specializations.count():
        specialization := try file.specializations.get(i)
        if specialization.isFunction:
            try emitSpecializedFunction(addrof output, addrof reflection, specialization, traceSymbol)
        ..
    ..
    if entry != none:
        try appendMainEntryPoint(addrof output, file, entry)
    ..
    if metadata.totalBytes != 0:
        try output.appendOwned(try metadata.build())
    ..
    ret try output.build()
..
