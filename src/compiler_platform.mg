mod compiler_platform

use "std:strings" strings
use "shared/global" gl

@platform("linux")
pub const DEFAULT_TARGET_TRIPLE str = "x86_64-pc-linux-gnu"

@platform("windows")
pub const DEFAULT_TARGET_TRIPLE str = "x86_64-pc-windows-msvc"

componentEquals(target str, start u64, end u64, expected str) bool:
    expectedLength := expected.countBytes()
    if end - start != expectedLength:
        ret false
    ..
    for i := 0 to expectedLength:
        if strings.byteAt(target, start + i) != strings.byteAt(expected, i):
            ret false
        ..
    ..
    ret true
..

componentStartsWith(target str, start u64, end u64, expected str) bool:
    expectedLength := expected.countBytes()
    if end - start < expectedLength:
        ret false
    ..
    for i := 0 to expectedLength:
        if strings.byteAt(target, start + i) != strings.byteAt(expected, i):
            ret false
        ..
    ..
    ret true
..

hasComponent(target str, expected str) bool:
    targetLength := target.countBytes()
    componentStart u64 = 0
    for i := 0 to targetLength + 1:
        isBoundary := i == targetLength
        if isBoundary == false:
            isBoundary = strings.byteAt(target, i) == 45
        ..
        if isBoundary:
            if componentEquals(target, componentStart, i, expected):
                ret true
            ..
            componentStart = i + 1
        ..
    ..
    ret false
..

hasComponentPrefix(target str, expected str) bool:
    targetLength := target.countBytes()
    componentStart u64 = 0
    for i := 0 to targetLength + 1:
        isBoundary := i == targetLength
        if isBoundary == false:
            isBoundary = strings.byteAt(target, i) == 45
        ..
        if isBoundary:
            if componentStartsWith(target, componentStart, i, expected):
                ret true
            ..
            componentStart = i + 1
        ..
    ..
    ret false
..

pub matches(name str) bool:
    target := gl.targetTriple
    if name == "windows":
        ret hasComponent(target, "windows") || hasComponent(target, "mingw32") || hasComponent(target, "win32")
    ..
    if name == "android":
        ret hasComponentPrefix(target, "android")
    ..
    if name == "darwin":
        ret hasComponent(target, "darwin") || hasComponentPrefix(target, "macosx") || hasComponent(target, "macos")
    ..
    if name == "arm" || name == "thumb":
        ret hasComponentPrefix(target, name)
    ..
    ret hasComponent(target, name)
..

pub isWindows() bool:
    ret matches("windows")
..

pub isMsvcTarget() bool:
    ret isWindows() && hasComponentPrefix(gl.targetTriple, "msvc")
..

pub is32BitTarget() bool:
    target := gl.targetTriple
    if hasComponent(target, "i386") || hasComponent(target, "i486") || hasComponent(target, "i586") || hasComponent(target, "i686") || hasComponent(target, "x86"):
        ret true
    ..
    if hasComponentPrefix(target, "armv") || hasComponentPrefix(target, "armeb") || hasComponentPrefix(target, "thumb") || hasComponent(target, "wasm32") || hasComponent(target, "riscv32") || hasComponent(target, "mips") || hasComponent(target, "mipsel") || hasComponentPrefix(target, "mipsisa32") || hasComponent(target, "powerpc") || hasComponent(target, "sparc"):
        ret true
    ..
    if hasComponent(target, "x32") || hasComponentPrefix(target, "gnux32") || hasComponentPrefix(target, "muslx32"):
        ret true
    ..
    ret false
..
