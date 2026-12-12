mod parser

# Processes tokens and assigns semantic meaning based on context
# Recursive decent parser with minimal speculative decoding
# @author devan - Overall architecture
# @author codex (GPT6 Luna) - Completion

use "std:memory" mem
use "std:list" ls
use "std:array" arr
use "std:cast" cast
use "std:slices" slices
use "std:path" path
use "std:strings" strgs

use "shared/filectx" fctx
use "shared/token_types" tkt
use "shared/node_types" nt
use "shared/comperr" comperr
use "shared/origin" org
use "decl_resolver" decl
use "make_absolute" mk_abs
use "shared/global" gl
use "compiler_platform" platform
use "helper/logger" log


Parser(
    file fctx.FileCtx*,
    module decl.Module*,
    scope decl.Scope*,
    idx u64,
    currTokIdx u64,
    currTok tkt.Token,
    errors ls.List[comperr.CompErr],
    moduleSeen bool,
    pendingPublic bool,
    pendingExportName str,
    pendingGlobal bool,
    pendingConst bool,
    pendingNoCtx bool,
    pendingDestructor bool,
    pendingDefault bool,
    pruneNext bool,
    memberContinuationForbiddenDepth u64,
    jsonAlias str,
)

Parser.peek() !tkt.Token:
    if this.currTokIdx == this.idx && this.idx != 0:
        ret this.currTok
    ..
    this.currTokIdx = this.idx
    this.currTok = try this.file.tokens.get(this.currTokIdx)
    ret this.currTok
..

Parser.consume() void:
    this.idx = this.idx + 1
..

Parser.currPos() org.FilePos:
    ret this.currTok.pos
..

errorFatal(p Parser*, code str, msg str, help str, pos org.FilePos) !void:
    if p.file.collectDiagnostics:
        try p.file.addFrontendDiagnostic(code, msg, help, 1, pos)
    ..
    p.errors.pushRight(comperr.CompErr(
        sev=comperr.Severity.ERROR, code=code, msg=msg, help=help,
        file=p.file, org=org.Origin(filePath=p.file.path, position=pos), spanLength=0, hasSourceSpan=false, sourceStart=0, sourceEnd=0,
        relatedFile=none, relatedPos=org.FilePos(line=0, column=0),
        relatedMore=none,
    ))
    throw msg
..

nonFatalError(p Parser*, code str, msg str, help str, pos org.FilePos) !void:
    if p.file.collectDiagnostics:
        try p.file.addFrontendDiagnostic(code, msg, help, 1, pos)
    ..
    try p.errors.pushRight(comperr.CompErr(
        sev=comperr.Severity.ERROR, code=code, msg=msg, help=help,
        file=p.file, org=org.Origin(filePath=p.file.path, position=pos), spanLength=0, hasSourceSpan=false, sourceStart=0, sourceEnd=0,
        relatedFile=none, relatedPos=org.FilePos(line=0, column=0),
        relatedMore=none,
    ))
..

printErrors(p Parser*) !void:
    if p.file.collectDiagnostics:
        ret
    ..
    w := try gl.startLog(log.LogLevel.DEBUG)
    defer w.end()

    for i := 0 to p.errors.count():
        err, e := p.errors.get(i)
        if e.ok():
            err.log()
        ..
    ..
..

ensureTkType(p Parser*, tk tkt.Token, type tkt.TkType, msg str, help str) !void:
    if tk.type != type:
        try errorFatal(p, "UNEXPECTED_TOK", msg, help, tk.pos)
    ..
..

ensureKwType(p Parser*, tk tkt.Token, type tkt.KwType, msg str, help str) !void:
    if tk.kwType != type:
        try errorFatal(p, "UNEXPECTED_KEYW", msg, help, tk.pos)
    ..
..

validExportSymbol(name str) bool:
    if name.countBytes() == 0:
        ret false
    ..
    for index := 0 to name.countBytes():
        byte := strgs.byteAt(name, index)
        isLetter := (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
        isDigit := byte >= 48 && byte <= 57
        if index == 0:
            if not isLetter && byte != 95:
                ret false
            ..
        elif not isLetter && not isDigit && byte != 95:
            ret false
        ..
    ..
    ret true
..

isNameToken(tk tkt.Token) bool:
    ret tk.type == tkt.TkType.NAME || tk.kwType == tkt.KwType.TO
..

parseFunctionType(p Parser*, noContext bool, hasFnKeyword bool) !nt.Type*:
    if hasFnKeyword:
        p.consume()
    ..
    opening := try p.peek()
    try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected '(' in function type", "expected: fn(Type, ...) ReturnType")
    p.consume()
    args := nt.emptyNodeArray[nt.Type*]()
    try consumeNewLines(p)
    next := try p.peek()
    if next.kwType != tkt.KwType.PAREN_CL:
        loop true:
            argType := try parseType(p)
            try args.pushRight(ctx.alloc, argType)
            delimiter := try p.peek()
            if delimiter.kwType == tkt.KwType.PAREN_CL:
                break
            ..
            try ensureKwType(p, delimiter, tkt.KwType.COMMA, "expected ',' or ')' in function type", "expected: fn(Type, ...) ReturnType")
            p.consume()
            try consumeNewLines(p)
            next = try p.peek()
            if next.kwType == tkt.KwType.PAREN_CL:
                break
            ..
        ..
    ..
    closing := try p.peek()
    try ensureKwType(p, closing, tkt.KwType.PAREN_CL, "expected ')' after function type arguments", "expected: )")
    p.consume()
    retType := try parseType(p)
    ret try makeType(p, nt.Type.Function(args=move args, returnType=retType, noContext=noContext))
..

parseType(p Parser*) !nt.Type*:
    owned := false
    throwing := false
    noContext := false
    loop true:
        prefix := try p.peek()
        if prefix.kwType == tkt.KwType.EXCLAM:
            throwing = true
            p.consume()
        elif prefix.kwType == tkt.KwType.DOLLAR:
            owned = true
            p.consume()
        elif prefix.kwType == tkt.KwType.NOCTX:
            noContext = true
            p.consume()
        else:
            break
        ..
    ..

    start := try p.peek()
    current nt.Type*
    if start.kwType == tkt.KwType.AT:
        p.consume()
        directive := try p.peek()
        try ensureTkType(p, directive, tkt.TkType.NAME, "expected compiler type directive", "expected: @compiler_known_type(\"name\")")
        if directive.repr != "compiler_known_type":
            try errorFatal(p, "COMPILER_TYPE", "unsupported type compiler directive", "currently supported: @compiler_known_type", directive.pos)
        ..
        p.consume()
        opening := try p.peek()
        try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected '(' after compiler type directive", "expected: @compiler_known_type(\"name\")")
        p.consume()
        value := try p.peek()
        try ensureTkType(p, value, tkt.TkType.LIT_STR, "expected compiler-known type name", "expected a string literal")
        p.consume()
        closing := try p.peek()
        try ensureKwType(p, closing, tkt.KwType.PAREN_CL, "expected ')' after compiler-known type name", "expected: )")
        p.consume()
        current = try makeType(p, nt.Type.CompilerKnown(name=value.repr, resolvedValue=""))
    elif start.kwType == tkt.KwType.FN:
        current = try parseFunctionType(p, noContext, true)
    elif start.kwType == tkt.KwType.PAREN_OP:
        current = try parseFunctionType(p, noContext, false)
    else:
        if noContext:
            try errorFatal(p, "NOCTX_TYPE", "noctx must modify a function type", "expected: noctx fn(Types) ReturnType", start.pos)
        ..
        name := try parseName(p, true)
        current = try makeType(p, nt.Type.Named(name=name, decl=none, primitive=nt.PrimitiveType.Unresolved))
    ..

    loop true:
        if p.idx >= p.file.tokens.count():
            break
        ..
        t := try p.peek()
        if t.kwType == tkt.KwType.ASTERIX:
            p.consume()
            current = try makeType(p, nt.Type.Pointer(toType=current))
        elif t.kwType == tkt.KwType.BRACK_OP:
            if p.idx + 1 >= p.file.tokens.count():
                break
            ..
            inner := try p.file.tokens.get(p.idx + 1)
            if inner.type != tkt.TkType.NAME && inner.kwType != tkt.KwType.BRACK_CL:
                break
            ..
            p.consume()
            inner = try p.peek()
            if inner.kwType == tkt.KwType.BRACK_CL:
                p.consume()
                current = try makeType(p, nt.Type.Slice(ofType=current))
            else:
                args := nt.emptyNodeArray[nt.Type*]()
                loop true:
                    arg := try parseType(p)
                    try args.pushRight(ctx.alloc, arg)
                    delimiter := try p.peek()
                    if delimiter.kwType == tkt.KwType.BRACK_CL:
                        break
                    ..
                    if delimiter.kwType == tkt.KwType.COMMA || delimiter.kwType == tkt.KwType.NEWLINE:
                        p.consume()
                        following := try p.peek()
                        loop following.kwType == tkt.KwType.NEWLINE:
                            p.consume()
                            following = try p.peek()
                        ..
                        if following.kwType == tkt.KwType.BRACK_CL:
                            break
                        ..
                        continue
                    ..
                    try nonFatalError(p, "TYPE_ARGS", "expected a type argument delimiter", "expected: comma or ]", delimiter.pos)
                    try skipToListBoundary(p, tkt.KwType.BRACK_CL)
                    break
                ..
                close := try p.peek()
                try ensureKwType(p, close, tkt.KwType.BRACK_CL, "expected closing bracket after type arguments", "expected: ]")
                p.consume()
                current = try makeType(p, nt.Type.Templated(owner=current, args=move args))
            ..
        else:
            break
        ..
    ..
    if owned:
        current = try makeType(p, nt.Type.Owned(ofType=current))
    ..
    if throwing:
        current = try makeType(p, nt.Type.Throwing(ofType=current))
    ..
    ret current
..

parseTypedArgListAfterOpen(p Parser*) !$nt.NodeArray[nt.Expr*]:
    try consumeNewLines(p)

    fields := nt.emptyNodeArray[nt.Expr*]()
    t := try p.peek()
    if t.kwType == tkt.KwType.PAREN_CL:
        p.consume()
        ret move fields
    ..
    loop true:
        field := try parseVarDefTyped(p)
        try fields.pushRight(ctx.alloc, field)
        try consumeListSeparators(p, tkt.KwType.PAREN_CL)
        delimiter := try p.peek()
        if delimiter.kwType == tkt.KwType.PAREN_CL:
            break
        ..
    ..
    closing := try p.peek()
    try ensureKwType(p, closing, tkt.KwType.PAREN_CL, "expected closing parenthesis after function type arguments", "expected: )")
    p.consume()
    ret move fields
..

consumeNewLines(p Parser*) !void:
    loop true:
        t := try p.peek()
        if t.kwType == tkt.KwType.NEWLINE:
            p.consume()
        else:
            ret
        ..
    ..
..

skipToListBoundary(p Parser*, end tkt.KwType) !void:
    loop p.idx < p.file.tokens.count():
        t := try p.peek()
        if t.kwType == end:
            ret
        elif t.kwType == tkt.KwType.COMMA || t.kwType == tkt.KwType.NEWLINE:
            p.consume()
            ret
        ..
        p.consume()
    ..
..

skipToLineEnd(p Parser*) !void:
    loop p.idx < p.file.tokens.count():
        t := try p.peek()
        p.consume()
        if t.kwType == tkt.KwType.NEWLINE:
            ret
        ..
    ..
..

consumeListSeparators(p Parser*, end tkt.KwType) !void:
    foundComma := false
    atLeastOneSeparator := false

    loop true:
        t := try p.peek()
        if t.type != tkt.TkType.KEYWORD:
            if atLeastOneSeparator:
                ret
            ..

            try nonFatalError(p, "LIST_DELIMITER", "unexpected token while expected list element delimiter", "expected: comma, newline, or closing delimiter", t.pos)
            try skipToListBoundary(p, end)
            ret
        ..

        if t.kwType == tkt.KwType.COMMA && not foundComma:
            foundComma = true
            atLeastOneSeparator = true
            p.consume()
        elif t.kwType == tkt.KwType.NEWLINE:
            atLeastOneSeparator = true
            p.consume()
        elif t.kwType == tkt.KwType.COMMA && foundComma:
            try nonFatalError(p, "LIST_DELIMITER", "consecutive commas in list are forbidden", "remove the extra comma", t.pos)
            p.consume()
        elif t.kwType == end:
            ret
        else:
            if atLeastOneSeparator:
                ret
            ..

            try nonFatalError(p, "LIST_DELIMITER", "unexpected token while expected list element delimiter", "expected: comma, newline, or closing delimiter", t.pos)
            try skipToListBoundary(p, end)
            ret
        ..
    ..
..

makeExpr(p Parser*, value nt.Expr) !nt.Expr*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.Expr]()
..

makeType(p Parser*, value nt.Type) !nt.Type*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.Type]()
..

makeDeclarationType(p Parser*, name str, declaration decl.Decl*) !nt.Type*:
    nameNode := try makeName(p, nt.Name.Simple(name=name))
    ret try makeType(p, nt.Type.Named(name=nameNode, decl=declaration, primitive=nt.PrimitiveType.Unresolved))
..

makeFunctionDeclType(p Parser*, header nt.Header*, returnType nt.Type*, noContext bool) !nt.Type*:
    args := nt.emptyNodeArray[nt.Type*]()
    for i := 0 to header.fields.count():
        field := try header.fields.get(i)
        local nt.Expr
        unsafe:
            local = *field
        ..
        match local as argument:
        case nt.Expr.VarDef:
            try args.pushRight(ctx.alloc, argument.type)
        else:
            throw "function header contains a non-variable argument"
        ..
    ..
    ret try makeType(p, nt.Type.Function(args=move args, returnType=returnType, noContext=noContext))
..

headerDecls(header nt.Header*) !$decl.DeclArray:
    declarations := decl.emptyDeclArray()
    for i := 0 to header.fields.count():
        field := try header.fields.get(i)
        local nt.Expr
        unsafe:
            local = *field
        ..
        match local as argument:
        case nt.Expr.VarDef:
            try declarations.pushRight(ctx.alloc, argument.decl)
        else:
            throw "declaration header contains a non-variable field"
        ..
    ..
    ret move declarations
..

registerHeaderTypeParams(p Parser*, header nt.Header*, scope decl.Scope*) !void:
    kind := header.kind
    match kind as template:
    case nt.HeaderKind.Templated:
        for i := 0 to template.typeArgs.count():
            typeArg := try template.typeArgs.get(i)
            local nt.Type
            unsafe:
                local = *typeArg
            ..
            match addrof local as parameter:
            case nt.Type.Named:
                localName nt.Name
                unsafe:
                    localName = *parameter.name
                ..
                match localName as name:
                case nt.Name.Simple:
                    parameterDecl := try scope.registerDecl(name.name, decl.DeclKind.TypeParameter(name=name.name, index=i))
                    parameter.decl = parameterDecl
                    parameterDecl.declType = typeArg
                    nt.storeTypeNode(typeArg, local)
                else:
                    throw "type parameter must have a simple name"
                ..
            else:
                throw "type parameter must have a simple name"
            ..
        ..
    case nt.HeaderKind.Plain:
        ret
    ..
..

headerTypeParamDecls(header nt.Header*) !$decl.DeclArray:
    declarations := decl.emptyDeclArray()
    kind := header.kind
    match kind as template:
    case nt.HeaderKind.Templated:
        for i := 0 to template.typeArgs.count():
            typeArg := try template.typeArgs.get(i)
            local nt.Type
            unsafe:
                local = *typeArg
            ..
            match local as parameter:
            case nt.Type.Named:
                if parameter.decl == none:
                    throw "type parameter is not registered in its header scope"
                ..
                try declarations.pushRight(ctx.alloc, parameter.decl)
            else:
                throw "type parameter must be a named type"
            ..
        ..
    case nt.HeaderKind.Plain:
        ret move declarations
    ..
    ret move declarations
..

newImplementedTypes() $nt.NodeArray[nt.Type*]:
    ret nt.emptyNodeArray[nt.Type*]()
..

copyImplementedTypes(source nt.NodeArray[nt.Type*]) !$nt.NodeArray[nt.Type*]:
    result := newImplementedTypes()
    for i := 0 to source.count():
        try result.pushRight(ctx.alloc, try source.get(i))
    ..
    ret move result
..

makeStmt(p Parser*, value nt.Stmt) !nt.Stmt*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.Stmt]()
..

makeGlStmt(p Parser*, value nt.GlobalStmt) !nt.GlobalStmt*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.GlobalStmt]()
..

makeName(p Parser*, value nt.Name) !nt.Name*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.Name]()
..

makeLiteral(p Parser*, value nt.Literal) !nt.Literal*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.Literal]()
..

makeHeader(p Parser*, name str, fields $nt.NodeArray[nt.Expr*], kind nt.HeaderKind) !nt.Header*:
    id := try p.file.astNodes.push(try nt.Header(
        decl=none,
        scope=none,
        name=name,
        fields=move fields,
        kind=move kind,
    ).proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.Header]()
..

makeMatchCase(p Parser*, value nt.MatchCase) !nt.MatchCase*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.MatchCase]()
..

makeProtoMethod(p Parser*, value nt.ProtoMethod) !nt.ProtoMethod*:
    id := try p.file.astNodes.push(try value.proto[nt.Node]())
    node := try p.file.astNodes.get(id)
    ret try node.implBorrow[nt.ProtoMethod]()
..

