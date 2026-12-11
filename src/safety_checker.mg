mod safety_checker
# Path-sensitive ownership checking over the linked, typed AST. The first
# traversal records the destructor-bearing types; the second analyzes checked
# function bodies. No semantic name resolution is repeated here.
# @author codex (GPT6 Luna)

use "std:errors" errs
use "std:list" ls
use "std:strings" strgs
use "std:future" fut
use "std:executor" executor
use "std:adaptive_spinlock" adsl
use "std:time" time
use "std:cast" cast
use "std:builder" builder

use "shared/filectx" fctx
use "shared/node_types" nt
use "shared/global" gl
use "shared/comperr" comperr
use "shared/origin" org
use "shared/token_types" tkt
use "decl_resolver" dclr
use "helper/logger" log

pub enum OwnerState u8(
    LIVE,
    CONSUMED,
    MAYBE_CONSUMED,
    BORROWED,
)

OwnerFact(
    declaration dclr.Decl*
    state OwnerState
    conditional bool
    condition dclr.Decl*
)

OwnerFactArray(
    data OwnerFact*
    length u64
    capacity u64
)

DeferAction(
    expression nt.Expr*
    body nt.Stmt*
    conditional bool
    scope u64
)

ErrorAction(
    expression nt.Expr*
    body nt.Stmt*
    conditional bool
    scope u64
)

Flow(
    facts OwnerFactArray
    booleanFacts nt.NodeArray[BooleanPathFact]
    aggregateFacts nt.NodeArray[AggregateFieldFact]
    borrowOrigins nt.NodeArray[BorrowOriginFact]
    deferred nt.NodeArray[DeferAction]
    onErrors nt.NodeArray[ErrorAction]
    provenance nt.NodeArray[PointerFact]
    terminated bool
)

enum SafetyPathKind u8(
    FIELD,
    POINTER_FIELD,
    INDEX_WILDCARD,
    OPAQUE,
)

# Immutable field path segment. Nodes are shared by flow facts and summaries.
SafetyPathNode(
    parent SafetyPathNode*
    field dclr.Decl*
    kind SafetyPathKind
)

global safetyPathArena nt.NodeArray[SafetyPathNode*]
global safetyPathLockStorage adsl.AdaptiveSpinLock

SafetyFileResult(
    diagnostics ls.List[comperr.CompErr]
    hasErrors bool
)

BooleanPathFact(
    declaration dclr.Decl*
    value bool
)

AggregateFieldFact(
    root dclr.Decl*
    path SafetyPathNode*
    state OwnerState
)

BorrowOriginFact(
    root dclr.Decl*
    field dclr.Decl*
    backing dclr.Decl*
    uncertain bool
)

enum PointerOriginKind u8(
    UNKNOWN,
    FORWARDED_UNKNOWN,
    LOCAL,
    PARAMETER,
    ADDRESS_PARAMETER,
    STATIC,
    ALLOCATION,
    EXTERNAL,
    NULL_POINTER,
)

PointerOrigin(
    kind PointerOriginKind
    source dclr.Decl*
    path SafetyPathNode*
    stackSlice bool
    uncertain bool
    nullOrigin bool
)

ReturnedParameterPath(
    parameter dclr.Decl*
    path SafetyPathNode*
)

PointerFact(
    destination dclr.Decl*
    path SafetyPathNode*
    source dclr.Decl*
    stackSlice bool
    uncertain bool
    origins nt.NodeArray[PointerOrigin]
)

PointerSummary(
    function dclr.Decl*
    analyzedHeader nt.Header*
    typeArgs nt.NodeArray[nt.Type*]
    returnedParameter dclr.Decl*
    returnedParameters nt.NodeArray[dclr.Decl*]
    returnedParameterPaths nt.NodeArray[ReturnedParameterPath]
    storedPointers nt.NodeArray[PointerStoreFact]
    stackSource dclr.Decl*
    returnsStackStorage bool
    returnsGlobalStorage bool
    returnsAllocation bool
    returnsExternalStorage bool
    returnsNull bool
    returnsForwardedUnknown bool
    ambiguous bool
    unknownOrigin bool
)

PointerSummaryWork(
    file fctx.FileCtx*
    function dclr.Decl*
    header nt.Header*
    body nt.Stmt*
    specialized bool
    typeArgs nt.NodeArray[nt.Type*]
    dependencies nt.NodeArray[dclr.Decl*]
)

PointerStoreFact(
    parameter dclr.Decl*
    path SafetyPathNode*
    origins nt.NodeArray[PointerOrigin]
)

OwnershipSummary(
    function dclr.Decl*
    consumedParameters nt.NodeArray[dclr.Decl*]
    borrowedStores nt.NodeArray[BorrowedStore]
    returnedBorrowFields nt.NodeArray[BorrowedReturnFact]
    escapingParameters nt.NodeArray[dclr.Decl*]
    unknownEffectParameters nt.NodeArray[dclr.Decl*]
    mutatedParameters nt.NodeArray[dclr.Decl*]
    mutatesGlobal bool
    effectCallSites nt.NodeArray[PointerEffectCallSite]
    conditionalDepth u64
)

OwnershipSummaryLookupEntry(
    function dclr.Decl*
    summaryIndex u64
)

OwnershipSummaryLookup(
    entries OwnershipSummaryLookupEntry*
    capacity u64
)

PointerEffectCallSite(
    callee dclr.Decl*
    expression nt.Expr*
)

enum InlineLLVMOriginKind u8(
    UNKNOWN,
    NO_ESCAPE,
    ALIAS_ARGUMENT,
    DERIVED_ARGUMENT,
)

callKindMayHaveEffects(kind nt.CallKind) bool:
    if kind == nt.CallKind.StructConstructor || kind == nt.CallKind.UnionConstructor:
        ret false
    ..
    if kind == nt.CallKind.ProtoImpl || kind == nt.CallKind.ProtoImplBorrow || kind == nt.CallKind.ProtoView || kind == nt.CallKind.ProtoViewBorrow:
        ret false
    ..
    ret true
..

InlineLLVMOriginEffect(
    kind InlineLLVMOriginKind
    argumentIndex u64
)

BorrowedStore(
    aggregate dclr.Decl*
    field dclr.Decl*
    parameter dclr.Decl*
)

BorrowedReturnFact(
    field dclr.Decl*
    parameter dclr.Decl*
)

BoundContext(
    parent BoundContext*
    predicates nt.NodeArray[nt.Expr*]
    pointers nt.NodeArray[nt.Expr*]
    extents nt.NodeArray[nt.Expr*]
    loopIndex dclr.Decl*
    loopBound nt.Expr*
    loopInitialZero bool
    loopFactsValid bool
)

Analyzer(
    file fctx.FileCtx*
    files fctx.FileArray
    currentHeader nt.Header*
    borrowTransferRoot dclr.Decl*
    borrowTransferAnalyzed bool
    destructible dclr.DeclArray
    destructorMethods dclr.DeclArray
    pointerSummaries nt.NodeArray[PointerSummary]
    ownershipSummaries nt.NodeArray[OwnershipSummary]
    ownershipSummaryLookup OwnershipSummaryLookup
    diagnostics ls.List[comperr.CompErr]
    hasErrors bool
    scope u64
    returnOwned bool
    genericSpecialization bool
    strictChecking bool
    boundedContext BoundContext*
    pointerSummaryChanged bool
    currentPointerSummary dclr.Decl*
    currentPointerSummaryDependencies nt.NodeArray[dclr.Decl*]
)

SafetyFileWork(
    shared Analyzer*
    file fctx.FileCtx*
    result SafetyFileResult*
)

ownershipSummaryHash(function dclr.Decl*) u64:
    address := cast.ptou(function)
    address = address ^ (address >> 33)
    address = address * 0xff51afd7ed558ccd
    address = address ^ (address >> 33)
    ret address
..

buildOwnershipSummaryLookup(summaries nt.NodeArray[OwnershipSummary]) !OwnershipSummaryLookup:
    capacity := summaries.count() * 2 + 1
    if capacity == 1:
        ret OwnershipSummaryLookup(entries=none, capacity=0)
    ..
    entries := try ctx.alloc.allocT[OwnershipSummaryLookupEntry](capacity)
    for i := 0 to capacity:
        entries[i] = OwnershipSummaryLookupEntry(function=none, summaryIndex=0)
    ..
    for summaryIndex := 0 to summaries.count():
        summary := try summaries.get(summaryIndex)
        if summary.function == none:
            continue
        ..
        slot := ownershipSummaryHash(summary.function) % capacity
        unsafe:
            loop entries[slot].function != none && entries[slot].function != summary.function:
                slot = (slot + 1) % capacity
            ..
            if entries[slot].function == none:
                entries[slot] = OwnershipSummaryLookupEntry(function=summary.function, summaryIndex=summaryIndex)
            ..
        ..
    ..
    ret OwnershipSummaryLookup(entries=entries, capacity=capacity)
..

ownershipSummaryIndex(a Analyzer*, function dclr.Decl*, index u64*) bool:
    if function == none || a.ownershipSummaryLookup.entries == none:
        ret false
    ..
    slot := ownershipSummaryHash(function) % a.ownershipSummaryLookup.capacity
    probes u64 = 0
    unsafe:
        loop probes < a.ownershipSummaryLookup.capacity:
            entry := a.ownershipSummaryLookup.entries[slot]
            if entry.function == none:
                ret false
            ..
            if entry.function == function:
                *index = entry.summaryIndex
                ret true
            ..
            slot = (slot + 1) % a.ownershipSummaryLookup.capacity
            probes = probes + 1
        ..
    ..
    ret false
..

emptyFacts() OwnerFactArray:
    ret OwnerFactArray(data=none, length=0, capacity=0)
..

newSafetyPath(parent SafetyPathNode*, kind SafetyPathKind, field dclr.Decl*) !$SafetyPathNode*:
    node SafetyPathNode* = try ctx.alloc.allocT[SafetyPathNode](1)
    node.parent = parent
    node.field = field
    node.kind = kind
    safetyPathLockStorage.lock()
    defer safetyPathLockStorage.unlock()
    try safetyPathArena.pushRight(ctx.alloc, node)
    ret node
..

freeSafetyPathArenaNodes() void:
    for i := 0 to safetyPathArena.length:
        node SafetyPathNode*
        unsafe: node = safetyPathArena.data[i] ..
        ctx.alloc.free(node)
    ..
    if safetyPathArena.data != none: ctx.alloc.free(safetyPathArena.data) ..
    safetyPathArena = nt.emptyNodeArray[SafetyPathNode*]()
..

opaqueSafetyPath() !$SafetyPathNode*:
    ret try newSafetyPath(none, SafetyPathKind.OPAQUE, none)
..

sameSafetyPath(left SafetyPathNode*, right SafetyPathNode*) bool:
    if left == right: ret true ..
    loop left != none && right != none:
        if left.kind != right.kind || left.field != right.field:
            ret false
        ..
        left = left.parent
        right = right.parent
    ..
    ret left == none && right == none
..

safetyPathWithin(candidate SafetyPathNode*, prefix SafetyPathNode*) bool:
    candidateLength u64 = 0
    prefixLength u64 = 0
    current := candidate
    loop current != none:
        candidateLength = candidateLength + 1
        current = current.parent
    ..
    current = prefix
    loop current != none:
        prefixLength = prefixLength + 1
        current = current.parent
    ..
    if prefixLength > candidateLength: ret false ..
    steps := candidateLength - prefixLength
    loop steps > 0:
        candidate = candidate.parent
        steps = steps - 1
    ..
    ret sameSafetyPath(candidate, prefix)
..

safetyPathFieldName(field dclr.Decl*) str:
    if field == none: ret "" ..
    match field.kind as kind:
    case dclr.DeclKind.Field: ret kind.name
    else: ret ""
    ..
..

safetyPathTextLength(path SafetyPathNode*) u64:
    length u64 = 0
    loop path != none:
        if path.kind == SafetyPathKind.FIELD:
            length = length + safetyPathFieldName(path.field).countBytes()
            if path.parent != none: length = length + 1 ..
        elif path.kind == SafetyPathKind.POINTER_FIELD:
            length = length + safetyPathFieldName(path.field).countBytes() + 2
        elif path.kind == SafetyPathKind.INDEX_WILDCARD:
            length = length + 3
        elif path.kind == SafetyPathKind.OPAQUE:
            length = length + 1
        ..
        path = path.parent
    ..
    ret length
..

safetyPathHasWildcard(path SafetyPathNode*) bool:
    loop path != none:
        if path.kind == SafetyPathKind.INDEX_WILDCARD: ret true ..
        path = path.parent
    ..
    ret false
..

joinSafetyPaths(base SafetyPathNode*, relative SafetyPathNode*) !$SafetyPathNode*:
    if (base != none && base.kind == SafetyPathKind.OPAQUE) || (relative != none && relative.kind == SafetyPathKind.OPAQUE):
        ret try opaqueSafetyPath()
    ..
    if safetyPathHasWildcard(base):
        ret try newSafetyPath(none, SafetyPathKind.INDEX_WILDCARD, none)
    ..
    if base == none: ret relative ..
    if relative == none: ret base ..
    joined := try joinSafetyPaths(base, relative.parent)
    ret try newSafetyPath(joined, relative.kind, relative.field)
..

findAggregateFact(flow Flow*, root dclr.Decl*, path SafetyPathNode*, index u64*) !bool:
    for i := 0 to flow.aggregateFacts.count():
        fact := try flow.aggregateFacts.get(i)
        if fact.root == root && sameSafetyPath(fact.path, path):
            unsafe: *index = i ..
            ret true
        ..
    ..
    ret false
..

findBorrowOrigin(flow Flow*, root dclr.Decl*, field dclr.Decl*, index u64*) !bool:
    for i := 0 to flow.borrowOrigins.count():
        fact := try flow.borrowOrigins.get(i)
        if fact.root == root && fact.field == field:
            unsafe: *index = i ..
            ret true
        ..
    ..
    ret false
..

setBorrowOrigin(flow Flow*, root dclr.Decl*, field dclr.Decl*, backing dclr.Decl*, uncertain bool) !void:
    index u64
    fact := BorrowOriginFact(root=root, field=field, backing=backing, uncertain=uncertain)
    if try findBorrowOrigin(flow, root, field, addrof index):
        try flow.borrowOrigins.set(index, fact)
    else:
        try flow.borrowOrigins.pushRight(ctx.alloc, fact)
    ..
..

recordBorrowOrigin(flow Flow*, destination dclr.Decl*, field dclr.Decl*, value nt.Expr*) !void:
    if destination == none || field == none:
        ret
    ..
    source := placeRoot(value)
    match value as moved:
    case nt.Expr.Move: source = placeRoot(moved.operand)
    else: source = source
    ..
    sourceField := borrowedField(value)
    match value as moved:
    case nt.Expr.Move: sourceField = borrowedField(moved.operand)
    else: sourceField = sourceField
    ..
    if source != none && sourceField != none:
        index u64
        if try findBorrowOrigin(flow, source, sourceField, addrof index):
            sourceFact := try flow.borrowOrigins.get(index)
            try setBorrowOrigin(flow, destination, field, sourceFact.backing, sourceFact.uncertain)
            ret
        ..
    ..
    staticValue := false
    match value as staticExpression:
    case nt.Expr.Literal: staticValue = true
    case nt.Expr.Zero: staticValue = true
    else: staticValue = false
    ..
    try setBorrowOrigin(flow, destination, field, source, source == none && not staticValue)
..

calledFunction(expression nt.Expr*) dclr.Decl*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Try: ret calledFunction(value.call)
    case nt.Expr.DirectCall: ret value.decl
    case nt.Expr.TemplatedDirectCall: ret value.decl
    case nt.Expr.IndirectCall: ret value.target
    case nt.Expr.TemplatedIndirectCall: ret value.target
    else: ret none
    ..
..

callArgument(expression nt.Expr*, index u64) !nt.Expr*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Try: ret try callArgument(value.call, index)
    case nt.Expr.DirectCall:
        if index < value.args.count(): ret try value.args.get(index) ..
    case nt.Expr.TemplatedDirectCall:
        if index < value.args.count(): ret try value.args.get(index) ..
    case nt.Expr.IndirectCall:
        if index < value.args.count(): ret try value.args.get(index) ..
    case nt.Expr.TemplatedIndirectCall:
        if index < value.args.count(): ret try value.args.get(index) ..
    else:
        ret none
    ..
    ret none
..

callArguments(expression nt.Expr*) nt.NodeArray[nt.Expr*]:
    if expression == none: ret nt.emptyExpressionArray() ..
    match expression as value:
    case nt.Expr.DirectCall: ret value.args
    case nt.Expr.TemplatedDirectCall: ret value.args
    case nt.Expr.IndirectCall: ret value.args
    case nt.Expr.TemplatedIndirectCall: ret value.args
    case nt.Expr.Try: ret callArguments(value.call)
    else: ret nt.emptyExpressionArray()
    ..
..

callTypeArguments(expression nt.Expr*) nt.NodeArray[nt.Type*]:
    if expression == none: ret nt.emptyTypeArray() ..
    match expression as value:
    case nt.Expr.DirectCall: ret nt.emptyTypeArray()
    case nt.Expr.TemplatedDirectCall: ret value.typeArgs
    case nt.Expr.IndirectCall: ret value.typeArgs
    case nt.Expr.TemplatedIndirectCall: ret value.typeArgs
    case nt.Expr.Try: ret callTypeArguments(value.call)
    else: ret nt.emptyTypeArray()
    ..
..

recordBorrowedCallResult(a Analyzer*, flow Flow*, destination dclr.Decl*, expression nt.Expr*) !void:
    if not gl.SAFETY_FEATURES_ENABLED || destination == none:
        ret
    ..
    function := calledFunction(expression)
    if function == none || function.sourceHeader == none:
        ret
    ..
    for i := 0 to a.ownershipSummaries.count():
        summary := try a.ownershipSummaries.get(i)
        if summary.function == function:
            for j := 0 to summary.returnedBorrowFields.count():
                returned := try summary.returnedBorrowFields.get(j)
                for parameterIndex := 0 to function.sourceHeader.fields.count():
                    match try function.sourceHeader.fields.get(parameterIndex) as formal:
                    case nt.Expr.VarDef:
                        if formal.decl == returned.parameter:
                            actual := try callArgument(expression, parameterIndex)
                            backing := placeRoot(actual)
                            match actual as moved:
                            case nt.Expr.Move: backing = placeRoot(moved.operand)
                            else: backing = backing
                            ..
                            try setBorrowOrigin(flow, destination, returned.field, backing, backing == none)
                            fieldPath := try newSafetyPath(none, SafetyPathKind.FIELD, returned.field)
                            try setAggregateFact(flow, destination, fieldPath, OwnerState.BORROWED)
                        ..
                    else:
                        continue
                    ..
                ..
            ..
        ..
    ..
..

borrowedField(expression nt.Expr*) dclr.Decl*:
    if expression == none: ret none ..
    match expression as member:
    case nt.Expr.MemberAccess:
        match member.member as field:
        case nt.Expr.Named: ret field.decl
        else: ret none
        ..
    else: ret none
    ..
..

isCurrentParameter(a Analyzer*, declaration dclr.Decl*) !bool:
    if a.currentHeader == none || declaration == none:
        ret false
    ..
    for i := 0 to a.currentHeader.fields.count():
        match try a.currentHeader.fields.get(i) as formal:
        case nt.Expr.VarDef:
            if formal.decl == declaration: ret true ..
        else:
            continue
        ..
    ..
    ret false
..

returnBorrowSummaryCovers(a Analyzer*, flow Flow*, root dclr.Decl*) !bool:
    if a.currentHeader == none || a.currentHeader.decl == none:
        ret false
    ..
    borrowedCount u64 = 0
    originCount u64 = 0
    for i := 0 to flow.aggregateFacts.count():
        fact := try flow.aggregateFacts.get(i)
        if fact.root == root && fact.state == OwnerState.BORROWED:
            borrowedCount = borrowedCount + 1
        ..
    ..
    for i := 0 to flow.borrowOrigins.count():
        origin := try flow.borrowOrigins.get(i)
        if origin.root == root: originCount = originCount + 1 ..
    ..
    if borrowedCount == 0 || borrowedCount != originCount:
        ret false
    ..
    for i := 0 to flow.borrowOrigins.count():
        origin := try flow.borrowOrigins.get(i)
        if origin.root == root:
            if origin.uncertain:
                ret false
            ..
            if origin.backing == none || isGlobalStorage(origin.backing):
                continue
            ..
            if not (try isCurrentParameter(a, origin.backing)):
                ret false
            ..
            found := false
            for j := 0 to a.ownershipSummaries.count():
                summary := try a.ownershipSummaries.get(j)
                if summary.function == a.currentHeader.decl:
                    for k := 0 to summary.returnedBorrowFields.count():
                        returned := try summary.returnedBorrowFields.get(k)
                        if returned.field == origin.field && returned.parameter == origin.backing:
                            found = true
                        ..
                    ..
                ..
            ..
            if not found: ret false ..
        ..
    ..
    ret true
..

setAggregateFact(flow Flow*, root dclr.Decl*, path SafetyPathNode*, state OwnerState) !void:
    index u64
    if try findAggregateFact(flow, root, path, addrof index):
        fact := try flow.aggregateFacts.get(index)
        fact.state = state
        try flow.aggregateFacts.set(index, fact)
    else:
        try flow.aggregateFacts.pushRight(ctx.alloc, AggregateFieldFact(root=root, path=path, state=state))
    ..
..

aggregatePath(expression nt.Expr*) !$SafetyPathNode*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Named:
        ret none
    case nt.Expr.MemberAccess:
        ownerType := expressionType(value.owner)
        match ownerType as ownerKind:
        case nt.Type.Pointer:
            ret try opaqueSafetyPath()
        else:
            ownerPath := try aggregatePath(value.owner)
            if ownerPath != none && ownerPath.kind == SafetyPathKind.OPAQUE: ret ownerPath ..
            match value.member as member:
            case nt.Expr.Named:
                if member.decl == none: ret try opaqueSafetyPath() ..
                ret try newSafetyPath(ownerPath, SafetyPathKind.FIELD, member.decl)
            else:
                ret none
            ..
        ..
    else:
        ret none
    ..
..

pointerPlacePath(expression nt.Expr*) !$SafetyPathNode*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Named: ret none
    case nt.Expr.MemberAccess:
        prefix := try pointerPlacePath(value.owner)
        if prefix != none && prefix.kind == SafetyPathKind.OPAQUE:
            ret prefix
        ..
        match value.member as member:
        case nt.Expr.Named:
            if member.decl == none: ret try opaqueSafetyPath() ..
            ownerType := expressionType(value.owner)
            if ownerType == none: ret try opaqueSafetyPath() ..
            match ownerType as ownerKind:
            case nt.Type.Pointer:
                ret try newSafetyPath(prefix, SafetyPathKind.POINTER_FIELD, member.decl)
            else:
                ret try newSafetyPath(prefix, SafetyPathKind.FIELD, member.decl)
            ..
        else:
            ret try opaqueSafetyPath()
        ..
    case nt.Expr.Subscript:
        prefix := try pointerPlacePath(value.owner)
        if prefix != none && prefix.kind == SafetyPathKind.OPAQUE: ret prefix ..
        ret try newSafetyPath(prefix, SafetyPathKind.INDEX_WILDCARD, none)
    case nt.Expr.Move: ret try pointerPlacePath(value.operand)
    else: ret try opaqueSafetyPath()
    ..
..

aggregateDeclaration(value nt.Type*, depth u64) dclr.Decl*:
    if value == none || depth > 32: ret none ..
    match value as kind:
    case nt.Type.Named: ret kind.decl
    case nt.Type.Owned: ret aggregateDeclaration(kind.ofType, depth + 1)
    case nt.Type.Throwing: ret aggregateDeclaration(kind.ofType, depth + 1)
    else: ret none
    ..
..

collectAggregateFields(a Analyzer*, flow Flow*, root dclr.Decl*, value nt.Type*, prefix SafetyPathNode*, state OwnerState, depth u64) !void:
    if depth > 24:
        ret
    ..
    declaration := aggregateDeclaration(value, 0)
    if declaration == none:
        ret
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        for i := 0 to kind.fields.count():
            field := try kind.fields.get(i)
            match field.kind as fieldKind:
            case dclr.DeclKind.Field:
                path := try newSafetyPath(prefix, SafetyPathKind.FIELD, field)
                if trackedType(a, fieldKind.type, 0):
                    try setAggregateFact(flow, root, path, state)
                ..
                try collectAggregateFields(a, flow, root, fieldKind.type, path, state, depth + 1)
            else:
                ret
            ..
        ..
    case dclr.DeclKind.Alias:
        try collectAggregateFields(a, flow, root, kind.target, prefix, state, depth + 1)
    else:
        ret
    ..
..

aggregatePathState(flow Flow*, root dclr.Decl*, path SafetyPathNode*) !OwnerState:
    current := path
    loop current != none:
        index u64
        if try findAggregateFact(flow, root, current, addrof index):
            fact := try flow.aggregateFacts.get(index)
            if fact.state == OwnerState.CONSUMED || fact.state == OwnerState.MAYBE_CONSUMED || fact.state == OwnerState.BORROWED:
                ret fact.state
            ..
        ..
        current = current.parent
    ..
    if path == none:
        ret try aggregateRootState(flow, root)
    ..
    ret OwnerState.LIVE
..

hasAggregatePath(flow Flow*, root dclr.Decl*, path SafetyPathNode*) !bool:
    for i := 0 to flow.aggregateFacts.count():
        fact := try flow.aggregateFacts.get(i)
        if fact.root == root:
            if safetyPathWithin(fact.path, path): ret true ..
        ..
    ..
    ret false
..

aggregateRootState(flow Flow*, root dclr.Decl*) !OwnerState:
    sawField := false
    sawLive := false
    sawBorrowed := false
    sawMaybe := false
    for i := 0 to flow.aggregateFacts.count():
        fact := try flow.aggregateFacts.get(i)
        if fact.root == root:
            sawField = true
            if fact.state == OwnerState.LIVE: sawLive = true ..
            if fact.state == OwnerState.BORROWED: sawBorrowed = true ..
            if fact.state == OwnerState.MAYBE_CONSUMED: sawMaybe = true ..
        ..
    ..
    if not sawField: ret OwnerState.CONSUMED ..
    if sawMaybe: ret OwnerState.MAYBE_CONSUMED ..
    if sawBorrowed: ret OwnerState.BORROWED ..
    if sawLive: ret OwnerState.LIVE ..
    ret OwnerState.CONSUMED
..

setAggregateSubtree(flow Flow*, root dclr.Decl*, path SafetyPathNode*, state OwnerState) !void:
    if not gl.SAFETY_FEATURES_ENABLED:
        ret
    ..
    for i := 0 to flow.aggregateFacts.count():
        fact := try flow.aggregateFacts.get(i)
        if fact.root == root && safetyPathWithin(fact.path, path):
            fact.state = state
            try flow.aggregateFacts.set(i, fact)
        ..
    ..
..

removeAggregateFact(flow Flow*, index u64) !void:
    if index + 1 < flow.aggregateFacts.count():
        for i := index to flow.aggregateFacts.count() - 1:
            try flow.aggregateFacts.set(i, try flow.aggregateFacts.get(i + 1))
        ..
    ..
    flow.aggregateFacts.length = flow.aggregateFacts.length - 1
..

OwnerFactArray.get(index u64) !OwnerFact:
    if index >= this.length:
        throw "ownership fact index out of bounds"
    ..
    unsafe: ret this.data[index] ..
..

OwnerFactArray.set(index u64, fact OwnerFact) !void:
    if index >= this.length:
        throw "ownership fact index out of bounds"
    ..
    unsafe: this.data[index] = fact ..
..

OwnerFactArray.remove(index u64) !void:
    if index >= this.length:
        ret
    ..
    if index + 1 < this.length:
        for i := index to this.length - 1:
            next := try this.get(i + 1)
            try this.set(i, next)
        ..
    ..
    this.length = this.length - 1
..

OwnerFactArray.push(fact OwnerFact) !void:
    if this.length == this.capacity:
        nextCapacity u64 = 8
        if this.capacity != 0: nextCapacity = this.capacity * 2 ..
        if this.data == none:
            this.data = try ctx.alloc.allocT[OwnerFact](nextCapacity)
        else:
            this.data = try ctx.alloc.reallocT[OwnerFact](this.data, nextCapacity)
        ..
        this.capacity = nextCapacity
    ..
    unsafe: this.data[this.length] = fact ..
    this.length = this.length + 1
..

cloneFlow(input Flow) !Flow:
    output := Flow(facts=emptyFacts(), booleanFacts=nt.emptyNodeArray[BooleanPathFact](), aggregateFacts=nt.emptyNodeArray[AggregateFieldFact](), borrowOrigins=nt.emptyNodeArray[BorrowOriginFact](), deferred=nt.emptyNodeArray[DeferAction](), onErrors=nt.emptyNodeArray[ErrorAction](), provenance=nt.emptyNodeArray[PointerFact](), terminated=input.terminated)
    onerror freeFlow(addrof output)
    for i := 0 to input.facts.length:
        try output.facts.push(try input.facts.get(i))
    ..
    for i := 0 to input.booleanFacts.count():
        try output.booleanFacts.pushRight(ctx.alloc, try input.booleanFacts.get(i))
    ..
    for i := 0 to input.deferred.count():
        try output.deferred.pushRight(ctx.alloc, try input.deferred.get(i))
    ..
    for i := 0 to input.aggregateFacts.count():
        fact := try input.aggregateFacts.get(i)
        try output.aggregateFacts.pushRight(ctx.alloc, fact)
    ..
    for i := 0 to input.borrowOrigins.count():
        try output.borrowOrigins.pushRight(ctx.alloc, try input.borrowOrigins.get(i))
    ..
    for i := 0 to input.onErrors.count():
        try output.onErrors.pushRight(ctx.alloc, try input.onErrors.get(i))
    ..
    for i := 0 to input.provenance.count():
        fact := try input.provenance.get(i)
        fact.origins = try clonePointerOrigins(fact.origins)
        onerror freePointerOrigins(addrof fact.origins)
        try output.provenance.pushRight(ctx.alloc, fact)
        fact.origins = nt.emptyNodeArray[PointerOrigin]()
    ..
    ret output
..

freePointerFacts(facts nt.NodeArray[PointerFact]*) void:
    for i := 0 to facts.count():
        fact PointerFact
        unsafe: fact = facts.data[i] ..
        freePointerOrigins(addrof fact.origins)
    ..
    if facts.data != none: ctx.alloc.free(facts.data) ..
    unsafe: *facts = nt.emptyNodeArray[PointerFact]() ..
..

freeFlow(flow Flow*) void:
    if flow.facts.data != none: ctx.alloc.free(flow.facts.data) ..
    if flow.booleanFacts.data != none: ctx.alloc.free(flow.booleanFacts.data) ..
    if flow.aggregateFacts.data != none: ctx.alloc.free(flow.aggregateFacts.data) ..
    if flow.borrowOrigins.data != none: ctx.alloc.free(flow.borrowOrigins.data) ..
    if flow.deferred.data != none: ctx.alloc.free(flow.deferred.data) ..
    if flow.onErrors.data != none: ctx.alloc.free(flow.onErrors.data) ..
    freePointerFacts(addrof flow.provenance)
    flow.facts = emptyFacts()
    flow.booleanFacts = nt.emptyNodeArray[BooleanPathFact]()
    flow.aggregateFacts = nt.emptyNodeArray[AggregateFieldFact]()
    flow.borrowOrigins = nt.emptyNodeArray[BorrowOriginFact]()
    flow.deferred = nt.emptyNodeArray[DeferAction]()
    flow.onErrors = nt.emptyNodeArray[ErrorAction]()
..

replaceFlow(target Flow*, source Flow*) void:
    previous Flow
    unsafe:
        previous = *target
        *target = move *source
        *source = newPointerSummaryFlow()
    ..
    freeFlow(addrof previous)
..

cloneFlowFromPointer(input Flow*) !Flow:
    unsafe:
        ret try cloneFlow(*input)
    ..
..

findFact(flow Flow*, declaration dclr.Decl*, index u64*) bool:
    for i := 0 to flow.facts.length:
        fact OwnerFact
        unsafe: fact = flow.facts.data[i] ..
        if fact.declaration == declaration:
            unsafe: *index = i ..
            ret true
        ..
    ..
    ret false
..

pathCondition(flow Flow*, declaration dclr.Decl*) !i8:
    for i := 0 to flow.booleanFacts.count():
        fact := try flow.booleanFacts.get(i)
        if fact.declaration == declaration:
            if fact.value: ret 1 ..
            ret 0
        ..
    ..
    ret -1
..

setPathCondition(flow Flow*, declaration dclr.Decl*, value bool) !void:
    if declaration == none:
        ret
    ..
    for i := 0 to flow.booleanFacts.count():
        fact := try flow.booleanFacts.get(i)
        if fact.declaration == declaration:
            fact.value = value
            try flow.booleanFacts.set(i, fact)
            ret
        ..
    ..
    try flow.booleanFacts.pushRight(ctx.alloc, BooleanPathFact(declaration=declaration, value=value))
..

