mod modding_catalog

# Build-time post-link catalog analysis. The analyzer is built only for
# MODDING_FEATURE outputs; it inspects the final
# executable after ThinLTO and appends the validated table without relinking.

use "llvm_tools" llvm_tools

use "std:fs" fs
use "std:process" proc
use "std:list" ls
use "std:path" path
use "std:strings" strings
use "std:builder" builder
use "shared/filectx" fctx
use "shared/node_types" nt
use "decl_resolver" dclr
use "llvm_lowering" lower
use "compiler_platform" platform

freeString(value $str) void:
    value.free()
..

appendFlags(arguments ls.List[str]*, flags str) !void:
    lines := try strings.split(flags, "\n")
    defer lines.free()
    for lineIndex := 0 to lines.count():
        line := try lines.get(lineIndex)
        normalized := try strings.trim(line)
        defer normalized.free()
        parts := try strings.split(normalized, " ")
        defer parts.free()
        for i := 0 to parts.count():
            part := try parts.get(i)
            if part.countBytes() > 0:
                try arguments.pushRight(try strings.copy(part))
            ..
        ..
    ..
..

buildAnalyzer(sourcePath str, outputPath str) !void:
    source := try fs.readFile("src/modding_catalog.cpp")
    defer source.free()
    try fs.writeFile(sourcePath, source)
    llvmConfig := try llvm_tools.executable("llvm-config")
    defer llvmConfig.free()
    cxxFlags := try proc.capture(llvmConfig, []str("--cxxflags"))
    defer cxxFlags.free()
    linkFlags := try proc.capture(llvmConfig, []str("--ldflags", "--libs", "all", "--system-libs"))
    defer linkFlags.free()

    arguments := try ls.new[str](ctx.alloc, freeString)
    defer arguments.free()
    try appendFlags(addrof arguments, cxxFlags)
    try appendFlags(addrof arguments, linkFlags)
    try arguments.pushRight(try strings.copy(sourcePath))
    try arguments.pushRight(try strings.copy("-o"))
    try arguments.pushRight(try strings.copy(outputPath))
    clang := try llvm_tools.executable("clang++")
    defer clang.free()
    code := try proc.exec(clang, arguments.view())
    if code != 0:
        throw "failed to build the mod catalog analyzer"
    ..
..

appendTypeDescription(out builder.Builder*, type nt.Type*) !void:
    if type == none:
        try out.appendBorrowed("<unknown>")
        ret
    ..
    match type as value:
    case nt.Type.Named:
        if value.name == none:
            try out.appendBorrowed("<unresolved>")
        else:
            match nt.loadNameNode(value.name) as name:
            case nt.Name.Simple:
                try out.appendCopy(name.name)
            case nt.Name.Composite:
                for i := 0 to name.names.count():
                    if i != 0:
                        try out.appendBorrowed(".")
                    ..
                    try out.appendCopy(try name.names.get(i))
                ..
            ..
        ..
    case nt.Type.Pointer:
        try appendTypeDescription(out, value.toType)
        try out.appendBorrowed("*")
    case nt.Type.Slice:
        try appendTypeDescription(out, value.ofType)
        try out.appendBorrowed("[]")
    case nt.Type.Owned:
        try out.appendBorrowed("$")
        try appendTypeDescription(out, value.ofType)
    case nt.Type.Throwing:
        try out.appendBorrowed("!")
        try appendTypeDescription(out, value.ofType)
    case nt.Type.Templated:
        try appendTypeDescription(out, value.owner)
        try out.appendBorrowed("[")
        for i := 0 to value.args.count():
            if i != 0:
                try out.appendBorrowed(", ")
            ..
            try appendTypeDescription(out, try value.args.get(i))
        ..
        try out.appendBorrowed("]")
    case nt.Type.Function:
        if value.noContext:
            try out.appendBorrowed("noctx ")
        ..
        try out.appendBorrowed("fn(")
        for i := 0 to value.args.count():
            if i != 0:
                try out.appendBorrowed(", ")
            ..
            try appendTypeDescription(out, try value.args.get(i))
        ..
        try out.appendBorrowed(") -> ")
        try appendTypeDescription(out, value.returnType)
    case nt.Type.CompilerKnown:
        try out.appendBorrowed("compiler_known(")
        try out.appendCopy(value.name)
        try out.appendBorrowed(")")
    case nt.Type.IntAny:
        try out.appendBorrowed("intAny")
    case nt.Type.FloatAny:
        try out.appendBorrowed("floatAny")
    case nt.Type.Void:
        try out.appendBorrowed("void")
    ..
