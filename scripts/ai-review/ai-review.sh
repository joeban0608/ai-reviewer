#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  scripts/ai-review/ai-review.sh [options]

Options:
  --agent <name>        Built-in agent adapter. Currently: agy, codex, claude.
  --command <command>   Generic agent command that reads the full review request from stdin.
  --commit <sha>        Review one commit.
  --staged              Review staged changes instead of the current branch diff.
  --worktree            Review unstaged working tree changes.
  --base <ref>          Base ref for branch review. Defaults to origin/HEAD, then master.
  --head <ref>          Head ref for branch review. Defaults to HEAD. Only valid
                        in branch mode (not with --commit/--staged/--worktree).
  --paths <path>        Limit review to a path. Can be passed multiple times.
  --model <model>       Model name for the adapter/header.
  --output-dir <dir>    Directory for markdown review files. Defaults to .codereview.
  --prompt <file>       Prompt template file. Defaults to ai-review-prompt.md
                        next to this script.
  --max-bytes <bytes>   Maximum diff payload size. Defaults to 800000.
  --timeout-seconds <n> Agent execution timeout. Defaults to 120 (600 for the
                        claude agent, which needs longer on large diffs).
                        Use 0 to disable.
  --no-header           Do not prepend the [Model: ..., Tokens: ...] header.
  -h, --help            Show this help.

Environment:
  AI_REVIEW_AGENT          Built-in adapter name.
  AI_REVIEW_COMMAND        Generic command that reads the full request from stdin.
  AI_REVIEW_MODEL          Model name for the adapter/header.
  AI_REVIEW_OUTPUT_DIR     Directory for markdown review files. Defaults to .codereview.
  AI_REVIEW_PROMPT         Prompt template file.
  AI_REVIEW_BASE           Base ref for branch review.
  AI_REVIEW_HEAD           Head ref for branch review. Defaults to HEAD.
  AI_REVIEW_MAX_DIFF_BYTES Maximum diff payload size.
  AI_REVIEW_TIMEOUT_SECONDS
                           Agent execution timeout. Defaults to 120 (600 for the
                           claude agent). Use 0 to disable.
  CODEX_BIN                Codex CLI executable. Defaults to "codex".
  CODEX_PROMPT_ARG_MAX     Maximum request bytes passed directly as Codex prompt.
                           Defaults to 100000. Larger requests use stdin fallback.
  AGY_BIN                  Agy CLI executable. Defaults to "agy".
  AGY_PROMPT_ARG_MAX       Maximum request bytes passed directly via --prompt.
                           Defaults to 100000. Larger requests use stdin fallback.
  AGY_REVIEW_MODEL_DEFAULT Agy model when --model is omitted. Defaults to Gemini 3.5 Flash (Medium).
  CLAUDE_BIN               Claude Code CLI executable. Defaults to "claude".
  CLAUDE_PROMPT_ARG_MAX    Maximum request bytes passed directly as Claude prompt.
                           Defaults to 100000. Larger requests use stdin fallback.
  CLAUDE_REVIEW_MODEL_DEFAULT
                           Claude model when --model is omitted. Defaults to sonnet.

Examples:
  scripts/ai-review/ai-review.sh --agent agy
  scripts/ai-review/ai-review.sh --agent codex
  scripts/ai-review/ai-review.sh --agent claude
  scripts/ai-review/ai-review.sh --agent agy --commit 59809a13c58be1618d2f52b09f7da5cb6e3fe3a3
  scripts/ai-review/ai-review.sh --agent claude --base ff1b83b40 --head a02aeff18
  scripts/ai-review/ai-review.sh --agent agy --staged
  scripts/ai-review/ai-review.sh --agent agy --worktree --paths modules/routes.js
  scripts/ai-review/ai-review.sh --command 'my-agent review --stdin' --model my-agent
USAGE
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

agent="${AI_REVIEW_AGENT:-}"
agent_command="${AI_REVIEW_COMMAND:-}"
base_ref="${AI_REVIEW_BASE:-}"
head_ref="${AI_REVIEW_HEAD:-}"
commit_ref=""
max_bytes="${AI_REVIEW_MAX_DIFF_BYTES:-800000}"
mode="branch"
model="${AI_REVIEW_MODEL:-}"
model_explicit="no"
output_dir="${AI_REVIEW_OUTPUT_DIR:-.codereview}"
prepend_header="yes"
prompt_file="${AI_REVIEW_PROMPT:-}"
timeout_seconds="${AI_REVIEW_TIMEOUT_SECONDS:-}"
paths=()

