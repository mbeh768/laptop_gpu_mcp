#!/usr/bin/env bash
# Generalized version of deploy-via-github.sh — sends any local git repo to
# any host via a throwaway git branch, instead of tar/scp. No build step
# assumed (unlike deploy-via-github.sh, which is laptop-gpu-mcp-specific and
# runs npm install/build). Useful for private repos where the shell-quoting
# chain is unreliable, or to avoid re-uploading unchanged bytes.
#
# Commits the given paths (or the whole working tree if none given) onto a
# new branch named mcp-deploy-<timestamp>, pushes it to origin, then
# clones/fetches that branch on the target host.
#
# IMPORTANT: the deploy branch is built entirely inside a throwaway
# `git worktree` in /tmp, NOT by checking out a new branch in your actual
# working directory. Earlier versions of this script did `git checkout -b`,
# commit, then `git checkout <original-branch>` — which silently moved any
# uncommitted changes onto the deploy branch's commit and reverted the real
# working directory to its last-committed state, making uncommitted work
# disappear. This version never runs `git checkout` in $LOCAL_REPO at all,
# so your working directory and current branch are left completely alone.
#
# NOTE: if the source repo is private, both your local machine (to push) and
# the remote host (to clone/fetch) need working git credentials already
# configured. A first-time clone on a host with no credentials will hang
# waiting for an interactive prompt over this non-interactive SSH pipe — if
# that happens, run the git clone step manually on the host once, then
# re-run this script.
#
# Usage:
#   deploy-repo-via-github.sh <host-name> <local-repo-dir> <remote-dir> [path ...]
#
#   <host-name>       key in address_book.json (this repo's copy is used to
#                     resolve it; SSH user is assumed to match the name)
#   <local-repo-dir>  path to the local git repo to send (any repo, any dir)
#   <remote-dir>      absolute path to place/update the repo at on the host
#   [path ...]        optional list of paths (relative to repo root) to
#                     stage/commit onto the deploy branch. Omit to commit
#                     the entire current working tree state instead.
set -euo pipefail

SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
  DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [[ "$SOURCE" != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
source "$SCRIPT_DIR/lib/addresses.sh"

NAME="${1:?Usage: deploy-repo-via-github.sh <host-name> <local-repo-dir> <remote-dir> [path ...]}"
LOCAL_REPO="${2:?Usage: deploy-repo-via-github.sh <host-name> <local-repo-dir> <remote-dir> [path ...]}"
REMOTE_DIR="${3:?Usage: deploy-repo-via-github.sh <host-name> <local-repo-dir> <remote-dir> [path ...]}"
shift 3
DEPLOY_PATHS=("$@")

HOST_IP=$(resolve_address "$NAME")
TARGET="${NAME}@${HOST_IP}"

LOCAL_REPO="$(cd "$LOCAL_REPO" && pwd)"
cd "$LOCAL_REPO"

ORIGINAL_BRANCH=$(git rev-parse --abbrev-ref HEAD)
DEPLOY_BRANCH="mcp-deploy-$(date +%Y%m%d-%H%M%S)"
REMOTE_URL=$(git remote get-url origin)

# Capture the full uncommitted delta (staged + unstaged + untracked) as a
# patch, without touching the working tree or index in any lasting way.
# `git add -N` (intent-to-add) makes untracked files show up in `git diff
# HEAD`; `git reset` immediately after undoes that, restoring the index to
# exactly how it was before.
PATCH_FILE="$(mktemp)"
TMP_WORKTREE="$(mktemp -d)"
cleanup() {
  rm -f "$PATCH_FILE"
  git worktree remove --force "$TMP_WORKTREE" 2>/dev/null || rm -rf "$TMP_WORKTREE"
  git branch -D "$DEPLOY_BRANCH" 2>/dev/null || true
}
trap cleanup EXIT

UNTRACKED=()
while IFS= read -r f; do UNTRACKED+=("$f"); done < <(git ls-files --others --exclude-standard)
if [ ${#UNTRACKED[@]} -gt 0 ]; then
  git add -N -- "${UNTRACKED[@]}"
fi
git diff HEAD --binary > "$PATCH_FILE"
git reset -- . >/dev/null

echo "==> Building deploy branch ${DEPLOY_BRANCH} in a throwaway worktree (${LOCAL_REPO} is untouched)"
git worktree add -q -b "$DEPLOY_BRANCH" "$TMP_WORKTREE" "$ORIGINAL_BRANCH"

if [ -s "$PATCH_FILE" ]; then
  (cd "$TMP_WORKTREE" && git apply "$PATCH_FILE")
fi

pushd "$TMP_WORKTREE" >/dev/null

if [ ${#DEPLOY_PATHS[@]} -eq 0 ]; then
  git add -A
  if git diff --cached --quiet; then
    echo "==> No changes to deploy vs ${ORIGINAL_BRANCH}; branch will just point at the same code."
  else
    git commit -q -m "Deploy snapshot for ${NAME} ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  fi
else
  git add -- "${DEPLOY_PATHS[@]}"
  if git diff --cached --quiet -- "${DEPLOY_PATHS[@]}"; then
    echo "==> No changes to deploy-relevant paths vs ${ORIGINAL_BRANCH}; branch will just point at the same code."
  else
    # Commit only these paths, even if unrelated files happen to be staged
    # in the index from other in-progress work — never sweep in unrelated state.
    git commit -q -m "Deploy snapshot for ${NAME} ($(date -u +%Y-%m-%dT%H:%M:%SZ))" -- "${DEPLOY_PATHS[@]}"
  fi
fi

git push -u origin "$DEPLOY_BRANCH"
popd >/dev/null

echo "==> Fetching ${DEPLOY_BRANCH} on ${TARGET}:${REMOTE_DIR}"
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

echo ""
echo "==> Done. ${NAME}:${REMOTE_DIR} is now on branch ${DEPLOY_BRANCH}."
echo "==> Your local working directory (${LOCAL_REPO}) was left untouched — still on ${ORIGINAL_BRANCH} with the same uncommitted changes as before."
echo "==> No build step was run (this script is build-agnostic) — run whatever install/build the target repo needs yourself, e.g.:"
echo "    ssh ${TARGET} 'cd ${REMOTE_DIR} && <your install/build command>'"
