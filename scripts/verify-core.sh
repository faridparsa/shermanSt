#!/bin/zsh
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
SCRATCH_ARGS=()
if [[ -n "${SHERMANST_SCRATCH_PATH:-}" ]]; then
  SCRATCH_ARGS+=(--scratch-path "$SHERMANST_SCRATCH_PATH")
fi
swift run "${SCRATCH_ARGS[@]}" ShermanStCoreChecks