constrainPath(flow Flow*, expression nt.Expr*, expected bool) !void:
    if not gl.SAFETY_FEATURES_ENABLED:
        ret
    ..
    match expression as value:
    case nt.Expr.Named:
        try setPathCondition(flow, value.decl, expected)
    case nt.Expr.Unary:
        if value.op == tkt.KwType.NOT: try constrainPath(flow, value.operand, not expected) ..
    case nt.Expr.Binary:
        if value.op == tkt.KwType.ANDAND && expected:
            try constrainPath(flow, value.left, true)
            try constrainPath(flow, value.right, true)
        elif value.op == tkt.KwType.OROR && not expected:
            try constrainPath(flow, value.left, false)
            try constrainPath(flow, value.right, false)
        elif value.op == tkt.KwType.CMP_EQ || value.op == tkt.KwType.CMP_NEQ:
            literal nt.Expr*
            named nt.Expr*
            match value.left as left:
            case nt.Expr.Literal:
                literal = value.left
                named = value.right
            else:
                literal = value.right
                named = value.left
            ..
            match literal as literalValue:
            case nt.Expr.Literal:
                match literalValue.literal as boolLiteral:
                case nt.Literal.Boolean:
                    isEquality := value.op == tkt.KwType.CMP_EQ
                    try constrainPath(flow, named, expected == (boolLiteral.value == isEquality))
                else:
                    ret
                ..
            else:
                ret
            ..
        ..
    else:
        ret
    ..
..

knownPathCondition(flow Flow*, expression nt.Expr*) !i8:
    if not gl.SAFETY_FEATURES_ENABLED:
        ret -1
    ..
    match expression as value:
    case nt.Expr.Literal:
        match value.literal as literalValue:
        case nt.Literal.Boolean:
            if literalValue.value: ret 1 ..
            ret 0
        else:
            ret -1
        ..
    case nt.Expr.Named:
        ret try pathCondition(flow, value.decl)
    case nt.Expr.Unary:
        if value.op == tkt.KwType.NOT:
            known := try knownPathCondition(flow, value.operand)
            if known == 0: ret 1 ..
            if known == 1: ret 0 ..
        ..
        ret -1
    case nt.Expr.Binary:
        if value.op == tkt.KwType.ANDAND:
            left := try knownPathCondition(flow, value.left)
            right := try knownPathCondition(flow, value.right)
            if left == 0 || right == 0: ret 0 ..
            if left == 1 && right == 1: ret 1 ..
        elif value.op == tkt.KwType.OROR:
            left := try knownPathCondition(flow, value.left)
            right := try knownPathCondition(flow, value.right)
            if left == 1 || right == 1: ret 1 ..
            if left == 0 && right == 0: ret 0 ..
        elif value.op == tkt.KwType.CMP_EQ || value.op == tkt.KwType.CMP_NEQ:
            literal nt.Expr*
            named nt.Expr*
            match value.left as left:
            case nt.Expr.Literal:
                literal = value.left
                named = value.right
            else:
                literal = value.right
                named = value.left
            ..
            match literal as literalValue:
            case nt.Expr.Literal:
                match literalValue.literal as boolLiteral:
                case nt.Literal.Boolean:
                    namedValue := try knownPathCondition(flow, named)
                    if namedValue >= 0:
                        result := namedValue == 1
                        if value.op == tkt.KwType.CMP_NEQ: result = not result ..
                        if result: ret 1 ..
                        ret 0
                    ..
                else:
                    ret -1
                ..
            else:
                ret -1
            ..
        ..
        ret -1
    else:
        ret -1
    ..
..

invalidatePathCondition(flow Flow*, declaration dclr.Decl*) !void:
    if declaration == none:
        ret
    ..
    index := flow.booleanFacts.count()
    loop index > 0:
        index = index - 1
        if (try flow.booleanFacts.get(index)).declaration == declaration:
            try removeBooleanPathFact(flow, index)
        ..
    ..
..

clearPathConditions(flow Flow*) !void:
    index := flow.booleanFacts.count()
    loop index > 0:
        index = index - 1
        try removeBooleanPathFact(flow, index)
    ..
..

retainCommonPathConditions(target Flow*, other Flow*) !void:
    index := target.booleanFacts.count()
    loop index > 0:
        index = index - 1
        fact := try target.booleanFacts.get(index)
        found := false
        for i := 0 to other.booleanFacts.count():
            candidate := try other.booleanFacts.get(i)
            if candidate.declaration == fact.declaration && candidate.value == fact.value:
                found = true
                break
            ..
        ..
        if not found: try removeBooleanPathFact(target, index) ..
    ..
..

removeBooleanPathFact(flow Flow*, index u64) !void:
    if index + 1 < flow.booleanFacts.count():
        for i := index to flow.booleanFacts.count() - 1:
            try flow.booleanFacts.set(i, try flow.booleanFacts.get(i + 1))
        ..
    ..
    flow.booleanFacts.length = flow.booleanFacts.length - 1
..

findPointerFact(flow Flow*, declaration dclr.Decl*, path SafetyPathNode*, index u64*) bool:
    for i := 0 to flow.provenance.count():
        fact PointerFact
        unsafe: fact = flow.provenance.data[i] ..
        if fact.destination == declaration && sameSafetyPath(fact.path, path):
            unsafe: *index = i ..
            ret true
        ..
    ..
    ret false
..

pointerReceiverStorageOrigins(a Analyzer*, flow Flow*, receiver nt.Expr*) !$nt.NodeArray[PointerOrigin]:
    if receiver == none:
        ret nt.emptyNodeArray[PointerOrigin]()
    ..
    if pointerOrSlice(expressionType(receiver)):
        ret try pointerOrigins(a, flow, receiver, 1)
    ..
    origins := nt.emptyNodeArray[PointerOrigin]()
    root := placeRoot(receiver)
    if root == none:
        ret origins
    ..
    path := try pointerPlacePath(receiver)
    if isGlobalStorage(root):
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.STATIC, source=root, path=path, stackSlice=false, uncertain=false, nullOrigin=false))
    elif try localStorage(root):
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.LOCAL, source=root, path=path, stackSlice=false, uncertain=false, nullOrigin=false))
    elif callerPointerParameter(root):
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=root, path=path, stackSlice=false, uncertain=true, nullOrigin=false))
    ..
    ret origins
..

samePointerOrigin(left PointerOrigin, right PointerOrigin) bool:
    ret left.kind == right.kind && left.source == right.source && sameSafetyPath(left.path, right.path) && left.stackSlice == right.stackSlice && left.uncertain == right.uncertain && left.nullOrigin == right.nullOrigin
..

sameDeclArrayInOrder(left nt.NodeArray[dclr.Decl*], right nt.NodeArray[dclr.Decl*]) !bool:
    if left.count() != right.count(): ret false ..
    for i := 0 to left.count():
        if try left.get(i) != try right.get(i): ret false ..
    ..
    ret true
..

sameReturnedParameterPathsInOrder(left nt.NodeArray[ReturnedParameterPath], right nt.NodeArray[ReturnedParameterPath]) !bool:
    if left.count() != right.count(): ret false ..
    for i := 0 to left.count():
        leftPath := try left.get(i)
        rightPath := try right.get(i)
        if leftPath.parameter != rightPath.parameter || not sameSafetyPath(leftPath.path, rightPath.path): ret false ..
    ..
    ret true
..

samePointerStoresInOrder(left nt.NodeArray[PointerStoreFact], right nt.NodeArray[PointerStoreFact]) !bool:
    if left.count() != right.count(): ret false ..
    for i := 0 to left.count():
        leftStore := try left.get(i)
        rightStore := try right.get(i)
        if leftStore.parameter != rightStore.parameter || not sameSafetyPath(leftStore.path, rightStore.path) || leftStore.origins.count() != rightStore.origins.count():
            ret false
        ..
        for originIndex := 0 to leftStore.origins.count():
            if not samePointerOrigin(try leftStore.origins.get(originIndex), try rightStore.origins.get(originIndex)): ret false ..
        ..
    ..
    ret true
..

classifyPointerOrigin(origin PointerOrigin*) !void:
    if origin.kind == PointerOriginKind.FORWARDED_UNKNOWN || origin.kind == PointerOriginKind.ALLOCATION || origin.kind == PointerOriginKind.EXTERNAL || origin.kind == PointerOriginKind.PARAMETER || origin.kind == PointerOriginKind.ADDRESS_PARAMETER:
        ret
    ..
    if origin.uncertain:
        origin.kind = PointerOriginKind.UNKNOWN
    elif origin.nullOrigin:
        origin.kind = PointerOriginKind.NULL_POINTER
    elif origin.stackSlice || (origin.source != none && (try localStorage(origin.source))):
        origin.kind = PointerOriginKind.LOCAL
    elif origin.source != none && callerPointerParameter(origin.source):
        origin.kind = PointerOriginKind.PARAMETER
    elif origin.source == none || isGlobalStorage(origin.source):
        origin.kind = PointerOriginKind.STATIC
    else:
        origin.kind = PointerOriginKind.UNKNOWN
        origin.uncertain = true
    ..
..

addPointerOrigin(origins nt.NodeArray[PointerOrigin]*, origin PointerOrigin) !void:
    try classifyPointerOrigin(addrof origin)
    for i := 0 to origins.count():
        if samePointerOrigin(try origins.get(i), origin):
            ret
        ..
    ..
    if origins.count() >= 32 && origin.kind != PointerOriginKind.LOCAL:
        widened := PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false)
        for i := 0 to origins.count():
            if samePointerOrigin(try origins.get(i), widened):
                ret
            ..
        ..
        try origins.pushRight(ctx.alloc, widened)
        ret
    ..
    try origins.pushRight(ctx.alloc, origin)
..

clonePointerOrigins(origins nt.NodeArray[PointerOrigin]) !$nt.NodeArray[PointerOrigin]:
    output := nt.emptyNodeArray[PointerOrigin]()
    onerror freePointerOrigins(addrof output)
    for i := 0 to origins.count():
        try output.pushRight(ctx.alloc, try origins.get(i))
    ..
    ret output
..

freePointerOrigins(origins nt.NodeArray[PointerOrigin]*) void:
    if origins.data != none: ctx.alloc.free(origins.data) ..
    unsafe: *origins = nt.emptyNodeArray[PointerOrigin]() ..
..

unionPointerOrigins(target nt.NodeArray[PointerOrigin]*, other nt.NodeArray[PointerOrigin]) !void:
    for i := 0 to other.count():
        try addPointerOrigin(target, try other.get(i))
    ..
..

setPointerFact(flow Flow*, destination dclr.Decl*, path SafetyPathNode*, source dclr.Decl*, stackSlice bool, uncertain bool) !void:
    if destination == none:
        ret
    ..
    index u64
    origins := nt.emptyNodeArray[PointerOrigin]()
    defer freePointerOrigins(addrof origins)
    origin := PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=source, path=none, stackSlice=stackSlice, uncertain=uncertain, nullOrigin=source == none && not uncertain && not stackSlice)
    try classifyPointerOrigin(addrof origin)
    try origins.pushRight(ctx.alloc, origin)
    fact := PointerFact(destination=destination, path=path, source=source, stackSlice=stackSlice, uncertain=uncertain, origins=origins)
    if findPointerFact(flow, destination, path, addrof index):
        previous := try flow.provenance.get(index)
        try flow.provenance.set(index, fact)
        freePointerOrigins(addrof previous.origins)
    else:
        try flow.provenance.pushRight(ctx.alloc, fact)
    ..
    origins = nt.emptyNodeArray[PointerOrigin]()
..

setPointerOrigins(flow Flow*, destination dclr.Decl*, path SafetyPathNode*, origins nt.NodeArray[PointerOrigin]) !void:
    if destination == none:
        ret
    ..
    index u64
    storedOrigins := try clonePointerOrigins(origins)
    defer freePointerOrigins(addrof storedOrigins)
    for i := 0 to storedOrigins.count():
        origin := try storedOrigins.get(i)
        try classifyPointerOrigin(addrof origin)
        try storedOrigins.set(i, origin)
    ..
    source dclr.Decl* = none
    stackSlice := false
    uncertain := false
    if storedOrigins.count() == 1:
        first := try storedOrigins.get(0)
        source = first.source
        stackSlice = first.stackSlice
        uncertain = first.uncertain
    else:
        uncertain = true
        for i := 0 to storedOrigins.count():
            item := try storedOrigins.get(i)
            if item.stackSlice: stackSlice = true ..
        ..
    ..
    fact := PointerFact(destination=destination, path=path, source=source, stackSlice=stackSlice, uncertain=uncertain, origins=storedOrigins)
    if findPointerFact(flow, destination, path, addrof index):
        previous := try flow.provenance.get(index)
        try flow.provenance.set(index, fact)
        freePointerOrigins(addrof previous.origins)
    else:
        try flow.provenance.pushRight(ctx.alloc, fact)
    ..
    storedOrigins = nt.emptyNodeArray[PointerOrigin]()
..

pointerOrigins(a Analyzer*, flow Flow*, expression nt.Expr*, depth u64) !$nt.NodeArray[PointerOrigin]:
    origins := nt.emptyNodeArray[PointerOrigin]()
    if expression == none || depth > 48:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ret origins
    ..
    match expression as value:
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.None:
            if pointerOrSlice(expressionType(expression)):
                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=false, nullOrigin=true))
            ..
        else:
            if pointerOrSlice(expressionType(expression)):
                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
            ..
        ..
    case nt.Expr.Array:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=true, uncertain=false, nullOrigin=false))
    case nt.Expr.Move:
        origins = try pointerOrigins(a, flow, value.operand, depth + 1)
    case nt.Expr.Try:
        origins = try pointerOrigins(a, flow, value.call, depth + 1)
    case nt.Expr.Named:
        if value.decl != none:
            index u64
            if findPointerFact(flow, value.decl, none, addrof index):
                origins = try clonePointerOrigins((try flow.provenance.get(index)).origins)
            elif pointerValueType(expressionType(expression)):
                if globalArrayStorage(value.decl):
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=value.decl, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
                elif try currentHeaderParameter(a, value.decl):
                    # A pointer formal, including the separately registered
                    # method receiver, denotes caller supplied storage. Keep
                    # that symbolic origin in summaries for call-site
                    # substitution instead of collapsing it to UNKNOWN.
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=value.decl, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
                else:
                    match value.decl.kind as declarationKind:
                    case dclr.DeclKind.Argument:
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=value.decl, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
                    else:
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                    ..
                ..
            ..
        ..
    case nt.Expr.Unary:
        if value.op == tkt.KwType.ADDROF || value.op == tkt.KwType.AMPERSAND:
            match value.operand as addressed:
            case nt.Expr.Named:
                if addressed.decl != none:
                    stack := false
                    match addressed.decl.kind as declarationKind:
                    case dclr.DeclKind.Argument:
                        stack = pointerValueType(addressed.decl.declType)
                    else:
                        stack = false
                    ..
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=addressed.decl, path=none, stackSlice=stack, uncertain=false, nullOrigin=false))
                ..
            case nt.Expr.MemberAccess:
                if pointerValueType(expressionType(addressed.owner)):
                    origins = try pointerOrigins(a, flow, addressed.owner, depth + 1)
                else:
                    root := placeRoot(addressed.owner)
                    if root != none:
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=root, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
                    ..
                ..
            case nt.Expr.Subscript:
                if pointerOrSlice(expressionType(addressed.owner)):
                    origins = try pointerOrigins(a, flow, addressed.owner, depth + 1)
                else:
                    root := placeRoot(addressed.owner)
                    if root != none:
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=root, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
                    ..
                ..
            else:
                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
            ..
        elif pointerValueType(expressionType(expression)):
            origins = try pointerOrigins(a, flow, value.operand, depth + 1)
        ..
    case nt.Expr.MemberAccess:
        if pointerValueType(expressionType(expression)):
            root := placeRoot(expression)
            fieldPath := try pointerPlacePath(expression)
            index u64
            if root != none && (fieldPath == none || fieldPath.kind != SafetyPathKind.OPAQUE) && findPointerFact(flow, root, fieldPath, addrof index):
                origins = try clonePointerOrigins((try flow.provenance.get(index)).origins)
            elif root != none && (fieldPath == none || fieldPath.kind != SafetyPathKind.OPAQUE):
                match root.kind as rootKind:
                case dclr.DeclKind.Argument:
                    # A pointer argument may point to an aggregate whose field
                    # contains a pointer. Preserve the receiver-relative field
                    # path; call substitution can resolve it from caller facts.
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=root, path=fieldPath, stackSlice=false, uncertain=true, nullOrigin=false))
                else:
                    # Follow only symbolic formal origins through local
                    # aliases. This covers narrowed match bindings and other
                    # receiver aliases without treating arbitrary local
                    # pointers as caller-backed storage.
                    ownerOrigins := try pointerOrigins(a, flow, value.owner, depth + 1)
                    defer freePointerOrigins(addrof ownerOrigins)
                    for ownerIndex := 0 to ownerOrigins.count():
                        ownerOrigin := try ownerOrigins.get(ownerIndex)
                        if ownerOrigin.kind == PointerOriginKind.PARAMETER && (try currentHeaderParameter(a, ownerOrigin.source)):
                            fullPath := try joinSafetyPaths(ownerOrigin.path, fieldPath)
                            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=ownerOrigin.source, path=move fullPath, stackSlice=false, uncertain=true, nullOrigin=false))
                        ..
                    ..
                    if origins.count() == 0:
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                    ..
                ..
            else:
                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
            ..
        ..
    case nt.Expr.Subscript:
        if pointerValueType(expressionType(expression)):
            root := placeRoot(expression)
            fieldPath := try pointerPlacePath(expression)
            index u64
            if root != none && findPointerFact(flow, root, fieldPath, addrof index):
                origins = try clonePointerOrigins((try flow.provenance.get(index)).origins)
            else:
                ownerOrigins := try pointerOrigins(a, flow, value.owner, depth + 1)
                defer freePointerOrigins(addrof ownerOrigins)
                for i := 0 to ownerOrigins.count():
                    ownerOrigin := try ownerOrigins.get(i)
                    if ownerOrigin.kind == PointerOriginKind.PARAMETER:
                        path := try newSafetyPath(ownerOrigin.path, SafetyPathKind.INDEX_WILDCARD, none)
                        origin := PointerOrigin(kind=PointerOriginKind.PARAMETER, source=ownerOrigin.source, path=path, stackSlice=false, uncertain=ownerOrigin.uncertain, nullOrigin=false)
                        try addPointerOrigin(addrof origins, origin)
                    ..
                ..
                if origins.count() == 0:
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                ..
            ..
        ..
    case nt.Expr.InlineLLVM:
        if pointerValueType(expressionType(expression)):
            if gl.SAFETY_FEATURES_ENABLED && value.operation == "inttoptr" && value.args.count() == 1:
                origins = try addressOrigins(a, flow, try value.args.get(0), depth + 1)
                if origins.count() == 0:
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                ..
            else:
                effect := try inlineLLVMOriginEffect(value.operation, value.type, value.args)
                if effect.kind == InlineLLVMOriginKind.ALIAS_ARGUMENT || effect.kind == InlineLLVMOriginKind.DERIVED_ARGUMENT:
                    origins = try pointerOrigins(a, flow, try value.args.get(effect.argumentIndex), depth + 1)
                else:
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                ..
            ..
        ..
    case nt.Expr.Binary:
        if pointerOrSlice(expressionType(expression)):
            if pointerOrSlice(expressionType(value.left)):
                origins = try pointerOrigins(a, flow, value.left, depth + 1)
            ..
            if pointerOrSlice(expressionType(value.right)):
                right := try pointerOrigins(a, flow, value.right, depth + 1)
                defer freePointerOrigins(addrof right)
                try unionPointerOrigins(addrof origins, right)
            ..
            if origins.count() == 0:
                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
            ..
        ..
    case nt.Expr.DirectCall:
        if value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor:
            origins = try pointerConstructorOrigins(a, flow, value.decl, value.args, depth + 1)
        else:
            origins = try pointerCallOrigins(a, flow, value.decl, value.args, none, nt.emptyTypeArray(), depth + 1)
        ..
    case nt.Expr.TemplatedDirectCall:
        if value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor:
            origins = try pointerConstructorOrigins(a, flow, value.decl, value.args, depth + 1)
        else:
            origins = try pointerCallOrigins(a, flow, value.decl, value.args, none, value.typeArgs, depth + 1)
        ..
    case nt.Expr.InferredStructConstructor:
        origins = try pointerConstructorOrigins(a, flow, value.decl, value.args, depth + 1)
    case nt.Expr.IndirectCall:
        if value.callKind == nt.CallKind.ProtoImplBorrow:
            origins = try pointerProtoImplementationBorrowOrigins(a, flow, callReceiver(value.owner), depth + 1)
        elif value.callKind == nt.CallKind.ProtoViewBorrow:
            origins = try pointerPrototypeViewOrigins(a, flow, callReceiver(value.owner), depth + 1)
        else:
            origins = try pointerCallOrigins(a, flow, value.target, value.args, callReceiver(value.owner), value.typeArgs, depth + 1)
        ..
    case nt.Expr.TemplatedIndirectCall:
        if value.callKind == nt.CallKind.ProtoImplBorrow:
            origins = try pointerProtoImplementationBorrowOrigins(a, flow, callReceiver(value.owner), depth + 1)
        elif value.callKind == nt.CallKind.ProtoViewBorrow:
            origins = try pointerPrototypeViewOrigins(a, flow, callReceiver(value.owner), depth + 1)
        else:
            origins = try pointerCallOrigins(a, flow, value.target, value.args, callReceiver(value.owner), value.typeArgs, depth + 1)
        ..
    else:
        if pointerOrSlice(expressionType(expression)):
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ..
    ..
    ret origins
..

integerAddressType(value nt.Type*, depth u64) bool:
    if value == none || depth > 32:
        ret false
    ..
    match value as kind:
    case nt.Type.Throwing: ret integerAddressType(kind.ofType, depth + 1)
    case nt.Type.Owned: ret integerAddressType(kind.ofType, depth + 1)
    case nt.Type.Named:
        if kind.primitive == nt.PrimitiveType.I8 || kind.primitive == nt.PrimitiveType.I16 || kind.primitive == nt.PrimitiveType.I32 || kind.primitive == nt.PrimitiveType.I64 || kind.primitive == nt.PrimitiveType.I128 || kind.primitive == nt.PrimitiveType.U8 || kind.primitive == nt.PrimitiveType.U16 || kind.primitive == nt.PrimitiveType.U32 || kind.primitive == nt.PrimitiveType.U64 || kind.primitive == nt.PrimitiveType.U128:
            ret true
        ..
        if kind.decl != none:
            match kind.decl.kind as declarationKind:
            case dclr.DeclKind.Alias: ret integerAddressType(declarationKind.target, depth + 1)
            else: ret false
            ..
        ..
        ret false
    else:
        ret false
    ..
..

addressOrigins(a Analyzer*, flow Flow*, expression nt.Expr*, depth u64) !$nt.NodeArray[PointerOrigin]:
    origins := nt.emptyNodeArray[PointerOrigin]()
    if expression == none || depth > 48:
        ret origins
    ..
    match expression as value:
    case nt.Expr.Move:
        origins = try addressOrigins(a, flow, value.operand, depth + 1)
    case nt.Expr.Named:
        if value.decl != none:
            index u64
            if findPointerFact(flow, value.decl, none, addrof index):
                origins = try clonePointerOrigins((try flow.provenance.get(index)).origins)
            elif integerAddressType(expressionType(expression), 0) && try isCurrentParameter(a, value.decl):
                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.ADDRESS_PARAMETER, source=value.decl, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
            ..
        ..
    case nt.Expr.NumberCast:
        origins = try addressOrigins(a, flow, value.operand, depth + 1)
    case nt.Expr.InlineLLVM:
        if value.operation == "ptrtoint" && value.args.count() == 1:
            origins = try pointerOrigins(a, flow, try value.args.get(0), depth + 1)
        ..
    case nt.Expr.Binary:
        # Integer address arithmetic preserves the address source. The result
        # can still be out of bounds; this fact is only about provenance and
        # lifetime, not dereference validity.
        left := try addressOrigins(a, flow, value.left, depth + 1)
        defer freePointerOrigins(addrof left)
        right := try addressOrigins(a, flow, value.right, depth + 1)
        defer freePointerOrigins(addrof right)
        try unionPointerOrigins(addrof origins, left)
        try unionPointerOrigins(addrof origins, right)
    case nt.Expr.DirectCall:
        origins = try pointerCallOrigins(a, flow, value.decl, value.args, none, nt.emptyTypeArray(), depth + 1)
    case nt.Expr.TemplatedDirectCall:
        origins = try pointerCallOrigins(a, flow, value.decl, value.args, none, value.typeArgs, depth + 1)
    case nt.Expr.IndirectCall:
        origins = try pointerCallOrigins(a, flow, value.target, value.args, callReceiver(expression), value.typeArgs, depth + 1)
    case nt.Expr.TemplatedIndirectCall:
        origins = try pointerCallOrigins(a, flow, value.target, value.args, callReceiver(expression), value.typeArgs, depth + 1)
    else:
        ret origins
    ..
    ret origins
..

pointerConstructorOrigins(a Analyzer*, flow Flow*, declaration dclr.Decl*, arguments nt.NodeArray[nt.Expr*], depth u64) !$nt.NodeArray[PointerOrigin]:
    origins := nt.emptyNodeArray[PointerOrigin]()
    if declaration == none || depth > 48:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ret origins
    ..
    fields dclr.DeclArray
    match declaration.kind as kind:
    case dclr.DeclKind.Struct: fields = kind.fields
    case dclr.DeclKind.UnionVariant: fields = kind.fields
    else:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ret origins
    ..
    for i := 0 to arguments.count():
        argument := try arguments.get(i)
        fieldIndex := i
        match argument as named:
        case nt.Expr.Assign:
            if named.hasResolvedFieldIndex:
                fieldIndex = named.resolvedFieldIndex
            else:
                continue
            ..
        else:
            fieldIndex = i
        ..
        if fieldIndex >= fields.count():
            continue
        ..
        field := try fields.get(fieldIndex)
        match field.kind as fieldKind:
        case dclr.DeclKind.Field:
            if pointerOrSlice(fieldKind.type):
                value := argument
                match argument as named:
                case nt.Expr.Assign: value = named.expr
                else: value = argument
                ..
                fieldOrigins := try pointerOrigins(a, flow, value, depth + 1)
                defer freePointerOrigins(addrof fieldOrigins)
                try unionPointerOrigins(addrof origins, fieldOrigins)
            ..
        else:
            continue
        ..
    ..
    if origins.count() == 0:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
    ..
    ret origins
..

pointerPrototypeViewOrigins(a Analyzer*, flow Flow*, receiver nt.Expr*, depth u64) !$nt.NodeArray[PointerOrigin]:
    if pointerValueType(expressionType(receiver)):
        ret try pointerOrigins(a, flow, receiver, depth)
    ..
    root := placeRoot(receiver)
    origins := nt.emptyNodeArray[PointerOrigin]()
    if root != none && (try localStorage(root)):
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.LOCAL, source=root, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
    ..
    ret origins
..

pointerProtoImplementationBorrowOrigins(a Analyzer*, flow Flow*, receiver nt.Expr*, depth u64) !$nt.NodeArray[PointerOrigin]:
    origins := try pointerOrigins(a, flow, receiver, depth)
    if origins.count() == 0 && isOwned(expressionType(receiver)):
        freePointerOrigins(addrof origins)
        origins = try pointerPrototypeViewOrigins(a, flow, receiver, depth)
    ..
    ret origins
..

localStorage(declaration dclr.Decl*) !bool:
    if declaration == none: ret false ..
    match declaration.kind as kind:
    case dclr.DeclKind.Variable:
        if kind.isGlobal || declaration.owner.scope == 0: ret false ..
        scope := try declaration.module.getScope(declaration.owner.scope)
        match scope.kind as scopeKind:
        case dclr.ScopeKind.Function: ret true
        case dclr.ScopeKind.Method: ret true
        case dclr.ScopeKind.Block: ret true
        ..
        ret false
    case dclr.DeclKind.Argument:
        # A pointer or slice argument refers to caller-owned storage. Returning
        # a projection of it does not escape this function's own stack frame.
        if pointerValueType(declaration.declType): ret false ..
        ret true
    else: ret false
    ..
..

pointerSource(a Analyzer*, flow Flow*, expression nt.Expr*, source dclr.Decl**, stackSlice bool*, uncertain bool*) !bool:
    origins := try pointerOrigins(a, flow, expression, 0)
    defer freePointerOrigins(addrof origins)
    if origins.count() == 0:
        ret false
    ..
    if origins.count() > 1:
        unsafe: *uncertain = true ..
        for i := 0 to origins.count():
            origin := try origins.get(i)
            if origin.stackSlice:
                unsafe: *stackSlice = true ..
            ..
        ..
        ret true
    ..
    origin := try origins.get(0)
    unsafe:
        *source = origin.source
        *stackSlice = origin.stackSlice
        *uncertain = origin.uncertain
    ..
    ret true
..

callerPointerParameter(declaration dclr.Decl*) bool:
    if declaration == none: ret false ..
    match declaration.kind as kind:
    case dclr.DeclKind.Argument: ret pointerValueType(kind.type)
    else: ret false
    ..
..

callerAggregateParameter(declaration dclr.Decl*) bool:
    if declaration == none: ret false ..
    match declaration.kind as kind:
    case dclr.DeclKind.Argument: ret true
    else: ret false
    ..
..

unresolvedParameterContent(origin PointerOrigin) bool:
    ret origin.kind == PointerOriginKind.PARAMETER && origin.uncertain
..

globalArrayStorage(declaration dclr.Decl*) bool:
    if declaration == none:
        ret false
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Variable:
        if not kind.isGlobal:
            ret false
        ..
        match kind.initializer as initializer:
        case nt.Expr.Array: ret true
        else: ret false
        ..
    else:
        ret false
    ..
..

callerAggregatePointerProjection(expression nt.Expr*) bool:
    if expression == none || not pointerOrSlice(expressionType(expression)):
        ret false
    ..
    match expression as value:
    case nt.Expr.MemberAccess:
        root := placeRoot(expression)
        if root == none:
            ret false
        ..
        match root.kind as kind:
        case dclr.DeclKind.Argument:
            # A pointer field loaded through a caller argument (including a
            # pointer receiver such as `this`) is caller-context data. Defer
            # its pointee-lifetime judgment until the call summary is
            # instantiated with the actual aggregate and field facts.
            ret true
        else:
            ret false
        ..
    else:
        ret false
    ..
..

addReturnedParameter(summary PointerSummary*, parameter dclr.Decl*) !void:
    if parameter == none:
        ret
    ..
    if not gl.SAFETY_FEATURES_ENABLED:
        if summary.returnedParameter == none:
            summary.returnedParameter = parameter
        elif summary.returnedParameter != parameter:
            summary.ambiguous = true
        ..
        ret
    ..
    for i := 0 to summary.returnedParameters.count():
        if try summary.returnedParameters.get(i) == parameter:
            ret
        ..
    ..
    try summary.returnedParameters.pushRight(ctx.alloc, parameter)
    if summary.returnedParameter == none:
        summary.returnedParameter = parameter
    elif summary.returnedParameter != parameter:
        summary.ambiguous = true
    ..
..

addReturnedParameterPath(summary PointerSummary*, parameter dclr.Decl*, path SafetyPathNode*) !void:
    if parameter == none:
        ret
    ..
    # Keep paths precise through ordinary nesting, then widen descendants to
    # a single wildcard so recursive return summaries reach a fixed point.
    normalizedPath := path
    if safetyPathTextLength(path) > 24:
        normalizedPath = try newSafetyPath(none, SafetyPathKind.INDEX_WILDCARD, none)
    ..
    for i := 0 to summary.returnedParameterPaths.count():
        prior := try summary.returnedParameterPaths.get(i)
        if prior.parameter == parameter && sameSafetyPath(prior.path, normalizedPath):
            ret
        ..
    ..
    try summary.returnedParameterPaths.pushRight(ctx.alloc, ReturnedParameterPath(parameter=parameter, path=normalizedPath))
..

pointerOriginClass(source dclr.Decl*, stackSlice bool) !u8:
    if stackSlice || (source != none && (try localStorage(source))): ret 1 ..
    if callerPointerParameter(source): ret 2 ..
    if isGlobalStorage(source): ret 3 ..
    if source == none: ret 3 ..
    ret 4
..

samePointerSummaryTarget(summary PointerSummary, function dclr.Decl*) bool:
    if summary.function == function:
        ret true
    ..
    if function == none || summary.function == none || function.sourceHeader == none:
        ret false
    ..
    ret summary.function.sourceHeader == function.sourceHeader
..

sameSummaryWorkTarget(left dclr.Decl*, right dclr.Decl*) bool:
    ret left == right
..

recordPointerSummaryDependency(a Analyzer*, callee dclr.Decl*) !void:
    if a.currentPointerSummary == none || callee == none:
        ret
    ..
    for i := 0 to a.currentPointerSummaryDependencies.count():
        if try a.currentPointerSummaryDependencies.get(i) == callee:
            ret
        ..
    ..
    try a.currentPointerSummaryDependencies.pushRight(ctx.alloc, callee)
..

