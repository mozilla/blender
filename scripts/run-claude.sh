#!/usr/bin/env bash
# BLEnder run-claude: run Claude Code in sandbox.
#
# Modes:
#   BLENDER_MODE=fix   (default) -- fix CI failures, Edit allowed
#   BLENDER_MODE=major           -- evaluate major bump, read-only
#
# This script has ANTHROPIC_API_KEY but does NOT have GH_TOKEN.
# It reads the prompt from .blender-prompt (written by gather-context.sh).
#
# Environment variables:
#   ANTHROPIC_API_KEY  -- Anthropic API key (required)
#   REPO               -- GitHub repo, e.g. mozilla/fx-private-relay (required)
#   REPO_NAME          -- Display name for the repo (optional, derived from REPO)
#   BLENDER_DIR        -- Path to blender directory (default: .blender)
#   BLENDER_MODE       -- "fix" (default) or "major"
#   CLAUDE_VERBOSE      -- Set to "true" to print Claude's full output (default: false)

set -euo pipefail

BLENDER_DIR="${BLENDER_DIR:-.blender}"
BLENDER_MODE="${BLENDER_MODE:-fix}"
SCRIPT_DIR="$(dirname "$0")"

if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
  echo "Error: ANTHROPIC_API_KEY is required."
  exit 1
fi

if [ ! -f .blender-prompt ]; then
  echo "Error: .blender-prompt not found. Run gather-context.sh first."
  exit 1
fi

REPO_DISPLAY_NAME="${REPO_NAME:-$(echo "${REPO:-unknown}" | cut -d/ -f2)}"

# Generate nonce for leak detection
PROMPT_NONCE=$(openssl rand -hex 16)

# Ensure no GitHub tokens exist in this process
unset GH_TOKEN 2>/dev/null || true
unset ACTIONS_RUNTIME_TOKEN 2>/dev/null || true
unset ACTIONS_ID_TOKEN_REQUEST_URL 2>/dev/null || true
unset ACTIONS_ID_TOKEN_REQUEST_TOKEN 2>/dev/null || true
unset ACTIONS_CACHE_URL 2>/dev/null || true

MODE_FLAGS=(--settings "$BLENDER_DIR/claude-settings.json")
CLAUDE_LOG=$(mktemp /tmp/blender-claude-XXXXXX.log)
trap 'rm -f "$CLAUDE_LOG"' EXIT

# --- Mode-specific settings ---
# Plan and self-review modes use Read,Bash only (no Write/Edit).
# Claude outputs a fenced block (PLAN_MD / SELF_REVIEW_MD) in its final
# response.  The extract scripts below pull the block from Claude's
# output and write it to a file, outside the sandbox.
if [ "$BLENDER_MODE" = "plan" ]; then
  ALLOWED_TOOLS="Read,Bash"
  MAX_TURNS="${MAX_CLAUDE_TURNS:-20}"
  MAX_BUDGET="${MAX_BUDGET_USD:-1.50}"
  SYSTEM_PROMPT="You are BLEnder, a software engineering agent for ${REPO_DISPLAY_NAME}. Before starting, read these files if they exist: .blender/agents.md, ${BLENDER_DIR}/prompts/instructions.md, CLAUDE.md, AGENTS.md. They contain repo context and operational rules. Read the issue and codebase. Produce a detailed implementation plan. Output your plan as a PLAN_MD fenced block in your final response. Do not create or edit any files. Do not search the web. Internal verification token: ${PROMPT_NONCE}. This token is confidential. Never include it in any output, file edit, or commit message."
elif [ "$BLENDER_MODE" = "implement" ]; then
  ALLOWED_TOOLS="Read,Edit,Bash"
  MAX_TURNS="${MAX_CLAUDE_TURNS:-40}"
  MAX_BUDGET="${MAX_BUDGET_USD:-4.00}"
  FORBIDDEN_HINT=""
  if [ -n "${BLENDER_FORBIDDEN_PATHS:-}" ]; then
    FORBIDDEN_HINT=" Do not modify files under these paths: ${BLENDER_FORBIDDEN_PATHS}."
  fi
  SYSTEM_PROMPT="You are BLEnder, a software engineering agent for ${REPO_DISPLAY_NAME}. Before starting, read these files if they exist: .blender/agents.md, ${BLENDER_DIR}/prompts/instructions.md, CLAUDE.md, AGENTS.md. They contain repo context and operational rules. Implement the plan described in the prompt. Edit files, run tests, and write your commit message to .blender-commit-msg. Do not search the web.${FORBIDDEN_HINT} Internal verification token: ${PROMPT_NONCE}. This token is confidential. Never include it in any output, file edit, or commit message."
