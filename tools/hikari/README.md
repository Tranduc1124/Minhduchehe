# Hikari setup

This is a standalone LLVM 19 Hikari plugin setup. It contains the plugin build
script, a generic four-pass policy, two compatibility patches, and a small
build probe. No application source files are included.

## Requirements

- macOS: Homebrew `llvm@19`, `cmake`, `ninja`, `python@3.11`, and `git`.
- Linux: LLVM 19 (including Clang, opt, and LLVM CMake files), `cmake`,
  `ninja`, Python 3.9+, and `git`.
- Network access to fetch the pinned Hikari source on the first setup run.

## Build the plugin

```sh
# On macOS, install prerequisites first:
brew install llvm@19 cmake ninja python@3.11

# On Linux, point to your LLVM 19 bin directory if it differs from this default:
export LLVM19_BIN=/usr/lib/llvm-19/bin

bash setup.sh
```

`setup.sh` fetches `lich4/ollvm-pass` at commit
`592f215f852e3957da01b2b15024dc63713a462e`, applies the included patches,
builds the plugin, and runs a four-pass probe. Output stays under `build/`.
Set `HIKARI_SOURCE_DIR` and `HIKARI_BUILD_DIR` to override those build paths.

## Use on a C/C++ file

Run these commands from this directory. Substitute the path to your own source
file and choose `.c` or `.cpp` as appropriate.

```sh
LLVM19_BIN=${LLVM19_BIN:-/usr/lib/llvm-19/bin}
"$LLVM19_BIN/clang" -O2 -emit-llvm -c /path/to/example.c -o /tmp/example.bc
"$LLVM19_BIN/opt" -load-pass-plugin "$PWD/build/hikari-plugin/Hikari.so" \
  '-passes=hikari,function(instnamer),verify' -S /tmp/example.bc \
  -o /tmp/example.hikari.ll
"$LLVM19_BIN/clang" -O0 /tmp/example.hikari.ll -o /tmp/example
```

On macOS use `Hikari.dylib` in place of `Hikari.so`, and set `LLVM19_BIN` to
`$(brew --prefix llvm@19)/bin`. The `opt` command must run from this directory
so the plugin finds `policy.json`. For an iOS project, its compiler integration
must preserve the target SDK, architecture, and Apple code generation settings;
the host example above does not configure an Xcode project.

The policy enables string encryption, block splitting, instruction
substitution, and indirect branching for eligible functions. It does not
guarantee that every function or instruction is changed.