enqueuePointerSummaryCallers(a Analyzer*, works nt.NodeArray[PointerSummaryWork], queue nt.NodeArray[u64]*, queued nt.NodeArray[bool]*, changedFunction dclr.Decl*) !void:
    for workIndex := 0 to works.count():
        work := try works.get(workIndex)
        dependsOnChangedFunction := false
        for dependencyIndex := 0 to work.dependencies.count():
            dependency := try work.dependencies.get(dependencyIndex)
            if sameSummaryWorkTarget(dependency, changedFunction):
                dependsOnChangedFunction = true
                break
            ..
        ..
        if not dependsOnChangedFunction:
            continue
        ..
        if try queued.get(workIndex):
            continue
        ..
        try queue.pushRight(ctx.alloc, workIndex)
        try queued.set(workIndex, true)
    ..
..

sameSpecialization(summary PointerSummary, function dclr.Decl*, typeArgs nt.NodeArray[nt.Type*]) !bool:
    if not samePointerSummaryTarget(summary, function) || summary.typeArgs.count() != typeArgs.count():
        ret false
    ..
    for i := 0 to typeArgs.count():
        # The linker carries the exact argument nodes from its specialization
        # key into the templated call and specialization record.
        if try summary.typeArgs.get(i) != try typeArgs.get(i):
            ret false
        ..
    ..
    ret true
..

callActualArgument(function dclr.Decl*, formalIndex u64, arguments nt.NodeArray[nt.Expr*], receiver nt.Expr*) !nt.Expr*:
    if function == none || function.sourceHeader == none || formalIndex >= function.sourceHeader.fields.count():
        ret none
    ..
    if receiver == none || function.receiverDecl == none:
        if formalIndex < arguments.count(): ret try arguments.get(formalIndex) ..
        ret none
    ..
    argumentIndex u64 = 0
    for i := 0 to formalIndex:
        formalDecl dclr.Decl* = none
        match try function.sourceHeader.fields.get(i) as formal:
        case nt.Expr.VarDef: formalDecl = formal.decl
        else: continue
        ..
        if formalDecl == function.receiverDecl:
            if i == formalIndex: ret receiver ..
        else:
            if i == formalIndex:
                if argumentIndex < arguments.count(): ret try arguments.get(argumentIndex) ..
                ret none
            ..
            argumentIndex = argumentIndex + 1
        ..
    ..
    ret none
..

callReceiver(expression nt.Expr*) nt.Expr*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.MemberAccess: ret value.owner
    else: ret none
    ..
..

callExpressionReceiver(expression nt.Expr*) nt.Expr*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Try: ret callExpressionReceiver(value.call)
    case nt.Expr.IndirectCall: ret callReceiver(value.owner)
    case nt.Expr.TemplatedIndirectCall: ret callReceiver(value.owner)
    else: ret none
    ..
..

callReceiverFormalIndex(function dclr.Decl*, index u64*) !bool:
    if function == none || function.receiverDecl == none || function.sourceHeader == none:
        ret false
    ..
    for i := 0 to function.sourceHeader.fields.count():
        match try function.sourceHeader.fields.get(i) as formal:
        case nt.Expr.VarDef:
            if formal.decl == function.receiverDecl:
                unsafe: *index = i ..
                ret true
            ..
        else:
            continue
        ..
    ..
    ret false
..

pointerCallSource(a Analyzer*, flow Flow*, function dclr.Decl*, arguments nt.NodeArray[nt.Expr*], source dclr.Decl**, stackSlice bool*, uncertain bool*) !bool:
    if function == none: ret false ..
    try recordPointerSummaryDependency(a, function)
    # Return-origin summaries are recorded during the destructor inventory
    # traversal. Resolve the formal parameter to the actual call argument.
    for i := 0 to a.pointerSummaries.count():
        summary := try a.pointerSummaries.get(i)
        if samePointerSummaryTarget(summary, function):
            if not gl.SAFETY_FEATURES_ENABLED:
                if summary.returnsStackStorage:
                    unsafe:
                        *source = summary.stackSource
                        *stackSlice = true
                    ..
                    ret true
                ..
                if summary.ambiguous || summary.returnedParameter == none || function.sourceHeader == none:
                    unsafe: *uncertain = true ..
                    ret true
                ..
                for j := 0 to function.sourceHeader.fields.count():
                    formal := try function.sourceHeader.fields.get(j)
                    match formal as parameter:
                    case nt.Expr.VarDef:
                        if parameter.decl == summary.returnedParameter && j < arguments.count():
                            ret try pointerSource(a, flow, try arguments.get(j), source, stackSlice, uncertain)
                        ..
                    else:
                        continue
                    ..
                ..
                ret false
            ..
            if summary.unknownOrigin:
                unsafe: *uncertain = true ..
                ret true
            ..
            if function.sourceHeader == none:
                unsafe: *uncertain = true ..
                ret true
            ..
            localAlternative := summary.returnsStackStorage
            localSource := summary.stackSource
            safeAlternative := summary.returnsGlobalStorage || summary.returnsAllocation || summary.returnsNull
            selectedSource dclr.Decl* = none
            selectedStack := false
            selectedClass u8 = 0
            if summary.returnsGlobalStorage: selectedClass = 3 ..
            sourceConflict := false
            for returnedIndex := 0 to summary.returnedParameters.count():
                returnedParameter := try summary.returnedParameters.get(returnedIndex)
                resolved := false
                for j := 0 to function.sourceHeader.fields.count():
                    formal := try function.sourceHeader.fields.get(j)
                    match formal as parameter:
                    case nt.Expr.VarDef:
                        if parameter.decl == returnedParameter && j < arguments.count():
                            actualSource dclr.Decl* = none
                            actualStack := false
                            actualUncertain := false
                            if try pointerSource(a, flow, try arguments.get(j), addrof actualSource, addrof actualStack, addrof actualUncertain):
                                if actualUncertain:
                                    unsafe: *uncertain = true ..
                                    ret true
                                ..
                                if actualStack || (actualSource != none && (try localStorage(actualSource))):
                                    localAlternative = true
                                    if localSource == none: localSource = actualSource ..
                                else:
                                    safeAlternative = true
                                    if selectedSource == none:
                                        selectedSource = actualSource
                                        selectedStack = actualStack
                                        selectedClass = try pointerOriginClass(actualSource, actualStack)
                                    elif selectedClass != (try pointerOriginClass(actualSource, actualStack)):
                                        sourceConflict = true
                                    ..
                                ..
                            else:
                                unsafe: *uncertain = true ..
                                ret true
                            ..
                            resolved = true
                            break
                        ..
                    else:
                        continue
                    ..
                ..
                if not resolved:
                    unsafe: *uncertain = true ..
                    ret true
                ..
            ..
            if localAlternative && safeAlternative:
                unsafe: *uncertain = true ..
                ret true
            ..
            if localAlternative:
                unsafe:
                    *source = localSource
                    *stackSlice = true
                ..
                ret true
            ..
            if safeAlternative:
                unsafe:
                    *source = selectedSource
                    *stackSlice = selectedStack
                    if sourceConflict: *uncertain = true ..
                ..
                ret true
            ..
            if summary.ambiguous:
                unsafe: *uncertain = true ..
                ret true
            ..
            if summary.returnsStackStorage:
                unsafe:
                    *source = summary.stackSource
                    *stackSlice = true
                ..
                ret true
            ..
        ..
    ..
    ret false
..

pointerCallOrigins(a Analyzer*, flow Flow*, function dclr.Decl*, arguments nt.NodeArray[nt.Expr*], receiver nt.Expr*, typeArgs nt.NodeArray[nt.Type*], depth u64) !$nt.NodeArray[PointerOrigin]:
    origins := nt.emptyNodeArray[PointerOrigin]()
    if function == none || depth > 48:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ret origins
    ..
    try recordPointerSummaryDependency(a, function)
    foundSummary := false
    for i := 0 to a.pointerSummaries.count():
        summary := try a.pointerSummaries.get(i)
        if not (try sameSpecialization(summary, function, typeArgs)):
            continue
        ..
        foundSummary = true
        if summary.returnsStackStorage:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=summary.stackSource, path=none, stackSlice=true, uncertain=false, nullOrigin=false))
        ..
        if summary.returnsGlobalStorage:
            # A certain origin with no declaration denotes known static storage.
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
        ..
        if summary.returnsAllocation:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.ALLOCATION, source=summary.function, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
        ..
        if summary.returnsExternalStorage:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.EXTERNAL, source=none, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
        ..
        if summary.returnsNull:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=false, nullOrigin=true))
        ..
        if summary.returnsForwardedUnknown:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.FORWARDED_UNKNOWN, source=function, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
        ..
        if summary.unknownOrigin:
            # The summary's own return site owns the unresolved-origin
            # diagnostic. Preserve the uncertainty for later escape checks,
            # while marking it as already reported when it is forwarded.
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.FORWARDED_UNKNOWN, source=function, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
        ..
        if function.sourceHeader != none:
            for returnedIndex := 0 to summary.returnedParameters.count():
                returnedParameter := try summary.returnedParameters.get(returnedIndex)
                resolved := false
                if function.receiverDecl == returnedParameter && receiver != none:
                    actual := try pointerReceiverStorageOrigins(a, flow, receiver)
                    defer freePointerOrigins(addrof actual)
                    try unionPointerOrigins(addrof origins, actual)
                    resolved = true
                ..
                for j := 0 to function.sourceHeader.fields.count():
                    if resolved:
                        break
                    ..
                    match try function.sourceHeader.fields.get(j) as formal:
                    case nt.Expr.VarDef:
                        if formal.decl == returnedParameter:
                            actualExpr := try callActualArgument(function, j, arguments, receiver)
                            if actualExpr != none:
                                actual := try callArgumentOrigins(a, flow, formal.type, actualExpr, depth + 1)
                                defer freePointerOrigins(addrof actual)
                                if actual.count() == 0:
                                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                                elif integerAddressType(formal.type, 0):
                                    # A pointer reconstructed from an integer
                                    # address has already been diagnosed at
                                    # the conversion that created it. Carry
                                    # that uncertainty through integer-address
                                    # wrappers without re-reporting it as a
                                    # fresh pointer origin at every return.
                                    for actualIndex := 0 to actual.count():
                                        actualOrigin := try actual.get(actualIndex)
                                        if actualOrigin.kind == PointerOriginKind.ADDRESS_PARAMETER && actualOrigin.uncertain:
                                            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.FORWARDED_UNKNOWN, source=function, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
                                        else:
                                            try addPointerOrigin(addrof origins, actualOrigin)
                                        ..
                                    ..
                                else:
                                    try unionPointerOrigins(addrof origins, actual)
                                ..
                                resolved = true
                                break
                            ..
                        ..
                    else:
                        continue
                    ..
                ..
                if not resolved:
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                ..
            ..
            for pathIndex := 0 to summary.returnedParameterPaths.count():
                returnedPath := try summary.returnedParameterPaths.get(pathIndex)
                resolved := false
                if function.receiverDecl == returnedPath.parameter && receiver != none:
                    root := placeRoot(receiver)
                    basePath := try pointerPlacePath(receiver)
                    fullPath := try joinSafetyPaths(basePath, returnedPath.path)
                    factIndex u64
                    if root != none && (fullPath == none || fullPath.kind != SafetyPathKind.OPAQUE) && findPointerFact(flow, root, fullPath, addrof factIndex):
                        fact := try flow.provenance.get(factIndex)
                        try unionPointerOrigins(addrof origins, fact.origins)
                    elif root != none && (fullPath == none || fullPath.kind != SafetyPathKind.OPAQUE) && isGlobalStorage(root):
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.STATIC, source=root, path=fullPath, stackSlice=false, uncertain=false, nullOrigin=false))
                    elif root != none && (fullPath == none || fullPath.kind != SafetyPathKind.OPAQUE) && callerAggregateParameter(root):
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=root, path=fullPath, stackSlice=false, uncertain=true, nullOrigin=false))
                    else:
                        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                    ..
                    resolved = true
                ..
                for j := 0 to function.sourceHeader.fields.count():
                    if resolved:
                        break
                    ..
                    match try function.sourceHeader.fields.get(j) as formal:
                    case nt.Expr.VarDef:
                        if formal.decl == returnedPath.parameter:
                            actual := try callActualArgument(function, j, arguments, receiver)
                            root := placeRoot(actual)
                            basePath := try pointerPlacePath(actual)
                            fullPath := try joinSafetyPaths(basePath, returnedPath.path)
                            factIndex u64
                            if root != none && (fullPath == none || fullPath.kind != SafetyPathKind.OPAQUE) && findPointerFact(flow, root, fullPath, addrof factIndex):
                                fact := try flow.provenance.get(factIndex)
                                try unionPointerOrigins(addrof origins, fact.origins)
                            elif root != none && (fullPath == none || fullPath.kind != SafetyPathKind.OPAQUE) && isGlobalStorage(root):
                                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.STATIC, source=root, path=fullPath, stackSlice=false, uncertain=false, nullOrigin=false))
                            elif root != none && (fullPath == none || fullPath.kind != SafetyPathKind.OPAQUE) && callerAggregateParameter(root):
                                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=root, path=fullPath, stackSlice=false, uncertain=true, nullOrigin=false))
                            else:
                                try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                            ..
                            if actual != none:
                                resolved = true
                                break
                            ..
                        ..
                    else:
                        continue
                    ..
                ..
                if not resolved:
                    try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                ..
            ..
        elif summary.returnedParameters.count() > 0 || summary.returnedParameterPaths.count() > 0:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ..
        if summary.ambiguous && not summary.unknownOrigin && not summary.returnsStackStorage && not summary.returnsGlobalStorage && not summary.returnsAllocation && not summary.returnsExternalStorage && not summary.returnsNull && summary.returnedParameters.count() == 0 && summary.returnedParameterPaths.count() == 0:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ..
    ..
    if not foundSummary && function.externalName != "":
        externalOwnedResult := false
        match function.kind as functionKind:
        case dclr.DeclKind.Function:
            externalOwnedResult = ownedPointerResult(functionKind.returnType, 0)
        else:
            externalOwnedResult = false
        ..
        if externalOwnedResult:
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.ALLOCATION, source=function, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
        else:
            # An opaque external result is modeled as external storage, with
            # each pointer argument retained as a possible returned alias.
            # This preserves local argument provenance without treating every
            # foreign pointer result as an unknown stack address.
            try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.EXTERNAL, source=none, path=none, stackSlice=false, uncertain=false, nullOrigin=false))
            if function.sourceHeader != none:
                for i := 0 to function.sourceHeader.fields.count():
                    match try function.sourceHeader.fields.get(i) as formal:
                    case nt.Expr.VarDef:
                        if pointerOrSlice(formal.type) || integerAddressType(formal.type, 0):
                            actualExpr := try callActualArgument(function, i, arguments, receiver)
                            if actualExpr != none:
                                actual := try callArgumentOrigins(a, flow, formal.type, actualExpr, depth + 1)
                                    defer freePointerOrigins(addrof actual)
                                try unionPointerOrigins(addrof origins, actual)
                            ..
                        ..
                    else:
                        continue
                    ..
                ..
            ..
        ..
    elif not foundSummary || origins.count() == 0:
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
    ..
    ret origins
..

callArgumentOrigins(a Analyzer*, flow Flow*, formalType nt.Type*, actual nt.Expr*, depth u64) !$nt.NodeArray[PointerOrigin]:
    if integerAddressType(formalType, 0):
        ret try addressOrigins(a, flow, actual, depth)
    ..
    ret try pointerOrigins(a, flow, actual, depth)
..

instantiateStoredPointerOrigins(a Analyzer*, flow Flow*, function dclr.Decl*, fact PointerStoreFact, arguments nt.NodeArray[nt.Expr*], receiver nt.Expr*) !$nt.NodeArray[PointerOrigin]:
    output := nt.emptyNodeArray[PointerOrigin]()
    for originIndex := 0 to fact.origins.count():
        origin := try fact.origins.get(originIndex)
        if origin.kind != PointerOriginKind.PARAMETER && origin.kind != PointerOriginKind.ADDRESS_PARAMETER:
            try addPointerOrigin(addrof output, origin)
            continue
        ..
        formalIndex u64
        matched := false
        if function.receiverDecl == origin.source:
            actual := receiver
            if actual != none:
                actualOrigins := try pointerOrigins(a, flow, actual, 1)
                defer freePointerOrigins(addrof actualOrigins)
                if origin.path == none:
                    try unionPointerOrigins(addrof output, actualOrigins)
                    matched = true
                else:
                    root := placeRoot(actual)
                    basePath := try pointerPlacePath(actual)
                    fullPath := try joinSafetyPaths(basePath, origin.path)
                    storedIndex u64
                    if root != none && findPointerFact(flow, root, fullPath, addrof storedIndex):
                        try unionPointerOrigins(addrof output, (try flow.provenance.get(storedIndex)).origins)
                        matched = true
                    elif root != none && isGlobalStorage(root):
                        try addPointerOrigin(addrof output, PointerOrigin(kind=PointerOriginKind.STATIC, source=root, path=fullPath, stackSlice=false, uncertain=false, nullOrigin=false))
                        matched = true
                    ..
                ..
            ..
        ..
        if not matched && function.sourceHeader != none:
            for i := 0 to function.sourceHeader.fields.count():
                match try function.sourceHeader.fields.get(i) as formal:
                case nt.Expr.VarDef:
                    if formal.decl == origin.source:
                        formalIndex = i
                        actual := try callActualArgument(function, i, arguments, receiver)
                        if actual != none:
                            if origin.path == none:
                                actualOrigins := try callArgumentOrigins(a, flow, formal.type, actual, 1)
                                defer freePointerOrigins(addrof actualOrigins)
                                try unionPointerOrigins(addrof output, actualOrigins)
                                matched = actualOrigins.count() > 0
                            else:
                                root := placeRoot(actual)
                                basePath := try pointerPlacePath(actual)
                                fullPath := try joinSafetyPaths(basePath, origin.path)
                                storedIndex u64
                                if root != none && findPointerFact(flow, root, fullPath, addrof storedIndex):
                                    try unionPointerOrigins(addrof output, (try flow.provenance.get(storedIndex)).origins)
                                    matched = true
                                elif root != none && isGlobalStorage(root):
                                    try addPointerOrigin(addrof output, PointerOrigin(kind=PointerOriginKind.STATIC, source=root, path=fullPath, stackSlice=false, uncertain=false, nullOrigin=false))
                                    matched = true
                                elif root != none && callerAggregateParameter(root):
                                    try addPointerOrigin(addrof output, PointerOrigin(kind=PointerOriginKind.PARAMETER, source=root, path=fullPath, stackSlice=false, uncertain=true, nullOrigin=false))
                                    matched = true
                                ..
                            ..
                        ..
                        break
                    ..
                else:
                    continue
                ..
            ..
        ..
        if not matched:
            try addPointerOrigin(addrof output, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
        ..
    ..
    ret output
..

applyPointerStoreCall(a Analyzer*, flow Flow*, expression nt.Expr*) !void:
    function := calledFunction(expression)
    if function == none:
        ret
    ..
    try recordPointerSummaryDependency(a, function)
    receiver := callExpressionReceiver(expression)
    arguments := callArguments(expression)
    typeArgs := callTypeArguments(expression)
    if function.sourceHeader == none:
        ret
    ..
    for summaryIndex := 0 to a.pointerSummaries.count():
        summary := try a.pointerSummaries.get(summaryIndex)
        if not (try sameSpecialization(summary, function, typeArgs)):
            continue
        ..
        for storeIndex := 0 to summary.storedPointers.count():
            store := try summary.storedPointers.get(storeIndex)
            destinationFormalFound := false
            if function.receiverDecl != none && store.parameter == function.receiverDecl && receiver != none:
                destinationFormalFound = true
                root := placeRoot(receiver)
                if root != none:
                    basePath := try pointerPlacePath(receiver)
                    fullPath := try joinSafetyPaths(basePath, store.path)
                    origins := try instantiateStoredPointerOrigins(a, flow, function, store, arguments, receiver)
                    defer freePointerOrigins(addrof origins)
                    if origins.count() > 0:
                        try setPointerOrigins(flow, root, fullPath, origins)
                    ..
                ..
            ..
            for formalIndex := 0 to function.sourceHeader.fields.count():
                match try function.sourceHeader.fields.get(formalIndex) as formal:
                case nt.Expr.VarDef:
                    if formal.decl == store.parameter:
                        destinationFormalFound = true
                        actual := try callActualArgument(function, formalIndex, arguments, receiver)
                        root := placeRoot(actual)
                        if root == none || actual == none:
                            continue
                        ..
                        basePath := try pointerPlacePath(actual)
                        fullPath := try joinSafetyPaths(basePath, store.path)
                        origins := try instantiateStoredPointerOrigins(a, flow, function, store, arguments, receiver)
                        defer freePointerOrigins(addrof origins)
                        if origins.count() > 0:
                            try setPointerOrigins(flow, root, fullPath, origins)
                        ..
                    ..
                else:
                    continue
                ..
            ..
            if not destinationFormalFound:
                continue
            ..
        ..
    ..
..

pointerOrSlice(value nt.Type*) bool:
    if value == none: ret false ..
    match value as kind:
    case nt.Type.Pointer: ret true
    case nt.Type.Slice: ret true
    case nt.Type.Named: ret rawPointerType(value)
    case nt.Type.Owned: ret pointerOrSlice(kind.ofType)
    case nt.Type.Throwing: ret pointerOrSlice(kind.ofType)
    else: ret false
    ..
..

rawPointerType(value nt.Type*) bool:
    if not gl.SAFETY_FEATURES_ENABLED || value == none:
        ret false
    ..
    match value as kind:
    case nt.Type.Named:
        if kind.primitive == nt.PrimitiveType.Pointer || kind.primitive == nt.PrimitiveType.None:
            ret true
        ..
        if kind.decl != none:
            match kind.decl.kind as declarationKind:
            case dclr.DeclKind.Alias:
                if rawPointerType(declarationKind.target): ret true ..
            else:
                ret false
            ..
        ..
        match kind.name as name:
        case nt.Name.Simple: ret name.name == "ptr"
        else: ret false
        ..
    case nt.Type.Owned: ret rawPointerType(kind.ofType)
    case nt.Type.Throwing: ret rawPointerType(kind.ofType)
    else: ret false
    ..
..

pointerValueType(value nt.Type*) bool:
    ret pointerOrSlice(value) || rawPointerType(value)
..

inlineLLVMOriginEffect(operation str, resultType nt.Type*, arguments nt.NodeArray[nt.Expr*]) !InlineLLVMOriginEffect:
    if gl.SAFETY_FEATURES_ENABLED && operation == "ptrtoint" && arguments.count() == 1 && not pointerValueType(resultType):
        argument := try arguments.get(0)
        if pointerValueType(expressionType(argument)):
            # ptrtoint produces an integer and cannot publish or retain its
            # pointer operand.
            ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.NO_ESCAPE, argumentIndex=0)
        ..
    ..
    if gl.SAFETY_FEATURES_ENABLED && (operation == "reinterpret" || operation == "bitcast"):
        if arguments.count() != 1:
            ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.UNKNOWN, argumentIndex=0)
        ..
        if not pointerValueType(resultType):
            ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.UNKNOWN, argumentIndex=0)
        ..
        argument := try arguments.get(0)
        if not pointerValueType(expressionType(argument)):
            ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.UNKNOWN, argumentIndex=0)
        ..
        # LLVM lowering emits a pointer bitcast (or no instruction when types match).
        ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.ALIAS_ARGUMENT, argumentIndex=0)
    ..
    if gl.SAFETY_FEATURES_ENABLED && operation == "offset" && arguments.count() == 2 && pointerValueType(resultType):
        pointer := try arguments.get(0)
        if pointerValueType(expressionType(pointer)):
            # Lowering uses getelementptr from operand zero. This derives an
            # address within the same allocation and does not retain it.
            ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.DERIVED_ARGUMENT, argumentIndex=0)
        ..
    ..
    ret InlineLLVMOriginEffect(kind=InlineLLVMOriginKind.UNKNOWN, argumentIndex=0)
..

inlineLLVMArgumentMayEscape(operation str, arguments nt.NodeArray[nt.Expr*], argumentIndex u64) !bool:
    if argumentIndex >= arguments.count():
        ret false
    ..
    argument := try arguments.get(argumentIndex)
    if not pointerOrSlice(expressionType(argument)):
        ret false
    ..
    if operation == "ptrtoint" || operation == "reinterpret" || operation == "bitcast" || operation == "offset":
        # These operations transform an address or its representation without
        # publishing the input pointer. The returned address provenance is
        # handled independently by inlineLLVMOriginEffect.
        ret false
    ..
    if operation == "load" || operation == "load_volatile" || operation == "atomic_load":
        # The address is dereferenced during the instruction and is not stored.
        ret false
    ..
    if operation == "store" || operation == "store_volatile" || operation == "atomic_store":
        # Operand zero is the destination address. Pointer values in subsequent
        # operands are written into that location and may outlive this call.
        ret argumentIndex != 0
    ..
    if operation == "atomic_rmw" || operation == "cmpxchg_old":
        # Operand zero is the addressed atomic object; pointer-valued operands
        # used as replacement values can be published into it.
        ret argumentIndex != 0
    ..
    ret true
..

recordPointerValue(a Analyzer*, flow Flow*, destination dclr.Decl*, path SafetyPathNode*, value nt.Expr*, destinationType nt.Type*) !void:
    if destination == none:
        ret
    ..
    origins := nt.emptyNodeArray[PointerOrigin]()
    defer freePointerOrigins(addrof origins)
    if pointerOrSlice(destinationType) || nt.isPrototypeValue(destinationType, 0):
        origins = try pointerOrigins(a, flow, value, 0)
    elif integerAddressType(destinationType, 0):
        origins = try addressOrigins(a, flow, value, 0)
        if origins.count() == 0:
            ret
        ..
    else:
        ret
    ..
    if path != none && path.kind == SafetyPathKind.OPAQUE:
        origins = nt.emptyNodeArray[PointerOrigin]()
        try addPointerOrigin(addrof origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
    elif path != none && path.parent == none && path.kind == SafetyPathKind.INDEX_WILDCARD:
        index u64
        if findPointerFact(flow, destination, path, addrof index):
            previous := try flow.provenance.get(index)
            try unionPointerOrigins(addrof origins, previous.origins)
        ..
    ..
    try setPointerOrigins(flow, destination, path, origins)
..

recordAliasedPointerStore(a Analyzer*, flow Flow*, destination nt.Expr*, value nt.Expr*) !void:
    if destination == none || value == none:
        ret
    ..
    base nt.Expr* = none
    match destination as place:
    case nt.Expr.Subscript:
        if pointerOrSlice(expressionType(place.owner)): base = place.owner ..
    case nt.Expr.MemberAccess:
        if pointerOrSlice(expressionType(place.owner)): base = place.owner ..
    case nt.Expr.Unary:
        if place.op == tkt.KwType.ASTERIX: base = place.operand ..
    else:
        ret
    ..
    if base == none:
        ret
    ..
    path := try pointerPlacePath(destination)
    if path != none && path.kind == SafetyPathKind.OPAQUE:
        ret
    ..
    baseOrigins := try pointerOrigins(a, flow, base, 0)
    defer freePointerOrigins(addrof baseOrigins)
    storedOrigins := nt.emptyNodeArray[PointerOrigin]()
    defer freePointerOrigins(addrof storedOrigins)
    if pointerValueType(expressionType(destination)):
        storedOrigins = try pointerOrigins(a, flow, value, 0)
    elif integerAddressType(expressionType(destination), 0):
        storedOrigins = try addressOrigins(a, flow, value, 0)
    else:
        ret
    ..
    for i := 0 to baseOrigins.count():
        baseOrigin := try baseOrigins.get(i)
        if baseOrigin.kind != PointerOriginKind.PARAMETER && baseOrigin.kind != PointerOriginKind.ALLOCATION && baseOrigin.kind != PointerOriginKind.LOCAL:
            continue
        ..
        fullPath := try joinSafetyPaths(baseOrigin.path, path)
        if baseOrigin.source != none:
            try setPointerOrigins(flow, baseOrigin.source, fullPath, storedOrigins)
        ..
    ..
..

checkPointerEscape(a Analyzer*, flow Flow*, expression nt.Expr*, returnPosition org.FilePos) !void:
    valueType := expressionType(expression)
    borrowedPrototype := nt.isPrototypeValue(valueType, 0) && not isOwned(valueType)
    if not pointerOrSlice(valueType) && not borrowedPrototype:
        ret
    ..
    if gl.SAFETY_FEATURES_ENABLED && callerAggregatePointerProjection(expression):
        ret
    ..
    origins := try pointerOrigins(a, flow, expression, 0)
    defer freePointerOrigins(addrof origins)
    hasLocal := false
    hasOther := false
    hasUnknown := false
    hasUnresolvedParameterContent := false
    allOriginsRequireCallerContext := origins.count() > 0
    localSource dclr.Decl* = none
    for i := 0 to origins.count():
        origin := try origins.get(i)
        if ((origin.kind == PointerOriginKind.PARAMETER || origin.kind == PointerOriginKind.ADDRESS_PARAMETER) || unresolvedParameterContent(origin)) && (try currentHeaderParameter(a, origin.source)):
            # A symbolic formal or pointer value loaded from a formal's field
            # cannot be classified from this body alone. Its call summary
            # carries the field path so call sites can substitute concrete
            # provenance before deciding whether the return escapes.
            continue
        ..
        allOriginsRequireCallerContext = false
        if origin.kind == PointerOriginKind.FORWARDED_UNKNOWN:
            # The unresolved origin was already diagnosed at the function
            # that created it. Forwarding that value does not create a new
            # pointer-origin fact to report at every wrapper return.
            hasOther = true
        elif origin.kind == PointerOriginKind.UNKNOWN || origin.uncertain:
            hasUnknown = true
            hasOther = true
            if unresolvedParameterContent(origin): hasUnresolvedParameterContent = true ..
        elif origin.kind == PointerOriginKind.LOCAL || origin.stackSlice:
            hasLocal = true
            if localSource == none: localSource = origin.source ..
        else:
            hasOther = true
        ..
    ..
    if allOriginsRequireCallerContext:
        ret
    ..
    if hasUnknown && not hasLocal && currentFunctionHasOwnedPointerResult(a):
        # The owned pointer result type is an explicit lifetime/ownership
        # contract for an opaque backend origin. It cannot override a local
        # origin proven above.
        hasUnknown = false
        hasOther = false
    ..
    # Returning the value is itself the escape. If any feasible origin is
    # local storage, that return has a concrete unsafe alternative even when
    # other paths return static, caller-owned, or unresolved storage. Keep
    # unresolved-only cases ambiguous, but do not let them erase this proof.
    if hasLocal:
        related fctx.FileCtx* = none
        relatedPosition := org.FilePos(line=0, column=0)
        if localSource != none && (localSource.sourcePos.line != 0 || localSource.sourcePos.column != 0):
            related = a.file
            relatedPosition = localSource.sourcePos
        ..
        if borrowedPrototype:
            try diagnoseRelated(a, "PROTO_BORROW_ESCAPE", "returned proto borrows storage owned by this function", returnPosition, related, relatedPosition, false)
        else:
            try diagnoseRelated(a, "POINTER_LOCAL_ESCAPE", "return value may point into storage owned by this function", returnPosition, related, relatedPosition, true)
        ..
    elif hasUnknown:
        if gl.SAFETY_FEATURES_ENABLED:
            if hasUnresolvedParameterContent:
                try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "returned pointer value comes from caller field or element storage, but its pointee origin could not be established", returnPosition, none, org.FilePos(line=0, column=0), true)
            else:
                try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "returned pointer origin could not be established", returnPosition, none, org.FilePos(line=0, column=0), true)
            ..
        ..
    ..
..

currentFunctionHasOwnedPointerResult(a Analyzer*) bool:
    if a.currentHeader == none || a.currentHeader.decl == none:
        ret false
    ..
    match a.currentHeader.decl.kind as kind:
    case dclr.DeclKind.Function: ret ownedPointerResult(kind.returnType, 0)
    else: ret false
    ..
..