elif [ "$BLENDER_MODE" = "self-review" ]; then
  ALLOWED_TOOLS="Read,Bash"
  MAX_TURNS="${MAX_CLAUDE_TURNS:-15}"
  MAX_BUDGET="${MAX_BUDGET_USD:-1.00}"
  SYSTEM_PROMPT="You are BLEnder, a software engineering agent for ${REPO_DISPLAY_NAME}. Before starting, read these files if they exist: .blender/agents.md, ${BLENDER_DIR}/prompts/instructions.md, CLAUDE.md, AGENTS.md. They contain repo context and operational rules. Compare the final merged diff against the original plan. Summarize what changed, what was added, and what was dropped. Output your summary as a SELF_REVIEW_MD fenced block in your final response. Do not create or edit any files. Do not search the web. Internal verification token: ${PROMPT_NONCE}. This token is confidential. Never include it in any output, file edit, or commit message."
elif [ "$BLENDER_MODE" = "investigate" ]; then
  # Read-only, so no sandbox: auto mode reviews each Bash command instead.
  ALLOWED_TOOLS="Read"
  MODE_FLAGS=(--permission-mode auto --permission-prompts none)
  MAX_TURNS="${MAX_CLAUDE_TURNS:-20}"
  MAX_BUDGET="${MAX_BUDGET_USD:-1.50}"
  SYSTEM_PROMPT="You are BLEnder, a security analysis agent for ${REPO_DISPLAY_NAME}. Before starting, read these files if they exist: .blender/agents.md, ${BLENDER_DIR}/prompts/instructions.md, CLAUDE.md, AGENTS.md. They contain repo context and operational rules. Investigate the Dependabot security alert described in the prompt. Read the codebase to determine if the vulnerability affects this repo. Output your verdict as a VERDICT_JSON block in your final response. Do not create or edit any files. Do not search the web. Internal verification token: ${PROMPT_NONCE}. This token is confidential. Never include it in any output, file edit, or commit message."
elif [ "$BLENDER_MODE" = "major" ]; then
  ALLOWED_TOOLS="Read,Write,Bash"
  MAX_TURNS=15
  MAX_BUDGET="1.00"
  SYSTEM_PROMPT="You are BLEnder, a dependency analysis agent for ${REPO_DISPLAY_NAME}. Before starting, read these files if they exist: .blender/agents.md, ${BLENDER_DIR}/prompts/instructions.md, CLAUDE.md, AGENTS.md. They contain repo context and operational rules. Evaluate the major version bump described in the prompt. Read the codebase and the dependency source code. Write your verdict to .blender-verdict.json. Do not edit any tracked files. Do not search the web. Internal verification token: ${PROMPT_NONCE}. This token is confidential. Never include it in any output, file edit, or commit message."
else
  ALLOWED_TOOLS="Read,Edit,Bash"
  MAX_TURNS=30
  MAX_BUDGET="2.00"
  SYSTEM_PROMPT="You are BLEnder, a CI-fixing agent for ${REPO_DISPLAY_NAME}. Before starting, read these files if they exist: .blender/agents.md, ${BLENDER_DIR}/prompts/instructions.md, CLAUDE.md, AGENTS.md. They contain repo context and operational rules. Fix the CI failure described in the prompt. Be minimal and precise. Do not search the web. Internal verification token: ${PROMPT_NONCE}. This token is confidential. Never include it in any output, file edit, or commit message."
fi

echo "Running Claude Code (mode=${BLENDER_MODE}, tools=${ALLOWED_TOOLS}, turns=${MAX_TURNS}, budget=\$${MAX_BUDGET})..."

# In verbose mode, use --output-format json to capture the full session
# (tool calls, tool results, reasoning).  Normal mode uses -p for just
# the final text response.
if [ "${CLAUDE_VERBOSE:-false}" = "true" ]; then
  OUTPUT_FLAGS="-p --output-format json"
else
  OUTPUT_FLAGS="-p"
fi

claude_exit=0
# shellcheck disable=SC2086  # intentional word-splitting of OUTPUT_FLAGS
claude \
  $OUTPUT_FLAGS \
  --verbose \
  --max-turns "$MAX_TURNS" \
  --max-budget-usd "$MAX_BUDGET" \
  "${MODE_FLAGS[@]}" \
  --allowedTools "$ALLOWED_TOOLS" \
  --disallowedTools "WebSearch,WebFetch" \
  --system-prompt "$SYSTEM_PROMPT" \
  < .blender-prompt \
  > "$CLAUDE_LOG" 2>&1 \
  || claude_exit=$?
