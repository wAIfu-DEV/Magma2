mod link_checker

# Links parsed names to declarations and checks the complete parsed import
# graph before specialization work is drained.
# @author devan - Overall architecture
# @author codex (GPT6 Luna) - Completion, fixes

use "std:strings" strgs
use "std:builder" builder
use "std:path" path
use "std:list" ls
use "std:hash_map" hm
use "std:errors" errs
use "std:time" time
use "std:strconv" strconv
use "std:cast" cast
use "std:slices" slices
use "std:utf8" utf8

use "shared/filectx" fctx
use "shared/global" gl
use "shared/node_types" nt
use "shared/token_types" tkt
use "shared/comperr" comperr
use "shared/origin" org
use "decl_resolver" dclr
use "compiler_known" known

const MAX_SPECIALIZATIONS u64 = 10000

Checker(
    file fctx.FileCtx*
    module dclr.Module*
    coreModule dclr.Module*
    returnType nt.Type*
    loopDepth u64
    deferDepth u64
    tryDepth u64
    bindingParams dclr.DeclArray
    bindingTypes nt.TypePointerArray
    specializations nt.SpecializationPointerArray
    errors ls.List[comperr.CompErr]
    checkingSpecialization bool
    unsafeDepth u64
    callDiagnosticPos org.FilePos
    callDiagnosticStart u64
    callDiagnosticEnd u64
    hasCallDiagnosticSpan bool
    callArgumentSpans nt.NodeArray[nt.SourceSpan]
    callSignaturePos org.FilePos
    callSignatureFile fctx.FileCtx*
    hasCallDiagnostic bool
    failurePos org.FilePos
    hasFailurePos bool
    failureSourceStart u64
    failureSourceEnd u64
    hasFailureSourceSpan bool
)

CallResolution(kind nt.CallKind, target dclr.Decl*)

CallDiagnosticState(
    position org.FilePos
    sourceStart u64
    sourceEnd u64
    hasSourceSpan bool
    argumentSpans nt.NodeArray[nt.SourceSpan]
    signaturePos org.FilePos
    signatureFile fctx.FileCtx*
    active bool
)

saveCallDiagnostic(c Checker*) CallDiagnosticState:
    ret CallDiagnosticState(
        position=c.callDiagnosticPos,
        sourceStart=c.callDiagnosticStart,
        sourceEnd=c.callDiagnosticEnd,
        hasSourceSpan=c.hasCallDiagnosticSpan,
        argumentSpans=c.callArgumentSpans,
        signaturePos=c.callSignaturePos,
        signatureFile=c.callSignatureFile,
        active=c.hasCallDiagnostic,
    )
..

restoreCallDiagnostic(c Checker*, state CallDiagnosticState) void:
    c.callDiagnosticPos = state.position
    c.callDiagnosticStart = state.sourceStart
    c.callDiagnosticEnd = state.sourceEnd
    c.hasCallDiagnosticSpan = state.hasSourceSpan
    c.callArgumentSpans = state.argumentSpans
    c.callSignaturePos = state.signaturePos
    c.callSignatureFile = state.signatureFile
    c.hasCallDiagnostic = state.active
..

callTargetPosition(expression nt.Expr*, fallback org.FilePos) org.FilePos:
    if expression == none:
        ret fallback
    ..
    match expression as value:
    case nt.Expr.Named:
        ret value.sourcePos
    case nt.Expr.MemberAccess:
        ret callTargetPosition(value.member, fallback)
    case nt.Expr.GenericApply:
        ret callTargetPosition(value.owner, fallback)
    else:
        ret fallback
    ..
..

makeNodeType(c Checker*, value nt.Type) !nt.Type*:
    id := try c.file.astNodes.push(try value.proto[nt.Node]())
    node := try c.file.astNodes.get(id)
    ret try node.implBorrow[nt.Type]()
..

setCallFailureContext(c Checker*, expression nt.Expr*) !void:
    if expression == none:
        ret
    ..
    c.hasCallDiagnostic = false
    c.hasCallDiagnosticSpan = false
    c.callArgumentSpans = nt.emptySourceSpanArray()
    c.callSignatureFile = none
    match expression as value:
    case nt.Expr.DirectCall:
        c.callDiagnosticPos = value.sourcePos
        if value.decl != none:
            c.callSignaturePos = value.decl.sourcePos
            c.callSignatureFile = try gl.files.get(value.decl.module.path)
            c.hasCallDiagnostic = true
        ..
    case nt.Expr.TemplatedDirectCall:
        c.callDiagnosticPos = value.sourcePos
        if value.decl != none:
            c.callSignaturePos = value.decl.sourcePos
            c.callSignatureFile = try gl.files.get(value.decl.module.path)
            c.hasCallDiagnostic = true
        ..
    case nt.Expr.IndirectCall:
        c.callDiagnosticPos = callTargetPosition(value.owner, value.sourcePos)
        c.callDiagnosticStart = value.sourceStart
        c.callDiagnosticEnd = value.sourceEnd
        c.hasCallDiagnosticSpan = value.sourceEnd > value.sourceStart
        c.callArgumentSpans = value.argumentSpans
        declaration := callableDeclaration(expression)
        if declaration != none:
            c.callSignaturePos = declaration.sourcePos
            c.callSignatureFile = try gl.files.get(declaration.module.path)
            c.hasCallDiagnostic = true
        ..
    case nt.Expr.TemplatedIndirectCall:
        c.callDiagnosticPos = callTargetPosition(value.owner, value.sourcePos)
        c.callDiagnosticStart = value.sourceStart
        c.callDiagnosticEnd = value.sourceEnd
        c.hasCallDiagnosticSpan = value.sourceEnd > value.sourceStart
        c.callArgumentSpans = value.argumentSpans
        declaration := callableDeclaration(expression)
        if declaration != none:
            c.callSignaturePos = declaration.sourcePos
            c.callSignatureFile = try gl.files.get(declaration.module.path)
            c.hasCallDiagnostic = true
        ..
    case nt.Expr.Try:
        try setCallFailureContext(c, value.call)
    case nt.Expr.Move:
        try setCallFailureContext(c, value.operand)
    else:
        c.hasCallDiagnostic = false
    ..
..

cloneName(c Checker*, source nt.Name*) !nt.Name*:
    if source == none:
        ret none
    ..
    match source as value:
    case nt.Name.Simple:
        id := try c.file.astNodes.push(try nt.Name.Simple(name=value.name).proto[nt.Node]())
        node := try c.file.astNodes.get(id)
        ret try node.implBorrow[nt.Name]()
    case nt.Name.Composite:
        names := nt.emptyStringArray()
        for i := 0 to value.names.count():
            try names.pushRight(ctx.alloc, try value.names.get(i))
        ..
        id := try c.file.astNodes.push(try nt.Name.Composite(names=move names).proto[nt.Node]())
        node := try c.file.astNodes.get(id)
        ret try node.implBorrow[nt.Name]()
    ..
    throw "cannot clone name node"
..

cloneType(c Checker*, source nt.Type*) !nt.Type*:
    if source == none:
        ret none
    ..
    match source as value:
    case nt.Type.Named:
        primitive := value.primitive
        if primitive == nt.PrimitiveType.Unresolved && value.name != none:
            match value.name as simpleName:
            case nt.Name.Simple:
                primitive = primitiveTypeForName(simpleName.name)
            else:
                primitive = nt.PrimitiveType.Unresolved
            ..
        ..
        ret try makeNodeType(c, nt.Type.Named(name=try cloneName(c, value.name), decl=value.decl, primitive=primitive))
    case nt.Type.Pointer:
        ret try makeNodeType(c, nt.Type.Pointer(toType=try cloneType(c, value.toType)))
    case nt.Type.Templated:
        args := nt.emptyTypeArray()
        for i := 0 to value.args.count():
            try args.pushRight(ctx.alloc, try cloneType(c, value.args.get(i)))
        ..
        ret try makeNodeType(c, nt.Type.Templated(owner=try cloneType(c, value.owner), args=move args))
    case nt.Type.Slice:
        ret try makeNodeType(c, nt.Type.Slice(ofType=try cloneType(c, value.ofType)))
    case nt.Type.Owned:
        ret try makeNodeType(c, nt.Type.Owned(ofType=try cloneType(c, value.ofType)))
    case nt.Type.Throwing:
        ret try makeNodeType(c, nt.Type.Throwing(ofType=try cloneType(c, value.ofType)))
    case nt.Type.Function:
        args := nt.emptyTypeArray()
        for i := 0 to value.args.count():
            try args.pushRight(ctx.alloc, try cloneType(c, value.args.get(i)))
        ..
        ret try makeNodeType(c, nt.Type.Function(args=move args, returnType=try cloneType(c, value.returnType), noContext=value.noContext))
    case nt.Type.CompilerKnown:
        ret try makeNodeType(c, nt.Type.CompilerKnown(name=value.name, resolvedValue=value.resolvedValue))
    case nt.Type.IntAny:
        ret try makeNodeType(c, nt.Type.IntAny())
    case nt.Type.FloatAny:
        ret try makeNodeType(c, nt.Type.FloatAny())
    case nt.Type.Void:
        ret try makeNodeType(c, nt.Type.Void(x=value.x))
    ..
    throw "cannot clone type node"
..

cloneLiteral(c Checker*, source nt.Literal*) !nt.Literal*:
    if source == none:
        ret none
    ..
    local := nt.loadLiteralNode(source)
    id u64 = 0
    match local as value:
    case nt.Literal.None:
        id = try c.file.astNodes.push(try nt.Literal.None().proto[nt.Node]())
    case nt.Literal.String:
        id = try c.file.astNodes.push(try nt.Literal.String(value=value.value).proto[nt.Node]())
    case nt.Literal.Number:
        id = try c.file.astNodes.push(try nt.Literal.Number(value=value.value).proto[nt.Node]())
    case nt.Literal.HexNumber:
        id = try c.file.astNodes.push(try nt.Literal.HexNumber(value=value.value).proto[nt.Node]())
    case nt.Literal.Boolean:
        id = try c.file.astNodes.push(try nt.Literal.Boolean(value=value.value).proto[nt.Node]())
    case nt.Literal.Char8:
        id = try c.file.astNodes.push(try nt.Literal.Char8(value=value.value).proto[nt.Node]())
    case nt.Literal.Char32:
        id = try c.file.astNodes.push(try nt.Literal.Char32(value=value.value).proto[nt.Node]())
    ..
    node := try c.file.astNodes.get(id)
    ret try node.implBorrow[nt.Literal]()
..

cloneExpression(c Checker*, source nt.Expr*) !nt.Expr*:
    if source == none:
        ret none
    ..
    match source as value:
    case nt.Expr.Empty:
        ret try makeNodeExpression(c, nt.Expr.Empty())
    case nt.Expr.Literal:
        ret try makeNodeExpression(c, nt.Expr.Literal(type=try cloneType(c, value.type), literal=try cloneLiteral(c, value.literal), sourcePos=value.sourcePos, sourceStart=value.sourceStart, sourceEnd=value.sourceEnd))
    case nt.Expr.Zero:
        ret try makeNodeExpression(c, nt.Expr.Zero(type=try cloneType(c, value.type), sourcePos=value.sourcePos))
    case nt.Expr.Named:
        ret try makeNodeExpression(c, nt.Expr.Named(type=try cloneType(c, value.type), name=value.name, decl=value.decl, category=value.category, sourcePos=value.sourcePos))
    case nt.Expr.EnumVariant:
        ret try makeNodeExpression(c, nt.Expr.EnumVariant(type=try cloneType(c, value.type), name=value.name, decl=value.decl, sourcePos=value.sourcePos))
    case nt.Expr.InferredStructConstructor:
        arguments := nt.emptyExpressionArray()
        for i := 0 to value.args.count():
            try arguments.pushRight(ctx.alloc, try cloneExpression(c, value.args.get(i)))
        ..
        ret try makeNodeExpression(c, nt.Expr.InferredStructConstructor(type=try cloneType(c, value.type), decl=value.decl, args=move arguments, sourcePos=value.sourcePos))
    case nt.Expr.MemberAccess:
        ret try makeNodeExpression(c, nt.Expr.MemberAccess(type=try cloneType(c, value.type), owner=try cloneExpression(c, value.owner), member=try cloneExpression(c, value.member), category=value.category, isProtoMethod=value.isProtoMethod, dotEnd=value.dotEnd, memberSpan=value.memberSpan, memberCandidates=nt.emptyNodeArray[nt.MemberCandidate]()))
    case nt.Expr.Subscript:
        ret try makeNodeExpression(c, nt.Expr.Subscript(type=try cloneType(c, value.type), owner=try cloneExpression(c, value.owner), index=try cloneExpression(c, value.index), category=value.category, genericReference=value.genericReference, genericTypeArg=try cloneType(c, value.genericTypeArg)))
    case nt.Expr.Array:
        indices := nt.emptyIndexArray()
        for i := 0 to value.resolvedIndices.count():
            try indices.pushRight(ctx.alloc, try value.resolvedIndices.get(i))
        ..
        ret try makeNodeExpression(c, nt.Expr.Array(type=try cloneType(c, value.type), length=try cloneExpression(c, value.length), inferLength=value.inferLength, resolvedLength=value.resolvedLength, hasResolvedLength=value.hasResolvedLength, resolvedIndices=move indices))
    case nt.Expr.Embed:
        ret try makeNodeExpression(c, nt.Expr.Embed(path=value.path))
    case nt.Expr.CompilerKnown:
        ret try makeNodeExpression(c, nt.Expr.CompilerKnown(name=value.name, resolvedValue=value.resolvedValue))
    case nt.Expr.NumberCast:
        ret try makeNodeExpression(c, nt.Expr.NumberCast(type=try cloneType(c, value.type), sourceType=try cloneType(c, value.sourceType), operand=try cloneExpression(c, value.operand), kind=value.kind, operation=value.operation))
    case nt.Expr.InlineLLVM:
        arguments := nt.emptyExpressionArray()
        for i := 0 to value.args.count():
            try arguments.pushRight(ctx.alloc, try cloneExpression(c, value.args.get(i)))
        ..
        ret try makeNodeExpression(c, nt.Expr.InlineLLVM(type=try cloneType(c, value.type), operation=value.operation, args=move arguments))
    case nt.Expr.VarDef:
        ret try makeNodeExpression(c, nt.Expr.VarDef(type=try cloneType(c, value.type), name=value.name, decl=value.decl, boundedCount=value.boundedCount, sourcePos=value.sourcePos))
    case nt.Expr.VarDefAssign:
        ret try makeNodeExpression(c, nt.Expr.VarDefAssign(type=try cloneType(c, value.type), name=value.name, assignment=try cloneExpression(c, value.assignment), decl=value.decl, sourcePos=value.sourcePos))
    case nt.Expr.VarDefAssignDestructure:
        ret try makeNodeExpression(c, nt.Expr.VarDefAssignDestructure(type=try cloneType(c, value.type), nameValue=value.nameValue, nameError=value.nameError, call=try cloneExpression(c, value.call), valueDecl=value.valueDecl, errorDecl=value.errorDecl))
    case nt.Expr.TypeInfo:
        ret try makeNodeExpression(c, nt.Expr.TypeInfo(type=try cloneType(c, value.type), operand=try cloneType(c, value.operand)))
    case nt.Expr.Sizeof:
        ret try makeNodeExpression(c, nt.Expr.Sizeof(type=try cloneType(c, value.type), operand=try cloneType(c, value.operand)))
    case nt.Expr.Unary:
        ret try makeNodeExpression(c, nt.Expr.Unary(type=try cloneType(c, value.type), op=value.op, operand=try cloneExpression(c, value.operand), category=value.category, floatingPoint=value.floatingPoint))
    case nt.Expr.Move:
        ret try makeNodeExpression(c, nt.Expr.Move(type=try cloneType(c, value.type), operand=try cloneExpression(c, value.operand)))
    case nt.Expr.Binary:
        ret try makeNodeExpression(c, nt.Expr.Binary(type=try cloneType(c, value.type), op=value.op, left=try cloneExpression(c, value.left), right=try cloneExpression(c, value.right), sourcePos=value.sourcePos, protoEquality=value.protoEquality, stringEquality=value.stringEquality, floatingPoint=value.floatingPoint, unsignedOperation=value.unsignedOperation))
    case nt.Expr.DirectCall:
        args := nt.emptyExpressionArray()
        typeArgs := nt.emptyTypeArray()
        for i := 0 to value.args.count():
            try args.pushRight(ctx.alloc, try cloneExpression(c, value.args.get(i)))
        ..
        for i := 0 to value.typeArgs.count():
            try typeArgs.pushRight(ctx.alloc, try cloneType(c, value.typeArgs.get(i)))
        ..
        ret try makeNodeExpression(c, nt.Expr.DirectCall(type=try cloneType(c, value.type), decl=value.decl, args=move args, typeArgs=move typeArgs, sourcePos=value.sourcePos, callKind=value.callKind))
    case nt.Expr.TemplatedDirectCall:
        args := nt.emptyExpressionArray()
        typeArgs := nt.emptyTypeArray()
        for i := 0 to value.args.count():
            try args.pushRight(ctx.alloc, try cloneExpression(c, value.args.get(i)))
        ..
        for i := 0 to value.typeArgs.count():
            try typeArgs.pushRight(ctx.alloc, try cloneType(c, value.typeArgs.get(i)))
        ..
        ret try makeNodeExpression(c, nt.Expr.TemplatedDirectCall(type=try cloneType(c, value.type), decl=value.decl, args=move args, typeArgs=move typeArgs, sourcePos=value.sourcePos, callKind=value.callKind))
    case nt.Expr.IndirectCall:
        args := nt.emptyExpressionArray()
        argumentSpans := nt.emptySourceSpanArray()
        typeArgs := nt.emptyTypeArray()
        for i := 0 to value.args.count():
            try args.pushRight(ctx.alloc, try cloneExpression(c, value.args.get(i)))
        ..
        for i := 0 to value.typeArgs.count():
            try typeArgs.pushRight(ctx.alloc, try cloneType(c, value.typeArgs.get(i)))
        ..
        for i := 0 to value.argumentSpans.count():
            try argumentSpans.pushRight(ctx.alloc, value.argumentSpans.get(i))
        ..
        ret try makeNodeExpression(c, nt.Expr.IndirectCall(type=try cloneType(c, value.type), owner=try cloneExpression(c, value.owner), args=move args, argumentSpans=move argumentSpans, typeArgs=move typeArgs, sourcePos=value.sourcePos, sourceStart=value.sourceStart, sourceEnd=value.sourceEnd, callKind=value.callKind, target=value.target))
    case nt.Expr.TemplatedIndirectCall:
        args := nt.emptyExpressionArray()
        argumentSpans := nt.emptySourceSpanArray()
        typeArgs := nt.emptyTypeArray()
        for i := 0 to value.args.count():
            try args.pushRight(ctx.alloc, try cloneExpression(c, value.args.get(i)))
        ..
        for i := 0 to value.typeArgs.count():
            try typeArgs.pushRight(ctx.alloc, try cloneType(c, value.typeArgs.get(i)))
        ..
        for i := 0 to value.argumentSpans.count():
            try argumentSpans.pushRight(ctx.alloc, value.argumentSpans.get(i))
        ..
        ret try makeNodeExpression(c, nt.Expr.TemplatedIndirectCall(type=try cloneType(c, value.type), owner=try cloneExpression(c, value.owner), args=move args, argumentSpans=move argumentSpans, typeArgs=move typeArgs, sourcePos=value.sourcePos, sourceStart=value.sourceStart, sourceEnd=value.sourceEnd, callKind=value.callKind, target=value.target))
    case nt.Expr.GenericApply:
        typeArgs := nt.emptyTypeArray()
        for i := 0 to value.typeArgs.count():
            try typeArgs.pushRight(ctx.alloc, try cloneType(c, value.typeArgs.get(i)))
        ..
        ret try makeNodeExpression(c, nt.Expr.GenericApply(type=try cloneType(c, value.type), owner=try cloneExpression(c, value.owner), typeArgs=move typeArgs))
    case nt.Expr.Try:
        ret try makeNodeExpression(c, nt.Expr.Try(type=try cloneType(c, value.type), call=try cloneExpression(c, value.call), sourcePos=value.sourcePos, sourceStart=value.sourceStart, sourceEnd=value.sourceEnd))
    case nt.Expr.Assign:
        ret try makeNodeExpression(c, nt.Expr.Assign(type=try cloneType(c, value.type), assignee=try cloneExpression(c, value.assignee), expr=try cloneExpression(c, value.expr), sourcePos=value.sourcePos, resolvedFieldIndex=value.resolvedFieldIndex, hasResolvedFieldIndex=value.hasResolvedFieldIndex, isCallDesignator=value.isCallDesignator))
    case nt.Expr.Return:
        ret try makeNodeExpression(c, nt.Expr.Return(expr=try cloneExpression(c, value.expr), sourcePos=value.sourcePos))
    case nt.Expr.Throw:
        ret try makeNodeExpression(c, nt.Expr.Throw(expr=try cloneExpression(c, value.expr), sourcePos=value.sourcePos))
    ..
    throw "cannot clone expression node"
..

makeNodeExpression(c Checker*, value nt.Expr) !nt.Expr*:
    id := try c.file.astNodes.push(try value.proto[nt.Node]())
    node := try c.file.astNodes.get(id)
    ret try node.implBorrow[nt.Expr]()
..

cloneCase(c Checker*, source nt.MatchCase*) !nt.MatchCase*:
    if source == none:
        ret none
    ..
    local nt.MatchCase
    unsafe:
        local = *source
    ..
    ret try makeNodeCase(c, nt.MatchCase(variant=try cloneName(c, local.variant), decl=local.decl, body=try cloneStatement(c, local.body)))
..

makeNodeCase(c Checker*, value nt.MatchCase) !nt.MatchCase*:
    id := try c.file.astNodes.push(try value.proto[nt.Node]())
    node := try c.file.astNodes.get(id)
    ret try node.implBorrow[nt.MatchCase]()
..

cloneStatement(c Checker*, source nt.Stmt*) !nt.Stmt*:
    if source == none:
        ret none
    ..
    match source as value:
    case nt.Stmt.Body:
        statements := nt.emptyStatementArray()
        for i := 0 to value.statements.count():
            try statements.pushRight(ctx.alloc, try cloneStatement(c, value.statements.get(i)))
        ..
        ret try makeNodeStatement(c, nt.Stmt.Body(statements=move statements, scope=value.scope))
    case nt.Stmt.Expression:
        ret try makeNodeStatement(c, nt.Stmt.Expression(expr=try cloneExpression(c, value.expr)))
    case nt.Stmt.Break:
        ret try makeNodeStatement(c, nt.Stmt.Break())
    case nt.Stmt.Continue:
        ret try makeNodeStatement(c, nt.Stmt.Continue())
    case nt.Stmt.Defer:
        ret try makeNodeStatement(c, nt.Stmt.Defer(expr=try cloneExpression(c, value.expr), body=try cloneStatement(c, value.body)))
    case nt.Stmt.OnError:
        ret try makeNodeStatement(c, nt.Stmt.OnError(expr=try cloneExpression(c, value.expr), body=try cloneStatement(c, value.body)))
    case nt.Stmt.Unsafe:
        ret try makeNodeStatement(c, nt.Stmt.Unsafe(expr=try cloneExpression(c, value.expr), body=try cloneStatement(c, value.body)))
    case nt.Stmt.Bounded:
        predicates := nt.emptyExpressionArray()
        pointers := nt.emptyExpressionArray()
        extents := nt.emptyExpressionArray()
        for i := 0 to value.predicates.count():
            try predicates.pushRight(ctx.alloc, try cloneExpression(c, value.predicates.get(i)))
        ..
        for i := 0 to value.pointers.count():
            try pointers.pushRight(ctx.alloc, try cloneExpression(c, value.pointers.get(i)))
        ..
        for i := 0 to value.extents.count():
            try extents.pushRight(ctx.alloc, try cloneExpression(c, value.extents.get(i)))
        ..
        ret try makeNodeStatement(c, nt.Stmt.Bounded(predicates=move predicates, pointers=move pointers, extents=move extents, body=try cloneStatement(c, value.body)))
    case nt.Stmt.Match:
        cases := nt.emptyMatchCaseArray()
        for i := 0 to value.cases.count():
            try cases.pushRight(ctx.alloc, try cloneCase(c, value.cases.get(i)))
        ..
        ret try makeNodeStatement(c, nt.Stmt.Match(expression=try cloneExpression(c, value.expression), binding=value.binding, bindingDecl=value.bindingDecl, cases=move cases, elseBody=try cloneStatement(c, value.elseBody), pointerMode=value.pointerMode))
    case nt.Stmt.LLVM:
        ret try makeNodeStatement(c, nt.Stmt.LLVM(text=value.text))
    case nt.Stmt.If:
        ret try makeNodeStatement(c, nt.Stmt.If(condition=try cloneExpression(c, value.condition), body=try cloneStatement(c, value.body), next=try cloneStatement(c, value.next), sourcePos=value.sourcePos))
    case nt.Stmt.Elif:
        ret try makeNodeStatement(c, nt.Stmt.Elif(condition=try cloneExpression(c, value.condition), body=try cloneStatement(c, value.body), next=try cloneStatement(c, value.next), sourcePos=value.sourcePos))
    case nt.Stmt.Else:
        ret try makeNodeStatement(c, nt.Stmt.Else(body=try cloneStatement(c, value.body)))
    case nt.Stmt.Loop:
        ret try makeNodeStatement(c, nt.Stmt.Loop(condition=try cloneExpression(c, value.condition), body=try cloneStatement(c, value.body), sourcePos=value.sourcePos))
    case nt.Stmt.ForLoop:
        ret try makeNodeStatement(c, nt.Stmt.ForLoop(index=try cloneExpression(c, value.index), bound=try cloneExpression(c, value.bound), body=try cloneStatement(c, value.body), scope=value.scope))
    ..
    throw "cannot clone statement node"
..

makeNodeStatement(c Checker*, value nt.Stmt) !nt.Stmt*:
    id := try c.file.astNodes.push(try value.proto[nt.Node]())
    node := try c.file.astNodes.get(id)
    ret try node.implBorrow[nt.Stmt]()
..

cloneHeader(c Checker*, source nt.Header*) !nt.Header*:
    if source == none:
        ret none
    ..
    fields := nt.emptyExpressionArray()
    for i := 0 to source.fields.count():
        try fields.pushRight(ctx.alloc, try cloneExpression(c, source.fields.get(i)))
    ..
    kind := source.kind
    match kind as headerKind:
    case nt.HeaderKind.Plain:
        kind = nt.HeaderKind.Plain()
    case nt.HeaderKind.Templated:
        args := nt.emptyTypeArray()
        for i := 0 to headerKind.typeArgs.count():
            try args.pushRight(ctx.alloc, try cloneType(c, headerKind.typeArgs.get(i)))
        ..
        kind = nt.HeaderKind.Templated(typeArgs=move args)
    ..
    id := try c.file.astNodes.push(try nt.Header(decl=source.decl, scope=source.scope, name=source.name, fields=move fields, kind=kind).proto[nt.Node]())
    node := try c.file.astNodes.get(id)
    ret try node.implBorrow[nt.Header]()
..

primitiveTypeForName(name str) nt.PrimitiveType:
    if name == "ptr": ret nt.PrimitiveType.Pointer ..
    if name == "void": ret nt.PrimitiveType.Void ..
    if name == "bool": ret nt.PrimitiveType.Bool ..
    if name == "i8": ret nt.PrimitiveType.I8 ..
    if name == "i16": ret nt.PrimitiveType.I16 ..
    if name == "i32": ret nt.PrimitiveType.I32 ..
    if name == "i64": ret nt.PrimitiveType.I64 ..
    if name == "i128": ret nt.PrimitiveType.I128 ..
    if name == "u8": ret nt.PrimitiveType.U8 ..
    if name == "u16": ret nt.PrimitiveType.U16 ..
    if name == "u32": ret nt.PrimitiveType.U32 ..
    if name == "u64": ret nt.PrimitiveType.U64 ..
    if name == "u128": ret nt.PrimitiveType.U128 ..
    if name == "f16": ret nt.PrimitiveType.F16 ..
    if name == "f32": ret nt.PrimitiveType.F32 ..
    if name == "f64": ret nt.PrimitiveType.F64 ..
    if name == "f128": ret nt.PrimitiveType.F128 ..
    if name == "str": ret nt.PrimitiveType.String ..
    if name == "error": ret nt.PrimitiveType.Error ..
    if name == "slice": ret nt.PrimitiveType.Slice ..
    if name == "none": ret nt.PrimitiveType.None ..
    ret nt.PrimitiveType.Unresolved
..

makeSimpleType(c Checker*, name str) !nt.Type*:
    nameId := try c.file.astNodes.push(try nt.Name.Simple(name=name).proto[nt.Node]())
    nameNode := try c.file.astNodes.get(nameId)
    namePtr := try nameNode.implBorrow[nt.Name]()
    ret try makeNodeType(c, nt.Type.Named(name=namePtr, decl=none, primitive=primitiveTypeForName(name)))
..

makePointerType(c Checker*, base nt.Type*) !nt.Type*:
    ret try makeNodeType(c, nt.Type.Pointer(toType=base))
..

makeSliceType(c Checker*, base nt.Type*) !nt.Type*:
    ret try makeNodeType(c, nt.Type.Slice(ofType=base))
..

simpleTypeName(t nt.Type*) str:
    if t == none:
        ret ""
    ..
    match t as value:
    case nt.Type.Named:
        if value.name == none:
            ret ""
        ..
        match value.name as name:
        case nt.Name.Simple:
            ret name.name
        else:
            ret ""
        ..
    else:
        ret ""
    ..