checkPointerStoreEscape(a Analyzer*, flow Flow*, destination nt.Expr*, expression nt.Expr*, position org.FilePos) !void:
    if not gl.SAFETY_FEATURES_ENABLED || not pointerOrSlice(expressionType(expression)):
        ret
    ..
    destinationRoot := placeRoot(destination)
    if not isGlobalStorage(destinationRoot):
        ret
    ..
    origins := try pointerOrigins(a, flow, expression, 0)
    defer freePointerOrigins(addrof origins)
    hasLocal := false
    hasOther := false
    hasUnknown := false
    hasCaller := false
    hasUnresolvedParameterContent := false
    localSource dclr.Decl* = none
    for i := 0 to origins.count():
        origin := try origins.get(i)
        if origin.kind == PointerOriginKind.UNKNOWN || origin.uncertain:
            hasUnknown = true
            hasOther = true
            if unresolvedParameterContent(origin): hasUnresolvedParameterContent = true ..
        elif origin.kind == PointerOriginKind.LOCAL || origin.stackSlice:
            hasLocal = true
            if localSource == none: localSource = origin.source ..
        elif origin.kind == PointerOriginKind.PARAMETER:
            hasCaller = true
            hasOther = true
        elif origin.kind == PointerOriginKind.STATIC || origin.kind == PointerOriginKind.EXTERNAL || origin.kind == PointerOriginKind.NULL_POINTER:
            hasOther = true
        else:
            hasUnknown = true
            hasOther = true
        ..
    ..
    # A global store outlives every function-local region. A known local
    # alternative therefore proves an unsafe execution, regardless of other
    # possible origins carried by the same value.
    if hasLocal:
        related fctx.FileCtx* = none
        relatedPosition := org.FilePos(line=0, column=0)
        if localSource != none && (localSource.sourcePos.line != 0 || localSource.sourcePos.column != 0):
            related = a.file
            relatedPosition = localSource.sourcePos
        ..
        try diagnoseRelated(a, "POINTER_LOCAL_ESCAPE", "local storage address is stored in global state and may outlive its scope", position, related, relatedPosition, true)
    elif hasCaller:
        try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "caller-provided pointer is stored globally without a lifetime guarantee", position, none, org.FilePos(line=0, column=0), true)
    elif hasUnknown:
        if hasUnresolvedParameterContent:
            try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "global state receives pointer data loaded from caller memory whose pointee origin is unresolved", position, none, org.FilePos(line=0, column=0), true)
        else:
            try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "pointer stored in global state has an unresolved origin", position, none, org.FilePos(line=0, column=0), true)
        ..
    ..
..

unknownPointerCallTarget(function dclr.Decl*) bool:
    if function == none: ret true ..
    if function.externalName != "":
        # Calls across the FFI boundary do not by themselves prove retention.
        # Pointer returns are modeled separately by pointerCallOrigins.
        ret false
    ..
    match function.kind as kind:
    case dclr.DeclKind.Function:
        ret function.sourceBody == none
    else:
        ret true
    ..
..

currentHeaderParameter(a Analyzer*, parameter dclr.Decl*) !bool:
    if parameter == none || a.currentHeader == none:
        ret false
    ..
    if a.currentHeader.decl != none && a.currentHeader.decl.receiverDecl == parameter:
        ret true
    ..
    for i := 0 to a.currentHeader.fields.count():
        match try a.currentHeader.fields.get(i) as field:
        case nt.Expr.VarDef:
            if field.decl == parameter: ret true ..
        else:
            continue
        ..
    ..
    ret false
..