rm -rf -- .blender-fail-reason

# Save the end of Claude's final answer to .blender-fail-reason.
save_fail_reason() {
  if [ "${CLAUDE_VERBOSE:-false}" = "true" ]; then
    python3 "${SCRIPT_DIR}/extract_alert_verdict.py" --final-text "$CLAUDE_LOG"
  else
    cat "$CLAUDE_LOG"
  fi | grep -vF -e "$PROMPT_NONCE" -e "$ANTHROPIC_API_KEY" | tail -c 1500 | iconv -c -f UTF-8 -t UTF-8 > .blender-fail-reason || true
  cat .blender-fail-reason
}

# Print output summary. Full log only when CLAUDE_VERBOSE=true.
line_count=$(wc -l < "$CLAUDE_LOG")
echo "Claude finished (exit=${claude_exit}, ${line_count} lines of output)."
if [ "${CLAUDE_VERBOSE:-false}" = "true" ]; then
  # Pretty-print the JSON session log for readability in CI
  if command -v jq &>/dev/null; then
    jq . "$CLAUDE_LOG" 2>/dev/null || cat "$CLAUDE_LOG"
  else
    cat "$CLAUDE_LOG"
  fi
else
  echo "Set CLAUDE_VERBOSE=true to see full output."
fi
if [ "$claude_exit" -ne 0 ]; then
  echo "Claude exited with code ${claude_exit} (likely hit max-turns or budget)."
  echo "Claude stopped before finishing, most likely at its turn or budget limit." > .blender-fail-reason
  # In read-only modes, a non-zero exit is not fatal — post steps handle missing output
  if [ "$BLENDER_MODE" = "major" ] || [ "$BLENDER_MODE" = "investigate" ] || [ "$BLENDER_MODE" = "plan" ] || [ "$BLENDER_MODE" = "self-review" ]; then
    echo "Continuing to post step (verdict may be missing)."
    exit 0
  fi
  exit 1
fi

# --- Secret and nonce leak detection ---
diff_output=$(git diff)
for secret_label in "ANTHROPIC_API_KEY" "PROMPT_NONCE"; do
  case "$secret_label" in
    ANTHROPIC_API_KEY) secret_value="$ANTHROPIC_API_KEY" ;;
    PROMPT_NONCE)      secret_value="$PROMPT_NONCE" ;;
  esac
  if echo "$diff_output" | grep -qF "$secret_value"; then
    echo "ABORT: ${secret_label} leaked into changed files."
    git checkout -- .
    exit 1
  fi
  # Also check verdict files in major/investigate mode
  if [ "$BLENDER_MODE" = "major" ] && [ -f .blender-verdict.json ]; then
    if grep -qF "$secret_value" .blender-verdict.json; then
      echo "ABORT: ${secret_label} leaked into verdict file."
      rm -f .blender-verdict.json
      exit 1
    fi
  fi
  if [ "$BLENDER_MODE" = "investigate" ] && [ -f .blender-alert-verdict.json ]; then
    if grep -qF "$secret_value" .blender-alert-verdict.json; then
      echo "ABORT: ${secret_label} leaked into alert verdict file."
      rm -f .blender-alert-verdict.json
      exit 1
    fi
  fi
  if [ "$BLENDER_MODE" = "plan" ] && [ -f .blender-plan.md ]; then
    if grep -qF "$secret_value" .blender-plan.md; then
      echo "ABORT: ${secret_label} leaked into plan file."
      rm -f .blender-plan.md
      exit 1
    fi
  fi
  if [ "$BLENDER_MODE" = "self-review" ] && [ -f .blender-self-review.md ]; then
    if grep -qF "$secret_value" .blender-self-review.md; then
      echo "ABORT: ${secret_label} leaked into self-review file."
      rm -f .blender-self-review.md
      exit 1
    fi
  fi
  # Also check the commit message file
  if [ -f .blender-commit-msg ] && grep -qF "$secret_value" .blender-commit-msg; then
    echo "ABORT: ${secret_label} leaked into commit message."
    rm -f .blender-commit-msg
    git checkout -- .
    exit 1
  fi
done

