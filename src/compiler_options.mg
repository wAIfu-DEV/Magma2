mod compiler_options

pub CompilerFlags(
    executablePath str
    threadCnt u64
    optLevel u64
    timings bool
    timingsPerFile bool
    debug bool
    verbose bool
    explainCache bool
    version bool
    run bool
    output str
    input str
    stdRoot str
    emit str
    target str
    help bool
    naked bool
    moddingFeature bool
    strictChecking bool
    lsp bool
    lspPort u64
    lspDebugAlloc bool
    uglyDiag bool
)