checkPointerCallEscape(a Analyzer*, flow Flow*, function dclr.Decl*, parameterIndex u64, argument nt.Expr*) !void:
    if not gl.SAFETY_FEATURES_ENABLED || not pointerOrSlice(expressionType(argument)):
        ret
    ..
    knownSummary := try callEscapeKnown(a, function)
    unknownEffect := false
    if knownSummary:
        unknownEffect = try callParameterHasUnknownEffect(a, function, parameterIndex)
    ..
    opaqueTarget := unknownPointerCallTarget(function) || not knownSummary || unknownEffect
    escapes := try callParameterEscapes(a, function, parameterIndex)
    if not escapes:
        # Passing a pointer is not itself an escape. Emit a call-argument
        # diagnostic only when the callee body proves that this parameter can
        # be retained or published; an opaque target alone is not evidence.
        ret
    ..
    origins := try pointerOrigins(a, flow, argument, 0)
    defer freePointerOrigins(addrof origins)
    hasLocal := false
    hasOther := false
    hasUnknown := false
    hasCaller := false
    hasUnresolvedParameterContent := false
    onlyCurrentParameters := true
    deferredParameter := false
    localSource dclr.Decl* = none
    for i := 0 to origins.count():
        origin := try origins.get(i)
        if (origin.kind == PointerOriginKind.PARAMETER || origin.kind == PointerOriginKind.ADDRESS_PARAMETER) && (try currentHeaderParameter(a, origin.source)):
            deferredParameter = true
            continue
        elif origin.kind == PointerOriginKind.UNKNOWN && unresolvedParameterContent(origin) && (try currentHeaderParameter(a, origin.source)):
            deferredParameter = true
            continue
        elif origin.kind == PointerOriginKind.UNKNOWN || origin.uncertain:
            onlyCurrentParameters = false
            hasUnknown = true
            hasOther = true
            if unresolvedParameterContent(origin): hasUnresolvedParameterContent = true ..
        elif origin.kind == PointerOriginKind.LOCAL || origin.stackSlice:
            onlyCurrentParameters = false
            hasLocal = true
            if localSource == none: localSource = origin.source ..
        elif origin.kind == PointerOriginKind.PARAMETER:
            onlyCurrentParameters = false
            hasCaller = true
            hasOther = true
        elif origin.kind == PointerOriginKind.STATIC || origin.kind == PointerOriginKind.EXTERNAL || origin.kind == PointerOriginKind.NULL_POINTER:
            hasOther = true
        else:
            onlyCurrentParameters = false
            hasUnknown = true
            hasOther = true
        ..
    ..
    if deferredParameter && onlyCurrentParameters:
        # This function's summary carries the proven escape to its callers.
        # Defer the diagnostic until a call site supplies the actual origin.
        ret
    ..
    # Only classify a call as unsafe once retention is established. With a
    # known retaining callee, any feasible local origin proves a bad escape;
    # other origins cannot make that execution safe. Unknown call effects
    # remain ambiguous because the callee may use the pointer only during the
    # call.
    if hasLocal && escapes:
        related fctx.FileCtx* = none
        relatedPosition := org.FilePos(line=0, column=0)
        if localSource != none && (localSource.sourcePos.line != 0 || localSource.sourcePos.column != 0):
            related = a.file
            relatedPosition = localSource.sourcePos
        ..
        try diagnoseRelated(a, "POINTER_LOCAL_ESCAPE", "callee retains a pointer to storage owned by the caller", expressionPosition(argument), related, relatedPosition, true)
    elif hasLocal || hasCaller || hasUnknown:
        if opaqueTarget || hasOther:
            if hasLocal:
                if hasUnresolvedParameterContent:
                    try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "call may retain local storage on some paths and may also receive pointer data from caller memory with an unresolved pointee origin", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                elif opaqueTarget:
                    try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "pointer origin includes local storage; callee retention effect is unresolved", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                else:
                    try diagnoseRelated(a, "POINTER_LOCAL_ESCAPE", "callee retains a pointer that can refer to storage owned by the caller", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                ..
            elif hasCaller:
                if opaqueTarget:
                    try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "pointer origin is caller-provided; callee retention effect is unresolved", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                else:
                    try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "callee retains caller-provided storage whose lifetime is not guaranteed", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                ..
            elif hasUnresolvedParameterContent:
                if opaqueTarget:
                    try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "call receives pointer data loaded from caller memory; pointee origin and retention effect are unresolved", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                else:
                    try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "callee is known to retain pointer data loaded from caller memory, but its pointee origin is unresolved", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
                ..
            elif hasUnknown && not opaqueTarget:
                try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "callee is known to retain the argument, but its pointer origin is unresolved", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
            else:
                try diagnoseRelated(a, "POINTER_ESCAPE_AMBIGUOUS", "pointer origin and callee retention effect are unresolved", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
            ..
        else:
            try diagnoseRelated(a, "POINTER_LOCAL_ESCAPE", "callee retains a pointer to storage owned by the caller", expressionPosition(argument), none, org.FilePos(line=0, column=0), true)
        ..
    ..
..

declTracked(a Analyzer*, declaration dclr.Decl*) bool:
    for i := 0 to a.destructible.count():
        owner dclr.Decl*
        unsafe: owner = a.destructible.data[i] ..
        if owner == declaration:
            ret true
        ..
    ..
    ret false
..

trackedType(a Analyzer*, value nt.Type*, depth u64) bool:
    if value == none || depth > 32: ret false ..
    match value as kind:
    case nt.Type.Owned:
        ret nt.isPrototypeValue(kind.ofType, 0) || trackedType(a, kind.ofType, depth + 1)
    case nt.Type.Throwing:
        ret trackedType(a, kind.ofType, depth + 1)
    case nt.Type.Templated:
        ret trackedType(a, kind.owner, depth + 1)
    case nt.Type.Named:
        if kind.primitive == nt.PrimitiveType.String: ret true ..
        if kind.decl == none: ret false ..
        if declTracked(a, kind.decl): ret true ..
        match kind.decl.kind as declKind:
        case dclr.DeclKind.Alias:
            ret trackedType(a, declKind.target, depth + 1)
        else:
            ret false
        ..
    else:
        ret false
    ..
..

isOwned(value nt.Type*) bool:
    if value == none: ret false ..
    match value as kind:
    case nt.Type.Owned: ret true
    else: ret false
    ..
..

# True only when a value can carry borrowed storage. Constructor summaries use
# this to avoid treating ordinary scalar fields (for example a bool copied
# from a parameter) as borrowed fields of the returned aggregate.
typeMayContainBorrowedData(value nt.Type*, depth u64) !bool:
    if value == none || depth > 32: ret false ..
    match value as kind:
    case nt.Type.Pointer: ret true
    case nt.Type.Slice: ret true
    case nt.Type.Owned: ret false
    case nt.Type.Throwing: ret try typeMayContainBorrowedData(kind.ofType, depth + 1)
    case nt.Type.Templated: ret try typeMayContainBorrowedData(kind.owner, depth + 1)
    case nt.Type.Named:
        if kind.primitive == nt.PrimitiveType.String: ret true ..
        if kind.decl == none: ret false ..
        match kind.decl.kind as declaration:
        case dclr.DeclKind.Alias:
            ret try typeMayContainBorrowedData(declaration.target, depth + 1)
        case dclr.DeclKind.Struct:
            for i := 0 to declaration.fields.count():
                fieldDecl := try declaration.fields.get(i)
                match fieldDecl.kind as field:
                case dclr.DeclKind.Field:
                    if try typeMayContainBorrowedData(field.type, depth + 1): ret true ..
                else:
                    continue
                ..
            ..
            ret false
        case dclr.DeclKind.Union:
            for i := 0 to declaration.variants.count():
                variantDecl := try declaration.variants.get(i)
                match variantDecl.kind as variant:
                case dclr.DeclKind.UnionVariant:
                    for j := 0 to variant.fields.count():
                        fieldDecl := try variant.fields.get(j)
                        match fieldDecl.kind as field:
                        case dclr.DeclKind.Field:
                            if try typeMayContainBorrowedData(field.type, depth + 1): ret true ..
                        else:
                            continue
                        ..
                    ..
                else:
                    continue
                ..
            ..
            ret false
        else:
            ret false
        ..
    else:
        ret false
    ..
..

ownedResult(value nt.Type*, depth u64) bool:
    if value == none || depth > 32: ret false ..
    match value as kind:
    case nt.Type.Owned: ret true
    case nt.Type.Throwing: ret ownedResult(kind.ofType, depth + 1)
    else: ret false
    ..
..

ownedPointerResult(value nt.Type*, depth u64) bool:
    if value == none || depth > 32: ret false ..
    match value as kind:
    case nt.Type.Throwing: ret ownedPointerResult(kind.ofType, depth + 1)
    case nt.Type.Owned:
        if pointerOrSlice(kind.ofType): ret true ..
        ret ownedPointerResult(kind.ofType, depth + 1)
    case nt.Type.Pointer:
        if isOwned(kind.toType): ret true ..
        ret ownedPointerResult(kind.toType, depth + 1)
    case nt.Type.Slice:
        if isOwned(kind.ofType): ret true ..
        ret ownedPointerResult(kind.ofType, depth + 1)
    else: ret false
    ..
..

freshOwnerExpression(expression nt.Expr*) bool:
    if expression == none: ret false ..
    match expression as value:
    case nt.Expr.Try: ret freshOwnerExpression(value.call)
    case nt.Expr.DirectCall:
        ret value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor
    case nt.Expr.InferredStructConstructor:
        ret true
    case nt.Expr.TemplatedDirectCall:
        ret value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor
    case nt.Expr.IndirectCall:
        ret value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor
    case nt.Expr.TemplatedIndirectCall:
        ret value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor
    else:
        ret false
    ..
..

explicitMove(expression nt.Expr*) bool:
    if expression == none: ret false ..
    match expression as value:
    case nt.Expr.Move: ret true
    else: ret false
    ..
..

isDiscardedOwner(expression nt.Expr*) bool:
    if expression == none || not ownedResult(expressionType(expression), 0): ret false ..
    match expression as value:
    case nt.Expr.DirectCall: ret true
    case nt.Expr.TemplatedDirectCall: ret true
    case nt.Expr.IndirectCall: ret true
    case nt.Expr.TemplatedIndirectCall: ret true
    case nt.Expr.InferredStructConstructor: ret true
    case nt.Expr.Try: ret true
    else: ret false
    ..
..

isStringType(value nt.Type*) bool:
    if value == none: ret false ..
    match value as kind:
    case nt.Type.Owned: ret isStringType(kind.ofType)
    case nt.Type.Named: ret kind.primitive == nt.PrimitiveType.String
    else: ret false
    ..
..

isThrowingType(value nt.Type*, depth u64) bool:
    if value == none || depth > 32: ret false ..
    match value as kind:
    case nt.Type.Throwing: ret true
    case nt.Type.Owned: ret isThrowingType(kind.ofType, depth + 1)
    else: ret false
    ..
..

expressionType(expression nt.Expr*) nt.Type*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Zero:
        ret value.type
    case nt.Expr.Literal: ret value.type
    case nt.Expr.Named: ret value.type
    case nt.Expr.EnumVariant: ret value.type
    case nt.Expr.InferredStructConstructor: ret value.type
    case nt.Expr.MemberAccess: ret value.type
    case nt.Expr.Subscript: ret value.type
    case nt.Expr.Array: ret value.type
    case nt.Expr.VarDef: ret value.type
    case nt.Expr.VarDefAssign: ret value.type
    case nt.Expr.VarDefAssignDestructure: ret value.type
    case nt.Expr.TypeInfo: ret value.type
    case nt.Expr.Sizeof: ret value.type
    case nt.Expr.Unary: ret value.type
    case nt.Expr.Move: ret value.type
    case nt.Expr.Binary: ret value.type
    case nt.Expr.DirectCall: ret value.type
    case nt.Expr.TemplatedDirectCall: ret value.type
    case nt.Expr.IndirectCall: ret value.type
    case nt.Expr.TemplatedIndirectCall: ret value.type
    case nt.Expr.Try: ret value.type
    case nt.Expr.Assign: ret value.type
    case nt.Expr.NumberCast: ret value.type
    case nt.Expr.InlineLLVM: ret value.type
    else: ret none
    ..
..

expressionPosition(expression nt.Expr*) org.FilePos:
    if expression == none: ret org.FilePos(line=0, column=0) ..
    match expression as value:
    case nt.Expr.Zero: ret value.sourcePos
    case nt.Expr.DirectCall: ret value.sourcePos
    case nt.Expr.TemplatedDirectCall: ret value.sourcePos
    case nt.Expr.IndirectCall: ret value.sourcePos
    case nt.Expr.TemplatedIndirectCall: ret value.sourcePos
    case nt.Expr.Assign: ret value.sourcePos
    case nt.Expr.Return: ret value.sourcePos
    case nt.Expr.Throw: ret value.sourcePos
    case nt.Expr.VarDefAssign: ret value.sourcePos
    case nt.Expr.Named: ret value.sourcePos
    case nt.Expr.MemberAccess: ret expressionPosition(value.owner)
    case nt.Expr.Subscript: ret expressionPosition(value.owner)
    case nt.Expr.Unary: ret expressionPosition(value.operand)
    case nt.Expr.EnumVariant: ret value.sourcePos
    case nt.Expr.InferredStructConstructor: ret value.sourcePos
    case nt.Expr.Try: ret expressionPosition(value.call)
    case nt.Expr.Move: ret expressionPosition(value.operand)
    else: ret org.FilePos(line=0, column=0)
    ..
..

statementPosition(statement nt.Stmt*) !org.FilePos:
    if statement == none: ret org.FilePos(line=0, column=0) ..
    match statement as value:
    case nt.Stmt.Expression: ret expressionPosition(value.expr)
    case nt.Stmt.If: ret value.sourcePos
    case nt.Stmt.Elif: ret value.sourcePos
    case nt.Stmt.Loop: ret value.sourcePos
    case nt.Stmt.Body:
        if value.statements.count() > 0:
            ret try statementPosition(try value.statements.get(value.statements.count() - 1))
        ..
    case nt.Stmt.ForLoop:
        ret try statementPosition(value.body)
    case nt.Stmt.Bounded: ret try statementPosition(value.body)
    case nt.Stmt.Unsafe: ret try statementPosition(value.body)
    case nt.Stmt.Defer: ret try statementPosition(value.body)
    case nt.Stmt.OnError: ret try statementPosition(value.body)
    case nt.Stmt.Else: ret try statementPosition(value.body)
    else: ret org.FilePos(line=0, column=0)
    ..
    ret org.FilePos(line=0, column=0)
..

diagnose(a Analyzer*, code str, message str, position org.FilePos, warning bool) !void:
    ret try diagnoseRelated(a, code, message, position, none, org.FilePos(line=0, column=0), warning)
..

diagnoseRelated(a Analyzer*, code str, message str, position org.FilePos, relatedFile fctx.FileCtx*, relatedPos org.FilePos, warning bool) !void:
    if gl.SAFETY_FEATURES_ENABLED && code == "POINTER_ESCAPE_AMBIGUOUS" && not a.strictChecking:
        ret
    ..
    if gl.SAFETY_FEATURES_ENABLED && code == "BORROW_LIFETIME_UNPROVEN" && not a.strictChecking:
        ret
    ..
    for i := 0 to a.diagnostics.count():
        prior := try a.diagnostics.get(i)
        samePrimary := prior.file == a.file && prior.code == code && prior.org.position.line == position.line && prior.org.position.column == position.column
        if samePrimary && (code == "OWNERSHIP_LEAK" || code == "OWNERSHIP_AMBIGUOUS_LEAK"):
            if prior.relatedFile == relatedFile && prior.relatedPos.line == relatedPos.line && prior.relatedPos.column == relatedPos.column:
                ret
            ..
            try comperr.addRelatedLocation(addrof prior, relatedFile, relatedPos)
            try a.diagnostics.set(i, move prior)
            ret
        ..
        if prior.code == code && prior.org.position.line == position.line && prior.org.position.column == position.column && prior.relatedFile == relatedFile && prior.relatedPos.line == relatedPos.line && prior.relatedPos.column == relatedPos.column:
            ret
        ..
    ..
    severity := comperr.Severity.ERROR
    if warning: severity = comperr.Severity.WARNING ..
    diagnostic := comperr.CompErr(
        file=a.file,
        org=org.Origin(filePath=a.file.path, position=position),
        spanLength=0,
        hasSourceSpan=false,
        sourceStart=0,
        sourceEnd=0,
        relatedFile=relatedFile,
        relatedPos=relatedPos,
        relatedMore=none,
        code=code,
        msg=message,
        help="",
        sev=severity,
    )
    try a.diagnostics.pushRight(diagnostic)
    if not warning: a.hasErrors = true ..
..

addOwner(flow Flow*, declaration dclr.Decl*, state OwnerState, conditional bool, condition dclr.Decl*) !void:
    index u64
    if findFact(flow, declaration, addrof index):
        try flow.facts.set(index, OwnerFact(declaration=declaration, state=state, conditional=conditional, condition=condition))
    else:
        try flow.facts.push(OwnerFact(declaration=declaration, state=state, conditional=conditional, condition=condition))
    ..
..

setOwnerState(flow Flow*, declaration dclr.Decl*, state OwnerState) !void:
    index u64
    if findFact(flow, declaration, addrof index):
        fact := try flow.facts.get(index)
        fact.state = state
        fact.conditional = false
        fact.condition = none
        try flow.facts.set(index, fact)
    ..
..

placeRoot(expression nt.Expr*) dclr.Decl*:
    if expression == none: ret none ..
    match expression as kind:
    case nt.Expr.Named:
        ret kind.decl
    case nt.Expr.MemberAccess:
        ret placeRoot(kind.owner)
    case nt.Expr.Subscript:
        ret placeRoot(kind.owner)
    case nt.Expr.Unary:
        ret placeRoot(kind.operand)
    case nt.Expr.Move:
        ret placeRoot(kind.operand)
    else:
        ret none
    ..
..

directPlace(expression nt.Expr*) dclr.Decl*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Named: ret value.decl
    else: ret none
    ..
..

isFieldDeclaration(declaration dclr.Decl*) bool:
    if declaration == none: ret false ..
    match declaration.kind as kind:
    case dclr.DeclKind.Field: ret true
    else: ret false
    ..
..

isGlobalStorage(declaration dclr.Decl*) bool:
    if declaration == none: ret false ..
    if declaration.isModuleVariable: ret true ..
    match declaration.kind as kind:
    case dclr.DeclKind.Variable: ret kind.isGlobal
    else: ret false
    ..
..

isGlobalStorageExpression(expression nt.Expr*) bool:
    if isGlobalStorage(placeRoot(expression)): ret true ..
    if expression == none: ret false ..
    match expression as value:
    case nt.Expr.MemberAccess:
        if isGlobalStorage(directPlace(value.member)): ret true ..
        ret isGlobalStorageExpression(value.owner)
    else:
        ret false
    ..
..

isDestructor(a Analyzer*, declaration dclr.Decl*) bool:
    if declaration == none: ret false ..
    # `str.free` lives in the implicit core module, whose source FileCtx is not
    # necessarily present in the user import graph.
    if isStringType(declaration.methodOwnerType):
        match declaration.kind as stringMethod:
        case dclr.DeclKind.Function:
            if stringMethod.name == "str.free": ret true ..
        else:
            ret false
        ..
    ..
    for i := 0 to a.destructorMethods.count():
        method dclr.Decl*
        unsafe: method = a.destructorMethods.data[i] ..
        if sameSafetyDeclaration(method, declaration): ret true ..
    ..
    ret false
..

sameSafetyDeclaration(left dclr.Decl*, right dclr.Decl*) bool:
    if left == right: ret true ..
    if left == none || right == none || left.id != right.id:
        ret false
    ..
    if left.module == right.module: ret true ..
    if left.module == none || right.module == none: ret false ..
    ret strgs.compare(left.module.path, right.module.path)
..

isImplicitStringDestructor(ownerExpression nt.Expr*, memberExpression nt.Expr*) bool:
    match memberExpression as member:
    case nt.Expr.Named:
        if member.name != "free": ret false ..
    else:
        ret false
    ..
    returnType := expressionType(ownerExpression)
    ret isStringType(returnType)
..

cleanupReceiver(a Analyzer*, expression nt.Expr*) !dclr.Decl*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.DirectCall:
        if isDestructor(a, value.decl) && value.args.count() > 0:
            ret placeRoot(try value.args.get(0))
        ..
    case nt.Expr.TemplatedDirectCall:
        if isDestructor(a, value.decl) && value.args.count() > 0:
            ret placeRoot(try value.args.get(0))
        ..
    case nt.Expr.IndirectCall:
        match value.owner as owner:
        case nt.Expr.MemberAccess:
            if isDestructor(a, value.target) || isImplicitStringDestructor(owner.owner, owner.member):
                ret placeRoot(owner.owner)
            ..
        else:
            ret none
        ..
    case nt.Expr.TemplatedIndirectCall:
        match value.owner as owner:
        case nt.Expr.MemberAccess:
            if isDestructor(a, value.target) || isImplicitStringDestructor(owner.owner, owner.member):
                ret placeRoot(owner.owner)
            ..
        else:
            ret none
        ..
    else:
        ret none
    ..
    ret none
..

destructorReceiverExpression(a Analyzer*, expression nt.Expr*) !nt.Expr*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.DirectCall:
        if isDestructor(a, value.decl) && value.args.count() > 0: ret try value.args.get(0) ..
    case nt.Expr.TemplatedDirectCall:
        if isDestructor(a, value.decl) && value.args.count() > 0: ret try value.args.get(0) ..
    case nt.Expr.IndirectCall:
        match value.owner as owner:
        case nt.Expr.MemberAccess:
            if isDestructor(a, value.target) || isImplicitStringDestructor(owner.owner, owner.member): ret owner.owner ..
        else: ret none
        ..
    case nt.Expr.TemplatedIndirectCall:
        match value.owner as owner:
        case nt.Expr.MemberAccess:
            if isDestructor(a, value.target) || isImplicitStringDestructor(owner.owner, owner.member): ret owner.owner ..
        else: ret none
        ..
    else:
        ret none
    ..
    ret none
..

consumeDestructorReceiver(a Analyzer*, flow Flow*, receiver nt.Expr*) !void:
    if receiver == none:
        ret
    ..
    root := placeRoot(receiver)
    if root == none:
        ret
    ..
    match receiver as value:
    case nt.Expr.MemberAccess:
        path := try aggregatePath(receiver)
        if (path == none || path.kind != SafetyPathKind.OPAQUE) && (try hasAggregatePath(flow, root, path)):
            try setAggregateSubtree(flow, root, path, OwnerState.CONSUMED)
            ret
        ..
    else:
        flow = flow
    ..
    try setOwnerState(flow, root, OwnerState.CONSUMED)
    try setAggregateSubtree(flow, root, none, OwnerState.CONSUMED)
..

recordAggregateOwner(a Analyzer*, flow Flow*, declaration dclr.Decl*, valueType nt.Type*, state OwnerState) !void:
    if not gl.SAFETY_FEATURES_ENABLED || declaration == none:
        ret
    ..
    try collectAggregateFields(a, flow, declaration, valueType, none, state, 0)
..

constructorArguments(expression nt.Expr*, declaration dclr.Decl**, arguments nt.NodeArray[nt.Expr*]*) !bool:
    if expression == none:
        ret false
    ..
    match expression as value:
    case nt.Expr.Try:
        ret try constructorArguments(value.call, declaration, arguments)
    case nt.Expr.DirectCall:
        if value.decl != none:
            match value.decl.kind as kind:
            case dclr.DeclKind.Struct:
                unsafe:
                    *declaration = value.decl
                    *arguments = value.args
                ..
                ret true
            case dclr.DeclKind.UnionVariant:
                unsafe:
                    *declaration = value.decl
                    *arguments = value.args
                ..
                ret true
            else:
                ret false
            ..
        ..
        ret false
    case nt.Expr.TemplatedDirectCall:
        if value.decl != none:
            match value.decl.kind as kind:
            case dclr.DeclKind.Struct:
                unsafe:
                    *declaration = value.decl
                    *arguments = value.args
                ..
                ret true
            case dclr.DeclKind.UnionVariant:
                unsafe:
                    *declaration = value.decl
                    *arguments = value.args
                ..
                ret true
            else:
                ret false
            ..
        ..
        ret false
    case nt.Expr.IndirectCall:
        if value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor:
            unsafe:
                *declaration = value.target
                *arguments = value.args
            ..
            ret true
        ..
        ret false
    case nt.Expr.TemplatedIndirectCall:
        if value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor:
            unsafe:
                *declaration = value.target
                *arguments = value.args
            ..
            ret true
        ..
        ret false
    case nt.Expr.InferredStructConstructor:
        unsafe:
            *declaration = value.decl
            *arguments = value.args
        ..
        ret true
    else:
        ret false
    ..
..

constructorValueMayOwn(a Analyzer*, flow Flow*, expression nt.Expr*) !bool:
    if expression == none:
        ret false
    ..
    if ownedResult(expressionType(expression), 0) || freshOwnerExpression(expression) || explicitMove(expression):
        ret true
    ..
    match expression as value:
    case nt.Expr.Named:
        if value.decl != none:
            index u64
            if findFact(flow, value.decl, addrof index):
                state := (try flow.facts.get(index)).state
                ret state == OwnerState.LIVE || state == OwnerState.MAYBE_CONSUMED
            ..
            root := placeRoot(expression)
            path := try aggregatePath(expression)
            if root != none && (try hasAggregatePath(flow, root, path)):
                state := try aggregatePathState(flow, root, path)
                ret state == OwnerState.LIVE || state == OwnerState.MAYBE_CONSUMED
            ..
            aggregateState := try aggregateRootState(flow, value.decl)
            if aggregateState != OwnerState.CONSUMED:
                ret aggregateState == OwnerState.LIVE || aggregateState == OwnerState.MAYBE_CONSUMED
            ..
            if trackedType(a, expressionType(expression), 0):
                match value.decl.kind as declarationKind:
                case dclr.DeclKind.Variable:
                    ret not declarationKind.isConst
                else:
                    ret true
                ..
            ..
        ..
        ret false
    case nt.Expr.Literal:
        ret false
    case nt.Expr.Zero:
        ret false
    else:
        # An unclassified tracked expression may carry an owner. Preserve the
        # cleanup obligation until its ownership effect is known.
        ret trackedType(a, expressionType(expression), 0)
    ..
..

constructorArgumentValue(argument nt.Expr*) nt.Expr*:
    if argument == none: ret none ..
    match argument as value:
    case nt.Expr.Assign: ret value.expr
    else: ret argument
    ..
..

recordAggregateConstructorOwner(a Analyzer*, flow Flow*, root dclr.Decl*, valueType nt.Type*, expression nt.Expr*) !bool:
    if not gl.SAFETY_FEATURES_ENABLED || root == none:
        ret false
    ..
    constructor dclr.Decl* = none
    arguments := nt.emptyExpressionArray()
    if not (try constructorArguments(expression, addrof constructor, addrof arguments)):
        ret false
    ..
    if constructor == none:
        constructor = aggregateDeclaration(valueType, 0)
    ..
    if constructor == none:
        ret false
    ..
    aggregate := aggregateDeclaration(valueType, 0)
    if aggregate == none:
        ret false
    ..
    try collectAggregateFields(a, flow, root, valueType, none, OwnerState.BORROWED, 0)
    match aggregate.kind as kind:
    case dclr.DeclKind.Struct:
        for argumentIndex := 0 to arguments.count():
            argument := try arguments.get(argumentIndex)
            fieldIndex := argumentIndex
            match argument as named:
            case nt.Expr.Assign:
                if named.hasResolvedFieldIndex:
                    fieldIndex = named.resolvedFieldIndex
                else:
                    continue
                ..
            else:
                fieldIndex = argumentIndex
            ..
            if fieldIndex >= kind.fields.count():
                continue
            ..
            fieldDeclaration := try kind.fields.get(fieldIndex)
            match fieldDeclaration.kind as field:
            case dclr.DeclKind.Field:
                if not trackedType(a, field.type, 0):
                    continue
                ..
                path := try newSafetyPath(none, SafetyPathKind.FIELD, fieldDeclaration)
                state := OwnerState.BORROWED
                if try constructorValueMayOwn(a, flow, constructorArgumentValue(argument)):
                    state = OwnerState.LIVE
                ..
                try setAggregateSubtree(flow, root, path, state)
                try setAggregateFact(flow, root, path, state)
                if state == OwnerState.BORROWED:
                    try recordBorrowOrigin(flow, root, fieldDeclaration, constructorArgumentValue(argument))
                ..
            else:
                continue
            ..
        ..
    else:
        ret false
    ..
    ret true
..

recordPointerConstructorOrigins(a Analyzer*, flow Flow*, root dclr.Decl*, valueType nt.Type*, expression nt.Expr*) !void:
    if not gl.SAFETY_FEATURES_ENABLED || root == none:
        ret
    ..
    constructor dclr.Decl* = none
    arguments := nt.emptyExpressionArray()
    if not (try constructorArguments(expression, addrof constructor, addrof arguments)):
        ret
    ..
    if constructor == none:
        constructor = aggregateDeclaration(valueType, 0)
    ..
    if constructor == none:
        ret
    ..
    aggregate := aggregateDeclaration(valueType, 0)
    if aggregate == none:
        ret
    ..
    match aggregate.kind as kind:
    case dclr.DeclKind.Struct:
        for argumentIndex := 0 to arguments.count():
            argument := try arguments.get(argumentIndex)
            fieldIndex := argumentIndex
            match argument as named:
            case nt.Expr.Assign:
                if named.hasResolvedFieldIndex:
                    fieldIndex = named.resolvedFieldIndex
                else:
                    continue
                ..
            else:
                fieldIndex = argumentIndex
            ..
            if fieldIndex >= kind.fields.count():
                continue
            ..
            fieldDeclaration := try kind.fields.get(fieldIndex)
            match fieldDeclaration.kind as field:
            case dclr.DeclKind.Field:
                if pointerOrSlice(field.type):
                    path := try newSafetyPath(none, SafetyPathKind.FIELD, fieldDeclaration)
                    try recordPointerValue(a, flow, root, path, constructorArgumentValue(argument), field.type)
                ..
            else:
                continue
            ..
        ..
    else:
        ret
    ..
..

checkAggregateFieldUse(a Analyzer*, flow Flow*, expression nt.Expr*, root dclr.Decl*, moving bool) !void:
    if not gl.SAFETY_FEATURES_ENABLED || root == none:
        ret
    ..
    path := try aggregatePath(expression)
    if path != none && path.kind == SafetyPathKind.OPAQUE:
        ret
    ..
    if not (try hasAggregatePath(flow, root, path)):
        ret
    ..
    state := try aggregatePathState(flow, root, path)
    if state == OwnerState.CONSUMED:
        try diagnose(a, "OWNERSHIP_USE_AFTER_MOVE", "use of an aggregate field after ownership was transferred", expressionPosition(expression), false)
    elif state == OwnerState.MAYBE_CONSUMED:
        try diagnoseRelated(a, "OWNERSHIP_MAYBE_MOVED", "aggregate field may have been moved on another control-flow path", root.sourcePos, a.file, expressionPosition(expression), true)
    elif moving && state == OwnerState.BORROWED:
        try diagnoseRelated(a, "OWNERSHIP_MOVE_BORROWED", "cannot move a borrowed aggregate field", root.sourcePos, a.file, expressionPosition(expression), true)
    ..
    if moving && state != OwnerState.CONSUMED && state != OwnerState.BORROWED:
        try setAggregateSubtree(flow, root, path, OwnerState.CONSUMED)
    ..
..

sameBoundPlace(left nt.Expr*, right nt.Expr*) bool:
    if left == none || right == none: ret false ..
    match left as leftValue:
    case nt.Expr.Named:
        match right as rightValue:
        case nt.Expr.Named: ret leftValue.decl == rightValue.decl
        else: ret false
        ..
    case nt.Expr.MemberAccess:
        match right as rightValue:
        case nt.Expr.MemberAccess:
            match leftValue.member as leftMember:
            case nt.Expr.Named:
                match rightValue.member as rightMember:
                case nt.Expr.Named:
                    ret leftMember.decl == rightMember.decl && sameBoundPlace(leftValue.owner, rightValue.owner)
                else: ret false
                ..
            else: ret false
            ..
        else: ret false
        ..
    else:
        ret false
    ..
..

sameBoundExpr(left nt.Expr*, right nt.Expr*) bool:
    if left == none || right == none: ret false ..
    if sameBoundPlace(left, right): ret true ..
    match left as leftValue:
    case nt.Expr.Literal:
        match right as rightValue:
        case nt.Expr.Literal:
            match leftValue.literal as leftLiteral:
            case nt.Literal.Number:
                match rightValue.literal as rightLiteral:
                case nt.Literal.Number: ret strgs.compare(leftLiteral.value, rightLiteral.value)
                else: ret false
                ..
            case nt.Literal.HexNumber:
                match rightValue.literal as rightLiteral:
                case nt.Literal.HexNumber: ret strgs.compare(leftLiteral.value, rightLiteral.value)
                else: ret false
                ..
            else: ret false
            ..
        else: ret false
        ..
    case nt.Expr.Binary:
        match right as rightValue:
        case nt.Expr.Binary:
            ret leftValue.op == rightValue.op && sameBoundExpr(leftValue.left, rightValue.left) && sameBoundExpr(leftValue.right, rightValue.right)
        else: ret false
        ..
    case nt.Expr.Unary:
        match right as rightValue:
        case nt.Expr.Unary:
            ret leftValue.op == rightValue.op && sameBoundExpr(leftValue.operand, rightValue.operand)
        else: ret false
        ..
    else:
        ret false
    ..
..

predicateProvesBound(predicate nt.Expr*, index nt.Expr*, extent nt.Expr*) bool:
    if predicate == none: ret false ..
    match predicate as value:
    case nt.Expr.Binary:
        if value.op != tkt.KwType.CMP_LT: ret false ..
        indexMatches := sameBoundExpr(value.left, index)
        if not indexMatches && zeroLiteral(value.left) && zeroLiteral(index): indexMatches = true ..
        ret indexMatches && sameBoundExpr(value.right, extent)
    else:
        ret false
    ..
..

loopIndexProvesBound(context BoundContext*, index nt.Expr*, extent nt.Expr*) bool:
    match index as indexValue:
    case nt.Expr.Named:
        candidate := context
        loop candidate != none:
            if candidate.loopFactsValid && candidate.loopInitialZero && candidate.loopIndex == indexValue.decl && candidate.loopBound != none && sameBoundPlace(candidate.loopBound, extent):
                ret true
            ..
            candidate = candidate.parent
        ..
    else: ret false
    ..
    ret false
..

invalidateLoopBoundFacts(a Analyzer*, assignee nt.Expr*) !void:
    root := directPlace(assignee)
    context := a.boundedContext
    loop context != none:
        if root != none && root == context.loopIndex:
            context.loopFactsValid = false
        ..
        if context.loopBound != none && sameBoundPlace(context.loopBound, assignee):
            context.loopFactsValid = false
        ..
        context = context.parent
    ..
..

invalidateLoopFactsForPointerArgument(a Analyzer*, flow Flow*, argument nt.Expr*) !void:
    if not pointerOrSlice(expressionType(argument)):
        ret
    ..
    source dclr.Decl* = none
    stackSlice := false
    uncertain := false
    understood := try pointerSource(a, flow, argument, addrof source, addrof stackSlice, addrof uncertain)
    context := a.boundedContext
    loop context != none:
        boundRoot := placeRoot(context.loopBound)
        if not understood || uncertain || source == context.loopIndex || (source != none && source == boundRoot):
            context.loopFactsValid = false
        ..
        context = context.parent
    ..
..

checkBoundedSubscript(a Analyzer*, expression nt.Expr*) !void:
    if not gl.SAFETY_FEATURES_ENABLED || not a.strictChecking:
        ret
    ..
    match expression as subscript:
    case nt.Expr.Subscript:
        matchedExtent := false
        proven := false
        position := expressionPosition(subscript.owner)
        context := a.boundedContext
        loop context != none:
            for i := 0 to context.pointers.count():
                pointer := try context.pointers.get(i)
                if sameBoundPlace(pointer, subscript.owner):
                    extent := try context.extents.get(i)
                    matchedExtent = true
                    position = expressionPosition(pointer)
                    predicateContext := a.boundedContext
                    loop predicateContext != none:
                        for j := 0 to predicateContext.predicates.count():
                            if predicateProvesBound(try predicateContext.predicates.get(j), subscript.index, extent):
                                proven = true
                            ..
                        ..
                        predicateContext = predicateContext.parent
                    ..
                    if loopIndexProvesBound(a.boundedContext, subscript.index, extent):
                        proven = true
                    ..
                ..
            ..
            context = context.parent
        ..
        if matchedExtent && not proven:
            try diagnose(a, "BOUNDED_EXTENT_UNPROVEN", "bounded pointer extent has no matching index < extent predicate", position, true)
        ..
    else:
        ret
    ..
..

invalidatePointerFactsForRoot(flow Flow*, root dclr.Decl*) !void:
    if root == none:
        ret
    ..
    index := flow.provenance.count()
    loop index > 0:
        index = index - 1
        fact := try flow.provenance.get(index)
        if fact.destination == root:
            removePointerFact(flow, index)
        ..
    ..
..

invalidatePointerFactsForAggregate(flow Flow*, root dclr.Decl*) !void:
    if root == none:
        ret
    ..
    # A by-value aggregate can contain pointers to other tracked objects. Use
    # each field's established origin to invalidate only the facts reachable
    # through that aggregate. An unknown field origin still requires a full
    # invalidation because its target cannot be identified.
    loop true:
        found := false
        for i := 0 to flow.provenance.count():
            fact := try flow.provenance.get(i)
            if fact.destination == root:
                found = true
                for originIndex := 0 to fact.origins.count():
                    origin := try fact.origins.get(originIndex)
                    if origin.uncertain:
                        flow.provenance.length = 0
                        ret
                    ..
                    if origin.source != none && origin.source != root:
                        try invalidatePointerFactsForRoot(flow, origin.source)
                    ..
                ..
                break
            ..
        ..
        if not found:
            ret
        ..
        # Remove the aggregate field fact that was just followed. It may have
        # shifted when facts rooted at its pointee were removed.
        for i := 0 to flow.provenance.count():
            fact := try flow.provenance.get(i)
            if fact.destination == root:
                removePointerFact(flow, i)
                break
            ..
        ..
    ..
..

invalidatePointerFactsForCall(a Analyzer*, flow Flow*, function dclr.Decl*, arguments nt.NodeArray[nt.Expr*], receiver nt.Expr*) !void:
    if not gl.SAFETY_FEATURES_ENABLED:
        ret
    ..
    if receiver != none:
        if pointerValueType(expressionType(receiver)):
            try invalidatePointerFactsForCallArgument(a, flow, receiver)
        else:
            root := placeRoot(receiver)
            if root != none:
                try invalidatePointerFactsForAggregate(flow, root)
            ..
        ..
    ..
    for i := 0 to arguments.count():
        argument := try arguments.get(i)
        mayMutate := unknownPointerCallTarget(function)
        if not mayMutate:
            mayMutate = try callParameterMutates(a, function, i)
        ..
        if not mayMutate:
            continue
        ..
        if pointerValueType(expressionType(argument)):
            try invalidatePointerFactsForCallArgument(a, flow, argument)
        else:
            root := placeRoot(argument)
            if root != none:
                try invalidatePointerFactsForAggregate(flow, root)
            ..
        ..
    ..
    # A call may write pointer-bearing globals even when it takes no pointer
    # arguments. Drop them only when the callee's body or missing contract
    # permits a global write.
    if try functionMutatesGlobal(a, function):
        index := flow.provenance.count()
        loop index > 0:
            index = index - 1
            fact := try flow.provenance.get(index)
            if isGlobalStorage(fact.destination):
                removePointerFact(flow, index)
            ..
        ..
    ..
..

invalidatePointerFactsForCallArgument(a Analyzer*, flow Flow*, argument nt.Expr*) !void:
    root := placeRoot(argument)
    origins := try pointerOrigins(a, flow, argument, 0)
    defer freePointerOrigins(addrof origins)
    unknownTarget := origins.count() == 0
    for i := 0 to origins.count():
        origin := try origins.get(i)
        if origin.uncertain || origin.stackSlice && origin.source == none:
            unknownTarget = true
        ..
    ..
    if unknownTarget:
        # An unresolved alias may point at any tracked pointer-bearing object.
        flow.provenance.length = 0
        ret
    ..
    try invalidatePointerFactsForRoot(flow, root)
    for i := 0 to origins.count():
        origin := try origins.get(i)
        if origin.source != none:
            try invalidatePointerFactsForRoot(flow, origin.source)
        ..
    ..
..

runCleanupExpression(a Analyzer*, flow Flow*, expression nt.Expr*) !void:
    receiver := try destructorReceiverExpression(a, expression)
    if receiver != none: try consumeDestructorReceiver(a, flow, receiver) ..
    if expression != none: try readExpression(a, flow, expression, false) ..
..

readCallArgument(a Analyzer*, flow Flow*, argument nt.Expr*, expectedOwned bool, constructor bool) !void:
    value := argument
    if constructor:
        match argument as namedArgument:
        case nt.Expr.Assign:
            # A named constructor argument targets a field, not a local.
            value = namedArgument.expr
        else:
        ..
    ..
    if expectedOwned:
        try checkPrototypeCopy(a, expressionType(value), value)
    ..
    try readExpression(a, flow, value, expectedOwned)
..

constructorArgumentOwned(a Analyzer*, declaration dclr.Decl*, argument nt.Expr*, argumentIndex u64) !bool:
    if declaration == none: ret false ..
    fieldIndex := argumentIndex
    match argument as named:
    case nt.Expr.Assign:
        if named.hasResolvedFieldIndex:
            fieldIndex = named.resolvedFieldIndex
        else:
            ret false
        ..
    else:
        fieldIndex = argumentIndex
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        if fieldIndex >= kind.fields.count(): ret false ..
        field := try kind.fields.get(fieldIndex)
        match field.kind as fieldKind:
        case dclr.DeclKind.Field: ret trackedType(a, fieldKind.type, 0)
        else: ret false
        ..
    case dclr.DeclKind.UnionVariant:
        if fieldIndex >= kind.fields.count(): ret false ..
        field := try kind.fields.get(fieldIndex)
        match field.kind as fieldKind:
        case dclr.DeclKind.Field: ret trackedType(a, fieldKind.type, 0)
        else: ret false
        ..
    else:
        ret false
    ..
..

hasPendingDeferredCleanup(a Analyzer*, flow Flow*, declaration dclr.Decl*) !bool:
    for i := 0 to flow.deferred.count():
        action := try flow.deferred.get(i)
        receiver := try cleanupReceiver(a, action.expression)
        if receiver == declaration:
            ret true
        ..
    ..
    ret false
..

checkUse(a Analyzer*, flow Flow*, declaration dclr.Decl*, position org.FilePos) !void:
    index u64
    if not findFact(flow, declaration, addrof index):
        ret
    ..
    fact := try flow.facts.get(index)
    if fact.state == OwnerState.CONSUMED:
        try diagnose(a, "OWNERSHIP_USE_AFTER_MOVE", "use of a value after ownership was transferred", position, false)
    elif fact.state == OwnerState.MAYBE_CONSUMED:
        # Keep uncertain joins visible while the loop and nested-scope solver
        # converges on legacy parity; this state alone is not proof of misuse.
        try diagnoseRelated(a, "OWNERSHIP_MAYBE_MOVED", "value may have been moved on another control-flow path", declaration.sourcePos, a.file, position, true)
    ..
..

boxedPrototypeSource(call nt.Expr*) nt.Expr*:
    match call as value:
    case nt.Expr.IndirectCall:
        if value.callKind == nt.CallKind.ProtoView:
            ret callReceiver(value.owner)
        ..
    case nt.Expr.TemplatedIndirectCall:
        if value.callKind == nt.CallKind.ProtoView:
            ret callReceiver(value.owner)
        ..
    else:
    ..
    ret none
..

checkPrototypeCleanup(a Analyzer*, kind nt.CallKind, owner nt.Expr*) !void:
    if kind != nt.CallKind.ProtoView:
        ret
    ..
    receiver := callReceiver(owner)
    concrete := typeDeclaration(expressionType(receiver), 0)
    if concrete != none && declTracked(a, concrete) && concrete.defaultDestructorDecl == none:
        try diagnose(a, "PROTO_DEFAULT_DESTRUCTOR", "boxing an implementation with a destructor requires a default destructor", expressionPosition(receiver), false)
    ..
..

checkPrototypeCopy(a Analyzer*, destination nt.Type*, source nt.Expr*) !void:
    if not nt.hasBoxedPrototypeField(destination, 0):
        ret
    ..
    if nt.hasBoxedPrototypeField(expressionType(source), 0) && placeRoot(source) != none && not explicitMove(source):
        try diagnose(a, "OWNERSHIP_PROTO_COPY", "transfer a boxed proto with move", expressionPosition(source), false)
    ..
..

readExpression(a Analyzer*, flow Flow*, expression nt.Expr*, moving bool) !void:
    if expression == none:
        ret
    ..
    match expression as value:
    case nt.Expr.Named:
        if value.decl != none:
            if moving:
                if try hasPendingDeferredCleanup(a, flow, value.decl):
                    try diagnoseRelated(a, "OWNERSHIP_TRANSFER_DEFERRED", "value is transferred while a deferred destructor is still pending", value.decl.sourcePos, a.file, value.sourcePos, false)
                ..
                index u64
                if findFact(flow, value.decl, addrof index):
                    fact := try flow.facts.get(index)
                    if fact.state == OwnerState.BORROWED:
                        # Some current generic library APIs intentionally route
                        # borrowed values through unsafe transfer wrappers. Keep
                        # the finding visible for review rather than failing the
                        # compiler until those contracts are modeled explicitly.
                        try diagnoseRelated(a, "OWNERSHIP_MOVE_BORROWED", "cannot move a borrowed value", value.decl.sourcePos, a.file, value.sourcePos, true)
                    elif fact.state == OwnerState.CONSUMED || fact.state == OwnerState.MAYBE_CONSUMED:
                        try checkUse(a, flow, value.decl, value.sourcePos)
                        if fact.state == OwnerState.MAYBE_CONSUMED:
                            # This transfer consumes the value on the current
                            # path even though the join made its prior state
                            # uncertain. Preserve the maybe-moved finding, but
                            # do not later report the same path as a leak.
                            try setOwnerState(flow, value.decl, OwnerState.CONSUMED)
                            try setAggregateSubtree(flow, value.decl, none, OwnerState.CONSUMED)
                        ..
                    else:
                        try setOwnerState(flow, value.decl, OwnerState.CONSUMED)
                        try setAggregateSubtree(flow, value.decl, none, OwnerState.CONSUMED)
                    ..
                elif try hasAggregatePath(flow, value.decl, none):
                    aggregateState := try aggregateRootState(flow, value.decl)
                    if aggregateState == OwnerState.BORROWED:
                        if not (a.borrowTransferAnalyzed && a.borrowTransferRoot == value.decl):
                            try diagnoseRelated(a, "OWNERSHIP_MOVE_BORROWED", "aggregate transfer carries borrowed fields whose backing lifetime is not established", value.decl.sourcePos, a.file, value.sourcePos, true)
                        ..
                        try setAggregateSubtree(flow, value.decl, none, OwnerState.CONSUMED)
                    elif aggregateState == OwnerState.MAYBE_CONSUMED:
                        try diagnoseRelated(a, "OWNERSHIP_MAYBE_MOVED", "aggregate owner may have been moved on another control-flow path", value.decl.sourcePos, a.file, value.sourcePos, true)
                        try setAggregateSubtree(flow, value.decl, none, OwnerState.CONSUMED)
                    elif aggregateState == OwnerState.CONSUMED:
                        try diagnose(a, "OWNERSHIP_USE_AFTER_MOVE", "use of an aggregate after its owned fields were transferred", value.sourcePos, false)
                    else:
                        try setAggregateSubtree(flow, value.decl, none, OwnerState.CONSUMED)
                    ..
                ..
            else:
                try checkUse(a, flow, value.decl, value.sourcePos)
            ..
        ..
    case nt.Expr.Move:
        root := placeRoot(value.operand)
        if root != none && directPlace(value.operand) == none && hasDefaultDestructor(root.declType, 0):
            try diagnose(a, "DEFAULT_DESTRUCTOR_PARTIAL_MOVE", "cannot move part of a value with a default destructor", expressionPosition(expression), false)
        ..
        try readExpression(a, flow, value.operand, true)
    case nt.Expr.MemberAccess:
        root := placeRoot(expression)
        try checkAggregateFieldUse(a, flow, expression, root, moving)
        try readExpression(a, flow, value.owner, false)
    case nt.Expr.Subscript:
        try checkBoundedSubscript(a, expression)
        try readExpression(a, flow, value.owner, false)
        try readExpression(a, flow, value.index, false)
    case nt.Expr.Unary:
        try readExpression(a, flow, value.operand, false)
    case nt.Expr.Binary:
        try readExpression(a, flow, value.left, false)
        try readExpression(a, flow, value.right, false)
    case nt.Expr.DirectCall:
        directDestructor := isDestructor(a, value.decl)
        constructor := value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            try invalidateLoopFactsForPointerArgument(a, flow, argument)
            try checkPointerCallEscape(a, flow, value.decl, i, argument)
            if directDestructor && i == 0:
                try readCallArgument(a, flow, argument, false, constructor)
                try consumeDestructorReceiver(a, flow, argument)
                continue
            ..
            expectedOwned := false
            if value.decl != none:
                match value.decl.kind as target:
                case dclr.DeclKind.Function:
                    if i < target.args.count():
                        formal := try target.args.get(i)
                        expectedOwned = isOwned(formal.declType) || (try callConsumesParameter(a, value.decl, i))
                    ..
                else:
                    if gl.SAFETY_FEATURES_ENABLED && constructor: expectedOwned = try constructorArgumentOwned(a, value.decl, argument, i) ..
                ..
            ..
            if not constructor: try checkBorrowTransferAtCall(a, flow, value.decl, i, argument, expectedOwned) ..
            try readCallArgument(a, flow, argument, expectedOwned, constructor)
            a.borrowTransferRoot = none
            a.borrowTransferAnalyzed = false
        ..
        if not constructor:
            try invalidatePointerFactsForCall(a, flow, value.decl, value.args, none)
            try applyPointerStoreCall(a, flow, expression)
        ..
        try clearPathConditions(flow)
    case nt.Expr.TemplatedDirectCall:
        directDestructor := isDestructor(a, value.decl)
        constructor := value.callKind == nt.CallKind.StructConstructor || value.callKind == nt.CallKind.UnionConstructor
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            try invalidateLoopFactsForPointerArgument(a, flow, argument)
            try checkPointerCallEscape(a, flow, value.decl, i, argument)
            if directDestructor && i == 0:
                try readCallArgument(a, flow, argument, false, constructor)
                try consumeDestructorReceiver(a, flow, argument)
                continue
            ..
            expectedOwned := false
            if value.decl != none:
                match value.decl.kind as target:
                case dclr.DeclKind.Function:
                    if i < target.args.count():
                        formal := try target.args.get(i)
                        expectedOwned = isOwned(formal.declType) || (try callConsumesParameter(a, value.decl, i))
                    ..
                else:
                    if gl.SAFETY_FEATURES_ENABLED && constructor: expectedOwned = try constructorArgumentOwned(a, value.decl, argument, i) ..
                ..
            ..
            if not constructor: try checkBorrowTransferAtCall(a, flow, value.decl, i, argument, expectedOwned) ..
            try readCallArgument(a, flow, argument, expectedOwned, constructor)
            a.borrowTransferRoot = none
            a.borrowTransferAnalyzed = false
        ..
        if not constructor:
            try invalidatePointerFactsForCall(a, flow, value.decl, value.args, none)
            try applyPointerStoreCall(a, flow, expression)
        ..
        try clearPathConditions(flow)
    case nt.Expr.InferredStructConstructor:
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            expectedOwned := false
            if gl.SAFETY_FEATURES_ENABLED:
                expectedOwned = try constructorArgumentOwned(a, value.decl, argument, i)
            ..
            try readCallArgument(a, flow, argument, expectedOwned, true)
        ..
    case nt.Expr.IndirectCall:
        try checkPrototypeCleanup(a, value.callKind, value.owner)
        isStringFree := false
        match value.owner as callOwner:
        case nt.Expr.MemberAccess:
            isStringFree = isImplicitStringDestructor(callOwner.owner, callOwner.member)
        else:
            isStringFree = false
        ..
        if isDestructor(a, value.target) || isStringFree:
            match value.owner as owner:
            case nt.Expr.MemberAccess:
                try consumeDestructorReceiver(a, flow, owner.owner)
            else:
                flow = flow
            ..
        else:
            try readExpression(a, flow, value.owner, false)
        ..
        receiver := callReceiver(value.owner)
        receiverIndex u64
        if receiver != none && pointerOrSlice(expressionType(receiver)) && (try callReceiverFormalIndex(value.target, addrof receiverIndex)):
            try checkPointerCallEscape(a, flow, value.target, receiverIndex, receiver)
        ..
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            try invalidateLoopFactsForPointerArgument(a, flow, argument)
            try checkPointerCallEscape(a, flow, value.target, i, argument)
            expectedOwned := false
            if value.target != none:
                match value.target.kind as target:
                case dclr.DeclKind.Function:
                    if i < target.args.count():
                        formal := try target.args.get(i)
                        expectedOwned = isOwned(formal.declType) || (try callConsumesParameter(a, value.target, i))
                    ..
                else:
                    expectedOwned = false
                ..
            ..
            try checkBorrowTransferAtCall(a, flow, value.target, i, argument, expectedOwned)
            if expectedOwned:
                try checkPrototypeCopy(a, expressionType(argument), argument)
            ..
            try readExpression(a, flow, argument, expectedOwned)
            a.borrowTransferRoot = none
            a.borrowTransferAnalyzed = false
        ..
        try invalidatePointerFactsForCall(a, flow, value.target, value.args, value.owner)
        try applyPointerStoreCall(a, flow, expression)
        try clearPathConditions(flow)
    case nt.Expr.TemplatedIndirectCall:
        try checkPrototypeCleanup(a, value.callKind, value.owner)
        templatedStringFree := false
        match value.owner as callOwner:
        case nt.Expr.MemberAccess:
            templatedStringFree = isImplicitStringDestructor(callOwner.owner, callOwner.member)
        else:
            templatedStringFree = false
        ..
        if isDestructor(a, value.target) || templatedStringFree:
            match value.owner as owner:
            case nt.Expr.MemberAccess:
                try consumeDestructorReceiver(a, flow, owner.owner)
            else:
                flow = flow
            ..
        else:
            try readExpression(a, flow, value.owner, false)
        ..
        receiver := callReceiver(value.owner)
        receiverIndex u64
        if receiver != none && pointerOrSlice(expressionType(receiver)) && (try callReceiverFormalIndex(value.target, addrof receiverIndex)):
            try checkPointerCallEscape(a, flow, value.target, receiverIndex, receiver)
        ..
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            try invalidateLoopFactsForPointerArgument(a, flow, argument)
            try checkPointerCallEscape(a, flow, value.target, i, argument)
            expectedOwned := false
            if value.target != none:
                match value.target.kind as target:
                case dclr.DeclKind.Function:
                    if i < target.args.count():
                        formal := try target.args.get(i)
                        expectedOwned = isOwned(formal.declType) || (try callConsumesParameter(a, value.target, i))
                    ..
                else:
                    expectedOwned = false
                ..
            ..
            try checkBorrowTransferAtCall(a, flow, value.target, i, argument, expectedOwned)
            if expectedOwned:
                try checkPrototypeCopy(a, expressionType(argument), argument)
            ..
            try readExpression(a, flow, argument, expectedOwned)
            a.borrowTransferRoot = none
            a.borrowTransferAnalyzed = false
        ..
        try invalidatePointerFactsForCall(a, flow, value.target, value.args, value.owner)
        try applyPointerStoreCall(a, flow, expression)
        try clearPathConditions(flow)
    case nt.Expr.Try:
        try readExpression(a, flow, value.call, false)
        if isThrowingType(expressionType(value.call), 0):
            try checkThrowingFailure(a, flow, expressionPosition(value.call))
        ..
        source := boxedPrototypeSource(value.call)
        if source != none:
            try readExpression(a, flow, source, true)
            root := directPlace(source)
            if root != none:
                try addOwner(flow, root, OwnerState.CONSUMED, false, none)
            ..
        ..
    case nt.Expr.Assign:
        try checkPrototypeCopy(a, expressionType(value.assignee), value.expr)
        try readExpression(a, flow, value.expr, false)
        try invalidateLoopBoundFacts(a, value.assignee)
        root := directPlace(value.assignee)
        initializingRoot := false
        rootFactIndex u64
        if root != none && findFact(flow, root, addrof rootFactIndex):
            initializingRoot = (try flow.facts.get(rootFactIndex)).state == OwnerState.CONSUMED
        ..
        if root != none: try invalidatePathCondition(flow, root) ..
        if gl.SAFETY_FEATURES_ENABLED:
            try checkPointerStoreEscape(a, flow, value.assignee, value.expr, value.sourcePos)
            try recordAliasedPointerStore(a, flow, value.assignee, value.expr)
        ..
        if root != none:
            try recordPointerValue(a, flow, root, none, value.expr, root.declType)
        elif gl.SAFETY_FEATURES_ENABLED && (pointerOrSlice(expressionType(value.assignee)) || integerAddressType(expressionType(value.assignee), 0)):
            fieldRoot := placeRoot(value.assignee)
            fieldPath := try pointerPlacePath(value.assignee)
            if fieldRoot != none:
                try recordPointerValue(a, flow, fieldRoot, fieldPath, value.expr, expressionType(value.assignee))
            ..
        ..
        if root != none && not isFieldDeclaration(root) && trackedType(a, root.declType, 0):
            index u64
            if findFact(flow, root, addrof index):
                old := try flow.facts.get(index)
                if (old.state == OwnerState.LIVE || old.state == OwnerState.MAYBE_CONSUMED) && not hasDefaultDestructor(root.declType, 0):
                    try diagnose(a, "OWNERSHIP_OVERWRITE", "assignment replaces an owner before it is consumed", value.sourcePos, true)
                ..
            ..
            if isGlobalStorage(root):
                # Ownership stored in module/global storage outlives this
                # function; it is transferred out of the local flow state.
                try setOwnerState(flow, root, OwnerState.CONSUMED)
            elif ownedResult(expressionType(value.expr), 0) || freshOwnerExpression(value.expr) || explicitMove(value.expr) || hasDefaultDestructor(root.declType, 0):
                try addOwner(flow, root, OwnerState.LIVE, false, none)
            else:
                try setOwnerState(flow, root, OwnerState.BORROWED)
            ..
        ..
        if gl.SAFETY_FEATURES_ENABLED && root != none && not isGlobalStorage(root):
            fieldState := OwnerState.BORROWED
            if ownedResult(expressionType(value.expr), 0) || freshOwnerExpression(value.expr) || explicitMove(value.expr) || hasDefaultDestructor(root.declType, 0): fieldState = OwnerState.LIVE ..
            try recordAggregateOwner(a, flow, root, root.declType, fieldState)
        ..
        fieldRoot := placeRoot(value.assignee)
        if gl.SAFETY_FEATURES_ENABLED && fieldRoot != none && not isFieldDeclaration(fieldRoot) && not isGlobalStorage(fieldRoot) && expressionType(value.assignee) != none && trackedType(a, expressionType(value.assignee), 0):
            fieldPath := try aggregatePath(value.assignee)
            if fieldPath == none || fieldPath.kind != SafetyPathKind.OPAQUE:
                if try hasAggregatePath(flow, fieldRoot, fieldPath):
                    oldState := try aggregatePathState(flow, fieldRoot, fieldPath)
                    automaticReplacement := false
                    match value.assignee as target:
                    case nt.Expr.MemberAccess:
                        automaticReplacement = nt.hasBoxedPrototypeField(expressionType(value.assignee), 0)
                    else:
                    ..
                    if oldState == OwnerState.LIVE && not initializingRoot && not automaticReplacement:
                        try diagnose(a, "OWNERSHIP_OVERWRITE", "assignment replaces an owned aggregate field before it is consumed", value.sourcePos, true)
                    ..
                ..
                newState := OwnerState.BORROWED
                if ownedResult(expressionType(value.expr), 0) || freshOwnerExpression(value.expr) || explicitMove(value.expr) || hasDefaultDestructor(expressionType(value.assignee), 0): newState = OwnerState.LIVE ..
                try collectAggregateFields(a, flow, fieldRoot, expressionType(value.assignee), fieldPath, newState, 0)
                try setAggregateFact(flow, fieldRoot, fieldPath, newState)
                if newState == OwnerState.BORROWED:
                    try recordBorrowOrigin(flow, fieldRoot, borrowedField(value.assignee), value.expr)
                ..
            ..
        ..
    case nt.Expr.VarDef:
        if gl.SAFETY_FEATURES_ENABLED && pointerValueType(value.type) && value.decl != none:
            # Bare pointer locals use Magma's zero value until assigned.
            try setPointerFact(flow, value.decl, none, none, false, false)
        ..
        if value.decl != none && trackedType(a, value.type, 0) && (isOwned(value.type) || hasDefaultDestructor(value.type, 0)):
            # A declaration without an initializer creates storage, not an
            # initialized resource. The first assignment establishes ownership.
            try addOwner(flow, value.decl, OwnerState.CONSUMED, false, none)
        ..
    case nt.Expr.VarDefAssign:
        try checkPrototypeCopy(a, value.type, value.assignment)
        aggregateInitialized := try recordAggregateConstructorOwner(a, flow, value.decl, value.type, value.assignment)
        try readExpression(a, flow, value.assignment, false)
        try recordPointerValue(a, flow, value.decl, none, value.assignment, value.type)
        try recordPointerConstructorOrigins(a, flow, value.decl, value.type, value.assignment)
        if value.decl != none && trackedType(a, value.type, 0) && (ownedResult(value.type, 0) || ownedResult(expressionType(value.assignment), 0) || freshOwnerExpression(value.assignment) || explicitMove(value.assignment) || hasDefaultDestructor(value.type, 0)):
            try addOwner(flow, value.decl, OwnerState.LIVE, false, none)
            if not aggregateInitialized:
                try recordAggregateOwner(a, flow, value.decl, value.type, OwnerState.LIVE)
            ..
        elif value.decl != none:
            fieldState := OwnerState.BORROWED
            if ownedResult(value.type, 0) || ownedResult(expressionType(value.assignment), 0) || freshOwnerExpression(value.assignment) || explicitMove(value.assignment) || hasDefaultDestructor(value.type, 0): fieldState = OwnerState.LIVE ..
            if not aggregateInitialized:
                try recordAggregateOwner(a, flow, value.decl, value.type, fieldState)
            ..
        ..
        try recordBorrowedCallResult(a, flow, value.decl, value.assignment)
    case nt.Expr.VarDefAssignDestructure:
        try readExpression(a, flow, value.call, false)
        source := boxedPrototypeSource(value.call)
        if source != none:
            root := directPlace(source)
            if root != none:
                try addOwner(flow, root, OwnerState.MAYBE_CONSUMED, true, value.errorDecl)
            ..
        ..
        # Destructuring a throwing result captures the error value. Control
        # continues so the caller can inspect it; only `try` and `throw`
        # create unconditional error-exit edges.
        if value.valueDecl != none && trackedType(a, value.type, 0) && (ownedResult(value.type, 0) || ownedResult(expressionType(value.call), 0)):
            try addOwner(flow, value.valueDecl, OwnerState.LIVE, true, value.errorDecl)
        ..
    case nt.Expr.Array:
        try readExpression(a, flow, value.length, false)
    case nt.Expr.Return:
        try checkPrototypeCopy(a, expressionType(value.expr), value.expr)
        try checkPointerEscape(a, flow, value.expr, value.sourcePos)
        returnedRoot := placeRoot(value.expr)
        if gl.SAFETY_FEATURES_ENABLED && returnedRoot != none && (try hasAggregatePath(flow, returnedRoot, none)) && (try aggregateRootState(flow, returnedRoot)) == OwnerState.BORROWED && (try returnBorrowSummaryCovers(a, flow, returnedRoot)):
            # The returned borrows are all traced to formal parameters or
            # static storage. Their validity is decided at their call sites.
            a.borrowTransferRoot = returnedRoot
            a.borrowTransferAnalyzed = true
        ..
        if gl.SAFETY_FEATURES_ENABLED:
            if returnedRoot != none:
                for i := 0 to flow.borrowOrigins.count():
                    origin := try flow.borrowOrigins.get(i)
                    if origin.root == returnedRoot:
                        if origin.uncertain:
                            try diagnoseRelated(a, "BORROW_LIFETIME_UNPROVEN", "cannot establish backing storage lifetime for borrowed aggregate field", returnedRoot.sourcePos, a.file, value.sourcePos, true)
                        elif origin.backing != none && not isGlobalStorage(origin.backing) && not (try isCurrentParameter(a, origin.backing)):
                            try diagnoseRelated(a, "BORROW_LIFETIME_VIOLATION", "returned aggregate borrows from storage local to this function", origin.backing.sourcePos, a.file, value.sourcePos, true)
                        ..
                    ..
                ..
            ..
        ..
        shouldMove := a.returnOwned || ownedResult(expressionType(value.expr), 0)
        try readExpression(a, flow, value.expr, shouldMove)
        a.borrowTransferRoot = none
        a.borrowTransferAnalyzed = false
        try checkExit(a, flow, value.sourcePos)
        flow.terminated = true
    case nt.Expr.Throw:
        try readExpression(a, flow, value.expr, false)
        try checkThrowingFailure(a, flow, value.sourcePos)
        flow.terminated = true
    case nt.Expr.NumberCast:
        try readExpression(a, flow, value.operand, false)
    case nt.Expr.InlineLLVM:
        for i := 0 to value.args.count():
            try readExpression(a, flow, value.args.get(i), false)
        ..
    else:
        ret
    ..
..

booleanLiteral(expression nt.Expr*, value bool*) bool:
    if expression == none: ret false ..
    match expression as node:
    case nt.Expr.Literal:
        match node.literal as literal:
        case nt.Literal.Boolean:
            unsafe: *value = literal.value ..
            ret true
        else:
            ret false
        ..
    else:
        ret false
    ..
..

invertPredicate(value u8) u8:
    if value == 1: ret 2 ..
    if value == 2: ret 1 ..
    ret 0
..

zeroLiteral(expression nt.Expr*) bool:
    if expression == none: ret false ..
    match expression as value:
    case nt.Expr.Literal:
        match value.literal as literal:
        case nt.Literal.Number: ret literal.value == "0"
        case nt.Literal.HexNumber: ret literal.value == "0x0"
        else: ret false
        ..
    else:
        ret false
    ..
..

errorCodeField(expression nt.Expr*, errorDecl dclr.Decl*) bool:
    if expression == none: ret false ..
    match expression as value:
    case nt.Expr.MemberAccess:
        if placeRoot(value.owner) != errorDecl: ret false ..
        match value.member as member:
        case nt.Expr.Named: ret member.name == "code" || member.name == "__code"
        else: ret false
        ..
    else:
        ret false
    ..
..

predicateKind(expression nt.Expr*, errorDecl dclr.Decl*) u8:
    if expression == none: ret 0 ..
    match expression as value:
    case nt.Expr.IndirectCall:
        match value.owner as owner:
        case nt.Expr.MemberAccess:
            if placeRoot(owner.owner) != errorDecl: ret 0 ..
            match owner.member as member:
            case nt.Expr.Named:
                if member.name == "ok": ret 1 ..
                if member.name == "nok": ret 2 ..
                ret 0
            else:
                ret 0
            ..
        else:
            ret 0
        ..
    case nt.Expr.Unary:
        if value.op == tkt.KwType.NOT:
            ret invertPredicate(predicateKind(value.operand, errorDecl))
        ..
        ret 0
    case nt.Expr.Binary:
        if value.op == tkt.KwType.CMP_EQ || value.op == tkt.KwType.CMP_NEQ:
            if errorCodeField(value.left, errorDecl) && zeroLiteral(value.right):
                if value.op == tkt.KwType.CMP_EQ: ret 1 ..
                ret 2
            ..
            if errorCodeField(value.right, errorDecl) && zeroLiteral(value.left):
                if value.op == tkt.KwType.CMP_EQ: ret 1 ..
                ret 2
            ..
            success := false
            leftPredicate := predicateKind(value.left, errorDecl)
            if leftPredicate == 0 && booleanLiteral(value.left, addrof success):
                rightPredicate := predicateKind(value.right, errorDecl)
                if rightPredicate != 0:
                    if (value.op == tkt.KwType.CMP_EQ) == success: ret rightPredicate ..
                    ret invertPredicate(rightPredicate)
                ..
            ..
            rightValue := false
            rightPredicate := predicateKind(value.right, errorDecl)
            if rightPredicate == 0 && booleanLiteral(value.right, addrof rightValue):
                if leftPredicate != 0:
                    if (value.op == tkt.KwType.CMP_EQ) == rightValue: ret leftPredicate ..
                    ret invertPredicate(leftPredicate)
                ..
            ..
        ..
        ret 0
    else:
        ret 0
    ..
..

refineConditional(flow Flow*, errorDecl dclr.Decl*, success bool) !void:
    for i := 0 to flow.facts.length:
        fact := try flow.facts.get(i)
        if fact.conditional && fact.condition == errorDecl:
            fact.state = OwnerState.CONSUMED
            if success: fact.state = OwnerState.LIVE ..
            fact.conditional = false
            fact.condition = none
            try flow.facts.set(i, fact)
        ..
    ..
..

mergeFlow(target Flow*, other Flow*) !void:
    if other.terminated:
        ret
    ..
    for i := 0 to target.facts.length:
        left := try target.facts.get(i)
        rightIndex u64
        if findFact(other, left.declaration, addrof rightIndex):
            right := try other.facts.get(rightIndex)
            if left.state != right.state || left.conditional != right.conditional:
                left.state = OwnerState.MAYBE_CONSUMED
                left.conditional = left.conditional || right.conditional
                if left.condition != right.condition: left.condition = none ..
                try target.facts.set(i, left)
            ..
        else:
            if left.state != OwnerState.BORROWED:
                left.state = OwnerState.MAYBE_CONSUMED
                try target.facts.set(i, left)
            ..
        ..
    ..
    for i := 0 to other.facts.length:
        right := try other.facts.get(i)
        leftIndex u64
        if not findFact(target, right.declaration, addrof leftIndex):
            right.state = OwnerState.MAYBE_CONSUMED
            try target.facts.push(right)
        ..
    ..
    try mergeAggregateFacts(target, other)
    try mergeBorrowOrigins(target, other)
    for i := 0 to other.deferred.count():
        action := try other.deferred.get(i)
        found := false
        for j := 0 to target.deferred.count():
            prior := try target.deferred.get(j)
            if prior.expression == action.expression && prior.body == action.body:
                found = true
                break
            ..
        ..
        if not found:
            action.conditional = true
            try target.deferred.pushRight(ctx.alloc, action)
        ..
    ..
    for i := 0 to target.deferred.count():
        prior := try target.deferred.get(i)
        found := false
        for j := 0 to other.deferred.count():
            otherAction := try other.deferred.get(j)
            if prior.expression == otherAction.expression && prior.body == otherAction.body:
                found = true
                break
            ..
        ..
        if not found:
            prior.conditional = true
            try target.deferred.set(i, prior)
        ..
    ..
    for i := 0 to other.onErrors.count():
        action := try other.onErrors.get(i)
        found := false
        for j := 0 to target.onErrors.count():
            prior := try target.onErrors.get(j)
            if prior.expression == action.expression && prior.body == action.body:
                found = true
                break
            ..
        ..
        if not found:
            action.conditional = true
            try target.onErrors.pushRight(ctx.alloc, action)
        ..
    ..
    for i := 0 to target.onErrors.count():
        prior := try target.onErrors.get(i)
        found := false
        for j := 0 to other.onErrors.count():
            otherAction := try other.onErrors.get(j)
            if prior.expression == otherAction.expression && prior.body == otherAction.body:
                found = true
                break
            ..
        ..
        if not found:
            prior.conditional = true
            try target.onErrors.set(i, prior)
        ..
    ..
    if gl.SAFETY_FEATURES_ENABLED:
        for i := 0 to target.provenance.count():
            left := try target.provenance.get(i)
            left.origins = try clonePointerOrigins(left.origins)
            onerror freePointerOrigins(addrof left.origins)
            rightIndex u64
            if findPointerFact(other, left.destination, left.path, addrof rightIndex):
                right := try other.provenance.get(rightIndex)
                try unionPointerOrigins(addrof left.origins, right.origins)
                if left.origins.count() > 1:
                    left.source = none
                    left.stackSlice = false
                    left.uncertain = true
                ..
                if left.source != right.source || left.stackSlice != right.stackSlice || right.uncertain:
                    left.source = none
                    left.stackSlice = left.stackSlice || right.stackSlice
                    left.uncertain = true
                    previous := try target.provenance.get(i)
                    try target.provenance.set(i, left)
                    freePointerOrigins(addrof previous.origins)
                else:
                    previous := try target.provenance.get(i)
                    try target.provenance.set(i, left)
                    freePointerOrigins(addrof previous.origins)
                ..
            else:
                try addPointerOrigin(addrof left.origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                left.source = none
                left.uncertain = true
                previous := try target.provenance.get(i)
                try target.provenance.set(i, left)
                freePointerOrigins(addrof previous.origins)
            ..
            left.origins = nt.emptyNodeArray[PointerOrigin]()
        ..
        for i := 0 to other.provenance.count():
            fact := try other.provenance.get(i)
            factIndex u64
            if not findPointerFact(target, fact.destination, fact.path, addrof factIndex):
                fact.origins = try clonePointerOrigins(fact.origins)
                onerror freePointerOrigins(addrof fact.origins)
                try addPointerOrigin(addrof fact.origins, PointerOrigin(kind=PointerOriginKind.UNKNOWN, source=none, path=none, stackSlice=false, uncertain=true, nullOrigin=false))
                fact.source = none
                fact.uncertain = true
                try target.provenance.pushRight(ctx.alloc, fact)
                fact.origins = nt.emptyNodeArray[PointerOrigin]()
            ..
        ..
    else:
        for i := 0 to other.provenance.count():
            fact := try other.provenance.get(i)
            factIndex u64
            if not findPointerFact(target, fact.destination, fact.path, addrof factIndex):
                fact.origins = try clonePointerOrigins(fact.origins)
                onerror freePointerOrigins(addrof fact.origins)
                try target.provenance.pushRight(ctx.alloc, fact)
                fact.origins = nt.emptyNodeArray[PointerOrigin]()
            ..
        ..
    ..
    try retainCommonPathConditions(target, other)
..

mergeAggregateFacts(target Flow*, other Flow*) !void:
    for i := 0 to target.aggregateFacts.count():
        left := try target.aggregateFacts.get(i)
        rightIndex u64
        if try findAggregateFact(other, left.root, left.path, addrof rightIndex):
            right := try other.aggregateFacts.get(rightIndex)
            if left.state != right.state:
                left.state = OwnerState.MAYBE_CONSUMED
                try target.aggregateFacts.set(i, left)
            ..
        elif left.state != OwnerState.BORROWED:
            left.state = OwnerState.MAYBE_CONSUMED
            try target.aggregateFacts.set(i, left)
        ..
    ..
    for i := 0 to other.aggregateFacts.count():
        right := try other.aggregateFacts.get(i)
        leftIndex u64
        if not (try findAggregateFact(target, right.root, right.path, addrof leftIndex)):
            if right.state != OwnerState.BORROWED: right.state = OwnerState.MAYBE_CONSUMED ..
            try target.aggregateFacts.pushRight(ctx.alloc, right)
        ..
    ..
..

mergeBorrowOrigins(target Flow*, other Flow*) !void:
    for i := 0 to target.borrowOrigins.count():
        left := try target.borrowOrigins.get(i)
        rightIndex u64
        if try findBorrowOrigin(other, left.root, left.field, addrof rightIndex):
            right := try other.borrowOrigins.get(rightIndex)
            if left.backing != right.backing || left.uncertain || right.uncertain:
                left.backing = none
                left.uncertain = true
                try target.borrowOrigins.set(i, left)
            ..
        else:
            left.backing = none
            left.uncertain = true
            try target.borrowOrigins.set(i, left)
        ..
    ..
    for i := 0 to other.borrowOrigins.count():
        right := try other.borrowOrigins.get(i)
        leftIndex u64
        if not (try findBorrowOrigin(target, right.root, right.field, addrof leftIndex)):
            right.backing = none
            right.uncertain = true
            try target.borrowOrigins.pushRight(ctx.alloc, right)
        ..
    ..
..

mergeBranches(target Flow*, left Flow*, right Flow*) !void:
    if left.terminated:
        if right.terminated:
            target.terminated = true
            ret
        ..
        replaceFlow(target, right)
        target.terminated = false
        ret
    ..
    replaceFlow(target, left)
    target.terminated = false
    if not right.terminated:
        try mergeFlow(target, right)
    ..
..

mergeAlternative(target Flow*, other Flow*) !void:
    if target.terminated:
        if other.terminated:
            ret
        ..
        replaceFlow(target, other)
        target.terminated = false
        ret
    ..
    if not other.terminated:
        try mergeFlow(target, other)
    ..
..

hasBreakInCurrentLoop(statement nt.Stmt*) !bool:
    if statement == none:
        ret false
    ..
    match statement as value:
    case nt.Stmt.Break:
        ret true
    case nt.Stmt.Body:
        for i := 0 to value.statements.count():
            if try hasBreakInCurrentLoop(value.statements.get(i)):
                ret true
            ..
        ..
    case nt.Stmt.If:
        bodyHasBreak := try hasBreakInCurrentLoop(value.body)
        nextHasBreak := try hasBreakInCurrentLoop(value.next)
        ret bodyHasBreak || nextHasBreak
    case nt.Stmt.Elif:
        bodyHasBreak := try hasBreakInCurrentLoop(value.body)
        nextHasBreak := try hasBreakInCurrentLoop(value.next)
        ret bodyHasBreak || nextHasBreak
    case nt.Stmt.Else:
        ret try hasBreakInCurrentLoop(value.body)
    case nt.Stmt.Match:
        for i := 0 to value.cases.count():
            if try hasBreakInCurrentLoop((try value.cases.get(i)).body): ret true ..
        ..
        ret try hasBreakInCurrentLoop(value.elseBody)
    case nt.Stmt.Bounded:
        ret try hasBreakInCurrentLoop(value.body)
    case nt.Stmt.Unsafe:
        ret try hasBreakInCurrentLoop(value.body)
    case nt.Stmt.Loop:
        # A break nested in another loop exits that loop, not this one.
        ret false
    case nt.Stmt.ForLoop:
        ret false
    else:
        ret false
    ..
    ret false
..

checkStatement(a Analyzer*, flow Flow*, statement nt.Stmt*) !void:
    if statement == none || flow.terminated:
        ret
    ..
    match statement as value:
    case nt.Stmt.Body:
        priorScope := a.scope
        if value.scope != none: a.scope = value.scope.id ..
        for i := 0 to value.statements.count():
            try checkStatement(a, flow, value.statements.get(i))
        ..
        if not flow.terminated && value.scope != none:
            try unwindScope(a, flow, value.scope.id, try statementPosition(statement))
        ..
        a.scope = priorScope
    case nt.Stmt.Expression:
        if isDiscardedOwner(value.expr):
            position := org.FilePos(line=0, column=0)
            match value.expr as discarded:
            case nt.Expr.DirectCall: position = discarded.sourcePos
            case nt.Expr.TemplatedDirectCall: position = discarded.sourcePos
            case nt.Expr.IndirectCall: position = discarded.sourcePos
            case nt.Expr.TemplatedIndirectCall: position = discarded.sourcePos
            case nt.Expr.InferredStructConstructor: position = discarded.sourcePos
            else: position = position
            ..
            try diagnose(a, "OWNERSHIP_DISCARDED_RESULT", "owned result is discarded without being consumed", position, true)
        ..
        try readExpression(a, flow, value.expr, false)
    case nt.Stmt.Break:
        flow.terminated = true
    case nt.Stmt.Continue:
        flow.terminated = true
    case nt.Stmt.Defer:
        # Deferred calls run at scope exit. The legacy behavior is retained by
        # leaving them registered for the exit checker added below.
        try flow.deferred.pushRight(ctx.alloc, DeferAction(expression=value.expr, body=value.body, conditional=false, scope=a.scope))
    case nt.Stmt.OnError:
        try flow.onErrors.pushRight(ctx.alloc, ErrorAction(expression=value.expr, body=value.body, conditional=false, scope=a.scope))
    case nt.Stmt.Unsafe:
        if value.body != none: try checkStatement(a, flow, value.body) ..
        if value.expr != none: try readExpression(a, flow, value.expr, false) ..
    case nt.Stmt.Bounded:
        for i := 0 to value.predicates.count(): try readExpression(a, flow, value.predicates.get(i), false) ..
        for i := 0 to value.pointers.count():
            try readExpression(a, flow, value.pointers.get(i), false)
            try readExpression(a, flow, value.extents.get(i), false)
        ..
        previousBoundContext := a.boundedContext
        currentBoundContext := BoundContext(parent=previousBoundContext, predicates=value.predicates, pointers=value.pointers, extents=value.extents, loopIndex=none, loopBound=none, loopInitialZero=false, loopFactsValid=false)
        a.boundedContext = addrof currentBoundContext
        defer a.boundedContext = previousBoundContext
        try checkStatement(a, flow, value.body)
    case nt.Stmt.If:
        try readExpression(a, flow, value.condition, false)
        thenFlow := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof thenFlow)
        elseFlow := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof elseFlow)
        conditionValue := try knownPathCondition(flow, value.condition)
        if conditionValue == 0: thenFlow.terminated = true ..
        if conditionValue == 1: elseFlow.terminated = true ..
        if not thenFlow.terminated: try constrainPath(addrof thenFlow, value.condition, true) ..
        if not elseFlow.terminated: try constrainPath(addrof elseFlow, value.condition, false) ..
        for i := 0 to thenFlow.facts.length:
            fact := try thenFlow.facts.get(i)
            if fact.conditional:
                predicate := predicateKind(value.condition, fact.condition)
                if predicate == 1: try refineConditional(addrof thenFlow, fact.condition, true) ..
                if predicate == 2: try refineConditional(addrof thenFlow, fact.condition, false) ..
                if predicate == 1: try refineConditional(addrof elseFlow, fact.condition, false) ..
                if predicate == 2: try refineConditional(addrof elseFlow, fact.condition, true) ..
            ..
        ..
        try checkStatement(a, addrof thenFlow, value.body)
        try checkStatement(a, addrof elseFlow, value.next)
        try mergeBranches(flow, addrof thenFlow, addrof elseFlow)
    case nt.Stmt.Elif:
        try readExpression(a, flow, value.condition, false)
        thenFlow := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof thenFlow)
        elseFlow := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof elseFlow)
        conditionValue := try knownPathCondition(flow, value.condition)
        if conditionValue == 0: thenFlow.terminated = true ..
        if conditionValue == 1: elseFlow.terminated = true ..
        if not thenFlow.terminated: try constrainPath(addrof thenFlow, value.condition, true) ..
        if not elseFlow.terminated: try constrainPath(addrof elseFlow, value.condition, false) ..
        try checkStatement(a, addrof thenFlow, value.body)
        try checkStatement(a, addrof elseFlow, value.next)
        try mergeBranches(flow, addrof thenFlow, addrof elseFlow)
    case nt.Stmt.Else:
        try checkStatement(a, flow, value.body)
    case nt.Stmt.Loop:
        try readExpression(a, flow, value.condition, false)
        body := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof body)
        conditionState := try knownPathCondition(flow, value.condition)
        if conditionState == 0: body.terminated = true ..
        if not body.terminated: try constrainPath(addrof body, value.condition, true) ..
        try checkStatement(a, addrof body, value.body)
        if conditionState == 1 && not (try hasBreakInCurrentLoop(value.body)):
            # A known-true loop without a break has no normal scope exit.
            # Merging the pre-loop state here invents a zero-iteration path.
            flow.terminated = true
        else:
            try mergeFlow(flow, addrof body)
        ..
    case nt.Stmt.ForLoop:
        try readExpression(a, flow, value.bound, false)
        body := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof body)
        previousBoundContext := a.boundedContext
        loopDeclaration dclr.Decl* = none
        loopInitialZero := false
        match value.index as loopValue:
        case nt.Expr.VarDefAssign:
            loopDeclaration = loopValue.decl
            loopInitialZero = zeroLiteral(loopValue.assignment)
        else:
            loopDeclaration = none
        ..
        loopContext := BoundContext(parent=previousBoundContext, predicates=nt.emptyExpressionArray(), pointers=nt.emptyExpressionArray(), extents=nt.emptyExpressionArray(), loopIndex=loopDeclaration, loopBound=value.bound, loopInitialZero=loopInitialZero, loopFactsValid=true)
        a.boundedContext = addrof loopContext
        defer a.boundedContext = previousBoundContext
        try checkStatement(a, addrof body, value.body)
        try mergeFlow(flow, addrof body)
    case nt.Stmt.Match:
        try readExpression(a, flow, value.expression, false)
        if value.bindingDecl != none && pointerValueType(value.bindingDecl.declType):
            try recordPointerValue(a, flow, value.bindingDecl, none, value.expression, value.bindingDecl.declType)
        ..
        merged := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof merged)
        hasMergedBranch := value.elseBody == none
        allBranchesTerminated := value.elseBody != none
        for i := 0 to value.cases.count():
            branch := try cloneFlowFromPointer(flow)
            defer freeFlow(addrof branch)
            item := try value.cases.get(i)
            try checkStatement(a, addrof branch, item.body)
            if not branch.terminated: allBranchesTerminated = false ..
            if hasMergedBranch:
                try mergeAlternative(addrof merged, addrof branch)
            else:
                replaceFlow(addrof merged, addrof branch)
                hasMergedBranch = true
            ..
        ..
        if value.elseBody != none:
            branch := try cloneFlowFromPointer(flow)
            defer freeFlow(addrof branch)
            try checkStatement(a, addrof branch, value.elseBody)
            if not branch.terminated: allBranchesTerminated = false ..
            if hasMergedBranch:
                try mergeAlternative(addrof merged, addrof branch)
            else:
                replaceFlow(addrof merged, addrof branch)
                hasMergedBranch = true
            ..
        ..
        replaceFlow(flow, addrof merged)
        flow.terminated = allBranchesTerminated
    else:
        ret
    ..
