#!/usr/bin/env bash
set -euo pipefail

bundle_dir="$(cd "$(dirname "$0")" && pwd)"
revision=592f215f852e3957da01b2b15024dc63713a462e
source_dir="${HIKARI_SOURCE_DIR:-$bundle_dir/build/hikari-source}"
build_dir="${HIKARI_BUILD_DIR:-$bundle_dir/build/hikari-plugin}"

"$bundle_dir/python.sh" -c \
  'import sys; assert sys.version_info >= (3, 9), "Python 3.9+ is required"; print("[hikari] Python:", sys.executable, sys.version.split()[0])'

if [ -n "${LLVM19_BIN:-}" ]; then
  llvm_bin="$LLVM19_BIN"
elif command -v brew >/dev/null 2>&1; then
  llvm_bin="$(brew --prefix llvm@19)/bin"
else
  llvm_bin=/usr/lib/llvm-19/bin
fi

test -x "$llvm_bin/opt"
case "$("$llvm_bin/llvm-config" --version)" in
  19.*) ;;
  *) printf '%s\n' 'Hikari requires LLVM 19 (set LLVM19_BIN).' >&2; exit 1 ;;
esac
test -f "$(dirname "$llvm_bin")/lib/cmake/llvm/LLVMConfig.cmake"

if [ ! -d "$source_dir/.git" ]; then
  mkdir -p "$source_dir"
  git -C "$source_dir" init
  git -C "$source_dir" remote add origin https://github.com/lich4/ollvm-pass.git
fi
if [ "$(git -C "$source_dir" rev-parse HEAD 2>/dev/null || true)" != "$revision" ]; then
  git -C "$source_dir" fetch --depth 1 origin "$revision"
  git -C "$source_dir" checkout --detach FETCH_HEAD
fi

for patch_name in swift-musttail.patch string-encryption-constants.patch passutils-regex-cache.patch; do
  compat_patch="$bundle_dir/$patch_name"
  if ! git -C "$source_dir" apply --reverse --check "$compat_patch" >/dev/null 2>&1; then
    git -C "$source_dir" apply --check "$compat_patch"
    git -C "$source_dir" apply "$compat_patch"
  fi
done

if command -v ninja >/dev/null 2>&1; then
  cmake_gen=(-G Ninja)
else
  cmake_gen=(-G "Unix Makefiles")
fi
cmake -S "$source_dir/hikari" -B "$build_dir" "${cmake_gen[@]}" \
  -DLLVM_DIR="$(dirname "$llvm_bin")/lib/cmake/llvm" \
  -DCMAKE_CXX_FLAGS="-include filesystem" -Wno-dev
cmake --build "$build_dir" --parallel 2

if [ "$(uname -s)" = Darwin ]; then
  plugin="$build_dir/Hikari.dylib"
else
  plugin="$build_dir/Hikari.so"
fi
test -s "$plugin"

"$llvm_bin/clang" -O2 -emit-llvm -c "$bundle_dir/probe.c" -o "$build_dir/probe.bc"
(
  cd "$bundle_dir"
  "$llvm_bin/opt" -load-pass-plugin "$plugin" \
    '-passes=hikari,function(instnamer),verify' -S \
    "$build_dir/probe.bc" -o "$build_dir/probe.obfuscated.ll" \
    2> "$build_dir/probe.log"
)
for pass in strenc split sub indibr; do
  grep -q ">>>> run $pass on hikari_probe" "$build_dir/probe.log"
done
grep -q 'load atomic i32' "$build_dir/probe.obfuscated.ll"
grep -q 'indirectbr ptr' "$build_dir/probe.obfuscated.ll"
if grep -q 'profile_branch_' "$build_dir/probe.obfuscated.ll"; then
  printf '%s\n' 'Hikari string encryption did not transform the probe.' >&2
  exit 1
fi
"$llvm_bin/clang" -O0 "$build_dir/probe.obfuscated.ll" -o "$build_dir/probe"
"$bundle_dir/python.sh" - "$build_dir/probe" <<'PY'
import subprocess
import sys
subprocess.run([sys.argv[1]], check=True, timeout=30)
PY
printf '[hikari] plugin ready: %s\n' "$plugin"