binaryPrecedence(t tkt.Token) u8:
    if t.type != tkt.TkType.KEYWORD:
        ret 0
    ..
    if t.kwType == tkt.KwType.ASTERIX || t.kwType == tkt.KwType.SLASH || t.kwType == tkt.KwType.PERCENT:
        ret 70
    elif t.kwType == tkt.KwType.EQUAL || t.kwType == tkt.KwType.INFER:
        ret 5
    elif t.kwType == tkt.KwType.PLUS || t.kwType == tkt.KwType.MINUS:
        ret 60
    elif t.kwType == tkt.KwType.SHIFT_L || t.kwType == tkt.KwType.SHIFT_R:
        ret 55
    elif t.kwType == tkt.KwType.CMP_EQ || t.kwType == tkt.KwType.CMP_NEQ || t.kwType == tkt.KwType.CMP_LT || t.kwType == tkt.KwType.CMP_GT || t.kwType == tkt.KwType.CMP_LTEQ || t.kwType == tkt.KwType.CMP_GTEQ:
        ret 50
    elif t.kwType == tkt.KwType.AMPERSAND:
        ret 45
    elif t.kwType == tkt.KwType.CARET:
        ret 40
    elif t.kwType == tkt.KwType.PIPE:
        ret 35
    elif t.kwType == tkt.KwType.ANDAND:
        ret 30
    elif t.kwType == tkt.KwType.OROR:
        ret 20
    ..
    ret 0
..

callTargetToken(p Parser*, fallback tkt.Token) !tkt.Token:
    if p.idx > 0:
        previous := try p.file.tokens.get(p.idx - 1)
        if isNameToken(previous):
            ret previous
        ..
    ..
    ret fallback
..

parseMemberAccess(p Parser*, owner nt.Expr*, dot tkt.Token) !nt.Expr*:
    p.consume()
    member nt.Expr* = none
    span := nt.SourceSpan(sourceStart=dot.sourceEnd, sourceEnd=dot.sourceEnd)
    diagnosticPos := org.FilePos(line=dot.pos.line, column=dot.pos.column + 1)
    recoverable := p.idx >= p.file.tokens.count()
    if not recoverable:
        token := try p.peek()
        if token.type == tkt.TkType.NAME:
            p.consume()
            member = try makeExpr(p, nt.Expr.Named(type=none, name=token.repr, decl=none, category=nt.ValueCategory.Unresolved, sourcePos=token.pos))
            span = nt.SourceSpan(sourceStart=token.sourceStart, sourceEnd=token.sourceEnd)
        else:
            diagnosticPos = token.pos
            recoverable = token.kwType == tkt.KwType.PAREN_CL || token.kwType == tkt.KwType.BRACK_CL || token.kwType == tkt.KwType.BRACE_CL || token.kwType == tkt.KwType.COMMA || token.kwType == tkt.KwType.NEWLINE
        ..
    ..

    if member == none:
        if not p.file.collectDiagnostics || not recoverable:
            try errorFatal(p, "UNEXPECTED_TOK", "expected member name after '.'", "expected: <name>", diagnosticPos)
        ..
        # The delimiter belongs to the enclosing expression.
        try p.file.addFrontendDiagnostic("UNEXPECTED_TOK", "expected member name after '.'", "expected: <name>", 1, diagnosticPos)
        member = try makeExpr(p, nt.Expr.Empty())
    ..
    ret try makeExpr(p, nt.Expr.MemberAccess(type=none, owner=owner, member=member, category=nt.ValueCategory.Unresolved, isProtoMethod=false, dotEnd=dot.sourceEnd, memberSpan=span, memberCandidates=nt.emptyNodeArray[nt.MemberCandidate]()))
..

parseExpression(p Parser*, minPrec u8) !nt.Expr*:
    left := try parseExprPrefix(p)

    loop true:
        if p.idx >= p.file.tokens.count():
            ret left
        ..
        op := try p.peek()
        # A comma or newline ends the current expression, except for the
        # single-newline member continuation allowed outside argument lists.
        if op.kwType == tkt.KwType.NEWLINE && p.memberContinuationForbiddenDepth == 0 && p.idx + 1 < p.file.tokens.count():
            following := try p.file.tokens.get(p.idx + 1)
            if following.kwType == tkt.KwType.DOT:
                p.consume()
                continue
            ..
        ..
        if op.kwType == tkt.KwType.COMMA || op.kwType == tkt.KwType.NEWLINE || op.kwType == tkt.KwType.COLON:
            ret left
        ..
        # Postfix member selection binds more tightly than every infix
        # operator and is applied to the complete expression on its left.
        if op.kwType == tkt.KwType.DOT:
            if 90 < minPrec:
                ret left
            ..
            left = try parseMemberAccess(p, left, op)
            continue
        ..
        # Calls are postfix operations too. The callee may be a name or a
        # member-access expression; either way it is already a stable node.
        if op.kwType == tkt.KwType.PAREN_OP:
            if 90 < minPrec:
                ret left
            ..
            targetToken := try callTargetToken(p, op)
            argumentSpans := nt.emptyNodeArray[nt.SourceSpan]()
            args := try parseCallArgs(p, addrof argumentSpans)
            # every calls are parsed as indirect calls for now
            # later steps will reveal if a call is direct or indirect
            # this will be very useful when it comes to LLVM lowering
            # here the distinction between direct/indirect is whether
            # what we call is a global name (classical function)
            # or a pointer to a function
            left = try makeExpr(p, nt.Expr.IndirectCall(
                type=none, owner=left, args=move args, argumentSpans=move argumentSpans, typeArgs=nt.emptyTypeArray(), sourcePos=targetToken.pos, sourceStart=targetToken.sourceStart, sourceEnd=targetToken.sourceEnd,
                callKind=nt.CallKind.Unresolved, target=none,
            ))
            continue
        ..
        if op.kwType == tkt.KwType.BRACK_OP:
            if 90 < minPrec:
                ret left
            ..
            genericCall := false
            genericReference := false
            hasTopLevelTypeComma := false
            depth u64 = 0
            for i := p.idx to p.file.tokens.count():
                candidate := try p.file.tokens.get(i)
                if candidate.kwType == tkt.KwType.BRACK_OP:
                    depth = depth + 1
                elif candidate.kwType == tkt.KwType.BRACK_CL:
                    depth = depth - 1
                    if depth == 0:
                        if i + 1 < p.file.tokens.count():
                            following := try p.file.tokens.get(i + 1)
                            genericCall = following.kwType == tkt.KwType.PAREN_OP
                            genericReference = not genericCall && hasTopLevelTypeComma && (following.kwType == tkt.KwType.COMMA || following.kwType == tkt.KwType.PAREN_CL)
                        ..
                        break
                    ..
                elif candidate.kwType == tkt.KwType.COMMA && depth == 1:
                    hasTopLevelTypeComma = true
                ..
            ..
            if genericCall:
                targetToken := try callTargetToken(p, op)
                typeArgs := try parseTemplateArgs(p)
                argumentSpans := nt.emptyNodeArray[nt.SourceSpan]()
                args := try parseCallArgs(p, addrof argumentSpans)
                left = try makeExpr(p, nt.Expr.TemplatedIndirectCall(type=none, owner=left, args=move args, argumentSpans=move argumentSpans, typeArgs=move typeArgs, sourcePos=targetToken.pos, sourceStart=targetToken.sourceStart, sourceEnd=targetToken.sourceEnd, callKind=nt.CallKind.Unresolved, target=none))
                continue
            ..
            if genericReference:
                typeArgs := try parseTemplateArgs(p)
                left = try makeExpr(p, nt.Expr.GenericApply(type=none, owner=left, typeArgs=move typeArgs))
                continue
            ..
            p.consume()
            index := try parseExpression(p, 0)
            close := try p.peek()
            try ensureKwType(p, close, tkt.KwType.BRACK_CL, "expected closing bracket after subscript", "expected: ]")
            p.consume()
            left = try makeExpr(p, nt.Expr.Subscript(type=none, owner=left, index=index, category=nt.ValueCategory.Unresolved, genericReference=false, genericTypeArg=none))
            continue
        ..
        prec := binaryPrecedence(op)
        if prec == 0 || prec < minPrec:
            ret left
        ..

        p.consume()
        rightMin := prec + 1
        if op.kwType == tkt.KwType.EQUAL || op.kwType == tkt.KwType.INFER:
            rightMin = prec
        ..
        right := try parseExpression(p, rightMin)
        if op.kwType == tkt.KwType.EQUAL || op.kwType == tkt.KwType.INFER:
            left = try makeExpr(p, nt.Expr.Assign(type=none, assignee=left, expr=right, sourcePos=op.pos, resolvedFieldIndex=0, hasResolvedFieldIndex=false, isCallDesignator=false))
        else:
            left = try makeExpr(p, nt.Expr.Binary(type=none, op=cast.u64to8(op.kwType), left=left, right=right, sourcePos=op.pos, protoEquality=false, stringEquality=false, floatingPoint=false, unsignedOperation=false))
        ..
    ..
..