..

simpleTypeNameIs(type nt.Type*, name str) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Named:
        ret simpleTypeName(type) == name
    else:
        ret false
    ..
..

isStringValueType(type nt.Type*, depth u64) bool:
    if type == none || depth > 64:
        ret false
    ..
    match type as value:
    case nt.Type.Owned:
        ret isStringValueType(value.ofType, depth + 1)
    case nt.Type.Named:
        if value.primitive == nt.PrimitiveType.String:
            ret true
        ..
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret isStringValueType(declaration.target, depth + 1)
            case dclr.DeclKind.Enum:
                ret isStringValueType(declaration.backing, depth + 1)
            else:
                ret false
            ..
        ..
        ret false
    else:
        ret false
    ..
..

canonicalTypeName(type nt.Type*, depth u64) str:
    if type == none || depth > 64:
        ret ""
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret canonicalTypeName(declaration.target, depth + 1)
            else:
                ret simpleTypeName(type)
            ..
        ..
        ret simpleTypeName(type)
    else:
        ret ""
    ..
..

typeShape(type nt.Type*) !str:
    if type == none:
        ret "<missing>"
    ..
    match type as value:
    case nt.Type.Named:
        name := try typeBaseName(type)
        if name == "":
            ret "named"
        ..
        if value.decl != none && value.decl.module != none:
            moduleName := try strgs.concat("@", value.decl.module.path)
            defer moduleName.free()
            ret try strgs.concat(name, moduleName)
        ..
        ret name
    case nt.Type.Pointer:
        ret try strgs.concat(try typeShape(value.toType), "*")
    case nt.Type.Slice:
        ret try strgs.concat(try typeShape(value.ofType), "[]")
    case nt.Type.Owned:
        ret try strgs.concat("$", try typeShape(value.ofType))
    case nt.Type.Throwing:
        ret try strgs.concat("!", try typeShape(value.ofType))
    case nt.Type.Templated:
        ret try typeBaseName(value.owner)
    case nt.Type.Function:
        ret "function"
    case nt.Type.Void:
        ret "void"
    case nt.Type.CompilerKnown:
        ret value.name
    case nt.Type.IntAny:
        ret "intAny"
    case nt.Type.FloatAny:
        ret "floatAny"
    ..
    ret "unknown"
..

stripOwnedType(type nt.Type*) nt.Type*:
    if type == none:
        ret none
    ..
    match type as value:
    case nt.Type.Owned:
        ret value.ofType
    else:
        ret type
    ..
..

isBuiltinType(name str) bool:
    if name == "void" || name == "bool" || name == "str" || name == "error" || name == "ptr" || name == "slice" || name == "none":
        ret true
    ..
    if name == "i8" || name == "i16" || name == "i32" || name == "i64" || name == "i128":
        ret true
    ..
    if name == "u8" || name == "u16" || name == "u32" || name == "u64" || name == "u128":
        ret true
    ..
    ret name == "f16" || name == "f32" || name == "f64" || name == "f128"
..

isTypeDecl(declaration dclr.Decl*) bool:
    kind := declaration.kind
    match kind as value:
    case dclr.DeclKind.Struct:
        ret true
    case dclr.DeclKind.Alias:
        ret true
    case dclr.DeclKind.Enum:
        ret true
    case dclr.DeclKind.Proto:
        ret true
    case dclr.DeclKind.Union:
        ret true
    case dclr.DeclKind.UnionVariant:
        ret true
    case dclr.DeclKind.TypeParameter:
        ret true
    else:
        ret false
    ..
..


resolveName(c Checker*, name str, scope dclr.Scope*) !dclr.Decl*:
    if scope != none:
        declaration, lookupErr := scope.getDeclFromName(name)
        if lookupErr.nok():
            # Some declaration scopes (notably scopes reconstructed for a
            # specialization) do not retain their module parent. Module level
            # declarations are still visible there, so consult the owning
            # module before reporting an unresolved local name.
            if c.module != none:
                moduleDeclaration, moduleErr := c.module.getDeclFromName(name)
                if moduleErr.ok():
                    ret moduleDeclaration
                ..
            ..
            if (isBuiltinType(name) || name == "TypeInfo" || name == "FieldInfo") && c.coreModule != none:
                coreDeclaration, coreErr := c.coreModule.getDeclFromName(name)
                if coreErr.ok():
                    ret coreDeclaration
                ..
            ..
            throw try strgs.concat("name is not declared in scope: ", name)
        ..
        ret declaration
    ..
    declaration, lookupErr := c.module.getDeclFromName(name)
    if lookupErr.nok():
        if (isBuiltinType(name) || name == "TypeInfo" || name == "FieldInfo") && c.coreModule != none:
            coreDeclaration, coreErr := c.coreModule.getDeclFromName(name)
            if coreErr.ok():
                ret coreDeclaration
            ..
        ..
        throw try strgs.concat("name is not declared in module: ", name)
    ..
    ret declaration
..

fileForScope(c Checker*, scope dclr.Scope*) !fctx.FileCtx*:
    if scope != none && scope.module != none:
        if c.module != none && scope.module.path == c.module.path:
            ret c.file
        ..
        ret try gl.files.get(scope.module.path)
    ..
    ret c.file
..

isImportedAlias(c Checker*, name str, scope dclr.Scope*) !bool:
    file := try fileForScope(c, scope)
    ret file.importAlias.contains(name)
..

checkVisibleInModule(c Checker*, declaration dclr.Decl*, accessingModule dclr.Module*) !void:
    sameModule := declaration.module == accessingModule
    if not sameModule && declaration.module != none && accessingModule != none:
        sameModule = strgs.compare(declaration.module.path, accessingModule.path)
    ..
    sameCoreModule := declaration.module == c.coreModule
    if not sameCoreModule && declaration.module != none && c.coreModule != none:
        sameCoreModule = strgs.compare(declaration.module.path, c.coreModule.path)
    ..
    if sameModule || sameCoreModule || declaration.isPublic:
        ret
    ..
    match declaration.kind as member:
    case dclr.DeclKind.EnumVariant:
        match member.type as variantType:
        case nt.Type.Named:
            if variantType.decl != none && variantType.decl.isPublic:
                ret
            ..
        else:
            declaration = declaration
        ..
    case dclr.DeclKind.Function:
        ownerEnd, ownerEndErr := strgs.findByte(member.name, 46)
        if ownerEndErr.ok():
            ownerName := try strgs.substring(member.name, 0, ownerEnd)
            defer ownerName.free()
            ownerDecl, ownerErr := declaration.module.getDeclFromName(ownerName)
            if ownerErr.ok() && ownerDecl.isPublic:
                match ownerDecl.kind as owner:
                case dclr.DeclKind.Struct:
                    ret
                case dclr.DeclKind.Union:
                    ret
                case dclr.DeclKind.Enum:
                    ret
                case dclr.DeclKind.Proto:
                    ret
                else:
                    ownerDecl = ownerDecl
                ..
            ..
        ..
    else:
        declaration = declaration
    ..
    throw "cannot access a private declaration from another module"
..

checkVisible(c Checker*, declaration dclr.Decl*) !void:
    try checkVisibleInModule(c, declaration, c.module)
..

checkVisibleAt(c Checker*, declaration dclr.Decl*, position org.FilePos) !void:
    failure := checkVisible(c, declaration)
    if failure.nok():
        c.failurePos = position
        c.hasFailurePos = true
        c.hasCallDiagnostic = false
        throw failure
    ..
..

resolveCompositeName(c Checker*, name nt.Name.Composite*, scope dclr.Scope*) !dclr.Decl*:
    if name.names.count() == 0:
        throw "empty composite name"
    ..
    first := try name.names.get(0)
    file := try fileForScope(c, scope)
    imported := try isImportedAlias(c, first, scope)
    parent dclr.Decl* = none
    module dclr.Module* = none
    if imported:
        importPath, importErr := file.importAlias.get(first)
        if importErr.nok():
            throw "import alias is not registered"
        ..
        resolvedModule, moduleErr := dclr.getModuleFromPath(importPath)
        if moduleErr.nok():
            throw "imported module is not registered"
        ..
        module = resolvedModule
    else:
        parent = try resolveName(c, first, scope)
    ..

    for i := 1 to name.names.count():
        part := try name.names.get(i)
        if module != none:
            resolvedDeclaration, declarationErr := module.getDeclFromName(part)
            if declarationErr.nok():
                reexported := try publicImportedModule(module, part)
                if reexported == none:
                    throw "imported declaration is not registered"
                ..
                parent = none
                module = reexported
                continue
            ..
            parent = resolvedDeclaration
            accessingModule := c.module
            if scope != none:
                accessingModule = scope.module
            ..
            if module != accessingModule:
                try checkVisibleInModule(c, parent, accessingModule)
            ..
            module = none
        else:
            parent = try parent.access(part)
        ..
    ..
    if parent == none:
        throw "could not resolve composite name"
    ..
    ret parent
..

resolveNamedDecl(c Checker*, name nt.Name*, scope dclr.Scope*) !dclr.Decl*:
    match name as value:
    case nt.Name.Simple:
        ret try resolveName(c, value.name, scope)
    case nt.Name.Composite:
        ret try resolveCompositeName(c, value, scope)
    ..
    throw "invalid name node"
..

appendExpressionNameParts(expression nt.Expr*, names nt.NodeArray[str]*) !void:
    if expression == none:
        throw "generic type name is incomplete"
    ..
    match expression as value:
    case nt.Expr.Named:
        try names.pushRight(ctx.alloc, value.name)
    case nt.Expr.MemberAccess:
        try appendExpressionNameParts(value.owner, names)
        match value.member as name:
        case nt.Expr.Named:
            try names.pushRight(ctx.alloc, name.name)
        else:
            throw "generic type name is incomplete"
        ..
    case nt.Expr.Subscript:
        throw "generic argument is not a type: composite path contains a subscript"
    case nt.Expr.IndirectCall:
        throw "generic argument is not a type: composite path contains a call"
    case nt.Expr.TemplatedIndirectCall:
        throw "generic argument is not a type: composite path contains a generic call"
    case nt.Expr.Unary:
        throw "generic argument is not a type: composite path contains a unary expression"
    case nt.Expr.Move:
        throw "generic argument is not a type: composite path contains a move"
    case nt.Expr.Try:
        throw "generic argument is not a type: composite path contains a try expression"
    case nt.Expr.Binary:
        throw "generic argument is not a type: composite path contains a binary expression"
    case nt.Expr.GenericApply:
        throw "generic argument is not a type: composite path contains a generic application"
    else:
        throw "generic argument is not a type: composite path contains another expression"
    ..
..

expressionIsDottedName(expression nt.Expr*) bool:
    if expression == none:
        ret false
    ..
    match expression as value:
    case nt.Expr.Named:
        ret true
    case nt.Expr.MemberAccess:
        match value.member as name:
        case nt.Expr.Named:
            ret expressionIsDottedName(value.owner)
        else:
            ret false
        ..
    else:
        ret false
    ..
..

expressionFirstName(expression nt.Expr*) str:
    if expression == none:
        ret ""
    ..
    match expression as value:
    case nt.Expr.Named:
        ret value.name
    case nt.Expr.MemberAccess:
        ret expressionFirstName(value.owner)
    else:
        ret ""
    ..
..

expressionLooksLikeType(c Checker*, expression nt.Expr*, scope dclr.Scope*) !bool:
    if expression == none:
        ret false
    ..
    match expression as value:
    case nt.Expr.Named:
        if isBuiltinType(value.name):
            ret true
        ..
        ret isTypeDecl(try resolveName(c, value.name, scope))
    case nt.Expr.MemberAccess:
        if not expressionIsDottedName(expression):
            ret false
        ..
        names := nt.emptyStringArray()
        try appendExpressionNameParts(expression, addrof names)
        if names.count() < 2:
            ret false
        ..
        first := try names.get(0)
        if not (try isImportedAlias(c, first, scope)):
            firstDeclaration := try resolveName(c, first, scope)
            if not isNamespaceDeclaration(firstDeclaration):
                ret false
            ..
        ..
        id := try c.file.astNodes.push(try nt.Name.Composite(names=move names).proto[nt.Node]())
        node := try c.file.astNodes.get(id)
        composite := try node.implBorrow[nt.Name]()
        match composite as compositeName:
        case nt.Name.Composite:
            ret isTypeDecl(try resolveCompositeName(c, compositeName, scope))
        else:
            ret false
        ..
    else:
        ret false
    ..
..

expressionAsType(c Checker*, expression nt.Expr*, scope dclr.Scope*) !nt.Type*:
    if expression == none:
        throw "generic argument is not a type: missing expression"
    ..
    match expression as value:
    case nt.Expr.Named:
        ret try makeSimpleType(c, value.name)
    case nt.Expr.MemberAccess:
        names := nt.emptyStringArray()
        try appendExpressionNameParts(expression, addrof names)
        id := try c.file.astNodes.push(try nt.Name.Composite(names=move names).proto[nt.Node]())
        node := try c.file.astNodes.get(id)
        name := try node.implBorrow[nt.Name]()
        ret try makeNodeType(c, nt.Type.Named(name=name, decl=none, primitive=nt.PrimitiveType.Unresolved))
    case nt.Expr.Unary:
        if value.op == tkt.KwType.ASTERIX:
            ret try makePointerType(c, try expressionAsType(c, value.operand, scope))
        ..
        throw "generic argument is not a type: unsupported unary expression"
    case nt.Expr.GenericApply:
        ret try checkExpression(c, expression, scope)
    case nt.Expr.Subscript:
        _ := try checkExpression(c, value.owner, scope)
        declaration := callableDeclaration(value.owner)
        if declaration == none:
            throw "generic argument is not a type: subscript owner has no declaration"
        ..
        match declaration.kind as declarationKind:
        case dclr.DeclKind.Function:
            if declarationKind.typeParams.count() == 0:
                throw "generic argument is not a type: function is not generic"
            ..
        case dclr.DeclKind.Struct:
            if declarationKind.typeParams.count() == 0:
                throw "generic argument is not a type: struct is not generic"
            ..
        else:
            throw "generic argument is not a type: unsupported subscript owner"
        ..
        parameters := try genericParams(declaration)
        arguments := nt.emptyTypeArray()
        if not (try expressionLooksLikeType(c, value.index, scope)):
            throw "generic argument is not a type"
        ..
        try arguments.pushRight(ctx.alloc, try expressionAsType(c, value.index, scope))
        ret try instantiateGenericReference(c, declaration, arguments, scope, none)
    else:
        throw "generic argument is not a type: unsupported expression form"
    ..
..

checkType(c Checker*, type nt.Type*, scope dclr.Scope*, allowThrow bool) !void:
    if type == none:
        throw "missing type"
    ..
    match type as value:
    case nt.Type.Named:
        if value.primitive == nt.PrimitiveType.Unresolved && value.name != none:
            match value.name as primitiveName:
            case nt.Name.Simple:
                value.primitive = primitiveTypeForName(primitiveName.name)
            else:
                value.primitive = nt.PrimitiveType.Unresolved
            ..
        ..
        if value.decl != none:
            if not isTypeDecl(value.decl):
                throw "name does not denote a type"
            ..
            match value.decl.kind as aliasKind:
            case dclr.DeclKind.Alias:
                try validateAliasChain(c, value.decl, scope, dclr.emptyDeclArray(), 0)
            else:
                ret
            ..
            ret
        ..
        match value.name as name:
        case nt.Name.Simple:
            if isBuiltinType(name.name):
                if name.name == "str" || name.name == "error" || name.name == "slice":
                    declaration := try coreTypeDeclaration(c, name.name)
                    if not isTypeDecl(declaration):
                        throw "core intrinsic name does not denote a type"
                    ..
                    value.decl = declaration
                elif c.coreModule != none:
                    declaration, lookupErr := c.coreModule.getDeclFromName(name.name)
                    if lookupErr.ok() && isTypeDecl(declaration):
                        value.decl = declaration
                    ..
                ..
                ret
            ..
        case nt.Name.Composite:
            if value.name == none:
                throw "type name is empty"
            ..
        ..
        declaration := try resolveNamedDecl(c, value.name, scope)
        if not isTypeDecl(declaration):
            throw "name does not denote a type"
        ..
        value.decl = declaration
        match declaration.kind as resolvedKind:
        case dclr.DeclKind.Alias:
            try validateAliasChain(c, declaration, scope, dclr.emptyDeclArray(), 0)
        else:
            ret
        ..
    case nt.Type.Pointer:
        try checkType(c, value.toType, scope, false)
        if isVoidType(value.toType):
            throw "void cannot be used as a pointer target"
        ..
    case nt.Type.Templated:
        try checkType(c, value.owner, scope, false)
        for i := 0 to value.args.count():
            try checkType(c, value.args.get(i), scope, false)
        ..
        ownerDecl := try typeDeclaration(c, value.owner)
        ownerKind := ownerDecl.kind
        match ownerKind as generic:
        case dclr.DeclKind.Struct:
            if generic.typeParams.count() != value.args.count():
                throw "generic type argument count does not match the declaration"
            ..
            if generic.typeParams.count() != 0:
                concreteArgs := nt.emptyTypeArray()
                allConcrete := true
                for i := 0 to value.args.count():
                    argument := try substituteType(c, value.args.get(i))
                    allConcrete = allConcrete && not (try containsUnboundTypeParameter(c, argument, 0))
                    try concreteArgs.pushRight(ctx.alloc, argument)
                ..
                if allConcrete:
                    concreteType := try makeNodeType(c, nt.Type.Templated(owner=value.owner, args=concreteArgs))
                    try enqueueSpecialization(c, ownerDecl, concreteArgs, concreteType, false, false)
                ..
            ..
        else:
            throw "type does not accept generic arguments"
        ..
    case nt.Type.Slice:
        try checkType(c, value.ofType, scope, false)
    case nt.Type.Owned:
        try checkType(c, value.ofType, scope, false)
    case nt.Type.Throwing:
        if not allowThrow:
            throw "throwing types are only valid as function return types"
        ..
        try checkType(c, value.ofType, scope, false)
    case nt.Type.Function:
        for i := 0 to value.args.count():
            argumentType := try value.args.get(i)
            try checkType(c, argumentType, scope, false)
            if isVoidType(argumentType) || isThrowingType(argumentType):
                throw "function arguments cannot have void or throwing types"
            ..
        ..
        try checkType(c, value.returnType, scope, true)
    case nt.Type.CompilerKnown:
        try resolveCompilerKnownTypes(c, type, 0)
    case nt.Type.IntAny:
        throw "intAny is an internal compile-time type and cannot appear in a type declaration"
    case nt.Type.FloatAny:
        throw "floatAny is an internal compile-time type and cannot appear in a type declaration"
    case nt.Type.Void:
        ret
    ..
..

resolveCompilerKnownTypes(c Checker*, type nt.Type*, depth u64) !void:
    if type == none:
        ret
    ..
    if depth > 64:
        throw "cyclic type expression"
    ..
    match type as value:
    case nt.Type.CompilerKnown:
        resolvedName := known.resolve(value.name)
        if resolvedName == "":
            throw "compiler-known type is unavailable for the current target"
        ..
        resolvedType := try makeSimpleType(c, resolvedName)
        nt.copyTypeNode(type, resolvedType)
    case nt.Type.Pointer:
        try resolveCompilerKnownTypes(c, value.toType, depth + 1)
    case nt.Type.Templated:
        try resolveCompilerKnownTypes(c, value.owner, depth + 1)
        for i := 0 to value.args.count():
            try resolveCompilerKnownTypes(c, value.args.get(i), depth + 1)
        ..
    case nt.Type.Slice:
        try resolveCompilerKnownTypes(c, value.ofType, depth + 1)
    case nt.Type.Owned:
        try resolveCompilerKnownTypes(c, value.ofType, depth + 1)
    case nt.Type.Throwing:
        try resolveCompilerKnownTypes(c, value.ofType, depth + 1)
    case nt.Type.Function:
        for i := 0 to value.args.count():
            try resolveCompilerKnownTypes(c, value.args.get(i), depth + 1)
        ..
        try resolveCompilerKnownTypes(c, value.returnType, depth + 1)
    else:
        ret
    ..
..

canonicalType(type nt.Type*, depth u64) !nt.Type*:
    if depth > 64:
        throw "cyclic type alias"
    ..
    if type == none:
        ret none
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            kind := value.decl.kind
            match kind as aliasKind:
            case dclr.DeclKind.Alias:
                ret try canonicalType(aliasKind.target, depth + 1)
            else:
                ret type
            ..
        ..
    else:
        ret type
    ..
    ret type
..

validateAliasType(c Checker*, type nt.Type*, scope dclr.Scope*, seen dclr.DeclArray, depth u64) !void:
    if type == none:
        throw "missing type"
    ..
    if depth > 64:
        throw "cyclic type alias"
    ..
    try resolveCompilerKnownTypes(c, type, 0)
    match type as value:
    case nt.Type.Named:
        if value.decl == none:
            if isBuiltinType(simpleTypeName(type)):
                try checkType(c, type, scope, false)
                ret
            ..
            value.decl = try resolveNamedDecl(c, value.name, scope)
        ..
        if not isTypeDecl(value.decl):
            throw "alias target does not denote a type"
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Alias:
            try validateAliasChain(c, value.decl, scope, seen, depth + 1)
        else:
            ret
        ..
    case nt.Type.Pointer:
        try validateAliasType(c, value.toType, scope, seen, depth + 1)
    case nt.Type.Slice:
        try validateAliasType(c, value.ofType, scope, seen, depth + 1)
    case nt.Type.Owned:
        try validateAliasType(c, value.ofType, scope, seen, depth + 1)
    case nt.Type.Throwing:
        try validateAliasType(c, value.ofType, scope, seen, depth + 1)
    case nt.Type.Function:
        for i := 0 to value.args.count():
            try validateAliasType(c, value.args.get(i), scope, seen, depth + 1)
        ..
        try validateAliasType(c, value.returnType, scope, seen, depth + 1)
    case nt.Type.Templated:
        try validateAliasType(c, value.owner, scope, seen, depth + 1)
        for i := 0 to value.args.count():
            try validateAliasType(c, value.args.get(i), scope, seen, depth + 1)
        ..
    else:
        ret
    ..
..

validateAliasChain(c Checker*, declaration dclr.Decl*, scope dclr.Scope*, seen dclr.DeclArray, depth u64) !void:
    if depth > 64:
        throw "cyclic type alias"
    ..
    for i := 0 to seen.count():
        if try seen.get(i) == declaration:
            throw "cyclic type alias"
        ..
    ..
    try seen.pushRight(ctx.alloc, declaration)
    match declaration.kind as aliasDeclaration:
    case dclr.DeclKind.Alias:
        target := aliasDeclaration.target
        if target == none:
            throw "type alias has no target type"
        ..
        try validateAliasType(c, target, scope, seen, depth + 1)
    else:
        ret
    ..
..

