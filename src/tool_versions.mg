mod tool_versions

# Probe for llvm tooling versions, used for cache fingerprinting
# @author codex (GPT6 Luna)

use "llvm_tools" llvm_tools

use "std:process" proc
use "std:strings" strings
use "std:errors" errors
use "std:future" fut
use "std:executor" executor
use "shared/global" gl

pub ToolVersions(
    llvmVersionText str
    optVersionText str
    clangVersionText str
)

destr ToolVersions.free() void:
    this.llvmVersionText.free()
    this.optVersionText.free()
    this.clangVersionText.free()
..

captureToolVersion(executable str, launchMessage str) !$str:
    tool := try llvm_tools.executable(executable)
    defer tool.free()
    output, captureError := proc.capture(tool, []str("--version"))
    onerror output.free()
    if errors.isNative(captureError):
        throw errors.native(errors.nativeCode(captureError), launchMessage)
    ..
    if captureError.code() != 0:
        throw captureError
    ..
    ret move output
..

runToolVersionProbe(task bool*) !$str:
    task = task
    llvmOutput := try captureToolVersion("llvm-as", "could not run llvm-as --version; check the LLVM tools on PATH")
    defer llvmOutput.free()
    optOutput := try captureToolVersion("opt", "could not run opt --version; check the LLVM tools on PATH")
    defer optOutput.free()
    clangOutput := try captureToolVersion("clang", "could not run clang --version; check the LLVM tools on PATH")
    defer clangOutput.free()
    separator := "\n--MAGMA-TOOL-VERSION--\n"
    llvmAndSeparator := try strings.concat(llvmOutput, separator)
    defer llvmAndSeparator.free()
    llvmOpt := try strings.concat(llvmAndSeparator, optOutput)
    defer llvmOpt.free()
    llvmOptSeparator := try strings.concat(llvmOpt, separator)
    defer llvmOptSeparator.free()
    ret try strings.concat(llvmOptSeparator, clangOutput)
..

pub startToolVersionProbe(active bool) !$fut.Future[str]:
    if not active:
        ret fut.Future[str](state=none, task=executor.Awaitable[u64, executor.RawTask](value=0, context=none, awaitRaw=none))
    ..
    ret try fut.new[str, bool](ctx.exec, runToolVersionProbe, true)
..

pub awaitToolVersion(value $fut.Future[str]) !$str:
    ret try value.await()
..

# Consumes an optional probe future. LSP runs return empty version fields
# without starting a subprocess; CLI runs await and decode the active probe.
pub awaitToolVersionsIfActive(value $fut.Future[str]) !$ToolVersions:
    if value.state == none:
        ignored u64 = try value.task.await()
        ret ToolVersions(
            llvmVersionText=try strings.alloc(0),
            optVersionText=try strings.alloc(0),
            clangVersionText=try strings.alloc(0),
        )
    ..
    encoded := try awaitToolVersion(move value)
    ret try decodeToolVersions(move encoded)
..

awaitAndFreeToolVersion(value $fut.Future[str]) !bool:
    if value.state == none:
        ignored u64 = try value.task.await()
        ret true
    ..
    output := try awaitToolVersion(move value)
    output.free()
    ret true
..

pub discardToolVersionFuture(value $fut.Future[str]) void:
    drained bool, awaitError error = awaitAndFreeToolVersion(move value)
    drained = drained
    awaitError = awaitError
..

pub decodeToolVersions(encoded $str) !$ToolVersions:
    defer encoded.free()
    parts := try strings.split(encoded, "\n--MAGMA-TOOL-VERSION--\n")
    defer parts.free()
    if parts.size != 3: throw errors.invalidArgument("invalid tool version result") ..
    llvmVersionText := try strings.copy(parts.get(0))
    onerror llvmVersionText.free()
    optVersionText := try strings.copy(parts.get(1))
    onerror optVersionText.free()
    clangVersionText := try strings.copy(parts.get(2))
    ret ToolVersions(
        llvmVersionText=move llvmVersionText,
        optVersionText=move optVersionText,
        clangVersionText=move clangVersionText,
    )
..