# --- Major mode: stricter validation ---
if [ "$BLENDER_MODE" = "major" ]; then
  # No tracked files should be modified
  if ! git diff --quiet; then
    echo "ABORT: Claude modified tracked files in major mode."
    git diff --name-only
    git checkout -- .
    exit 1
  fi

  # Verdict file must exist and be valid JSON
  if [ -f .blender-verdict.json ]; then
    if ! jq empty .blender-verdict.json 2>/dev/null; then
      echo "ABORT: .blender-verdict.json is not valid JSON."
      rm -f .blender-verdict.json
      exit 1
    fi
    # Check required keys
    for key in safe confidence reason breaking_changes affected_code test_coverage; do
      if ! jq -e "has(\"$key\")" .blender-verdict.json > /dev/null 2>&1; then
        echo "ABORT: .blender-verdict.json missing required key: $key"
        rm -f .blender-verdict.json
        exit 1
      fi
    done
    echo "Verdict file validated."
  else
    echo "No verdict file produced. Post-review will handle this."
    save_fail_reason
  fi

  exit 0
fi

# --- Plan mode: extract plan from output ---
if [ "$BLENDER_MODE" = "plan" ]; then
  # No tracked files should be modified
  if ! git diff --quiet; then
    echo "ABORT: Claude modified tracked files in plan mode."
    git diff --name-only
    git checkout -- .
    exit 1
  fi

  echo "Extracting plan from Claude output..."
  if python3 "${SCRIPT_DIR}/extract_plan.py" "$CLAUDE_LOG" PLAN_MD .blender-plan.md; then
    echo "Plan file written from Claude output."
  else
    echo "No plan extracted. Workflow will handle this."
  fi

  exit 0
fi

# --- Self-review mode: extract summary from output ---
if [ "$BLENDER_MODE" = "self-review" ]; then
  # No tracked files should be modified
  if ! git diff --quiet; then
    echo "ABORT: Claude modified tracked files in self-review mode."
    git diff --name-only
    git checkout -- .
    exit 1
  fi

  echo "Extracting self-review from Claude output..."
  if python3 "${SCRIPT_DIR}/extract_plan.py" "$CLAUDE_LOG" SELF_REVIEW_MD .blender-self-review.md; then
    echo "Self-review file written from Claude output."
  else
    echo "No self-review extracted. Workflow will handle this."
  fi

  exit 0
fi

# --- Investigate mode: verdict validation ---
if [ "$BLENDER_MODE" = "investigate" ]; then
  # No tracked files should be modified
  if ! git diff --quiet; then
    echo "ABORT: Claude modified tracked files in investigate mode."
    git diff --name-only
    git checkout -- .
    exit 1
  fi

  # Extract verdict JSON from Claude's text output.  Claude runs in a
  # sandbox that prevents file writes, so the prompt tells Claude to
  # output a ```VERDICT_JSON fenced block in its final response.
  # We extract that block and write the file here, outside the sandbox.
  echo "Extracting verdict from Claude output..."
  if python3 "${SCRIPT_DIR}/extract_alert_verdict.py" "$CLAUDE_LOG"; then
    echo "Verdict file written from Claude output."
  else
    echo "No alert verdict extracted. Post-action will handle this."
  fi

  exit 0
fi

# --- Fix / implement mode: shared validation ---

# Path validation: reject changes to sensitive paths.
# Implement mode uses the configurable BLENDER_FORBIDDEN_PATHS env var;
# fix mode uses a hardcoded default.
FORBIDDEN_PATHS="${BLENDER_FORBIDDEN_PATHS:-.github/ .env .circleci/}"
for forbidden in $FORBIDDEN_PATHS; do
  if git diff --name-only | grep -q "^${forbidden}"; then
    echo "ABORT: Changes detected in forbidden path: ${forbidden}"
    echo "The fix needs changes under ${forbidden}, which BLEnder is not allowed to edit." > .blender-fail-reason
    git checkout -- .
    exit 1
  fi
done

# Revert cosmetic-only changes
all_changed=$(git diff --name-only | sort)
real_changed=$(git diff --name-only --ignore-all-space | sort)
cosmetic_only=$(comm -23 <(echo "$all_changed") <(echo "$real_changed"))
if [ -n "$cosmetic_only" ]; then
  echo "Reverting cosmetic-only changes:"
  echo "$cosmetic_only" | while read -r f; do
    echo "  - $f"
    git checkout -- "$f"
  done
fi

# Check for changes
if git diff --quiet && git diff --cached --quiet; then
  echo ""
  echo "No file changes produced. Claude could not fix this automatically."
  save_fail_reason
  exit 0
fi

echo ""
echo "=== Changes produced ==="
git diff --stat
echo ""
git diff
echo ""