..

typeDeclaration(value nt.Type*, depth u64) dclr.Decl*:
    if value == none || depth > 32: ret none ..
    match value as kind:
    case nt.Type.Named: ret kind.decl
    case nt.Type.Owned: ret typeDeclaration(kind.ofType, depth + 1)
    case nt.Type.Pointer: ret typeDeclaration(kind.toType, depth + 1)
    case nt.Type.Templated: ret typeDeclaration(kind.owner, depth + 1)
    case nt.Type.Throwing: ret typeDeclaration(kind.ofType, depth + 1)
    else: ret none
    ..
..

hasDefaultDestructor(value nt.Type*, depth u64) bool:
    if value == none || depth > 32 || not gl.SAFETY_FEATURES_ENABLED: ret false ..
    match value as kind:
    case nt.Type.Named:
        if kind.decl == none: ret false ..
        if kind.decl.defaultDestructorDecl != none: ret true ..
        match kind.decl.kind as declarationKind:
        case dclr.DeclKind.Alias:
            ret hasDefaultDestructor(declarationKind.target, depth + 1)
        else:
            ret false
        ..
    case nt.Type.Owned:
        ret nt.isPrototypeValue(kind.ofType, 0) || hasDefaultDestructor(kind.ofType, depth + 1)
    case nt.Type.Templated: ret hasDefaultDestructor(kind.owner, depth + 1)
    case nt.Type.Throwing: ret hasDefaultDestructor(kind.ofType, depth + 1)
    else: ret false
    ..
..

registerDestructor(a Analyzer*, declaration dclr.Decl*) !void:
    for i := 0 to a.destructorMethods.count():
        existing dclr.Decl*
        unsafe: existing = a.destructorMethods.data[i] ..
        if existing == declaration:
            ret
        ..
    ..
    try a.destructorMethods.pushRight(ctx.alloc, declaration)
    owner := typeDeclaration(declaration.methodOwnerType, 0)
    if owner != none:
        found := false
        for i := 0 to a.destructible.count():
            existing dclr.Decl*
            unsafe: existing = a.destructible.data[i] ..
            if existing == owner: found = true ..
        ..
        if not found: try a.destructible.pushRight(ctx.alloc, owner) ..
    ..
..

collectDestructors(a Analyzer*, root nt.Root*) !void:
    for i := 0 to root.statements.count():
        statement := try root.statements.get(i)
        match statement as value:
        case nt.GlobalStmt.Function:
            if value.header.decl != none:
                try collectPointerSummary(a, value.header.decl, value.header, value.body, false, nt.emptyTypeArray())
            ..
        case nt.GlobalStmt.Method:
            match value.methodBody as method:
            case nt.GlobalStmt.Function:
                if method.isDestructor && method.header.decl != none:
                    try registerDestructor(a, method.header.decl)
                ..
                if method.header.decl != none:
                    try collectPointerSummary(a, method.header.decl, method.header, method.body, false, nt.emptyTypeArray())
                ..
            else: continue
            ..
        else: continue
        ..
    ..
..

recordPointerOriginReturn(a Analyzer*, summary PointerSummary*, header nt.Header*, origins nt.NodeArray[PointerOrigin]) !void:
    for originIndex := 0 to origins.count():
        origin := try origins.get(originIndex)
        if origin.kind == PointerOriginKind.FORWARDED_UNKNOWN:
            summary.returnsForwardedUnknown = true
        elif origin.uncertain:
            summary.ambiguous = true
            if origin.kind == PointerOriginKind.PARAMETER || origin.kind == PointerOriginKind.ADDRESS_PARAMETER:
                # Keep the carrier path in the summary. A caller fact can
                # replace this unresolved pointer payload with its actual
                # origin alternatives at the call site.
                if origin.path == none:
                    try addReturnedParameter(summary, origin.source)
                else:
                    try addReturnedParameterPath(summary, origin.source, origin.path)
                ..
            else:
                summary.unknownOrigin = true
            ..
        elif origin.kind == PointerOriginKind.EXTERNAL:
            externalOwnedResult := false
            if header != none && header.decl != none:
                match header.decl.kind as functionKind:
                case dclr.DeclKind.Function: externalOwnedResult = ownedPointerResult(functionKind.returnType, 0)
                else: externalOwnedResult = false
                ..
            ..
            if externalOwnedResult:
                summary.returnsAllocation = true
            else:
                summary.returnsExternalStorage = true
            ..
        elif origin.kind == PointerOriginKind.NULL_POINTER || origin.nullOrigin:
            summary.returnsNull = true
        elif origin.kind == PointerOriginKind.ALLOCATION:
            summary.returnsAllocation = true
        elif origin.kind == PointerOriginKind.PARAMETER || origin.kind == PointerOriginKind.ADDRESS_PARAMETER:
            if origin.path == none:
                try addReturnedParameter(summary, origin.source)
            else:
                try addReturnedParameterPath(summary, origin.source, origin.path)
            ..
        elif origin.stackSlice || (origin.source != none && (try localStorage(origin.source))):
            summary.returnsStackStorage = true
            if summary.stackSource == none: summary.stackSource = origin.source ..
        elif origin.source != none && isGlobalStorage(origin.source):
            summary.returnsGlobalStorage = true
        elif origin.source == none:
            summary.returnsGlobalStorage = true
        else:
            matchedParameter := false
            if header != none:
                for i := 0 to header.fields.count():
                    match try header.fields.get(i) as parameter:
                    case nt.Expr.VarDef:
                        if parameter.decl == origin.source && (pointerValueType(parameter.type) || integerAddressType(parameter.type, 0)):
                            try addReturnedParameter(summary, parameter.decl)
                            matchedParameter = true
                            break
                        ..
                    else:
                        continue
                    ..
                ..
            ..
            if not matchedParameter:
                summary.ambiguous = true
                summary.unknownOrigin = true
            ..
        ..
    ..
..

newPointerSummaryFlow() Flow:
    ret Flow(facts=emptyFacts(), booleanFacts=nt.emptyNodeArray[BooleanPathFact](), aggregateFacts=nt.emptyNodeArray[AggregateFieldFact](), borrowOrigins=nt.emptyNodeArray[BorrowOriginFact](), deferred=nt.emptyNodeArray[DeferAction](), onErrors=nt.emptyNodeArray[ErrorAction](), provenance=nt.emptyNodeArray[PointerFact](), terminated=false)
..

freePointerSummary(summary PointerSummary*) void:
    if summary.returnedParameters.data != none: ctx.alloc.free(summary.returnedParameters.data) ..
    if summary.returnedParameterPaths.data != none: ctx.alloc.free(summary.returnedParameterPaths.data) ..
    for i := 0 to summary.storedPointers.count():
        fact PointerStoreFact
        unsafe: fact = summary.storedPointers.data[i] ..
        freePointerOrigins(addrof fact.origins)
    ..
    if summary.storedPointers.data != none: ctx.alloc.free(summary.storedPointers.data) ..
    summary.returnedParameters = nt.emptyNodeArray[dclr.Decl*]()
    summary.returnedParameterPaths = nt.emptyNodeArray[ReturnedParameterPath]()
    summary.storedPointers = nt.emptyNodeArray[PointerStoreFact]()
..

addPointerStoreSummary(summary PointerSummary*, parameter dclr.Decl*, path SafetyPathNode*, origins nt.NodeArray[PointerOrigin]) !void:
    storedOrigins := try clonePointerOrigins(origins)
    defer freePointerOrigins(addrof storedOrigins)
    try summary.storedPointers.pushRight(ctx.alloc, PointerStoreFact(parameter=parameter, path=path, origins=storedOrigins))
    storedOrigins = nt.emptyNodeArray[PointerOrigin]()
..

copyPointerSummaryFlow(target Flow*, source Flow*) void:
    freePointerFacts(addrof target.provenance)
    unsafe:
        target.provenance = move source.provenance
        source.provenance = nt.emptyNodeArray[PointerFact]()
        target.terminated = source.terminated
    ..
..

