#!/usr/bin/env bash
# Share Rust artifacts across worktrees while retaining path-dependent keys.
set -euo pipefail

if [ -z "${SCCACHE_BASEDIRS+x}" ]; then
  if roots="$(git worktree list --porcelain 2>/dev/null)"; then
    SCCACHE_BASEDIRS="$(printf '%s\n' "$roots" | sed -n 's/^worktree //p' | paste -sd: -)"
  else
    SCCACHE_BASEDIRS="$(pwd -P)"
  fi
  export SCCACHE_BASEDIRS
fi
export SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS="${SCCACHE_BASEDIRS_VERBATIM_ENV_DEPS-CARGO_MANIFEST_DIR,CARGO_MANIFEST_PATH}"
exec sccache "$@"
