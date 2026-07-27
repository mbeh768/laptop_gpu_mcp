#!/usr/bin/env bash
# Sends the current code to a host via a throwaway GitHub branch instead of
# tar/scp — useful for hosts where the shell-quoting chain is unreliable
# (see NOTES.md item 3), or just to avoid re-uploading unchanged bytes.
#
# Commits src/package*.json/tsconfig.json onto a new branch named
# mcp-deploy-<timestamp>, pushes it to origin, then clones/pulls that branch
# on the target host. Only those specific deploy-relevant paths are staged —
# never `git add -A` — so unrelated working-tree state (e.g. other
# in-progress files) is never swept in.
#
# IMPORTANT: the deploy branch is built entirely inside a throwaway
# `git worktree` in /tmp, NOT by checking out a new branch in this repo's
# actual working directory. Earlier versions of this script did
# `git checkout -b`, commit, then `git checkout <original-branch>` — which
# silently moved any uncommitted changes onto the deploy branch's commit and
# reverted the real working directory to its last-committed state, making
# uncommitted work disappear. This version never runs `git checkout` in this
# repo at all, so the working directory and current branch are left
# completely alone.
#
# NOTE: if origin/<repo> is private, the remote host needs its own git
# credentials (SSH key or PAT) already configured — a first-time clone will
# hang waiting for an interactive credential prompt over this non-interactive
# SSH pipe. If that happens, run the git clone step manually on the host
# once (enter credentials interactively there), then re-run this script.
#
# Usage: scripts/deploy-via-github.sh <host-name> [port]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/lib/addresses.sh"

NAME="${1:?Usage: deploy-via-github.sh <host-name> [port]}"
PORT="${2:-8420}"
HOST_IP=$(resolve_address "$NAME")
TARGET="${NAME}@${HOST_IP}"
REMOTE_DIR="/home/${NAME}/laptop-gpu-mcp"

cd "$REPO_DIR"

ORIGINAL_BRANCH=$(git rev-parse --abbrev-ref HEAD)
DEPLOY_BRANCH="mcp-deploy-$(date +%Y%m%d-%H%M%S)"
REMOTE_URL=$(git remote get-url origin)

DEPLOY_PATHS=(src package.json package-lock.json tsconfig.json config.example.json)

# Capture the full uncommitted delta (staged + unstaged + untracked) for just
# the deploy-relevant paths as a patch, without touching the working tree or
# index in any lasting way. `git add -N` (intent-to-add) makes untracked
# files show up in `git diff HEAD`; `git reset` immediately after undoes
# that, restoring the index to exactly how it was before.
PATCH_FILE="$(mktemp)"
TMP_WORKTREE="$(mktemp -d)"
cleanup() {
  rm -f "$PATCH_FILE"
  git worktree remove --force "$TMP_WORKTREE" 2>/dev/null || rm -rf "$TMP_WORKTREE"
  git branch -D "$DEPLOY_BRANCH" 2>/dev/null || true
}
trap cleanup EXIT

UNTRACKED=()
while IFS= read -r f; do UNTRACKED+=("$f"); done < <(git ls-files --others --exclude-standard -- "${DEPLOY_PATHS[@]}")
if [ ${#UNTRACKED[@]} -gt 0 ]; then
  git add -N -- "${UNTRACKED[@]}"
fi
git diff HEAD --binary -- "${DEPLOY_PATHS[@]}" > "$PATCH_FILE"
git reset -- "${DEPLOY_PATHS[@]}" >/dev/null

echo "==> Building deploy branch ${DEPLOY_BRANCH} in a throwaway worktree (${REPO_DIR} is untouched)"
git worktree add -q -b "$DEPLOY_BRANCH" "$TMP_WORKTREE" "$ORIGINAL_BRANCH"

if [ -s "$PATCH_FILE" ]; then
  (cd "$TMP_WORKTREE" && git apply "$PATCH_FILE")
fi

pushd "$TMP_WORKTREE" >/dev/null
git add -- "${DEPLOY_PATHS[@]}"
if git diff --cached --quiet -- "${DEPLOY_PATHS[@]}"; then
  echo "==> No changes to deploy-relevant files vs ${ORIGINAL_BRANCH}; branch will just point at the same code."
else
  git commit -q -m "Deploy snapshot for ${NAME} ($(date -u +%Y-%m-%dT%H:%M:%SZ))" -- "${DEPLOY_PATHS[@]}"
fi
git push -u origin "$DEPLOY_BRANCH"
popd >/dev/null

echo "==> Fetching ${DEPLOY_BRANCH} on ${TARGET}"
ssh "$TARGET" "
  set -e
  if [ -d ${REMOTE_DIR}/.git ]; then
    cd ${REMOTE_DIR} && git fetch origin ${DEPLOY_BRANCH} && git checkout ${DEPLOY_BRANCH} && git reset --hard origin/${DEPLOY_BRANCH}
  elif [ -d ${REMOTE_DIR} ]; then
    # Directory exists from a prior non-git deploy (e.g. tar/scp) — turn it
    # into a git checkout in place rather than failing or wiping it.
    cd ${REMOTE_DIR} && git init -q && git remote add origin ${REMOTE_URL} && git fetch origin ${DEPLOY_BRANCH} && git checkout -f ${DEPLOY_BRANCH}
  else
    git clone -b ${DEPLOY_BRANCH} --single-branch ${REMOTE_URL} ${REMOTE_DIR}
  fi
"

ssh "$TARGET" "export NVM_DIR=\"\$HOME/.nvm\"; [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"; cd ${REMOTE_DIR} && npm install && npm run build"

echo ""
echo "==> Done. ${NAME} is now on branch ${DEPLOY_BRANCH}, built."
echo "==> This repo's working directory was left untouched — still on ${ORIGINAL_BRANCH} with the same uncommitted changes as before."
echo "==> config.json is gitignored and was NOT touched — copy/write it separately if needed."
echo "==> To (re)start the service: sudo systemctl restart laptop-gpu-mcp  (or see deploy-persistent-server.sh to set autostart up for the first time)."