scanPointerReturnFlow(a Analyzer*, summary PointerSummary*, header nt.Header*, statement nt.Stmt*, flow Flow*) !void:
    if statement == none || flow.terminated:
        ret
    ..
    match statement as value:
    case nt.Stmt.Body:
        for i := 0 to value.statements.count():
            try scanPointerReturnFlow(a, summary, header, try value.statements.get(i), flow)
            if flow.terminated:
                break
            ..
        ..
    case nt.Stmt.Expression:
        match value.expr as expression:
        case nt.Expr.Return:
            if pointerValueType(expressionType(expression.expr)):
                origins := try pointerOrigins(a, flow, expression.expr, 0)
                defer freePointerOrigins(addrof origins)
                try recordPointerOriginReturn(a, summary, header, origins)
            elif integerAddressType(expressionType(expression.expr), 0):
                origins := try addressOrigins(a, flow, expression.expr, 0)
                defer freePointerOrigins(addrof origins)
                if origins.count() > 0:
                    try recordPointerOriginReturn(a, summary, header, origins)
                ..
            ..
            flow.terminated = true
        case nt.Expr.Assign:
            if pointerOrSlice(expressionType(expression.assignee)) || integerAddressType(expressionType(expression.assignee), 0):
                try recordAliasedPointerStore(a, flow, value.expr, expression.expr)
                root := directPlace(expression.assignee)
                if root != none:
                    try recordPointerValue(a, flow, root, none, expression.expr, root.declType)
                else:
                    root = placeRoot(expression.assignee)
                    path := try pointerPlacePath(expression.assignee)
                    if root != none:
                        try recordPointerValue(a, flow, root, path, expression.expr, expressionType(expression.assignee))
                    ..
                ..
            ..
        case nt.Expr.VarDefAssign:
            try recordPointerValue(a, flow, expression.decl, none, expression.assignment, expression.type)
            try recordPointerConstructorOrigins(a, flow, expression.decl, expression.type, expression.assignment)
        case nt.Expr.VarDef:
            if pointerValueType(expression.type) && expression.decl != none:
                try setPointerFact(flow, expression.decl, none, none, false, false)
            ..
        case nt.Expr.DirectCall:
            try applyPointerStoreCall(a, flow, value.expr)
        case nt.Expr.TemplatedDirectCall:
            try applyPointerStoreCall(a, flow, value.expr)
        case nt.Expr.IndirectCall:
            try applyPointerStoreCall(a, flow, value.expr)
        case nt.Expr.TemplatedIndirectCall:
            try applyPointerStoreCall(a, flow, value.expr)
        case nt.Expr.Try:
            try applyPointerStoreCall(a, flow, value.expr)
        else:
            ret
        ..
    case nt.Stmt.If:
        left := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof left)
        right := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof right)
        try scanPointerReturnFlow(a, summary, header, value.body, addrof left)
        if value.next != none:
            try scanPointerReturnFlow(a, summary, header, value.next, addrof right)
        ..
        try mergeAlternative(addrof left, addrof right)
        copyPointerSummaryFlow(flow, addrof left)
    case nt.Stmt.Elif:
        left := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof left)
        right := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof right)
        try scanPointerReturnFlow(a, summary, header, value.body, addrof left)
        if value.next != none:
            try scanPointerReturnFlow(a, summary, header, value.next, addrof right)
        ..
        try mergeAlternative(addrof left, addrof right)
        copyPointerSummaryFlow(flow, addrof left)
    case nt.Stmt.Else:
        try scanPointerReturnFlow(a, summary, header, value.body, flow)
    case nt.Stmt.Loop:
        bodyFlow := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof bodyFlow)
        try scanPointerReturnFlow(a, summary, header, value.body, addrof bodyFlow)
        try mergeAlternative(addrof bodyFlow, flow)
        copyPointerSummaryFlow(flow, addrof bodyFlow)
    case nt.Stmt.ForLoop:
        bodyFlow := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof bodyFlow)
        try scanPointerReturnFlow(a, summary, header, value.body, addrof bodyFlow)
        try mergeAlternative(addrof bodyFlow, flow)
        copyPointerSummaryFlow(flow, addrof bodyFlow)
    case nt.Stmt.Match:
        if value.bindingDecl != none && pointerValueType(value.bindingDecl.declType):
            try recordPointerValue(a, flow, value.bindingDecl, none, value.expression, value.bindingDecl.declType)
        ..
        merged := try cloneFlowFromPointer(flow)
        defer freeFlow(addrof merged)
        merged.terminated = true
        for i := 0 to value.cases.count():
            branch := try cloneFlowFromPointer(flow)
            defer freeFlow(addrof branch)
            try scanPointerReturnFlow(a, summary, header, (try value.cases.get(i)).body, addrof branch)
            try mergeAlternative(addrof merged, addrof branch)
        ..
        if value.elseBody != none:
            branch := try cloneFlowFromPointer(flow)
            defer freeFlow(addrof branch)
            try scanPointerReturnFlow(a, summary, header, value.elseBody, addrof branch)
            try mergeAlternative(addrof merged, addrof branch)
        else:
            try mergeAlternative(addrof merged, flow)
        ..
        copyPointerSummaryFlow(flow, addrof merged)
    case nt.Stmt.Bounded:
        try scanPointerReturnFlow(a, summary, header, value.body, flow)
    case nt.Stmt.Unsafe:
        try scanPointerReturnFlow(a, summary, header, value.body, flow)
    case nt.Stmt.OnError:
        try scanPointerReturnFlow(a, summary, header, value.body, flow)
    case nt.Stmt.Defer:
        try scanPointerReturnFlow(a, summary, header, value.body, flow)
    else:
        ret
    ..
..

collectPointerSummary(a Analyzer*, function dclr.Decl*, header nt.Header*, body nt.Stmt*, specialized bool, typeArgs nt.NodeArray[nt.Type*]) !void:
    if function == none || body == none:
        ret
    ..
    if isTemplatedHeader(header) && not specialized:
        ret
    ..
    ownedPointerReturn := false
    match function.kind as functionKind:
    case dclr.DeclKind.Function:
        ownedPointerReturn = ownedPointerResult(functionKind.returnType, 0)
    else:
        ret
    ..
    summary := PointerSummary(function=function, analyzedHeader=header, typeArgs=typeArgs, returnedParameter=none, returnedParameters=nt.emptyNodeArray[dclr.Decl*](), returnedParameterPaths=nt.emptyNodeArray[ReturnedParameterPath](), storedPointers=nt.emptyNodeArray[PointerStoreFact](), stackSource=none, returnsStackStorage=false, returnsGlobalStorage=false, returnsAllocation=false, returnsExternalStorage=false, returnsNull=false, returnsForwardedUnknown=false, ambiguous=false, unknownOrigin=false)
    defer freePointerSummary(addrof summary)
    flow := newPointerSummaryFlow()
    defer freeFlow(addrof flow)
    priorHeader := a.currentHeader
    priorSummary := a.currentPointerSummary
    defer a.currentHeader = priorHeader
    defer a.currentPointerSummary = priorSummary
    a.currentHeader = header
    a.currentPointerSummary = function
    try scanPointerReturnFlow(a, addrof summary, header, body, addrof flow)
    if header != none:
        for factIndex := 0 to flow.provenance.count():
            fact := try flow.provenance.get(factIndex)
            # Method receivers are registered separately from explicit header
            # fields. Preserve receiver-relative stores in the summary too.
            if function.receiverDecl != none && function.receiverDecl == fact.destination:
                try addPointerStoreSummary(addrof summary, function.receiverDecl, fact.path, fact.origins)
            ..
            for parameterIndex := 0 to header.fields.count():
                match try header.fields.get(parameterIndex) as parameter:
                case nt.Expr.VarDef:
                    if parameter.decl == fact.destination:
                        try addPointerStoreSummary(addrof summary, parameter.decl, fact.path, fact.origins)
                    ..
                else:
                    continue
                ..
            ..
        ..
    ..
    if gl.SAFETY_FEATURES_ENABLED && ownedPointerReturn && summary.unknownOrigin && not summary.returnsStackStorage:
        # `$T*` is Magma's ownership-transfer contract. When the body crosses
        # an opaque backend allocator, preserve the declared owned-storage
        # origin rather than tying it to a platform-specific external symbol.
        # A body-proven local alternative remains local and is never cleared by
        # this contract.
        summary.returnsAllocation = true
        summary.unknownOrigin = false
    ..
    originClasses i64 = 0
    if summary.returnsStackStorage: originClasses = originClasses + 1 ..
    if gl.SAFETY_FEATURES_ENABLED && (summary.returnsGlobalStorage || summary.returnsAllocation): originClasses = originClasses + 1 ..
    if gl.SAFETY_FEATURES_ENABLED && (summary.returnedParameters.count() > 0 || summary.returnedParameterPaths.count() > 0): originClasses = originClasses + 1 ..
    if gl.SAFETY_FEATURES_ENABLED && originClasses > 1:
        summary.ambiguous = true
    ..
        if summary.returnedParameter != none || summary.returnedParameters.count() > 0 || summary.returnedParameterPaths.count() > 0 || summary.storedPointers.count() > 0 || summary.returnsStackStorage || (gl.SAFETY_FEATURES_ENABLED && (summary.returnsGlobalStorage || summary.returnsAllocation || summary.returnsExternalStorage || summary.returnsNull || summary.returnsForwardedUnknown || summary.ambiguous)):
        for i := 0 to a.pointerSummaries.count():
            previous := try a.pointerSummaries.get(i)
            if previous.function == function && previous.analyzedHeader == header && (try sameSpecialization(previous, function, typeArgs)):
                sameParameters := previous.returnedParameters.count() == summary.returnedParameters.count()
                if sameParameters && not (try sameDeclArrayInOrder(previous.returnedParameters, summary.returnedParameters)):
                    for parameterIndex := 0 to previous.returnedParameters.count():
                        found := false
                        parameter := try previous.returnedParameters.get(parameterIndex)
                        for otherIndex := 0 to summary.returnedParameters.count():
                            if try summary.returnedParameters.get(otherIndex) == parameter: found = true ..
                        ..
                        if not found: sameParameters = false ..
                    ..
                ..
                sameParameterPaths := previous.returnedParameterPaths.count() == summary.returnedParameterPaths.count()
                if sameParameterPaths && not (try sameReturnedParameterPathsInOrder(previous.returnedParameterPaths, summary.returnedParameterPaths)):
                    for pathIndex := 0 to previous.returnedParameterPaths.count():
                        found := false
                        priorPath := try previous.returnedParameterPaths.get(pathIndex)
                        for otherIndex := 0 to summary.returnedParameterPaths.count():
                            candidate := try summary.returnedParameterPaths.get(otherIndex)
                            if candidate.parameter == priorPath.parameter && sameSafetyPath(candidate.path, priorPath.path): found = true ..
                        ..
                        if not found: sameParameterPaths = false ..
                    ..
                ..
                sameStores := previous.storedPointers.count() == summary.storedPointers.count()
                if sameStores && not (try samePointerStoresInOrder(previous.storedPointers, summary.storedPointers)):
                    for storeIndex := 0 to previous.storedPointers.count():
                        priorStore := try previous.storedPointers.get(storeIndex)
                        found := false
                        for otherIndex := 0 to summary.storedPointers.count():
                            nextStore := try summary.storedPointers.get(otherIndex)
                            if priorStore.parameter == nextStore.parameter && sameSafetyPath(priorStore.path, nextStore.path) && priorStore.origins.count() == nextStore.origins.count():
                                equalOrigins := true
                                for originIndex := 0 to priorStore.origins.count():
                                    priorOrigin := try priorStore.origins.get(originIndex)
                                    originFound := false
                                    for nextOriginIndex := 0 to nextStore.origins.count():
                                        if samePointerOrigin(priorOrigin, try nextStore.origins.get(nextOriginIndex)): originFound = true ..
                                    ..
                                    if not originFound: equalOrigins = false ..
                                ..
                                if equalOrigins: found = true ..
                            ..
                        ..
                        if not found: sameStores = false ..
                    ..
                ..
                if previous.returnedParameter != summary.returnedParameter || not sameParameters || not sameParameterPaths || not sameStores || previous.stackSource != summary.stackSource || previous.returnsStackStorage != summary.returnsStackStorage || previous.returnsGlobalStorage != summary.returnsGlobalStorage || previous.returnsAllocation != summary.returnsAllocation || previous.returnsExternalStorage != summary.returnsExternalStorage || previous.returnsNull != summary.returnsNull || previous.returnsForwardedUnknown != summary.returnsForwardedUnknown || previous.ambiguous != summary.ambiguous || previous.unknownOrigin != summary.unknownOrigin:
                    try a.pointerSummaries.set(i, summary)
                    freePointerSummary(addrof previous)
                    summary.returnedParameters = nt.emptyNodeArray[dclr.Decl*]()
                    summary.returnedParameterPaths = nt.emptyNodeArray[ReturnedParameterPath]()
                    summary.storedPointers = nt.emptyNodeArray[PointerStoreFact]()
                    a.pointerSummaryChanged = true
                ..
                ret
            ..
        ..
        try a.pointerSummaries.pushRight(ctx.alloc, summary)
        summary.returnedParameters = nt.emptyNodeArray[dclr.Decl*]()
        summary.returnedParameterPaths = nt.emptyNodeArray[ReturnedParameterPath]()
        summary.storedPointers = nt.emptyNodeArray[PointerStoreFact]()
        a.pointerSummaryChanged = true
    ..
..

addPointerSummaryWork(works nt.NodeArray[PointerSummaryWork]*, file fctx.FileCtx*, function dclr.Decl*, header nt.Header*, body nt.Stmt*, specialized bool, typeArgs nt.NodeArray[nt.Type*]) !void:
    if function == none || body == none:
        ret
    ..
    try works.pushRight(ctx.alloc, PointerSummaryWork(file=file, function=function, header=header, body=body, specialized=specialized, typeArgs=typeArgs, dependencies=nt.emptyNodeArray[dclr.Decl*]()))
..

collectPointerSummaries(a Analyzer*, files fctx.FileArray) !void:
    works := nt.emptyNodeArray[PointerSummaryWork]()
    for fileIndex := 0 to files.count():
        file := try files.get(fileIndex)
        for statementIndex := 0 to file.astRoot.statements.count():
            statement := try file.astRoot.statements.get(statementIndex)
            match statement as value:
            case nt.GlobalStmt.Function:
                try addPointerSummaryWork(addrof works, file, value.header.decl, value.header, value.body, false, nt.emptyTypeArray())
            case nt.GlobalStmt.Method:
                match value.methodBody as method:
                case nt.GlobalStmt.Function:
                    try addPointerSummaryWork(addrof works, file, method.header.decl, method.header, method.body, false, nt.emptyTypeArray())
                else:
                    continue
                ..
            else:
                continue
            ..
        ..
        for specializationIndex := 0 to file.specializations.count():
            specialization := try file.specializations.get(specializationIndex)
            if specialization.isFunction && specialization.concreteHeader != none && specialization.concreteBody != none:
                try addPointerSummaryWork(addrof works, file, specialization.concreteHeader.decl, specialization.concreteHeader, specialization.concreteBody, true, specialization.typeArgs)
            ..
        ..
    ..

    queue := nt.emptyIndexArray()
    queued := nt.emptyNodeArray[bool]()
    for workIndex := 0 to works.count():
        try queue.pushRight(ctx.alloc, workIndex)
        try queued.pushRight(ctx.alloc, true)
    ..
    queueIndex u64 = 0
    loop queueIndex < queue.count():
        workIndex := try queue.get(queueIndex)
        queueIndex = queueIndex + 1
        try queued.set(workIndex, false)
        work := try works.get(workIndex)
        a.file = work.file
        a.currentPointerSummaryDependencies = work.dependencies
        a.pointerSummaryChanged = false
        try collectPointerSummary(a, work.function, work.header, work.body, work.specialized, work.typeArgs)
        work.dependencies = a.currentPointerSummaryDependencies
        try works.set(workIndex, work)
        if a.pointerSummaryChanged:
            try enqueuePointerSummaryCallers(a, works, addrof queue, addrof queued, work.function)
        ..
    ..
    for workIndex := 0 to works.count():
        work := try works.get(workIndex)
        if work.dependencies.data != none: ctx.alloc.free(work.dependencies.data) ..
    ..
    if works.data != none: ctx.alloc.free(works.data) ..
    if queue.data != none: ctx.alloc.free(queue.data) ..
    if queued.data != none: ctx.alloc.free(queued.data) ..
    a.currentPointerSummaryDependencies = nt.emptyNodeArray[dclr.Decl*]()
..

recordConsumedParameter(summary OwnershipSummary*, header nt.Header*, receiver nt.Expr*) !void:
    # A destructor found below a conditional branch is not a must-consume
    # effect. Callers may rely on this summary to transfer ownership, so only
    # record unconditional consumption here.
    if summary.conditionalDepth > 0:
        ret
    ..
    match receiver as value:
    case nt.Expr.Named:
        if header == none:
            ret
        ..
        for i := 0 to header.fields.count():
            field := try header.fields.get(i)
            match field as parameter:
            case nt.Expr.VarDef:
                if parameter.decl == value.decl:
                    for j := 0 to summary.consumedParameters.count():
                        if try summary.consumedParameters.get(j) == value.decl:
                            ret
                        ..
                    ..
                    try summary.consumedParameters.pushRight(ctx.alloc, value.decl)
                    ret
                ..
            else:
                continue
            ..
        ..
    else:
        ret
    ..
..

namedDeclaration(expression nt.Expr*) dclr.Decl*:
    if expression == none: ret none ..
    match expression as value:
    case nt.Expr.Named: ret value.decl
    else: ret none
    ..
..

recordEscapingParameter(summary OwnershipSummary*, header nt.Header*, expression nt.Expr*) !void:
    if header == none || expression == none:
        ret
    ..
    root := placeRoot(expression)
    match expression as moved:
    case nt.Expr.Move: root = placeRoot(moved.operand)
    else: root = root
    ..
    if root == none:
        ret
    ..
    for i := 0 to header.fields.count():
        match try header.fields.get(i) as formal:
        case nt.Expr.VarDef:
            if formal.decl == root:
                known := false
                for j := 0 to summary.escapingParameters.count():
                    if try summary.escapingParameters.get(j) == root: known = true ..
                ..
                if not known: try summary.escapingParameters.pushRight(ctx.alloc, root) ..
            ..
        else:
            continue
        ..
    ..
..

appendUnknownEffectParameter(summary OwnershipSummary*, parameter dclr.Decl*) !void:
    for i := 0 to summary.unknownEffectParameters.count():
        if try summary.unknownEffectParameters.get(i) == parameter:
            ret
        ..
    ..
    try summary.unknownEffectParameters.pushRight(ctx.alloc, parameter)
..

appendMutatedParameter(summary OwnershipSummary*, parameter dclr.Decl*) !void:
    if parameter == none:
        ret
    ..
    for i := 0 to summary.mutatedParameters.count():
        if try summary.mutatedParameters.get(i) == parameter:
            ret
        ..
    ..
    try summary.mutatedParameters.pushRight(ctx.alloc, parameter)
..

recordMutatedArgument(summary OwnershipSummary*, header nt.Header*, expression nt.Expr*) !void:
    if header == none || expression == none:
        ret
    ..
    root := placeRoot(expression)
    match expression as moved:
    case nt.Expr.Move: root = placeRoot(moved.operand)
    else: root = root
    ..
    for i := 0 to header.fields.count():
        match try header.fields.get(i) as formal:
        case nt.Expr.VarDef:
            if formal.decl == root:
                try appendMutatedParameter(summary, formal.decl)
                ret
            ..
        else:
            continue
        ..
    ..
    # If the write goes through a local alias, the checker cannot yet relate
    # that alias to one formal. Preserve the effect on every formal; aggregates
    # can carry pointer fields even when their top-level type is not a pointer.
    for i := 0 to header.fields.count():
        match try header.fields.get(i) as formal:
        case nt.Expr.VarDef:
            try appendMutatedParameter(summary, formal.decl)
        else:
            continue
        ..
    ..
..

recordPointerWriteEffect(summary OwnershipSummary*, header nt.Header*, assignee nt.Expr*) !void:
    if assignee == none:
        ret
    ..
    if isGlobalStorageExpression(assignee):
        summary.mutatesGlobal = true
        ret
    ..
    writesThroughPointer := false
    match assignee as place:
    case nt.Expr.MemberAccess:
        writesThroughPointer = pointerValueType(expressionType(place.owner))
    case nt.Expr.Subscript:
        writesThroughPointer = pointerValueType(expressionType(place.owner))
    case nt.Expr.Unary:
        writesThroughPointer = place.op == tkt.KwType.ASTERIX
    else:
        writesThroughPointer = false
    ..
    if writesThroughPointer:
        try recordMutatedArgument(summary, header, assignee)
    ..
..

recordUnknownEffectForArgument(summary OwnershipSummary*, header nt.Header*, expression nt.Expr*) !void:
    if header == none || expression == none:
        ret
    ..
    root := placeRoot(expression)
    match expression as moved:
    case nt.Expr.Move: root = placeRoot(moved.operand)
    else: root = root
    ..
    matched := false
    for i := 0 to header.fields.count():
        match try header.fields.get(i) as formal:
        case nt.Expr.VarDef:
            if formal.decl == root:
                try appendUnknownEffectParameter(summary, formal.decl)
                matched = true
            ..
        else:
            continue
        ..
    ..
    if not matched && pointerOrSlice(expressionType(expression)):
        # When the expression is an unsupported alias of a formal, retain the
        # uncertainty for pointer parameters rather than asserting no effect.
        for i := 0 to header.fields.count():
            match try header.fields.get(i) as formal:
            case nt.Expr.VarDef:
                if pointerOrSlice(formal.type):
                    try appendUnknownEffectParameter(summary, formal.decl)
                ..
            else:
                continue
            ..
        ..
    ..
..

recordPointerEffectCallSite(summary OwnershipSummary*, callee dclr.Decl*, expression nt.Expr*) !void:
    if expression == none:
        ret
    ..
    for i := 0 to summary.effectCallSites.count():
        if (try summary.effectCallSites.get(i)).expression == expression:
            ret
        ..
    ..
    try summary.effectCallSites.pushRight(ctx.alloc, PointerEffectCallSite(callee=callee, expression=expression))
..

recordConstructorBorrowedStores(a Analyzer*, summary OwnershipSummary*, header nt.Header*, root dclr.Decl*, valueType nt.Type*, expression nt.Expr*) !void:
    if header == none || root == none:
        ret
    ..
    constructor dclr.Decl* = none
    arguments := nt.emptyExpressionArray()
    if not (try constructorArguments(expression, addrof constructor, addrof arguments)):
        ret
    ..
    aggregate := aggregateDeclaration(valueType, 0)
    if aggregate == none:
        ret
    ..
    match aggregate.kind as kind:
    case dclr.DeclKind.Struct:
        for argumentIndex := 0 to arguments.count():
            argument := try arguments.get(argumentIndex)
            fieldIndex := argumentIndex
            match argument as named:
            case nt.Expr.Assign:
                if named.hasResolvedFieldIndex:
                    fieldIndex = named.resolvedFieldIndex
                else:
                    continue
                ..
            else:
                fieldIndex = argumentIndex
            ..
            if fieldIndex >= kind.fields.count():
                continue
            ..
            fieldDecl := try kind.fields.get(fieldIndex)
            parameter := namedDeclaration(constructorArgumentValue(argument))
            if parameter == none:
                continue
            ..
            match fieldDecl.kind as field:
            case dclr.DeclKind.Field:
                if isOwned(field.type) || hasDefaultDestructor(field.type, 0) || not (try typeMayContainBorrowedData(field.type, 0)):
                    continue
                ..
                for i := 0 to header.fields.count():
                    match try header.fields.get(i) as formal:
                    case nt.Expr.VarDef:
                        if formal.decl == parameter:
                            try summary.borrowedStores.pushRight(ctx.alloc, BorrowedStore(aggregate=root, field=fieldDecl, parameter=parameter))
                        ..
                    else:
                        continue
                    ..
                ..
            else:
                continue
            ..
        ..
    else:
        ret
    ..
..

scanOwnershipExpression(a Analyzer*, summary OwnershipSummary*, header nt.Header*, expression nt.Expr*) !void:
    if expression == none:
        ret
    ..
    match expression as value:
    case nt.Expr.MemberAccess:
        try scanOwnershipExpression(a, summary, header, value.owner)
        try scanOwnershipExpression(a, summary, header, value.member)
    case nt.Expr.Subscript:
        try scanOwnershipExpression(a, summary, header, value.owner)
        try scanOwnershipExpression(a, summary, header, value.index)
    case nt.Expr.Unary:
        try scanOwnershipExpression(a, summary, header, value.operand)
    case nt.Expr.Move:
        try scanOwnershipExpression(a, summary, header, value.operand)
    case nt.Expr.Binary:
        try scanOwnershipExpression(a, summary, header, value.left)
        try scanOwnershipExpression(a, summary, header, value.right)
    case nt.Expr.DirectCall:
        if gl.SAFETY_FEATURES_ENABLED && callKindMayHaveEffects(value.callKind):
            try recordPointerEffectCallSite(summary, value.decl, expression)
        ..
        if isDestructor(a, value.decl) && value.args.count() > 0:
            try recordConsumedParameter(summary, header, try value.args.get(0))
        ..
        for i := 0 to value.args.count(): try scanOwnershipExpression(a, summary, header, value.args.get(i)) ..
    case nt.Expr.TemplatedDirectCall:
        if gl.SAFETY_FEATURES_ENABLED && callKindMayHaveEffects(value.callKind):
            try recordPointerEffectCallSite(summary, value.decl, expression)
        ..
        if isDestructor(a, value.decl) && value.args.count() > 0:
            try recordConsumedParameter(summary, header, try value.args.get(0))
        ..
        for i := 0 to value.args.count(): try scanOwnershipExpression(a, summary, header, value.args.get(i)) ..
    case nt.Expr.IndirectCall:
        if gl.SAFETY_FEATURES_ENABLED && callKindMayHaveEffects(value.callKind):
            try recordPointerEffectCallSite(summary, value.target, expression)
        ..
        try scanOwnershipExpression(a, summary, header, value.owner)
        for i := 0 to value.args.count(): try scanOwnershipExpression(a, summary, header, value.args.get(i)) ..
        match value.owner as callOwner:
        case nt.Expr.MemberAccess:
            if isDestructor(a, value.target) || isImplicitStringDestructor(callOwner.owner, callOwner.member):
                try recordConsumedParameter(summary, header, callOwner.owner)
            ..
        else:
            ret
        ..
    case nt.Expr.TemplatedIndirectCall:
        if gl.SAFETY_FEATURES_ENABLED && callKindMayHaveEffects(value.callKind):
            try recordPointerEffectCallSite(summary, value.target, expression)
        ..
        try scanOwnershipExpression(a, summary, header, value.owner)
        for i := 0 to value.args.count(): try scanOwnershipExpression(a, summary, header, value.args.get(i)) ..
        match value.owner as callOwner:
        case nt.Expr.MemberAccess:
            if isDestructor(a, value.target) || isImplicitStringDestructor(callOwner.owner, callOwner.member):
                try recordConsumedParameter(summary, header, callOwner.owner)
            ..
        else:
            ret
        ..
    case nt.Expr.Try:
        try scanOwnershipExpression(a, summary, header, value.call)
    case nt.Expr.Assign:
        if gl.SAFETY_FEATURES_ENABLED:
            try recordPointerWriteEffect(summary, header, value.assignee)
        ..
        if isGlobalStorage(placeRoot(value.assignee)):
            try recordEscapingParameter(summary, header, value.expr)
        ..
        if gl.SAFETY_FEATURES_ENABLED && header != none:
            aggregateRoot := placeRoot(value.assignee)
            field := borrowedField(value.assignee)
            parameter := namedDeclaration(value.expr)
            if aggregateRoot != none && field != none && parameter != none:
                for parameterIndex := 0 to header.fields.count():
                    match try header.fields.get(parameterIndex) as formal:
                    case nt.Expr.VarDef:
                        if formal.decl == parameter:
                            try summary.borrowedStores.pushRight(ctx.alloc, BorrowedStore(aggregate=aggregateRoot, field=field, parameter=parameter))
                        ..
                    else:
                        continue
                    ..
                ..
            ..
        ..
        try scanOwnershipExpression(a, summary, header, value.assignee)
        try scanOwnershipExpression(a, summary, header, value.expr)
    case nt.Expr.Return:
        if gl.SAFETY_FEATURES_ENABLED:
            returnedRoot := placeRoot(value.expr)
            if returnedRoot != none:
                for storeIndex := 0 to summary.borrowedStores.count():
                    store := try summary.borrowedStores.get(storeIndex)
                    if store.aggregate == returnedRoot:
                        known := false
                        for returnIndex := 0 to summary.returnedBorrowFields.count():
                            prior := try summary.returnedBorrowFields.get(returnIndex)
                            if prior.field == store.field && prior.parameter == store.parameter: known = true ..
                        ..
                        if not known:
                            try summary.returnedBorrowFields.pushRight(ctx.alloc, BorrowedReturnFact(field=store.field, parameter=store.parameter))
                        ..
                    ..
                ..
            ..
        ..
        try scanOwnershipExpression(a, summary, header, value.expr)
    case nt.Expr.Throw:
        try scanOwnershipExpression(a, summary, header, value.expr)
    case nt.Expr.VarDefAssign:
        if gl.SAFETY_FEATURES_ENABLED:
            try recordConstructorBorrowedStores(a, summary, header, value.decl, value.type, value.assignment)
        ..
        try scanOwnershipExpression(a, summary, header, value.assignment)
    case nt.Expr.VarDefAssignDestructure:
        try scanOwnershipExpression(a, summary, header, value.call)
    case nt.Expr.InferredStructConstructor:
        for i := 0 to value.args.count(): try scanOwnershipExpression(a, summary, header, value.args.get(i)) ..
    case nt.Expr.Array:
        try scanOwnershipExpression(a, summary, header, value.length)
    case nt.Expr.NumberCast:
        try scanOwnershipExpression(a, summary, header, value.operand)
    case nt.Expr.InlineLLVM:
        for i := 0 to value.args.count():
            argument := try value.args.get(i)
            if gl.SAFETY_FEATURES_ENABLED && (try inlineLLVMArgumentMayEscape(value.operation, value.args, i)):
                try recordUnknownEffectForArgument(summary, header, argument)
            ..
            try scanOwnershipExpression(a, summary, header, argument)
        ..
    else:
        ret
    ..
..

scanOwnershipStatement(a Analyzer*, summary OwnershipSummary*, header nt.Header*, statement nt.Stmt*) !void:
    if statement == none:
        ret
    ..
    match statement as value:
    case nt.Stmt.Body:
        for i := 0 to value.statements.count(): try scanOwnershipStatement(a, summary, header, value.statements.get(i)) ..
    case nt.Stmt.Expression:
        try scanOwnershipExpression(a, summary, header, value.expr)
    case nt.Stmt.If:
        try scanOwnershipExpression(a, summary, header, value.condition)
        summary.conditionalDepth = summary.conditionalDepth + 1
        try scanOwnershipStatement(a, summary, header, value.body)
        try scanOwnershipStatement(a, summary, header, value.next)
        summary.conditionalDepth = summary.conditionalDepth - 1
    case nt.Stmt.Elif:
        try scanOwnershipExpression(a, summary, header, value.condition)
        summary.conditionalDepth = summary.conditionalDepth + 1
        try scanOwnershipStatement(a, summary, header, value.body)
        try scanOwnershipStatement(a, summary, header, value.next)
        summary.conditionalDepth = summary.conditionalDepth - 1
    case nt.Stmt.Else:
        summary.conditionalDepth = summary.conditionalDepth + 1
        try scanOwnershipStatement(a, summary, header, value.body)
        summary.conditionalDepth = summary.conditionalDepth - 1
    case nt.Stmt.Loop:
        try scanOwnershipExpression(a, summary, header, value.condition)
        summary.conditionalDepth = summary.conditionalDepth + 1
        try scanOwnershipStatement(a, summary, header, value.body)
        summary.conditionalDepth = summary.conditionalDepth - 1
    case nt.Stmt.ForLoop:
        try scanOwnershipExpression(a, summary, header, value.bound)
        summary.conditionalDepth = summary.conditionalDepth + 1
        try scanOwnershipStatement(a, summary, header, value.body)
        summary.conditionalDepth = summary.conditionalDepth - 1
    case nt.Stmt.Bounded:
        for i := 0 to value.predicates.count(): try scanOwnershipExpression(a, summary, header, value.predicates.get(i)) ..
        try scanOwnershipStatement(a, summary, header, value.body)
    case nt.Stmt.Unsafe:
        try scanOwnershipExpression(a, summary, header, value.expr)
        try scanOwnershipStatement(a, summary, header, value.body)
    case nt.Stmt.Defer:
        try scanOwnershipExpression(a, summary, header, value.expr)
        try scanOwnershipStatement(a, summary, header, value.body)
    case nt.Stmt.OnError:
        summary.conditionalDepth = summary.conditionalDepth + 1
        try scanOwnershipExpression(a, summary, header, value.expr)
        try scanOwnershipStatement(a, summary, header, value.body)
        summary.conditionalDepth = summary.conditionalDepth - 1
    case nt.Stmt.Match:
        try scanOwnershipExpression(a, summary, header, value.expression)
        summary.conditionalDepth = summary.conditionalDepth + 1
        for i := 0 to value.cases.count(): try scanOwnershipStatement(a, summary, header, (try value.cases.get(i)).body) ..
        try scanOwnershipStatement(a, summary, header, value.elseBody)
        summary.conditionalDepth = summary.conditionalDepth - 1
    else:
        ret
    ..
..

collectOwnershipSummary(a Analyzer*, function dclr.Decl*, header nt.Header*, body nt.Stmt*) !void:
    if function == none || body == none:
        ret
    ..
    summary := OwnershipSummary(function=function, consumedParameters=nt.emptyNodeArray[dclr.Decl*](), borrowedStores=nt.emptyNodeArray[BorrowedStore](), returnedBorrowFields=nt.emptyNodeArray[BorrowedReturnFact](), escapingParameters=nt.emptyNodeArray[dclr.Decl*](), unknownEffectParameters=nt.emptyNodeArray[dclr.Decl*](), mutatedParameters=nt.emptyNodeArray[dclr.Decl*](), mutatesGlobal=false, effectCallSites=nt.emptyNodeArray[PointerEffectCallSite](), conditionalDepth=0)
    try scanOwnershipStatement(a, addrof summary, header, body)
    try a.ownershipSummaries.pushRight(ctx.alloc, summary)
..

collectOwnershipSummaries(a Analyzer*, root nt.Root*) !void:
    for i := 0 to root.statements.count():
        statement := try root.statements.get(i)
        match statement as value:
        case nt.GlobalStmt.Function:
            try collectOwnershipSummary(a, value.header.decl, value.header, value.body)
        case nt.GlobalStmt.Method:
            match value.methodBody as method:
            case nt.GlobalStmt.Function:
                try collectOwnershipSummary(a, method.header.decl, method.header, method.body)
            else:
                continue
            ..
        else:
            continue
        ..
    ..
..

pointerEffectCallArgumentCount(expression nt.Expr*) u64:
    if expression == none: ret 0 ..
    match expression as value:
    case nt.Expr.DirectCall: ret value.args.count()
    case nt.Expr.TemplatedDirectCall: ret value.args.count()
    case nt.Expr.IndirectCall: ret value.args.count()
    case nt.Expr.TemplatedIndirectCall: ret value.args.count()
    case nt.Expr.Try: ret pointerEffectCallArgumentCount(value.call)
    else: ret 0
    ..