..

appendArgumentDescription(out builder.Builder*, argument dclr.Decl*, first bool) !void:
    match argument.kind as kind:
    case dclr.DeclKind.Argument:
        if not first:
            try out.appendBorrowed(", ")
        ..
        try out.appendCopy(kind.name)
        try out.appendBorrowed(": ")
        try appendTypeDescription(out, kind.type)
        ret
    else:
        throw "function signature contains a non-argument declaration"
    ..
..

appendFunctionDescription(out builder.Builder*, declaration dclr.Decl*, returnType nt.Type*, noContext bool) !void:
    if declaration == none:
        throw "catalog signature has no declaration"
    ..
    if noContext:
        try out.appendBorrowed("noctx fn(")
    else:
        try out.appendBorrowed("fn(ctx: ptr")
    ..
    argumentWritten := not noContext
    if declaration.receiverDecl != none:
        receiverType := declaration.receiverDecl.declType
        if argumentWritten:
            try out.appendBorrowed(", ")
        else:
            try out.appendBorrowed("this: ")
        ..
        if argumentWritten:
            try out.appendBorrowed("this: ")
        ..
        try appendTypeDescription(out, receiverType)
        argumentWritten = true
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Function:
        for i := 0 to kind.args.count():
            argument := try kind.args.get(i)
            try appendArgumentDescription(out, argument, not argumentWritten)
            argumentWritten = true
        ..
    else:
        throw "catalog signature does not belong to a function"
    ..
    try out.appendBorrowed(") -> ")
    try appendTypeDescription(out, returnType)
..

appendHeaderArguments(out builder.Builder*, header nt.Header*) !void:
    for i := 0 to header.fields.count():
        if i != 0:
            try out.appendBorrowed(", ")
        ..
        expression := nt.loadExpressionNode(try header.fields.get(i))
        match addrof expression as argument:
        case nt.Expr.VarDef:
            try out.appendCopy(argument.name)
            try out.appendBorrowed(": ")
            try appendTypeDescription(out, argument.type)
        else:
            throw "specialized function header contains a non-argument"
        ..
    ..
..

appendSpecializationDescription(out builder.Builder*, specialization nt.Specialization*) !void:
    concreteType := nt.loadTypeNode(specialization.concreteType)
    match addrof concreteType as signature:
    case nt.Type.Function:
        if signature.noContext:
            try out.appendBorrowed("noctx fn(")
        else:
            try out.appendBorrowed("fn(ctx: ptr")
        ..
        argumentWritten := not signature.noContext
        if specialization.template.receiverDecl != none:
            if argumentWritten:
                try out.appendBorrowed(", ")
            else:
                try out.appendBorrowed("this: ")
            ..
            if argumentWritten:
                try out.appendBorrowed("this: ")
            ..
            # Generic owner arguments are erased in the receiver's physical
            # calling convention; it is always the lowered pointer parameter.
            try out.appendBorrowed("ptr")
            argumentWritten = true
        ..
        if specialization.concreteHeader != none:
            if specialization.concreteHeader.fields.count() != 0 && argumentWritten:
                try out.appendBorrowed(", ")
            ..
            try appendHeaderArguments(out, specialization.concreteHeader)
        ..
        try out.appendBorrowed(") -> ")
        try appendTypeDescription(out, signature.returnType)
    else:
        throw "function specialization has a non-function signature"
    ..
..

appendSignatureLine(out builder.Builder*, symbol str, signature str) !void:
    try out.appendCopy(symbol)
    try out.appendBorrowed("\t")
    try out.appendCopy(signature)
    try out.appendBorrowed("\n")
..