sameType(a nt.Type*, b nt.Type*, depth u64) !bool:
    if a == b:
        ret true
    ..
    if depth > 64:
        throw "cyclic type alias"
    ..
    left := try canonicalType(a, depth)
    right := try canonicalType(b, depth)
    if left == right:
        ret true
    ..
    if left == none || right == none:
        ret false
    ..
    match left as l:
    case nt.Type.Named:
        match right as r:
        case nt.Type.Named:
            if l.decl != none || r.decl != none:
                if l.decl == r.decl:
                    ret true
                ..
                leftName := simpleTypeName(left)
                rightName := simpleTypeName(right)
                if leftName == rightName && isBuiltinType(leftName):
                    ret true
                ..
                if l.decl != none && r.decl != none && l.decl.module != none && r.decl.module != none:
                    leftKind := l.decl.kind
                    rightKind := r.decl.kind
                    match leftKind as leftDeclaration:
                    case dclr.DeclKind.TypeParameter:
                        ret false
                    else:
                        match rightKind as rightDeclaration:
                        case dclr.DeclKind.TypeParameter:
                            ret false
                        else:
                            sameModule := strgs.compare(l.decl.module.path, r.decl.module.path)
                            leftBaseName := try typeBaseName(left)
                            rightBaseName := try typeBaseName(right)
                            sameName := leftBaseName == rightBaseName
                            ret sameModule && sameName
                        ..
                    ..
                ..
                ret false
            ..
            ret simpleTypeName(left) == simpleTypeName(right)
        else:
            ret false
        ..
    case nt.Type.Pointer:
        match right as r:
        case nt.Type.Pointer:
            ret try sameType(l.toType, r.toType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Slice:
        match right as r:
        case nt.Type.Slice:
            ret try sameType(l.ofType, r.ofType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Owned:
        match right as r:
        case nt.Type.Owned:
            ret try sameType(l.ofType, r.ofType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Throwing:
        match right as r:
        case nt.Type.Throwing:
            ret try sameType(l.ofType, r.ofType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Templated:
        match right as r:
        case nt.Type.Templated:
            if l.args.count() != r.args.count():
                ret false
            ..
            if not (try sameType(l.owner, r.owner, depth + 1)):
                ret false
            ..
            for i := 0 to l.args.count():
                if not (try sameType(l.args.get(i), r.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Type.Function:
        match right as r:
        case nt.Type.Function:
            if l.noContext != r.noContext || l.args.count() != r.args.count():
                ret false
            ..
            if not (try sameType(l.returnType, r.returnType, depth + 1)):
                ret false
            ..
            for i := 0 to l.args.count():
                if not (try sameType(l.args.get(i), r.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Type.CompilerKnown:
        match right as r:
        case nt.Type.CompilerKnown:
            ret l.name == r.name
        else:
            ret false
        ..
    case nt.Type.IntAny:
        match right as r:
        case nt.Type.IntAny:
            ret true
        else:
            ret false
        ..
    case nt.Type.FloatAny:
        match right as r:
        case nt.Type.FloatAny:
            ret true
        else:
            ret false
        ..
    case nt.Type.Void:
        match right as r:
        case nt.Type.Void:
            ret true
        else:
            ret false
        ..
    ..
    ret false
..

sameCallableType(a nt.Type*, b nt.Type*, depth u64) !bool:
    if try sameType(stripOwnedType(a), stripOwnedType(b), depth):
        ret true
    ..
    if depth > 64 || a == none || b == none:
        ret false
    ..
    left := try canonicalType(a, depth)
    right := try canonicalType(b, depth)
    if simpleTypeNameIs(left, "ptr") && isPointerType(right):
        ret true
    ..
    if simpleTypeNameIs(right, "ptr") && isPointerType(left):
        ret true
    ..
    match left as leftFunction:
    case nt.Type.Pointer:
        match right as rightPointer:
        case nt.Type.Pointer:
            ret try sameCallableType(leftFunction.toType, rightPointer.toType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Slice:
        match right as rightSlice:
        case nt.Type.Slice:
            ret try sameCallableType(leftFunction.ofType, rightSlice.ofType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Throwing:
        match right as rightThrowing:
        case nt.Type.Throwing:
            ret try sameCallableType(leftFunction.ofType, rightThrowing.ofType, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Templated:
        match right as rightTemplated:
        case nt.Type.Templated:
            if leftFunction.args.count() != rightTemplated.args.count() || not (try sameType(leftFunction.owner, rightTemplated.owner, depth + 1)):
                ret false
            ..
            for i := 0 to leftFunction.args.count():
                if not (try sameCallableType(leftFunction.args.get(i), rightTemplated.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Type.Function:
        match right as rightFunction:
        case nt.Type.Function:
            if leftFunction.noContext != rightFunction.noContext || leftFunction.args.count() != rightFunction.args.count():
                ret false
            ..
            for i := 0 to leftFunction.args.count():
                if not (try sameCallableType(leftFunction.args.get(i), rightFunction.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret try sameCallableType(leftFunction.returnType, rightFunction.returnType, depth + 1)
        else:
            ret false
        ..
    else:
        ret false
    ..
..

NumericInfo(width u64, integer bool, floating bool, unsigned bool)

numericInfoForName(name str) NumericInfo:
    if name == "i8" || name == "u8":
        ret NumericInfo(width=8, integer=true, floating=false, unsigned=name == "u8")
    elif name == "i16" || name == "u16":
        ret NumericInfo(width=16, integer=true, floating=false, unsigned=name == "u16")
    elif name == "i32" || name == "u32":
        ret NumericInfo(width=32, integer=true, floating=false, unsigned=name == "u32")
    elif name == "i64" || name == "u64":
        ret NumericInfo(width=64, integer=true, floating=false, unsigned=name == "u64")
    elif name == "i128" || name == "u128":
        ret NumericInfo(width=128, integer=true, floating=false, unsigned=name == "u128")
    elif name == "f16":
        ret NumericInfo(width=16, integer=false, floating=true, unsigned=false)
    elif name == "f32":
        ret NumericInfo(width=32, integer=false, floating=true, unsigned=false)
    elif name == "f64":
        ret NumericInfo(width=64, integer=false, floating=true, unsigned=false)
    elif name == "f128":
        ret NumericInfo(width=128, integer=false, floating=true, unsigned=false)
    ..
    ret NumericInfo(width=0, integer=false, floating=false, unsigned=false)
..

numericInfo(type nt.Type*, depth u64) NumericInfo:
    if type == none || depth > 64:
        ret NumericInfo(width=0, integer=false, floating=false, unsigned=false)
    ..
    match type as value:
    case nt.Type.CompilerKnown:
        ret NumericInfo(width=0, integer=false, floating=false, unsigned=false)
    case nt.Type.IntAny:
        ret NumericInfo(width=0, integer=true, floating=false, unsigned=false)
    case nt.Type.FloatAny:
        ret NumericInfo(width=0, integer=false, floating=true, unsigned=false)
    case nt.Type.Owned:
        # Ownership affects lifetime checking, not the value's numeric
        # representation or the context available to an unsuffixed literal.
        ret numericInfo(value.ofType, depth + 1)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret numericInfo(declaration.target, depth + 1)
            case dclr.DeclKind.Enum:
                ret numericInfo(declaration.backing, depth + 1)
            case dclr.DeclKind.EnumVariant:
                ret numericInfo(declaration.type, depth + 1)
            else:
                ret NumericInfo(width=0, integer=false, floating=false, unsigned=false)
            ..
        ..
        match value.name as name:
        case nt.Name.Simple:
            ret numericInfoForName(name.name)
        else:
            ret NumericInfo(width=0, integer=false, floating=false, unsigned=false)
        ..
    else:
        ret NumericInfo(width=0, integer=false, floating=false, unsigned=false)
    ..
..

isAnyIntegerType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.IntAny:
        ret true
    else:
        ret false
    ..
..

isAnyFloatType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.FloatAny:
        ret true
    else:
        ret false
    ..
..

setNumericExpressionFailurePosition(c Checker*, expression nt.Expr*, depth u64) !bool:
    if expression == none || depth > 64:
        ret false
    ..
    match expression as value:
    case nt.Expr.Literal:
        literal := nt.loadLiteralNode(value.literal)
        match literal as number:
        case nt.Literal.Number:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.failureSourceStart = value.sourceStart
            c.failureSourceEnd = value.sourceEnd
            c.hasFailureSourceSpan = value.sourceEnd > value.sourceStart
            ret true
        case nt.Literal.HexNumber:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.failureSourceStart = value.sourceStart
            c.failureSourceEnd = value.sourceEnd
            c.hasFailureSourceSpan = value.sourceEnd > value.sourceStart
            ret true
        else:
            ret false
        ..
    case nt.Expr.Unary:
        ret try setNumericExpressionFailurePosition(c, value.operand, depth + 1)
    case nt.Expr.Move:
        ret try setNumericExpressionFailurePosition(c, value.operand, depth + 1)
    case nt.Expr.Binary:
        if try setNumericExpressionFailurePosition(c, value.left, depth + 1):
            ret true
        ..
        ret try setNumericExpressionFailurePosition(c, value.right, depth + 1)
    case nt.Expr.Assign:
        ret try setNumericExpressionFailurePosition(c, value.expr, depth + 1)
    case nt.Expr.VarDefAssign:
        ret try setNumericExpressionFailurePosition(c, value.assignment, depth + 1)
    else:
        ret false
    ..
..

numberLiteralIsFloat(value str) bool:
    if value.countBytes() > 3 && strgs.byteAt(value, 0) == 117 && strgs.byteAt(value, 1) == 48 && (strgs.byteAt(value, 2) == 120 || strgs.byteAt(value, 2) == 88):
        ret false
    ..
    for i := 0 to value.countBytes():
        character := strgs.byteAt(value, i)
        if character == 46 || character == 101 || character == 69:
            ret true
        ..
    ..
    ret false
..

compareDecimalStrings(left str, right str) i64:
    leftStart u64 = 0
    rightStart u64 = 0
    loop leftStart < left.countBytes() && strgs.byteAt(left, leftStart) == 48:
        leftStart = leftStart + 1
    ..
    loop rightStart < right.countBytes() && strgs.byteAt(right, rightStart) == 48:
        rightStart = rightStart + 1
    ..
    leftLength := left.countBytes() - leftStart
    rightLength := right.countBytes() - rightStart
    if leftLength < rightLength:
        ret -1
    elif leftLength > rightLength:
        ret 1
    ..
    for i := 0 to leftLength:
        leftDigit := strgs.byteAt(left, leftStart + i)
        rightDigit := strgs.byteAt(right, rightStart + i)
        if leftDigit < rightDigit:
            ret -1
        elif leftDigit > rightDigit:
            ret 1
        ..
    ..
    ret 0
..

integerConstantFitsType(expected nt.Type*, value str) !bool:
    info := numericInfo(expected, 0)
    if not info.integer || info.width == 0:
        ret false
    ..
    if value.countBytes() == 0:
        ret false
    ..
    negative := strgs.byteAt(value, 0) == 45
    if negative && info.unsigned:
        ret false
    ..
    start u64 = 0
    if negative:
        start = 1
    ..
    if start >= value.countBytes():
        ret false
    ..
    limit str
    if info.width == 8:
        if info.unsigned:
            limit = "255"
        elif negative:
            limit = "128"
        else:
            limit = "127"
        ..
    elif info.width == 16:
        if info.unsigned:
            limit = "65535"
        elif negative:
            limit = "32768"
        else:
            limit = "32767"
        ..
    elif info.width == 32:
        if info.unsigned:
            limit = "4294967295"
        elif negative:
            limit = "2147483648"
        else:
            limit = "2147483647"
        ..
    elif info.width == 64:
        if info.unsigned:
            limit = "18446744073709551615"
        elif negative:
            limit = "9223372036854775808"
        else:
            limit = "9223372036854775807"
        ..
    else:
        if info.unsigned:
            limit = "340282366920938463463374607431768211455"
        elif negative:
            limit = "170141183460469231731687303715884105728"
        else:
            limit = "170141183460469231731687303715884105727"
        ..
    ..
    magnitude := try strgs.substring(value, start, value.countBytes())
    defer magnitude.free()
    ret compareDecimalStrings(magnitude, limit) <= 0
..

integerHexConstantFitsType(expected nt.Type*, value str) bool:
    info := numericInfo(expected, 0)
    if not info.integer || info.width == 0:
        ret false
    ..
    start u64 = 0
    if value.countBytes() >= 3 && strgs.byteAt(value, 0) == 117 && strgs.byteAt(value, 1) == 48 && (strgs.byteAt(value, 2) == 120 || strgs.byteAt(value, 2) == 88):
        start = 3
    elif value.countBytes() >= 2 && strgs.byteAt(value, 0) == 48 && (strgs.byteAt(value, 1) == 120 || strgs.byteAt(value, 1) == 88):
        start = 2
    ..
    if start >= value.countBytes():
        ret false
    ..
    limit str
    if info.width == 8:
        if info.unsigned: limit = "ff" else: limit = "7f" ..
    elif info.width == 16:
        if info.unsigned: limit = "ffff" else: limit = "7fff" ..
    elif info.width == 32:
        if info.unsigned: limit = "ffffffff" else: limit = "7fffffff" ..
    elif info.width == 64:
        if info.unsigned: limit = "ffffffffffffffff" else: limit = "7fffffffffffffff" ..
    else:
        if info.unsigned:
            limit = "ffffffffffffffffffffffffffffffff"
        else:
            limit = "7fffffffffffffffffffffffffffffff"
        ..
    ..
    length := value.countBytes() - start
    if length < limit.countBytes(): ret true ..
    if length > limit.countBytes(): ret false ..
    for i := 0 to length:
        digit := strgs.byteAt(value, start + i)
        bound := strgs.byteAt(limit, i)
        if digit >= 65 && digit <= 70: digit = digit + 32 ..
        if digit < bound: ret true ..
        if digit > bound: ret false ..
    ..
    ret true
..

pub isIntegerType(type nt.Type*) bool:
    ret numericInfo(type, 0).integer
..

pub isFloatType(type nt.Type*) bool:
    ret numericInfo(type, 0).floating
..

pub isUnsignedType(type nt.Type*) bool:
    ret numericInfo(type, 0).unsigned
..

isNumericType(type nt.Type*) bool:
    info := numericInfo(type, 0)
    ret info.width != 0 || info.integer || info.floating
..

isImplicitNumericConversion(expected nt.Type*, actual nt.Type*) bool:
    expectedInfo := numericInfo(expected, 0)
    actualInfo := numericInfo(actual, 0)
    if expectedInfo.width == 0 || actualInfo.width == 0:
        ret false
    ..
    if actualInfo.integer && expectedInfo.integer:
        if actualInfo.unsigned:
            if expectedInfo.unsigned:
                ret expectedInfo.width >= actualInfo.width
            ..
            # An unsigned N-bit value needs at least N+1 signed bits.
            ret expectedInfo.width > actualInfo.width
        ..
        # A signed value cannot be represented by an unsigned target.
        if expectedInfo.unsigned:
            ret false
        ..
        ret expectedInfo.width >= actualInfo.width
    ..
    if actualInfo.floating && expectedInfo.floating:
        ret expectedInfo.width >= actualInfo.width
    ..
    # Integer/floating format changes require an explicit cast.
    ret false
..

applyNumericContext(c Checker*, expression nt.Expr*, expected nt.Type*, actual nt.Type*) !nt.Type*:
    if expression == none:
        ret actual
    ..
    match expression as value:
    case nt.Expr.Literal:
        literal := nt.loadLiteralNode(value.literal)
        match literal as number:
        case nt.Literal.Number:
            if isAnyFloatType(actual):
                if not isFloatType(expected):
                    ret actual
                ..
                value.type = expected
                ret expected
            ..
            if isAnyIntegerType(actual) && isNumericType(expected):
                if isIntegerType(expected) && not (try integerConstantFitsType(expected, number.value)):
                    _ := try setNumericExpressionFailurePosition(c, expression, 0)
                    throw "integer constant is outside the range of the expected type"
                ..
                value.type = expected
                ret expected
            ..
            ret actual
        case nt.Literal.HexNumber:
            if isAnyIntegerType(actual) && isIntegerType(expected):
                if not integerHexConstantFitsType(expected, number.value):
                    _ := try setNumericExpressionFailurePosition(c, expression, 0)
                    throw "integer constant is outside the range of the expected type"
                ..
                value.type = expected
                ret expected
            ..
            ret actual
        else:
            ret actual
        ..
    else:
        ret actual
    ..
..

numericWidth(type nt.Type*) u64:
    ret numericInfo(type, 0).width
..

numericPromotion(c Checker*, left nt.Type*, right nt.Type*) !nt.Type*:
    leftInfo := numericInfo(left, 0)
    rightInfo := numericInfo(right, 0)
    if isAnyFloatType(left) || isAnyFloatType(right):
        if (isAnyIntegerType(left) || isAnyFloatType(left)) && (isAnyIntegerType(right) || isAnyFloatType(right)):
            ret try makeNodeType(c, nt.Type.FloatAny())
        ..
    ..
    if isAnyIntegerType(left) && isAnyIntegerType(right):
        ret try makeNodeType(c, nt.Type.IntAny())
    ..
    if isAnyIntegerType(left) && rightInfo.integer:
        ret right
    ..
    if isAnyIntegerType(right) && leftInfo.integer:
        ret left
    ..
    if leftInfo.floating || rightInfo.floating:
        width := leftInfo.width
        if rightInfo.width > width:
            width = rightInfo.width
        ..
        if width <= 32:
            ret try makeSimpleType(c, "f32")
        ..
        if width <= 64:
            ret try makeSimpleType(c, "f64")
        ..
        ret try makeSimpleType(c, "f128")
    ..
    if rightInfo.width > leftInfo.width:
        ret right
    ..
    ret left
..

isBoolType(type nt.Type*) bool:
    ret simpleTypeNameIs(type, "bool")
..

isVoidType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Void:
        ret true
    else:
        ret simpleTypeNameIs(type, "void")
    ..
..

isPointerType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Pointer:
        ret true
    case nt.Type.Owned:
        ret isPointerType(value.ofType)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret isPointerType(declaration.target)
            else:
                ret simpleTypeNameIs(type, "ptr")
            ..
        ..
        ret simpleTypeNameIs(type, "ptr")
    else:
        ret simpleTypeNameIs(type, "ptr")
    ..
..

isFunctionType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Function:
        ret true
    case nt.Type.Owned:
        ret isFunctionType(value.ofType)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret isFunctionType(declaration.target)
            else:
                ret false
            ..
        ..
        ret false
    else:
        ret false
    ..
..

isSliceType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Slice:
        ret true
    case nt.Type.Owned:
        ret isSliceType(value.ofType)
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as declaration:
            case dclr.DeclKind.Alias:
                ret isSliceType(declaration.target)
            else:
                ret simpleTypeNameIs(type, "slice")
            ..
        ..
        ret simpleTypeNameIs(type, "slice")
    else:
        ret false
    ..
..

isCompilerKnownType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.CompilerKnown:
        ret true
    else:
        ret false
    ..
..

isCompatible(c Checker*, expected nt.Type*, actual nt.Type*) !bool:
    expectedValueType := stripOwnedType(expected)
    actualValueType := stripOwnedType(actual)
    if try sameCallableType(expectedValueType, actualValueType, 0):
        ret true
    ..
    # Unsafe code may explicitly reinterpret one typed object pointer as
    # another. Keep this permission lexical; raw/typed pointer compatibility
    # and all non-pointer checks retain their ordinary rules.
    if c.unsafeDepth != 0 && isPointerType(expectedValueType) && isPointerType(actualValueType):
        ret true
    ..
    if isSliceType(expectedValueType) && isSliceType(actualValueType):
        ret true
    ..
    if isCompilerKnownType(actualValueType):
        # The driver supplies the value and type of compiler-known constants;
        # use the surrounding declaration or parameter as the type context.
        ret true
    ..
    match actualValueType as ownedActual:
    case nt.Type.Owned:
        if isPointerType(expectedValueType) && (try sameType(expectedValueType, ownedActual.ofType, 0)):
            ret true
        ..
    else:
        
    ..
    if isImplicitNumericConversion(expectedValueType, actualValueType):
        ret true
    ..
    if simpleTypeNameIs(expectedValueType, "ptr") && (isPointerType(actualValueType) || isFunctionType(actualValueType)):
        ret true
    ..
    if simpleTypeNameIs(actualValueType, "ptr") && (isPointerType(expectedValueType) || isFunctionType(expectedValueType)):
        ret true
    ..
    if simpleTypeNameIs(actualValueType, "none") && (isPointerType(expectedValueType) || isFunctionType(expectedValueType) || simpleTypeNameIs(expectedValueType, "ptr")):
        ret true
    ..
    ret false
..

coreTypeDeclaration(c Checker*, name str) !dclr.Decl*:
    if c.coreModule == none:
        throw "core module is missing from the parsed import graph"
    ..
    ret try c.coreModule.getDeclFromName(name)
..

typeDeclaration(c Checker*, type nt.Type*) !dclr.Decl*:
    if type == none:
        throw "expression has no type"
    ..
    if isBuiltinType(simpleTypeName(type)):
        try checkType(c, type, none, false)
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl == none:
            if isBuiltinType(simpleTypeName(type)):
                ret try coreTypeDeclaration(c, simpleTypeName(type))
            ..
            throw "type name has not been linked"
        ..
        ret value.decl
    case nt.Type.Templated:
        ret try typeDeclaration(c, value.owner)
    case nt.Type.Pointer:
        ret try typeDeclaration(c, value.toType)
    case nt.Type.Slice:
        ret try coreTypeDeclaration(c, "slice")
    case nt.Type.Owned:
        ret try typeDeclaration(c, value.ofType)
    case nt.Type.Throwing:
        ret try typeDeclaration(c, value.ofType)
    else:
        shape := try typeShape(type)
        defer shape.free()
        throw try strgs.concat("type has no declaration: ", shape)
    ..
    shape := try typeShape(type)
    defer shape.free()
    throw try strgs.concat("type has no declaration: ", shape)
..

enumVariantMessage(name str, prefix str, suffix str) !$str:
    start := try strgs.concat(prefix, name)
    defer start.free()
    ret try strgs.concat(start, suffix)
..

isContextualExpression(expression nt.Expr*) bool:
    if expression == none:
        ret false
    ..
    match expression as value:
    case nt.Expr.Zero:
        ret true
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number:
            ret true
        case nt.Literal.HexNumber:
            ret true
        else:
            ret false
        ..
    case nt.Expr.Unary:
        ret value.op == tkt.KwType.MINUS && isContextualExpression(value.operand)
    case nt.Expr.Binary:
        arithmetic := value.op == tkt.KwType.PLUS || value.op == tkt.KwType.MINUS || value.op == tkt.KwType.ASTERIX || value.op == tkt.KwType.SLASH || value.op == tkt.KwType.PERCENT
        bitwise := value.op == tkt.KwType.AMPERSAND || value.op == tkt.KwType.CARET || value.op == tkt.KwType.PIPE
        ret (arithmetic || bitwise) && isContextualExpression(value.left) && isContextualExpression(value.right)
    case nt.Expr.EnumVariant:
        ret true
    case nt.Expr.InferredStructConstructor:
        ret true
    else:
        ret false
    ..
..

checkExpressionWithExpectedType(c Checker*, expression nt.Expr*, expectedType nt.Type*, scope dclr.Scope*) !nt.Type*:
    match expression as value:
    case nt.Expr.Unary:
        if value.op == tkt.KwType.MINUS && isNumericType(expectedType):
            expectedType = try substituteType(c, expectedType)
            operandType := try checkExpressionWithExpectedType(c, value.operand, expectedType, scope)
            if not isNumericType(operandType):
                throw "unary minus requires a numeric operand"
            ..
            value.type = operandType
            ret value.type
        ..
        ret try checkExpression(c, expression, scope)
    case nt.Expr.Binary:
        arithmetic := value.op == tkt.KwType.PLUS || value.op == tkt.KwType.MINUS || value.op == tkt.KwType.ASTERIX || value.op == tkt.KwType.SLASH || value.op == tkt.KwType.PERCENT
        bitwise := value.op == tkt.KwType.AMPERSAND || value.op == tkt.KwType.CARET || value.op == tkt.KwType.PIPE
        if (arithmetic && isNumericType(expectedType)) || (bitwise && isIntegerType(expectedType)):
            expectedType = try substituteType(c, expectedType)
            leftType := try checkExpressionWithExpectedType(c, value.left, expectedType, scope)
            rightType := try checkExpressionWithExpectedType(c, value.right, expectedType, scope)
            if not isNumericType(leftType) || not isNumericType(rightType):
                throw "arithmetic operators require numeric operands"
            ..
            if bitwise && (not isIntegerType(leftType) || not isIntegerType(rightType)):
                throw "bitwise operators require integer operands"
            ..
            value.type = try numericPromotion(c, leftType, rightType)
            value.floatingPoint = isFloatType(value.type)
            value.unsignedOperation = isUnsignedType(value.type)
            ret value.type
        ..
        ret try checkExpression(c, expression, scope)
    case nt.Expr.Zero:
        if expectedType == none:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            throw "zero requires an expected value type"
        ..
        expectedType = try substituteType(c, expectedType)
        if isVoidType(expectedType) || isThrowingType(expectedType):
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            throw "zero requires a storable value type"
        ..
        value.type = expectedType
        ret value.type
    case nt.Expr.EnumVariant:
        if expectedType != none:
            expectedType = try substituteType(c, expectedType)
        ..
        if expectedType == none:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            throw try enumVariantMessage(value.name, "enum variant .", " requires an expected enum type")
        ..
        canonicalExpectedType := try canonicalType(expectedType, 0)
        enumDeclaration dclr.Decl* = none
        match canonicalExpectedType as canonicalEnumType:
        case nt.Type.Named:
            if canonicalEnumType.decl != none:
                match canonicalEnumType.decl.kind as declarationKind:
                case dclr.DeclKind.Enum:
                    enumDeclaration = canonicalEnumType.decl
                else:
                    c.failurePos = value.sourcePos
                    c.hasFailurePos = true
                    c.hasCallDiagnostic = false
                    throw try enumVariantMessage(value.name, "enum variant .", " requires an enum type")
                ..
            else:
                c.failurePos = value.sourcePos
                c.hasFailurePos = true
                c.hasCallDiagnostic = false
                throw try enumVariantMessage(value.name, "enum variant .", " requires an enum type")
            ..
        else:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            throw try enumVariantMessage(value.name, "enum variant .", " requires an enum type")
        ..
        variant := try enumDeclaration.access(value.name)
        match variant.kind as variantKind:
        case dclr.DeclKind.EnumVariant:
            try checkVisibleAt(c, variant, value.sourcePos)
            value.decl = variant
            value.type = expectedType
            ret value.type
        else:
            throw try enumVariantMessage(value.name, ".", " is not an enum variant")
        ..
    case nt.Expr.InferredStructConstructor:
        if expectedType == none:
            throw "inferred struct constructor requires an expected struct type"
        ..
        expectedType = try substituteType(c, expectedType)
        canonicalExpectedType := try canonicalType(expectedType, 0)
        canonicalExpectedType = try canonicalType(stripOwnedType(canonicalExpectedType), 0)
        isStructShape := false
        match canonicalExpectedType as shape:
        case nt.Type.Named:
            isStructShape = true
        case nt.Type.Templated:
            isStructShape = true
        else:
            isStructShape = false
        ..
        if not isStructShape:
            throw "inferred constructor requires a struct type"
        ..
        structure := try typeDeclaration(c, canonicalExpectedType)
        isStructDeclaration := false
        match structure.kind as structureKind:
        case dclr.DeclKind.Struct:
            isStructDeclaration = true
        else:
            isStructDeclaration = false
        ..
        if not isStructDeclaration:
            throw "inferred constructor requires a struct type"
        ..
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            hasNamedField := false
            match argument as namedArgument:
            case nt.Expr.Assign:
                match namedArgument.assignee as fieldName:
                case nt.Expr.Named:
                    hasNamedField = true
                else:
                    hasNamedField = false
                ..
            else:
                hasNamedField = false
            ..
            if not hasNamedField:
                throw "inferred struct constructor requires named field initializers"
            ..
        ..
        bindingCount := c.bindingParams.count()
        defer restoreBindingCount(c, bindingCount)
        try bindMemberOwnerType(c, expectedType)
        try checkStructConstructorArgs(c, structure, value.args, scope)
        value.decl = structure
        value.type = expectedType
        ret value.type
    else:
        actualType := try checkExpressionWithResultContext(c, expression, scope, try substituteType(c, expectedType))
        ret try applyNumericContext(c, expression, expectedType, actualType)
    ..
    throw "expression could not be checked against its expected type"
..

boundType(c Checker*, parameter dclr.Decl*) !nt.Type*:
    for i := 0 to c.bindingParams.count():
        boundParameter := try c.bindingParams.get(i)
        if boundParameter == parameter:
            ret try c.bindingTypes.get(i)
        ..
    ..
    ret none
..

boundTypeByName(c Checker*, name str) !nt.Type*:
    i := c.bindingParams.count()
    loop i > 0:
        i = i - 1
        parameter := try c.bindingParams.get(i)
        match parameter.kind as kind:
        case dclr.DeclKind.TypeParameter:
            if kind.name == name:
                ret try c.bindingTypes.get(i)
            ..
        else:
            parameter = parameter
        ..
    ..
    ret none
..

substituteType(c Checker*, type nt.Type*) !nt.Type*:
    if type == none:
        ret none
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl != none:
            kind := value.decl.kind
            match kind as parameter:
            case dclr.DeclKind.TypeParameter:
                replacement := try boundType(c, value.decl)
                if replacement != none:
                    ret replacement
                ..
            else:
                ret type
            ..
        else:
            match value.name as name:
            case nt.Name.Simple:
                replacement := try boundTypeByName(c, name.name)
                if replacement != none:
                    ret replacement
                ..
            else:
                
            ..
        ..
        ret type
    case nt.Type.Pointer:
        target := try substituteType(c, value.toType)
        if target == value.toType:
            ret type
        ..
        ret try makePointerType(c, target)
    case nt.Type.Slice:
        element := try substituteType(c, value.ofType)
        if element == value.ofType:
            ret type
        ..
        ret try makeSliceType(c, element)
    case nt.Type.Owned:
        element := try substituteType(c, value.ofType)
        if element == value.ofType:
            ret type
        ..
        ret try makeNodeType(c, nt.Type.Owned(ofType=element))
    case nt.Type.Throwing:
        element := try substituteType(c, value.ofType)
        if element == value.ofType:
            ret type
        ..
        ret try makeNodeType(c, nt.Type.Throwing(ofType=element))
    case nt.Type.Templated:
        owner := try substituteType(c, value.owner)
        args := nt.emptyTypeArray()
        changed := owner != value.owner
        for i := 0 to value.args.count():
            oldArg := try value.args.get(i)
            newArg := try substituteType(c, oldArg)
            changed = changed || newArg != oldArg
            try args.pushRight(ctx.alloc, newArg)
        ..
        if not changed:
            ret type
        ..
        ret try makeNodeType(c, nt.Type.Templated(owner=owner, args=move args))
    case nt.Type.Function:
        args := nt.emptyTypeArray()
        changed := false
        for i := 0 to value.args.count():
            oldArg := try value.args.get(i)
            newArg := try substituteType(c, oldArg)
            changed = changed || newArg != oldArg
            try args.pushRight(ctx.alloc, newArg)
        ..
        result := try substituteType(c, value.returnType)
        changed = changed || result != value.returnType
        if not changed:
            ret type
        ..
        ret try makeNodeType(c, nt.Type.Function(args=move args, returnType=result, noContext=value.noContext))
    else:
        ret type
    ..
..

pushTypeBinding(c Checker*, parameter dclr.Decl*, actual nt.Type*) !void:
    existing := try boundType(c, parameter)
    if existing != none:
        if not (try sameType(existing, actual, 0)):
            throw "generic type parameter has conflicting inferred types"
        ..
        ret
    ..
    try c.bindingParams.pushRight(ctx.alloc, parameter)
    try c.bindingTypes.pushRight(ctx.alloc, actual)
..

pushLocalTypeBinding(c Checker*, declaration dclr.Decl*, actual nt.Type*) !void:
    existing := try boundType(c, declaration)
    if existing != none:
        if not (try sameType(existing, actual, 0)):
            throw "local declaration has inconsistent inferred types"
        ..
        ret
    ..
    try c.bindingParams.pushRight(ctx.alloc, declaration)
    try c.bindingTypes.pushRight(ctx.alloc, actual)
..

bindTypePattern(c Checker*, pattern nt.Type*, actual nt.Type*, depth u64) !void:
    if pattern == none || actual == none:
        ret
    ..
    if isAnyIntegerType(actual) || isAnyFloatType(actual):
        throw "an untyped numeric constant cannot infer a generic type parameter"
    ..
    if depth > 64:
        throw "generic type inference is recursively nested too deeply"
    ..
    match pattern as formal:
    case nt.Type.Named:
        if formal.decl != none:
            formalKind := formal.decl.kind
            match formalKind as parameter:
            case dclr.DeclKind.TypeParameter:
                try pushTypeBinding(c, formal.decl, actual)
                ret
            else:
                ret
            ..
        else:
            match formal.name as simple:
            case nt.Name.Simple:
                parameter, parameterErr := c.module.getDeclFromName(simple.name)
                if parameterErr.ok():
                    match parameter.kind as parameterKind:
                    case dclr.DeclKind.TypeParameter:
                        try pushTypeBinding(c, parameter, actual)
                    else:
                        parameter = parameter
                    ..
                ..
            else:
                
            ..
        ..
    case nt.Type.Pointer:
        match actual as concrete:
        case nt.Type.Pointer:
            try bindTypePattern(c, formal.toType, concrete.toType, depth + 1)
        else:
            ret
        ..
    case nt.Type.Slice:
        match actual as concrete:
        case nt.Type.Slice:
            try bindTypePattern(c, formal.ofType, concrete.ofType, depth + 1)
        else:
            ret
        ..
    case nt.Type.Owned:
        match actual as concrete:
        case nt.Type.Owned:
            try bindTypePattern(c, formal.ofType, concrete.ofType, depth + 1)
        else:
            try bindTypePattern(c, formal.ofType, actual, depth + 1)
        ..
    case nt.Type.Throwing:
        match actual as concrete:
        case nt.Type.Throwing:
            try bindTypePattern(c, formal.ofType, concrete.ofType, depth + 1)
        else:
            ret
        ..
    case nt.Type.Templated:
        match actual as concrete:
        case nt.Type.Templated:
            if formal.args.count() != concrete.args.count():
                ret
            ..
            try bindTypePattern(c, formal.owner, concrete.owner, depth + 1)
            for i := 0 to formal.args.count():
                try bindTypePattern(c, formal.args.get(i), concrete.args.get(i), depth + 1)
            ..
        else:
            ret
        ..
    case nt.Type.Function:
        match actual as concrete:
        case nt.Type.Function:
            if formal.args.count() != concrete.args.count():
                ret
            ..
            for i := 0 to formal.args.count():
                try bindTypePattern(c, formal.args.get(i), concrete.args.get(i), depth + 1)
            ..
            try bindTypePattern(c, formal.returnType, concrete.returnType, depth + 1)
        else:
            ret
        ..
    else:
        ret
    ..
..

enqueueSpecialization(c Checker*, template dclr.Decl*, typeArgs nt.NodeArray[nt.Type*], concreteType nt.Type*, isFunction bool, fromCall bool) !void:
    requestFilePath str = ""
    requestPos := org.FilePos(line=0, column=0)
    requestStart u64 = 0
    requestEnd u64 = 0
    if fromCall && c.hasCallDiagnostic:
        requestFilePath = c.file.path
        requestPos = c.callDiagnosticPos
        if c.hasCallDiagnosticSpan:
            requestStart = c.callDiagnosticStart
            requestEnd = c.callDiagnosticEnd
        ..
    ..

    provider := try gl.files.get(template.module.path)
    for i := 0 to provider.specializations.count():
        prior := try provider.specializations.get(i)
        if prior.template != template || prior.isFunction != isFunction || prior.typeArgs.count() != typeArgs.count():
            continue
        ..
        matches := true
        for j := 0 to typeArgs.count():
            if not (try sameType(prior.typeArgs.get(j), typeArgs.get(j), 0)):
                matches = false
                break
            ..
        ..
        if matches:
            if prior.requestFilePath == "" && requestFilePath != "":
                prior.requestFilePath = requestFilePath
                prior.requestPos = requestPos
                prior.requestStart = requestStart
                prior.requestEnd = requestEnd
            ..
            ret
        ..
    ..
    if c.specializations.count() >= MAX_SPECIALIZATIONS:
        throw "generic specialization did not reach a fixed point after 10000 concrete instances"
    ..
    parameters := dclr.emptyDeclArray()
    match template.kind as templateKind:
    case dclr.DeclKind.Struct:
        for parameterIndex := 0 to templateKind.typeParams.count():
            try parameters.pushRight(ctx.alloc, try templateKind.typeParams.get(parameterIndex))
        ..
    case dclr.DeclKind.Function:
        if template.methodOwnerType != none:
            match template.methodOwnerType as ownerType:
            case nt.Type.Templated:
                match ownerType.owner as ownerName:
                case nt.Type.Named:
                    if ownerName.decl != none:
                        match ownerName.decl.kind as ownerKind:
                        case dclr.DeclKind.Struct:
                            for ownerParameterIndex := 0 to ownerKind.typeParams.count():
                                try parameters.pushRight(ctx.alloc, try ownerKind.typeParams.get(ownerParameterIndex))
                            ..
                        else:
                            parameters = parameters
                        ..
                    ..
                else:
                    parameters = parameters
                ..
            else:
                parameters = parameters
            ..
        ..
        for parameterIndex := 0 to templateKind.typeParams.count():
            try parameters.pushRight(ctx.alloc, try templateKind.typeParams.get(parameterIndex))
        ..
    else:
        parameters = parameters
    ..
    nodeId := try provider.astNodes.push(try nt.Specialization(
        template=template,
        typeArgs=typeArgs,
        typeParams=parameters,
        concreteType=concreteType,
        concreteHeader=none,
        concreteBody=none,
        requestFilePath=requestFilePath,
        requestPos=requestPos,
        requestStart=requestStart,
        requestEnd=requestEnd,
        isFunction=isFunction,
        state=0,
    ).proto[nt.Node]())
    node := try provider.astNodes.get(nodeId)
    specialization := try node.implBorrow[nt.Specialization]()
    try provider.specializations.pushRight(ctx.alloc, specialization)
    try c.specializations.pushRight(ctx.alloc, specialization)
..

containsUnboundTypeParameter(c Checker*, type nt.Type*, depth u64) !bool:
    if type == none:
        ret false
    ..
    if depth > 64:
        throw "type structure is recursively nested too deeply"
    ..
    match type as value:
    case nt.Type.Named:
        if value.decl == none:
            match value.name as simpleName:
            case nt.Name.Simple:
                for i := 0 to c.bindingParams.count():
                    parameter := try c.bindingParams.get(i)
                    match parameter.kind as parameterKind:
                    case dclr.DeclKind.TypeParameter:
                        if parameterKind.name == simpleName.name:
                            bound := try c.bindingTypes.get(i)
                            if bound == none:
                                ret true
                            ..
                            match bound as boundValue:
                            case nt.Type.Named:
                                if boundValue.decl == none:
                                    match boundValue.name as boundName:
                                    case nt.Name.Simple:
                                        if boundName.name == simpleName.name:
                                            ret true
                                        ..
                                    else:
                                        ret try containsUnboundTypeParameter(c, bound, depth + 1)
                                    ..
                                ..
                            else:
                                ret try containsUnboundTypeParameter(c, bound, depth + 1)
                            ..
                            ret try containsUnboundTypeParameter(c, bound, depth + 1)
                        ..
                    else:
                        continue
                    ..
                ..
            else:
                ret false
            ..
            ret false
        ..
        kind := value.decl.kind
        match kind as parameter:
        case dclr.DeclKind.TypeParameter:
            bound := try boundType(c, value.decl)
            if bound == none:
                ret true
            ..
            match bound as boundTypeValue:
            case nt.Type.Named:
                if boundTypeValue.decl == value.decl:
                    ret true
                ..
            else:
                ret try containsUnboundTypeParameter(c, bound, depth + 1)
            ..
            ret try containsUnboundTypeParameter(c, bound, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Pointer:
        ret try containsUnboundTypeParameter(c, value.toType, depth + 1)
    case nt.Type.Slice:
        ret try containsUnboundTypeParameter(c, value.ofType, depth + 1)
    case nt.Type.Owned:
        ret try containsUnboundTypeParameter(c, value.ofType, depth + 1)
    case nt.Type.Throwing:
        ret try containsUnboundTypeParameter(c, value.ofType, depth + 1)
    case nt.Type.Templated:
        if try containsUnboundTypeParameter(c, value.owner, depth + 1):
            ret true
        ..
        for i := 0 to value.args.count():
            if try containsUnboundTypeParameter(c, value.args.get(i), depth + 1):
                ret true
            ..
        ..
        ret false
    case nt.Type.Function:
        for i := 0 to value.args.count():
            if try containsUnboundTypeParameter(c, value.args.get(i), depth + 1):
                ret true
            ..
        ..
        ret try containsUnboundTypeParameter(c, value.returnType, depth + 1)
    else:
        ret false
    ..
..

publicImportedModule(module dclr.Module*, aliasName str) !dclr.Module*:
    file := try gl.files.get(module.path)
    for i := 0 to file.publicImportAliases.count():
        if strgs.compare(try file.publicImportAliases.get(i), aliasName):
            ret try dclr.getModuleFromPath(try file.importAlias.get(aliasName))
        ..
    ..
    ret none
..

resolveImportedMember(c Checker*, importedModule dclr.Module*, memberName str, scope dclr.Scope*) !dclr.Decl*:
    declaration, declarationErr := importedModule.getDeclFromName(memberName)
    if declarationErr.nok():
        if importedModule.decls.count() == 0:
            throw "imported module has no parsed declarations"
        ..
        moduleName := try strgs.concat("imported module '", importedModule.path)
        defer moduleName.free()
        memberMessage := try strgs.concat(moduleName, "' has no declaration named '")
        defer memberMessage.free()
        declarationMessage := try strgs.concat(memberMessage, memberName)
        defer declarationMessage.free()
        throw try strgs.concat(declarationMessage, "'")
    ..
    accessingModule := c.module
    if scope != none:
        accessingModule = scope.module
    ..
    try checkVisibleInModule(c, declaration, accessingModule)
    ret declaration
..

typeBaseName(type nt.Type*) !str:
    if type == none:
        ret ""
    ..
    match type as value:
    case nt.Type.Named:
        if value.name == none:
            ret ""
        ..
        match value.name as name:
        case nt.Name.Simple:
            ret name.name
        case nt.Name.Composite:
            if name.names.count() == 0:
                ret ""
            ..
            ret try name.names.get(name.names.count() - 1)
        ..
    case nt.Type.Templated:
        ret try typeBaseName(value.owner)
    case nt.Type.Pointer:
        ret try typeBaseName(value.toType)
    case nt.Type.Owned:
        ret try typeBaseName(value.ofType)
    case nt.Type.Throwing:
        ret try typeBaseName(value.ofType)
    case nt.Type.Slice:
        ret "slice"
    else:
        ret ""
    ..
    ret ""
..

resolveTypeMember(c Checker*, owner dclr.Decl*, ownerType nt.Type*, name str) !dclr.Decl*:
    kind := owner.kind
    match kind as value:
    case dclr.DeclKind.Struct:
        for i := 0 to value.fields.count():
            field := try value.fields.get(i)
            fieldKind := field.kind
            match fieldKind as member:
            case dclr.DeclKind.Field:
                if member.name == name:
                    ret field
                ..
            else:
                continue
            ..
        ..
        baseName := try typeBaseName(ownerType)
        qualified := try strgs.concat(baseName, ".")
        defer qualified.free()
        methodName := try strgs.concat(qualified, name)
        defer methodName.free()
        methodDecl, methodErr := owner.module.getDeclFromName(methodName)
        if methodErr.nok():
            throw "method declaration was not found"
        ..
        try checkVisible(c, methodDecl)
        ret methodDecl
    case dclr.DeclKind.Union:
        member, memberErr := owner.access(name)
        if memberErr.ok():
            ret member
        ..
        ret try resolveQualifiedTypeMethod(c, owner, ownerType, name)
    case dclr.DeclKind.UnionVariant:
        member, memberErr := owner.access(name)
        if memberErr.ok():
            ret member
        ..
        ret try resolveQualifiedTypeMethod(c, owner, ownerType, name)
    case dclr.DeclKind.Enum:
        member, memberErr := owner.access(name)
        if memberErr.ok():
            ret member
        ..
        ret try resolveQualifiedTypeMethod(c, owner, ownerType, name)
    case dclr.DeclKind.Proto:
        declaration, lookupErr := owner.access(name)
        if lookupErr.ok():
            ret declaration
        ..
        baseName := try typeBaseName(ownerType)
        qualified := try strgs.concat(baseName, ".")
        defer qualified.free()
        methodName := try strgs.concat(qualified, name)
        defer methodName.free()
        methodDecl, methodErr := owner.module.getDeclFromName(methodName)
        if methodErr.nok():
            throw try strgs.concat("prototype method declaration was not found: ", methodName)
        ..
        try checkVisible(c, methodDecl)
        ret methodDecl
    case dclr.DeclKind.Alias:
        aliasType := try typeOfDecl(c, owner, none)
        aliasDecl := try typeDeclaration(c, aliasType)
        ret try resolveTypeMember(c, aliasDecl, aliasType, name)
    else:
        throw "type has no accessible members"
    ..
..

resolveQualifiedTypeMethod(c Checker*, owner dclr.Decl*, ownerType nt.Type*, name str) !dclr.Decl*:
    baseName := try typeBaseName(ownerType)
    qualified := try strgs.concat(baseName, ".")
    defer qualified.free()
    methodName := try strgs.concat(qualified, name)
    defer methodName.free()
    methodDecl, methodErr := owner.module.getDeclFromName(methodName)
    if methodErr.nok():
        throw "method declaration was not found"
    ..
    try checkVisible(c, methodDecl)
    ret methodDecl
..

resolveBuiltinTypeMember(c Checker*, ownerType nt.Type*, name str) !dclr.Decl*:
    baseName := try typeBaseName(ownerType)
    qualified := try strgs.concat(baseName, ".")
    defer qualified.free()
    methodName := try strgs.concat(qualified, name)
    defer methodName.free()

    declaration, lookupErr := c.module.getDeclFromName(methodName)
    if lookupErr.ok():
        ret declaration
    ..
    if c.coreModule != none && c.coreModule != c.module:
        coreDeclaration, coreLookupErr := c.coreModule.getDeclFromName(methodName)
        if coreLookupErr.ok():
            ret coreDeclaration
        ..
    ..
    throw "method is not declared for the built-in type"
..

isNamespaceDeclaration(declaration dclr.Decl*) bool:
    if declaration == none:
        ret false
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Module:
        ret true
    case dclr.DeclKind.Union:
        ret true
    case dclr.DeclKind.Enum:
        ret true
    case dclr.DeclKind.Proto:
        ret true
    else:
        ret false
    ..
..

union MemberReceiver(
    ImportedModule(module dclr.Module*)
    Namespace(declaration dclr.Decl*)
    DeclaredType(declaration dclr.Decl*)
    BuiltinType
)

ResolvedMemberReceiver(
    receiver MemberReceiver
    ownerType nt.Type*
)

memberAliasIsShadowed(c Checker*, scope dclr.Scope*, name str) bool:
    if scope != none:
        _, lookupError := scope.getDeclFromName(name)
        ret lookupError.ok()
    ..
    if c.module != none:
        _, lookupError := c.module.getDeclFromName(name)
        ret lookupError.ok()
    ..
    ret false
..

ImportedMemberPath(module dclr.Module*, namespace dclr.Decl*)

resolveImportedMemberPath(c Checker*, expression nt.Expr*, scope dclr.Scope*) !ImportedMemberPath:
    match expression as value:
    case nt.Expr.Named:
        if (try isImportedAlias(c, value.name, scope)) && not memberAliasIsShadowed(c, scope, value.name):
            file := try fileForScope(c, scope)
            module := try dclr.getModuleFromPath(try file.importAlias.get(value.name))
            ret ImportedMemberPath(module=module, namespace=none)
        ..
    case nt.Expr.MemberAccess:
        parent := try resolveImportedMemberPath(c, value.owner, scope)
        if parent.module == none && parent.namespace == none:
            ret parent
        ..
        match value.member as member:
        case nt.Expr.Named:
            declaration dclr.Decl* = none
            if parent.module != none:
                found, lookupError := resolveImportedMember(c, parent.module, member.name, scope)
                if lookupError.nok():
                    module := try publicImportedModule(parent.module, member.name)
                    ret ImportedMemberPath(module=module, namespace=none)
                ..
                declaration = found
            else:
                found, lookupError := parent.namespace.access(member.name)
                if lookupError.nok():
                    ret ImportedMemberPath(module=none, namespace=none)
                ..
                declaration = found
            ..
            if isNamespaceDeclaration(declaration):
                ret ImportedMemberPath(module=none, namespace=declaration)
            ..
        else:
        ..
    else:
    ..
    ret ImportedMemberPath(module=none, namespace=none)
..

resolveMemberReceiver(c Checker*, expression nt.Expr*, scope dclr.Scope*) !ResolvedMemberReceiver:
    imported := try resolveImportedMemberPath(c, expression, scope)
    if imported.module != none:
        ret ResolvedMemberReceiver(receiver=MemberReceiver.ImportedModule(module=imported.module), ownerType=none)
    ..
    if imported.namespace != none:
        ret ResolvedMemberReceiver(receiver=MemberReceiver.Namespace(declaration=imported.namespace), ownerType=none)
    ..

    ownerType := try checkExpression(c, expression, scope)
    declaration, lookupError := typeDeclaration(c, ownerType)
    if lookupError.ok():
        ret ResolvedMemberReceiver(receiver=MemberReceiver.DeclaredType(declaration=declaration), ownerType=ownerType)
    ..
    if isBuiltinType(try typeBaseName(ownerType)):
        ret ResolvedMemberReceiver(receiver=MemberReceiver.BuiltinType(), ownerType=ownerType)
    ..
    throw lookupError
..

lookupMember(c Checker*, receiver MemberReceiver, ownerType nt.Type*, name str, scope dclr.Scope*) !dclr.Decl*:
    match receiver as value:
    case MemberReceiver.ImportedModule:
        ret try resolveImportedMember(c, value.module, name, scope)
    case MemberReceiver.Namespace:
        ret try value.declaration.access(name)
    case MemberReceiver.DeclaredType:
        ret try resolveTypeMember(c, value.declaration, ownerType, name)
    case MemberReceiver.BuiltinType:
        ret try resolveBuiltinTypeMember(c, ownerType, name)
    ..
    throw "unrecognized member receiver"
..

appendMemberDeclarationNames(names nt.NodeArray[str]*, declarations dclr.DeclArray) !void:
    for i := 0 to declarations.count():
        try names.pushRight(ctx.alloc, dclr.declarationName(try declarations.get(i)))
    ..
..

appendModuleMemberNames(names nt.NodeArray[str]*, module dclr.Module*, qualifier str) !void:
    if module == none:
        ret
    ..
    module.declsLock.readLock()
    defer module.declsLock.readUnlock()
    for i := 0 to module.decls.count():
        declaration := try module.decls.get(i)
        if declaration.owner.scope != 0:
            continue
        ..
        name := dclr.declarationName(declaration)
        if qualifier != "":
            index, prefixError := strgs.find(name, qualifier)
            if prefixError.nok() || index != 0:
                continue
            ..
            name = try strgs.view(name, qualifier.countBytes(), name.countBytes())
        ..
        try names.pushRight(ctx.alloc, name)
    ..
..

appendDeclaredMemberNames(c Checker*, names nt.NodeArray[str]*, declaration dclr.Decl*, ownerType nt.Type*, depth u64) !void:
    if depth >= 64:
        throw "member type alias is recursive"
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Module:
        try appendModuleMemberNames(names, kind.moduleRef, "")
        ret
    case dclr.DeclKind.Struct:
        try appendMemberDeclarationNames(names, kind.fields)
    case dclr.DeclKind.Union:
        try appendMemberDeclarationNames(names, kind.variants)
    case dclr.DeclKind.Enum:
        try appendMemberDeclarationNames(names, kind.variants)
    case dclr.DeclKind.UnionVariant:
        try appendMemberDeclarationNames(names, kind.fields)
    case dclr.DeclKind.Proto:
        try appendMemberDeclarationNames(names, kind.methods)
    case dclr.DeclKind.Alias:
        aliasType := try typeOfDecl(c, declaration, none)
        try appendDeclaredMemberNames(c, names, try typeDeclaration(c, aliasType), aliasType, depth + 1)
        ret
    else:
        ret
    ..
    if ownerType != none:
        qualifier := try strgs.concat(try typeBaseName(ownerType), ".")
        defer qualifier.free()
        try appendModuleMemberNames(names, declaration.module, qualifier)
    ..
..

collectMemberCandidates(c Checker*, receiver ResolvedMemberReceiver, scope dclr.Scope*) !nt.NodeArray[nt.MemberCandidate]:
    names := nt.emptyNodeArray[str]()
    defer:
        if names.data != none: ctx.alloc.free(names.data) ..
    ..
    match receiver.receiver as value:
    case MemberReceiver.ImportedModule:
        try appendModuleMemberNames(addrof names, value.module, "")
        provider := try gl.files.get(value.module.path)
        for i := 0 to provider.publicImportAliases.count():
            try names.pushRight(ctx.alloc, try provider.publicImportAliases.get(i))
        ..
    case MemberReceiver.Namespace:
        try appendDeclaredMemberNames(c, addrof names, value.declaration, none, 0)
    case MemberReceiver.DeclaredType:
        try appendDeclaredMemberNames(c, addrof names, value.declaration, receiver.ownerType, 0)
    case MemberReceiver.BuiltinType:
        qualifier := try strgs.concat(try typeBaseName(receiver.ownerType), ".")
        defer qualifier.free()
        try appendModuleMemberNames(addrof names, c.module, qualifier)
        if c.coreModule != c.module:
            try appendModuleMemberNames(addrof names, c.coreModule, qualifier)
        ..
    ..

    candidates := nt.emptyNodeArray[nt.MemberCandidate]()
    onerror:
        if candidates.data != none: ctx.alloc.free(candidates.data) ..
    ..
    seen := try hm.new[bool](16, none)
    defer seen.free()
    for i := 0 to names.count():
        name := try names.get(i)
        if name == "" || name == "?" || seen.contains(name):
            continue
        ..
        dot, dotError := strgs.find(name, ".")
        if dotError.ok() || (name.countBytes() >= 2 && strgs.compare(try strgs.view(name, 0, 2), "__")):
            continue
        ..
        declaration, lookupError := lookupMember(c, receiver.receiver, receiver.ownerType, name, scope)
        if lookupError.nok():
            match receiver.receiver as imported:
            case MemberReceiver.ImportedModule:
                if (try publicImportedModule(imported.module, name)) == none:
                    continue
                ..
            else:
                continue
            ..
        ..
        try seen.setBorrowed(name, true)
        try candidates.pushRight(ctx.alloc, nt.MemberCandidate(name=name, declaration=declaration))
    ..
    ret candidates
..

declarationValueType(c Checker*, declaration dclr.Decl*, scope dclr.Scope*) !nt.Type*:
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        ret declaration.declType
    case dclr.DeclKind.Union:
        ret declaration.declType
    case dclr.DeclKind.Enum:
        ret declaration.declType
    case dclr.DeclKind.Proto:
        ret declaration.declType
    else:
        ret try typeOfDecl(c, declaration, scope)
    ..
..

bindMemberOwnerType(c Checker*, type nt.Type*) !void:
    if type == none:
        ret
    ..
    match try canonicalType(type, 0) as value:
    case nt.Type.Pointer:
        try bindMemberOwnerType(c, value.toType)
    case nt.Type.Owned:
        try bindMemberOwnerType(c, value.ofType)
    case nt.Type.Templated:
        declaration := try typeDeclaration(c, value.owner)
        match declaration.kind as kind:
        case dclr.DeclKind.Struct:
            if kind.typeParams.count() != value.args.count():
                throw "generic type argument count does not match the declaration"
            ..
            for i := 0 to kind.typeParams.count():
                try pushTypeBinding(c, try kind.typeParams.get(i), try value.args.get(i))
            ..
        else:
            ret
        ..
    else:
        ret
    ..
..

checkExpression(c Checker*, expression nt.Expr*, scope dclr.Scope*) !nt.Type*:
    ret try checkExpressionWithResultContext(c, expression, scope, none)
..

checkExpressionWithResultContext(c Checker*, expression nt.Expr*, scope dclr.Scope*, expectedResult nt.Type*) !nt.Type*:
    if expression == none:
        throw "missing expression"
    ..
    match expression as value:
    case nt.Expr.Empty:
        ret try makeNodeType(c, nt.Type.Void(x=0))
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number:
            if numberLiteralIsFloat(literal.value):
                value.type = try makeNodeType(c, nt.Type.FloatAny())
            else:
                value.type = try makeNodeType(c, nt.Type.IntAny())
            ..
        case nt.Literal.HexNumber:
            value.type = try makeNodeType(c, nt.Type.IntAny())
        case nt.Literal.String:
            value.type = try makeSimpleType(c, "str")
        case nt.Literal.Boolean:
            value.type = try makeSimpleType(c, "bool")
        case nt.Literal.Char8:
            value.type = try makeSimpleType(c, "u8")
        case nt.Literal.Char32:
            value.type = try makeSimpleType(c, "u32")
        case nt.Literal.None:
            value.type = try makeSimpleType(c, "none")
        ..
        ret value.type
    case nt.Expr.Named:
        declaration := try resolveName(c, value.name, scope)
        value.decl = declaration
        value.type = try typeOfDecl(c, declaration, scope)
        match declaration.kind as namedKind:
        case dclr.DeclKind.Variable:
            value.category = nt.ValueCategory.Place
        case dclr.DeclKind.Argument:
            value.category = nt.ValueCategory.Place
        else:
            value.category = nt.ValueCategory.Value
        ..
        ret value.type
    case nt.Expr.Zero:
        c.failurePos = value.sourcePos
        c.hasFailurePos = true
        c.hasCallDiagnostic = false
        throw "zero requires an expected value type"
    case nt.Expr.EnumVariant:
        c.failurePos = value.sourcePos
        c.hasFailurePos = true
        c.hasCallDiagnostic = false
        throw try enumVariantMessage(value.name, "enum variant .", " requires an expected enum type")
    case nt.Expr.InferredStructConstructor:
        throw "inferred struct constructor requires an expected struct type"
    case nt.Expr.MemberAccess:
        receiver := try resolveMemberReceiver(c, value.owner, scope)
        if c.file.collectDiagnostics && value.memberSpan.sourceStart != 0:
            candidates := try collectMemberCandidates(c, receiver, scope)
            if value.memberCandidates.data != none:
                ctx.alloc.free(value.memberCandidates.data)
            ..
            value.memberCandidates = move candidates
        ..
        memberName str = ""
        match value.member as member:
        case nt.Expr.Named:
            memberName = member.name
        case nt.Expr.Empty:
            throw "expected member name after '.'"
        else:
            throw "member access requires a name"
        ..
        ownerType := receiver.ownerType
        declaration := try lookupMember(c, receiver.receiver, ownerType, memberName, scope)
        bindingCount := c.bindingParams.count()
        defer restoreBindingCount(c, bindingCount)
        if ownerType != none:
            try bindMemberOwnerType(c, ownerType)
        ..
        memberType := try substituteType(c, try declarationValueType(c, declaration, scope))
        match value.member as memberNode:
        case nt.Expr.Named:
            memberNode.decl = declaration
            memberNode.type = memberType
        else:
            throw "member access requires a name"
        ..
        value.type = memberType
        value.isProtoMethod = false
        if ownerType != none:
            ownerDeclaration, ownerError := typeDeclaration(c, ownerType)
            if ownerError.ok():
                match ownerDeclaration.kind as protoKind:
                case dclr.DeclKind.Proto:
                    for i := 0 to protoKind.methods.count():
                        required := try protoKind.methods.get(i)
                        if required == declaration:
                            value.isProtoMethod = true
                            break
                        ..
                    ..
                else:
                    ownerDeclaration = ownerDeclaration
                ..
            ..
        ..
        value.category = nt.ValueCategory.Value
        match declaration.kind as memberKind:
        case dclr.DeclKind.Field:
            if ownerType != none:
                match ownerType as ownerKind:
                case nt.Type.Pointer:
                    value.category = nt.ValueCategory.Place
                else:
                    if try isAssignableExpr(value.owner):
                        value.category = nt.ValueCategory.Place
                    ..
                ..
            ..
        case dclr.DeclKind.Variable:
            value.category = nt.ValueCategory.Place
        else:
            value.category = nt.ValueCategory.Value
        ..
        ret value.type
    case nt.Expr.Subscript:
        value.genericReference = false
        value.genericTypeArg = none
        ownerType := try checkExpression(c, value.owner, scope)
        genericDeclaration := callableDeclaration(value.owner)
        if genericDeclaration != none:
            hasGenericParams := false
            match genericDeclaration.kind as declarationKind:
            case dclr.DeclKind.Function:
                hasGenericParams = declarationKind.typeParams.count() != 0
            case dclr.DeclKind.Struct:
                hasGenericParams = declarationKind.typeParams.count() != 0
            else:
                hasGenericParams = false
            ..
            if hasGenericParams && (try expressionLooksLikeType(c, value.index, scope)):
                genericArgument := try expressionAsType(c, value.index, scope)
                value.genericReference = true
                value.genericTypeArg = genericArgument
                genericArguments := nt.emptyTypeArray()
                try genericArguments.pushRight(ctx.alloc, genericArgument)
                value.type = try instantiateGenericReference(c, genericDeclaration, genericArguments, scope, none)
                value.category = nt.ValueCategory.Value
                ret value.type
            ..
        ..
        indexType nt.Type*
        if isContextualNumericExpression(value.index):
            indexType = try checkExpressionWithExpectedType(c, value.index, try makeSimpleType(c, "u64"), scope)
        else:
            indexType = try checkExpression(c, value.index, scope)
        ..
        if not isIntegerType(indexType):
            throw "subscript index must be an integer"
        ..
        resolvedOwnerType := try canonicalType(ownerType, 0)
        match resolvedOwnerType as owner:
        case nt.Type.Pointer:
            value.type = owner.toType
        case nt.Type.Slice:
            value.type = owner.ofType
        case nt.Type.Owned:
            match owner.ofType as owned:
            case nt.Type.Pointer:
                value.type = owned.toType
            case nt.Type.Slice:
                value.type = owned.ofType
            else:
                throw "subscript requires a pointer or slice"
            ..
        else:
            throw "subscript requires a pointer or slice"
        ..
        value.category = nt.ValueCategory.Place
        ret value.type
    case nt.Expr.Array:
        try checkType(c, value.type, scope, false)
        if isVoidType(value.type) || isThrowingType(value.type):
            throw "array elements cannot have void or throwing types"
        ..
        if not value.inferLength && value.length != none:
            lengthType := try checkExpressionWithExpectedType(c, value.length, try makeSimpleType(c, "u64"), scope)
            if not isIntegerType(lengthType):
                throw "array length must be an integer"
            ..
        ..
        ret try makeSliceType(c, try substituteType(c, value.type))
    case nt.Expr.Embed:
        valueType := try makeSimpleType(c, "str")
        ret valueType
    case nt.Expr.CompilerKnown:
        if value.name == "ERROR_TRACE_SLOTS":
            value.resolvedValue = "1024"
        else:
            throw try strgs.concat("unknown compiler-known constant: ", value.name)
        ..
        valueType := try makeNodeType(c, nt.Type.CompilerKnown(name=value.name, resolvedValue=value.resolvedValue))
        ret valueType
    case nt.Expr.NumberCast:
        try checkType(c, value.sourceType, scope, false)
        try checkType(c, value.type, scope, false)
        source := try substituteType(c, value.sourceType)
        target := try substituteType(c, value.type)
        value.operation = try numberCastOperation(value.kind, source, target)
        actual := try checkExpressionWithExpectedType(c, value.operand, source, scope)
        if not (try sameType(source, actual, 0)):
            throw "number cast operand must have the declared source type"
        ..
        value.sourceType = source
        value.type = target
        ret target
    case nt.Expr.InlineLLVM:
        try checkType(c, value.type, scope, false)
        # Inline LLVM owns its operands as directive input. Leave numeric
        # literals unresolved here: its consumers distinguish literal tokens
        # from runtime values, and the runtime operand path rejects Any types.
        for i := 0 to value.args.count():
            _ := try checkExpression(c, value.args.get(i), scope)
            ..
        try checkInlineLLVMOperation(value.operation, value.args.count())
        if isThrowingType(value.type):
            throw "inline LLVM result cannot have a throwing type"
        ..
        ret try substituteType(c, value.type)
    case nt.Expr.VarDef:
        if value.type == none:
            throw "variable declaration requires an explicit type or initializer"
        ..
        try checkType(c, value.type, scope, false)
        if isVoidType(value.type) || isThrowingType(value.type):
            throw try strgs.concat("variables cannot have void or throwing types: ", value.name)
        ..
        if value.decl != none:
            resolvedType := try substituteType(c, value.type)
            value.decl.declType = resolvedType
            value.decl.semanticState = 2
            value.type = resolvedType
        ..
        ret try substituteType(c, value.type)
    case nt.Expr.VarDefAssign:
        if value.type != none:
            try checkType(c, value.type, scope, false)
        ..
        actual := try checkExpressionWithExpectedType(c, value.assignment, value.type, scope)
        if c.checkingSpecialization:
            actual = try substituteType(c, actual)
        ..
        resultType := value.type
        if value.type == none:
            if isThrowingVoidType(actual):
                resultType = try makeSimpleType(c, "error")
            else:
                resultType = try substituteType(c, actual)
            ..
        else:
            resultType = try substituteType(c, value.type)
            actual = try applyNumericContext(c, value.assignment, resultType, actual)
            if not (try isCompatible(c, resultType, actual)):
                c.failurePos = value.sourcePos
                c.hasFailurePos = true
                try setCallFailureContext(c, value.assignment)
                throw "initializer type is incompatible with the declared variable type"
            ..
        ..
        if isAnyIntegerType(resultType) || isAnyFloatType(resultType):
            if not (try setNumericExpressionFailurePosition(c, value.assignment, 0)):
                c.failurePos = value.sourcePos
                c.hasFailurePos = true
            ..
            throw "numeric variable requires an explicit type or a typed context"
        ..
        if isVoidType(resultType) || isThrowingType(resultType):
            throw try strgs.concat("variables cannot have void or throwing types: ", value.name)
        ..
        if value.decl != none:
            value.decl.declType = resultType
            value.decl.semanticState = 2
            kind := addrof value.decl.kind
            match kind as variable:
            case dclr.DeclKind.Variable:
                variable.type = resultType
            else:
                throw "variable expression is linked to a non-variable declaration"
            ..
            if c.checkingSpecialization && value.type == none:
                try pushLocalTypeBinding(c, value.decl, resultType)
            ..
        ..
        value.type = resultType
        ret resultType
    case nt.Expr.VarDefAssignDestructure:
        priorTryDepth := c.tryDepth
        c.tryDepth = priorTryDepth + 1
        defer c.tryDepth = priorTryDepth
        callType := try checkExpression(c, value.call, scope)
        match callType as throwing:
        case nt.Type.Throwing:
            valueType := throwing.ofType
            if isVoidType(valueType):
                throw "a throwing void call cannot be destructured"
            ..
            expectedValueType := value.type
            if expectedValueType != none:
                try checkType(c, expectedValueType, scope, false)
            ..
            if c.checkingSpecialization:
                expectedValueType = try substituteType(c, expectedValueType)
            ..
            if expectedValueType != none && not (try isCompatible(c, expectedValueType, valueType)):
                expectedShape := try typeShape(expectedValueType)
                actualShape := try typeShape(valueType)
                firstPart := try strgs.concat("destructured value type mismatch: expected ", expectedShape)
                defer firstPart.free()
                secondPart := try strgs.concat(", got ", actualShape)
                defer secondPart.free()
                throw try strgs.concat(firstPart, secondPart)
            ..
            if not c.checkingSpecialization:
                value.type = valueType
            ..
            if value.valueDecl != none && not c.checkingSpecialization:
                value.valueDecl.declType = valueType
                value.valueDecl.semanticState = 2
            ..
            if value.valueDecl != none && c.checkingSpecialization:
                try pushLocalTypeBinding(c, value.valueDecl, valueType)
            ..
            errorType := try makeSimpleType(c, "error")
            if value.errorDecl != none && not c.checkingSpecialization:
                declaredErrorType := value.errorDecl.declType
                if declaredErrorType != none:
                    try checkType(c, declaredErrorType, scope, false)
                    if not (try isCompatible(c, errorType, declaredErrorType)):
                        throw "destructured error type does not match the error type"
                    ..
                ..
                value.errorDecl.declType = errorType
                value.errorDecl.semanticState = 2
            ..
            if value.errorDecl != none && c.checkingSpecialization:
                value.errorDecl.declType = errorType
                try pushLocalTypeBinding(c, value.errorDecl, errorType)
            ..
            ret valueType
        else:
            throw "destructuring requires a throwing call"
        ..
    case nt.Expr.TypeInfo:
        try checkType(c, value.operand, scope, false)
        if isVoidType(value.operand):
            throw "typeinfo cannot be applied to void"
        ..
        descriptor := try makeSimpleType(c, "TypeInfo")
        match descriptor as named:
        case nt.Type.Named:
            named.decl = try coreTypeDeclaration(c, "TypeInfo")
        else:
            throw "invalid core TypeInfo type"
        ..
        value.type = try makePointerType(c, descriptor)
        ret value.type
    case nt.Expr.Sizeof:
        try checkType(c, value.operand, scope, false)
        if isVoidType(value.operand):
            throw "sizeof cannot be applied to void"
        ..
        value.type = try makeSimpleType(c, "u64")
        ret value.type
    case nt.Expr.Unary:
        operandType nt.Type*
        if value.op == tkt.KwType.NOT:
            operandType = try checkExpressionWithExpectedType(c, value.operand, try makeSimpleType(c, "bool"), scope)
        else:
            operandType = try checkExpression(c, value.operand, scope)
        ..
        if value.op == tkt.KwType.MINUS:
            if not isNumericType(operandType):
                throw "unary minus requires a numeric operand"
            ..
            value.type = operandType
        elif value.op == tkt.KwType.NOT:
            if not isBoolType(operandType):
                throw "logical not requires a bool operand"
            ..
            value.type = try makeSimpleType(c, "bool")
        elif value.op == tkt.KwType.TILDE:
            if not isIntegerType(operandType):
                throw "bitwise not requires an integer operand"
            ..
            value.type = operandType
        elif value.op == tkt.KwType.ASTERIX:
            match operandType as pointer:
            case nt.Type.Pointer:
                value.type = pointer.toType
            case nt.Type.Owned:
                match pointer.ofType as ownedPointer:
                case nt.Type.Pointer:
                    value.type = ownedPointer.toType
                else:
                    throw "dereference requires a pointer"
                ..
            else:
                throw "dereference requires a pointer"
            ..
            value.category = nt.ValueCategory.Place
        elif value.op == tkt.KwType.AMPERSAND || value.op == tkt.KwType.ADDROF:
            value.type = try makePointerType(c, operandType)
        else:
            throw "unsupported unary operator"
        ..
        if value.category == nt.ValueCategory.Unresolved:
            value.category = nt.ValueCategory.Value
        ..
        value.floatingPoint = value.op == tkt.KwType.MINUS && isFloatType(operandType)
        ret value.type
    case nt.Expr.Move:
        value.type = try checkExpression(c, value.operand, scope)
        ret value.type
    case nt.Expr.Binary:
        leftType nt.Type*
        rightType nt.Type*
        if value.op == tkt.KwType.ANDAND || value.op == tkt.KwType.OROR:
            boolType := try makeSimpleType(c, "bool")
            leftType = try checkExpressionWithExpectedType(c, value.left, boolType, scope)
            rightType = try checkExpressionWithExpectedType(c, value.right, boolType, scope)
        elif isContextualExpression(value.left) && not isContextualExpression(value.right):
            rightType = try checkExpression(c, value.right, scope)
            leftType = try checkExpressionWithExpectedType(c, value.left, rightType, scope)
        elif isContextualExpression(value.right) && not isContextualExpression(value.left):
            leftType = try checkExpression(c, value.left, scope)
            rightType = try checkExpressionWithExpectedType(c, value.right, leftType, scope)
        else:
            leftType = try checkExpression(c, value.left, scope)
            rightType = try checkExpression(c, value.right, scope)
        ..
        if value.op == tkt.KwType.PLUS || value.op == tkt.KwType.MINUS || value.op == tkt.KwType.ASTERIX || value.op == tkt.KwType.SLASH || value.op == tkt.KwType.PERCENT:
            if not isNumericType(leftType) || not isNumericType(rightType):
                throw "arithmetic operators require numeric operands"
            ..
            value.type = try numericPromotion(c, leftType, rightType)
        elif value.op == tkt.KwType.CMP_LT || value.op == tkt.KwType.CMP_GT || value.op == tkt.KwType.CMP_LTEQ || value.op == tkt.KwType.CMP_GTEQ:
            leftIsAnyNumeric := isAnyIntegerType(leftType) || isAnyFloatType(leftType)
            rightIsAnyNumeric := isAnyIntegerType(rightType) || isAnyFloatType(rightType)
            if leftIsAnyNumeric && not rightIsAnyNumeric && isContextualExpression(value.left):
                leftType = try checkExpressionWithExpectedType(c, value.left, rightType, scope)
            elif rightIsAnyNumeric && not leftIsAnyNumeric && isContextualExpression(value.right):
                rightType = try checkExpressionWithExpectedType(c, value.right, leftType, scope)
            ..
            if not isNumericType(leftType) || not isNumericType(rightType):
                throw "ordering comparisons require numeric operands"
            ..
            if isAnyIntegerType(leftType) || isAnyFloatType(leftType) || isAnyIntegerType(rightType) || isAnyFloatType(rightType):
                foundPosition := try setNumericExpressionFailurePosition(c, value.left, 0)
                if not foundPosition:
                    _ := try setNumericExpressionFailurePosition(c, value.right, 0)
                ..
                throw "numeric comparison requires a concrete type context"
            ..
            value.type = try makeSimpleType(c, "bool")
        elif value.op == tkt.KwType.CMP_EQ || value.op == tkt.KwType.CMP_NEQ:
            leftIsAnyNumeric := isAnyIntegerType(leftType) || isAnyFloatType(leftType)
            rightIsAnyNumeric := isAnyIntegerType(rightType) || isAnyFloatType(rightType)
            if leftIsAnyNumeric && not rightIsAnyNumeric && isContextualExpression(value.left):
                leftType = try checkExpressionWithExpectedType(c, value.left, rightType, scope)
            elif rightIsAnyNumeric && not leftIsAnyNumeric && isContextualExpression(value.right):
                rightType = try checkExpressionWithExpectedType(c, value.right, leftType, scope)
            ..
            if isAnyIntegerType(leftType) || isAnyFloatType(leftType) || isAnyIntegerType(rightType) || isAnyFloatType(rightType):
                foundPosition := try setNumericExpressionFailurePosition(c, value.left, 0)
                if not foundPosition:
                    _ := try setNumericExpressionFailurePosition(c, value.right, 0)
                ..
                throw "numeric comparison requires a concrete type context"
            ..
            if not (try isCompatible(c, leftType, rightType)) && not (try isCompatible(c, rightType, leftType)):
                c.failurePos = value.sourcePos
                c.hasFailurePos = true
                throw "comparison operands have incompatible types"
            ..
            value.protoEquality = try isProtocolValueType(c, leftType)
            value.stringEquality = isStringValueType(leftType, 0)
            value.type = try makeSimpleType(c, "bool")
        elif value.op == tkt.KwType.ANDAND || value.op == tkt.KwType.OROR:
            if not isBoolType(leftType) || not isBoolType(rightType):
                throw "logical operators require bool operands"
            ..
            value.type = try makeSimpleType(c, "bool")
        elif value.op == tkt.KwType.SHIFT_L || value.op == tkt.KwType.SHIFT_R:
            if not isIntegerType(leftType) || not isIntegerType(rightType):
                throw "shift operators require integer operands"
            ..
            value.type = try numericPromotion(c, leftType, rightType)
        elif value.op == tkt.KwType.AMPERSAND || value.op == tkt.KwType.CARET || value.op == tkt.KwType.PIPE:
            if isBoolType(leftType) && isBoolType(rightType):
                value.type = try makeSimpleType(c, "bool")
            elif isIntegerType(leftType) && isIntegerType(rightType):
                value.type = try numericPromotion(c, leftType, rightType)
            else:
                throw "bitwise operators require matching bool or integer operands"
            ..
        else:
            throw "unsupported binary operator"
        ..
        comparison := value.op == tkt.KwType.CMP_EQ || value.op == tkt.KwType.CMP_NEQ || value.op == tkt.KwType.CMP_LT || value.op == tkt.KwType.CMP_LTEQ || value.op == tkt.KwType.CMP_GT || value.op == tkt.KwType.CMP_GTEQ
        operationType := value.type
        if comparison:
            operationType = leftType
        ..
        value.floatingPoint = isFloatType(operationType)
        value.unsignedOperation = isUnsignedType(operationType)
        ret value.type
    case nt.Expr.DirectCall:
        if value.decl == none:
            throw "direct call has no linked declaration"
        ..
        match value.decl.kind as directKind:
        case dclr.DeclKind.Function:
            priorDiagnostic := saveCallDiagnostic(c)
            c.callDiagnosticPos = value.sourcePos
            c.hasCallDiagnosticSpan = false
            c.callSignaturePos = value.decl.sourcePos
            c.hasCallDiagnostic = true
            if directKind.typeParams.count() != 0:
                value.type = try instantiateGenericCall(c, value.decl, value.args, nt.emptyTypeArray(), scope, addrof value.typeArgs, expectedResult)
            else:
                value.type = try checkCallDecl(c, value.decl, value.args, scope)
            ..
            restoreCallDiagnostic(c, priorDiagnostic)
        case dclr.DeclKind.Struct:
            if directKind.typeParams.count() != 0:
                value.type = try instantiateGenericCall(c, value.decl, value.args, nt.emptyTypeArray(), scope, addrof value.typeArgs, expectedResult)
            else:
                value.type = try checkCallDecl(c, value.decl, value.args, scope)
            ..
        else:
            callableType := try typeOfDecl(c, value.decl, scope)
            value.type = try checkCallableValue(c, callableType, value.args, scope)
        ..
        value.callKind = checkedDeclarationCallKind(value.decl)
        ret value.type
    case nt.Expr.TemplatedDirectCall:
        if value.decl == none:
            throw "generic call has no linked declaration"
        ..
        priorDiagnostic := saveCallDiagnostic(c)
        c.callDiagnosticPos = value.sourcePos
        c.hasCallDiagnosticSpan = false
        c.callSignaturePos = value.decl.sourcePos
        c.hasCallDiagnostic = true
        value.type = try instantiateGenericCall(c, value.decl, value.args, value.typeArgs, scope, addrof value.typeArgs, expectedResult)
        value.callKind = checkedDeclarationCallKind(value.decl)
        restoreCallDiagnostic(c, priorDiagnostic)
        ret value.type
    case nt.Expr.IndirectCall:
        priorDiagnostic := saveCallDiagnostic(c)
        c.callDiagnosticPos = callTargetPosition(value.owner, value.sourcePos)
        c.callDiagnosticStart = value.sourceStart
        c.callDiagnosticEnd = value.sourceEnd
        c.hasCallDiagnosticSpan = value.sourceEnd > value.sourceStart
        c.callArgumentSpans = value.argumentSpans
        c.callSignaturePos = org.FilePos(line=0, column=0)
        c.callSignatureFile = none
        match value.owner as callOwner:
        case nt.Expr.Named:
            if callOwner.decl != none:
                c.callSignaturePos = callOwner.decl.sourcePos
            ..
        case nt.Expr.MemberAccess:
            match callOwner.member as named:
            case nt.Expr.Named:
                if named.decl != none:
                    c.callSignaturePos = named.decl.sourcePos
                ..
            else:
                c.callSignaturePos = c.callSignaturePos
            ..
        else:
            c.callSignaturePos = c.callSignaturePos
        ..
        c.hasCallDiagnostic = true
        value.type = try checkIndirectCall(c, value.owner, value.args, scope, addrof value.typeArgs, expectedResult)
        resolution := try resolveCall(c, value.owner)
        value.callKind = resolution.kind
        value.target = resolution.target
        restoreCallDiagnostic(c, priorDiagnostic)
        ret value.type
    case nt.Expr.TemplatedIndirectCall:
        priorDiagnostic := saveCallDiagnostic(c)
        c.callDiagnosticPos = callTargetPosition(value.owner, value.sourcePos)
        c.callDiagnosticStart = value.sourceStart
        c.callDiagnosticEnd = value.sourceEnd
        c.hasCallDiagnosticSpan = value.sourceEnd > value.sourceStart
        c.callArgumentSpans = value.argumentSpans
        c.callSignaturePos = org.FilePos(line=0, column=0)
        c.callSignatureFile = none
        c.hasCallDiagnostic = true
        if protoImplOperation(value.owner) != "":
            value.type = try checkProtoImplCall(c, value.owner, value.args, value.typeArgs, scope)
            resolution := try resolveCall(c, value.owner)
            value.callKind = resolution.kind
            value.target = resolution.target
            restoreCallDiagnostic(c, priorDiagnostic)
            ret value.type
        ..
        if protoViewOperation(value.owner) != "":
            value.type = try checkProtoViewCall(c, value.owner, value.args, value.typeArgs, scope)
            resolution := try resolveCall(c, value.owner)
            value.callKind = resolution.kind
            value.target = resolution.target
            restoreCallDiagnostic(c, priorDiagnostic)
            ret value.type
        ..
        _ := try checkExpression(c, value.owner, scope)
        declaration := callableDeclaration(value.owner)
        if declaration == none:
            throw "generic call target must name a generic function or type"
        ..
        value.type = try instantiateGenericCall(c, declaration, value.args, value.typeArgs, scope, addrof value.typeArgs, expectedResult)
        resolution := try resolveCall(c, value.owner)
        value.callKind = resolution.kind
        value.target = resolution.target
        restoreCallDiagnostic(c, priorDiagnostic)
        ret value.type
    case nt.Expr.GenericApply:
        _ := try checkExpression(c, value.owner, scope)
        declaration := callableDeclaration(value.owner)
        if declaration == none:
            throw "generic application target must name a generic declaration"
        ..
        value.type = try instantiateGenericReference(c, declaration, value.typeArgs, scope, addrof value.typeArgs)
        ret value.type
    case nt.Expr.Try:
        if c.deferDepth != 0:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            c.hasFailureSourceSpan = value.sourceEnd > value.sourceStart
            c.failureSourceStart = value.sourceStart
            c.failureSourceEnd = value.sourceEnd
            throw "try cannot be used in a deferred statement or expression"
        ..
        if c.returnType == none || not isThrowingType(c.returnType):
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            c.hasFailureSourceSpan = value.sourceEnd > value.sourceStart
            c.failureSourceStart = value.sourceStart
            c.failureSourceEnd = value.sourceEnd
            throw "try requires a throwing function"
        ..
        priorTryDepth := c.tryDepth
        c.tryDepth = priorTryDepth + 1
        defer c.tryDepth = priorTryDepth
        callContext nt.Type* = none
        if expectedResult != none:
            callContext = try makeNodeType(c, nt.Type.Throwing(ofType=expectedResult))
        ..
        callType := try checkExpressionWithResultContext(c, value.call, scope, callContext)
        match callType as throwing:
        case nt.Type.Throwing:
            value.type = throwing.ofType
        else:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            c.hasCallDiagnostic = false
            c.hasFailureSourceSpan = value.sourceEnd > value.sourceStart
            c.failureSourceStart = value.sourceStart
            c.failureSourceEnd = value.sourceEnd
            throw "try requires a throwing call"
        ..
        ret value.type
    case nt.Expr.Assign:
        if value.isCallDesignator:
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            throw "named arguments require a function declaration"
        ..
        previousFailurePos := c.failurePos
        previousHasFailurePos := c.hasFailurePos
        c.failurePos = value.sourcePos
        c.hasFailurePos = true
        targetType := try checkExpression(c, value.assignee, scope)
        if not (try isAssignableExpr(value.assignee)):
            throw "expression is not assignable"
        ..
        try checkAssignmentTarget(c, value.assignee, scope)
        actualType := try checkExpressionWithExpectedType(c, value.expr, targetType, scope)
        actualType = try applyNumericContext(c, value.expr, targetType, actualType)
        if not (try isCompatible(c, targetType, actualType)):
            try setCallFailureContext(c, value.expr)
            if c.hasCallDiagnostic:
                c.failurePos = c.callDiagnosticPos
            ..
            throw "assignment has an incompatible value type"
        ..
        c.failurePos = previousFailurePos
        c.hasFailurePos = previousHasFailurePos
        value.type = targetType
        ret value.type
    case nt.Expr.Return:
        if c.deferDepth != 0:
            throw "ret cannot be used in a deferred statement or expression"
        ..
        if c.returnType == none:
            throw "return is not valid outside a function"
        ..
        if value.expr == none:
            if not isVoidType(c.returnType) && not isThrowingVoidType(c.returnType):
                throw "non-void function must return a value"
            ..
        else:
            expectedType := c.returnType
            if isThrowingType(expectedType):
                match expectedType as throwing:
                case nt.Type.Throwing:
                    expectedType = throwing.ofType
                else:
                    expectedType = c.returnType
                ..
            ..
            expectedType = stripOwnedType(expectedType)
            actualType nt.Type*
            match value.expr as returned:
            case nt.Expr.IndirectCall:
                if protoViewOperation(returned.owner) != "" && returned.args.count() == 0:
                    inferredProto := nt.emptyTypeArray()
                    try inferredProto.pushRight(ctx.alloc, expectedType)
                    actualType = try checkProtoViewCall(c, returned.owner, returned.args, inferredProto, scope)
                    returned.type = actualType
                    resolution := try resolveCall(c, returned.owner)
                    returned.callKind = resolution.kind
                    returned.target = resolution.target
                else:
                    actualType = try checkExpressionWithExpectedType(c, value.expr, expectedType, scope)
                ..
            else:
                actualType = try checkExpressionWithExpectedType(c, value.expr, expectedType, scope)
            ..
            actualType = try applyNumericContext(c, value.expr, expectedType, actualType)
            if not (try isCompatible(c, expectedType, actualType)):
                throw "return value has an incompatible type"
            ..
        ..
        ret c.returnType
    case nt.Expr.Throw:
        if c.returnType == none || not isThrowingType(c.returnType):
            throw "throw is only valid in a throwing function"
        ..
        thrownType := try checkExpression(c, value.expr, scope)
        thrownTypeName := canonicalTypeName(stripOwnedType(thrownType), 0)
        if thrownTypeName != "error" && thrownTypeName != "str":
            throw try strgs.concat("throw requires an error or string value, got ", try typeShape(thrownType))
        ..
        ret c.returnType
    ..
    throw "unsupported expression"
..

# IEEE significand precision includes the implicit leading bit. The
# largest integer requiring any of these precisions also fits its exponent range.
floatPrecision(width u64) u64:
    if width == 16: ret 11 ..
    if width == 32: ret 24 ..
    if width == 64: ret 53 ..
    if width == 128: ret 113 ..
    ret 0
..

safeNumberCastMessage(sourceName str, targetName str, reason str) !$str:
    message := try builder.new()
    defer message.free()
    try message.appendBorrowed("cannot safely cast ")
    try message.appendBorrowed(sourceName)
    try message.appendBorrowed(" to ")
    try message.appendBorrowed(targetName)
    try message.appendBorrowed(" because ")
    try message.appendBorrowed(reason)
    ret try message.build()
..

numberCastOperation(kind nt.NumberCastKind, sourceType nt.Type*, targetType nt.Type*) !nt.NumberCastOperation:
    sourceName := canonicalTypeName(sourceType, 0)
    targetName := canonicalTypeName(targetType, 0)
    source := numericInfoForName(sourceName)
    target := numericInfoForName(targetName)
    if source.width == 0 || target.width == 0:
        throw "number cast requires concrete integer or floating-point types"
    ..
    if source.floating && target.integer:
        throw "number cast from floating-point to integer is unsupported"
    ..
    if kind == nt.NumberCastKind.TRUNC && (not source.integer || not target.integer || source.width <= target.width):
        throw "number truncation requires a strictly narrower integer destination"
    ..
    if kind == nt.NumberCastKind.EXT && (not source.integer || not target.integer || source.width >= target.width):
        throw "number extension requires a strictly wider integer destination"
    ..
    if source.integer && target.floating:
        precision := source.width
        if not source.unsigned: precision = precision - 1 ..
        if kind == nt.NumberCastKind.SAFE && precision > floatPrecision(target.width):
            throw try safeNumberCastMessage(sourceName, targetName, "some values would be rounded")
        ..
        if source.unsigned: ret nt.NumberCastOperation.UITOFP ..
        ret nt.NumberCastOperation.SITOFP
    ..
    if kind == nt.NumberCastKind.SAFE && not isImplicitNumericConversion(targetType, sourceType):
        reason str = "some values are outside the destination type's range"
        if source.floating:
            reason = "some values would be rounded or overflow"
        elif not source.unsigned && target.unsigned:
            reason = "the destination type cannot hold negative values"
        ..
        throw try safeNumberCastMessage(sourceName, targetName, reason)
    ..
    if source.width == target.width: ret nt.NumberCastOperation.IDENTITY ..
    if source.floating:
        if source.width < target.width: ret nt.NumberCastOperation.FPEXT ..
        ret nt.NumberCastOperation.FPTRUNC
    ..
    if source.width > target.width: ret nt.NumberCastOperation.TRUNC ..
    if source.unsigned: ret nt.NumberCastOperation.ZEXT ..
    ret nt.NumberCastOperation.SEXT
..

checkInlineLLVMOperation(operation str, count u64) !void:
    expected u64
    if operation == "offset": expected = 2
    elif operation == "ptrtoint" || operation == "inttoptr" || operation == "sext" || operation == "zext" || operation == "trunc" || operation == "bitcast" || operation == "sitofp" || operation == "uitofp" || operation == "fptosi" || operation == "fptoui" || operation == "reinterpret": expected = 1
    elif operation == "load_volatile": expected = 2
    elif operation == "store_volatile": expected = 3
    elif operation == "atomic_load": expected = 3
    elif operation == "atomic_store": expected = 4
    elif operation == "atomic_rmw": expected = 5
    elif operation == "cmpxchg_old": expected = 6
    elif operation == "asm_sideeffect": expected = 1
    elif operation == "sideeffect" || operation == "trap": expected = 0
    elif operation == "expect": expected = 2
    elif operation == "fence" || operation == "assume": expected = 1
    elif operation == "bswap" || operation == "bitreverse" || operation == "ctpop" || operation == "ctlz" || operation == "cttz": expected = 1
    else:
        throw "unknown inline LLVM operation"
    ..
    if count != expected:
        throw "inline LLVM operation has an invalid operand count"
    ..
..

isProtocolValueType(c Checker*, type nt.Type*) !bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Pointer:
        # A pointer to a protocol compares by pointer identity. Protocol
        # aggregate equality is only needed when comparing the erased value
        # itself; routing pointer values through that lowering emits
        # extractvalue instructions against LLVM ptr.
        ret false
    case nt.Type.Owned:
        ret try isProtocolValueType(c, value.ofType)
    case nt.Type.Named:
        if value.decl == none:
            ret false
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Proto:
            ret true
        case dclr.DeclKind.Alias:
            ret try isProtocolValueType(c, declaration.target)
        else:
            ret false
        ..
    else:
        ret false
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

isThrowingVoidType(type nt.Type*) bool:
    if type == none:
        ret false
    ..
    match type as value:
    case nt.Type.Throwing:
        ret isVoidType(value.ofType)
    else:
        ret false
    ..
..

isAssignableExpr(expression nt.Expr*) !bool:
    if expression == none:
        ret false
    ..
    match expression as value:
    case nt.Expr.Named:
        if value.category == nt.ValueCategory.Unresolved: throw "named expression has no checked value category" ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.MemberAccess:
        if value.category == nt.ValueCategory.Unresolved: throw "member access has no checked value category" ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.Subscript:
        if value.category == nt.ValueCategory.Unresolved: throw "subscript has no checked value category" ..
        ret value.category == nt.ValueCategory.Place
    case nt.Expr.Unary:
        if value.category == nt.ValueCategory.Unresolved: throw "unary expression has no checked value category" ..
        ret value.category == nt.ValueCategory.Place
    else:
        ret false
    ..
..

checkAssignmentTarget(c Checker*, expression nt.Expr*, scope dclr.Scope*) !void:
    match expression as value:
    case nt.Expr.Named:
        if value.decl == none:
            value.decl = try resolveName(c, value.name, scope)
        ..
        match value.decl.kind as kind:
        case dclr.DeclKind.Variable:
            if kind.isConst:
                throw "cannot assign to a constant"
            ..
        case dclr.DeclKind.Argument:
            ret
        else:
            throw "declaration is not assignable"
        ..
    case nt.Expr.MemberAccess:
        match value.member as named:
        case nt.Expr.Named:
            if named.decl == none:
                throw "member assignment has no linked declaration"
            ..
            match named.decl.kind as kind:
            case dclr.DeclKind.Field:
                kind = kind
            case dclr.DeclKind.Variable:
                if kind.isConst:
                    throw "cannot assign to a constant"
                ..
            else:
                throw "member declaration is not assignable"
            ..
        else:
            throw "member assignment requires a named field"
        ..
        skipOwnerAssignment := false
        if expressionIsDottedName(value.owner):
            firstOwnerName := expressionFirstName(value.owner)
            if firstOwnerName != "" && (try isImportedAlias(c, firstOwnerName, scope)):
                skipOwnerAssignment = true
            ..
        ..
        if not skipOwnerAssignment:
            try checkAssignmentTarget(c, value.owner, scope)
        ..
    case nt.Expr.Subscript:
        ret
    case nt.Expr.Unary:
        if value.op == tkt.KwType.ASTERIX:
            ret
        ..
        throw "expression is not assignable"
    else:
        throw "expression is not assignable"
    ..
..

setCallArgumentFailureSpan(c Checker*, index u64) !void:
    if index >= c.callArgumentSpans.count():
        ret
    ..

    span := try c.callArgumentSpans.get(index)
    c.failureSourceStart = span.sourceStart
    c.failureSourceEnd = span.sourceEnd
    c.hasFailureSourceSpan = span.sourceEnd > span.sourceStart
..

checkCallArgsWithTypes(c Checker*, expected nt.NodeArray[nt.Type*], actual nt.NodeArray[nt.Expr*], actualTypes nt.TypePointerArray, scope dclr.Scope*) !void:
    if expected.count() != actual.count() || (actualTypes.count() != 0 && actual.count() != actualTypes.count()):
        throw "call argument count does not match the function signature"
    ..
    for i := 0 to actual.count():
        expectedType := try expected.get(i)
        try checkType(c, expectedType, scope, false)
        actualType nt.Type* = none
        if actualTypes.count() != 0:
            actualType = try actualTypes.get(i)
        ..
        if actualType == none:
            actualType = try checkExpressionWithExpectedType(c, actual.get(i), expectedType, scope)
        ..
        if c.tryDepth != 0 && isThrowingType(actualType):
            match actualType as value:
            case nt.Type.Throwing:
                actualType = value.ofType
            else:
            ..
        ..
        actualType = try applyNumericContext(c, actual.get(i), expectedType, actualType)
        if not (try isCompatible(c, expectedType, actualType)):
            try setCallArgumentFailureSpan(c, i)
            throw "call argument type is incompatible with the function signature"
        ..
    ..
..

inferenceArgumentTypes(c Checker*, expressions nt.NodeArray[nt.Expr*], formals nt.NodeArray[nt.Type*], scope dclr.Scope*) !$nt.TypePointerArray:
    types := nt.emptyTypePointerArray()
    try types.reserve(ctx.alloc, expressions.count())
    for i := 0 to expressions.count():
        expression := try expressions.get(i)
        if formals.count() != 0 && not (try containsUnboundTypeParameter(c, try formals.get(i), 0)):
            # The concrete formal can contextualize this argument after inference.
            try types.pushRight(ctx.alloc, none)
            continue
        ..
        match expression as value:
        case nt.Expr.Zero:
            try types.pushRight(ctx.alloc, none)
        case nt.Expr.EnumVariant:
            try types.pushRight(ctx.alloc, none)
        case nt.Expr.InferredStructConstructor:
            try types.pushRight(ctx.alloc, none)
        else:
            if isContextualNumericExpression(expression):
                try types.pushRight(ctx.alloc, none)
            else:
                try types.pushRight(ctx.alloc, try checkExpression(c, expression, scope))
            ..
        ..
    ..
    ret move types
..

isContextualNumericExpression(expression nt.Expr*) bool:
    if expression == none:
        ret false
    ..
    match expression as value:
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number:
            ret true
        case nt.Literal.HexNumber:
            ret true
        else:
            ret false
        ..
    case nt.Expr.Unary:
        ret value.op == tkt.KwType.MINUS && isContextualNumericExpression(value.operand)
    case nt.Expr.Binary:
        arithmetic := value.op == tkt.KwType.PLUS || value.op == tkt.KwType.MINUS || value.op == tkt.KwType.ASTERIX || value.op == tkt.KwType.SLASH || value.op == tkt.KwType.PERCENT
        bitwise := value.op == tkt.KwType.AMPERSAND || value.op == tkt.KwType.CARET || value.op == tkt.KwType.PIPE
        ret (arithmetic || bitwise) && isContextualNumericExpression(value.left) && isContextualNumericExpression(value.right)
    else:
        ret false
    ..
..

checkCallArgs(c Checker*, expected nt.NodeArray[nt.Type*], actual nt.NodeArray[nt.Expr*], scope dclr.Scope*) !void:
    try checkCallArgsWithTypes(c, expected, actual, nt.emptyTypePointerArray(), scope)
..

checkArrayConstructor(c Checker*, arrayExpression nt.Expr*, arguments nt.NodeArray[nt.Expr*], scope dclr.Scope*) !nt.Type*:
    match arrayExpression as array:
    case nt.Expr.Array:
        try checkType(c, array.type, scope, false)
        if array.length != none:
            lengthType := try checkExpressionWithExpectedType(c, array.length, try makeSimpleType(c, "u64"), scope)
            if not isIntegerType(lengthType):
                throw "array length must be an integer"
            ..
        ..
        expected := nt.emptyTypeArray()
        actualExpressions := nt.emptyExpressionArray()
        seenIndices := nt.emptyIndexArray()
        array.resolvedIndices = nt.emptyIndexArray()
        positionalIndex u64 = 0
        fixedLength u64 = 0
        hasFixedLength := false
        if array.length != none && (try constantExpression(c, array.length, 0)):
            fixedLength = try constantUnsignedInteger(c, array.length, 0)
            hasFixedLength = true
            array.resolvedLength = fixedLength
            array.hasResolvedLength = true
        ..
        for i := 0 to arguments.count():
            try expected.pushRight(ctx.alloc, array.type)
            argument := try arguments.get(i)
            index u64 = positionalIndex
            match argument as designated:
            case nt.Expr.Assign:
                indexType := try checkExpressionWithExpectedType(c, designated.assignee, try makeSimpleType(c, "u64"), scope)
                if not isIntegerType(indexType):
                    throw "array initializer index must be an integer"
                ..
                if not (try constantExpression(c, designated.assignee, 0)):
                    throw "array initializer index must be a compile-time constant"
                ..
                index = try constantUnsignedInteger(c, designated.assignee, 0)
                designated.resolvedFieldIndex = index
                try actualExpressions.pushRight(ctx.alloc, designated.expr)
            else:
                try actualExpressions.pushRight(ctx.alloc, argument)
            ..
            match argument as positional:
            case nt.Expr.Assign:
                positionalIndex = positionalIndex
            else:
                positionalIndex = positionalIndex + 1
            ..
            if hasFixedLength && index >= fixedLength:
                throw "array initializer index is outside the fixed array length"
            ..
            for priorIndex := 0 to seenIndices.count():
                prior := try seenIndices.get(priorIndex)
                if prior == index:
                    throw "array initializer index is specified more than once"
                ..
            ..
            try seenIndices.pushRight(ctx.alloc, index)
            try array.resolvedIndices.pushRight(ctx.alloc, index)
        ..
        try checkCallArgs(c, expected, actualExpressions, scope)
        ret try makeSliceType(c, try substituteType(c, array.type))
    else:
        throw "array constructor requires an array type"
    ..
    throw "array constructor requires an array type"
..

checkCallableValue(c Checker*, callableType nt.Type*, arguments nt.NodeArray[nt.Expr*], scope dclr.Scope*) !nt.Type*:
    resolvedType := try canonicalType(callableType, 0)
    match resolvedType as value:
    case nt.Type.Function:
        try checkCallArgs(c, value.args, arguments, scope)
        ret value.returnType
    case nt.Type.Throwing:
        innerType := try canonicalType(value.ofType, 0)
        match innerType as function:
        case nt.Type.Function:
            try checkCallArgs(c, function.args, arguments, scope)
            ret try makeNodeType(c, nt.Type.Throwing(ofType=function.returnType))
        else:
            throw "expression is not callable"
        ..
    else:
        throw "expression is not callable"
    ..
..

structArgumentFieldIndex(structure dclr.Decl*, argument nt.Expr*, positionalIndex u64) !u64:
    match argument as value:
    case nt.Expr.Assign:
        match value.assignee as named:
        case nt.Expr.Named:
            fields := structure.kind
            match fields as structKind:
            case dclr.DeclKind.Struct:
                for i := 0 to structKind.fields.count():
                    field := try structKind.fields.get(i)
                    match field.kind as fieldKind:
                    case dclr.DeclKind.Field:
                        if fieldKind.name == named.name:
                            # Record the resolved field on the constructor
                            # designator so later stages use declaration
                            # identity instead of repeating a name lookup.
                            named.decl = field
                            named.type = fieldKind.type
                            value.resolvedFieldIndex = i
                            value.hasResolvedFieldIndex = true
                            ret i
                        ..
                    else:
                        continue
                    ..
                ..
            else:
                throw "constructor declaration is not a struct"
            ..
            throw "constructor names an unknown field"
        else:
            throw "constructor field initializer must use a field name"
        ..
    else:
        ret positionalIndex
    ..
    ret positionalIndex
..

structArgumentValue(argument nt.Expr*) !nt.Expr*:
    match argument as value:
    case nt.Expr.Assign:
        ret value.expr
    else:
        ret argument
    ..
..

unionVariantArgumentFieldIndex(variant dclr.Decl*, argument nt.Expr*, positionalIndex u64) !u64:
    match argument as value:
    case nt.Expr.Assign:
        match value.assignee as named:
        case nt.Expr.Named:
            match variant.kind as variantKind:
            case dclr.DeclKind.UnionVariant:
                for i := 0 to variantKind.fields.count():
                    field := try variantKind.fields.get(i)
                    match field.kind as fieldKind:
                    case dclr.DeclKind.Field:
                        if fieldKind.name == named.name:
                            named.decl = field
                            named.type = fieldKind.type
                            value.resolvedFieldIndex = i
                            value.hasResolvedFieldIndex = true
                            ret i
                        ..
                    else:
                        continue
                    ..
                ..
                throw "union variant constructor names an unknown field"
            else:
                throw "union constructor declaration is not a variant"
            ..
        else:
            throw "union variant field initializer must use a field name"
        ..
    else:
        ret positionalIndex
    ..
    ret positionalIndex
..

checkUnionVariantConstructorArgs(c Checker*, declaration dclr.Decl*, arguments nt.NodeArray[nt.Expr*], scope dclr.Scope*) !void:
    match declaration.kind as variant:
    case dclr.DeclKind.UnionVariant:
        if variant.fields.count() != arguments.count():
            throw "constructor argument count does not match the union variant fields"
        ..
        actualExpressions := try constructorArgumentExpressions(arguments)
        for i := 0 to arguments.count():
            argument := try arguments.get(i)
            fieldIndex := try unionVariantArgumentFieldIndex(declaration, argument, i)
            if fieldIndex >= variant.fields.count():
                throw "union variant constructor field index is out of bounds"
            ..
            for j := 0 to i:
                if try unionVariantArgumentFieldIndex(declaration, try arguments.get(j), j) == fieldIndex:
                    throw "constructor initializes a union variant field more than once"
                ..
            ..
            field := try variant.fields.get(fieldIndex)
            expected := try typeOfDecl(c, field, scope)
            actual := try checkExpressionWithExpectedType(c, actualExpressions.get(i), expected, scope)
            actual = try applyNumericContext(c, actualExpressions.get(i), expected, actual)
            if not (try isCompatible(c, expected, actual)):
                throw "union variant constructor field has an incompatible type"
            ..
        ..
    else:
        throw "constructor declaration is not a union variant"
    ..
..

constructorArgumentExpressions(arguments nt.NodeArray[nt.Expr*]) !$nt.NodeArray[nt.Expr*]:
    hasFieldAssignments := false
    for i := 0 to arguments.count():
        match try arguments.get(i) as argument:
        case nt.Expr.Assign:
            hasFieldAssignments = true
        else:
            hasFieldAssignments = hasFieldAssignments
        ..
    ..
    if hasFieldAssignments == false:
        ret arguments
    ..
    values := nt.emptyExpressionArray()
    for i := 0 to arguments.count():
        try values.pushRight(ctx.alloc, try structArgumentValue(arguments.get(i)))
    ..
    ret move values
..

checkStructConstructorArgsWithTypes(c Checker*, structure dclr.Decl*, arguments nt.NodeArray[nt.Expr*], actualTypes nt.TypePointerArray, scope dclr.Scope*) !void:
    structKind := structure.kind
    match structKind as value:
    case dclr.DeclKind.Struct:
        if value.fields.count() != arguments.count() || (actualTypes.count() != 0 && arguments.count() != actualTypes.count()):
            throw "constructor argument count does not match the struct fields"
        ..
        for i := 0 to arguments.count():
            argument := try arguments.get(i)
            fieldIndex := try structArgumentFieldIndex(structure, argument, i)
            if fieldIndex >= value.fields.count():
                throw "constructor argument index is outside the struct fields"
            ..
            for j := 0 to i:
                previousField := try structArgumentFieldIndex(structure, try arguments.get(j), j)
                if previousField == fieldIndex:
                    throw "constructor initializes a struct field more than once"
                ..
            ..
            field := try value.fields.get(fieldIndex)
            expectedType := try substituteType(c, try typeOfDecl(c, field, scope))
            argumentValue := try structArgumentValue(argument)
            actualType nt.Type* = none
            if actualTypes.count() != 0:
                actualType = try actualTypes.get(i)
            ..
            if actualType == none:
                actualType = try checkExpressionWithExpectedType(c, argumentValue, expectedType, scope)
            ..
            actualType = try applyNumericContext(c, argumentValue, expectedType, actualType)
            if not (try isCompatible(c, expectedType, actualType)):
                throw "constructor field initializer has an incompatible type"
            ..
        ..
    else:
        throw "constructor declaration is not a struct"
    ..
..

checkStructConstructorArgs(c Checker*, structure dclr.Decl*, arguments nt.NodeArray[nt.Expr*], scope dclr.Scope*) !void:
    try checkStructConstructorArgsWithTypes(c, structure, arguments, nt.emptyTypePointerArray(), scope)
..

declArgTypes(c Checker*, arguments dclr.DeclArray, scope dclr.Scope*) !$nt.NodeArray[nt.Type*]:
    types := nt.emptyTypeArray()
    for i := 0 to arguments.count():
        argument := try arguments.get(i)
        try types.pushRight(ctx.alloc, try typeOfDecl(c, argument, scope))
    ..
    ret move types
..

# Once the labels are checked, the values follow the same path as positional
# arguments through inference, ownership checking, and lowering.
bindFunctionCallArguments(c Checker*, parameters dclr.DeclArray, arguments nt.NodeArray[nt.Expr*]) !void:
    if parameters.count() != arguments.count():
        throw "call argument count does not match the function signature"
    ..

    for i := 0 to arguments.count():
        argument := try arguments.get(i)
        match argument as assignment:
        case nt.Expr.Assign:
            if not assignment.isCallDesignator:
                continue
            ..

            parameter := try parameters.get(i)
            match parameter.kind as formal:
            case dclr.DeclKind.Argument:
                match assignment.assignee as label:
                case nt.Expr.Named:
                    if label.name == formal.name:
                        try arguments.set(i, assignment.expr)
                        continue
                    ..
                else:
                ..
            else:
            ..

            c.failurePos = assignment.sourcePos
            c.hasFailurePos = true
            try setCallArgumentFailureSpan(c, i)
            throw "argument label does not match the parameter at this position"
        else:
        ..
    ..
..

checkCallDecl(c Checker*, declaration dclr.Decl*, arguments nt.NodeArray[nt.Expr*], scope dclr.Scope*) !nt.Type*:
    c.callSignaturePos = declaration.sourcePos
    c.callSignatureFile = try gl.files.get(declaration.module.path)
    kind := addrof declaration.kind
    match kind as value:
    case dclr.DeclKind.Function:
        try bindFunctionCallArguments(c, value.args, arguments)
        expected := try declArgTypes(c, value.args, scope)
        try checkCallArgs(c, expected, arguments, scope)
        try checkType(c, value.returnType, scope, true)
        ret value.returnType
    case dclr.DeclKind.Struct:
        try checkStructConstructorArgs(c, declaration, arguments, scope)
        ret declaration.declType
    case dclr.DeclKind.UnionVariant:
        try checkUnionVariantConstructorArgs(c, declaration, arguments, scope)
        ret value.unionType
    else:
        throw "declaration is not callable"
    ..
    throw "declaration is not callable"
..

restoreBindingCount(c Checker*, count u64) void:
    c.bindingParams.length = count
    c.bindingTypes.length = count
..

methodOwnerType(declaration dclr.Decl*) !nt.Type*:
    if declaration == none || declaration.module == none:
        ret none
    ..
    file := try gl.files.get(declaration.module.path)
    for i := 0 to file.astRoot.statements.count():
        statement := nt.loadGlobalStatementNode(try file.astRoot.statements.get(i))
        match addrof statement as method:
        case nt.GlobalStmt.Method:
            body := nt.loadGlobalStatementNode(method.methodBody)
            match addrof body as function:
            case nt.GlobalStmt.Function:
                if function.header.decl == declaration:
                    ret method.ownerType
                ..
            else:
                continue
            ..
        else:
            continue
        ..
    ..
    ret none
..

pub genericParams(declaration dclr.Decl*) !dclr.DeclArray:
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        ownerType := try methodOwnerType(declaration)
        ownerParameters := dclr.emptyDeclArray()
        if ownerType != none:
            match ownerType as owner:
            case nt.Type.Templated:
                match owner.owner as namedOwner:
                case nt.Type.Named:
                    if namedOwner.decl != none:
                        match namedOwner.decl.kind as ownerKind:
                        case dclr.DeclKind.Struct:
                            ownerParameters = ownerKind.typeParams
                        else:
                            ownerParameters = ownerParameters
                        ..
                    ..
                else:
                    ownerParameters = ownerParameters
                ..
            else:
                ownerParameters = ownerParameters
            ..
        ..
        if ownerParameters.count() == 0:
            ret kind.typeParams
        ..
        parameters := dclr.emptyDeclArray()
        for i := 0 to ownerParameters.count():
            try parameters.pushRight(ctx.alloc, try ownerParameters.get(i))
        ..
        for i := 0 to kind.typeParams.count():
            try parameters.pushRight(ctx.alloc, try kind.typeParams.get(i))
        ..
        ret parameters
    case dclr.DeclKind.Struct:
        ret kind.typeParams
    else:
        throw "declaration does not accept generic type arguments"
    ..
..

concreteTypeArgs(c Checker*, parameters dclr.DeclArray) !$nt.NodeArray[nt.Type*]:
    args := nt.emptyTypeArray()
    for i := 0 to parameters.count():
        parameter := try parameters.get(i)
        actual := try substituteType(c, try boundType(c, parameter))
        if actual == none:
            throw "could not infer every generic type argument"
        ..
        try args.pushRight(ctx.alloc, actual)
    ..
    ret move args
..

bindExplicitTypeArgs(c Checker*, parameters dclr.DeclArray, typeArgs nt.NodeArray[nt.Type*], scope dclr.Scope*) !void:
    if parameters.count() != typeArgs.count():
        throw "generic type argument count does not match the declaration"
    ..
    for i := 0 to parameters.count():
        parameter := try parameters.get(i)
        parsedActual := try typeArgs.get(i)
        try checkType(c, parsedActual, scope, false)
        actual := try substituteType(c, parsedActual)
        try pushTypeBinding(c, parameter, actual)
    ..
..

functionInstanceType(c Checker*, declaration dclr.Decl*, args dclr.DeclArray) !$nt.Type*:
    values := nt.emptyTypeArray()
    for i := 0 to args.count():
        argument := try args.get(i)
        argumentType := try typeOfDecl(c, argument, none)
        try values.pushRight(ctx.alloc, try substituteType(c, argumentType))
    ..
    kind := declaration.kind
    match kind as function:
    case dclr.DeclKind.Function:
        result := try substituteType(c, function.returnType)
        noContext := false
        if declaration.declType != none:
            match declaration.declType as signature:
            case nt.Type.Function:
                noContext = signature.noContext
            else:
                throw "function declaration has a non-function canonical type"
            ..
        ..
        ret try makeNodeType(c, nt.Type.Function(args=move values, returnType=result, noContext=noContext))
    else:
        throw "declaration is not a function"
    ..
..

instantiateGenericCall(c Checker*, declaration dclr.Decl*, arguments nt.NodeArray[nt.Expr*], explicitTypes nt.NodeArray[nt.Type*], scope dclr.Scope*, typeArgsOut nt.NodeArray[nt.Type*]*, expectedResult nt.Type*) !nt.Type*:
    c.callSignaturePos = declaration.sourcePos
    c.callSignatureFile = try gl.files.get(declaration.module.path)
    parameters := try genericParams(declaration)
    if parameters.count() == 0:
        throw "generic arguments were provided for a non-generic declaration"
    ..
    baseCount := c.bindingParams.count()
    defer restoreBindingCount(c, baseCount)

    actualExpressions := arguments
    inferenceFormals := nt.emptyTypeArray()
    actualTypes := nt.emptyTypePointerArray()
    match declaration.kind as callable:
    case dclr.DeclKind.Function:
        try bindFunctionCallArguments(c, callable.args, arguments)
        if explicitTypes.count() == 0:
            inferenceFormals = try declArgTypes(c, callable.args, scope)
        ..
    case dclr.DeclKind.Struct:
        if callable.fields.count() != arguments.count():
            throw "constructor argument count does not match the struct fields"
        ..
        actualExpressions = try constructorArgumentExpressions(arguments)
        if explicitTypes.count() != 0:
            actualTypes = try inferenceArgumentTypes(c, actualExpressions, inferenceFormals, scope)
        ..
    else:
        throw "declaration is not a generic function or struct"
    ..

    if explicitTypes.count() != 0:
        try bindExplicitTypeArgs(c, parameters, explicitTypes, scope)
    else:
        actualTypes = try inferenceArgumentTypes(c, actualExpressions, inferenceFormals, scope)
        match declaration.kind as callable:
        case dclr.DeclKind.Function:
            for i := 0 to arguments.count():
                formalType := try inferenceFormals.get(i)
                actualType := try actualTypes.get(i)
                if actualType != none:
                    try bindTypePattern(c, formalType, actualType, 0)
                ..
            ..
        case dclr.DeclKind.Struct:
            for i := 0 to arguments.count():
                fieldIndex := try structArgumentFieldIndex(declaration, try arguments.get(i), i)
                formal := try callable.fields.get(fieldIndex)
                formalType := try typeOfDecl(c, formal, scope)
                actualType := try actualTypes.get(i)
                if actualType != none:
                    try bindTypePattern(c, formalType, actualType, 0)
                ..
            ..
        else:
            throw "declaration is not a generic function or struct"
        ..
        if expectedResult != none && not isAnyIntegerType(expectedResult) && not isAnyFloatType(expectedResult) && not (try containsUnboundTypeParameter(c, expectedResult, 0)):
            match declaration.kind as callable:
            case dclr.DeclKind.Function:
                # Substitute argument-derived bindings before matching the result.
                # The expected type only supplies parameters still unbound.
                resultPattern := try substituteType(c, callable.returnType)
                resultContext := try canonicalType(expectedResult, 0)
                if c.tryDepth != 0 && isThrowingType(resultPattern) && not isThrowingType(resultContext):
                    resultContext = try makeNodeType(c, nt.Type.Throwing(ofType=resultContext))
                ..
                try bindTypePattern(c, resultPattern, resultContext, 0)
            else:
            ..
        ..
    ..

    instanceArgs := try concreteTypeArgs(c, parameters)
    if typeArgsOut != none:
        typeArgsOut.data = instanceArgs.data
        typeArgsOut.length = instanceArgs.length
        typeArgsOut.capacity = instanceArgs.capacity
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        formalTypes := nt.emptyTypeArray()
        for i := 0 to kind.args.count():
            formal := try kind.args.get(i)
            formalType := try substituteType(c, try typeOfDecl(c, formal, scope))
            try formalTypes.pushRight(ctx.alloc, formalType)
        ..
        concreteType := try functionInstanceType(c, declaration, kind.args)
        allConcrete := true
        for i := 0 to instanceArgs.count():
            allConcrete = allConcrete && not (try containsUnboundTypeParameter(c, instanceArgs.get(i), 0))
        ..
        result := try substituteType(c, kind.returnType)

        # The arguments belong to the caller. Nested calls may specialize the
        # same declaration with different type arguments.
        restoreBindingCount(c, baseCount)
        try checkCallArgsWithTypes(c, formalTypes, arguments, actualTypes, scope)
        if allConcrete:
            try enqueueSpecialization(c, declaration, instanceArgs, concreteType, true, true)
        ..
        ret result
    case dclr.DeclKind.Struct:
        try checkStructConstructorArgsWithTypes(c, declaration, arguments, actualTypes, scope)
        concreteType := try makeNodeType(c, nt.Type.Templated(owner=declaration.declType, args=instanceArgs))
        allConcrete := true
        for i := 0 to instanceArgs.count():
            allConcrete = allConcrete && not (try containsUnboundTypeParameter(c, instanceArgs.get(i), 0))
        ..
        if allConcrete:
            try enqueueSpecialization(c, declaration, instanceArgs, concreteType, false, false)
        ..
        ret concreteType
    else:
        throw "declaration is not a generic function or struct"
    ..
..

instantiateGenericReference(c Checker*, declaration dclr.Decl*, explicitTypes nt.NodeArray[nt.Type*], scope dclr.Scope*, typeArgsOut nt.NodeArray[nt.Type*]*) !nt.Type*:
    parameters := try genericParams(declaration)
    if parameters.count() == 0:
        throw "generic arguments were provided for a non-generic declaration"
    ..
    baseCount := c.bindingParams.count()
    defer restoreBindingCount(c, baseCount)
    try bindExplicitTypeArgs(c, parameters, explicitTypes, scope)
    instanceArgs := try concreteTypeArgs(c, parameters)
    if typeArgsOut != none:
        typeArgsOut.data = instanceArgs.data
        typeArgsOut.length = instanceArgs.length
        typeArgsOut.capacity = instanceArgs.capacity
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        concreteType := try functionInstanceType(c, declaration, kind.args)
        allConcrete := true
        for i := 0 to instanceArgs.count():
            allConcrete = allConcrete && not (try containsUnboundTypeParameter(c, instanceArgs.get(i), 0))
        ..
        if allConcrete:
            try enqueueSpecialization(c, declaration, instanceArgs, concreteType, true, false)
        ..
        ret concreteType
    case dclr.DeclKind.Struct:
        concreteType := try makeNodeType(c, nt.Type.Templated(owner=declaration.declType, args=instanceArgs))
        allConcrete := true
        for i := 0 to instanceArgs.count():
            allConcrete = allConcrete && not (try containsUnboundTypeParameter(c, instanceArgs.get(i), 0))
        ..
        if allConcrete:
            try enqueueSpecialization(c, declaration, instanceArgs, concreteType, false, false)
        ..
        ret concreteType
    else:
        throw "declaration does not support generic application"
    ..
..

callableDeclaration(expression nt.Expr*) dclr.Decl*:
    if expression == none:
        ret none
    ..
    match expression as value:
    case nt.Expr.Named:
        ret value.decl
    case nt.Expr.MemberAccess:
        match value.member as named:
        case nt.Expr.Named:
            ret named.decl
        else:
            ret none
        ..
    else:
        ret none
    ..
..

resolveCall(c Checker*, owner nt.Expr*) !CallResolution:
    viewOperation := protoViewOperation(owner)
    if viewOperation == "proto": ret CallResolution(kind=nt.CallKind.ProtoView, target=none) ..
    if viewOperation == "protoBorrow": ret CallResolution(kind=nt.CallKind.ProtoViewBorrow, target=none) ..
    implementationOperation := protoImplOperation(owner)
    if implementationOperation == "impl": ret CallResolution(kind=nt.CallKind.ProtoImpl, target=none) ..
    if implementationOperation == "implBorrow": ret CallResolution(kind=nt.CallKind.ProtoImplBorrow, target=none) ..
    match owner as ownerValue:
    case nt.Expr.Array:
        ret CallResolution(kind=nt.CallKind.ArrayConstructor, target=none)
    case nt.Expr.MemberAccess:
        if ownerValue.isProtoMethod:
            ret CallResolution(kind=nt.CallKind.ProtoMethod, target=callableDeclaration(owner))
        ..
    else:
        owner = owner
    ..
    target := callableDeclaration(owner)
    if target == none:
        ret CallResolution(kind=nt.CallKind.Indirect, target=none)
    ..
    match target.kind as targetKind:
    case dclr.DeclKind.Function:
        if target.receiverDecl != none:
            ret CallResolution(kind=nt.CallKind.StaticMethod, target=target)
        ..
        ret CallResolution(kind=nt.CallKind.FunctionCall, target=target)
    case dclr.DeclKind.Struct:
        ret CallResolution(kind=nt.CallKind.StructConstructor, target=target)
    case dclr.DeclKind.UnionVariant:
        ret CallResolution(kind=nt.CallKind.UnionConstructor, target=target)
    else:
        ret CallResolution(kind=nt.CallKind.Indirect, target=none)
    ..
..

checkedDeclarationCallKind(target dclr.Decl*) nt.CallKind:
    if target == none:
        ret nt.CallKind.Unresolved
    ..
    match target.kind as kind:
    case dclr.DeclKind.Function:
        ret nt.CallKind.FunctionCall
    case dclr.DeclKind.Struct:
        ret nt.CallKind.StructConstructor
    case dclr.DeclKind.UnionVariant:
        ret nt.CallKind.UnionConstructor
    else:
        ret nt.CallKind.Unresolved
    ..
..

protoViewOperation(expression nt.Expr*) str:
    if expression == none:
        ret ""
    ..
    match expression as value:
    case nt.Expr.MemberAccess:
        match value.member as name:
        case nt.Expr.Named:
            if name.name == "proto" || name.name == "protoBorrow":
                ret name.name
            ..
        else:
            ret ""
        ..
    else:
        ret ""
    ..
    ret ""
..

protoImplOperation(expression nt.Expr*) str:
    if expression == none:
        ret ""
    ..
    match expression as value:
    case nt.Expr.MemberAccess:
        match value.member as name:
        case nt.Expr.Named:
            if name.name == "impl" || name.name == "implBorrow":
                ret name.name
            ..
        else:
            ret ""
        ..
    else:
        ret ""
    ..
    ret ""
..

checkProtoImplCall(c Checker*, owner nt.Expr*, arguments nt.NodeArray[nt.Expr*], typeArgs nt.NodeArray[nt.Type*], scope dclr.Scope*) !nt.Type*:
    if arguments.count() != 0 || typeArgs.count() != 1:
        throw "implementation conversion requires one type argument and no value arguments"
    ..
    implementationExpr nt.Expr* = none
    match owner as member:
    case nt.Expr.MemberAccess:
        implementationExpr = member.owner
    else:
        throw "implementation conversion requires a prototype receiver"
    ..
    prototypeType := stripOwnedType(try checkExpression(c, implementationExpr, scope))
    match prototypeType as pointerPrototype:
    case nt.Type.Pointer:
        prototypeType = pointerPrototype.toType
    else:
    ..
    prototypeDecl := try typeDeclaration(c, prototypeType)
    match prototypeDecl.kind as prototypeKind:
    case dclr.DeclKind.Proto:
        prototypeKind = prototypeKind
    else:
        throw "implementation conversion requires a prototype value"
    ..
    implementationType := try typeArgs.get(0)
    try checkType(c, implementationType, scope, false)
    implementationDecl := try typeDeclaration(c, implementationType)
    implementationKind := implementationDecl.kind
    implementationTypes := nt.emptyTypeArray()
    match implementationKind as concrete:
    case dclr.DeclKind.Struct:
        implementationTypes = concrete.implements
    case dclr.DeclKind.Union:
        implementationTypes = concrete.implements
    else:
        throw "implementation conversion target must be a struct or union"
    ..
    implements := false
    for i := 0 to implementationTypes.count():
        candidate := try implementationTypes.get(i)
        try checkType(c, candidate, scope, false)
        if try sameType(candidate, prototypeType, 0):
            implements = true
            break
        ..
    ..
    if not implements:
        throw "implementation type does not implement the prototype"
    ..
    resultType := implementationType
    if protoImplOperation(owner) == "implBorrow":
        resultType = try makePointerType(c, implementationType)
    elif implementationDecl.defaultDestructorDecl != none || nt.hasBoxedPrototypeField(implementationType, 0):
        throw "use implBorrow to access an implementation that owns resources"
    ..
    ret try makeNodeType(c, nt.Type.Throwing(ofType=resultType))
..

checkProtoViewCall(c Checker*, owner nt.Expr*, arguments nt.NodeArray[nt.Expr*], typeArgs nt.NodeArray[nt.Type*], scope dclr.Scope*) !nt.Type*:
    if arguments.count() != 0:
        throw "proto view operations do not accept value arguments"
    ..
    if typeArgs.count() > 1:
        throw "proto view operation accepts at most one prototype type argument"
    ..

    implementationExpr nt.Expr* = none
    match owner as member:
    case nt.Expr.MemberAccess:
        implementationExpr = member.owner
    else:
        throw "proto view operation requires an implementation receiver"
    ..

    implementationType := try checkExpression(c, implementationExpr, scope)
    implementationDecl := try typeDeclaration(c, implementationType)
    implementationTypes := nt.emptyTypeArray()
    implementationKind := implementationDecl.kind
    match implementationKind as value:
    case dclr.DeclKind.Struct:
        implementationTypes = value.implements
    case dclr.DeclKind.Union:
        implementationTypes = value.implements
    case dclr.DeclKind.Proto:
        implementationTypes = value.implements
    else:
        throw "proto view receiver must be a struct or union implementation"
    ..

    targetType nt.Type* = none
    if typeArgs.count() == 1:
        targetType = try typeArgs.get(0)
        try checkType(c, targetType, scope, false)
    else:
        if implementationTypes.count() != 1:
            throw "prototype type must be explicit when the implementation has zero or multiple prototypes"
        ..
        targetType = try implementationTypes.get(0)
    ..

    targetDecl := try typeDeclaration(c, targetType)
    match targetDecl.kind as targetKind:
    case dclr.DeclKind.Proto:
        targetKind = targetKind
    else:
        throw "proto view target must be a prototype"
    ..

    implementsTarget := false
    for i := 0 to implementationTypes.count():
        implementedType := try implementationTypes.get(i)
        try checkType(c, implementedType, scope, false)
        if try sameType(targetType, implementedType, 0):
            implementsTarget = true
            break
        ..
    ..
    if not implementsTarget:
        throw "implementation does not implement the requested prototype"
    ..
    if protoViewOperation(owner) == "proto":
        if isPointerType(implementationType):
            throw "use protoBorrow to convert a pointer receiver"
        ..
        match implementationExpr as receiver:
        case nt.Expr.Named:
            if receiver.decl != none:
                match receiver.decl.kind as declaration:
                case dclr.DeclKind.Variable:
                    if declaration.isGlobal || declaration.isConst:
                        throw "box a local value or use protoBorrow for shared storage"
                    ..
                else:
                ..
            ..
        case nt.Expr.Unary:
            if try isAssignableExpr(implementationExpr):
                throw "box a local value or use protoBorrow for indirectly addressed storage"
            ..
        case nt.Expr.Move:
            throw "proto already transfers its receiver after successful allocation"
        case nt.Expr.MemberAccess:
            throw "move the implementation into a local before boxing a field"
        case nt.Expr.Subscript:
            throw "move the implementation into a local before boxing an element"
        else:
        ..
        owned := try makeNodeType(c, nt.Type.Owned(ofType=targetType))
        ret try makeNodeType(c, nt.Type.Throwing(ofType=owned))
    ..
    if not isPointerType(implementationType) && not (try isAssignableExpr(implementationExpr)):
        throw "protoBorrow requires an addressable implementation"
    ..
    ret targetType
..

checkIndirectCall(c Checker*, owner nt.Expr*, arguments nt.NodeArray[nt.Expr*], scope dclr.Scope*, typeArgsOut nt.NodeArray[nt.Type*]*, expectedResult nt.Type*) !nt.Type*:
    if protoViewOperation(owner) != "":
        ret try checkProtoViewCall(c, owner, arguments, nt.emptyTypeArray(), scope)
    ..
    match owner as array:
    case nt.Expr.Array:
        ret try checkArrayConstructor(c, owner, arguments, scope)
    else:
    ..
    ownerType := try checkExpression(c, owner, scope)
    match owner as directOwner:
    case nt.Expr.Named:
        if directOwner.decl != none:
            match directOwner.decl.kind as directKind:
            case dclr.DeclKind.Function:
                if directKind.typeParams.count() != 0:
                    ret try instantiateGenericCall(c, directOwner.decl, arguments, nt.emptyTypeArray(), scope, typeArgsOut, expectedResult)
                ..
                ret try checkCallDecl(c, directOwner.decl, arguments, scope)
            case dclr.DeclKind.Struct:
                if directKind.typeParams.count() != 0:
                    ret try instantiateGenericCall(c, directOwner.decl, arguments, nt.emptyTypeArray(), scope, typeArgsOut, expectedResult)
                ..
                ret try checkCallDecl(c, directOwner.decl, arguments, scope)
            else:
                ownerType = ownerType
            ..
        ..
    case nt.Expr.MemberAccess:
        match directOwner.member as directMember:
        case nt.Expr.Named:
            if directMember.decl != none:
                c.callSignaturePos = directMember.decl.sourcePos
                c.callSignatureFile = try gl.files.get(directMember.decl.module.path)
                match directMember.decl.kind as memberKind:
                case dclr.DeclKind.Function:
                    parameters := try genericParams(directMember.decl)
                    if parameters.count() != 0:
                        baseCount := c.bindingParams.count()
                        ownerParameterCount := parameters.count() - memberKind.typeParams.count()
                        if ownerParameterCount != 0:
                            receiverType := try checkExpression(c, directOwner.owner, scope)
                            try bindMemberOwnerType(c, receiverType)
                        ..
                        result := try instantiateGenericCall(c, directMember.decl, arguments, nt.emptyTypeArray(), scope, typeArgsOut, expectedResult)
                        restoreBindingCount(c, baseCount)
                        ret result
                    ..
                    try bindFunctionCallArguments(c, memberKind.args, arguments)
                case dclr.DeclKind.Struct:
                    if memberKind.typeParams.count() != 0:
                        ret try instantiateGenericCall(c, directMember.decl, arguments, nt.emptyTypeArray(), scope, typeArgsOut, expectedResult)
                    ..
                    ret try checkCallDecl(c, directMember.decl, arguments, scope)
                case dclr.DeclKind.UnionVariant:
                    ret try checkCallDecl(c, directMember.decl, arguments, scope)
                else:
                ..
                ownerType = ownerType
            ..
        else:
            ownerType = ownerType
        ..
    else:
        ownerType = ownerType
    ..
    canonicalOwnerType := try canonicalType(ownerType, 0)
    match canonicalOwnerType as namedOwner:
    case nt.Type.Named:
        if namedOwner.decl != none:
            match namedOwner.decl.kind as declarationKind:
            case dclr.DeclKind.Struct:
                ret try checkCallDecl(c, namedOwner.decl, arguments, scope)
            case dclr.DeclKind.UnionVariant:
                ret try checkCallDecl(c, namedOwner.decl, arguments, scope)
            case dclr.DeclKind.Function:
                ret try checkCallDecl(c, namedOwner.decl, arguments, scope)
            else:
                namedOwner = namedOwner
            ..
        ..
    else:
        
    ..
    ret try checkCallableValue(c, ownerType, arguments, scope)
..

constantExpression(c Checker*, expression nt.Expr*, depth u64) !bool:
    if expression == none || depth > 64:
        ret false
    ..
    match expression as value:
    case nt.Expr.Literal:
        ret true
    case nt.Expr.Zero:
        ret value.type != none
    case nt.Expr.CompilerKnown:
        ret true
    case nt.Expr.Named:
        if value.decl == none:
            ret false
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Function:
            ret true
        case dclr.DeclKind.Variable:
            ret declaration.isConst && declaration.initializer != none && (try constantExpression(c, declaration.initializer, depth + 1))
        case dclr.DeclKind.EnumVariant:
            ret true
        else:
            ret false
        ..
    case nt.Expr.EnumVariant:
        ret value.decl != none
    case nt.Expr.InferredStructConstructor:
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            initializer := argument
            match argument as namedArgument:
            case nt.Expr.Assign:
                initializer = namedArgument.expr
            else:
                initializer = argument
            ..
            if not (try constantExpression(c, initializer, depth + 1)):
                ret false
            ..
        ..
        ret value.decl != none
    case nt.Expr.DirectCall:
        if value.decl == none:
            ret false
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Struct:
            for i := 0 to value.args.count():
                if not (try constantExpression(c, value.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Expr.TemplatedDirectCall:
        if value.decl == none:
            ret false
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Struct:
            for i := 0 to value.args.count():
                if not (try constantExpression(c, value.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Expr.IndirectCall:
        match value.owner as array:
        case nt.Expr.Array:
            if array.length != none && not (try constantExpression(c, array.length, depth + 1)):
                ret false
            ..
            for i := 0 to value.args.count():
                if not (try constantExpression(c, value.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
        ..
        declaration := callableDeclaration(value.owner)
        if declaration == none:
            ret false
        ..
        match declaration.kind as constructor:
        case dclr.DeclKind.Struct:
            for i := 0 to value.args.count():
                if not (try constantExpression(c, value.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Expr.MemberAccess:
        match value.member as namedMember:
        case nt.Expr.Named:
            if namedMember.decl != none:
                match namedMember.decl.kind as declaration:
                case dclr.DeclKind.EnumVariant:
                    ret true
                else:
                    ret false
                ..
            ..
        else:
            ret false
        ..
        ret false
    case nt.Expr.TemplatedIndirectCall:
        declaration := callableDeclaration(value.owner)
        if declaration == none:
            match value.owner as generic:
            case nt.Expr.GenericApply:
                declaration = callableDeclaration(generic.owner)
            else:
                declaration = none
            ..
        ..
        if declaration == none:
            ret false
        ..
        match declaration.kind as constructor:
        case dclr.DeclKind.Struct:
            for i := 0 to value.args.count():
                if not (try constantExpression(c, value.args.get(i), depth + 1)):
                    ret false
                ..
            ..
            ret true
        else:
            ret false
        ..
    case nt.Expr.Assign:
        ret try constantExpression(c, value.expr, depth + 1)
    else:
        ret false
    ..
..

constantUnsignedInteger(c Checker*, expression nt.Expr*, depth u64) !u64:
    if expression == none || depth > 64:
        throw "array index is not a valid compile-time integer"
    ..
    match expression as value:
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number:
            ret try parseUnsignedConstant(literal.value)
        case nt.Literal.HexNumber:
            ret try parseUnsignedConstant(literal.value)
        case nt.Literal.Char8:
            if literal.value.countBytes() != 1:
                throw "array index character constant must contain one byte"
            ..
            ret cast.u8to64(strgs.byteAt(literal.value, 0))
        case nt.Literal.Char32:
            input u8[] = slices.fromPtr(strgs.toPtr(literal.value), literal.value.countBytes())
            codepoint := try utf8.decode(input)
            ret cast.u32to64(codepoint.value)
        else:
            throw "array index is not an unsigned integer constant"
        ..
    case nt.Expr.CompilerKnown:
        if value.resolvedValue == "":
            throw "compiler-known array index has no resolved value"
        ..
        ret try strconv.parseUint(value.resolvedValue)
    case nt.Expr.Named:
        if value.decl == none:
            throw "array index name is unresolved"
        ..
        match value.decl.kind as declaration:
        case dclr.DeclKind.Variable:
            if not declaration.isConst || declaration.initializer == none:
                throw "array index name is not a constant variable"
            ..
            ret try constantUnsignedInteger(c, declaration.initializer, depth + 1)
        case dclr.DeclKind.EnumVariant:
            if value.decl.enumInitializer == none:
                ret value.decl.enumIndex
            ..
            ret try constantUnsignedInteger(c, value.decl.enumInitializer, depth + 1)
        else:
            throw "array index name is not an integer constant"
        ..
    case nt.Expr.MemberAccess:
        match value.member as member:
        case nt.Expr.Named:
            if member.decl == none:
                throw "array index member is unresolved"
            ..
            match member.decl.kind as declaration:
            case dclr.DeclKind.EnumVariant:
                if member.decl.enumInitializer == none:
                    ret member.decl.enumIndex
                ..
                ret try constantUnsignedInteger(c, member.decl.enumInitializer, depth + 1)
            else:
                throw "array index member is not an integer enum value"
            ..
        else:
            throw "array index member is unresolved"
        ..
    case nt.Expr.Move:
        ret try constantUnsignedInteger(c, value.operand, depth + 1)
    case nt.Expr.Assign:
        ret try constantUnsignedInteger(c, value.expr, depth + 1)
    else:
        throw "array index is not a supported compile-time integer"
    ..
..

parseUnsignedConstant(value str) !u64:
    count := value.countBytes()
    base u64 = 10
    start u64 = 0
    if count > 3 && strgs.byteAt(value, 0) == 117 && strgs.byteAt(value, 1) == 48 && (strgs.byteAt(value, 2) == 120 || strgs.byteAt(value, 2) == 88):
        base = 16
        start = 3
    elif count > 2 && strgs.byteAt(value, 0) == 48 && (strgs.byteAt(value, 1) == 120 || strgs.byteAt(value, 1) == 88):
        base = 16
        start = 2
    ..
    if start == count:
        throw "empty integer constant"
    ..
    result u64 = 0
    for i := start to count:
        character := strgs.byteAt(value, i)
        digit u64
        if character >= 48 && character <= 57:
            digit = cast.u8to64(character - 48)
        elif base == 16 && character >= 65 && character <= 70:
            digit = cast.u8to64(character - 65) + 10
        elif base == 16 && character >= 97 && character <= 102:
            digit = cast.u8to64(character - 97) + 10
        else:
            throw "invalid integer constant"
        ..
        maximum u64 = 18446744073709551615
        if digit >= base || result > maximum / base || (result == maximum / base && digit > maximum % base):
            throw "integer constant overflows u64"
        ..
        result = result * base + digit
    ..
    ret result
..

checkVariableDeclaration(c Checker*, declaration dclr.Decl*, scope dclr.Scope*) !nt.Type*:
    kind := addrof declaration.kind
    match kind as value:
    case dclr.DeclKind.Variable:
        if not c.checkingSpecialization && declaration.semanticState == 1:
            throw "cyclic inferred variable type"
        ..
        if not c.checkingSpecialization && declaration.semanticState == 2 && declaration.declType != none:
            ret declaration.declType
        ..
        if not c.checkingSpecialization:
            declaration.semanticState = 1
        ..
        resolvedType := value.type
        if value.type != none:
            try checkType(c, value.type, scope, false)
        ..
        if value.initializer != none:
            initializerType := try checkExpressionWithExpectedType(c, value.initializer, resolvedType, scope)
            if value.isConst && not (try constantExpression(c, value.initializer, 0)):
                throw "constant initializer must be a compile-time constant"
            ..
            if resolvedType != none:
                initializerType = try applyNumericContext(c, value.initializer, resolvedType, initializerType)
            ..
            if resolvedType == none:
                resolvedType = initializerType
            elif not (try isCompatible(c, try substituteType(c, resolvedType), initializerType)):
                c.failurePos = declaration.sourcePos
                c.hasFailurePos = true
                try setCallFailureContext(c, value.initializer)
                throw "variable initializer has an incompatible type"
            ..
        ..
        if resolvedType == none:
            throw "variable type cannot be inferred without an initializer"
        ..
        resolvedType = try substituteType(c, resolvedType)
        if isAnyIntegerType(resolvedType) || isAnyFloatType(resolvedType):
            if not (try setNumericExpressionFailurePosition(c, value.initializer, 0)):
                c.failurePos = declaration.sourcePos
                c.hasFailurePos = true
            ..
            throw "numeric variable requires an explicit type or a typed context"
        ..
        if isVoidType(resolvedType) || isThrowingType(resolvedType):
            throw "variables cannot have void or throwing types"
        ..
        if c.checkingSpecialization:
            declaration.semanticState = 0
            ret try substituteType(c, resolvedType)
        ..
        value.type = resolvedType
        declaration.declType = resolvedType
        declaration.semanticState = 2
        ret resolvedType
    else:
        throw "declaration is not a variable"
    ..
..

typeOfDecl(c Checker*, declaration dclr.Decl*, scope dclr.Scope*) !nt.Type*:
    if c.checkingSpecialization:
        localType := try boundType(c, declaration)
        if localType != none:
            ret localType
        ..
    ..
    previousFile := c.file
    previousModule := c.module
    if declaration.module != none && c.module != declaration.module:
        c.file = try gl.files.get(declaration.module.path)
        c.module = declaration.module
    ..
    defer:
        c.file = previousFile
        c.module = previousModule
    ..
    declarationScope := scope
    if declaration.sourceHeader != none:
        declarationScope = declaration.sourceHeader.scope
    elif declaration.module != none && declaration.owner.scope != 0:
        declarationScope = try declaration.module.getScope(declaration.owner.scope)
    elif scope != none && declaration.module != none && scope.module != declaration.module:
        declarationScope = none
    ..
    if declaration.declType != none:
        try checkType(c, declaration.declType, declarationScope, true)
        ret try substituteType(c, declaration.declType)
    ..
    kind := addrof declaration.kind
    match kind as value:
    case dclr.DeclKind.Variable:
        ret try checkVariableDeclaration(c, declaration, declarationScope)
    case dclr.DeclKind.Argument:
        try checkType(c, value.type, declarationScope, false)
        if not c.checkingSpecialization:
            declaration.declType = value.type
        ..
        ret value.type
    case dclr.DeclKind.Field:
        try checkType(c, value.type, declarationScope, false)
        if not c.checkingSpecialization:
            declaration.declType = value.type
        ..
        ret value.type
    case dclr.DeclKind.EnumVariant:
        if not c.checkingSpecialization:
            declaration.declType = value.type
        ..
        ret value.type
    case dclr.DeclKind.Alias:
        try checkType(c, value.target, declarationScope, false)
        if not c.checkingSpecialization:
            declaration.declType = value.target
        ..
        ret value.target
    case dclr.DeclKind.Function:
        throw "function declaration has no parser-generated type"
    case dclr.DeclKind.Struct:
        throw "struct declaration has no parser-generated type"
    case dclr.DeclKind.Enum:
        throw "enum declaration has no parser-generated type"
    case dclr.DeclKind.Union:
        throw "union declaration has no parser-generated type"
    case dclr.DeclKind.Proto:
        throw "prototype declaration has no parser-generated type"
    case dclr.DeclKind.TypeParameter:
        ret declaration.declType
    else:
        throw "declaration cannot be used as a value"
    ..
..

checkStatement(c Checker*, statement nt.Stmt*, scope dclr.Scope*) !void:
    if statement == none:
        ret
    ..
    match statement as value:
    case nt.Stmt.Body:
        throw "body cannot appear as a standalone statement"
    case nt.Stmt.Expression:
        expressionType := try checkExpression(c, value.expr, scope)
        if isAnyIntegerType(expressionType) || isAnyFloatType(expressionType):
            _ := try setNumericExpressionFailurePosition(c, value.expr, 0)
            throw "numeric expression requires a concrete type context"
        ..
    case nt.Stmt.Break:
        if c.loopDepth == 0:
            throw "break is only valid inside a loop"
        ..
    case nt.Stmt.Continue:
        if c.loopDepth == 0:
            throw "continue is only valid inside a loop"
        ..
    case nt.Stmt.Defer:
        if c.deferDepth != 0:
            throw "a defer body cannot contain another defer"
        ..
        if value.body != none:
            priorDeferDepth := c.deferDepth
            c.deferDepth = priorDeferDepth + 1
            defer c.deferDepth = priorDeferDepth
            try checkBody(c, value.body)
        else:
            priorDeferDepth := c.deferDepth
            c.deferDepth = priorDeferDepth + 1
            defer c.deferDepth = priorDeferDepth
            deferredType := try checkExpression(c, value.expr, scope)
            if isAnyIntegerType(deferredType) || isAnyFloatType(deferredType):
                _ := try setNumericExpressionFailurePosition(c, value.expr, 0)
                throw "deferred numeric expression requires a concrete type context"
            ..
        ..
    case nt.Stmt.OnError:
        if value.expr != none:
            priorDeferDepth := c.deferDepth
            c.deferDepth = priorDeferDepth + 1
            defer c.deferDepth = priorDeferDepth
            deferredType := try checkExpression(c, value.expr, scope)
            if isAnyIntegerType(deferredType) || isAnyFloatType(deferredType):
                _ := try setNumericExpressionFailurePosition(c, value.expr, 0)
                throw "deferred numeric expression requires a concrete type context"
            ..
        ..
        if value.body != none:
            priorDeferDepth := c.deferDepth
            c.deferDepth = priorDeferDepth + 1
            defer c.deferDepth = priorDeferDepth
            try checkBody(c, value.body)
        ..
    case nt.Stmt.Unsafe:
        priorUnsafeDepth := c.unsafeDepth
        c.unsafeDepth = priorUnsafeDepth + 1
        defer c.unsafeDepth = priorUnsafeDepth
        if value.body != none:
            try checkBody(c, value.body)
        elif value.expr != none:
            expressionType := try checkExpression(c, value.expr, scope)
            if isAnyIntegerType(expressionType) || isAnyFloatType(expressionType):
                _ := try setNumericExpressionFailurePosition(c, value.expr, 0)
                throw "numeric expression requires a concrete type context"
            ..
        ..
    case nt.Stmt.Bounded:
        for i := 0 to value.predicates.count():
            predicateType := try checkExpressionWithExpectedType(c, value.predicates.get(i), try makeSimpleType(c, "bool"), scope)
            if not isBoolType(predicateType):
                throw "bounded predicates must have bool type"
            ..
        ..
        for i := 0 to value.pointers.count():
            pointerType := try checkExpression(c, value.pointers.get(i), scope)
            extentExpression := try value.extents.get(i)
            extentType nt.Type*
            if isContextualNumericExpression(extentExpression):
                extentType = try checkExpressionWithExpectedType(c, extentExpression, try makeSimpleType(c, "u64"), scope)
            else:
                extentType = try checkExpression(c, extentExpression, scope)
            ..
            if not isPointerType(pointerType) || not isIntegerType(extentType):
                throw "bounded pointer extents require a pointer and integer count"
            ..
        ..
        try checkBody(c, value.body)
    case nt.Stmt.Match:
        matchType := try checkExpression(c, value.expression, scope)
        if isAnyIntegerType(matchType) || isAnyFloatType(matchType):
            _ := try setNumericExpressionFailurePosition(c, value.expression, 0)
            throw "numeric match expression requires an explicit type or typed context"
        ..
        match matchType as pointerType:
        case nt.Type.Pointer:
            value.pointerMode = true
        else:
            value.pointerMode = false
        ..
        matchBindingBase := c.bindingParams.count()
        defer restoreBindingCount(c, matchBindingBase)
        if value.bindingDecl != none:
            if c.checkingSpecialization:
                try pushLocalTypeBinding(c, value.bindingDecl, matchType)
            else:
                value.bindingDecl.declType = matchType
                value.bindingDecl.semanticState = 2
            ..
        ..
        matchDecl := try typeDeclaration(c, matchType)
        matchKind := matchDecl.kind
        matchScope dclr.Scope* = none
        match matchKind as typeKind:
        case dclr.DeclKind.Union:
            matchScope = typeKind.scope
        else:
            throw "match expression must have a union type"
        ..
        seenVariants := dclr.emptyDeclArray()
        for i := 0 to value.cases.count():
            item := try value.cases.get(i)
            caseDecl := try resolveNamedDecl(c, item.variant, scope)
            if caseDecl.module != matchDecl.module || caseDecl.owner.scope != matchScope.id:
                throw "match case is not a variant of the matched union"
            ..
            item.decl = caseDecl
            for j := 0 to seenVariants.count():
                prior := try seenVariants.get(j)
                if prior == caseDecl:
                    throw "match contains a duplicate union variant"
                ..
            ..
            try seenVariants.pushRight(ctx.alloc, caseDecl)
            caseBindingBase := c.bindingParams.count()
            if value.bindingDecl != none:
                narrowedType := caseDecl.declType
                match matchType as original:
                case nt.Type.Pointer:
                    narrowedType = try makePointerType(c, narrowedType)
                else:
                    narrowedType = narrowedType
                ..
                if c.checkingSpecialization:
                    try pushLocalTypeBinding(c, value.bindingDecl, narrowedType)
                else:
                    value.bindingDecl.declType = narrowedType
                    value.bindingDecl.semanticState = 2
                ..
            ..
            try checkBody(c, item.body)
            restoreBindingCount(c, caseBindingBase)
        ..
        if value.elseBody != none:
            if value.bindingDecl != none:
                if c.checkingSpecialization:
                    try pushLocalTypeBinding(c, value.bindingDecl, matchType)
                else:
                    value.bindingDecl.declType = matchType
                    value.bindingDecl.semanticState = 2
                ..
            ..
            try checkBody(c, value.elseBody)
            restoreBindingCount(c, matchBindingBase)
        else:
            unionKind := matchDecl.kind
            match unionKind as unionValue:
            case dclr.DeclKind.Union:
                if seenVariants.count() != unionValue.variants.count():
                    throw "non-exhaustive match requires an else arm"
                ..
            else:
                throw "match expression must have a union type"
            ..
        ..
    case nt.Stmt.LLVM:
        ret
    case nt.Stmt.If:
        conditionType := try checkExpressionWithExpectedType(c, value.condition, try makeSimpleType(c, "bool"), scope)
        if not isBoolType(conditionType):
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            throw "if condition must have bool type"
        ..
        try checkBody(c, value.body)
        try checkStatement(c, value.next, scope)
    case nt.Stmt.Elif:
        conditionType := try checkExpressionWithExpectedType(c, value.condition, try makeSimpleType(c, "bool"), scope)
        if not isBoolType(conditionType):
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            throw "elif condition must have bool type"
        ..
        try checkBody(c, value.body)
        try checkStatement(c, value.next, scope)
    case nt.Stmt.Else:
        try checkBody(c, value.body)
    case nt.Stmt.Loop:
        conditionType := try checkExpressionWithExpectedType(c, value.condition, try makeSimpleType(c, "bool"), scope)
        if not isBoolType(conditionType):
            c.failurePos = value.sourcePos
            c.hasFailurePos = true
            throw "loop condition must have bool type"
        ..
        c.loopDepth = c.loopDepth + 1
        try checkBody(c, value.body)
        c.loopDepth = c.loopDepth - 1
    case nt.Stmt.ForLoop:
        boundExpressionType := try checkExpression(c, value.bound, value.scope)
        match value.index as index:
        case nt.Expr.VarDefAssign:
            if index.type == none && isIntegerType(boundExpressionType):
                initialType := try checkExpression(c, index.assignment, value.scope)
                if isIntegerType(initialType):
                    contextualType := try applyNumericContext(c, index.assignment, boundExpressionType, initialType)
                    if try sameType(contextualType, boundExpressionType, 0):
                        index.type = boundExpressionType
                        if index.decl != none && not c.checkingSpecialization:
                            index.decl.declType = boundExpressionType
                            index.decl.kind = dclr.DeclKind.Variable(name=index.name, type=boundExpressionType, initializer=none, isGlobal=false, isConst=false)
                        ..
                    ..
                ..
            ..
        else:
        ..
        indexType := try checkExpression(c, value.index, value.scope)
        if (isAnyIntegerType(indexType) || isAnyFloatType(indexType)) && (isAnyIntegerType(boundExpressionType) || isAnyFloatType(boundExpressionType)):
            foundPosition := try setNumericExpressionFailurePosition(c, value.index, 0)
            if not foundPosition:
                _ := try setNumericExpressionFailurePosition(c, value.bound, 0)
            ..
            throw "for-loop numeric values require an explicit type or a typed bound"
        ..
        if not isIntegerType(indexType) || not isIntegerType(boundExpressionType):
            throw "for-loop index and bound must be integers"
        ..
        if not (try sameType(indexType, boundExpressionType, 0)):
            if isContextualNumericExpression(value.bound):
                boundExpressionType = try checkExpressionWithExpectedType(c, value.bound, indexType, value.scope)
            else:
                boundExpressionType = try applyNumericContext(c, value.bound, indexType, boundExpressionType)
            ..
        ..
        if not (try sameType(indexType, boundExpressionType, 0)):
            throw "for-loop index and bound must have the same type"
        ..
        c.loopDepth = c.loopDepth + 1
        try checkBody(c, value.body)
        c.loopDepth = c.loopDepth - 1
    ..
..

checkBody(c Checker*, body nt.Stmt*) !void:
    match body as value:
    case nt.Stmt.Body:
        for i := 0 to value.statements.count():
            try checkStatement(c, value.statements.get(i), value.scope)
        ..
    else:
        try checkStatement(c, body, none)
    ..
..

statementAlwaysReturns(statement nt.Stmt*) !bool:
    if statement == none:
        ret false
    ..
    match statement as value:
    case nt.Stmt.Expression:
        if value.expr == none:
            ret false
        ..
        match value.expr as result:
        case nt.Expr.Return:
            ret true
        case nt.Expr.Throw:
            ret true
        else:
            ret false
        ..
    case nt.Stmt.Body:
        for i := 0 to value.statements.count():
            if try statementAlwaysReturns(try value.statements.get(i)):
                ret true
            ..
        ..
        ret false
    case nt.Stmt.Match:
        if value.elseBody == none:
            ret false
        ..
        if not (try statementAlwaysReturns(value.elseBody)):
            ret false
        ..
        for i := 0 to value.cases.count():
            item := try value.cases.get(i)
            if not (try statementAlwaysReturns(item.body)):
                ret false
            ..
        ..
        ret true
    case nt.Stmt.Loop:
        match value.condition as literalExpression:
        case nt.Expr.Literal:
            literal := nt.loadLiteralNode(literalExpression.literal)
            match literal as booleanLiteral:
            case nt.Literal.Boolean:
                if booleanLiteral.value && not (try statementContainsBreak(value.body)):
                    ret true
                ..
            else:
                literal = literal
            ..
        else:
        ..
        ret false
    case nt.Stmt.If:
        ret (try statementAlwaysReturns(value.body)) && (try statementAlwaysReturns(value.next))
    case nt.Stmt.Elif:
        ret (try statementAlwaysReturns(value.body)) && (try statementAlwaysReturns(value.next))
    case nt.Stmt.Else:
        ret try statementAlwaysReturns(value.body)
    case nt.Stmt.Unsafe:
        ret try statementAlwaysReturns(value.body)
    case nt.Stmt.Bounded:
        ret try statementAlwaysReturns(value.body)
    else:
        ret false
    ..
..

statementContainsBreak(statement nt.Stmt*) !bool:
    if statement == none:
        ret false
    ..
    match statement as value:
    case nt.Stmt.Break:
        ret true
    case nt.Stmt.Body:
        for i := 0 to value.statements.count():
            if try statementContainsBreak(value.statements.get(i)):
                ret true
            ..
        ..
        ret false
    case nt.Stmt.If:
        ret (try statementContainsBreak(value.body)) || (try statementContainsBreak(value.next))
    case nt.Stmt.Elif:
        ret (try statementContainsBreak(value.body)) || (try statementContainsBreak(value.next))
    case nt.Stmt.Else:
        ret try statementContainsBreak(value.body)
    case nt.Stmt.Unsafe:
        ret try statementContainsBreak(value.body)
    case nt.Stmt.Bounded:
        ret try statementContainsBreak(value.body)
    case nt.Stmt.Match:
        if try statementContainsBreak(value.elseBody):
            ret true
        ..
        for i := 0 to value.cases.count():
            if try statementContainsBreak((try value.cases.get(i)).body):
                ret true
            ..
        ..
        ret false
    else:
        # A break inside a nested loop exits that nested loop only.
        ret false
    ..
..

checkFunction(c Checker*, header nt.Header*, returnType nt.Type*, body nt.Stmt*) !void:
    declaration := header.decl
    if declaration == none:
        declaration = try c.module.getDeclFromName(header.name)
        header.decl = declaration
    ..
    if header.scope != none:
        context, contextError := header.scope.getDeclFromName("ctx")
        if contextError.ok() && context.isImplicitContext:
            declaration.implicitContextDecl = context
            sourceFile := try fileForScope(c, header.scope)
            if sourceFile.importAlias.contains("__magma_internal_context"):
                try checkType(c, context.declType, header.scope, false)
                declaration.implicitContextNeedsSlot = true
            ..
        ..
    ..
    kind := addrof declaration.kind
    match kind as function:
    case dclr.DeclKind.Function:
        if function.args.count() != header.fields.count():
            throw "function declaration argument count does not match its header"
        ..
    else:
        throw "function header is linked to a non-function declaration"
    ..
    try checkType(c, returnType, header.scope, true)
    if c.checkingSpecialization:
        returnType = try substituteType(c, returnType)
    ..
    for i := 0 to header.fields.count():
        field := try header.fields.get(i)
        match field as argument:
        case nt.Expr.VarDef:
            try checkType(c, argument.type, header.scope, false)
            if argument.decl != none && not c.checkingSpecialization:
                argument.decl.declType = argument.type
            ..
            argumentType := argument.type
            if c.checkingSpecialization:
                argumentType = try substituteType(c, argumentType)
                specializedArgument := try makeNodeExpression(c, nt.Expr.VarDef(type=argumentType, name=argument.name, decl=argument.decl, boundedCount=argument.boundedCount, sourcePos=argument.sourcePos))
                try header.fields.set(i, specializedArgument)
            ..
            if isVoidType(argumentType) || isThrowingType(argumentType):
                throw "function arguments cannot have void or throwing types"
            ..
            if argument.boundedCount != "" && not isPointerType(argumentType):
                throw "bounded parameters must be pointers"
            ..
        else:
            throw "function argument must be a typed declaration"
        ..
    ..
    previousReturn := c.returnType
    c.returnType = returnType
    functionKind := declaration.kind
    match functionKind as function:
    case dclr.DeclKind.Function:
        if body != none && (function.typeParams.count() == 0 || c.checkingSpecialization):
            try checkBody(c, body)
            if not isVoidType(returnType) && not isThrowingVoidType(returnType) && not (try statementAlwaysReturns(body)):
                throw "non-void function may fall through without returning a value"
            ..
        ..
    else:
        throw "function declaration changed kind during checking"
    ..
    c.returnType = previousReturn
    if not c.checkingSpecialization:
        declaration.semanticState = 2
    ..
..

checkStruct(c Checker*, declaration dclr.Decl*, header nt.Header*, implements nt.NodeArray[nt.Type*]) !void:
    for i := 0 to header.fields.count():
        field := try header.fields.get(i)
        match field as member:
        case nt.Expr.VarDef:
            if member.decl != none:
                member.decl.fieldIndex = i
            ..
            try checkType(c, member.type, header.scope, false)
            if isVoidType(member.type) || isThrowingType(member.type):
                throw "struct fields cannot have void or throwing types"
            ..
        else:
            throw "struct fields must be typed declarations"
        ..
    ..
    activeLayout := dclr.emptyDeclArray()
    try validateStructLayout(c, declaration, addrof activeLayout, 0)
    try checkImplementations(c, declaration, implements, header.scope)
..

validateStructLayoutType(c Checker*, type nt.Type*, active dclr.DeclArray*, depth u64) !void:
    if type == none || depth > 64:
        ret
    ..
    canonical := try canonicalType(type, 0)
    match canonical as value:
    case nt.Type.Named:
        if value.decl != none:
            match value.decl.kind as kind:
            case dclr.DeclKind.Struct:
                try validateStructLayout(c, value.decl, active, depth + 1)
            else:
                ret
            ..
        ..
    case nt.Type.Templated:
        owner := try typeDeclaration(c, value.owner)
        match owner.kind as kind:
        case dclr.DeclKind.Struct:
            try validateStructLayout(c, owner, active, depth + 1)
        else:
            ret
        ..
    else:
        # Pointer, owned, slice, and function fields do not inline the
        # referenced struct's storage.
        ret
    ..
..

validateStructLayout(c Checker*, declaration dclr.Decl*, active dclr.DeclArray*, depth u64) !void:
    if depth > 64:
        throw "recursive value struct layout"
    ..
    for i := 0 to active.count():
        if try active.get(i) == declaration:
            throw "recursive value struct layout"
        ..
    ..
    baseCount := active.count()
    defer restoreDeclCount(active, baseCount)
    try active.pushRight(ctx.alloc, declaration)
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        for i := 0 to kind.fields.count():
            field := try kind.fields.get(i)
            fieldKind := field.kind
            match fieldKind as value:
            case dclr.DeclKind.Field:
                try validateStructLayoutType(c, value.type, active, depth + 1)
            else:
                ret
            ..
        ..
    else:
        ret
    ..
..

restoreDeclCount(active dclr.DeclArray*, count u64) void:
    active.length = count
..

checkImplementations(c Checker*, owner dclr.Decl*, implementations nt.NodeArray[nt.Type*], scope dclr.Scope*) !void:
    ownerName str = ""
    match owner.kind as ownerKind:
    case dclr.DeclKind.Struct:
        ownerName = ownerKind.name
    case dclr.DeclKind.Union:
        ownerName = ownerKind.name
    else:
        throw "prototype implementations require a struct or union owner"
    ..
    for i := 0 to implementations.count():
        implementation := try implementations.get(i)
        try checkType(c, implementation, scope, false)
        implementedDecl := try typeDeclaration(c, implementation)
        implementedKind := implementedDecl.kind
        match implementedKind as proto:
        case dclr.DeclKind.Proto:
            resolvedMethods := dclr.emptyDeclArray()
            for j := 0 to proto.methods.count():
                required := try proto.methods.get(j)
                requiredKind := required.kind
                match requiredKind as requiredFunction:
                case dclr.DeclKind.Function:
                    prefix := try strgs.concat(proto.name, ".")
                    defer prefix.free()
                    methodName := try strgs.trimPrefix(requiredFunction.name, prefix)
                    defer methodName.free()
                    qualifiedPrefix := try strgs.concat(ownerName, ".")
                    defer qualifiedPrefix.free()
                    qualifiedName := try strgs.concat(qualifiedPrefix, methodName)
                    defer qualifiedName.free()
                    actual := try owner.module.getDeclFromName(qualifiedName)
                    actualKind := actual.kind
                    match actualKind as actualFunction:
                    case dclr.DeclKind.Function:
                        expectedType := try typeOfDecl(c, required, required.sourceHeader.scope)
                        actualScope dclr.Scope* = none
                        if actual.sourceHeader != none:
                            actualScope = actual.sourceHeader.scope
                        ..
                        actualType := try typeOfDecl(c, actual, actualScope)
                        if not (try sameType(expectedType, actualType, 0)):
                            throw "implemented method signature does not match its prototype"
                        ..
                        try resolvedMethods.pushRight(ctx.alloc, actual)
                    else:
                        throw "prototype method name is implemented by a non-function"
                    ..
                else:
                    throw "prototype contains a non-function method"
                ..
            ..
            try owner.protoImplementations.pushRight(ctx.alloc, dclr.ProtoImplementation(prototype=implementedDecl, methods=move resolvedMethods))
        else:
            throw "implemented type must be a prototype"
        ..
    ..
..

checkProtoComposition(c Checker*, owner dclr.Decl*, implementations nt.NodeArray[nt.Type*], scope dclr.Scope*) !void:
    ownerKind := owner.kind
    match ownerKind as source:
    case dclr.DeclKind.Proto:
        for i := 0 to implementations.count():
            targetType := try implementations.get(i)
            try checkType(c, targetType, scope, false)
            target := try typeDeclaration(c, targetType)
            match target.kind as targetKind:
            case dclr.DeclKind.Proto:
                mapped := dclr.emptyDeclArray()
                for j := 0 to targetKind.methods.count():
                    required := try targetKind.methods.get(j)
                    requiredKind := required.kind
                    match requiredKind as requiredFunction:
                    case dclr.DeclKind.Function:
                        prefix := try strgs.concat(targetKind.name, ".")
                        defer prefix.free()
                        methodName := try strgs.trimPrefix(requiredFunction.name, prefix)
                        defer methodName.free()
                        sourceMethod dclr.Decl* = none
                        for k := 0 to source.methods.count():
                            candidate := try source.methods.get(k)
                            candidateKind := candidate.kind
                            match candidateKind as candidateFunction:
                            case dclr.DeclKind.Function:
                                candidatePrefix := try strgs.concat(source.name, ".")
                                defer candidatePrefix.free()
                                candidateName := try strgs.trimPrefix(candidateFunction.name, candidatePrefix)
                                defer candidateName.free()
                                if candidateName == methodName:
                                    sourceMethod = candidate
                                    break
                                ..
                            else:
                                continue
                            ..
                        ..
                        if sourceMethod == none:
                            throw try strgs.concat("composed prototype is missing method '", methodName)
                        ..
                        sourceFunction := sourceMethod.kind
                        sourceHeader dclr.Scope* = none
                        requiredHeader dclr.Scope* = none
                        match sourceFunction as function:
                        case dclr.DeclKind.Function:
                            if sourceMethod.methodNoContext != required.methodNoContext:
                                throw "composed prototype method context does not match"
                            ..
                            if sourceMethod.sourceHeader != none: sourceHeader = sourceMethod.sourceHeader.scope ..
                        else:
                            throw "composed prototype method is not a function"
                        ..
                        if required.sourceHeader != none: requiredHeader = required.sourceHeader.scope ..
                        sourceType := try typeOfDecl(c, sourceMethod, sourceHeader)
                        requiredType := try typeOfDecl(c, required, requiredHeader)
                        if not (try sameType(sourceType, requiredType, 0)):
                            throw "composed prototype method signature does not match"
                        ..
                        try mapped.pushRight(ctx.alloc, sourceMethod)
                    else:
                        throw "composed prototype contains a non-function method"
                    ..
                ..
                try owner.protoImplementations.pushRight(ctx.alloc, dclr.ProtoImplementation(prototype=target, methods=move mapped))
            else:
                throw "prototype composition target must be a prototype"
            ..
        ..
    else:
        throw "prototype composition requires a prototype declaration"
    ..
..

checkGlobal(c Checker*, statement nt.GlobalStmt*) !void:
    match statement as value:
    case nt.GlobalStmt.Struct:
        try checkStruct(c, value.header.decl, value.header, value.implements)
    case nt.GlobalStmt.Function:
        try checkFunction(c, value.header, value.retType, value.body)
    case nt.GlobalStmt.ExternalFunction:
        try checkFunction(c, value.header, value.retType, none)
    case nt.GlobalStmt.Variable:
        declaration := try c.module.getDecl(value.id)
        declaration.isModuleVariable = true
        value.type = try checkVariableDeclaration(c, declaration, none)
    case nt.GlobalStmt.Alias:
        declaration := try c.module.getDecl(value.id)
        try checkType(c, value.type, none, false)
        declaration.declType = value.type
        declaration.semanticState = 2
    case nt.GlobalStmt.Method:
        ownerType := value.ownerType
        try checkType(c, ownerType, none, false)
        match value.methodBody as function:
        case nt.GlobalStmt.Function:
            try checkFunction(c, function.header, function.retType, function.body)
            if gl.SAFETY_FEATURES_ENABLED && function.header.decl != none && function.header.decl.defaultDestructor:
                if not isVoidType(function.retType):
                    throw "a default destructor must return void"
                ..
                ownerDeclaration := try typeDeclaration(c, ownerType)
                if ownerDeclaration.defaultDestructorDecl != none && ownerDeclaration.defaultDestructorDecl != function.header.decl:
                    throw "a type can declare only one default destructor"
                ..
                ownerDeclaration.defaultDestructorDecl = function.header.decl
            ..
        else:
            throw "method body must be a function"
        ..
    case nt.GlobalStmt.Union:
        for i := 0 to value.variants.count():
            variant := try value.variants.get(i)
            if variant.decl == none:
                throw "union variant has no declaration"
            ..
            variant.decl.unionOwner = try c.module.getDecl(value.id)
            variant.decl.unionTag = i
            for j := 0 to variant.fields.count():
                field := try variant.fields.get(j)
                match field as member:
                case nt.Expr.VarDef:
                    if member.decl != none:
                        member.decl.fieldIndex = j
                    ..
                    try checkType(c, member.type, variant.scope, false)
                    if isVoidType(member.type) || isThrowingType(member.type):
                        throw "union fields cannot have void or throwing types"
                    ..
                else:
                    throw "union variant fields must be typed declarations"
                ..
            ..
        ..
        unionDecl := try c.module.getDecl(value.id)
        try checkImplementations(c, unionDecl, value.implements, value.scope)
    case nt.GlobalStmt.Enum:
        try checkType(c, value.backing, value.scope, false)
        if not isIntegerType(value.backing):
            throw "enum backing type must be an integer"
        ..
        for i := 0 to value.variants.count():
            variant := try value.variants.get(i)
            match variant as enumValue:
            case nt.Expr.VarDefAssign:
                if enumValue.decl == none:
                    throw "enum variant has no declaration"
                ..
                enumValue.decl.enumIndex = i
                enumValue.decl.enumInitializer = enumValue.assignment
                valueType := try checkExpression(c, enumValue.assignment, value.scope)
                valueType = try applyNumericContext(c, enumValue.assignment, value.backing, valueType)
                if not (try isCompatible(c, value.backing, valueType)):
                    throw "enum value has an incompatible backing type"
                ..
            case nt.Expr.VarDef:
                if enumValue.decl == none:
                    throw "enum variant has no declaration"
                ..
                enumValue.decl.enumIndex = i
                enumValue.decl.enumInitializer = none
            else:
                throw "enum contains an invalid value declaration"
            ..
        ..
    case nt.GlobalStmt.Proto:
        vtableField, vtableError := value.scope.getDeclFromName("vtable")
        if vtableError.ok():
            vtableField.fieldIndex = 0
        ..
        for i := 0 to value.methods.count():
            method := try value.methods.get(i)
            if method.decl == none:
                throw "prototype method has no declaration"
            ..
            method.decl.methodNoContext = method.noContext
            method.decl.protoMethodIndex = i
        ..
        try checkProtoComposition(c, try c.module.getDecl(value.id), value.implements, value.scope)
        for i := 0 to value.methods.count():
            method := try value.methods.get(i)
            try checkFunction(c, method.header, method.returnType, none)
        ..
    case nt.GlobalStmt.LLVM:
        ret
    case nt.GlobalStmt.Embed:
        ret
    ..
..

globalDeclaration(c Checker*, statement nt.GlobalStmt*) !dclr.Decl*:
    match statement as value:
    case nt.GlobalStmt.Struct:
        ret value.header.decl
    case nt.GlobalStmt.Function:
        ret value.header.decl
    case nt.GlobalStmt.ExternalFunction:
        ret value.header.decl
    case nt.GlobalStmt.Method:
        match value.methodBody as function:
        case nt.GlobalStmt.Function:
            ret function.header.decl
        else:
            ret none
        ..
    case nt.GlobalStmt.Variable:
        ret try c.module.getDecl(value.id)
    case nt.GlobalStmt.Alias:
        ret try c.module.getDecl(value.id)
    case nt.GlobalStmt.Union:
        ret try c.module.getDecl(value.id)
    case nt.GlobalStmt.Enum:
        ret try c.module.getDecl(value.id)
    case nt.GlobalStmt.Proto:
        ret try c.module.getDecl(value.id)
    else:
        ret none
    ..
..

recordCheckFailure(c Checker*, failure error, declaration dclr.Decl*, specialization nt.Specialization*) !void:
    # Semantic failures are opaque compiler failures today. Preserve unexpected
    # runtime and allocation errors as fatal, while accumulating checker errors.
    if failure.code() != errs.ERR_FAIL:
        throw failure
    ..
    position := org.FilePos(line=0, column=0)
    code str = "TYPE_CHECK"
    failureMessage := failure.message()
    isComparisonTypeError := failureMessage == "comparison operands have incompatible types"
    isIntegerRangeError := failureMessage == "integer constant is outside the range of the expected type"
    isUnresolvedNumericError := failureMessage == "numeric variable requires an explicit type or a typed context" || failureMessage == "numeric expression requires a concrete type context" || failureMessage == "deferred numeric expression requires a concrete type context" || failureMessage == "numeric match expression requires an explicit type or typed context" || failureMessage == "numeric comparison requires a concrete type context"
    hasCallSite := c.hasCallDiagnostic && not isComparisonTypeError
    isCallArgumentTypeError := failureMessage == "call argument type is incompatible with the function signature" && hasCallSite
    help str = ""
    if isIntegerRangeError:
        code = "NUMERIC_LITERAL_RANGE"
        help = "Use a wider expected type or change the constant so it fits."
    elif isUnresolvedNumericError:
        code = "NUMERIC_TYPE_REQUIRED"
        help = "Give the value an explicit numeric type (for example, `value i64 = 0`) or use it where a numeric type is already known."
    ..
    relatedFile fctx.FileCtx* = none
    relatedPos := org.FilePos(line=0, column=0)
    if declaration != none:
        position = declaration.sourcePos
    ..
    if c.hasFailurePos:
        position = c.failurePos
    ..
    if hasCallSite:
        position = c.callDiagnosticPos
        relatedFile = c.callSignatureFile
        relatedPos = c.callSignaturePos
        if isCallArgumentTypeError:
            code = "CALL_ARGUMENT_TYPE"
        elif not isIntegerRangeError && not isUnresolvedNumericError:
            code = "CALL_SITE_TYPE"
        ..
    ..
    spanLength u64 = 0
    if isComparisonTypeError:
        spanLength = 2
    ..
    hasSourceSpan := hasCallSite && c.hasCallDiagnosticSpan
    sourceStart u64 = 0
    sourceEnd u64 = 0
    if c.hasFailureSourceSpan:
        hasSourceSpan = true
        sourceStart = c.failureSourceStart
        sourceEnd = c.failureSourceEnd
    ..
    if hasSourceSpan && not c.hasFailureSourceSpan:
        sourceStart = c.callDiagnosticStart
        sourceEnd = c.callDiagnosticEnd
    ..
    diagnosticFile := c.file
    if specialization != none && specialization.requestFilePath != "":
        diagnosticFile = try gl.files.get(specialization.requestFilePath)
        relatedFile = c.file
        relatedPos = specialization.template.sourcePos
        position = specialization.requestPos
        sourceStart = specialization.requestStart
        sourceEnd = specialization.requestEnd
        hasSourceSpan = sourceEnd > sourceStart
        spanLength = 0
    ..
    try c.errors.pushRight(comperr.CompErr(
        file=diagnosticFile,
        org=org.Origin(filePath=diagnosticFile.path, position=position),
        spanLength=spanLength,
        hasSourceSpan=hasSourceSpan,
        sourceStart=sourceStart,
        sourceEnd=sourceEnd,
        relatedFile=relatedFile,
        relatedPos=relatedPos,
        relatedMore=none,
        code=code,
        msg=failureMessage,
        help=help,
        sev=comperr.Severity.ERROR,
    ))
    c.hasCallDiagnostic = false
    c.hasCallDiagnosticSpan = false
    c.callArgumentSpans = nt.emptySourceSpanArray()
    c.callDiagnosticStart = 0
    c.callDiagnosticEnd = 0
    c.hasFailurePos = false
    c.hasFailureSourceSpan = false
    c.failureSourceStart = 0
    c.failureSourceEnd = 0
..

checkRoot(c Checker*, root nt.Root*) !void:
    for i := 0 to root.statements.count():
        c.returnType = none
        c.loopDepth = 0
        c.deferDepth = 0
        statement := try root.statements.get(i)
        failure := checkGlobal(c, statement)
        c.returnType = none
        c.loopDepth = 0
        c.deferDepth = 0
        if failure.nok():
            declaration := try globalDeclaration(c, statement)
            if declaration != none && declaration.semanticState == 1:
                match declaration.kind as failedDeclaration:
                case dclr.DeclKind.Variable:
                    declaration.semanticState = 0
                else:
                ..
            ..
            try recordCheckFailure(c, failure, declaration, none)
        ..
    ..
..

checkSpecialization(c Checker*, specialization nt.Specialization*) !void:
    if specialization.state != 0:
        ret
    ..
    specialization.state = 1
    declaration := specialization.template
    c.file = try gl.files.get(declaration.module.path)
    c.module = declaration.module
    parameters := try genericParams(declaration)
    if parameters.count() != specialization.typeArgs.count():
        throw "specialization type arguments do not match the template"
    ..
    baseCount := c.bindingParams.count()
    defer restoreBindingCount(c, baseCount)
    for i := 0 to parameters.count():
        try pushTypeBinding(c, parameters.get(i), specialization.typeArgs.get(i))
    ..
    specialization.concreteHeader = try cloneHeader(c, declaration.sourceHeader)
    specialization.concreteBody = try cloneStatement(c, declaration.sourceBody)
    c.checkingSpecialization = true
    if specialization.isFunction:
        if specialization.concreteHeader == none:
            throw "generic function has no parsed source header"
        ..
        kind := declaration.kind
        match kind as function:
        case dclr.DeclKind.Function:
            try checkFunction(c, specialization.concreteHeader, cloneType(c, function.returnType), specialization.concreteBody)
        else:
            throw "function specialization points to a non-function"
        ..
    else:
        if specialization.concreteHeader == none:
            throw "generic struct has no parsed source header"
        ..
        header := specialization.concreteHeader
        for i := 0 to header.fields.count():
            match try header.fields.get(i) as member:
            case nt.Expr.VarDef:
                try checkType(c, member.type, header.scope, false)
                member.type = try substituteType(c, member.type)
                fieldClone := try makeNodeExpression(c, nt.Expr.VarDef(type=member.type, name=member.name, decl=member.decl, boundedCount=member.boundedCount, sourcePos=member.sourcePos))
                try header.fields.set(i, fieldClone)
                if isVoidType(member.type) || isThrowingType(member.type):
                    throw "struct fields cannot have void or throwing types"
                ..
            else:
                throw "struct fields must be typed declarations"
            ..
        ..
    ..
    c.checkingSpecialization = false
    specialization.state = 2
..

pub runGraph(files fctx.FileArray) !error:
    if files.count() == 0:
        ret errs.ok()
    ..
    lspAnalysis := false
    for i := 0 to files.count():
        candidate := try files.get(i)
        if candidate.collectDiagnostics:
            lspAnalysis = true
            break
        ..
    ..
    corePath := try path.join([]str(gl.stdLibRoot, "core.mg"))
    defer corePath.free()
    coreModule := try dclr.getModuleFromPath(corePath)

    checker := Checker(
        file=try files.get(0),
        module=(try files.get(0)).module,
        coreModule=coreModule,
        returnType=none,
        loopDepth=0,
        deferDepth=0,
        tryDepth=0,
        bindingParams=dclr.emptyDeclArray(),
        bindingTypes=nt.emptyTypePointerArray(),
        specializations=nt.emptySpecializationArray(),
        errors=try ls.new[comperr.CompErr](ctx.alloc, none),
        checkingSpecialization=false,
        unsafeDepth=0,
        callDiagnosticPos=org.FilePos(line=0, column=0),
        callDiagnosticStart=0,
        callDiagnosticEnd=0,
        hasCallDiagnosticSpan=false,
        callArgumentSpans=nt.emptySourceSpanArray(),
        callSignaturePos=org.FilePos(line=0, column=0),
        callSignatureFile=none,
        hasCallDiagnostic=false,
        failurePos=org.FilePos(line=0, column=0),
        hasFailurePos=false,
        failureSourceStart=0,
        failureSourceEnd=0,
        hasFailureSourceSpan=false,
    )
    for i := 0 to files.count():
        file := try files.get(i)
        checker.file = file
        checker.module = file.module
        checkStart := time.ticks()
        try checkRoot(addrof checker, addrof file.astRoot)
        file.checkingUs = time.elapsedUs(checkStart)
    ..
    nextSpecialization u64 = 0
    loop nextSpecialization < checker.specializations.count():
        specialization := try checker.specializations.get(nextSpecialization)
        nextSpecialization = nextSpecialization + 1
        specializationStart := time.ticks()
        failure := checkSpecialization(addrof checker, specialization)
        specializationFile := try gl.files.get(specialization.template.module.path)
        specializationFile.checkingUs = specializationFile.checkingUs + time.elapsedUs(specializationStart)
        if failure.nok():
            specialization.state = 3
            checker.file = try gl.files.get(specialization.template.module.path)
            checker.module = specialization.template.module
            checker.checkingSpecialization = false
            checker.returnType = none
            checker.loopDepth = 0
            checker.deferDepth = 0
            try recordCheckFailure(addrof checker, failure, specialization.template, specialization)
        ..
    ..
    if checker.errors.count() != 0:
        for i := 0 to checker.errors.count():
            diagnostic := try checker.errors.get(i)
            if diagnostic.file != none && diagnostic.file.collectDiagnostics:
                severity u8 = 1
                if diagnostic.sev == comperr.Severity.WARNING:
                    severity = 2
                ..
                try diagnostic.file.addFrontendDiagnostic(diagnostic.code, diagnostic.msg, diagnostic.help, severity, diagnostic.org.position)
            elif not lspAnalysis:
                diagnostic.log()
            ..
        ..
        firstDiagnostic := try checker.errors.get(0)
        message := try strgs.concat("type checking failed: ", firstDiagnostic.file.path)
        defer message.free()
        line := try strconv.formatUint(firstDiagnostic.org.position.line + 1)
        defer line.free()
        withLine := try strgs.concat(message, ":l")
        defer withLine.free()
        numbered := try strgs.concat(withLine, line)
        defer numbered.free()
        detail := try strgs.concat(numbered, ": ")
        defer detail.free()
        ret errs.failure(try strgs.concat(detail, firstDiagnostic.msg))
    ..
    ret errs.ok()
..

pub run(file fctx.FileCtx*) !error:
    files := fctx.emptyFileArray()
    try files.pushRight(ctx.alloc, file)
    ret try runGraph(files)
..
