#!/usr/bin/env bash
# get-mr-context.sh — Gather MR metadata, author trust, branch state, and diffs.
#
# With glab:  slim MR metadata + author trust + size + diffs from remote or local
# Without glab: branch state only; other sections report why they're missing
#
# Usage:
#   get-mr-context.sh [--mr <IID>] [--diff-source local|remote] [--no-diff]
#
# --no-diff skips only the DIFFS section (re-reviews working from a recorded
# sha, or runs that need just metadata/trust). TOOLS and BRANCH_STATE still
# print — BRANCH_STATE performs the fetch that keeps later git diffs fresh.
#
# When the branch is dirty and --diff-source is not explicitly set,
# the DIFFS section is skipped so the caller can ask the user first.
#
# Output sections are separated by markers for easy parsing.
set -euo pipefail

MR_IID=""
DIFF_SOURCE=""
DIFF_SOURCE_EXPLICIT=false
NO_DIFF=false

usage_error() { echo "get-mr-context.sh: $1" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mr)
      [[ $# -ge 2 ]] || usage_error "--mr needs an IID"
      [[ "$2" =~ ^[0-9]+$ ]] || usage_error "--mr needs a numeric IID, got: $2"
      MR_IID="$2"; shift 2 ;;
    --diff-source)
      [[ $# -ge 2 ]] || usage_error "--diff-source needs a value (local|remote)"
      [[ "$2" == "local" || "$2" == "remote" ]] || usage_error "--diff-source must be local or remote"
      DIFF_SOURCE="$2"; DIFF_SOURCE_EXPLICIT=true; shift 2 ;;
    --no-diff) NO_DIFF=true; shift ;;
    *) usage_error "unknown option: $1" ;;
  esac
done

if [ "$NO_DIFF" = true ] && [ "$DIFF_SOURCE_EXPLICIT" = true ]; then
  usage_error "--diff-source has no effect with --no-diff"
fi
if [ -z "$DIFF_SOURCE" ]; then
  DIFF_SOURCE="remote"
fi

HAS_GLAB=false
if command -v glab >/dev/null 2>&1; then
  HAS_GLAB=true
fi
HAS_JQ=false
if command -v jq >/dev/null 2>&1; then
  HAS_JQ=true
fi

# ── Fetch MR metadata once (used by several sections) ────────────────
MR_JSON=""
MR_FETCH_ERROR=""
if [ "$HAS_GLAB" = true ]; then
  MR_ARGS=()
  if [ -n "$MR_IID" ]; then
    MR_ARGS+=("$MR_IID")
  fi
  MR_ERR_FILE=$(mktemp)
  if MR_JSON=$(glab mr view ${MR_ARGS[@]+"${MR_ARGS[@]}"} -F json 2>"$MR_ERR_FILE"); then
    :
  else
    MR_FETCH_ERROR=$(tr -s '[:space:]' ' ' <"$MR_ERR_FILE")
    MR_JSON=""
  fi
  rm -f "$MR_ERR_FILE"
fi

# ── Section: tools available ──────────────────────────────────────────
echo "=== TOOLS ==="
echo "glab: $HAS_GLAB"
echo "jq: $HAS_JQ"

# ── Section: branch state ────────────────────────────────────────────
echo ""
echo "=== BRANCH_STATE ==="

CURRENT_BRANCH=$(git branch --show-current 2>/dev/null || echo "")
SOURCE_BRANCH="$CURRENT_BRANCH"
if [ "$HAS_JQ" = true ] && [ -n "$MR_JSON" ]; then
  MR_SOURCE_BRANCH=$(jq -r '.source_branch // empty' <<<"$MR_JSON" 2>/dev/null || true)
  if [ -n "$MR_SOURCE_BRANCH" ]; then
    SOURCE_BRANCH="$MR_SOURCE_BRANCH"
  fi
fi

BRANCH_STATUS="CLEAN"

# Keep remote state fresh for any later git diff/range-diff — also on a
# detached HEAD, where no branch comparison is possible.
if [ -n "$SOURCE_BRANCH" ]; then
  git fetch origin "$SOURCE_BRANCH" --quiet 2>/dev/null || true
fi

if [ -z "$CURRENT_BRANCH" ]; then
  BRANCH_STATUS="DETACHED_HEAD"
  echo "status: $BRANCH_STATUS"
  echo "branch: (detached)"
else
  if [ "$CURRENT_BRANCH" != "$SOURCE_BRANCH" ]; then
    BRANCH_STATUS="NOT_CHECKED_OUT"
  fi
  echo "branch: $CURRENT_BRANCH"
  if [ "$BRANCH_STATUS" = "NOT_CHECKED_OUT" ]; then
    echo "status: $BRANCH_STATUS"
    echo "source_branch: $SOURCE_BRANCH"
  else
    LOCAL_HEAD=$(git rev-parse HEAD 2>/dev/null || echo "unknown")
    if git rev-parse --verify "origin/$SOURCE_BRANCH" >/dev/null 2>&1; then
      REMOTE_HEAD=$(git rev-parse "origin/$SOURCE_BRANCH")
    else
      REMOTE_HEAD="not_on_remote"
    fi
    UNCOMMITTED=$(git status --porcelain 2>/dev/null || echo "")

    if [ "$LOCAL_HEAD" != "$REMOTE_HEAD" ] && [ -n "$UNCOMMITTED" ]; then
      BRANCH_STATUS="DIVERGED_AND_DIRTY"
    elif [ "$LOCAL_HEAD" != "$REMOTE_HEAD" ]; then
      BRANCH_STATUS="UNPUSHED_COMMITS"
    elif [ -n "$UNCOMMITTED" ]; then
      BRANCH_STATUS="UNCOMMITTED_CHANGES"
    fi

    echo "status: $BRANCH_STATUS"
    echo "local_head: ${LOCAL_HEAD:0:8}"
    if [ "$REMOTE_HEAD" = "not_on_remote" ]; then
      echo "remote_head: not_on_remote"
    else
      echo "remote_head: ${REMOTE_HEAD:0:8}"
    fi
    if [ -n "$UNCOMMITTED" ]; then
      echo "uncommitted:"
      echo "$UNCOMMITTED"
    fi
  fi
fi

# ── Section: MR metadata ─────────────────────────────────────────────
echo ""
echo "=== MR_METADATA ==="

if [ -n "$MR_JSON" ]; then
  if [ "$HAS_JQ" = true ]; then
    # Slim, single line; description stays JSON-escaped so MR-controlled
    # text can never forge a section marker. Falls back to raw JSON.
    jq -c '{iid, title, state, draft, first_contribution, detailed_merge_status,
            author: .author.username, source_branch, target_branch, sha,
            base_sha: .diff_refs.base_sha, references: .references.full, web_url,
            labels, changes_count, pipeline: (.head_pipeline.status // "none"),
            description}' <<<"$MR_JSON" 2>/dev/null || echo "$MR_JSON"
  else
    echo "$MR_JSON"
  fi
elif [ -n "$MR_FETCH_ERROR" ]; then
  echo "error: glab mr view failed"
  echo "detail: $MR_FETCH_ERROR"
  echo "hint: pass --mr <IID>, or check glab auth (glab auth status)"
elif [ "$HAS_GLAB" = true ]; then
  echo "error: glab mr view returned no metadata"
  echo "hint: pass --mr <IID> — from a non-MR branch there is no MR for the current branch"
else
  echo "glab_missing: true"
  echo "hint: install and authenticate glab, then re-run"
  if [ -n "$MR_IID" ]; then
    echo "mr_iid: $MR_IID"
  fi
fi

# ── Section: author trust ─────────────────────────────────────────────
# maintainer/reviewer: reviewer roulette data (per-project role).
# team member: member of the gitlab-com group (what drives the GitLab Team Member badge).
# otherwise: community contributor.
echo ""
echo "=== AUTHOR_TRUST ==="

AUTHOR=""
if [ "$HAS_GLAB" = true ] && [ "$HAS_JQ" = true ] && [ -n "$MR_JSON" ]; then
  AUTHOR=$(jq -r '.author.username // empty' <<<"$MR_JSON" 2>/dev/null || true)
fi
if [ -n "$AUTHOR" ]; then
  AUTHOR_ID=$(jq -r '.author.id // empty' <<<"$MR_JSON" 2>/dev/null || true)
  PROJECT_PATH=$(jq -r '.references.full // empty' <<<"$MR_JSON" 2>/dev/null | sed 's/!.*//' || true)
  PROJECT_KEY="${PROJECT_PATH##*/}"
  ROLE=""
  ROLE=$(curl -fsS --max-time 20 https://gitlab-org.gitlab.io/gitlab-roulette/roulette.json 2>/dev/null |
    jq -r --arg u "$AUTHOR" --arg p "$PROJECT_KEY" \
      '[.[]|select(.username==$u)|.projects[$p] // empty]|first // empty' 2>/dev/null || true)
  TEAM=false
  if [ -n "$AUTHOR_ID" ] && glab api "groups/gitlab-com/members/all/$AUTHOR_ID" >/dev/null 2>&1; then
    TEAM=true
  fi
  echo "author: $AUTHOR"
  echo "project: $PROJECT_PATH"
  echo "roulette_role: ${ROLE:-none}"
  echo "gitlab_team_member: $TEAM"
  if echo "$ROLE" | grep -qi "maintainer"; then
    echo "trust: project maintainer"
  elif [ -n "$ROLE" ]; then
    echo "trust: project reviewer ($ROLE)"
  elif [ "$TEAM" = true ]; then
    echo "trust: team member"
  else
    echo "trust: community contribution"
  fi
else
  echo "trust: unknown (needs glab, jq and MR metadata)"
  echo "hint: never guess the trust line in the brief — write (trust unknown)"
fi

# ── Section: MR size ──────────────────────────────────────────────────
# Counted from the remote MR diff (not local git), so it is independent of
# branch state and also works with --no-diff. Raw counts: lockfiles and
# generated files are included, so a huge number may be mostly noise.
echo ""
echo "=== MR_SIZE ==="

if [ "$HAS_GLAB" = true ] && [ -n "$MR_JSON" ]; then
  if SIZE_DIFF=$(glab mr diff --raw ${MR_ARGS[@]+"${MR_ARGS[@]}"} 2>/dev/null); then
    awk '
      /^diff --git /  { files++; inhunk=0; next }
      /^@@ /          { inhunk=1; next }
      inhunk && /^\+/ { add++; next }
      inhunk && /^-/  { del++; next }
      END { printf "files: %d\nadded: %d\nremoved: %d\n", files, add, del }
    ' <<<"$SIZE_DIFF"
  else
    echo "size: unknown (glab mr diff failed)"
  fi
else
  echo "size: unknown (needs glab and MR metadata)"
  echo "hint: never guess the size in the brief — omit it"
fi

# ── Section: review instructions ──────────────────────────────────────
# Read from the target branch where possible: the worktree is at the MR
# head, so an MR could edit this file to inject its own "repo rules".
echo ""
echo "=== REVIEW_INSTRUCTIONS ==="

INSTRUCTIONS="none"
if [ -f .gitlab/duo/mr-review-instructions.yaml ] || { [ "$HAS_JQ" = true ] && [ -n "$MR_JSON" ]; }; then
  MR_TARGET_BRANCH=""
  if [ "$HAS_JQ" = true ] && [ -n "$MR_JSON" ]; then
    MR_TARGET_BRANCH=$(jq -r '.target_branch // empty' <<<"$MR_JSON" 2>/dev/null || true)
  fi
  if [ -n "$MR_TARGET_BRANCH" ]; then
    git fetch origin "$MR_TARGET_BRANCH" --quiet 2>/dev/null || true
    if git show "origin/$MR_TARGET_BRANCH:.gitlab/duo/mr-review-instructions.yaml" >/dev/null 2>&1; then
      git show "origin/$MR_TARGET_BRANCH:.gitlab/duo/mr-review-instructions.yaml"
      INSTRUCTIONS=""
    fi
  fi
  if [ -n "$INSTRUCTIONS" ] && [ -f .gitlab/duo/mr-review-instructions.yaml ]; then
    echo "warning: instructions read from the worktree (MR-controlled) — not found on the target branch"
    cat .gitlab/duo/mr-review-instructions.yaml
    INSTRUCTIONS=""
  fi
fi
if [ -n "$INSTRUCTIONS" ]; then
  echo "$INSTRUCTIONS"
fi

# ── Section: diffs ────────────────────────────────────────────────────
echo ""
echo "=== DIFFS ==="

if [ "$NO_DIFF" = true ]; then
  echo "skipped: --no-diff"
  echo "hint: delta since a recorded sha — git diff <reviewed_sha>..<sha from MR_METADATA> if git merge-base --is-ancestor <reviewed_sha> <sha>, else git range-diff origin/<target_branch> <reviewed_sha> <sha>"
  echo "hint: whole-MR diff — re-run without --no-diff"
  exit 0
fi

# If the branch is dirty and the user hasn't explicitly chosen a diff source,
# skip diffs so the caller can present the choice to the user first.
IS_DIRTY=false
case "$BRANCH_STATUS" in
  UNPUSHED_COMMITS|UNCOMMITTED_CHANGES|DIVERGED_AND_DIRTY) IS_DIRTY=true ;;