writeSignatures(files fctx.FileArray, signaturePath str) !void:
    output := try builder.new()
    defer output.free()
    try output.appendBorrowed("MGMODABI1\n")

    for fileIndex := 0 to files.count():
        file := try files.get(fileIndex)
        for statementIndex := 0 to file.astRoot.statements.count():
            statement := nt.loadGlobalStatementNode(try file.astRoot.statements.get(statementIndex))
            match addrof statement as value:
            case nt.GlobalStmt.Function:
                match value.header.kind as headerKind:
                case nt.HeaderKind.Plain:
                    declaration := value.header.decl
                    symbol str
                    if declaration.exportName == "":
                        symbol = try lower.symbolName(declaration)
                    else:
                        symbol = try strings.copy(declaration.exportName)
                    ..
                    defer symbol.free()
                    signature := try builder.new()
                    defer signature.free()
                    try appendFunctionDescription(addrof signature, declaration, value.retType, value.noContext)
                    signatureText := try signature.build()
                    defer signatureText.free()
                    try appendSignatureLine(addrof output, symbol, signatureText)
                case nt.HeaderKind.Templated:
                    continue
                ..
            case nt.GlobalStmt.Method:
                method := nt.loadGlobalStatementNode(value.methodBody)
                match addrof method as methodValue:
                case nt.GlobalStmt.Function:
                    match methodValue.header.kind as methodHeaderKind:
                    case nt.HeaderKind.Plain:
                        declaration := methodValue.header.decl
                        symbol str
                        if declaration.exportName == "":
                            symbol = try lower.symbolName(declaration)
                        else:
                            symbol = try strings.copy(declaration.exportName)
                        ..
                        defer symbol.free()
                        signature := try builder.new()
                        defer signature.free()
                        try appendFunctionDescription(addrof signature, declaration, methodValue.retType, methodValue.noContext)
                        signatureText := try signature.build()
                        defer signatureText.free()
                        try appendSignatureLine(addrof output, symbol, signatureText)
                    case nt.HeaderKind.Templated:
                        continue
                    ..
                else:
                    throw "method catalog declaration is not a function"
                ..
            else:
                continue
            ..
        ..

        for specializationIndex := 0 to file.specializations.count():
            specialization := try file.specializations.get(specializationIndex)
            if not specialization.isFunction:
                continue
            ..
            symbol := try lower.specializationSymbol(specialization.template, specialization.typeArgs)
            defer symbol.free()
            signature := try builder.new()
            defer signature.free()
            try appendSpecializationDescription(addrof signature, specialization)
            signatureText := try signature.build()
            defer signatureText.free()
            try appendSignatureLine(addrof output, symbol, signatureText)
        ..

    ..
    try output.appendBorrowed("main\tfn(argc: i32, argv: ptr) -> i32\n")
    try output.appendBorrowed("wmain\tfn(argc: i32, argv: ptr) -> i32\n")
    content := try output.build()
    defer content.free()
    try fs.writeFile(signaturePath, content)
..

pub finalize(executable str, cacheRoot str, targetTriple str, files fctx.FileArray) !void:
    signaturePath := try path.join([]str(cacheRoot, "modding-signatures.tsv"))
    defer signaturePath.free()
    try writeSignatures(files, signaturePath)

    sourcePath := try path.join([]str(cacheRoot, "modding-catalog.cpp"))
    defer sourcePath.free()
    analyzerPath := try path.join([]str(cacheRoot, "modding-catalog-analyzer-v5"))
    defer analyzerPath.free()

    _, analyzerError := fs.metadata(analyzerPath)
    if analyzerError.nok():
        try buildAnalyzer(sourcePath, analyzerPath)
    ..

    code := try proc.exec(analyzerPath, []str(executable, targetTriple, signaturePath))
    if code != 0:
        throw "failed to analyze executable function entries for modding"
    ..
..

pub validateTarget(enabled bool, targetTriple str) !void:
    if enabled:
        parts := try strings.split(targetTriple, "-")
        defer parts.free()
        architecture := try parts.get(0)
        isX64 := strings.compare(architecture, "x86_64") || strings.compare(architecture, "amd64")
        if not isX64 || (not platform.isWindows() && not platform.matches("linux")):
            throw "runtime mods currently support x86-64 Linux and Windows targets"
        ..
    ..
..
