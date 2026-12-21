#!/usr/bin/env bash
# Delegate edit task to Aider + Claude (Anthropic API-key lane) via 9router,
# inside an isolated worktree. Never calls Claude Code CLI (Anthropic refuses
# Claude Code identity on these API keys with "credit balance is too low";
# plain Messages API calls through Aider work — smoke 2026-12-18).
# Usage: run-aider-claude-api.sh <tier|model-id> <feat-slug> "<task spec>" <file1> [file2 ...]
#   tier: fable | opus | sonnet | haiku   (or a full allowlisted id, e.g. claude-opus-5-5)
# Output: prints worktree path + diff summary; never auto-commits.
# Review mode (fallback when code-reviewer is out of quota): CLAUDE_API_REVIEW=1 →
#   aider --chat-mode ask (read-only, answer in the log); any file change = FAIL.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_common.sh
source "$DIR/_common.sh"

if [[ $# -lt 4 ]]; then
  echo "Usage: $0 <fable|opus|sonnet|haiku> <feat-slug> \"<task>\" <file...>" >&2
  exit 1
fi

TIER="$1"; FEAT="$2"; TASK="$3"; shift 3
FILES=("$@")

# Only models 9router's anthropic lane accepts (strictModels, 9router c4a0bfa0).
case "$TIER" in
  fable)  MODEL_ID=claude-fable-5-2 ;;
  opus)   MODEL_ID=claude-opus-5-5 ;;
  sonnet) MODEL_ID=claude-sonnet-5-5 ;;
  haiku)  MODEL_ID=claude-haiku-5-5 ;;
  claude-fable-5-2|claude-fable-5|claude-opus-5-5|claude-sonnet-5-5|claude-haiku-5-5) MODEL_ID="$TIER" ;;
  *) echo "ERROR: model '$TIER' not allowed (fable|opus|sonnet|haiku or allowlisted claude-* id)" >&2; exit 1 ;;
esac

scan_task_for_secrets "$TASK" || exit 1

