#!/usr/bin/env bash
# Installs the pre-push hook into this repository only. Opt-in: nothing else
# installs it.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -n "$(git -C "$ROOT_DIR" config core.hooksPath || true)" ]]; then
  echo "install-hooks: core.hooksPath is set, so your hooks live outside this repository. Call script/gate.sh --fast from your own pre-push hook instead." >&2
  exit 1
fi
HOOKS_DIR="$(cd "$ROOT_DIR" && cd "$(git rev-parse --git-common-dir)" && pwd)/hooks"
HOOK="$HOOKS_DIR/pre-push"
if [[ -e "$HOOK" ]] && ! grep -q "MacBrain pre-push hook" "$HOOK"; then
  echo "install-hooks: $HOOK exists and is not MacBrain's; nothing was changed." >&2
  exit 1
fi
mkdir -p "$HOOKS_DIR"
install -m 755 "$ROOT_DIR/script/hooks/pre-push" "$HOOK"
echo "Installed $HOOK"
echo "It builds and runs the leak and relevance barrages before each push. Skip it once with git push --no-verify."