..

callParameterHasUnknownEffect(a Analyzer*, function dclr.Decl*, parameterIndex u64) !bool:
    if function != none && function.externalName != "":
        ret false
    ..
    if function == none || function.sourceHeader == none || parameterIndex >= function.sourceHeader.fields.count():
        ret true
    ..
    parameter dclr.Decl* = none
    match try function.sourceHeader.fields.get(parameterIndex) as formal:
    case nt.Expr.VarDef: parameter = formal.decl
    else: ret true
    ..
    summaryIndex u64
    if ownershipSummaryIndex(a, function, addrof summaryIndex):
        summary := try a.ownershipSummaries.get(summaryIndex)
        for j := 0 to summary.unknownEffectParameters.count():
            if try summary.unknownEffectParameters.get(j) == parameter: ret true ..
        ..
        ret false
    ..
    for i := 0 to a.ownershipSummaries.count():
        summary := try a.ownershipSummaries.get(i)
        if summary.function == function: ret false ..
    ..
    ret true
..

callParameterMutates(a Analyzer*, function dclr.Decl*, parameterIndex u64) !bool:
    if function == none || function.sourceHeader == none || parameterIndex >= function.sourceHeader.fields.count():
        ret true
    ..
    parameter dclr.Decl* = none
    match try function.sourceHeader.fields.get(parameterIndex) as formal:
    case nt.Expr.VarDef: parameter = formal.decl
    else: ret true
    ..
    summaryIndex u64
    if ownershipSummaryIndex(a, function, addrof summaryIndex):
        summary := try a.ownershipSummaries.get(summaryIndex)
        for j := 0 to summary.mutatedParameters.count():
            if try summary.mutatedParameters.get(j) == parameter: ret true ..
        ..
        for j := 0 to summary.unknownEffectParameters.count():
            if try summary.unknownEffectParameters.get(j) == parameter: ret true ..
        ..
        ret false
    ..
    for i := 0 to a.ownershipSummaries.count():
        if (try a.ownershipSummaries.get(i)).function == function: ret false ..
    ..
    ret true
..

functionMutatesGlobal(a Analyzer*, function dclr.Decl*) !bool:
    if function == none || function.sourceBody == none:
        ret true
    ..
    summaryIndex u64
    if ownershipSummaryIndex(a, function, addrof summaryIndex):
        ret (try a.ownershipSummaries.get(summaryIndex)).mutatesGlobal
    ..
    for i := 0 to a.ownershipSummaries.count():
        if (try a.ownershipSummaries.get(i)).function == function: ret (try a.ownershipSummaries.get(i)).mutatesGlobal ..
    ..
    ret true
..

propagateUnknownPointerEffects(a Analyzer*) !void:
    if not gl.SAFETY_FEATURES_ENABLED:
        ret
    ..
    changed := true
    loop changed:
        changed = false
        for summaryIndex := 0 to a.ownershipSummaries.count():
            summary := try a.ownershipSummaries.get(summaryIndex)
            if summary.function == none || summary.function.sourceHeader == none:
                continue
            ..
            for siteIndex := 0 to summary.effectCallSites.count():
                site := try summary.effectCallSites.get(siteIndex)
                if (try functionMutatesGlobal(a, site.callee)) && not summary.mutatesGlobal:
                    summary.mutatesGlobal = true
                    changed = true
                ..
                if site.callee != none && site.callee.sourceHeader != none:
                    actualArguments := callArguments(site.expression)
                    actualReceiver := callExpressionReceiver(site.expression)
                    for formalIndex := 0 to site.callee.sourceHeader.fields.count():
                        if try callParameterEscapes(a, site.callee, formalIndex):
                            actual := try callActualArgument(site.callee, formalIndex, actualArguments, actualReceiver)
                            priorEscapingCount := summary.escapingParameters.count()
                            try recordEscapingParameter(addrof summary, summary.function.sourceHeader, actual)
                            if summary.escapingParameters.count() != priorEscapingCount:
                                changed = true
                            ..
                        ..
                    ..
                ..
                argumentCount := pointerEffectCallArgumentCount(site.expression)
                for argumentIndex := 0 to argumentCount:
                    argument := try callArgument(site.expression, argumentIndex)
                    unknownEffect := unknownPointerCallTarget(site.callee)
                    if not unknownEffect:
                        unknownEffect = try callParameterHasUnknownEffect(a, site.callee, argumentIndex)
                    ..
                    mutatesArgument := unknownEffect
                    if not mutatesArgument:
                        mutatesArgument = try callParameterMutates(a, site.callee, argumentIndex)
                    ..
                    if mutatesArgument:
                        previousMutationCount := summary.mutatedParameters.count()
                        try recordMutatedArgument(addrof summary, summary.function.sourceHeader, argument)
                        if summary.mutatedParameters.count() != previousMutationCount:
                            changed = true
                        ..
                    ..
                    if unknownEffect && pointerValueType(expressionType(argument)):
                        previousCount := summary.unknownEffectParameters.count()
                        try recordUnknownEffectForArgument(addrof summary, summary.function.sourceHeader, argument)
                        if summary.unknownEffectParameters.count() != previousCount:
                            changed = true
                        ..
                    ..
                ..
            ..
            try a.ownershipSummaries.set(summaryIndex, summary)
        ..
    ..
..

callConsumesParameter(a Analyzer*, function dclr.Decl*, parameterIndex u64) !bool:
    if not gl.SAFETY_FEATURES_ENABLED:
        ret false
    ..
    if function == none || function.sourceHeader == none:
        ret false
    ..
    parameterDecl dclr.Decl* = none
    if parameterIndex >= function.sourceHeader.fields.count():
        ret false
    ..
    match try function.sourceHeader.fields.get(parameterIndex) as parameter:
    case nt.Expr.VarDef:
        parameterDecl = parameter.decl
    else:
        ret false
    ..
    summaryIndex u64
    if ownershipSummaryIndex(a, function, addrof summaryIndex):
        summary := try a.ownershipSummaries.get(summaryIndex)
        for j := 0 to summary.consumedParameters.count():
            if try summary.consumedParameters.get(j) == parameterDecl: ret true ..
        ..
        ret false
    ..
    for i := 0 to a.ownershipSummaries.count():
        summary := try a.ownershipSummaries.get(i)
        if summary.function == function:
            for j := 0 to summary.consumedParameters.count():
                if try summary.consumedParameters.get(j) == parameterDecl: ret true ..
            ..
        ..
    ..
    ret false
..

callEscapeKnown(a Analyzer*, function dclr.Decl*) !bool:
    if not gl.SAFETY_FEATURES_ENABLED || function == none:
        ret false
    ..
    if function.externalName != "":
        # Opaque external calls are not treated as retaining pointers without
        # a declared or body-proven retention effect.
        ret true
    ..
    if function.sourceBody == none:
        ret false
    ..
    summaryIndex u64
    if ownershipSummaryIndex(a, function, addrof summaryIndex): ret true ..
    for i := 0 to a.ownershipSummaries.count():
        if (try a.ownershipSummaries.get(i)).function == function: ret true ..
    ..
    ret false
..

callParameterEscapes(a Analyzer*, function dclr.Decl*, parameterIndex u64) !bool:
    if function == none || function.sourceHeader == none || parameterIndex >= function.sourceHeader.fields.count():
        ret false
    ..
    parameter dclr.Decl* = none
    match try function.sourceHeader.fields.get(parameterIndex) as formal:
    case nt.Expr.VarDef: parameter = formal.decl
    else: ret false
    ..
    summaryIndex u64
    if ownershipSummaryIndex(a, function, addrof summaryIndex):
        summary := try a.ownershipSummaries.get(summaryIndex)
        for j := 0 to summary.escapingParameters.count():
            if try summary.escapingParameters.get(j) == parameter: ret true ..
        ..
        ret false
    ..
    for i := 0 to a.ownershipSummaries.count():
        summary := try a.ownershipSummaries.get(i)
        if summary.function == function:
            for j := 0 to summary.escapingParameters.count():
                if try summary.escapingParameters.get(j) == parameter: ret true ..
            ..
        ..
    ..
    ret false
..

checkBorrowTransferAtCall(a Analyzer*, flow Flow*, function dclr.Decl*, parameterIndex u64, argument nt.Expr*, expectedOwned bool) !void:
    a.borrowTransferRoot = none
    a.borrowTransferAnalyzed = false
    if not gl.SAFETY_FEATURES_ENABLED || not expectedOwned:
        ret
    ..
    root := placeRoot(argument)
    match argument as moved:
    case nt.Expr.Move: root = placeRoot(moved.operand)
    else: root = root
    ..
    if root == none || not (try hasAggregatePath(flow, root, none)) || (try aggregateRootState(flow, root)) != OwnerState.BORROWED:
        ret
    ..
    a.borrowTransferRoot = root
    a.borrowTransferAnalyzed = true
    if not (try callEscapeKnown(a, function)):
        try diagnoseRelated(a, "BORROW_LIFETIME_UNPROVEN", "callee lifetime effects are unavailable for borrowed aggregate transfer", root.sourcePos, a.file, expressionPosition(argument), true)
        ret
    ..
    hasOrigin := false
    for i := 0 to flow.borrowOrigins.count():
        origin := try flow.borrowOrigins.get(i)
        if origin.root == root: hasOrigin = true ..
    ..
    if not hasOrigin:
        try diagnoseRelated(a, "BORROW_LIFETIME_UNPROVEN", "borrowed aggregate transfer has no tracked field backing origin", root.sourcePos, a.file, expressionPosition(argument), true)
        ret
    ..
    escapes := try callParameterEscapes(a, function, parameterIndex)
    if not escapes:
        ret
    ..
    for i := 0 to flow.borrowOrigins.count():
        origin := try flow.borrowOrigins.get(i)
        if origin.root == root:
            if origin.uncertain:
                try diagnoseRelated(a, "BORROW_LIFETIME_UNPROVEN", "cannot establish backing storage lifetime for escaping borrowed field", root.sourcePos, a.file, expressionPosition(argument), true)
            elif origin.backing == none:
                # A literal/zero-initialized field has no borrowed backing
                # region. recordBorrowOrigin uses (none, certain) for this
                # static case; treating it as unknown creates a false strict
                # warning for a value that cannot dangle.
                continue
            elif isGlobalStorage(origin.backing):
                continue
            elif try isCurrentParameter(a, origin.backing):
                try diagnoseRelated(a, "BORROW_LIFETIME_UNPROVEN", "borrowed backing storage lifetime depends on the caller", root.sourcePos, a.file, expressionPosition(argument), true)
            else:
                try diagnoseRelated(a, "BORROW_LIFETIME_VIOLATION", "callee retains a borrow whose backing storage is local to the caller", origin.backing.sourcePos, a.file, expressionPosition(argument), true)
            ..
        ..
    ..
..

checkFunction(a Analyzer*, header nt.Header*, body nt.Stmt*, returnType nt.Type*) !void:
    if body == none:
        ret
    ..
    a.currentHeader = header
    flow := Flow(facts=emptyFacts(), booleanFacts=nt.emptyNodeArray[BooleanPathFact](), aggregateFacts=nt.emptyNodeArray[AggregateFieldFact](), borrowOrigins=nt.emptyNodeArray[BorrowOriginFact](), deferred=nt.emptyNodeArray[DeferAction](), onErrors=nt.emptyNodeArray[ErrorAction](), provenance=nt.emptyNodeArray[PointerFact](), terminated=false)
    defer freeFlow(addrof flow)
    a.returnOwned = ownedResult(returnType, 0)
    if header != none:
        for i := 0 to header.fields.count():
            field := try header.fields.get(i)
            match field as argument:
            case nt.Expr.VarDef:
                if argument.decl != none && not isFieldDeclaration(argument.decl) && trackedType(a, argument.type, 0):
                    initialState := OwnerState.BORROWED
                    if isOwned(argument.type) || hasDefaultDestructor(argument.type, 0): initialState = OwnerState.LIVE ..
                    try addOwner(addrof flow, argument.decl, initialState, false, none)
                ..
                if argument.decl != none && not isFieldDeclaration(argument.decl):
                    initialState := OwnerState.BORROWED
                    if isOwned(argument.type) || hasDefaultDestructor(argument.type, 0): initialState = OwnerState.LIVE ..
                    try recordAggregateOwner(a, addrof flow, argument.decl, argument.type, initialState)
                ..
            else:
                ret
            ..
        ..
    ..
    try checkStatement(a, addrof flow, body)
    if not flow.terminated:
        try checkExit(a, addrof flow, try statementPosition(body))
    ..
..

isTemplatedHeader(header nt.Header*) bool:
    if header == none: ret false ..
    match header.kind as kind:
    case nt.HeaderKind.Templated: ret true
    else: ret false
    ..
..

allTrackedAggregateFieldsConsumed(a Analyzer*, flow Flow*, root dclr.Decl*) !bool:
    if root == none || not (try hasAggregatePath(flow, root, none)):
        ret false
    ..
    declaration := aggregateDeclaration(root.declType, 0)
    if declaration == none:
        ret false
    ..
    match declaration.kind as kind:
    case dclr.DeclKind.Struct:
        if kind.fields.count() == 0:
            ret false
        ..
        for i := 0 to kind.fields.count():
            field := try kind.fields.get(i)
            match field.kind as fieldKind:
            case dclr.DeclKind.Field:
                # Be conservative around untracked members: a custom
                # destructor may still own a resource through such a field.
                if not trackedType(a, fieldKind.type, 0):
                    ret false
                ..
            else:
                ret false
            ..
        ..
        ret (try aggregateRootState(flow, root)) == OwnerState.CONSUMED
    case dclr.DeclKind.Alias:
        ret false
    else:
        ret false
    ..
..

checkExit(a Analyzer*, flow Flow*, position org.FilePos) !void:
    deferredIndex := flow.deferred.count()
    loop deferredIndex > 0:
        deferredIndex = deferredIndex - 1
        action := try flow.deferred.get(deferredIndex)
        if action.conditional:
            actionFlow := try cloneFlowFromPointer(flow)
            defer freeFlow(addrof actionFlow)
            if action.expression != none: try runCleanupExpression(a, addrof actionFlow, action.expression) ..
            if action.body != none: try checkStatement(a, addrof actionFlow, action.body) ..
            try mergeFlow(flow, addrof actionFlow)
        else:
            if action.expression != none: try runCleanupExpression(a, flow, action.expression) ..
            if action.body != none: try checkStatement(a, flow, action.body) ..
        ..
    ..
    for i := 0 to flow.facts.length:
        fact := try flow.facts.get(i)
        if fact.state == OwnerState.LIVE && (try allTrackedAggregateFieldsConsumed(a, flow, fact.declaration)):
            continue
        ..
        if gl.SAFETY_FEATURES_ENABLED && hasDefaultDestructor(fact.declaration.declType, 0):
            # Scope unwinding invokes the marked destructor for this still-live
            # value, so it is not an ownership leak.
            continue
        ..
        if fact.state == OwnerState.LIVE:
            try diagnoseRelated(a, "OWNERSHIP_LEAK", "owned value is not consumed on every exit path", fact.declaration.sourcePos, a.file, position, true)
        elif fact.state == OwnerState.MAYBE_CONSUMED:
            if gl.SAFETY_FEATURES_ENABLED:
                try diagnoseRelated(a, "OWNERSHIP_AMBIGUOUS_LEAK", "owned value may remain unconsumed on this exit path", fact.declaration.sourcePos, a.file, position, true)
            else:
                try diagnoseRelated(a, "OWNERSHIP_LEAK", "owned value is not consumed on every exit path", fact.declaration.sourcePos, a.file, position, true)
            ..
        ..
    ..
..

checkThrowingFailure(a Analyzer*, input Flow*, position org.FilePos) !void:
    failure := try cloneFlowFromPointer(input)
    defer freeFlow(addrof failure)
    index := failure.onErrors.count()
    loop index > 0:
        index = index - 1
        action := try failure.onErrors.get(index)
        if action.conditional:
            handled := try cloneFlowFromPointer(addrof failure)
            defer freeFlow(addrof handled)
            if action.expression != none: try runCleanupExpression(a, addrof handled, action.expression) ..
            if action.body != none: try checkStatement(a, addrof handled, action.body) ..
            try mergeFlow(addrof failure, addrof handled)
        else:
            if action.expression != none: try runCleanupExpression(a, addrof failure, action.expression) ..
            if action.body != none: try checkStatement(a, addrof failure, action.body) ..
        ..
    ..
    try checkExit(a, addrof failure, position)
..

removeDeferred(flow Flow*, index u64) void:
    if index + 1 < flow.deferred.length:
        unsafe:
            for i := index to flow.deferred.length - 1:
                flow.deferred.data[i] = flow.deferred.data[i + 1]
            ..
        ..
    ..
    flow.deferred.length = flow.deferred.length - 1
..

removeErrorAction(flow Flow*, index u64) void:
    if index + 1 < flow.onErrors.length:
        unsafe:
            for i := index to flow.onErrors.length - 1:
                flow.onErrors.data[i] = flow.onErrors.data[i + 1]
            ..
        ..
    ..
    flow.onErrors.length = flow.onErrors.length - 1
..

removePointerFact(flow Flow*, index u64) void:
    removed PointerFact
    unsafe: removed = flow.provenance.data[index] ..
    freePointerOrigins(addrof removed.origins)
    if index + 1 < flow.provenance.length:
        unsafe:
            for i := index to flow.provenance.length - 1:
                flow.provenance.data[i] = flow.provenance.data[i + 1]
            ..
        ..
    ..
    flow.provenance.length = flow.provenance.length - 1
..


unwindScope(a Analyzer*, flow Flow*, scope u64, exitPosition org.FilePos) !void:
    index := flow.deferred.count()
    loop index > 0:
        index = index - 1
        action := try flow.deferred.get(index)
        if action.scope == scope:
            if action.conditional:
                actionFlow := try cloneFlowFromPointer(flow)
                defer freeFlow(addrof actionFlow)
                if action.expression != none: try runCleanupExpression(a, addrof actionFlow, action.expression) ..
                if action.body != none: try checkStatement(a, addrof actionFlow, action.body) ..
                try mergeFlow(flow, addrof actionFlow)
            else:
                if action.expression != none: try runCleanupExpression(a, flow, action.expression) ..
                if action.body != none: try checkStatement(a, flow, action.body) ..
            ..
            removeDeferred(flow, index)
        ..
    ..
    index = flow.onErrors.count()
    loop index > 0:
        index = index - 1
        action := try flow.onErrors.get(index)
        if action.scope == scope: removeErrorAction(flow, index) ..
    ..
    index = flow.provenance.count()
    loop index > 0:
        index = index - 1
        fact := try flow.provenance.get(index)
        if fact.destination.owner.scope == scope: removePointerFact(flow, index) ..
    ..
    index = flow.aggregateFacts.count()
    loop index > 0:
        index = index - 1
        fact := try flow.aggregateFacts.get(index)
        if fact.root.owner.scope == scope:
            try removeAggregateFact(flow, index)
        ..
    ..
    if gl.SAFETY_FEATURES_ENABLED:
        for i := 0 to flow.borrowOrigins.count():
            origin := try flow.borrowOrigins.get(i)
            if origin.backing != none && origin.backing.owner.scope == scope && origin.root.owner.scope != scope && not (try isCurrentParameter(a, origin.backing)):
                try diagnoseRelated(a, "BORROW_LIFETIME_VIOLATION", "borrowed aggregate field outlives its backing storage", origin.backing.sourcePos, a.file, exitPosition, true)
            ..
        ..
    ..
    index = flow.borrowOrigins.count()
    loop index > 0:
        index = index - 1
        origin := try flow.borrowOrigins.get(index)
        if origin.root.owner.scope == scope:
            if index + 1 < flow.borrowOrigins.count():
                for i := index to flow.borrowOrigins.count() - 1:
                    try flow.borrowOrigins.set(i, try flow.borrowOrigins.get(i + 1))
                ..
            ..
            flow.borrowOrigins.length = flow.borrowOrigins.length - 1
        ..
    ..
    index = flow.facts.length
    loop index > 0:
        index = index - 1
        fact := try flow.facts.get(index)
        if fact.declaration.owner.scope == scope:
            if gl.SAFETY_FEATURES_ENABLED && hasDefaultDestructor(fact.declaration.declType, 0):
                fact.state = OwnerState.CONSUMED
                try flow.facts.set(index, fact)
            elif fact.state == OwnerState.LIVE:
                related fctx.FileCtx* = none
                if exitPosition.line != 0 || exitPosition.column != 0: related = a.file ..
                try diagnoseRelated(a, "OWNERSHIP_LEAK", "owned value is not consumed on every scope exit", fact.declaration.sourcePos, related, exitPosition, true)
            elif fact.state == OwnerState.MAYBE_CONSUMED:
                related fctx.FileCtx* = none
                if exitPosition.line != 0 || exitPosition.column != 0: related = a.file ..
                if gl.SAFETY_FEATURES_ENABLED:
                    try diagnoseRelated(a, "OWNERSHIP_AMBIGUOUS_LEAK", "owned value may remain unconsumed on this scope exit", fact.declaration.sourcePos, related, exitPosition, true)
                else:
                    try diagnoseRelated(a, "OWNERSHIP_LEAK", "owned value is not consumed on every scope exit", fact.declaration.sourcePos, related, exitPosition, true)
                ..
            ..
            try flow.facts.remove(index)
        ..
    ..
..

checkRoot(a Analyzer*, root nt.Root*) !void:
    for i := 0 to root.statements.count():
        statement := try root.statements.get(i)
        match statement as value:
        case nt.GlobalStmt.Function:
            if not isTemplatedHeader(value.header):
                try checkFunction(a, value.header, value.body, value.retType)
            ..
        case nt.GlobalStmt.Method:
            match value.methodBody as method:
            case nt.GlobalStmt.Function:
                if not isTemplatedHeader(method.header):
                    try checkFunction(a, method.header, method.body, method.retType)
                ..
            else: continue
            ..
        else: continue
        ..
    ..
..

freeLocalSafetyDiagnostics(a Analyzer*) void:
    freeDiagnosticListRelated(addrof a.diagnostics)
    unsafe: a.diagnostics.free() ..
..

freeDiagnosticListRelated(diagnostics ls.List[comperr.CompErr]*) void:
    for i := 0 to diagnostics.count():
        diagnostic comperr.CompErr
        unsafe: diagnostic = diagnostics.array.data[i] ..
        comperr.freeRelatedLocations(addrof diagnostic)
    ..
..

checkSafetyFileWork(work SafetyFileWork*) !error:
    shared := work.shared
    local := Analyzer(
        file=work.file,
        files=work.shared.files,
        currentHeader=none,
        borrowTransferRoot=none,
        borrowTransferAnalyzed=false,
        destructible=shared.destructible,
        destructorMethods=shared.destructorMethods,
        pointerSummaries=shared.pointerSummaries,
        ownershipSummaries=shared.ownershipSummaries,
        ownershipSummaryLookup=shared.ownershipSummaryLookup,
        diagnostics=try ls.new[comperr.CompErr](ctx.alloc, none),
        hasErrors=false,
        scope=0,
        returnOwned=false,
        genericSpecialization=false,
        strictChecking=shared.strictChecking,
        boundedContext=none,
        pointerSummaryChanged=false,
        currentPointerSummary=none,
        currentPointerSummaryDependencies=nt.emptyNodeArray[dclr.Decl*](),
    )
    onerror freeLocalSafetyDiagnostics(addrof local)
    try checkRoot(addrof local, addrof work.file.astRoot)
    for specializationIndex := 0 to work.file.specializations.count():
        specialization := try work.file.specializations.get(specializationIndex)
        if specialization.isFunction:
            specializationFile := try fileForPath(work.shared.files, specialization.template.module.path)
            local.file = specializationFile
            returnType nt.Type* = none
            match specialization.template.kind as templateKind:
            case dclr.DeclKind.Function:
                returnType = templateKind.returnType
            else:
                returnType = none
            ..
            local.genericSpecialization = true
            try checkFunction(addrof local, specialization.concreteHeader, specialization.concreteBody, returnType)
            local.genericSpecialization = false
            local.file = work.file
        ..
    ..
    unsafe: work.result.diagnostics = local.diagnostics ..
    work.result.hasErrors = local.hasErrors
    ret errs.ok()
..

runParallelSafetyChecks(shared Analyzer*, files fctx.FileArray) !void:
    futures := try ls.new[fut.Future[error]](ctx.alloc, none)
    defer futures.free()
    results := nt.emptyNodeArray[SafetyFileResult*]()
    for fileIndex := 0 to files.count():
        file := try files.get(fileIndex)
        result SafetyFileResult* = try ctx.alloc.allocT[SafetyFileResult](1)
        result.diagnostics = try ls.new[comperr.CompErr](ctx.alloc, none)
        result.hasErrors = false
        try results.pushRight(ctx.alloc, result)
        work := SafetyFileWork(shared=shared, file=file, result=result)
        pending := try fut.new[error, SafetyFileWork](ctx.exec, checkSafetyFileWork, work)
        try futures.pushRight(move pending)
    ..
    failure error = errs.ok()
    for futureIndex := 0 to futures.count():
        taskResult, awaitError := (try futures.get(futureIndex)).await()
        if awaitError.nok() && failure.ok(): failure = awaitError ..
        if taskResult.nok() && failure.ok(): failure = taskResult ..
    ..
    for resultIndex := 0 to results.count():
        result := try results.get(resultIndex)
        shared.hasErrors = shared.hasErrors || result.hasErrors
        for diagnosticIndex := 0 to result.diagnostics.count():
            diagnostic := try result.diagnostics.get(diagnosticIndex)
            try shared.diagnostics.pushRight(move diagnostic)
        ..
        unsafe:
            result.diagnostics.free()
            ctx.alloc.free(result)
        ..
    ..
    if results.data != none: ctx.alloc.free(results.data) ..
    if failure.nok(): throw failure ..
..

freeSafetySummaryState(shared Analyzer*) void:
    for i := 0 to shared.pointerSummaries.count():
        summary PointerSummary
        unsafe: summary = shared.pointerSummaries.data[i] ..
        if summary.returnedParameters.data != none: ctx.alloc.free(summary.returnedParameters.data) ..
        if summary.returnedParameterPaths.data != none: ctx.alloc.free(summary.returnedParameterPaths.data) ..
        for j := 0 to summary.storedPointers.count():
            fact PointerStoreFact
            unsafe: fact = summary.storedPointers.data[j] ..
            if fact.origins.data != none: ctx.alloc.free(fact.origins.data) ..
        ..
        if summary.storedPointers.data != none: ctx.alloc.free(summary.storedPointers.data) ..
    ..
    if shared.pointerSummaries.data != none: ctx.alloc.free(shared.pointerSummaries.data) ..
    for i := 0 to shared.ownershipSummaries.count():
        summary OwnershipSummary
        unsafe: summary = shared.ownershipSummaries.data[i] ..
        if summary.consumedParameters.data != none: ctx.alloc.free(summary.consumedParameters.data) ..
        if summary.borrowedStores.data != none: ctx.alloc.free(summary.borrowedStores.data) ..
        if summary.returnedBorrowFields.data != none: ctx.alloc.free(summary.returnedBorrowFields.data) ..
        if summary.escapingParameters.data != none: ctx.alloc.free(summary.escapingParameters.data) ..
        if summary.unknownEffectParameters.data != none: ctx.alloc.free(summary.unknownEffectParameters.data) ..
        if summary.mutatedParameters.data != none: ctx.alloc.free(summary.mutatedParameters.data) ..
        if summary.effectCallSites.data != none: ctx.alloc.free(summary.effectCallSites.data) ..
    ..
    if shared.ownershipSummaries.data != none: ctx.alloc.free(shared.ownershipSummaries.data) ..
    if shared.destructible.data != none: ctx.alloc.free(shared.destructible.data) ..
    if shared.destructorMethods.data != none: ctx.alloc.free(shared.destructorMethods.data) ..
    if shared.currentPointerSummaryDependencies.data != none: ctx.alloc.free(shared.currentPointerSummaryDependencies.data) ..
    if shared.ownershipSummaryLookup.entries != none: ctx.alloc.free(shared.ownershipSummaryLookup.entries) ..
    freeDiagnosticListRelated(addrof shared.diagnostics)
    unsafe: shared.diagnostics.free() ..
..

logSafetyPhase(name str, elapsedUs u64, silent bool) !void:
    if silent:
        ret
    ..
    try gl.startLog(log.LogLevel.DEBUG).write("SAFETY PHASE ").write(name).write(": ").writeUint64(elapsedUs).writeLn("µs").end()
..

fileForPath(files fctx.FileArray, path str) !fctx.FileCtx*:
    for i := 0 to files.count():
        file := try files.get(i)
        if strgs.compare(file.path, path):
            ret file
        ..
    ..
    throw errs.outOfBounds("safety specialization file is missing from the checked graph")
..

pub SafetyResult(
    failure error
    diagnostics $str
)

destr SafetyResult.free() void:
    this.diagnostics.free()
..

pub runGraphWithDiagnostics(files fctx.FileArray, strictChecking bool, silent bool) !$SafetyResult:
    if files.count() == 0:
        ret SafetyResult(failure=errs.ok(), diagnostics=try strgs.alloc(0))
    ..
    safetyPathArena = nt.emptyNodeArray[SafetyPathNode*]()
    safetyPathLockStorage = adsl.new()
    defer freeSafetyPathArenaNodes()
    first := try files.get(0)
    shared := Analyzer(
        file=first,
        files=files,
        currentHeader=none,
        borrowTransferRoot=none,
        borrowTransferAnalyzed=false,
        destructible=dclr.emptyDeclArray(),
        destructorMethods=dclr.emptyDeclArray(),
        pointerSummaries=nt.emptyNodeArray[PointerSummary](),
        ownershipSummaries=nt.emptyNodeArray[OwnershipSummary](),
        ownershipSummaryLookup=OwnershipSummaryLookup(entries=none, capacity=0),
        diagnostics=try ls.new[comperr.CompErr](ctx.alloc, none),
        hasErrors=false,
        scope=0,
        returnOwned=false,
        genericSpecialization=false,
        strictChecking=strictChecking,
        boundedContext=none,
        pointerSummaryChanged=false,
        currentPointerSummary=none,
        currentPointerSummaryDependencies=nt.emptyNodeArray[dclr.Decl*](),
    )
    defer freeSafetySummaryState(addrof shared)
    # Pass one records which resolved types have destructor methods.
    phaseStart := time.ticks()
    for i := 0 to files.count():
        file := try files.get(i)
        shared.file = file
        try collectDestructors(addrof shared, addrof file.astRoot)
    ..
    try logSafetyPhase("destructor collection", time.elapsedUs(phaseStart), silent)
    if gl.SAFETY_FEATURES_ENABLED:
        phaseStart = time.ticks()
        try collectPointerSummaries(addrof shared, files)
        try logSafetyPhase("pointer summaries", time.elapsedUs(phaseStart), silent)
    ..
    if gl.SAFETY_FEATURES_ENABLED:
        phaseStart = time.ticks()
        for i := 0 to files.count():
            file := try files.get(i)
            shared.file = file
            try collectOwnershipSummaries(addrof shared, addrof file.astRoot)
        ..
        try logSafetyPhase("ownership summaries", time.elapsedUs(phaseStart), silent)
        shared.ownershipSummaryLookup = try buildOwnershipSummaryLookup(shared.ownershipSummaries)
        phaseStart = time.ticks()
        try propagateUnknownPointerEffects(addrof shared)
        try logSafetyPhase("pointer effect propagation", time.elapsedUs(phaseStart), silent)
    ..
    # Pass two evaluates ownership flow using private analyzer state per file.
    phaseStart = time.ticks()
    try runParallelSafetyChecks(addrof shared, files)
    try logSafetyPhase("parallel ownership flow", time.elapsedUs(phaseStart), silent)
    for diagnosticIndex := 0 to shared.diagnostics.count():
        diagnostic := try shared.diagnostics.get(diagnosticIndex)
        if diagnostic.file != none && diagnostic.file.collectDiagnostics:
            severity u8 = 1
            if diagnostic.sev == comperr.Severity.WARNING:
                severity = 2
            ..
            try diagnostic.file.addFrontendDiagnostic(diagnostic.code, diagnostic.msg, diagnostic.help, severity, diagnostic.org.position)
        ..
    ..
    renderedDiagnostics := try builder.new()
    defer renderedDiagnostics.free()
    for i := 0 to shared.diagnostics.count():
        diagnostic := try shared.diagnostics.get(i)
        try diagnostic.writeTo(renderedDiagnostics.writer())
    ..
    rendered := try renderedDiagnostics.build()
    failure := errs.ok()
    if shared.hasErrors:
        failure = errs.failure("ownership safety checking failed")
    ..
    ret SafetyResult(failure=failure, diagnostics=move rendered)
..

pub runGraph(files fctx.FileArray, strictChecking bool) !error:
    result := try runGraphWithDiagnostics(files, strictChecking, false)
    defer result.free()
    if result.diagnostics.countBytes() > 0:
        try gl.startLog(log.LogLevel.DEFAULT).write(result.diagnostics).end()
    ..
    ret result.failure
..