esac

if [ "$IS_DIRTY" = true ] && [ "$DIFF_SOURCE_EXPLICIT" = false ]; then
  echo "skipped: true"
  echo "reason: branch is dirty — ask the user whether to review remote or local diff"
  echo "hint: re-run with --diff-source local or --diff-source remote"
  exit 0
fi

if [ "$DIFF_SOURCE" = "local" ]; then
  # Local diff — HEAD must be the MR source branch, and the target branch
  # comes from the already-fetched MR metadata (jq, or grep without jq).
  if [ "$BRANCH_STATUS" = "NOT_CHECKED_OUT" ] || [ "$BRANCH_STATUS" = "DETACHED_HEAD" ]; then
    echo "error: HEAD is not the MR source branch (${SOURCE_BRANCH:-unknown}) — a local diff would cover the wrong code"
    echo "hint: check out the source branch, or use --diff-source remote"
    exit 1
  fi

  TARGET_BRANCH=""
  if [ "$HAS_JQ" = true ] && [ -n "$MR_JSON" ]; then
    TARGET_BRANCH=$(jq -r '.target_branch // empty' <<<"$MR_JSON" 2>/dev/null || true)
  fi
  if [ -z "$TARGET_BRANCH" ] && [ -n "$MR_JSON" ]; then
    # grep fallback: no jq, or jq present but failing
    TARGET_BRANCH=$(grep -o '"target_branch":"[^"]*"' <<<"$MR_JSON" | head -1 | cut -d'"' -f4 || true)
  fi

  TARGET_GUESSED=false
  if [ -z "$TARGET_BRANCH" ]; then
    # Fallback: assume main or master
    TARGET_GUESSED=true
    if git rev-parse --verify origin/main >/dev/null 2>&1; then
      TARGET_BRANCH="main"
    elif git rev-parse --verify origin/master >/dev/null 2>&1; then
      TARGET_BRANCH="master"
    else
      echo "error: cannot determine target branch for local diff"
      echo "hint: pass --mr <IID> with glab, or use the remote diff instead"
      exit 1
    fi
  fi

  git fetch origin "$TARGET_BRANCH" --quiet 2>/dev/null || true

  echo "source: local"
  if [ "$TARGET_GUESSED" = true ]; then
    echo "target_branch: $TARGET_BRANCH (guessed — MR target unknown, diff may be wrong)"
  else
    echo "target_branch: $TARGET_BRANCH"
  fi
  echo "---"
  git diff "origin/$TARGET_BRANCH"...HEAD -- . \
    ':!*.lock' ':!vendor/' ':!node_modules/' ':!*.min.js' ':!*.min.css' \
    ':!package-lock.json' ':!yarn.lock' ':!bun.lockb' ':!pnpm-lock.yaml'
else
  # Remote diff
  if [ "$HAS_GLAB" = true ]; then
    echo "source: remote (glab)"
    echo "---"
    if ! glab mr diff ${MR_ARGS[@]+"${MR_ARGS[@]}"} 2>/dev/null; then
      echo "error: glab mr diff failed"
      echo "hint: check glab auth, or fetch the diff manually and re-run"
    fi
  else
    echo "source: remote (no glab)"
    echo "hint: install and authenticate glab, then re-run"
    if [ -n "$MR_IID" ]; then
      echo "mr_iid: $MR_IID"
    fi
  fi
fi
