#!/usr/bin/env bash
# PoC (#723 Track L): build the macosArm64 framework and compile+run the
# Swift smoke against it. macOS dynamic framework — same ObjC export surface
# as the iOS one, runnable on the host without a simulator.
set -euo pipefail
cd "$(dirname "$0")/.."

# Gradle needs a JDK; this machine keeps it in homebrew, not on PATH.
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"

echo "== building BookqCoreKit (macosArm64) =="
./gradlew :linkReleaseFrameworkMacosArm64 -q 2>&1 | tail -5 || ./gradlew :linkReleaseFrameworkMacosArm64 2>&1 | tail -30

FW_DIR="build/bin/macosArm64/releaseFramework"
echo "== compiling swift smoke =="
swiftc swift-smoke/smoke.swift \
  -F "$FW_DIR" -framework BookqCoreKit \
  -Xlinker -rpath -Xlinker "$(pwd)/$FW_DIR" \
  -o swift-smoke/smoke 2>&1 | head -30

echo "== running =="
./swift-smoke/smoke