parseCallArgs(p Parser*, argumentSpans nt.NodeArray[nt.SourceSpan]*) !$nt.NodeArray[nt.Expr*]:
    opening := try p.peek()
    try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected opening parenthesis for call", "expected: (")
    p.consume()

    p.memberContinuationForbiddenDepth = p.memberContinuationForbiddenDepth + 1

    try consumeNewLines(p)

    values := nt.emptyNodeArray[nt.Expr*]()
    t := try p.peek()
    if t.kwType != tkt.KwType.PAREN_CL:
        loop true:
            # Keep the argument loop synchronized even when a previous
            # expression stopped directly on a separator.
            loop true:
                t = try p.peek()
                if t.kwType == tkt.KwType.COMMA || t.kwType == tkt.KwType.NEWLINE:
                    p.consume()
                else:
                    break
                ..
            ..
            t = try p.peek()
            if t.kwType == tkt.KwType.PAREN_CL:
                break
            ..
            argumentIndex := p.idx
            argumentStart := try p.file.tokens.get(argumentIndex)
            value := try parseExpression(p, 0)
            # Only a bare name followed by '=' is a call designator.
            # A grouped assignment keeps its ordinary expression semantics.
            if isNameToken(argumentStart) && p.idx > argumentIndex + 1:
                equals := try p.file.tokens.get(argumentIndex + 1)
                if equals.kwType == tkt.KwType.EQUAL:
                    match value as argument:
                    case nt.Expr.Assign:
                        argument.isCallDesignator = true
                    else:
                    ..
                ..
            ..
            argumentEnd := try p.file.tokens.get(p.idx - 1)
            try values.pushRight(ctx.alloc, value)
            try argumentSpans.pushRight(ctx.alloc, nt.SourceSpan(sourceStart=argumentStart.sourceStart, sourceEnd=argumentEnd.sourceEnd))

            t = try p.peek()
            if t.kwType == tkt.KwType.PAREN_CL:
                break
            ..
            if t.kwType == tkt.KwType.COMMA || t.kwType == tkt.KwType.NEWLINE:
                p.consume()
                loop t.kwType == tkt.KwType.NEWLINE:
                    t = try p.peek()
                    if t.kwType == tkt.KwType.NEWLINE:
                        p.consume()
                    else:
                        break
                    ..
                ..
                t = try p.peek()
                if t.kwType == tkt.KwType.PAREN_CL:
                    break
                ..
                continue
            ..
            try nonFatalError(p, "CALL_DELIMITER", "expected call argument delimiter", "expected: , or )", t.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
            afterRecovery := try p.peek()
            if afterRecovery.kwType == tkt.KwType.PAREN_CL:
                break
            ..
        ..
    ..

    closing := try p.peek()
    try ensureKwType(p, closing, tkt.KwType.PAREN_CL, "expected closing parenthesis after call arguments", "expected: )")
    p.consume()
    p.memberContinuationForbiddenDepth = p.memberContinuationForbiddenDepth - 1

    ret move values
..

parseLiteral(p Parser*) !nt.Expr*:
    t := try p.peek()
    p.consume()

    lit nt.Literal = nt.Literal.Number(value=t.repr)
    if t.type == tkt.TkType.LIT_NUM && t.repr.countBytes() > 3 && strgs.byteAt(t.repr, 0) == 117 && strgs.byteAt(t.repr, 1) == 48 && (strgs.byteAt(t.repr, 2) == 120 || strgs.byteAt(t.repr, 2) == 88):
        lit = nt.Literal.HexNumber(value=t.repr)
    elif t.type == tkt.TkType.LIT_STR:
        lit = nt.Literal.String(value=t.repr)
    elif t.type == tkt.TkType.LIT_BOOL:
        lit = nt.Literal.Boolean(value=t.repr == "true")
    elif t.type == tkt.TkType.LIT_NONE:
        lit = nt.Literal.None()
    elif t.type == tkt.TkType.LIT_CHAR8:
        lit = nt.Literal.Char8(value=t.repr)
    elif t.type == tkt.TkType.LIT_CHAR32:
        lit = nt.Literal.Char32(value=t.repr)
    ..
    litPtr := try makeLiteral(p, lit)
    ret try makeExpr(p, nt.Expr.Literal(type=none, literal=litPtr, sourcePos=t.pos, sourceStart=t.sourceStart, sourceEnd=t.sourceEnd))
..

jsonCall(p Parser*, method str, arguments $nt.NodeArray[nt.Expr*], pos org.FilePos) !nt.Expr*:
    owner := try makeExpr(p, nt.Expr.Named(type=none, name=p.jsonAlias, decl=none, category=nt.ValueCategory.Unresolved, sourcePos=pos))
    member := try makeExpr(p, nt.Expr.Named(type=none, name=method, decl=none, category=nt.ValueCategory.Unresolved, sourcePos=pos))
    callee := try makeExpr(p, nt.Expr.MemberAccess(type=none, owner=owner, member=member, category=nt.ValueCategory.Unresolved, isProtoMethod=false, dotEnd=0, memberSpan=nt.SourceSpan(sourceStart=0, sourceEnd=0), memberCandidates=nt.emptyNodeArray[nt.MemberCandidate]()))
    ret try makeExpr(p, nt.Expr.IndirectCall(type=none, owner=callee, args=move arguments, argumentSpans=nt.emptyNodeArray[nt.SourceSpan](), typeArgs=nt.emptyTypeArray(), sourcePos=pos, sourceStart=0, sourceEnd=0, callKind=nt.CallKind.Unresolved, target=none))
..

jsonCall0(p Parser*, method str, pos org.FilePos) !nt.Expr*:
    ret try jsonCall(p, method, nt.emptyExpressionArray(), pos)
..

jsonTry(p Parser*, expression nt.Expr*, pos org.FilePos) !nt.Expr*:
    ret try makeExpr(p, nt.Expr.Try(type=none, call=expression, sourcePos=pos, sourceStart=0, sourceEnd=0))
..

jsonStringExpr(p Parser*, value str) !nt.Expr*:
    try p.file.syntheticStrings.pushRight(try strgs.copy(value))
    literal := try makeLiteral(p, nt.Literal.String(value=value))
    ret try makeExpr(p, nt.Expr.Literal(type=none, literal=literal, sourcePos=org.FilePos(line=0, column=0), sourceStart=0, sourceEnd=0))
..

jsonHasDecimal(value str) bool:
    for i := 0 to value.countBytes():
        if strgs.byteAt(value, i) == 46:
            ret true
        ..
    ..
    ret false
..

parseJsonValue(p Parser*, nested bool) !nt.Expr*:
    t := try p.peek()
    if t.kwType == tkt.KwType.BRACE_OP:
        expression := try parseJsonObject(p)
        if nested:
            ret try jsonTry(p, expression, t.pos)
        ..
        ret expression
    ..
    if t.kwType == tkt.KwType.BRACK_OP:
        expression := try parseJsonArray(p)
        if nested:
            ret try jsonTry(p, expression, t.pos)
        ..
        ret expression
    ..
    if t.kwType == tkt.KwType.MINUS && p.idx + 1 < p.file.tokens.count():
        numberToken := try p.file.tokens.get(p.idx + 1)
        if numberToken.type == tkt.TkType.LIT_NUM:
            expression := try parseExpression(p, 0)
            args := nt.emptyExpressionArray()
            try args.pushRight(ctx.alloc, expression)
            method := "numberInt"
            if jsonHasDecimal(numberToken.repr):
                method = "numberFloat"
            ..
            ret try jsonCall(p, method, move args, t.pos)
        ..
    ..
    if t.type == tkt.TkType.LIT_STR || t.kwType == tkt.KwType.TRUE || t.kwType == tkt.KwType.FALSE || t.kwType == tkt.KwType.NONE_LIT || t.type == tkt.TkType.LIT_NUM:
        literal nt.Expr*
        if t.kwType == tkt.KwType.TRUE || t.kwType == tkt.KwType.FALSE || t.kwType == tkt.KwType.NONE_LIT:
            p.consume()
            value nt.Literal
            if t.kwType == tkt.KwType.TRUE:
                value = nt.Literal.Boolean(value=true)
            elif t.kwType == tkt.KwType.FALSE:
                value = nt.Literal.Boolean(value=false)
            else:
                value = nt.Literal.None()
            ..
            literalNode := try makeLiteral(p, value)
            literal = try makeExpr(p, nt.Expr.Literal(type=none, literal=literalNode, sourcePos=t.pos, sourceStart=t.sourceStart, sourceEnd=t.sourceEnd))
        else:
            literal = try parseLiteral(p)
        ..
        local nt.Expr
        unsafe:
            local = *literal
        ..
        match local as expression:
        case nt.Expr.Literal:
            literalValue := nt.loadLiteralNode(expression.literal)
            match literalValue as value:
            case nt.Literal.String:
                args := nt.emptyExpressionArray()
                try args.pushRight(ctx.alloc, literal)
                stringValue := try jsonCall(p, "string", move args, t.pos)
                if nested:
                    ret try jsonTry(p, stringValue, t.pos)
                ..
                ret stringValue
            case nt.Literal.Boolean:
                args := nt.emptyExpressionArray()
                try args.pushRight(ctx.alloc, literal)
                ret try jsonCall(p, "bool", move args, t.pos)
            case nt.Literal.None:
                ret try jsonCall0(p, "null", t.pos)
            case nt.Literal.Number:
                args := nt.emptyExpressionArray()
                try args.pushRight(ctx.alloc, literal)
                method := "numberInt"
                if jsonHasDecimal(value.value):
                    method = "numberFloat"
                ..
                ret try jsonCall(p, method, move args, t.pos)
            else:
                ret literal
            ..
        else:
            ret literal
        ..
    ..
    # Non-literal expressions are expected to already have type json.Value.
    ret try parseExpression(p, 0)
..

parseJsonObject(p Parser*) !nt.Expr*:
    opening := try p.peek()
    p.consume()
    result := try jsonCall0(p, "object", opening.pos)
    try consumeNewLines(p)
    next := try p.peek()
    if next.kwType == tkt.KwType.BRACE_CL:
        p.consume()
        ret result
    ..
    loop true:
        key := try p.peek()
        if key.type != tkt.TkType.NAME && key.type != tkt.TkType.LIT_STR:
            try errorFatal(p, "JSON_OBJECT_KEY", "invalid JSON object key", "use an identifier or string key", key.pos)
        ..
        p.consume()
        fieldValue nt.Expr*
        separator := try p.peek()
        if separator.kwType == tkt.KwType.COLON:
            p.consume()
            try consumeNewLines(p)
            fieldValue = try parseJsonValue(p, true)
        elif key.type == tkt.TkType.NAME:
            shorthand := try makeExpr(p, nt.Expr.Named(type=none, name=key.repr, decl=none, category=nt.ValueCategory.Unresolved, sourcePos=key.pos))
            fieldValue = try makeExpr(p, nt.Expr.Move(type=none, operand=shorthand))
        else:
            try errorFatal(p, "JSON_OBJECT_VALUE", "quoted JSON key requires a value", "expected ':' and a JSON value", separator.pos)
        ..
        args := nt.emptyExpressionArray()
        try args.pushRight(ctx.alloc, try jsonTry(p, result, key.pos))
        try args.pushRight(ctx.alloc, try jsonStringExpr(p, key.repr))
        try args.pushRight(ctx.alloc, fieldValue)
        result = try jsonCall(p, "objectWith", move args, key.pos)
        separator = try p.peek()
        if separator.kwType == tkt.KwType.COMMA:
            p.consume()
            try consumeNewLines(p)
            separator = try p.peek()
            if separator.kwType == tkt.KwType.BRACE_CL:
                p.consume()
                break
            ..
            continue
        elif separator.kwType == tkt.KwType.NEWLINE:
            try consumeNewLines(p)
            separator = try p.peek()
            if separator.kwType == tkt.KwType.BRACE_CL:
                p.consume()
                break
            ..
            continue
        elif separator.kwType == tkt.KwType.BRACE_CL:
            p.consume()
            break
        else:
            try errorFatal(p, "JSON_OBJECT_DELIMITER", "JSON object entries must be separated", "expected ',' or '}'", separator.pos)
        ..
    ..
    ret result
..

parseJsonArray(p Parser*) !nt.Expr*:
    opening := try p.peek()
    p.consume()
    result := try jsonCall0(p, "array", opening.pos)
    try consumeNewLines(p)
    next := try p.peek()
    if next.kwType == tkt.KwType.BRACK_CL:
        p.consume()
        ret result
    ..
    loop true:
        item := try parseJsonValue(p, true)
        args := nt.emptyExpressionArray()
        try args.pushRight(ctx.alloc, try jsonTry(p, result, opening.pos))
        try args.pushRight(ctx.alloc, item)
        result = try jsonCall(p, "arrayWith", move args, opening.pos)
        separator := try p.peek()
        if separator.kwType == tkt.KwType.COMMA:
            p.consume()
            try consumeNewLines(p)
            separator = try p.peek()
            if separator.kwType == tkt.KwType.BRACK_CL:
                p.consume()
                break
            ..
            continue
        elif separator.kwType == tkt.KwType.NEWLINE:
            try consumeNewLines(p)
            separator = try p.peek()
            if separator.kwType == tkt.KwType.BRACK_CL:
                p.consume()
                break
            ..
            continue
        elif separator.kwType == tkt.KwType.BRACK_CL:
            p.consume()
            break
        else:
            try errorFatal(p, "JSON_ARRAY_DELIMITER", "JSON array items must be separated", "expected ',' or ']'", separator.pos)
        ..
    ..
    ret result
..

parseNumberCast(p Parser*, directive tkt.Token) !nt.Expr*:
    kind := nt.NumberCastKind.LOSSY
    if directive.repr == "cast_number_safe": kind = nt.NumberCastKind.SAFE ..
    if directive.repr == "cast_number_trunc": kind = nt.NumberCastKind.TRUNC ..
    if directive.repr == "cast_number_ext": kind = nt.NumberCastKind.EXT ..

    syntax := "expected: @cast_number_*(SourceType, DestinationType, value)"
    p.consume()
    try ensureKwType(p, try p.peek(), tkt.KwType.PAREN_OP, "expected '(' after number cast directive", syntax)
    p.consume()
    sourceType := try parseType(p)
    try ensureKwType(p, try p.peek(), tkt.KwType.COMMA, "expected comma after source type", syntax)
    p.consume()
    targetType := try parseType(p)
    try ensureKwType(p, try p.peek(), tkt.KwType.COMMA, "expected comma after destination type", syntax)
    p.consume()
    p.memberContinuationForbiddenDepth = p.memberContinuationForbiddenDepth + 1
    operand := try parseExpression(p, 0)
    p.memberContinuationForbiddenDepth = p.memberContinuationForbiddenDepth - 1
    try ensureKwType(p, try p.peek(), tkt.KwType.PAREN_CL, "expected ')' after number cast operand", syntax)
    p.consume()

    ret try makeExpr(p, nt.Expr.NumberCast(type=targetType, sourceType=sourceType, operand=operand, kind=kind, operation=nt.NumberCastOperation.UNRESOLVED))
..

parseExprPrefix(p Parser*) !nt.Expr*:
    t := try p.peek()

    if t.type == tkt.TkType.NAME && t.repr == "json" && p.idx + 1 < p.file.tokens.count():
        following := try p.file.tokens.get(p.idx + 1)
        if following.kwType == tkt.KwType.BRACE_OP || following.kwType == tkt.KwType.BRACK_OP || following.kwType == tkt.KwType.TRUE || following.kwType == tkt.KwType.FALSE || following.kwType == tkt.KwType.NONE_LIT || following.kwType == tkt.KwType.MINUS || following.type == tkt.TkType.LIT_STR || following.type == tkt.TkType.LIT_NUM:
            if p.jsonAlias == "":
                try errorFatal(p, "JSON_IMPORT", "JSON literals require the standard JSON module to be imported", "add: use \"std:json\" as <alias>", t.pos)
            ..
            p.consume()
            ret try parseJsonValue(p, false)
        ..
    ..

    if t.kwType == tkt.KwType.ZERO:
        p.consume()
        ret try makeExpr(p, nt.Expr.Zero(type=none, sourcePos=t.pos))
    ..

    if t.kwType == tkt.KwType.TRUE || t.kwType == tkt.KwType.FALSE || t.kwType == tkt.KwType.NONE_LIT:
        p.consume()
        literal nt.Literal
        if t.kwType == tkt.KwType.TRUE:
            literal = nt.Literal.Boolean(value=true)
        elif t.kwType == tkt.KwType.FALSE:
            literal = nt.Literal.Boolean(value=false)
        else:
            literal = nt.Literal.None()
        ..
        literalPtr := try makeLiteral(p, literal)
        ret try makeExpr(p, nt.Expr.Literal(type=none, literal=literalPtr, sourcePos=t.pos, sourceStart=t.sourceStart, sourceEnd=t.sourceEnd))
    ..

    if t.kwType == tkt.KwType.AT:
        p.consume()
        directive := try p.peek()
        if directive.type != tkt.TkType.NAME && directive.kwType != tkt.KwType.LLVM:
            try errorFatal(p, "UNEXPECTED_TOK", "expected compiler directive after '@'", "expected: @llvm(...) or @embed(\"path\")", directive.pos)
        ..

        if directive.repr == "cast_number_lossy" || directive.repr == "cast_number_safe" || directive.repr == "cast_number_trunc" || directive.repr == "cast_number_ext":
            ret try parseNumberCast(p, directive)
        ..

        if directive.repr == "llvm":
            p.consume()
            opening := try p.peek()
            try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected '(' after @llvm", "expected: @llvm(\"operation\", ...)")
            p.consume()
            operation := try p.peek()
            try ensureTkType(p, operation, tkt.TkType.LIT_STR, "expected @llvm operation name", "expected a string literal")
            p.consume()
            operationSeparator := try p.peek()
            try ensureKwType(p, operationSeparator, tkt.KwType.COMMA, "expected comma after @llvm operation", "expected: @llvm(\"operation\", ..., ResultType)")
            p.consume()
            argumentStart := p.idx
            lastArgumentStart := argumentStart
            closingIndex := p.file.tokens.count()
            scanIndex := argumentStart
            parenDepth u64 = 1
            bracketDepth u64 = 0
            loop scanIndex < p.file.tokens.count():
                item := try p.file.tokens.get(scanIndex)
                if item.kwType == tkt.KwType.PAREN_OP:
                    parenDepth = parenDepth + 1
                elif item.kwType == tkt.KwType.PAREN_CL:
                    if parenDepth == 1 && bracketDepth == 0:
                        closingIndex = scanIndex
                        break
                    ..
                    parenDepth = parenDepth - 1
                elif item.kwType == tkt.KwType.BRACK_OP:
                    bracketDepth = bracketDepth + 1
                elif item.kwType == tkt.KwType.BRACK_CL:
                    if bracketDepth != 0:
                        bracketDepth = bracketDepth - 1
                    ..
                elif item.kwType == tkt.KwType.COMMA && parenDepth == 1 && bracketDepth == 0:
                    lastArgumentStart = scanIndex + 1
                ..
                scanIndex = scanIndex + 1
            ..
            if closingIndex == p.file.tokens.count() || lastArgumentStart >= closingIndex:
                try errorFatal(p, "LLVM_RESULT_TYPE", "@llvm requires an explicit result type as its final argument", "expected: @llvm(\"operation\", ..., ResultType)", operation.pos)
            ..
            arguments := nt.emptyExpressionArray()
            p.idx = argumentStart
            p.memberContinuationForbiddenDepth = p.memberContinuationForbiddenDepth + 1
            for _ := argumentStart to lastArgumentStart:
                if p.idx >= lastArgumentStart:
                    break
                ..
                argument := try parseExpression(p, 0)
                try arguments.pushRight(ctx.alloc, argument)
                if p.idx >= lastArgumentStart:
                    break
                ..
                separator := try p.peek()
                try ensureKwType(p, separator, tkt.KwType.COMMA, "expected comma between @llvm operands and result type", "expected: @llvm(\"operation\", operand, ResultType)")
                p.consume()
            ..
            if p.idx != lastArgumentStart:
                try errorFatal(p, "LLVM_ARGUMENTS", "could not parse @llvm operands", "the result type must be the final argument", operation.pos)
            ..
            p.memberContinuationForbiddenDepth = p.memberContinuationForbiddenDepth - 1
            p.idx = lastArgumentStart
            resultType := try parseType(p)
            if p.idx != closingIndex:
                errorPos := operation.pos
                if p.idx < p.file.tokens.count():
                    errorPos = (try p.file.tokens.get(p.idx)).pos
                ..
                try errorFatal(p, "LLVM_RESULT_TYPE", "expected one result type as the final @llvm argument", "the final argument must be a type", errorPos)
            ..
            p.idx = closingIndex + 1
            ret try makeExpr(p, nt.Expr.InlineLLVM(type=resultType, operation=operation.repr, args=move arguments))
        ..

        # this is shit from a butt, this needs to be in a list, not hardcoded
        isEmbed := directive.repr == "embed"
        isKnownConst := directive.repr == "compiler_known"
        if not isEmbed && not isKnownConst:
            try errorFatal(p, "COMPILER_DIRECTIVE", "unsupported expression compiler directive", "currently supported: @embed and @compiler_known", directive.pos)
        ..
        p.consume()
        opening := try p.peek()
        try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected '(' after compiler directive", "expected: @embed(\"path\")")
        p.consume()
        source := try p.peek()
        try ensureTkType(p, source, tkt.TkType.LIT_STR, "expected string argument to compiler directive", "expected a string literal")
        p.consume()
        closing := try p.peek()
        try ensureKwType(p, closing, tkt.KwType.PAREN_CL, "expected ')' after compiler directive argument", "expected: )")
        p.consume()
        if isKnownConst:
            ret try makeExpr(p, nt.Expr.CompilerKnown(name=source.repr, resolvedValue=""))
        ..
        fromDir := try path.parent(p.file.path)
        defer fromDir.free()
        parts := [2]str(fromDir, source.repr)
        absolute := try path.join(parts)
        ret try makeExpr(p, nt.Expr.Embed(path=move absolute))
    ..

    if t.kwType == tkt.KwType.BRACK_OP:
        p.consume()
        length nt.Expr* = none
        inferLength := false
        closing := try p.peek()
        if closing.kwType == tkt.KwType.BRACK_CL:
            inferLength = true
        else:
            length = try parseExpression(p, 0)
            closing = try p.peek()
            try ensureKwType(p, closing, tkt.KwType.BRACK_CL, "expected closing bracket after array length", "expected: [length] Type or []Type(...)")
        ..
        p.consume()
        elementType := try parseType(p)
        if inferLength:
            initializer := try p.peek()
            try ensureKwType(p, initializer, tkt.KwType.PAREN_OP, "inferred array length requires an initializer list", "expected: []Type(...)")
        ..
        ret try makeExpr(p, nt.Expr.Array(type=elementType, length=length, inferLength=inferLength, resolvedLength=0, hasResolvedLength=false, resolvedIndices=nt.emptyIndexArray()))
    ..

    if t.kwType == tkt.KwType.TRY:
        p.consume()
        call := try parseExpression(p, 80)
        ret try makeExpr(p, nt.Expr.Try(type=none, call=call, sourcePos=t.pos, sourceStart=t.sourceStart, sourceEnd=t.sourceEnd))
    ..

    if t.kwType == tkt.KwType.DOT:
        p.consume()
        variant := try p.peek()
        if variant.kwType == tkt.KwType.PAREN_OP:
            argumentSpans := nt.emptyNodeArray[nt.SourceSpan]()
            args := try parseCallArgs(p, addrof argumentSpans)
            ret try makeExpr(p, nt.Expr.InferredStructConstructor(type=none, decl=none, args=move args, sourcePos=t.pos))
        ..
        if variant.type != tkt.TkType.NAME:
            try errorFatal(p, "ENUM_VARIANT_ACCESS", "expected enum variant name after '.'", "expected: .Variant", variant.pos)
        ..
        p.consume()
        ret try makeExpr(p, nt.Expr.EnumVariant(type=none, name=variant.repr, decl=none, sourcePos=t.pos))
    ..

    if t.type == tkt.TkType.NAME && t.repr == "move":
        p.consume()
        operand := try parseExpression(p, 80)
        ret try makeExpr(p, nt.Expr.Move(type=none, operand=operand))
    ..

    if isNameToken(t):
        p.consume()
        ret try makeExpr(p, nt.Expr.Named(type=none, name=t.repr, decl=none, category=nt.ValueCategory.Unresolved, sourcePos=t.pos))
    ..

    if t.type >= tkt.TkType.LIT_STR && t.type <= tkt.TkType.LIT_CHAR32:
        ret try parseLiteral(p)
    ..

    if t.type == tkt.TkType.KEYWORD && t.kwType == tkt.KwType.TYPEINFO:
        p.consume()
        operandType := try parseType(p)
        ret try makeExpr(p, nt.Expr.TypeInfo(type=none, operand=operandType))
    ..

    if t.type == tkt.TkType.KEYWORD && t.kwType == tkt.KwType.SIZEOF:
        p.consume()
        operandType := try parseType(p)
        ret try makeExpr(p, nt.Expr.Sizeof(type=none, operand=operandType))
    ..

    if t.type == tkt.TkType.KEYWORD && (t.kwType == tkt.KwType.MINUS || t.kwType == tkt.KwType.NOT || t.kwType == tkt.KwType.TILDE || t.kwType == tkt.KwType.ASTERIX || t.kwType == tkt.KwType.AMPERSAND || t.kwType == tkt.KwType.ADDROF):
        p.consume()
        operand := try parseExpression(p, 80)
        ret try makeExpr(p, nt.Expr.Unary(type=none, op=cast.u64to8(t.kwType), operand=operand, category=nt.ValueCategory.Unresolved, floatingPoint=false))
    ..

    if t.kwType == tkt.KwType.PAREN_OP:
        p.consume()
        inner := try parseExpression(p, 0)
        close := try p.peek()
        try ensureKwType(p, close, tkt.KwType.PAREN_CL, "expected closing parenthesis", "expected: )")
        p.consume()
        ret inner
    ..

    try errorFatal(p, "UNEXPECTED_EXPR", "unexpected token while parsing expression", "expected a literal, name, unary expression, or parenthesized expression", t.pos)
    ret none
..

# Only used for single names or composite names
# Not to be used in expressions
parseName(p Parser*, allowComposite bool) !nt.Name*:
    t := try p.peek()
    if not isNameToken(t):
        try errorFatal(p, "UNEXPECTED_TOK", "unexpected token while expected name", "expected: <name>, <name>.<method>", t.pos)
    ..
    p.consume()

    if not allowComposite:
        ret try makeName(p, nt.Name.Simple(name=t.repr))
    ..

    if p.idx >= p.file.tokens.count():
        ret try makeName(p, nt.Name.Simple(name=t.repr))
    ..
    followingPart := try p.peek()
    if followingPart.kwType != tkt.KwType.DOT:
        ret try makeName(p, nt.Name.Simple(name=t.repr))
    ..

    # Keep the common simple-name path allocation-free.
    names := nt.emptyNodeArray[str]()
    try names.pushRight(ctx.alloc, t.repr)

    loop true:
        if p.idx >= p.file.tokens.count():
            break
        ..
        next := try p.peek()
        if next.kwType != tkt.KwType.DOT:
            break
        ..
        p.consume()
        part := try p.peek()
        try ensureTkType(p, part, tkt.TkType.NAME, "expected name after '.'", "expected: <name>.<name>")
        try names.pushRight(ctx.alloc, part.repr)
        p.consume()
    ..

    ret try makeName(p, nt.Name.Composite(names=move names))
..

parseNameSimple(p Parser*) !str:
    t := try p.peek()
    if not isNameToken(t):
        try errorFatal(p, "UNEXPECTED_TOK", "unexpected token while expected name", "expected: <name>", t.pos)
    ..
    p.consume()
    ret t.repr
..

# used for speculative parsing with already parsed name
parseVarDefTypedWithName(p Parser*, name str) !nt.Expr*:
    nameToken := try p.peek()
    type := try parseType(p)
    boundedCount str = ""
    next := try p.peek()
    if next.kwType == tkt.KwType.BOUNDED:
        p.consume()
        extent := try p.peek()
        if extent.type != tkt.TkType.NAME && extent.type != tkt.TkType.LIT_NUM:
            try errorFatal(p, "BOUNDED_EXTENT", "bounded parameter extent must be a name or non-negative integer", "expected: pointer Type bounded count", extent.pos)
        ..
        boundedCount = extent.repr
        p.consume()
    ..
    ret try makeExpr(p, nt.Expr.VarDef(type=type, name=name, decl=none, boundedCount=boundedCount, sourcePos=nameToken.pos))
..

parseVarDefTyped(p Parser*) !nt.Expr*:
    nameToken := try p.peek()
    name := try parseNameSimple(p)
    type := try parseType(p)
    boundedCount str = ""
    next := try p.peek()
    if next.kwType == tkt.KwType.BOUNDED:
        p.consume()
        extent := try p.peek()
        if extent.type != tkt.TkType.NAME && extent.type != tkt.TkType.LIT_NUM:
            try errorFatal(p, "BOUNDED_EXTENT", "bounded parameter extent must be a name or non-negative integer", "expected: pointer Type bounded count", extent.pos)
        ..
        boundedCount = extent.repr
        p.consume()
    ..
    ret try makeExpr(p, nt.Expr.VarDef(type=type, name=name, decl=none, boundedCount=boundedCount, sourcePos=nameToken.pos))
..

parseTypedArgList(p Parser*) !$nt.NodeArray[nt.Expr*]:
    t := try p.peek()
    # ensure (
    try ensureKwType(p, t, tkt.KwType.PAREN_OP, "unexpected token while expected opening parenthesis", "expected: (")
    p.consume()

    try consumeNewLines(p)

    fields := nt.emptyNodeArray[nt.Expr*]()

    t = try p.peek()
    if t.kwType == tkt.KwType.PAREN_CL:
        p.consume()
        ret move fields
    ..

    loop true:
        field := try parseVarDefTyped(p)
        try fields.pushRight(ctx.alloc, field)
        try consumeListSeparators(p, tkt.KwType.PAREN_CL)
        delimiter := try p.peek()
        if delimiter.kwType == tkt.KwType.PAREN_CL:
            break
        ..
    ..
    t = try p.peek()
    try ensureKwType(p, t, tkt.KwType.PAREN_CL, "unexpected token while expected closing parenthesis", "expected: )")
    p.consume()

    ret move fields
..

parseTemplateArgs(p Parser*) !$nt.NodeArray[nt.Type*]:
    t := try p.peek()
    # ensure (
    try ensureKwType(p, t, tkt.KwType.BRACK_OP, "unexpected token while expected opening bracket", "expected: [")
    p.consume()

    types := nt.emptyNodeArray[nt.Type*]()

    loop true:
        type := try parseType(p)
        try types.pushRight(ctx.alloc, type)
        try consumeListSeparators(p, tkt.KwType.BRACK_CL)
        delimiter := try p.peek()
        if delimiter.kwType == tkt.KwType.BRACK_CL:
            break
        ..
    ..
    t = try p.peek()
    try ensureKwType(p, t, tkt.KwType.BRACK_CL, "unexpected token while expected closing bracket", "expected: ]")
    p.consume()

    ret move types
..

parseHeader(p Parser*, name str) !nt.Header*:
    t := try p.peek()
    try ensureTkType(p, t, tkt.TkType.KEYWORD, "unexpected token while expected opening parenthesis or bracket", "expected: <name>(arg Type, ...), <name>[Type](arg Type, ...)")

    kind := nt.HeaderKind.Plain()
    if t.kwType == tkt.KwType.BRACK_OP:
        kind = nt.HeaderKind.Templated(typeArgs=try parseTemplateArgs(p))
    ..

    fields := try parseTypedArgList(p)
    ret try makeHeader(p, name, move fields, move kind)
..

headerIsTemplated(header nt.Header*) bool:
    kind := header.kind
    match kind as value:
    case nt.HeaderKind.Plain:
        ret false
    case nt.HeaderKind.Templated:
        ret true
    ..
    ret false
..

looksLikeFunctionTypeVariable(p Parser*) !bool:
    if p.idx + 1 >= p.file.tokens.count():
        ret false
    ..
    opening := try p.file.tokens.get(p.idx + 1)
    if opening.kwType != tkt.KwType.PAREN_OP:
        ret false
    ..
    depth u64 = 0
    closingIndex := p.file.tokens.count()
    for i := p.idx + 1 to p.file.tokens.count():
        token := try p.file.tokens.get(i)
        if token.kwType == tkt.KwType.PAREN_OP:
            depth = depth + 1
        elif token.kwType == tkt.KwType.PAREN_CL:
            depth = depth - 1
            if depth == 0:
                closingIndex = i
                break
            ..
        ..
    ..
    if closingIndex + 1 >= p.file.tokens.count():
        ret false
    ..
    cursor := closingIndex + 1
    token := try p.file.tokens.get(cursor)
    loop token.kwType == tkt.KwType.EXCLAM || token.kwType == tkt.KwType.DOLLAR || token.kwType == tkt.KwType.NOCTX:
        cursor = cursor + 1
        if cursor >= p.file.tokens.count():
            ret false
        ..
        token = try p.file.tokens.get(cursor)
    ..
    if not isNameToken(token) && token.kwType != tkt.KwType.FN && token.kwType != tkt.KwType.PAREN_OP:
        ret false
    ..
    if token.kwType == tkt.KwType.PAREN_OP:
        nestedDepth u64 = 0
        loop cursor < p.file.tokens.count():
            token = try p.file.tokens.get(cursor)
            if token.kwType == tkt.KwType.PAREN_OP:
                nestedDepth = nestedDepth + 1
            elif token.kwType == tkt.KwType.PAREN_CL:
                nestedDepth = nestedDepth - 1
                if nestedDepth == 0:
                    cursor = cursor + 1
                    break
                ..
            ..
            cursor = cursor + 1
        ..
        if cursor >= p.file.tokens.count():
            ret false
        ..
        cursor = cursor + 1
    else:
        cursor = cursor + 1
    ..
    token = try p.file.tokens.get(cursor)
    loop token.kwType == tkt.KwType.ASTERIX:
        cursor = cursor + 1
        if cursor >= p.file.tokens.count():
            ret false
        ..
        token = try p.file.tokens.get(cursor)
    ..
    ret token.kwType == tkt.KwType.EQUAL
..

parseStatement(p Parser*) !nt.Stmt*:
    t := try p.peek()
    if t.type == tkt.TkType.NAME && p.idx + 1 < p.file.tokens.count():
        following := try p.file.tokens.get(p.idx + 1)
        if following.kwType == tkt.KwType.COMMA:
            ret try parseDestructureStatement(p)
        ..
        if following.type == tkt.TkType.NAME || following.kwType == tkt.KwType.INFER || following.kwType == tkt.KwType.DOLLAR || following.kwType == tkt.KwType.EXCLAM || following.kwType == tkt.KwType.NOCTX:
            ret try parseVariableStatement(p)
        ..
        if following.kwType == tkt.KwType.PAREN_OP && (try looksLikeFunctionTypeVariable(p)):
            ret try parseVariableStatement(p)
        ..
    ..
    if t.kwType == tkt.KwType.NEWLINE:
        p.consume()
        ret try makeStmt(p, nt.Stmt.Expression(expr=try makeExpr(p, nt.Expr.Empty())))
    elif t.kwType == tkt.KwType.WITH:
        ret try parseWithStmt(p)
    elif t.kwType == tkt.KwType.RETURN:
        p.consume()
        expr := try makeExpr(p, nt.Expr.Empty())
        if p.idx < p.file.tokens.count():
            next := try p.peek()
            if next.kwType != tkt.KwType.NEWLINE && next.kwType != tkt.KwType.DOTS:
                value := try parseExpression(p, 0)
                expr = try makeExpr(p, nt.Expr.Return(expr=value, sourcePos=t.pos))
            else:
                expr = try makeExpr(p, nt.Expr.Return(expr=none, sourcePos=t.pos))
            ..
        else:
            expr = try makeExpr(p, nt.Expr.Return(expr=none, sourcePos=t.pos))
        ..
        ret try makeStmt(p, nt.Stmt.Expression(expr=expr))
    elif t.kwType == tkt.KwType.THROW:
        p.consume()
        value := try parseExpression(p, 0)
        ret try makeStmt(p, nt.Stmt.Expression(expr=try makeExpr(p, nt.Expr.Throw(expr=value, sourcePos=t.pos))))
    elif t.kwType == tkt.KwType.BREAK:
        p.consume()
        if p.idx < p.file.tokens.count():
            next := try p.peek()
            if next.kwType != tkt.KwType.NEWLINE && next.kwType != tkt.KwType.DOTS:
                try errorFatal(p, "BREAK_OPERAND", "break does not accept an operand", "write break on its own line", next.pos)
            ..
        ..
        ret try makeStmt(p, nt.Stmt.Break())
    elif t.kwType == tkt.KwType.CONTINUE:
        p.consume()
        if p.idx < p.file.tokens.count():
            next := try p.peek()
            if next.kwType != tkt.KwType.NEWLINE && next.kwType != tkt.KwType.DOTS:
                try errorFatal(p, "CONTINUE_OPERAND", "continue does not accept an operand", "write continue on its own line", next.pos)
            ..
        ..
        ret try makeStmt(p, nt.Stmt.Continue())
    elif t.kwType == tkt.KwType.DEFER || t.kwType == tkt.KwType.ONERROR || t.kwType == tkt.KwType.UNSAFE:
        p.consume()
        next := try p.peek()
        expr nt.Expr* = none
        body nt.Stmt* = none
        if next.kwType == tkt.KwType.COLON:
            body = try parseBody(p)
        else:
            expr = try parseExpression(p, 0)
        ..
        if t.kwType == tkt.KwType.DEFER:
            ret try makeStmt(p, nt.Stmt.Defer(expr=expr, body=body))
        elif t.kwType == tkt.KwType.ONERROR:
            ret try makeStmt(p, nt.Stmt.OnError(expr=expr, body=body))
        ..
        ret try makeStmt(p, nt.Stmt.Unsafe(expr=expr, body=body))
    elif t.kwType == tkt.KwType.BOUNDED:
        p.consume()
        predicates := nt.emptyNodeArray[nt.Expr*]()
        pointers := nt.emptyNodeArray[nt.Expr*]()
        extents := nt.emptyNodeArray[nt.Expr*]()
        loop true:
            first := try p.peek()
            hasBy := false
            if first.type == tkt.TkType.NAME && p.idx + 1 < p.file.tokens.count():
                second := try p.file.tokens.get(p.idx + 1)
                hasBy = second.type == tkt.TkType.NAME && second.repr == "by"
            ..
            if hasBy:
                pointer := try parseExpression(p, 90)
                by := try p.peek()
                try ensureTkType(p, by, tkt.TkType.NAME, "expected 'by' after bounded pointer", "expected: bounded pointer by extent")
                if by.repr != "by":
                    try errorFatal(p, "BOUNDED_BY", "expected 'by' after bounded pointer", "", by.pos)
                ..
                p.consume()
                extent := try parseExpression(p, 0)
                try pointers.pushRight(ctx.alloc, pointer)
                try extents.pushRight(ctx.alloc, extent)
            else:
                predicate := try parseExpression(p, 0)
                try predicates.pushRight(ctx.alloc, predicate)
            ..
            delimiter := try p.peek()
            if delimiter.kwType == tkt.KwType.COLON:
                break
            ..
            try ensureKwType(p, delimiter, tkt.KwType.COMMA, "expected comma between bounded predicates", "expected: , or :")
            p.consume()
        ..
        if predicates.count() == 0 && pointers.count() == 0:
            try errorFatal(p, "EMPTY_BOUNDED", "bounded requires a comparison or pointer extent", "", t.pos)
        ..
        body := try parseBody(p)
        ret try makeStmt(p, nt.Stmt.Bounded(predicates=move predicates, pointers=move pointers, extents=move extents, body=body))
    elif t.kwType == tkt.KwType.MATCH:
        ret try parseMatchStmt(p)
    elif t.kwType == tkt.KwType.LLVM:
        p.consume()
        if p.idx >= p.file.tokens.count():
            try nonFatalError(p, "LLVM_TEXT", "expected LLVM text string", "expected: llvm \"<LLVM text>\"", t.pos)
            ret try makeStmt(p, nt.Stmt.Expression(expr=try makeExpr(p, nt.Expr.Empty())))
        ..
        textTk := try p.peek()
        textErr := ensureTkType(p, textTk, tkt.TkType.LIT_STR, "expected LLVM text string", "expected: llvm \"<LLVM text>\"")
        if textErr.nok():
            try nonFatalError(p, "LLVM_TEXT", "expected LLVM text string", "expected: llvm \"<LLVM text>\"", textTk.pos)
            try skipToLineEnd(p)
            ret try makeStmt(p, nt.Stmt.Expression(expr=try makeExpr(p, nt.Expr.Empty())))
        ..
        p.consume()
        if p.idx < p.file.tokens.count():
            end := try p.peek()
            endErr := ensureKwType(p, end, tkt.KwType.NEWLINE, "expected end of line after LLVM text", "expected: newline")
            if endErr.nok():
                try nonFatalError(p, "LLVM_TRAILING_TOKENS", "unexpected tokens after LLVM text", "LLVM statements must end at the newline", end.pos)
                try skipToLineEnd(p)
            else:
                p.consume()
            ..
        ..
        ret try makeStmt(p, nt.Stmt.LLVM(text=textTk.repr))
    elif t.kwType == tkt.KwType.IF:
        ret try parseIfStmt(p)
    elif t.kwType == tkt.KwType.LOOP:
        p.consume()
        conditionToken := try p.peek()
        conditionPos := conditionToken.pos
        condition := try parseExpression(p, 0)
        body := try parseBody(p)
        ret try makeStmt(p, nt.Stmt.Loop(condition=condition, body=body, sourcePos=conditionPos))
    elif t.kwType == tkt.KwType.FOR:
        ret try parseForStmt(p)
    else:
        expr := try parseExpression(p, 0)
        ret try makeStmt(p, nt.Stmt.Expression(expr=expr))
    ..
..

parseDestructureStatement(p Parser*) !nt.Stmt*:
    valueName := try parseNameSimple(p)
    comma := try p.peek()
    try ensureKwType(p, comma, tkt.KwType.COMMA, "expected comma in destructuring declaration", "expected: value, error := call()")
    p.consume()
    errorName := try parseNameSimple(p)
    infer := try p.peek()
    try ensureKwType(p, infer, tkt.KwType.INFER, "destructuring declarations require inferred assignment", "expected: :=")
    p.consume()
    call := try parseExpression(p, 0)
    valueDecl := try registerLocalDecl(p, valueName, none, comma.pos)
    errorDecl := try registerLocalDecl(p, errorName, none, comma.pos)
    expr := try makeExpr(p, nt.Expr.VarDefAssignDestructure(type=none, nameValue=valueName, nameError=errorName, call=call, valueDecl=valueDecl, errorDecl=errorDecl))
    ret try makeStmt(p, nt.Stmt.Expression(expr=expr))
..

parseMatchArmBody(p Parser*) !nt.Stmt*:
    opening := try p.peek()
    try ensureKwType(p, opening, tkt.KwType.COLON, "expected ':' after match arm", "expected: case Union.Variant:")
    p.consume()
    oldScope := p.scope
    bodyScope decl.Scope* = none
    if p.scope != none:
        p.scope = try p.scope.registerScope(decl.ScopeKind.Block())
        bodyScope = p.scope
    ..
    statements := nt.emptyNodeArray[nt.Stmt*]()
    loop true:
        t := try p.peek()
        if t.kwType == tkt.KwType.NEWLINE:
            p.consume()
            continue
        elif t.kwType == tkt.KwType.CASE || t.kwType == tkt.KwType.ELSE || t.kwType == tkt.KwType.DOTS:
            p.scope = oldScope
            ret try makeStmt(p, nt.Stmt.Body(statements=move statements, scope=bodyScope))
        ..
        statement := try parseStatement(p)
        try statements.pushRight(ctx.alloc, statement)
    ..
..

parseMatchStmt(p Parser*) !nt.Stmt*:
    p.consume()
    expression := try parseExpression(p, 0)
    asTk := try p.peek()
    try ensureKwType(p, asTk, tkt.KwType.AS, "match requires a narrowed binding", "expected: match value as binding:")
    p.consume()
    binding := try parseNameSimple(p)
    oldScope := p.scope
    if p.scope != none:
        p.scope = try p.scope.registerScope(decl.ScopeKind.Block())
    ..
    bindingDecl := try registerLocalDecl(p, binding, none, asTk.pos)
    opening := try p.peek()
    try ensureKwType(p, opening, tkt.KwType.COLON, "expected ':' after match binding", "expected: match value as binding:")
    p.consume()

    cases := nt.emptyNodeArray[nt.MatchCase*]()
    elseBody nt.Stmt* = none
    loop true:
        t := try p.peek()
        if t.kwType == tkt.KwType.NEWLINE:
            p.consume()
            continue
        elif t.kwType == tkt.KwType.DOTS:
            p.consume()
            p.scope = oldScope
            break
        elif t.kwType == tkt.KwType.ELSE:
            p.consume()
            elseBody = try parseMatchArmBody(p)
        elif t.kwType == tkt.KwType.CASE:
            p.consume()
            variant := try parseName(p, true)
            localVariant nt.Name
            unsafe:
                localVariant = *variant
            ..
            match localVariant as variantName:
            case nt.Name.Composite:
                if variantName.names.count() < 2:
                    try nonFatalError(p, "MATCH_VARIANT", "match case must name a union variant", "expected: case Union.Variant:", t.pos)
                ..
            case nt.Name.Simple:
                try nonFatalError(p, "MATCH_VARIANT", "match case must name a union variant", "expected: case Union.Variant:", t.pos)
            ..
            body := try parseMatchArmBody(p)
            node := try makeMatchCase(p, nt.MatchCase(variant=variant, decl=none, body=body))
            try cases.pushRight(ctx.alloc, node)
        else:
            try nonFatalError(p, "MATCH_ARM", "expected case, else, or end of match", "expected: case, else, or ...", t.pos)
            loop p.idx < p.file.tokens.count():
                next := try p.peek()
                if next.kwType == tkt.KwType.CASE || next.kwType == tkt.KwType.ELSE || next.kwType == tkt.KwType.DOTS:
                    break
                ..
                p.consume()
            ..
        ..
    ..
    ret try makeStmt(p, nt.Stmt.Match(expression=expression, binding=binding, bindingDecl=bindingDecl, cases=move cases, elseBody=elseBody, pointerMode=false))
..

parseVariableStatement(p Parser*) !nt.Stmt*:
    nameTk := try p.peek()
    name := try parseNameSimple(p)
    next := try p.peek()
    type nt.Type* = none
    if next.kwType != tkt.KwType.INFER:
        type = try parseType(p)
        if p.idx < p.file.tokens.count():
            next = try p.peek()
        else:
            next.kwType = tkt.KwType.NONE
        ..
        if next.kwType == tkt.KwType.COMMA:
            p.consume()
            errorNameTk := try p.peek()
            errorName := try parseNameSimple(p)
            errorType := try parseType(p)
            assign := try p.peek()
            try ensureKwType(p, assign, tkt.KwType.EQUAL, "expected '=' after destructured declaration types", "expected: value Type, errorName ErrorType = call()")
            p.consume()
            call := try parseExpression(p, 0)
            valueDecl := try registerLocalDecl(p, name, type, nameTk.pos)
            errorDecl := try registerLocalDecl(p, errorName, errorType, errorNameTk.pos)
            expr := try makeExpr(p, nt.Expr.VarDefAssignDestructure(type=type, nameValue=name, nameError=errorName, call=call, valueDecl=valueDecl, errorDecl=errorDecl))
            ret try makeStmt(p, nt.Stmt.Expression(expr=expr))
        ..
    ..

    if next.kwType == tkt.KwType.EQUAL || next.kwType == tkt.KwType.INFER:
        p.consume()
        value := try parseExpression(p, 0)
        localDecl := try registerLocalDecl(p, name, type, nameTk.pos)
        expr := try makeExpr(p, nt.Expr.VarDefAssign(type=type, name=name, assignment=value, decl=localDecl, sourcePos=nameTk.pos))
        ret try makeStmt(p, nt.Stmt.Expression(expr=expr))
    ..
    localDecl := try registerLocalDecl(p, name, type, nameTk.pos)
    expr := try makeExpr(p, nt.Expr.VarDef(type=type, name=name, decl=localDecl, boundedCount="", sourcePos=nameTk.pos))
    ret try makeStmt(p, nt.Stmt.Expression(expr=expr))
..

parseWithStmt(p Parser*) !nt.Stmt*:
    p.consume()
    oldScope := p.scope
    withScope decl.Scope* = none
    if p.scope != none:
        p.scope = try p.scope.registerScope(decl.ScopeKind.Block())
        withScope = p.scope
    ..

    # Parse the local expression as a statement so local declarations are
    # registered in this scope and execute before the defer is activated.
    local := try parseStatement(p)
    thenToken := try p.peek()
    try ensureKwType(p, thenToken, tkt.KwType.THEN, "expected 'then' after with local expression", "expected: with <local expression> then <deferred expression>:")
    p.consume()
    deferred := try parseExpression(p, 0)
    body := try parseBody(p)

    statements := nt.emptyNodeArray[nt.Stmt*]()
    try statements.pushRight(ctx.alloc, local)
    try statements.pushRight(ctx.alloc, try makeStmt(p, nt.Stmt.Defer(expr=deferred, body=none)))
    try statements.pushRight(ctx.alloc, body)
    p.scope = oldScope
    ret try makeStmt(p, nt.Stmt.Body(statements=move statements, scope=withScope))
..

parseIfStmt(p Parser*) !nt.Stmt*:
    t := try p.peek()
    p.consume()
    conditionToken := try p.peek()
    conditionPos := conditionToken.pos
    condition := try parseExpression(p, 0)
    body := try parseBody(p)

    nextStmt nt.Stmt* = none
    if p.idx < p.file.tokens.count():
        next := try p.peek()
        if next.kwType == tkt.KwType.ELIF || next.kwType == tkt.KwType.ELSE:
            nextStmt = try parseIfTail(p)
        ..
    ..
    ret try makeStmt(p, nt.Stmt.If(condition=condition, body=body, next=nextStmt, sourcePos=conditionPos))
..

parseIfTail(p Parser*) !nt.Stmt*:
    t := try p.peek()
    if t.kwType == tkt.KwType.ELIF:
        p.consume()
        conditionToken := try p.peek()
        conditionPos := conditionToken.pos
        condition := try parseExpression(p, 0)
        body := try parseBody(p)
        next := try p.peek()
        tail nt.Stmt* = none
        if next.kwType == tkt.KwType.ELIF || next.kwType == tkt.KwType.ELSE:
            tail = try parseIfTail(p)
        ..
        ret try makeStmt(p, nt.Stmt.Elif(condition=condition, body=body, next=tail, sourcePos=conditionPos))
    elif t.kwType == tkt.KwType.ELSE:
        p.consume()
        body := try parseBody(p)
        ret try makeStmt(p, nt.Stmt.Else(body=body))
    ..
    ret none
..

parseForStmt(p Parser*) !nt.Stmt*:
    p.consume()
    nameTk := try p.peek()
    name := try parseNameSimple(p)
    oldScope := p.scope
    loopScope decl.Scope* = none
    if p.scope != none:
        p.scope = try p.scope.registerScope(decl.ScopeKind.Block())
        loopScope = p.scope
    ..
    next := try p.peek()
    index nt.Expr*
    varType nt.Type* = none
    initial nt.Expr*
    if next.kwType == tkt.KwType.INFER:
        p.consume()
        initial = try parseExpression(p, 0)
    else:
        varType = try parseType(p)
        assign := try p.peek()
        try ensureKwType(p, assign, tkt.KwType.EQUAL, "expected initial value for for-loop index", "expected: = <expression>")
        p.consume()
        initial = try parseExpression(p, 0)
    ..
    localDecl := try registerLocalDecl(p, name, varType, nameTk.pos)
    index = try makeExpr(p, nt.Expr.VarDefAssign(type=varType, name=name, assignment=initial, decl=localDecl, sourcePos=nameTk.pos))
    toToken := try p.peek()
    try ensureKwType(p, toToken, tkt.KwType.TO, "expected 'to' after for-loop index", "expected: to <bound>")
    p.consume()
    bound := try parseExpression(p, 0)
    body := try parseBody(p)
    p.scope = oldScope
    ret try makeStmt(p, nt.Stmt.ForLoop(index=index, bound=bound, body=body, scope=loopScope))
..

parseBody(p Parser*) !nt.Stmt*:
    t := try p.peek()
    try ensureKwType(p, t, tkt.KwType.COLON, "unexpected token while expected block opening", "expected: ':'")
    p.consume()

    oldScope := p.scope
    bodyScope decl.Scope* = none
    if p.scope != none:
        p.scope = try p.scope.registerScope(decl.ScopeKind.Block())
        bodyScope = p.scope
    ..

    statements := nt.emptyNodeArray[nt.Stmt*]()

    loop true:
        if p.idx < p.file.tokens.count():
            t = try p.peek()
        else:
            t.kwType = tkt.KwType.NONE
        ..
        if t.kwType == tkt.KwType.DOTS:
            p.consume()
            p.scope = oldScope
            ret try makeStmt(p, nt.Stmt.Body(statements=move statements, scope=bodyScope))
        elif t.kwType == tkt.KwType.ELIF || t.kwType == tkt.KwType.ELSE:
            p.scope = oldScope
            ret try makeStmt(p, nt.Stmt.Body(statements=move statements, scope=bodyScope))
        elif t.kwType == tkt.KwType.NEWLINE:
            p.consume()
            continue
        ..

        stmt := try parseStatement(p)
        try statements.pushRight(ctx.alloc, stmt)
    ..
..

Parser.parsePrunedGlobal() !void:
    originalModule := this.module
    scratchModule := try decl.registerTransientModule(this.file.path)
    this.module = scratchModule
    _ := try parseGlobalStmt(this)
    this.module = originalModule
..

parseGlobalStmt(p Parser*) !nt.GlobalStmt*:
    t := try p.peek()

    if t.kwType == tkt.KwType.AT:
        p.consume()
        directive := try p.peek()
        try ensureTkType(p, directive, tkt.TkType.NAME, "expected compiler directive name", "expected: @platform(\"linux\")")
        if directive.repr == "export_name":
            if p.pendingExportName != "":
                try errorFatal(p, "EXPORT_NAME_DUPLICATE", "duplicate export_name directive", "a function can have only one native export name", directive.pos)
            ..
            p.consume()
            opening := try p.peek()
            try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected '(' after export_name", "expected: @export_name(\"symbol\")")
            p.consume()
            symbol := try p.peek()
            try ensureTkType(p, symbol, tkt.TkType.LIT_STR, "expected native export symbol name", "expected a string literal")
            if not validExportSymbol(symbol.repr):
                try errorFatal(p, "EXPORT_NAME_SYMBOL", "invalid native export symbol name", "use a C identifier containing letters, digits, and underscores", symbol.pos)
            ..
            p.pendingExportName = symbol.repr
            p.consume()
            delimiter := try p.peek()
            if delimiter.kwType == tkt.KwType.COMMA:
                p.consume()
                abi := try p.peek()
                try ensureTkType(p, abi, tkt.TkType.LIT_STR, "expected ABI name after export symbol", "currently supported ABI: \"C\"")
                if abi.repr != "C":
                    try errorFatal(p, "EXPORT_NAME_ABI", "unsupported native export ABI", "currently supported ABI: \"C\"", abi.pos)
                ..
                p.consume()
            ..
            closing := try p.peek()
            try ensureKwType(p, closing, tkt.KwType.PAREN_CL, "expected ')' after export_name symbol", "expected: )")
            p.consume()
            newline := try p.peek()
            if newline.kwType == tkt.KwType.NEWLINE:
                p.consume()
            ..
            ret try parseGlobalStmt(p)
        ..
        if directive.repr != "platform":
            try errorFatal(p, "COMPILER_DIRECTIVE", "unsupported module directive", "currently supported: @platform", directive.pos)
        ..
        p.consume()
        opening := try p.peek()
        try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected '(' after platform directive", "expected: @platform(\"platform\", ...)")
        p.consume()
        matched := false
        loop true:
            value := try p.peek()
            try ensureTkType(p, value, tkt.TkType.LIT_STR, "expected platform name", "expected a string literal")
            if platform.matches(value.repr):
                matched = true
            ..
            p.consume()
            delimiter := try p.peek()
            if delimiter.kwType == tkt.KwType.PAREN_CL:
                p.consume()
                break
            ..
            try ensureKwType(p, delimiter, tkt.KwType.COMMA, "expected ',' or ')' in platform directive", "expected: @platform(\"linux\", ...)")
            p.consume()
        ..
        if p.idx < p.file.tokens.count():
            end := try p.peek()
            if end.kwType == tkt.KwType.NEWLINE:
                p.consume()
            ..
        ..
        p.pruneNext = not matched
        ret none
    ..

    if t.type == tkt.TkType.NAME && t.repr == "proto":
        ret try parseProtoDecl(p)
    ..

    if t.type == tkt.TkType.NAME: # could be either header or module-scoped vardef
        isPublic := p.pendingPublic
        exportName := p.pendingExportName
        isGlobal := p.pendingGlobal
        isConst := p.pendingConst
        noContext := p.pendingNoCtx
        isDestructor := p.pendingDestructor
        isDefaultDestructor := p.pendingDefault
        p.pendingPublic = false
        p.pendingExportName = ""
        p.pendingGlobal = false
        p.pendingConst = false
        p.pendingNoCtx = false
        p.pendingDestructor = false
        p.pendingDefault = false
        namePos := t.pos
        genericOwnerType nt.Type* = none
        name nt.Name*
        genericOwnerMethod := false
        if p.idx + 1 < p.file.tokens.count():
            possibleOpen := try p.file.tokens.get(p.idx + 1)
            if possibleOpen.kwType == tkt.KwType.BRACK_OP:
                depth u64 = 0
                afterArgs u64 = p.idx + 1
                for i := p.idx + 1 to p.file.tokens.count():
                    candidate := try p.file.tokens.get(i)
                    if candidate.kwType == tkt.KwType.BRACK_OP:
                        depth = depth + 1
                    elif candidate.kwType == tkt.KwType.BRACK_CL:
                        depth = depth - 1
                        if depth == 0:
                            afterArgs = i + 1
                            break
                        ..
                    ..
                ..
                if afterArgs < p.file.tokens.count():
                    afterOwner := try p.file.tokens.get(afterArgs)
                    genericOwnerMethod = afterOwner.kwType == tkt.KwType.DOT
                ..
            ..
        ..
        if genericOwnerMethod:
            ownerTk := try p.peek()
            p.consume()
            ownerArgs := try parseTemplateArgs(p)
            ownerDeclaration, ownerError := p.module.getDeclFromName(ownerTk.repr)
            if ownerError.ok():
                ownerKind := ownerDeclaration.kind
                match ownerKind as owner:
                case decl.DeclKind.Struct:
                    for i := 0 to ownerArgs.count():
                        if i >= owner.typeParams.count():
                            break
                        ..
                        argument := try ownerArgs.get(i)
                        localArgument nt.Type
                        unsafe:
                            localArgument = *argument
                        ..
                        match addrof localArgument as namedArgument:
                        case nt.Type.Named:
                            localName := namedArgument.name
                            if localName != none:
                                nameNode nt.Name
                                unsafe:
                                    nameNode = *localName
                                ..
                                match nameNode as simpleName:
                                case nt.Name.Simple:
                                    parameter := try owner.typeParams.get(i)
                                    match parameter.kind as parameterKind:
                                    case decl.DeclKind.TypeParameter:
                                        if simpleName.name == parameterKind.name:
                                            namedArgument.decl = parameter
                                            nt.storeTypeNode(argument, localArgument)
                                        ..
                                    else:
                                        parameter = parameter
                                    ..
                                else:
                                    localName = localName
                                ..
                            ..
                        else:
                            argument = argument
                        ..
                    ..
                else:
                    ownerKind = ownerKind
                ..
            ..
            dot := try p.peek()
            p.consume()
            memberTk := try p.peek()
            try ensureTkType(p, memberTk, tkt.TkType.NAME, "expected method name after generic owner", "expected: Type[T].method(args)")
            p.consume()
            names := nt.emptyNodeArray[str]()
            try names.pushRight(ctx.alloc, ownerTk.repr)
            try names.pushRight(ctx.alloc, memberTk.repr)
            name = try makeName(p, nt.Name.Composite(names=move names))
            ownerName := try makeName(p, nt.Name.Simple(name=ownerTk.repr))
            ownerType := try makeType(p, nt.Type.Named(name=ownerName, decl=none, primitive=nt.PrimitiveType.Unresolved))
            genericOwnerType = try makeType(p, nt.Type.Templated(owner=ownerType, args=move ownerArgs))
        else:
            name = try parseName(p, true)
        ..
        localName nt.Name
        unsafe:
            localName = *name
        ..
        isMethodName := false
        match localName as parsedName:
        case nt.Name.Composite:
            isMethodName = true
        else:
            isMethodName = false
        ..
        if isDefaultDestructor && (not isDestructor || not isMethodName):
            try errorFatal(p, "DEFAULT_DESTRUCTOR", "default can only modify a destructor method", "expected: default destr Type.method(...) ReturnType:", namePos)
        ..
        if isDefaultDestructor && not gl.SAFETY_FEATURES_ENABLED:
            try errorFatal(p, "SAFETY_FEATURE_DISABLED", "default destructors are disabled by the compiler safety feature flag", "enable SAFETY_FEATURES_ENABLED to use this modifier", namePos)
        ..

        if p.idx < p.file.tokens.count():
            t = try p.peek()
        else:
            t.kwType = tkt.KwType.NONE
        ..

        match localName as n:
        case nt.Name.Composite:
            if exportName != "":
                try errorFatal(p, "EXPORT_NAME_METHOD", "export_name can only modify a module-level function", "export a module-level function instead", namePos)
            ..
            if isGlobal || isConst:
                try errorFatal(p, "METHOD_MODIFIER", "global and const cannot modify a method", "", namePos)
            ..
            if n.names.count() != 2:
                try errorFatal(p, "METHOD_NAME", "method declarations require Owner.method", "expected: Type.method(args) ReturnType:", namePos)
            ..
            ownerName := try n.names.get(0)
            methodName := try n.names.get(1)
            ownerNode := try makeName(p, nt.Name.Simple(name=ownerName))
            ownerType nt.Type* = genericOwnerType
            if ownerType == none:
                ownerType = try makeType(p, nt.Type.Named(name=ownerNode, decl=none, primitive=nt.PrimitiveType.Unresolved))
            ..
            if t.kwType != tkt.KwType.PAREN_OP && t.kwType != tkt.KwType.BRACK_OP:
                try errorFatal(p, "METHOD_HEADER", "expected method argument list", "expected: Owner.method(args)", t.pos)
            ..
            header := try parseHeader(p, methodName)
            if isDefaultDestructor:
                if header.fields.count() != 0 || (try headerTypeParamDecls(header)).count() != 0:
                    try errorFatal(p, "DEFAULT_DESTRUCTOR", "a default destructor cannot declare arguments or type parameters", "declare the default destructor with an empty argument list", namePos)
                ..
            ..
            oldScope := p.scope
            if genericOwnerType != none:
                ownerDeclaration, ownerLookupErr := p.module.getDeclFromName(ownerName)
                if ownerLookupErr.ok() && ownerDeclaration.sourceHeader != none:
                    p.scope = ownerDeclaration.sourceHeader.scope
                ..
            ..
            try registerHeaderArgs(p, header, decl.ScopeKind.Method())
            methodScope := header.scope
            receiverDecl decl.Decl* = none
            receiverNameIdx, receiverNameErr := methodScope.names.indexOf("this")
            if receiverNameErr.ok():
                try nonFatalError(p, "DUPLICATE_ARGUMENT", "method arguments cannot shadow the receiver name 'this'", "rename the method argument", namePos)
            else:
                receiverType := try makeType(p, nt.Type.Pointer(toType=ownerType))
                receiverDecl = try methodScope.registerDecl("this", decl.DeclKind.Argument(name="this", type=receiverType, boundedCount=""))
            ..
            retType := try parseType(p)
            body := try parseBody(p)
            p.scope = oldScope
            qualifiedName := try strgs.concat(ownerName, ".")
            defer qualifiedName.free()
            fullName := try strgs.concat(qualifiedName, methodName)
            defer fullName.free()
            declarationName := try strgs.copy(fullName)
            registered := try registerParsedDecl(p, fullName, decl.DeclKind.Function(name=move declarationName, returnType=retType, args=try headerDecls(header), typeParams=try headerTypeParamDecls(header)), namePos)
            registered.declType = try makeFunctionDeclType(p, header, retType, noContext)
            registered.isPublic = isPublic
            registered.sourceHeader = header
            registered.sourceBody = body
            registered.methodOwnerType = ownerType
            registered.isDestructor = isDestructor
            registered.defaultDestructor = isDefaultDestructor
            registered.receiverDecl = receiverDecl
            header.decl = registered
            method := try makeGlStmt(p, nt.GlobalStmt.Function(header=header, retType=retType, body=body, isPublic=isPublic, noContext=noContext, isDestructor=isDestructor))
            methodNode := try makeName(p, nt.Name.Simple(name=methodName))
            ret try makeGlStmt(p, nt.GlobalStmt.Method(ownerType=ownerType, name=methodNode, methodBody=method))
        case nt.Name.Simple:
            nameStr := n.name

            # A concrete implementation declaration defines the type named
            # here and records its implemented prototypes on that declaration.
            if t.type == tkt.TkType.NAME && t.repr == "impl":
                if isGlobal || isConst || noContext || isDestructor || exportName != "":
                    try errorFatal(p, "STRUCT_MODIFIER", "invalid modifier on implementation declaration", "implementation declarations define a type", namePos)
                ..
                p.consume()
                implements := newImplementedTypes()
                t = try p.peek()
                loop t.kwType != tkt.KwType.PAREN_OP:
                    implementedType := try parseType(p)
                    try implements.pushRight(ctx.alloc, implementedType)
                    t = try p.peek()
                ..
                header := try parseHeader(p, nameStr)
                end := try p.peek()
                try ensureKwType(p, end, tkt.KwType.NEWLINE, "expected end of line after implementation declaration", "expected: newline")
                try registerHeaderFields(p, header)
                registered := try registerParsedDecl(p, nameStr, decl.DeclKind.Struct(name=nameStr, fields=decl.emptyDeclArray(), typeParams=try headerTypeParamDecls(header), implements=newImplementedTypes()), namePos)
                registered.declType = try makeDeclarationType(p, nameStr, registered)
                registered.isPublic = isPublic
                registered.sourceHeader = header
                header.decl = registered
                storedImplements := try copyImplementedTypes(implements)
                registered.kind = decl.DeclKind.Struct(name=nameStr, fields=try headerDecls(header), typeParams=try headerTypeParamDecls(header), implements=move storedImplements)
                p.pendingPublic = false
                ret try makeGlStmt(p, nt.GlobalStmt.Struct(header=header, implements=move implements, isPublic=isPublic))
            ..

            if t.kwType == tkt.KwType.PAREN_OP || t.kwType == tkt.KwType.BRACK_OP:
                if isGlobal || isConst || isDestructor || isDefaultDestructor:
                    try errorFatal(p, "FUNCTION_MODIFIER", "global, const, and destr cannot modify a function or struct", "destr applies to methods", namePos)
                ..
                header := try parseHeader(p, nameStr)

                if p.idx < p.file.tokens.count():
                    t = try p.peek()
                else:
                    t.kwType = tkt.KwType.NEWLINE
                ..
                if t.kwType != tkt.KwType.NEWLINE:

                    # no newline after header => function
                    # ex: name(args T) T2 <- you are here
                    if exportName != "" && not noContext:
                        try errorFatal(p, "EXPORT_NAME_CONTEXT", "exported functions must be declared noctx", "use 'noctx name(...) ReturnType:' so the native export has no hidden context argument", namePos)
                    ..
                    if exportName != "" && headerIsTemplated(header):
                        try errorFatal(p, "EXPORT_NAME_GENERIC", "generic functions cannot be native exports", "export a concrete non-generic function", namePos)
                    ..
                    oldScope := p.scope
                    try registerHeaderArgs(p, header, decl.ScopeKind.Function())
                    retType := try parseType(p)
                    body := try parseBody(p)
                    p.scope = oldScope
                    registered := try registerParsedDecl(p, nameStr, decl.DeclKind.Function(name=nameStr, returnType=retType, args=try headerDecls(header), typeParams=try headerTypeParamDecls(header)), namePos)
                    registered.declType = try makeFunctionDeclType(p, header, retType, noContext)
                    registered.isPublic = isPublic
                    registered.exportName = exportName
                    registered.sourceHeader = header
                    registered.sourceBody = body
                    header.decl = registered
                    ret try makeGlStmt(p, nt.GlobalStmt.Function(header=header, retType=retType, body=body, isPublic=isPublic, noContext=noContext, isDestructor=false))
                else:
                    if noContext || exportName != "":
                        try errorFatal(p, "STRUCT_MODIFIER", "noctx and export_name cannot modify a struct", "", namePos)
                    ..
                    # a struct is just a header without body
                    try registerHeaderFields(p, header)
                    registered := try registerParsedDecl(p, nameStr, decl.DeclKind.Struct(name=nameStr, fields=decl.emptyDeclArray(), typeParams=try headerTypeParamDecls(header), implements=newImplementedTypes()), namePos)
                    registered.declType = try makeDeclarationType(p, nameStr, registered)
                    registered.isPublic = isPublic
                    registered.sourceHeader = header
                    header.decl = registered
                    registered.kind = decl.DeclKind.Struct(name=nameStr, fields=try headerDecls(header), typeParams=try headerTypeParamDecls(header), implements=newImplementedTypes())
                    ret try makeGlStmt(p, nt.GlobalStmt.Struct(header=header, implements=newImplementedTypes(), isPublic=isPublic))
                ..
            else:
                if noContext || isDestructor || isDefaultDestructor || exportName != "":
                    try errorFatal(p, "VARIABLE_MODIFIER", "noctx, destr, and export_name cannot modify a variable", "", namePos)
                ..
                varType nt.Type* = none
                initializer nt.Expr* = none
                if t.kwType == tkt.KwType.INFER:
                    p.consume()
                    initializer = try parseExpression(p, 0)
                else:
                    varType = try parseType(p)
                    if p.idx < p.file.tokens.count():
                        t = try p.peek()
                    else:
                        t.kwType = tkt.KwType.NONE
                    ..
                    if t.kwType == tkt.KwType.EQUAL:
                        p.consume()
                        initializer = try parseExpression(p, 0)
                    ..
                ..
                if isConst && initializer == none:
                    try errorFatal(p, "CONST_INITIALIZER", "constant declaration requires an initializer", "expected: const name Type = value", namePos)
                ..
                if isGlobal && isConst:
                    try errorFatal(p, "GLOBAL_CONST", "global cannot modify a constant", "global storage applies to mutable variables", namePos)
                ..
                registered := try registerParsedDecl(p, nameStr, decl.DeclKind.Variable(name=nameStr, type=varType, initializer=initializer, isGlobal=isGlobal, isConst=isConst), namePos)
                registered.declType = varType
                registered.isPublic = isPublic
                ret try makeGlStmt(p, nt.GlobalStmt.Variable(id=registered.id, name=nameStr, type=varType, initializer=initializer, isPublic=isPublic, isGlobal=isGlobal, isConst=isConst))
            ..
        ..

        try errorFatal(p, "INVALID_DECLARATION", "could not parse declaration after name", "expected a function, struct, or variable declaration", namePos)
    elif t.type == tkt.TkType.KEYWORD:
        if t.kwType == tkt.KwType.NEWLINE:
            p.consume()
            ret none
        ..
        if t.kwType == tkt.KwType.USE:
            if p.pendingExportName != "":
                try nonFatalError(p, "USE_MODIFIER", "export_name cannot modify a use directive", "apply it to a module-level function", t.pos)
                p.pendingExportName = ""
            ..
            isPublic := p.pendingPublic
            p.pendingPublic = false
            try parseUseDecl(p, isPublic, p.pruneNext)
            ret none
        ..
        if t.kwType == tkt.KwType.MODULE:
            moduleTk := t
            if p.moduleSeen:
                try nonFatalError(p, "DUPLICATE_MODULE", "duplicate module declaration", "only one module declaration is allowed", t.pos)
            ..
            if p.pendingPublic || p.pendingExportName != "" || p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault:
                try nonFatalError(p, "MODULE_MODIFIER", "modifiers cannot be applied to module declarations", "", t.pos)
                p.pendingPublic = false
                p.pendingExportName = ""
                p.pendingGlobal = false
                p.pendingConst = false
                p.pendingNoCtx = false
                p.pendingDestructor = false
                p.pendingDefault = false
            ..
            p.consume()
            p.moduleSeen = true
            if p.idx >= p.file.tokens.count():
                try nonFatalError(p, "MODULE_NAME", "expected module name", "expected: mod <name>", moduleTk.pos)
                ret none
            ..
            name := try p.peek()
            isKeywordModuleName := name.kwType == tkt.KwType.LLVM && name.repr == p.file.modName
            if not isKeywordModuleName:
                nameErr := ensureTkType(p, name, tkt.TkType.NAME, "expected module name", "expected: mod <name>")
                if nameErr.nok():
                    try nonFatalError(p, "MODULE_NAME", "expected module name", "expected: mod <name>", name.pos)
                    try skipToLineEnd(p)
                    ret none
                ..
            ..
            if name.repr != p.file.modName:
                try nonFatalError(p, "MODULE_NAME", "module declaration does not match the file module name", "", moduleTk.pos)
            ..
            p.consume()
            if p.idx < p.file.tokens.count():
                newline := try p.peek()
                endErr := ensureKwType(p, newline, tkt.KwType.NEWLINE, "expected end of line after module declaration", "expected: newline")
                if endErr.nok():
                    try nonFatalError(p, "MODULE_TRAILING_TOKENS", "unexpected tokens after module declaration", "module declarations must end at the newline", newline.pos)
                    try skipToLineEnd(p)
                    ret none
                ..
                p.consume()
            ..
            ret none
        ..
        if t.kwType == tkt.KwType.LINK:
            p.consume()
            if p.idx >= p.file.tokens.count():
                try nonFatalError(p, "LINK_LIBRARY", "expected library name after link", "expected: link \"<library>\"", t.pos)
                ret none
            ..
            library := try p.peek()
            libraryErr := ensureTkType(p, library, tkt.TkType.LIT_STR, "expected library name after link", "expected: link \"<library>\"")
            if libraryErr.nok():
                try nonFatalError(p, "LINK_LIBRARY", "expected library name after link", "expected: link \"<library>\"", library.pos)
                try skipToLineEnd(p)
                p.pendingPublic = false
                p.pendingGlobal = false
                p.pendingConst = false
                p.pendingNoCtx = false
                p.pendingDestructor = false
                p.pendingDefault = false
                ret none
            ..
            if library.repr == "":
                try nonFatalError(p, "LINK_LIBRARY", "native library name cannot be empty", "", library.pos)
            ..
            p.consume()
            if p.pendingPublic || p.pendingExportName != "" || p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault:
                try nonFatalError(p, "LINK_MODIFIER", "modifiers cannot be applied to link directives", "", t.pos)
                p.pendingPublic = false
                p.pendingExportName = ""
                p.pendingGlobal = false
                p.pendingConst = false
                p.pendingNoCtx = false
                p.pendingDestructor = false
                p.pendingDefault = false
            ..
            if p.idx < p.file.tokens.count():
                newline := try p.peek()
                endErr := ensureKwType(p, newline, tkt.KwType.NEWLINE, "expected end of line after link directive", "expected: newline")
                if endErr.nok():
                    try nonFatalError(p, "LINK_TRAILING_TOKENS", "unexpected tokens after link directive", "link directives must end at the newline", newline.pos)
                    try skipToLineEnd(p)
                    ret none
                ..
                p.consume()
            ..
            if library.repr != "":
                try p.file.nativeLibs.pushRight(strgs.copy(library.repr))
            ..
            ret none
        ..
        if t.kwType == tkt.KwType.BUNDLE:
            p.consume()
            if p.idx >= p.file.tokens.count():
                try nonFatalError(p, "BUNDLE_PATH", "expected file path after bundle", "expected: bundle \"<file>\"", t.pos)
                ret none
            ..
            bun := try p.peek()
            bundleErr := ensureTkType(p, bun, tkt.TkType.LIT_STR, "expected file path after bundle", "expected: bundle \"<file>\"")
            if bundleErr.nok():
                try nonFatalError(p, "BUNDLE_PATH", "expected file path after bundle", "expected: bundle \"<file>\"", bun.pos)
                try skipToLineEnd(p)
                p.pendingPublic = false
                p.pendingGlobal = false
                p.pendingConst = false
                p.pendingNoCtx = false
                p.pendingDestructor = false
                p.pendingDefault = false
                ret none
            ..
            if p.pendingPublic || p.pendingExportName != "" || p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault:
                try nonFatalError(p, "BUNDLE_MODIFIER", "modifiers cannot be applied to bundle directives", "", t.pos)
                p.pendingPublic = false
                p.pendingExportName = ""
                p.pendingGlobal = false
                p.pendingConst = false
                p.pendingNoCtx = false
                p.pendingDestructor = false
                p.pendingDefault = false
            ..
            p.consume()
            if p.idx < p.file.tokens.count():
                newline := try p.peek()
                endErr := ensureKwType(p, newline, tkt.KwType.NEWLINE, "expected end of line after bundle directive", "expected: newline")
                if endErr.nok():
                    try nonFatalError(p, "BUNDLE_TRAILING_TOKENS", "unexpected tokens after bundle directive", "bundle directives must end at the newline", newline.pos)
                    try skipToLineEnd(p)
                    ret none
                ..
                p.consume()
            ..
            fromDir := try path.parent(p.file.path)
            defer fromDir.free()
            bundleParts := [2]str(fromDir, bun.repr)
            absBundle := try path.join(bundleParts)
            try p.file.bundles.pushRight(move absBundle)
            ret none
        ..
        if t.kwType == tkt.KwType.PUBLIC:
            p.consume()
            next := try p.peek()
            if next.kwType == tkt.KwType.USE:
                if p.pendingPublic:
                    try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate pub modifier", "a use directive can only be modified by pub once", t.pos)
                ..
                try parseUseDecl(p, true, p.pruneNext)
                ret none
            ..
            if p.pendingPublic:
                try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate pub modifier", "a declaration can only be modified by pub once", t.pos)
            ..
            p.pendingPublic = true
            ret try parseGlobalStmt(p)
        elif t.kwType == tkt.KwType.GLOBAL:
            p.consume()
            if p.pendingGlobal:
                try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate global modifier", "a declaration can only be modified by global once", t.pos)
            ..
            p.pendingGlobal = true
            ret try parseGlobalStmt(p)
        elif t.kwType == tkt.KwType.CONST:
            p.consume()
            if p.pendingConst:
                try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate const modifier", "a declaration can only be modified by const once", t.pos)
            ..
            p.pendingConst = true
            ret try parseGlobalStmt(p)
        elif t.kwType == tkt.KwType.NOCTX:
            p.consume()
            if p.pendingNoCtx:
                try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate noctx modifier", "a declaration can only be modified by noctx once", t.pos)
            ..
            p.pendingNoCtx = true
            ret try parseGlobalStmt(p)
        elif t.kwType == tkt.KwType.DESTR:
            p.consume()
            if p.pendingDestructor:
                try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate destr modifier", "a declaration can only be modified by destr once", t.pos)
            ..
            p.pendingDestructor = true
            ret try parseGlobalStmt(p)
        elif t.kwType == tkt.KwType.DEFAULT:
            p.consume()
            if p.pendingDefault:
                try nonFatalError(p, "DUPLICATE_MODIFIER", "duplicate default modifier", "a declaration can only be modified by default once", t.pos)
            ..
            p.pendingDefault = true
            ret try parseGlobalStmt(p)
        elif t.kwType == tkt.KwType.ALIAS:
            if p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault || p.pendingExportName != "":
                try errorFatal(p, "ALIAS_MODIFIER", "global, const, noctx, destr, and export_name cannot modify an alias", "", t.pos)
            ..
            p.consume()
            aliasName := try parseNameSimple(p)
            eq := try p.peek()
            try ensureKwType(p, eq, tkt.KwType.EQUAL, "expected '=' in alias declaration", "expected: alias Name = Type")
            p.consume()
            aliasType := try parseType(p)
            isPublic := p.pendingPublic
            p.pendingPublic = false
            registered := try registerParsedDecl(p, aliasName, decl.DeclKind.Alias(name=aliasName, target=aliasType), t.pos)
            registered.declType = aliasType
            registered.isPublic = isPublic
            ret try makeGlStmt(p, nt.GlobalStmt.Alias(id=registered.id, name=try makeName(p, nt.Name.Simple(name=aliasName)), type=aliasType, isPublic=isPublic))
        elif t.kwType == tkt.KwType.UNION:
            if p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault || p.pendingExportName != "":
                try errorFatal(p, "UNION_MODIFIER", "export_name cannot modify a union", "", t.pos)
            ..
            ret try parseUnionDecl(p)
        elif t.kwType == tkt.KwType.ENUM:
            if p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault || p.pendingExportName != "":
                try errorFatal(p, "ENUM_MODIFIER", "export_name cannot modify an enum", "", t.pos)
            ..
            ret try parseEnumDecl(p)
        elif t.kwType == tkt.KwType.EXTERN:
            if p.pendingGlobal || p.pendingConst || p.pendingDestructor || p.pendingDefault || p.pendingExportName != "":
                try errorFatal(p, "EXTERN_MODIFIER", "global, const, destr, and export_name cannot modify an external function", "", t.pos)
            ..
            isPublic := p.pendingPublic
            p.pendingPublic = false
            isNoCtx := p.pendingNoCtx
            p.pendingNoCtx = false
            p.consume()
            nameTk := try p.peek()
            try ensureTkType(p, nameTk, tkt.TkType.NAME, "expected external function name", "expected: ext name(args) ReturnType")
            p.consume()
            externalTk := try p.peek()
            try ensureTkType(p, externalTk, tkt.TkType.NAME, "expected external symbol name", "expected: ext name symbol(args) ReturnType")
            p.consume()
            header := try parseHeader(p, nameTk.repr)
            oldScope := p.scope
            try registerHeaderArgs(p, header, decl.ScopeKind.Function())
            retType := try parseType(p)
            p.scope = oldScope
            registered := try registerParsedDecl(p, nameTk.repr, decl.DeclKind.Function(name=nameTk.repr, returnType=retType, args=try headerDecls(header), typeParams=try headerTypeParamDecls(header)), nameTk.pos)
            registered.declType = try makeFunctionDeclType(p, header, retType, true)
            registered.externalName = externalTk.repr
            registered.isPublic = isPublic
            registered.sourceHeader = header
            header.decl = registered
            ret try makeGlStmt(p, nt.GlobalStmt.ExternalFunction(header=header, externalName=externalTk.repr, retType=retType, isPublic=isPublic, noContext=true))
        elif t.kwType == tkt.KwType.LLVM:
            if p.pendingPublic || p.pendingExportName != "" || p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault:
                try errorFatal(p, "LLVM_MODIFIER", "modifiers cannot be applied to inline LLVM declarations", "", t.pos)
            ..
            p.consume()
            if p.idx >= p.file.tokens.count():
                try nonFatalError(p, "LLVM_TEXT", "expected LLVM text string", "expected: llvm \"<LLVM text>\"", t.pos)
                ret none
            ..
            textTk := try p.peek()
            textErr := ensureTkType(p, textTk, tkt.TkType.LIT_STR, "expected LLVM text string", "expected: llvm \"<LLVM text>\"")
            if textErr.nok():
                try nonFatalError(p, "LLVM_TEXT", "expected LLVM text string", "expected: llvm \"<LLVM text>\"", textTk.pos)
                try skipToLineEnd(p)
                ret none
            ..
            p.consume()
            if p.idx < p.file.tokens.count():
                end := try p.peek()
                endErr := ensureKwType(p, end, tkt.KwType.NEWLINE, "expected end of line after LLVM text", "expected: newline")
                if endErr.nok():
                    try nonFatalError(p, "LLVM_TRAILING_TOKENS", "unexpected tokens after LLVM text", "LLVM declarations must end at the newline", end.pos)
                    try skipToLineEnd(p)
                    ret none
                ..
                p.consume()
            ..
            ret try makeGlStmt(p, nt.GlobalStmt.LLVM(text=textTk.repr))
        ..
        try nonFatalError(p, "INVALID_DECLARATION", "unsupported declaration keyword", "expected a supported module-level declaration", t.pos)
        try skipToLineEnd(p)
    else:
        try nonFatalError(p, "UNEXPECTED_TOK_GL", "unexpected token in module's scope", "expected: declaration, directive, or newline", p.currPos())
        try skipToLineEnd(p)
    ..
    ret none
..

parseProtoDecl(p Parser*) !nt.GlobalStmt*:
    protoTk := try p.peek()
    if p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault || p.pendingExportName != "":
        try errorFatal(p, "PROTO_MODIFIER", "export_name cannot modify a prototype", "", protoTk.pos)
    ..
    p.consume()
    nameTk := try p.peek()
    try ensureTkType(p, nameTk, tkt.TkType.NAME, "expected prototype name", "expected: proto Name(method(args) ReturnType)")
    p.consume()
    isPublic := p.pendingPublic
    p.pendingPublic = false
    protoScope := try p.module.registerScope(decl.ScopeKind.Block())
    vtableType := try makeDeclarationType(p, "ptr", none)
    vtableField := try protoScope.registerDecl("vtable", decl.DeclKind.Field(name="vtable", type=vtableType))
    vtableField.declType = vtableType
    registered := try registerParsedDecl(p, nameTk.repr, decl.DeclKind.Proto(name=nameTk.repr, scope=protoScope, methods=decl.emptyDeclArray(), implements=nt.emptyNodeArray[nt.Type*]()), nameTk.pos)
    registered.declType = try makeDeclarationType(p, nameTk.repr, registered)
    registered.isPublic = isPublic
    opening := try p.peek()
    implements := nt.emptyNodeArray[nt.Type*]()
    if opening.type == tkt.TkType.NAME && opening.repr == "impl":
        p.consume()
        opening = try p.peek()
        loop opening.kwType != tkt.KwType.PAREN_OP:
            implementedType := try parseType(p)
            try implements.pushRight(ctx.alloc, implementedType)
            opening = try p.peek()
        ..
    ..
    try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected prototype method list", "expected: (")
    p.consume()

    methods := nt.emptyNodeArray[nt.ProtoMethod*]()
    methodDecls := decl.emptyDeclArray()
    loop true:
        t := try p.peek()
        if t.kwType == tkt.KwType.PAREN_CL:
            p.consume()
            break
        elif t.kwType == tkt.KwType.COMMA || t.kwType == tkt.KwType.NEWLINE:
            p.consume()
            continue
        ..
        noContext := false
        if t.kwType == tkt.KwType.NOCTX:
            noContext = true
            p.consume()
            t = try p.peek()
        ..
        if t.type != tkt.TkType.NAME:
            try nonFatalError(p, "PROTO_METHOD_NAME", "expected prototype method name", "expected: method(args) ReturnType", t.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
            continue
        ..
        try ensureTkType(p, t, tkt.TkType.NAME, "expected prototype method name", "expected: method(args) ReturnType")
        p.consume()
        header := try parseHeader(p, t.repr)
        if headerIsTemplated(header):
            try nonFatalError(p, "PROTO_GENERIC_METHOD", "prototype requirements cannot be generic", "declare a generic ordinary method on the prototype instead", t.pos)
        ..
        oldScope := p.scope
        try registerHeaderArgs(p, header, decl.ScopeKind.Method())
        protoReceiverDecl decl.Decl* = none
        protoReceiverNameIdx, receiverNameErr := p.scope.names.indexOf("this")
        if receiverNameErr.ok():
            try nonFatalError(p, "DUPLICATE_ARGUMENT", "prototype arguments cannot shadow 'this'", "rename the prototype argument", t.pos)
        else:
            protoType := registered.declType
            receiverType := try makeType(p, nt.Type.Pointer(toType=protoType))
            protoReceiverDecl = try p.scope.registerDecl("this", decl.DeclKind.Argument(name="this", type=receiverType, boundedCount=""))
        ..
        returnType := try parseType(p)
        p.scope = oldScope

        methodNameIdx, methodNameErr := protoScope.names.indexOf(t.repr)
        duplicateMethod := methodNameErr.ok()
        if duplicateMethod:
            try nonFatalError(p, "DUPLICATE_PROTO_METHOD", "prototype method name is repeated", "method names must be unique", t.pos)
        ..
        if not headerIsTemplated(header) && not duplicateMethod:
            qualifiedName := try strgs.concat(nameTk.repr, ".")
            defer qualifiedName.free()
            fullName := try strgs.concat(qualifiedName, t.repr)
            methodDecl := try protoScope.registerDecl(t.repr, decl.DeclKind.Function(name=move fullName, returnType=returnType, args=try headerDecls(header), typeParams=try headerTypeParamDecls(header)))
            methodDecl.declType = try makeFunctionDeclType(p, header, returnType, noContext)
            methodDecl.sourcePos = t.pos
            methodDecl.sourceHeader = header
            methodDecl.methodOwnerType = registered.declType
            methodDecl.receiverDecl = protoReceiverDecl
            header.decl = methodDecl
            try methodDecls.pushRight(ctx.alloc, methodDecl)
            method := try makeProtoMethod(p, nt.ProtoMethod(decl=methodDecl, header=header, returnType=returnType, noContext=noContext))
            try methods.pushRight(ctx.alloc, method)
        ..

        delimiter := try p.peek()
        if delimiter.kwType == tkt.KwType.COMMA || delimiter.kwType == tkt.KwType.NEWLINE:
            p.consume()
        elif delimiter.kwType != tkt.KwType.PAREN_CL:
            try nonFatalError(p, "PROTO_DELIMITER", "expected delimiter between prototype methods", "expected: comma, newline, or )", delimiter.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
        ..
    ..
    registered.kind = decl.DeclKind.Proto(name=nameTk.repr, scope=protoScope, methods=move methodDecls, implements=move implements)
    ret try makeGlStmt(p, nt.GlobalStmt.Proto(id=registered.id, name=nameTk.repr, scope=protoScope, implements=move implements, methods=move methods, isPublic=isPublic))
..

parseUnionDecl(p Parser*) !nt.GlobalStmt*:
    _ := try p.peek()
    p.consume()
    nameTk := try p.peek()
    try ensureTkType(p, nameTk, tkt.TkType.NAME, "expected union name", "expected: union Name(...)")
    p.consume()
    scope := try p.module.registerScope(decl.ScopeKind.Block())
    registered := try registerParsedDecl(p, nameTk.repr, decl.DeclKind.Union(name=nameTk.repr, scope=scope, variants=decl.emptyDeclArray(), implements=newImplementedTypes()), nameTk.pos)
    registered.declType = try makeDeclarationType(p, nameTk.repr, registered)
    opening := try p.peek()
    implements := nt.emptyNodeArray[nt.Type*]()
    if opening.type == tkt.TkType.NAME && opening.repr == "impl":
        p.consume()
        opening = try p.peek()
        loop opening.kwType != tkt.KwType.PAREN_OP:
            implementedType := try parseType(p)
            try implements.pushRight(ctx.alloc, implementedType)
            opening = try p.peek()
        ..
    ..
    try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected union variant list", "expected: (")
    p.consume()

    variants := nt.emptyNodeArray[nt.Header*]()
    variantDecls := decl.emptyDeclArray()
    loop true:
        t := try p.peek()
        if t.kwType == tkt.KwType.PAREN_CL:
            p.consume()
            break
        elif t.kwType == tkt.KwType.NEWLINE || t.kwType == tkt.KwType.COMMA:
            p.consume()
            continue
        ..
        if t.type != tkt.TkType.NAME:
            try nonFatalError(p, "UNION_VARIANT_NAME", "expected union variant name", "expected: Variant or Variant(fields)", t.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
            continue
        ..
        try ensureTkType(p, t, tkt.TkType.NAME, "expected union variant name", "expected: Variant or Variant(fields)")
        p.consume()
        next := try p.peek()
        header nt.Header*
        if next.kwType == tkt.KwType.PAREN_OP:
            fields := try parseTypedArgList(p)
            header = try makeHeader(p, t.repr, move fields, nt.HeaderKind.Plain())
        else:
            emptyFields := nt.emptyNodeArray[nt.Expr*]()
            header = try makeHeader(p, t.repr, move emptyFields, nt.HeaderKind.Plain())
        ..
        unionVariantNameIdx, variantNameErr := scope.names.indexOf(t.repr)
        duplicateVariant := variantNameErr.ok()
        if duplicateVariant:
            try nonFatalError(p, "DUPLICATE_UNION_VARIANT", "union variant name is repeated", "variant names must be unique", t.pos)
        else:
            try registerHeaderFields(p, header)
            variantDecl := try scope.registerDecl(t.repr, decl.DeclKind.UnionVariant(name=t.repr, fields=try headerDecls(header), unionType=registered.declType))
            variantDecl.sourcePos = t.pos
            variantDecl.declType = try makeDeclarationType(p, t.repr, variantDecl)
            header.decl = variantDecl
            try variantDecls.pushRight(ctx.alloc, variantDecl)
            try variants.pushRight(ctx.alloc, header)
        ..
        delimiter := try p.peek()
        if delimiter.kwType == tkt.KwType.COMMA || delimiter.kwType == tkt.KwType.NEWLINE:
            p.consume()
        elif delimiter.kwType != tkt.KwType.PAREN_CL:
            try nonFatalError(p, "UNION_DELIMITER", "expected delimiter between union variants", "expected: comma, newline, or )", delimiter.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
        ..
    ..
    if variants.count() == 0:
        try nonFatalError(p, "EMPTY_UNION", "union must declare at least one variant", "", nameTk.pos)
    ..
    isPublic := p.pendingPublic
    p.pendingPublic = false
    registered.isPublic = isPublic
    storedImplements := try copyImplementedTypes(implements)
    registered.kind = decl.DeclKind.Union(name=nameTk.repr, scope=scope, variants=move variantDecls, implements=move storedImplements)
    ret try makeGlStmt(p, nt.GlobalStmt.Union(id=registered.id, name=nameTk.repr, scope=scope, implements=move implements, variants=move variants, isPublic=isPublic))
..

parseEnumDecl(p Parser*) !nt.GlobalStmt*:
    _ := try p.peek()
    p.consume()
    nameTk := try p.peek()
    try ensureTkType(p, nameTk, tkt.TkType.NAME, "expected enum name", "expected: enum Name Type(...)")
    p.consume()
    backing := try parseType(p)
    opening := try p.peek()
    try ensureKwType(p, opening, tkt.KwType.PAREN_OP, "expected enum value list", "expected: (")
    scope := try p.module.registerScope(decl.ScopeKind.Block())
    registered := try registerParsedDecl(p, nameTk.repr, decl.DeclKind.Enum(name=nameTk.repr, backing=backing, scope=scope, variants=decl.emptyDeclArray()), nameTk.pos)
    registered.declType = try makeDeclarationType(p, nameTk.repr, registered)
    p.consume()

    variants := nt.emptyNodeArray[nt.Expr*]()
    variantDecls := decl.emptyDeclArray()
    loop true:
        t := try p.peek()
        if t.kwType == tkt.KwType.PAREN_CL:
            p.consume()
            break
        elif t.kwType == tkt.KwType.NEWLINE || t.kwType == tkt.KwType.COMMA:
            p.consume()
            continue
        ..
        if t.type != tkt.TkType.NAME:
            try nonFatalError(p, "ENUM_VARIANT_NAME", "expected enum variant name", "expected: <name> [= value]", t.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
            continue
        ..
        try ensureTkType(p, t, tkt.TkType.NAME, "expected enum variant name", "expected: <name> [= value]")
        p.consume()
        enumVariantNameIdx, variantNameErr := scope.names.indexOf(t.repr)
        duplicateVariant := variantNameErr.ok()
        if duplicateVariant:
            try nonFatalError(p, "DUPLICATE_ENUM_VARIANT", "enum value name is repeated", "enum value names must be unique", t.pos)
        else:
            variantDecl := try scope.registerDecl(t.repr, decl.DeclKind.EnumVariant(name=t.repr, type=registered.declType))
            variantDecl.sourcePos = t.pos
            variantDecl.declType = registered.declType
            try variantDecls.pushRight(ctx.alloc, variantDecl)
            value nt.Expr*
            assign := try p.peek()
            if assign.kwType == tkt.KwType.EQUAL:
                p.consume()
                explicitValue := try parseExpression(p, 0)
                value = try makeExpr(p, nt.Expr.VarDefAssign(type=registered.declType, name=t.repr, assignment=explicitValue, decl=variantDecl, sourcePos=t.pos))
            else:
                value = try makeExpr(p, nt.Expr.VarDef(type=registered.declType, name=t.repr, decl=variantDecl, boundedCount="", sourcePos=t.pos))
            ..
            try variants.pushRight(ctx.alloc, value)
        ..
        delimiter := try p.peek()
        if delimiter.kwType == tkt.KwType.COMMA || delimiter.kwType == tkt.KwType.NEWLINE:
            p.consume()
        elif delimiter.kwType != tkt.KwType.PAREN_CL:
            try nonFatalError(p, "ENUM_DELIMITER", "expected delimiter between enum variants", "expected: comma, newline, or )", delimiter.pos)
            try skipToListBoundary(p, tkt.KwType.PAREN_CL)
        ..
    ..
    if variants.count() == 0:
        try nonFatalError(p, "EMPTY_ENUM", "enum must declare at least one value", "", nameTk.pos)
    ..
    isPublic := p.pendingPublic
    p.pendingPublic = false
    registered.isPublic = isPublic
    registered.kind = decl.DeclKind.Enum(name=nameTk.repr, backing=backing, scope=scope, variants=move variantDecls)
    ret try makeGlStmt(p, nt.GlobalStmt.Enum(id=registered.id, name=nameTk.repr, scope=scope, backing=backing, variants=move variants, isPublic=isPublic))
..

registerParsedDecl(p Parser*, name str, kind decl.DeclKind, pos org.FilePos) !decl.Decl*:
    declNameIdx, declNameErr := p.module.names.indexOf(name)
    if declNameErr.ok():
        try errorFatal(p, "DUPLICATE_DECL", "declaration name is already registered in this module", "declaration names must be unique", pos)
    ..
    registered := try p.module.registerDecl(name, kind)
    registered.sourcePos = pos
    ret registered
..

registerHeaderArgs(p Parser*, header nt.Header*, kind decl.ScopeKind) !void:
    scope decl.Scope* = none
    if p.scope != none:
        scope = try p.scope.registerScope(kind)
    else:
        scope = try p.module.registerScope(kind)
    ..
    header.scope = scope
    p.scope = scope
    try registerHeaderTypeParams(p, header, scope)
    for i := 0 to header.fields.count():
        field := try header.fields.get(i)
        localField nt.Expr
        unsafe:
            localField = *field
        ..
        match localField as argument:
        case nt.Expr.VarDef:
            argumentNameIdx, argumentNameErr := scope.names.indexOf(argument.name)
            if argumentNameErr.ok():
                try nonFatalError(p, "DUPLICATE_ARGUMENT", "argument name is repeated in the function header", "argument names must be unique", p.currPos())
            else:
                registered := try scope.registerDecl(argument.name, decl.DeclKind.Argument(name=argument.name, type=argument.type, boundedCount=argument.boundedCount))
                registered.declType = argument.type
                registered.sourcePos = argument.sourcePos
                registeredField := try makeExpr(p, nt.Expr.VarDef(type=argument.type, name=argument.name, decl=registered, boundedCount=argument.boundedCount, sourcePos=argument.sourcePos))
                try header.fields.set(i, registeredField)
            ..
        else:
            try errorFatal(p, "INVALID_HEADER_FIELD", "function header contains a non-variable field", "expected a typed argument declaration", p.currPos())
        ..
    ..
    contextNameIdx, contextNameErr := scope.names.indexOf("ctx")
    if contextNameErr.ok():
        try nonFatalError(p, "DUPLICATE_CONTEXT_BINDING", "function arguments cannot shadow the implicit context binding 'ctx'", "rename the argument", p.currPos())
    else:
        contextType := try makeImplicitContextType(p)
        contextDecl := try scope.registerDecl("ctx", decl.DeclKind.Variable(name="ctx", type=contextType, initializer=none, isGlobal=false, isConst=false))
        contextDecl.declType = contextType
        contextDecl.isImplicitContext = true
    ..
..

makeImplicitContextType(p Parser*) !nt.Type*:
    names := nt.emptyStringArray()
    try names.pushRight(ctx.alloc, "__magma_internal_context")
    try names.pushRight(ctx.alloc, "Ctx")
    name := try makeName(p, nt.Name.Composite(names=move names))
    ret try makeType(p, nt.Type.Named(name=name, decl=none, primitive=nt.PrimitiveType.Unresolved))
..

registerHeaderFields(p Parser*, header nt.Header*) !void:
    oldScope := p.scope
    scope := try p.module.registerScope(decl.ScopeKind.Block())
    header.scope = scope
    try registerHeaderTypeParams(p, header, scope)
    for i := 0 to header.fields.count():
        field := try header.fields.get(i)
        localField nt.Expr
        unsafe:
            localField = *field
        ..
        match localField as member:
        case nt.Expr.VarDef:
            fieldNameIdx, fieldNameErr := scope.names.indexOf(member.name)
            if fieldNameErr.ok():
                try nonFatalError(p, "DUPLICATE_FIELD", "field name is repeated in the declaration", "field names must be unique", p.currPos())
            else:
                registered := try scope.registerDecl(member.name, decl.DeclKind.Field(name=member.name, type=member.type))
                registered.declType = member.type
                registered.sourcePos = member.sourcePos
                registeredField := try makeExpr(p, nt.Expr.VarDef(type=member.type, name=member.name, decl=registered, boundedCount="", sourcePos=member.sourcePos))
                try header.fields.set(i, registeredField)
            ..
        else:
            try errorFatal(p, "INVALID_HEADER_FIELD", "declaration header contains a non-variable field", "expected a typed field declaration", p.currPos())
        ..
    ..
    p.scope = oldScope
..

registerLocalDecl(p Parser*, name str, type nt.Type*, pos org.FilePos) !decl.Decl*:
    if p.scope == none:
        ret none
    ..
    localNameIdx, localNameErr := p.scope.names.indexOf(name)
    if localNameErr.ok():
        try errorFatal(p, "DUPLICATE_LOCAL", "local declaration name is already used in this scope", "local names must be unique within a scope", pos)
    ..
    registered := try p.scope.registerDecl(name, decl.DeclKind.Variable(name=name, type=type, initializer=none, isGlobal=false, isConst=false))
    registered.declType = type
    registered.sourcePos = pos
    ret registered
..

parseUseDecl(p Parser*, isPublic bool, prune bool) !void:
    usePos := p.currPos()
    if p.pendingGlobal || p.pendingConst || p.pendingNoCtx || p.pendingDestructor || p.pendingDefault || p.pendingExportName != "":
        try nonFatalError(p, "USE_MODIFIER", "only pub may modify a use directive", "", usePos)
    ..
    p.pendingPublic = false
    p.pendingExportName = ""
    p.pendingGlobal = false
    p.pendingConst = false
    p.pendingNoCtx = false
    p.pendingDestructor = false
    p.pendingDefault = false
    p.consume()

    if p.idx >= p.file.tokens.count():
        try nonFatalError(p, "USE_PATH", "expected file path after 'use'", "expected: use \"<filepath>\" [as] <alias>", usePos)
        ret
    ..
    pathTk := try p.peek()
    pathErr := ensureTkType(p, pathTk, tkt.TkType.LIT_STR, "expected file path after 'use'", "expected: use \"<filepath>\" [as] <alias>")
    if pathErr.nok():
        try nonFatalError(p, "USE_PATH", "expected file path after 'use'", "expected: use \"<filepath>\" [as] <alias>", pathTk.pos)
        try skipToLineEnd(p)
        ret
    ..
    p.consume()

    if p.idx >= p.file.tokens.count():
        try nonFatalError(p, "USE_ALIAS", "expected alias after file path in 'use' statement", "expected: <alias>", pathTk.pos)
        ret
    ..
    aliasTk := try p.peek()
    if aliasTk.kwType == tkt.KwType.AS:
        p.consume()
        if p.idx >= p.file.tokens.count():
            try nonFatalError(p, "USE_ALIAS", "expected alias after file path in 'use' statement", "expected: <alias>", aliasTk.pos)
            ret
        ..
        aliasTk = try p.peek()
    ..
    aliasErr := ensureTkType(p, aliasTk, tkt.TkType.NAME, "expected alias after file path in 'use' statement", "expected: <alias>")
    if aliasErr.nok():
        try nonFatalError(p, "USE_ALIAS", "expected alias after file path in 'use' statement", "expected: <alias>", aliasTk.pos)
        try skipToLineEnd(p)
        ret
    ..
    p.consume()

    if p.idx < p.file.tokens.count():
        end := try p.peek()
        endErr := ensureKwType(p, end, tkt.KwType.NEWLINE, "expected end of line after use declaration", "expected: newline")
        if endErr.nok():
            try nonFatalError(p, "USE_TRAILING_TOKENS", "unexpected tokens after use declaration", "use declarations must end at the newline", end.pos)
            try skipToLineEnd(p)
            ret
        ..
        p.consume()
    ..

    if prune:
        ret
    ..

    aliasIdx, aliasErr2 := p.file.importAlias.indexOf(aliasTk.repr)
    if aliasErr2.ok():
        try nonFatalError(p, "DUPLICATE_IMPORT_ALIAS", "already using a module with this alias", "cannot reuse module aliases within the same file", aliasTk.pos)
        ret
    ..

    fromDir := try path.parent(p.file.path)
    defer fromDir.free()

    absPath := try mk_abs.makeAbsolute(pathTk.repr, fromDir)
    defer absPath.free()

    jsonPath := try mk_abs.makeAbsolute("std:json", "")
    defer jsonPath.free()
    if strgs.compare(absPath, jsonPath):
        p.jsonAlias = aliasTk.repr
    ..

    existingImportCount := p.file.imports.count()

    for i := 0 to existingImportCount:
        imported := try p.file.imports.get(i)
        if strgs.compare(imported, absPath):
            try nonFatalError(p, "DUPLICATE_IMPORT", "already using this module in the file", "cannot use the same module multiple times", pathTk.pos)
            ret
        ..
    ..

    pathCopy := try strgs.copy(absPath)
    try p.file.imports.pushRight(move pathCopy)
    storedPath := try p.file.imports.get(existingImportCount)

    try p.file.importAlias.set(aliasTk.repr, try strgs.copy(storedPath))
    try p.file.explicitImportAliases.pushRight(try strgs.copy(aliasTk.repr))
    if isPublic:
        try p.file.publicImportAliases.pushRight(try strgs.copy(aliasTk.repr))
    ..

    # Reserve the path while holding the same lock used by pipeline registration.
    # This prevents parallel importers from both starting a pipeline before the
    # first pipeline has opened and registered the file.
    gl.lockFiles.lock()
    onerror gl.lockFiles.unlock()
    _, fileErr := gl.files.indexOf(absPath)
    if fileErr.ok():
        gl.lockFiles.unlock()
        ret
    ..
    try gl.files.setBorrowed(absPath, none)
    gl.lockFiles.unlock()

    # Start the imported file pipeline as soon as the complete directive is parsed.
    future := try gl.pipelineRunner(storedPath)
    gl.lockPipelines.lock()
    defer gl.lockPipelines.unlock()
    try gl.pipelines.set(storedPath, move future)
..

addImplicitCoreImport(p Parser*) !void:
    corePath := try mk_abs.makeAbsolute("std:core", "")
    defer corePath.free()

    if strgs.compare(p.file.path, corePath):
        ret
    ..

    for i := 0 to p.file.imports.count():
        imported := try p.file.imports.get(i)
        if strgs.compare(imported, corePath):
            ret
        ..
    ..

    pathCopy := try strgs.copy(corePath)
    try p.file.imports.pushRight(move pathCopy)
    storedPath := try p.file.imports.get(p.file.imports.count() - 1)

    # Reserve the path with the same lock used by explicit imports so parallel
    # parsers share one core pipeline.
    gl.lockFiles.lock()
    onerror gl.lockFiles.unlock()
    _, fileErr := gl.files.indexOf(corePath)
    if fileErr.ok():
        gl.lockFiles.unlock()
        ret
    ..
    try gl.files.setBorrowed(corePath, none)
    gl.lockFiles.unlock()

    future := try gl.pipelineRunner(storedPath)
    gl.lockPipelines.lock()
    defer gl.lockPipelines.unlock()
    try gl.pipelines.set(storedPath, move future)
..

usesImplicitContext(p Parser*) !bool:
    for i := 0 to p.file.tokens.count():
        token := try p.file.tokens.get(i)
        if token.type == tkt.TkType.NAME && token.repr == "ctx":
            ret true
        ..
    ..
    ret false
..

addImplicitContextImport(p Parser*) !void:
    contextPath := try mk_abs.makeAbsolute("std:context", "")
    defer contextPath.free()
    if strgs.compare(p.file.path, contextPath):
        ret
    ..

    aliasName := "__magma_internal_context"
    aliasIdx, aliasErr := p.file.importAlias.indexOf(aliasName)
    if aliasErr.ok():
        existingPath := try p.file.importAlias.get(aliasName)
        if not strgs.compare(existingPath, contextPath):
            throw "reserved implicit context alias conflicts with a source import"
        ..
    else:
        try p.file.importAlias.set(aliasName, try strgs.copy(contextPath))
    ..

    for i := 0 to p.file.imports.count():
        imported := try p.file.imports.get(i)
        if strgs.compare(imported, contextPath):
            ret
        ..
    ..

    pathCopy := try strgs.copy(contextPath)
    try p.file.imports.pushRight(move pathCopy)
    storedPath := try p.file.imports.get(p.file.imports.count() - 1)

    gl.lockFiles.lock()
    onerror gl.lockFiles.unlock()
    _, fileErr := gl.files.indexOf(contextPath)
    if fileErr.ok():
        gl.lockFiles.unlock()
        ret
    ..
    try gl.files.setBorrowed(contextPath, none)
    gl.lockFiles.unlock()

    future := try gl.pipelineRunner(storedPath)
    gl.lockPipelines.lock()
    defer gl.lockPipelines.unlock()
    try gl.pipelines.set(storedPath, move future)
..

pub run(f fctx.FileCtx*) !void:
    pCtx := try initCtx(f)
    p := addrof pCtx
    defer printErrors(p)

    f.astRoot = nt.Root(statements=nt.emptyNodeArray[nt.GlobalStmt*]())
    root := addrof f.astRoot

    max := f.tokens.count()
    loop p.idx < max:
        if p.pruneNext:
            try p.parsePrunedGlobal()
            p.pruneNext = false
        else:
            glStmt := try parseGlobalStmt(p)
            if glStmt != none:
                try root.statements.pushRight(ctx.alloc, glStmt)
            ..
        ..
    ..

    if p.errors.count() != 0:
        throw "parser encountered errors"
    ..

    try addImplicitCoreImport(p)
    if try usesImplicitContext(p):
        try addImplicitContextImport(p)
    ..
    isMainPackage := strgs.compare(f.path, gl.mainUniqueName)
    if isMainPackage && not gl.DLL_OUTPUT && (try hasMainEntryPoint(f)):
        if gl.naked:
            try addImplicitImport(p, "std:context_naked")
        else:
            try addImplicitImport(p, "std:context_default")
            try addImplicitImport(p, "std:error_report")
        ..
        if gl.MODDING_FEATURE && not gl.naked:
            try addImplicitImport(p, "src/modding_runtime")
        ..
        try addImplicitImport(p, "std:errors")
    ..
..

hasMainEntryPoint(file fctx.FileCtx*) !bool:
    for i := 0 to file.astRoot.statements.count():
        statement := nt.loadGlobalStatementNode(try file.astRoot.statements.get(i))
        match addrof statement as globalValue:
        case nt.GlobalStmt.Function:
            if strgs.compare(globalValue.header.name, "main"):
                ret true
            ..
        else:
            continue
        ..
    ..
    ret false
..

addImplicitImport(p Parser*, modulePath str) !void:
    absolutePath := try mk_abs.makeAbsolute(modulePath, "")
    defer absolutePath.free()
    for i := 0 to p.file.imports.count():
        existing := try p.file.imports.get(i)
        if strgs.compare(existing, absolutePath):
            ret
        ..
    ..
    ownedPath := try strgs.copy(absolutePath)
    try p.file.imports.pushRight(move ownedPath)
    storedPath := try p.file.imports.get(p.file.imports.count() - 1)
    gl.lockFiles.lock()
    onerror gl.lockFiles.unlock()
    _, fileError := gl.files.indexOf(absolutePath)
    if fileError.ok():
        gl.lockFiles.unlock()
        ret
    ..
    try gl.files.setBorrowed(absolutePath, none)
    gl.lockFiles.unlock()
    future := try gl.pipelineRunner(storedPath)
    gl.lockPipelines.lock()
    defer gl.lockPipelines.unlock()
    try gl.pipelines.set(storedPath, move future)
..

initCtx(f fctx.FileCtx*) !Parser:
    try decl.initResolver()
    module := try decl.registerModule(f.path)

    corePath := try mk_abs.makeAbsolute("std:core", "")
    if strgs.compare(f.path, corePath):
        decl.setImplicitCoreModule(module)
    ..
    corePath.free()

    f.module = module

    ret Parser(
        file=f,
        module=module,
        scope=none,
        idx=0,
        currTokIdx=0,
        currTok=mem.zeroValue[tkt.Token](),
        errors=try ls.new[comperr.CompErr](ctx.alloc, none),
        moduleSeen=false,
        pendingPublic=false,
        pendingExportName="",
        pendingGlobal=false,
        pendingConst=false,
        pendingNoCtx=false,
        pendingDestructor=false,
        pendingDefault=false,
        pruneNext=false,
        memberContinuationForbiddenDepth=0,
        jsonAlias="",
    )
..