if [[ -n "$model" ]]; then
  model_explicit="yes"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --agent" >&2
        exit 2
      fi
      agent="$2"
      shift 2
      ;;
    --command)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --command" >&2
        exit 2
      fi
      agent_command="$2"
      shift 2
      ;;
    --commit)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --commit" >&2
        exit 2
      fi
      commit_ref="$2"
      mode="commit"
      shift 2
      ;;
    --staged)
      mode="staged"
      shift
      ;;
    --worktree)
      mode="worktree"
      shift
      ;;
    --base)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --base" >&2
        exit 2
      fi
      base_ref="$2"
      shift 2
      ;;
    --head)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --head" >&2
        exit 2
      fi
      head_ref="$2"
      shift 2
      ;;
    --paths)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --paths" >&2
        exit 2
      fi
      paths+=("$2")
      shift 2
      ;;
    --model)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --model" >&2
        exit 2
      fi
      model="$2"
      model_explicit="yes"
      shift 2
      ;;
    --output-dir)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --output-dir" >&2
        exit 2
      fi
      output_dir="$2"
      shift 2
      ;;
    --prompt)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --prompt" >&2
        exit 2
      fi
      prompt_file="$2"
      shift 2
      ;;
    --max-bytes)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --max-bytes" >&2
        exit 2
      fi
      max_bytes="$2"
      shift 2
      ;;
    --timeout-seconds)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo "Missing value for --timeout-seconds" >&2
        exit 2
      fi
      timeout_seconds="$2"
      shift 2
      ;;
    --no-header)
      prepend_header="no"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -n "$head_ref" && "$mode" != "branch" ]]; then
  echo "--head is only valid in branch mode (not with --commit/--staged/--worktree)." >&2
  exit 2
fi

if ! [[ "$max_bytes" =~ ^[0-9]+$ ]]; then
  echo "--max-bytes must be a positive integer" >&2
  exit 2
fi

if [[ -n "$timeout_seconds" ]] && ! [[ "$timeout_seconds" =~ ^[0-9]+$ ]]; then
  echo "--timeout-seconds must be a non-negative integer" >&2
  exit 2
fi

if [[ -z "$timeout_seconds" ]]; then
  if [[ -z "$agent_command" && "$agent" == "claude" ]]; then
    timeout_seconds=600
  else
    timeout_seconds=120
  fi
fi

if [[ -z "$agent_command" && -z "$agent" ]]; then
  cat >&2 <<'ERROR'
No AI review agent selected.

Use one of:
  --agent codex
  --agent agy
  --agent claude
  --command 'my-agent review --stdin' --model my-agent

Examples:
  scripts/ai-review/ai-review.sh --agent codex --commit <sha>
  scripts/ai-review/ai-review.sh --agent agy --commit <sha>
  scripts/ai-review/ai-review.sh --agent claude --commit <sha>
  scripts/ai-review/ai-review.sh --command 'my-agent review --stdin' --model my-agent --staged
ERROR
  exit 2
fi

if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  echo "This command must be run inside a git repository." >&2
  exit 1
fi

cd "$(git rev-parse --show-toplevel)"
mkdir -p "$output_dir"
# Keep the output dir self-ignoring so the repo .gitignore needs no entry.
if [[ ! -e "${output_dir%/}/.gitignore" ]]; then
  printf '*\n' >"${output_dir%/}/.gitignore"
fi

if [[ -z "$prompt_file" ]]; then
  prompt_file="${script_dir}/ai-review-prompt.md"
fi

if [[ ! -f "$prompt_file" ]]; then
  echo "Prompt file does not exist: $prompt_file" >&2
  exit 1
fi

resolve_base_ref() {
  local candidate

  if [[ -n "$base_ref" ]]; then
    if git rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null; then
      echo "$base_ref"
      return
    fi

    if git rev-parse --verify --quiet "origin/${base_ref}^{commit}" >/dev/null; then
      echo "origin/${base_ref}"
      return
    fi

    return 1
  fi

  for candidate in origin/HEAD master main origin/master origin/main; do
    if git rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null; then
      echo "$candidate"
      return
    fi
  done

  return 1
}

