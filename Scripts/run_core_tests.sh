#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

# Build outside the checkout and keep the compiler module cache writable.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="$work/modules"
developer="$(xcode-select -p)"
frameworks="$developer/Library/Developer/Frameworks"
if [ ! -d "$frameworks/Testing.framework" ]; then
    frameworks="$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks"
fi
test -d "$frameworks/Testing.framework"

swiftc -swift-version 5 -enable-testing -emit-module -emit-library -module-name ClockCore \
    -emit-module-path "$work/ClockCore.swiftmodule" -o "$work/libClockCore.dylib" Core/*.swift
cat > "$work/TestRunner.swift" <<'SWIFT'
import Darwin
import Testing

@main struct TestRunner {
    static func main() async {
        let code: CInt = await Testing.__swiftPMEntryPoint()
        exit(code)
    }
}
SWIFT
plugins="$developer/usr/lib/swift/host/plugins/testing"
if [ -d "$plugins" ]; then
    set -- -plugin-path "$plugins"
else
    set --
fi
swiftc "$@" -swift-version 5 -I "$work" -L "$work" -lClockCore -F "$frameworks" -framework Testing \
    -Xlinker -rpath -Xlinker "$work" -Xlinker -rpath -Xlinker "$frameworks" \
    -Xlinker -rpath -Xlinker "$frameworks/../usr/lib" \
    -o "$work/core-tests" Tests/*.swift "$work/TestRunner.swift"
"$work/core-tests"
