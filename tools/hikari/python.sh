#!/bin/sh
# Select Python before interpreter startup, even when Xcode rewrites PATH.
set -eu

if [ -n "${HIKARI_PYTHON:-}" ]; then
  case "$HIKARI_PYTHON" in
    /*) ;;
    *) printf '%s\n' '[hikari] HIKARI_PYTHON must be an absolute executable path.' >&2; exit 1 ;;
  esac
else
  HIKARI_PYTHON="$(command -v python3)"
fi
if [ ! -x "$HIKARI_PYTHON" ]; then
  printf '[hikari] Python executable is missing: %s\n' "$HIKARI_PYTHON" >&2
  exit 1
fi

# Build scripts use the standard library and repository modules only.
# -B disables bytecode writes, -E ignores Python environment overrides,
# and -S skips site/sitecustomize before any wrapper imports can run.
unset PYTHONHOME PYTHONPATH
export PYTHONDONTWRITEBYTECODE=1
exec "$HIKARI_PYTHON" -B -E -S "$@"
