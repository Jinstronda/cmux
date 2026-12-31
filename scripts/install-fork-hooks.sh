#!/usr/bin/env bash
# Install upstream cmux git hooks plus fast (<2s) fork pre-commit checks.
# Wraps upstream's pre-commit so its early `exit 0` (when project.pbxproj is
# not staged) never skips fork-pre-commit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$REPO_ROOT"

bash scripts/install-git-hooks.sh

GIT_COMMON_DIR="$(git rev-parse --git-common-dir)"
if [[ "$GIT_COMMON_DIR" != /* ]]; then
  GIT_COMMON_DIR="$REPO_ROOT/$GIT_COMMON_DIR"
fi
TRUSTED_HOOK_DIR="$GIT_COMMON_DIR/cmux-git-hooks"

install -m 0755 scripts/git-hooks/pre-commit "$TRUSTED_HOOK_DIR/upstream-pre-commit"
install -m 0755 scripts/git-hooks/fork-pre-commit "$TRUSTED_HOOK_DIR/fork-pre-commit"

cat > "$TRUSTED_HOOK_DIR/pre-commit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
HOOK_DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd -P)"
"$HOOK_DIR/upstream-pre-commit" "$@"
"$HOOK_DIR/fork-pre-commit" "$@"
EOF
chmod 0755 "$TRUSTED_HOOK_DIR/pre-commit"
echo "==> Installed fork pre-commit checks wrapping upstream cmux git hooks."
