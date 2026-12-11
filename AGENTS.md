# AGENTS.md

## Quick summary of project

This is a working self-hosted compiler written in Magma.
The project is divided in multiple parts:

**Frontend**
- Lexer / Parser `src/lexer.mg` `src/parser.mg`
- Semantic / Safety checkers `src/link_checker.mg` `src/safety_checker.mg`
- Textual LLVM IR lowering `src/llmv_lowering.mg`
- ThinLTO bitcode caching `src/llvm_cache.mg`

**Others**
- language server `src/lsp.mg`
- standard library `std/`
- documentation `docs/`

**Executables**
- `./magma` Compiler executable, likely recent build
- `./magma-stable` Compiler executable from a stable-ish checkpoint. Not to be overwritten until the current build is proven to be stable
- PATH's `magma` may refer to the bootstrap compiler implementation written in Go

## Design principles

1. Fixing an issue comes from addressing the root cause, not the symptoms. Addressing the symptoms only hides the issue and makes it harder to resolve
2. Workarounds and shortcuts lead to harder to maintain code, never make use of them, always opt for hard path, even if it involves considerable work
3. Assumptions need to be tested. May it be for optimization or debugging, not testing assumptions lead to unnecessary work
4. Report abnomarlities and broken APIs, do not work around them, seek the issue and propose a fix
5. Ambiguities in the user's requests need to be resolved before proceeding with work
6. Concerning lowering: Variables, arrays and declared IR constructs need to be zero-initialized at the place of declaration in order to prevent breaking optimizations 

## Coding style

1. Do not represent state with strings when it can easily be represented with a enum
2. Use guard clauses instead of nesting code
3. Properly format code, add empty newlines between signficant paragraphs for easier reading
