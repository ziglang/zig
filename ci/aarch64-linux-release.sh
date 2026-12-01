#!/bin/sh

# Requires cmake ninja-build

set -x
set -e

TARGET="aarch64-linux-musl"
MCPU="baseline"
CACHE_BASENAME="zig+llvm+lld+clang-$TARGET-0.18.0-dev.92+1e1964473"
PREFIX="$HOME/deps/$CACHE_BASENAME"
ZIG="$PREFIX/bin/zig"
SPIRV_TEST_EXECUTOR="$HOME/deps/zig-spirv-test-executor-7af934d"
SPIRV_LOCK_DIR="${ZSF_LOCK_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/lock}/zig-spirv"

export PATH="$HOME/local/bin:$PATH"

# Override the cache directories because they won't actually help other CI runs
# which will be testing alternate versions of zig, and ultimately would just
# fill up space on the hard drive for no reason.
export ZIG_GLOBAL_CACHE_DIR="$PWD/zig-global-cache"
export ZIG_LOCAL_CACHE_DIR="$PWD/zig-local-cache"

mkdir -p build-release
cd build-release

cmake .. \
  -DCMAKE_INSTALL_PREFIX="stage3-release" \
  -DCMAKE_PREFIX_PATH="$PREFIX" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$ZIG;cc;-target;$TARGET;-mcpu=$MCPU" \
  -DCMAKE_CXX_COMPILER="$ZIG;c++;-target;$TARGET;-mcpu=$MCPU" \
  -DZIG_TARGET_TRIPLE="$TARGET" \
  -DZIG_TARGET_MCPU="$MCPU" \
  -DZIG_STATIC=ON \
  -DZIG_NO_LIB=ON \
  -GNinja

ninja install

# Must be done after zig cc is finished.
export ZIG_LIB_DIR="$PWD/../lib"

SPIRV_TEST_EXECUTOR_OUT="$PWD/spirv-test-executor"
stage3-release/bin/zig build \
  --build-file "$SPIRV_TEST_EXECUTOR/build.zig" \
  --prefix "$SPIRV_TEST_EXECUTOR_OUT" \
  --system "$SPIRV_TEST_EXECUTOR/zig-pkg"

mkdir -p "$SPIRV_LOCK_DIR"

stage3-release/bin/zig build install test docs \
  --maxrss "${ZSF_MAX_RSS:-0}" \
  --prefix stage4-release \
  --search-prefix "$PREFIX" \
  --test-timeout 4m \
  -Dtest-runner-no-batch \
  -Dversion-string="$(stage3-release/bin/zig version)" \
  -Dtarget=$TARGET \
  -Dcpu=$MCPU \
  -Doptimize=ReleaseFast \
  -Dstrip \
  -Duse-zig-libcxx \
  -Denable-llvm \
  -Dno-lib \
  -Dspirv-test-executor="$SPIRV_TEST_EXECUTOR_OUT/bin/zig-spirv-test-executor" \
  -Dspirv-test-lock-dir="$SPIRV_LOCK_DIR" \
  ${ZSF_GPU_DRIVERS:+$(printf " -Dspirv-test-driver=%s" $ZSF_GPU_DRIVERS)} \
  -Dskip-non-native

# Ensure that the fuzzer at least compiles.
stage3-release/bin/zig build test-std --fuzz=1K -Dno-lib -Dfuzz-only -Doptimize=ReleaseSafe
stage3-release/bin/zig build test-std --fuzz=1K -Dno-lib -Dfuzz-only -Doptimize=Debug

# Ensure that stage3 and stage4 are byte-for-byte identical.
echo "If the following command fails, it means nondeterminism has been"
echo "introduced, making stage3 and stage4 no longer byte-for-byte identical."
diff stage3-release/bin/zig stage4-release/bin/zig