pathspecs=()
if [[ ${#paths[@]} -gt 0 ]]; then
  pathspecs+=("${paths[@]}")
else
  pathspecs+=(".")
fi

pathspecs+=(
  ":(exclude)*bundle*"
  ":(exclude)*.min.*"
  ":(exclude)node_modules/**"
  ":(exclude)public/*.js"
  ":(exclude)public/*.js.gz"
)

diff_file="$(mktemp -t ai-review-diff.XXXXXX)"
files_file="$(mktemp -t ai-review-files.XXXXXX)"
request_file="$(mktemp -t ai-review-request.XXXXXX)"
response_file="$(mktemp -t ai-review-response.XXXXXX)"
agent_log_file="$(mktemp -t ai-review-agent-log.XXXXXX)"
model_info_file="$(mktemp -t ai-review-model.XXXXXX)"
timeout_flag_file="$(mktemp -t ai-review-timeout.XXXXXX)"
cleanup() {
  rm -f "$diff_file" "$files_file" "$request_file" "$response_file" "$agent_log_file" "$model_info_file" "$timeout_flag_file"
}
trap cleanup EXIT
trap 'echo "AI review interrupted." >&2; exit 130' INT TERM

if [[ "$mode" == "commit" ]]; then
  if ! git rev-parse --verify --quiet "${commit_ref}^{commit}" >/dev/null; then
    echo "Commit does not exist: $commit_ref" >&2
    exit 1
  fi

  git diff-tree --no-commit-id --name-status -r "$commit_ref" -- "${pathspecs[@]}" >"$files_file"
  git show --no-ext-diff --find-renames --binary --format=fuller "$commit_ref" -- "${pathspecs[@]}" >"$diff_file"
  review_target="commit ${commit_ref}"
elif [[ "$mode" == "staged" ]]; then
  git diff --cached --name-status -- "${pathspecs[@]}" >"$files_file"
  git diff --cached --no-ext-diff --find-renames --binary -- "${pathspecs[@]}" >"$diff_file"
  review_target="staged changes"
elif [[ "$mode" == "worktree" ]]; then
  git diff --name-status -- "${pathspecs[@]}" >"$files_file"
  git diff --no-ext-diff --find-renames --binary -- "${pathspecs[@]}" >"$diff_file"
  review_target="unstaged working tree changes"
else
  resolved_base_ref="$(resolve_base_ref || true)"

  if [[ -z "${resolved_base_ref:-}" ]]; then
    echo "Unable to resolve a base ref. Pass --base <ref> explicitly." >&2
    exit 1
  fi

  if [[ -z "$head_ref" ]]; then
    head_ref="HEAD"
  elif ! git rev-parse --verify --quiet "${head_ref}^{commit}" >/dev/null; then
    echo "Head ref does not exist: $head_ref" >&2
    exit 1
  fi

  git diff --name-status "${resolved_base_ref}...${head_ref}" -- "${pathspecs[@]}" >"$files_file"
  git diff --no-ext-diff --find-renames --binary "${resolved_base_ref}...${head_ref}" -- "${pathspecs[@]}" >"$diff_file"
  review_target="changes from ${resolved_base_ref}...${head_ref}"
fi

if [[ ! -s "$diff_file" ]]; then
  echo "No reviewable diff found for ${review_target}."
  exit 0
fi

diff_bytes="$(wc -c <"$diff_file" | tr -d ' ')"
if (( diff_bytes > max_bytes )); then
  cat >&2 <<ERROR
Diff payload is ${diff_bytes} bytes, which exceeds the ${max_bytes} byte limit.

Narrow the review with --paths, review staged changes with --staged, or increase
the limit with --max-bytes / AI_REVIEW_MAX_DIFF_BYTES.
ERROR
  exit 1
fi

{
  cat "$prompt_file"
  echo
  echo "Review target: ${review_target}"
  echo
  echo "Changed files:"
  cat "$files_file"
  echo
  echo "Diff:"
  cat "$diff_file"
} >"$request_file"

input_tokens="$((( $(wc -c <"$request_file" | tr -d ' ') + 3 ) / 4))"

run_with_timeout() {
  local seconds="$1"
  local command_pid
  local watcher_pid
  local status
  shift

  if [[ "$seconds" == "0" ]]; then
    "$@"
    return
  fi

  rm -f "$timeout_flag_file"
  "$@" &
  command_pid="$!"

  (
    sleep "$seconds"
    if kill -0 "$command_pid" 2>/dev/null; then
      echo "timeout" >"$timeout_flag_file"
      kill -TERM "$command_pid" 2>/dev/null || true
      sleep 2
      kill -KILL "$command_pid" 2>/dev/null || true
    fi
  ) &
  watcher_pid="$!"

  set +e
  wait "$command_pid" 2>/dev/null
  status="$?"
  set -e
  kill "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true

  if [[ -s "$timeout_flag_file" ]]; then
    echo "AI review agent timed out after ${seconds} seconds. Increase with --timeout-seconds or AI_REVIEW_TIMEOUT_SECONDS." >&2
    return 124
  fi

  return "$status"
}

run_agent() {
  if [[ -n "$agent_command" ]]; then
    run_with_timeout "$timeout_seconds" bash -lc "$agent_command" <"$request_file"
    return
  fi

  case "$agent" in
    codex)
      local codex_bin
      local codex_last_message_file
      local codex_prompt_arg_max
      local request_bytes
      codex_bin="${CODEX_BIN:-codex}"
      codex_prompt_arg_max="${CODEX_PROMPT_ARG_MAX:-100000}"
      codex_last_message_file="$(mktemp -t ai-review-codex-last.XXXXXX)"

      if ! command -v "$codex_bin" >/dev/null 2>&1; then
        cat >&2 <<'ERROR'
Codex CLI was not found.

Install and authenticate Codex CLI, then rerun this command.
ERROR
        return 127
      fi

      if ! [[ "$codex_prompt_arg_max" =~ ^[0-9]+$ ]]; then
        echo "CODEX_PROMPT_ARG_MAX must be a non-negative integer" >&2
        rm -f "$codex_last_message_file"
        return 2
      fi

      local codex_args
      codex_args=(--ask-for-approval never exec --sandbox read-only --cd "$(pwd)" --output-last-message "$codex_last_message_file")
      if [[ "$model_explicit" == "yes" ]]; then
        codex_args=(--ask-for-approval never --model "$model" exec --sandbox read-only --cd "$(pwd)" --output-last-message "$codex_last_message_file")
      fi

      request_bytes="$(wc -c <"$request_file" | tr -d ' ')"
      if (( request_bytes <= codex_prompt_arg_max )); then
        if ! run_with_timeout "$timeout_seconds" "$codex_bin" "${codex_args[@]}" "$(cat "$request_file")" </dev/null >"$agent_log_file" 2>&1; then
          cat "$agent_log_file" >&2
          rm -f "$codex_last_message_file"
          return 1
        fi
      else
        codex_args+=(-)
        if ! run_with_timeout "$timeout_seconds" "$codex_bin" "${codex_args[@]}" <"$request_file" >"$agent_log_file" 2>&1; then
          cat "$agent_log_file" >&2
          rm -f "$codex_last_message_file"
          return 1
        fi
      fi

      awk -F': ' '/^model: / { print $2; exit }' "$agent_log_file" >"$model_info_file"
      cat "$codex_last_message_file"
      rm -f "$codex_last_message_file"
      ;;
    agy)
      local agy_bin
      local agy_prompt_arg_max
      local request_bytes
      agy_bin="${AGY_BIN:-agy}"
      agy_prompt_arg_max="${AGY_PROMPT_ARG_MAX:-100000}"

      if ! command -v "$agy_bin" >/dev/null 2>&1; then
        cat >&2 <<'ERROR'
Agy CLI was not found.

Install and authenticate Agy CLI, then rerun this command.
ERROR
        return 127
      fi

      if ! [[ "$agy_prompt_arg_max" =~ ^[0-9]+$ ]]; then
        echo "AGY_PROMPT_ARG_MAX must be a non-negative integer" >&2
        return 2
      fi

      local agy_args
      agy_args=()
      if [[ -n "$model" ]]; then
        agy_args+=(--model "$model")
      fi

      request_bytes="$(wc -c <"$request_file" | tr -d ' ')"
      if (( request_bytes <= agy_prompt_arg_max )); then
        agy_args+=(--print "You are in non-interactive print mode. Do not inspect the workspace, do not list files, do not use tools, and do not ask for more input. Produce only the final code review answer based on the text inside <review_request> below.

<review_request>
$(cat "$request_file")
</review_request>")
        run_with_timeout "$timeout_seconds" "$agy_bin" "${agy_args[@]}" </dev/null
      else
        agy_args+=(--print "You are in non-interactive print mode. Review the complete content provided on stdin. It already contains all review instructions and the full diff. Do not ask for more input. Do not inspect the repository or use tools. Start the final answer directly with the required review sections.")
        run_with_timeout "$timeout_seconds" "$agy_bin" "${agy_args[@]}" <"$request_file"
      fi
      ;;
    claude)
      local claude_bin
      local claude_prompt_arg_max
      local request_bytes
      claude_bin="${CLAUDE_BIN:-claude}"
      claude_prompt_arg_max="${CLAUDE_PROMPT_ARG_MAX:-100000}"

      if ! command -v "$claude_bin" >/dev/null 2>&1; then
        cat >&2 <<'ERROR'
Claude Code CLI was not found.

Install and authenticate Claude Code CLI, then rerun this command.
ERROR
        return 127
      fi

      if ! [[ "$claude_prompt_arg_max" =~ ^[0-9]+$ ]]; then
        echo "CLAUDE_PROMPT_ARG_MAX must be a non-negative integer" >&2
        return 2
      fi

      # The prompt must come right after -p: --tools is variadic and would
      # swallow a trailing positional prompt as a tool name.
      local claude_prompt
      local claude_args
      claude_args=(--tools "" --no-session-persistence)
      if [[ -n "$model" ]]; then
        claude_args+=(--model "$model")
      fi

      request_bytes="$(wc -c <"$request_file" | tr -d ' ')"
      if (( request_bytes <= claude_prompt_arg_max )); then
        claude_prompt="You are in non-interactive print mode. Do not inspect the workspace, do not list files, do not use tools, and do not ask for more input. Produce only the final code review answer based on the text inside <review_request> below.

<review_request>
$(cat "$request_file")
</review_request>"
        run_with_timeout "$timeout_seconds" "$claude_bin" -p "$claude_prompt" "${claude_args[@]}" </dev/null
      else
        claude_prompt="You are in non-interactive print mode. Review the complete content provided on stdin. It already contains all review instructions and the full diff. Do not ask for more input. Do not inspect the repository or use tools. Start the final answer directly with the required review sections."
        run_with_timeout "$timeout_seconds" "$claude_bin" -p "$claude_prompt" "${claude_args[@]}" <"$request_file"
      fi
      ;;
    *)
      echo "Unknown agent adapter: $agent. Use --command for a generic stdin-based agent." >&2
      return 2
      ;;
  esac
}