_BASE_URL_OVERRIDE="${CLAUDE_API_BASE_URL:-}"
load_env_chain
# ponytail: repo .env usually lacks 9router creds → fall back to the shared
# machine credential file (override AI_9ROUTER_ENV_FILE). Parsed, never echoed.
if [[ -z "${PROXY_9ROUTER_TOKEN:-}" || -z "${PROXY_9ROUTER_BASE_URL:-}" ]]; then
  _envf="${AI_9ROUTER_ENV_FILE:-$HOME/Data/Local/Working/security_envs/ai/9router/9router_llm.env}"
  if [[ -f "$_envf" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" =~ ^[[:space:]]*(AI_9ROUTER_[A-Z_]+)=(.*)$ ]]; then
        k="${BASH_REMATCH[1]}" v="${BASH_REMATCH[2]}"
        [[ "$v" =~ ^\"(.*)\"$ ]] && v="${BASH_REMATCH[1]}"; [[ "$v" =~ ^\'(.*)\'$ ]] && v="${BASH_REMATCH[1]}"
        export "$k=$v"
      fi
    done < "$_envf"
    : "${PROXY_9ROUTER_BASE_URL:=${AI_9ROUTER_BASE_URL:-}}"
    : "${PROXY_9ROUTER_TOKEN:=${AI_9ROUTER_API_KEY:-${AI_9ROUTER_TOKEN:-}}}"
  fi
fi
require_env PROXY_9ROUTER_TOKEN
if [[ -n "$_BASE_URL_OVERRIDE" ]]; then
  PROXY_9ROUTER_BASE_URL="$_BASE_URL_OVERRIDE"
  echo "WARN: CLAUDE_API_BASE_URL overrides public 9router endpoint validation" >&2
fi
require_env PROXY_9ROUTER_BASE_URL
_ENDPOINT_SCHEME=""; _ENDPOINT_HOST=""
if [[ "$PROXY_9ROUTER_BASE_URL" =~ ^([a-zA-Z][a-zA-Z0-9+.-]*)://([^/?#]*) ]]; then
  _ENDPOINT_SCHEME="${BASH_REMATCH[1]}"
  _ENDPOINT_HOST="${BASH_REMATCH[2]##*@}"
  _ENDPOINT_HOST="${_ENDPOINT_HOST%%:*}"
fi
if [[ -z "$_BASE_URL_OVERRIDE" ]] && [[ "$_ENDPOINT_SCHEME" != https || "$_ENDPOINT_HOST" != 9router.acegalaxy.co ]]; then
  echo "ERROR: delegate-claude-api must use public 9router https://9router.acegalaxy.co (got host $_ENDPOINT_HOST)" >&2
  exit 1
fi
delegate_log claude-api "endpoint: $_ENDPOINT_SCHEME://$_ENDPOINT_HOST"
harden_cli_env

# LiteLLM anthropic driver appends /v1/messages itself → base without /v1.
# Model prefix doubled: LiteLLM strips the first "anthropic/", 9router receives
# "anthropic/<id>" (provider anthropic = API-key lane, not cc/ OAuth).
export ANTHROPIC_API_BASE="${PROXY_9ROUTER_BASE_URL%/}"
ANTHROPIC_API_BASE="${ANTHROPIC_API_BASE%/v1}"
export ANTHROPIC_API_KEY="$PROXY_9ROUTER_TOKEN"
unset ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL OPENAI_API_KEY OPENAI_API_BASE AI_9ROUTER_API_KEY AI_9ROUTER_TOKEN
AIDER_MODEL="anthropic/anthropic/$MODEL_ID"

# Same perf fixes as run-aider-deepseek.sh: skip litellm cost-map fetch, IPv4-only DNS.
export LITELLM_LOCAL_MODEL_COST_MAP=True
export PYTHONPATH="$DIR/lib${PYTHONPATH:+:$PYTHONPATH}"

# Usage check (lane proof): count of "<model> (anthropic)" in 9router byModel must
# rise after a run that wrote something. Needs the 9router admin password
# (AI_9ROUTER_ADMIN_ENV_FILE, line password=...); absent → SKIP, logged. Global
# counter, so a concurrent session can mask a miss (never causes a false FAIL).
# DELEGATE_USAGE_CHECK=off disables. Value never printed.
_usage_count() {
  local f="${AI_9ROUTER_ADMIN_ENV_FILE:-$HOME/Data/Local/Working/security_envs/ai/9router/9router.md}" pw t n
  [[ -f "$f" ]] || return 2
  pw="$(grep -m1 '^password=' "$f" | cut -d= -f2-)"; [[ -n "$pw" ]] || return 2
  t="$(mktemp -d)"
  curl -sf -m 15 -o /dev/null -c "$t/jar" -H 'content-type: application/json' \
    --data-binary @<(printf '%s' "$pw" | python3 -c 'import json,sys;print(json.dumps({"password":sys.stdin.read()}))') \
    "$ANTHROPIC_API_BASE/api/auth/login" || { rm -rf "$t"; return 2; }
  curl -sf -m 20 -b "$t/jar" "$ANTHROPIC_API_BASE/api/usage/stats?period=24h" -o "$t/u.json" || { rm -rf "$t"; return 2; }
  n="$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1]));print(d["byModel"].get(sys.argv[2]+" (anthropic)",{}).get("requests",0))' "$t/u.json" "$MODEL_ID" 2>/dev/null)" || n=""
  rm -rf "$t"; [[ "$n" =~ ^[0-9]+$ ]] || return 2
  echo "$n"
}

AGENT_ID=delegate-claude-api
if [[ "${CLAUDE_API_INPLACE:-0}" == 1 ]]; then
  _GIT_DIR="$(cd "$(git rev-parse --git-dir)" && pwd -P)"
  _GIT_COMMON_DIR="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  if [[ "$_GIT_DIR" == "$_GIT_COMMON_DIR" ]]; then
    echo "ERROR: CLAUDE_API_INPLACE=1 requires a linked git worktree (refusing main checkout)" >&2
    exit 1
  fi
  WT="$(git rev-parse --show-toplevel)"
else
  WT="$(ensure_worktree "$AGENT_ID" "$FEAT")"
  trap 'cleanup_worktree_if_clean "$WT"' EXIT
fi
delegate_log claude-api "worktree: $WT"
delegate_log claude-api "model: $AIDER_MODEL (endpoint: 9router)"

cd "$WT"
for f in "$@"; do mkdir -p "$(dirname "$f")"; done

DELEGATE_TIMEOUT_SECS="${DELEGATE_TIMEOUT_SECS:-600}"
_USAGE_BEFORE=""
if [[ "${DELEGATE_USAGE_CHECK:-on}" != off && -z "$_BASE_URL_OVERRIDE" ]]; then _USAGE_BEFORE="$(_usage_count)" || _USAGE_BEFORE=""; fi
_HEAD_BEFORE="$(git -C "$WT" rev-parse HEAD 2>/dev/null || echo "")"
_START_EPOCH="$(date +%s)"
_MODE_ARGS=(--edit-format diff)
[[ "${CLAUDE_API_REVIEW:-0}" == 1 ]] && _MODE_ARGS=(--chat-mode ask)
set +e
run_logged claude-api "$FEAT" with_timeout "$DELEGATE_TIMEOUT_SECS" aider \
  --model "$AIDER_MODEL" \
  "${_MODE_ARGS[@]}" \
  --yes-always \
  --no-auto-commits \
  --no-gitignore \
  --no-analytics \
  --no-check-update \
  --no-show-model-warnings \
  --message "$TASK" \
  "$@"
_AIDER_STATUS=$?
set -e
if ! check_no_new_commits "$WT" "$_HEAD_BEFORE"; then
  delegate_log claude-api "FAIL: aider auto-committed inside worktree despite --no-auto-commits"
  exit 1
fi
if [[ "$_AIDER_STATUS" -ne 0 ]]; then
  delegate_log claude-api "FAIL: aider exited $_AIDER_STATUS"
  exit "$_AIDER_STATUS"
fi

if [[ "${CLAUDE_API_REVIEW:-0}" == 1 ]] && [[ -n "$(git -C "$WT" status --porcelain | grep -v -E "^\?\? \.aider")" ]]; then
  delegate_log claude-api "FAIL: review mode changed files (read-only violated)"
  exit 1
fi

if [[ "${DELEGATE_USAGE_CHECK:-on}" == off ]]; then
  delegate_log claude-api "usage check: off"
elif [[ -n "$_BASE_URL_OVERRIDE" ]]; then
  delegate_log claude-api "usage check: SKIP (base URL override)"
elif [[ -z "$_USAGE_BEFORE" ]]; then
  delegate_log claude-api "usage check: SKIP (no admin credential / stats unreachable)"
else
  _ok=0; _after=""; _read=0
  # ponytail: 24h rolling counters and async 9router writes; wait at most 8 x 4s.
  # A 24h rolling window can also drop old requests mid-wait (after < before -> false FAIL).
  # Upgrade to reading the 9router request log for per-run lane proof.
  for _i in 1 2 3 4 5 6 7 8; do
    sleep 4; _after="$(_usage_count)" || _after=""
    [[ -n "$_after" ]] && _read=1
    [[ -n "$_after" && "$_after" -gt "$_USAGE_BEFORE" ]] && { _ok=1; break; }
  done
  if [[ "$_ok" == 0 && "$_read" == 0 ]]; then
    delegate_log claude-api "usage check: SKIP (stats unreachable after run)"
  elif [[ "$_ok" == 1 ]]; then
    delegate_log claude-api "usage check: OK $MODEL_ID (anthropic) $_USAGE_BEFORE -> $_after"
  else
    delegate_log claude-api "FAIL: usage check — $MODEL_ID (anthropic) did not rise ($_USAGE_BEFORE -> ${_after:-?}); request did not go through the Anthropic lane"
    exit 1
  fi
fi

delegate_log claude-api "diff summary:"
git -C "$WT" diff --stat >&2 || true
report_run_status "$WT" "$_START_EPOCH" ${FILES[@]+"${FILES[@]}"}
delegate_log claude-api "log saved: $DELEGATE_RUN_LOG"
echo "WORKTREE=$WT"