if [[ -z "$model" ]]; then
  if [[ -n "$agent_command" ]]; then
    model="custom-command"
  elif [[ "$agent" == "agy" ]]; then
    model="${AGY_REVIEW_MODEL_DEFAULT:-Gemini 3.5 Flash (Medium)}"
  elif [[ "$agent" == "claude" ]]; then
    model="${CLAUDE_REVIEW_MODEL_DEFAULT:-sonnet}"
  else
    model="$agent"
  fi
fi

echo "Sending ${review_target} (${diff_bytes} bytes) to ${model} for external AI review." >&2

run_agent >"$response_file"
if [[ -s "$model_info_file" ]]; then
  model="$(cat "$model_info_file")"
fi
if [[ ! -s "$response_file" ]]; then
  echo "AI review agent produced no output." >&2
  exit 1
fi

if ! sed -n '/[^[:space:]]/ { p; q; }' "$response_file" | grep -qx '## 1) Status'; then
  echo "Warning: AI review output did not start with the required '## 1) Status' section. The raw output is preserved below." >&2
fi

output_tokens="$((( $(wc -c <"$response_file" | tr -d ' ') + 3 ) / 4))"
review_header="[Model: ${model}, Tokens: ${input_tokens}/${output_tokens}]"
safe_agent="$(printf '%s' "${agent:-custom}" | tr -c '[:alnum:]_.-' '-')"
safe_model="$(printf '%s' "$model" | tr -c '[:alnum:]_.-' '-' | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')"
timestamp="$(date +%Y%m%d-%H%M%S)"
output_file="${output_dir%/}/${timestamp}-${safe_agent}-${safe_model}.md"

{
  echo "# AI Code Review"
  echo
  echo "- Target: ${review_target}"
  echo "- Agent: ${agent:-custom-command}"
  echo "- Model: ${model}"
  echo "- Tokens: ${input_tokens}/${output_tokens}"
  echo "- Diff bytes: ${diff_bytes}"
  echo
  echo "$review_header"
  echo
  cat "$response_file"
} >"$output_file"

if [[ "$prepend_header" == "yes" ]]; then
  echo "$review_header"
fi

cat "$response_file"
echo
echo "Review saved to: ${output_file}" >&2
