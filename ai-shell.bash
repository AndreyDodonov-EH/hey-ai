#!/usr/bin/env bash
# ============================================================================
# ai-shell.bash — AI-powered shell assistant
# ============================================================================
#
# Source this file from your .bashrc:
#   source ~/ai-shell.bash
#
# Prerequisites: at least one of:
#   - claude (Claude Code CLI)
#   - copilot (GitHub Copilot CLI) for AI suggestions
#
# Features:
#   1. `ai "prompt"`       — explicit natural language → command translation
#   2. Ctrl+K              — transform current input line via AI
#   3. command_not_found    — intercept failed commands, suggest corrections
#
# Configuration (set before sourcing, or export in .bashrc):
#   AI_SHELL_PROVIDER       — ai provider: auto, claude, or copilot (default: auto)
#   AI_SHELL_HISTORY_LINES  — number of history lines for context (default: 30)
#   AI_SHELL_AUTO_RUN       — auto-run suggested commands without confirm (default: false)
#   AI_SHELL_ENABLED        — master switch (default: true)
#   AI_SHELL_CNF_ENABLED    — command_not_found hook (default: true)
#   AI_SHELL_KEYBIND        — keybinding for inline transform (default: \C-k)
#   AI_SHELL_SPINNER        — show spinner while waiting (default: true)
#   AI_SHELL_FAST           — use faster backbone: haiku + low effort (Claude only) (default: false)
#
# ============================================================================

# --- Configuration with defaults -------------------------------------------

AI_SHELL_PROVIDER="${AI_SHELL_PROVIDER:-auto}"
AI_SHELL_HISTORY_LINES="${AI_SHELL_HISTORY_LINES:-30}"
AI_SHELL_AUTO_RUN="${AI_SHELL_AUTO_RUN:-false}"
AI_SHELL_ENABLED="${AI_SHELL_ENABLED:-true}"
AI_SHELL_CNF_ENABLED="${AI_SHELL_CNF_ENABLED:-true}"
AI_SHELL_KEYBIND="${AI_SHELL_KEYBIND:-\C-k}"
AI_SHELL_SPINNER="${AI_SHELL_SPINNER:-true}"
AI_SHELL_FAST="${AI_SHELL_FAST:-false}"

# --- Color / formatting helpers --------------------------------------------

_ai_c_reset='\033[0m'
_ai_c_dim='\033[2m'
_ai_c_bold='\033[1m'
_ai_c_cyan='\033[36m'
_ai_c_green='\033[32m'
_ai_c_yellow='\033[33m'
_ai_c_red='\033[31m'

_ai_log() { echo -e "${_ai_c_dim}[ai-shell]${_ai_c_reset} $*" >&2; }
_ai_err() { echo -e "${_ai_c_red}[ai-shell error]${_ai_c_reset} $*" >&2; }

# --- Provider helpers ------------------------------------------------------

_ai_normalize_provider() {
  case "$1" in
    auto|"") echo "auto" ;;
    claude|claude-code) echo "claude" ;;
    copilot|github-copilot) echo "copilot" ;;
    *) return 1 ;;
  esac
}

_ai_provider_label() {
  case "$1" in
    claude) echo "Claude Code" ;;
    copilot) echo "GitHub Copilot" ;;
    auto) echo "auto" ;;
    *) echo "$1" ;;
  esac
}

_ai_provider_command() {
  case "$1" in
    claude) echo "claude" ;;
    copilot) echo "copilot" ;;
    *) return 1 ;;
  esac
}

_ai_provider_list() {
  echo "claude copilot"
}

_ai_resolve_provider() {
  local configured
  configured=$(_ai_normalize_provider "$AI_SHELL_PROVIDER") || {
    _ai_err "Unsupported provider: $AI_SHELL_PROVIDER"
    return 1
  }

  if [[ "$configured" != "auto" ]]; then
    echo "$configured"
    return 0
  fi

  if command -v claude &>/dev/null; then
    echo "claude"
  elif command -v copilot &>/dev/null; then
    echo "copilot"
  else
    _ai_err "No supported AI CLI found. Install Claude Code CLI or GitHub Copilot CLI."
    return 1
  fi
}

_ai_compose_prompt() {
  local system_prompt="$1"
  local user_message="$2"

  cat <<EOF
$system_prompt

USER REQUEST:
$user_message
EOF
}

# --- Preflight check -------------------------------------------------------

_ai_shell_check() {
  local provider
  provider=$(_ai_resolve_provider) || return 1

  local provider_cmd
  provider_cmd=$(_ai_provider_command "$provider") || {
    _ai_err "Unsupported provider: $provider"
    return 1
  }

  if ! command -v "$provider_cmd" &>/dev/null; then
    _ai_err "$(_ai_provider_label "$provider") not found in PATH."
    return 1
  fi

  return 0
}

# --- Spinner ---------------------------------------------------------------

_ai_spinner_pid=""
_ai_restore_monitor=""

_ai_spinner_start() {
  [[ "$AI_SHELL_SPINNER" != "true" ]] && return

  # Disable monitor mode to suppress [1] PID job notifications
  _ai_restore_monitor=""
  if [[ $- == *m* ]]; then
    _ai_restore_monitor=1
    set +m
  fi

  local spinner_err_fd
  exec {spinner_err_fd}>&2

  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  {
    (
      local i=0
      while true; do
        printf "\r${_ai_c_cyan}%s${_ai_c_reset} ${_ai_c_dim}thinking...${_ai_c_reset}" "${frames[$((i % ${#frames[@]}))]}" >&${spinner_err_fd}
        ((i++))
        sleep 0.1
      done
    ) &
    _ai_spinner_pid=$!
    disown "$_ai_spinner_pid" 2>/dev/null
  } 2>/dev/null
  exec {spinner_err_fd}>&-
}

_ai_spinner_stop() {
  if [[ -n "$_ai_spinner_pid" ]]; then
    kill "$_ai_spinner_pid" 2>/dev/null
    wait "$_ai_spinner_pid" 2>/dev/null
    _ai_spinner_pid=""
  fi
  printf "\r\033[K" >&2

  # Restore monitor mode
  if [[ -n "$_ai_restore_monitor" ]]; then
    _ai_restore_monitor=""
    set -m
  fi
}

# --- Core AI call -----------------------------------------------------------

# _ai_call <system_prompt> <user_message>
# Returns the text content from Claude's response
_ai_call() {
  local system_prompt="$1"
  local user_message="$2"
  local provider

  _ai_shell_check || return 1

  provider=$(_ai_resolve_provider) || return 1

  case "$provider" in
    claude)
      _ai_call_claude_code "$system_prompt" "$user_message"
      ;;
    copilot)
      _ai_call_copilot "$system_prompt" "$user_message"
      ;;
    *)
      _ai_err "Unsupported provider: $provider"
      return 1
      ;;
  esac
}

# --- Backend: Claude Code CLI -----------------------------------------------

_ai_call_claude_code() {
  local system_prompt="$1"
  local user_message="$2"

  local result
  local rc
  local extra_args=()
  if [[ "$AI_SHELL_FAST" == "true" ]]; then
    extra_args=(--model haiku --effort low)
  fi
  result=$(claude -p "$user_message" \
    --system-prompt "$system_prompt" \
    --output-format text \
    --max-turns 1 \
    "${extra_args[@]}" \
    2>&1)
  rc=$?

  if [[ $rc -ne 0 ]]; then
    _ai_err "claude -p failed${result:+: $result}"
    return 1
  fi

  if [[ -z "$result" ]]; then
    _ai_err "claude -p returned empty response"
    return 1
  fi

  echo "$result"
}

_ai_call_copilot() {
  local system_prompt="$1"
  local user_message="$2"

  local result
  local rc
  result=$(copilot -p "$(_ai_compose_prompt "$system_prompt" "$user_message")" \
    --output-format text \
    --silent \
    --no-custom-instructions \
    2>&1)
  rc=$?

  if [[ $rc -ne 0 ]]; then
    _ai_err "copilot -p failed${result:+: $result}"
    return 1
  fi

  if [[ -z "$result" ]]; then
    _ai_err "copilot -p returned empty response"
    return 1
  fi

  echo "$result"
}

# --- Interruptible AI call --------------------------------------------------

# _ai_call_bg <system_prompt> <user_message>
# Runs _ai_call in background so Ctrl+C cleanly interrupts via `wait`.
# Sets global _ai_bg_result on success. Returns 130 on SIGINT.
_ai_bg_result=""

_ai_call_bg() {
  local system_prompt="$1"
  local user_message="$2"
  _ai_bg_result=""

  # Fail fast with a visible error before spawning background job
  _ai_shell_check || return 1

  local tmpfile
  tmpfile=$(mktemp) || return 1

  # Monitor mode is already disabled by _ai_spinner_start, so the
  # background job stays in our process group and Ctrl+C reaches it.

  local bg_pid
  {
    _ai_call "$system_prompt" "$user_message" > "$tmpfile" 2>/dev/null &
    bg_pid=$!
  } 2>/dev/null

  # wait(1) is interruptible by trapped signals; $() command substitution is not.
  # shellcheck disable=SC2064
  trap "kill $bg_pid 2>/dev/null; wait $bg_pid 2>/dev/null; _ai_spinner_stop; rm -f $tmpfile; trap - INT; return 130" INT

  wait "$bg_pid" 2>/dev/null
  local rc=$?

  trap - INT

  if [[ $rc -eq 0 ]]; then
    _ai_bg_result=$(<"$tmpfile")
  fi
  rm -f "$tmpfile"
  return $rc
}

# --- Get shell context ------------------------------------------------------

_ai_get_context() {
  local ctx=""

  # Shell history
  local hist
  hist=$(history | tail -n "$AI_SHELL_HISTORY_LINES" | sed 's/^[ ]*[0-9]*[ ]*//')
  if [[ -n "$hist" ]]; then
    ctx+="Recent shell history:\n$hist\n\n"
  fi

  # Current directory + contents
  ctx+="Working directory: $(pwd)\n"
  ctx+="Directory listing: $(ls -1 --color=never 2>/dev/null | head -30 | tr '\n' ', ')\n"

  # OS info
  ctx+="OS: $(uname -s) $(uname -r)\n"
  ctx+="Shell: $BASH_VERSION\n"

  # Distro info if available
  if [[ -f /etc/os-release ]]; then
    ctx+="Distro: $(. /etc/os-release && echo "$PRETTY_NAME")\n"
  fi

  echo -e "$ctx"
}

# --- System prompts ---------------------------------------------------------

_ai_system_prompt_translate() {
  local context
  context=$(_ai_get_context)

  cat <<EOF
You are a bash command translator embedded in the user's terminal. Your job is to convert natural language into executable bash commands.

RULES:
- Output ONLY a bash command, plain text, or a comment starting with #. No markdown or backticks.
- If multiple commands are needed, chain them with && or ; or use a subshell.
- If the request is ambiguous, prefer the safest interpretation.
- If the request is informational and not best answered by a real bash command, output plain text with the useful information.
- Use the shell context below to make commands more relevant (e.g., reference actual files in cwd).
- If you absolutely cannot translate the request to a command, output a comment starting with #.
- NEVER output markdown or explanatory wrappers.

CONTEXT:
$context
EOF
}

_ai_system_prompt_fix() {
  local context
  context=$(_ai_get_context)

  cat <<EOF
You are a bash command fixer embedded in the user's terminal. The user typed something that failed to execute.

RULES:
- Analyze what the user likely intended.
- If it looks like a typo of a real command (e.g., "gti" → "git", "suod" → "sudo"), output the corrected command.
- If it looks like natural language (e.g., "list all files"), translate it to the corresponding bash command.
- If the failed input is better answered as plain information than as a real bash action, output plain text with the useful information.
- If the input is a real command that just isn't installed, output: # Command '$1' not found. Install with: <install command>
- Output ONLY the corrected command, plain text, or a comment starting with #. No markdown or backticks.
- NEVER output explanatory wrappers.

CONTEXT:
$context
EOF
}

# --- Strip markdown fencing -------------------------------------------------

_ai_strip_fencing() {
  sed '/^[[:space:]]*```/d'
}

_ai_response_kind() {
  local response="$1"
  local first_word

  [[ -z "$response" ]] && { echo "empty"; return; }
  [[ "$response" == \#* ]] && { echo "comment"; return; }
  [[ "$response" =~ ^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*= ]] && { echo "command"; return; }
  [[ "$response" =~ ^[[:space:]]*(\.|source|if|for|while|until|case|select|function|\{|\(|!|:|/|\./|\.\./|~|\$) ]] && { echo "command"; return; }

  first_word=$(printf '%s\n' "$response" | awk '{print $1; exit}')
  if [[ -n "$first_word" ]] && type -t -- "$first_word" &>/dev/null; then
    echo "command"
    return
  fi

  echo "text"
}

_ai_read_follow_up() {
  local follow_up
  read -e -p "follow-up> " follow_up
  printf '%s' "$follow_up"
}

_ai_history_add() {
  local entry="$1"
  [[ -z "$entry" ]] && return 0

  history -s "$entry" 2>/dev/null || return 0
  history -a 2>/dev/null || true
}

_ai_history_sync() {
  history -n 2>/dev/null || true
}

_ai_prompt_command() {
  _ai_history_sync
}

_ai_install_prompt_hook() {
  [[ $- != *i* ]] && return

  local prompt_decl
  prompt_decl=$(declare -p PROMPT_COMMAND 2>/dev/null || true)

  if [[ "$prompt_decl" == declare\ -a* ]]; then
    local existing
    for existing in "${PROMPT_COMMAND[@]}"; do
      [[ "$existing" == "_ai_prompt_command" ]] && return
    done
    PROMPT_COMMAND=("_ai_prompt_command" "${PROMPT_COMMAND[@]}")
    return
  fi

  case ";${PROMPT_COMMAND};" in
    *";_ai_prompt_command;"*) ;;
    ";;")
      PROMPT_COMMAND="_ai_prompt_command"
      ;;
    *)
      PROMPT_COMMAND="_ai_prompt_command;$PROMPT_COMMAND"
      ;;
  esac
}

_ai_print_modes() {
  local out="${1:-2}"  # default to stderr
  echo -e "${_ai_c_bold}Modes:${_ai_c_reset}" >&"$out"
  echo -e "  ${_ai_c_cyan}ai \"my prompt\"${_ai_c_reset}       transform prompt into a shell command" >&"$out"
  echo -e "  ${_ai_c_cyan}my prompt${AI_SHELL_KEYBIND}${_ai_c_reset}        directly treat current input as prompt asking for a shell command" >&"$out"
  echo -e "  ${_ai_c_cyan}my prompt${_ai_c_reset}            if the command is not a valid shell command, directly treat it as prompt (togglable with ai --toggle-cnf)" >&"$out"
  echo -e "  ${_ai_c_cyan}ai --help${_ai_c_reset}            show commands, options, and configuration" >&"$out"
}

_ai_print_startup_banner() {
  local provider="$1"
  echo -e "${_ai_c_green}loaded${_ai_c_reset} [${provider}]" >&2
  _ai_print_modes 2
}

_ai_compose_follow_up_request() {
  local previous_request="$1"
  local previous_response="$2"
  local follow_up="$3"

  cat <<EOF
Previous request:
$previous_request

Previous response:
$previous_response

Follow-up:
$follow_up
EOF
}

# --- Feature 1: Explicit `ai` command --------------------------------------

ai() {
  if [[ $# -eq 0 ]]; then
    echo -e "${_ai_c_bold}Usage:${_ai_c_reset} ai \"your request in natural language\""
    echo -e "       ai --help     Show help"
    echo -e "       ai --toggle      Toggle ai-shell on/off"
    echo -e "       ai --toggle-fast Toggle fast backbone (Claude: haiku + low effort)"
    echo -e "       ai --provider    Show/set provider"
    echo -e "       ai --status      Show current configuration"
    return 0
  fi

  case "$1" in
    --help|-h)
      echo -e "${_ai_c_bold}ai-shell${_ai_c_reset} — AI-powered shell assistant"
      echo ""
      _ai_print_modes 1
      echo ""
      echo -e "${_ai_c_bold}Commands:${_ai_c_reset}"
      echo "  ai \"description\"     Translate natural language to a bash command"
      echo "  ai --toggle          Enable/disable ai-shell"
      echo "  ai --toggle-cnf      Enable/disable command_not_found hook"
      echo "  ai --toggle-fast     Enable/disable fast backbone (Claude: haiku + low effort)"
      echo "  ai --provider        Show current and supported providers"
      echo "  ai --provider NAME   Set provider for this shell"
      echo "  ai --status          Show config"
      echo "  ai --help            This help"
      echo ""
      echo -e "${_ai_c_bold}Environment:${_ai_c_reset}"
      echo "  AI_SHELL_PROVIDER         Provider: auto, claude, or copilot (current: $AI_SHELL_PROVIDER)"
      echo "  AI_SHELL_AUTO_RUN         Skip confirmation (default: false)"
      echo "  AI_SHELL_HISTORY_LINES    Context lines (default: $AI_SHELL_HISTORY_LINES)"
      echo "  AI_SHELL_CNF_ENABLED      Enable command_not_found suggestions (default: true)"
      echo "  AI_SHELL_SPINNER          Show spinner while waiting (default: true)"
      echo "  AI_SHELL_FAST             Faster backbone: haiku + low effort, Claude only (current: $AI_SHELL_FAST)"
      echo "  AI_SHELL_KEYBIND          Inline transform key (current: $AI_SHELL_KEYBIND)"
      echo "  Supported providers:      $(_ai_provider_list)"
      return 0
      ;;
    --toggle)
      if [[ "$AI_SHELL_ENABLED" == "true" ]]; then
        AI_SHELL_ENABLED="false"
        _ai_log "ai-shell ${_ai_c_red}disabled${_ai_c_reset}"
      else
        AI_SHELL_ENABLED="true"
        _ai_log "ai-shell ${_ai_c_green}enabled${_ai_c_reset}"
      fi
      return 0
      ;;
    --toggle-cnf)
      if [[ "$AI_SHELL_CNF_ENABLED" == "true" ]]; then
        AI_SHELL_CNF_ENABLED="false"
        _ai_log "command_not_found hook ${_ai_c_red}disabled${_ai_c_reset}"
      else
        AI_SHELL_CNF_ENABLED="true"
        _ai_log "command_not_found hook ${_ai_c_green}enabled${_ai_c_reset}"
      fi
      return 0
      ;;
    --toggle-fast)
      if [[ "$AI_SHELL_FAST" == "true" ]]; then
        AI_SHELL_FAST="false"
        _ai_log "fast backbone ${_ai_c_red}off${_ai_c_reset} (default model/effort)"
      else
        AI_SHELL_FAST="true"
        _ai_log "fast backbone ${_ai_c_green}on${_ai_c_reset} (haiku + low effort, Claude only)"
      fi
      return 0
      ;;
    --provider)
      if [[ -z "$2" ]]; then
        local resolved_provider
        resolved_provider=$(_ai_resolve_provider 2>/dev/null || echo "unavailable")
        echo -e "Configured provider: ${AI_SHELL_PROVIDER}"
        echo -e "Resolved provider:   ${resolved_provider}"
        echo -e "Supported:           $(_ai_provider_list)"
        return 0
      fi

      local normalized_provider
      normalized_provider=$(_ai_normalize_provider "$2") || {
        _ai_err "Unsupported provider: $2"
        return 1
      }

      AI_SHELL_PROVIDER="$normalized_provider"
      _ai_log "provider set to ${_ai_c_green}${AI_SHELL_PROVIDER}${_ai_c_reset}"
      return 0
      ;;
    --status)
      local resolved_provider
      resolved_provider=$(_ai_resolve_provider 2>/dev/null || echo "unavailable")
      echo -e "${_ai_c_bold}ai-shell status:${_ai_c_reset}"
      echo -e "  Enabled:       ${AI_SHELL_ENABLED}"
      echo -e "  CNF hook:      ${AI_SHELL_CNF_ENABLED}"
      echo -e "  Provider:      ${AI_SHELL_PROVIDER}"
      echo -e "  Resolved:      ${resolved_provider}"
      echo -e "  History lines: ${AI_SHELL_HISTORY_LINES}"
      echo -e "  Auto-run:      ${AI_SHELL_AUTO_RUN}"
      echo -e "  Fast:          ${AI_SHELL_FAST}"
      echo -e "  Spinner:       ${AI_SHELL_SPINNER}"
      echo -e "  Keybinding:    ${AI_SHELL_KEYBIND}"
      echo -e "  Claude Code:   $(command -v claude 2>/dev/null || echo 'not found')"
      echo -e "  Copilot:       $(command -v copilot 2>/dev/null || echo 'not found')"
      return 0
      ;;
  esac

  # Check enabled (after flags so --toggle/--status/--help always work)
  [[ "$AI_SHELL_ENABLED" != "true" ]] && { _ai_err "ai-shell is disabled. Run: ai --toggle"; return 1; }

  local prompt="$*"

  while true; do
    local system_prompt
    system_prompt=$(_ai_system_prompt_translate)

    _ai_spinner_start
    _ai_call_bg "$system_prompt" "$prompt"
    local rc=$?
    _ai_spinner_stop

    if [[ $rc -eq 130 ]]; then
      echo >&2
      _ai_log "Interrupted."
      return 130
    fi
    if [[ $rc -ne 0 ]] || [[ -z "$_ai_bg_result" ]]; then
      _ai_err "Failed to get suggestion"
      return 1
    fi

    local suggestion="$_ai_bg_result"

    # Strip markdown fencing if the model wraps it
    suggestion=$(echo "$suggestion" | _ai_strip_fencing)

    local suggestion_kind
    suggestion_kind=$(_ai_response_kind "$suggestion")

    if [[ "$suggestion_kind" == "text" ]]; then
      echo -e "${_ai_c_cyan}${suggestion}${_ai_c_reset}"
      echo ""
      echo -e "  ${_ai_c_yellow}[f]ollow-up${_ai_c_reset}  ${_ai_c_dim}[c]ancel${_ai_c_reset}"
      local text_reply
      read -n 1 -s text_reply || { echo >&2; return 130; }
      echo ""

      case "$text_reply" in
        c|C)
          _ai_log "Cancelled."
          return 0
          ;;
        *)
          local follow_up
          follow_up=$(_ai_read_follow_up)
          echo ""
          if [[ -z "$follow_up" ]]; then
            _ai_log "Cancelled."
            return 0
          fi
          prompt=$(_ai_compose_follow_up_request "$prompt" "$suggestion" "$follow_up")
          continue
          ;;
      esac
    fi

    # Display suggestion
    echo -e "${_ai_c_cyan}❯${_ai_c_reset} ${_ai_c_bold}${suggestion}${_ai_c_reset}"

    if [[ "$AI_SHELL_AUTO_RUN" == "true" ]]; then
      _ai_history_add "$suggestion"
      eval "$suggestion"
      return $?
    fi

    # Interactive prompt
    echo ""
    echo -e "  ${_ai_c_green}[r]un${_ai_c_reset}  ${_ai_c_yellow}[e]dit${_ai_c_reset}  ${_ai_c_cyan}[f]ollow-up${_ai_c_reset}  ${_ai_c_dim}[c]ancel${_ai_c_reset}"
    local reply
    read -n 1 -s reply || { echo >&2; return 130; }
    echo ""

    case "$reply" in
      r|R|y|Y)
        _ai_history_add "$suggestion"
        eval "$suggestion"
        return $?
        ;;
      e|E)
        read -e -i "$suggestion" -p "$ " edited_cmd
        if [[ -n "$edited_cmd" ]]; then
          _ai_history_add "$edited_cmd"
          eval "$edited_cmd"
        fi
        return $?
        ;;
      c|C)
        _ai_log "Cancelled."
        return 0
        ;;
      *)
        local follow_up
        follow_up=$(_ai_read_follow_up)
        echo ""
        if [[ -z "$follow_up" ]]; then
          _ai_log "Cancelled."
          return 0
        fi
        prompt=$(_ai_compose_follow_up_request "$prompt" "$suggestion" "$follow_up")
        ;;
    esac
  done
}

# --- Feature 2: Ctrl+K inline transform ------------------------------------

_ai_keybind_transform() {
  [[ "$AI_SHELL_ENABLED" != "true" ]] && return

  local current_line="$READLINE_LINE"
  local current_point="$READLINE_POINT"
  local restore_monitor=""
  [[ -z "$current_line" ]] && return

  local system_prompt
  system_prompt=$(_ai_system_prompt_translate)
  local rendered_prompt="${PS1@P}"

  # Print a copy of the prompt+input before waiting so it never feels lost
  echo >&2
  printf '\r\033[K%s%s\n' "$rendered_prompt" "$current_line" >&2

  if [[ $- == *m* ]]; then
    restore_monitor=1
    set +m
  fi

  _ai_spinner_start
  _ai_call_bg "$system_prompt" "$current_line"
  local rc=$?
  _ai_spinner_stop

  if [[ -n "$restore_monitor" ]]; then
    set -m
  fi

  # Clear spinner line and return to the printed prompt/input line
  printf '\r\033[K\033[A\r' >&2

  if [[ $rc -ne 0 ]] || [[ -z "$_ai_bg_result" ]]; then
    READLINE_LINE="$current_line"
    READLINE_POINT=$current_point
    return
  fi

  local suggestion="$_ai_bg_result"
  suggestion=$(printf '%s\n' "$suggestion" | _ai_strip_fencing)
  # Trim leading/trailing blank lines
  suggestion=$(printf '%s' "$suggestion" | sed '/./,$!d' | sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}')

  local suggestion_kind
  suggestion_kind=$(_ai_response_kind "$suggestion")

  if [[ "$suggestion_kind" == "command" ]]; then
    READLINE_LINE="$suggestion"
    READLINE_POINT=${#suggestion}
  elif [[ "$suggestion_kind" == "text" ]]; then
    echo >&2
    echo -e "${_ai_c_cyan}${suggestion}${_ai_c_reset}" >&2
    READLINE_LINE="$current_line"
    READLINE_POINT=$current_point
  fi
}

# Bind Ctrl+K (or configured key) to the transform function
if [[ $- == *i* ]]; then
  bind -x "\"${AI_SHELL_KEYBIND}\": _ai_keybind_transform"
fi

# --- Feature 3: command_not_found handler -----------------------------------

# Save any existing handler so we can chain with e.g. thefuck
if declare -f command_not_found_handle &>/dev/null; then
  eval "_ai_original_cnf_handle() $(declare -f command_not_found_handle | tail -n +2)"
fi

_ai_chain_original_cnf_handle() {
  local cmd="$1"
  shift

  if declare -f _ai_original_cnf_handle &>/dev/null; then
    local output
    local rc
    output=$(_ai_original_cnf_handle "$cmd" "$@" 2>&1)
    rc=$?

    if [[ -n "$output" ]]; then
      local first_line="$output"
      local remainder=""
      if [[ "$output" == *$'\n'* ]]; then
        first_line=${output%%$'\n'*}
        remainder=${output#*$'\n'}
      fi

      if [[ "$first_line" != "bash: $cmd: command not found" ]]; then
        printf '%s\n' "$output" >&2
      elif [[ -n "$remainder" ]]; then
        printf '%s\n' "$remainder" >&2
      fi
    fi

    return $rc
  fi

  echo "bash: $cmd: command not found" >&2
  return 127
}

_ai_command_not_found_impl() {
  local cmd="$1"
  shift
  local full_input="$cmd $*"

  # If our hook is disabled, fall through
  if [[ "$AI_SHELL_ENABLED" != "true" ]] || [[ "$AI_SHELL_CNF_ENABLED" != "true" ]]; then
    _ai_chain_original_cnf_handle "$cmd" "$@"
    return $?
  fi

  # Print the normal "not found" message
  echo -e "${_ai_c_dim}bash: ${cmd}: command not found${_ai_c_reset}" >&2

  # Skip very short input or paths
  if [[ ${#cmd} -le 1 ]] || [[ "$cmd" == /* ]] || [[ "$cmd" == ./* ]]; then
    _ai_chain_original_cnf_handle "$cmd" "$@"
    return $?
  fi

  local system_prompt
  system_prompt=$(_ai_system_prompt_fix "$cmd")

  local prompt="Failed input: $full_input"

  while true; do
    _ai_spinner_start
    _ai_call_bg "$system_prompt" "$prompt"
    local rc=$?
    _ai_spinner_stop

    if [[ $rc -ne 0 ]] || [[ -z "$_ai_bg_result" ]]; then
      _ai_chain_original_cnf_handle "$cmd" "$@"
      return $?
    fi

    local suggestion="$_ai_bg_result"

    # Strip markdown fencing
    suggestion=$(echo "$suggestion" | _ai_strip_fencing)

    local suggestion_kind
    suggestion_kind=$(_ai_response_kind "$suggestion")

    # If the suggestion is a comment, show and return
    if [[ "$suggestion" == \#* ]]; then
      echo -e "${_ai_c_yellow}${suggestion}${_ai_c_reset}" >&2
      _ai_chain_original_cnf_handle "$cmd" "$@"
      return $?
    fi

    if [[ "$suggestion_kind" == "text" ]]; then
      echo -e "${_ai_c_cyan}${suggestion}${_ai_c_reset}" >&2
      echo -e "  ${_ai_c_cyan}[f]ollow-up${_ai_c_reset}  ${_ai_c_dim}[c]ancel${_ai_c_reset}" >&2
      local text_reply
      read -n 1 -s text_reply || { echo >&2; return 127; }
      echo "" >&2

      case "$text_reply" in
        c|C)
          _ai_chain_original_cnf_handle "$cmd" "$@"
          return $?
          ;;
        *)
          local follow_up
          follow_up=$(_ai_read_follow_up)
          echo "" >&2
          if [[ -z "$follow_up" ]]; then
            _ai_chain_original_cnf_handle "$cmd" "$@"
            return $?
          fi
          prompt=$(_ai_compose_follow_up_request "$prompt" "$suggestion" "$follow_up")
          continue
          ;;
      esac
    fi

    echo -e "${_ai_c_cyan}💡 Did you mean:${_ai_c_reset} ${_ai_c_bold}${suggestion}${_ai_c_reset}" >&2

    if [[ "$AI_SHELL_AUTO_RUN" == "true" ]]; then
      _ai_history_add "$suggestion"
      eval "$suggestion"
      return $?
    fi

    echo -e "  ${_ai_c_green}[r]un${_ai_c_reset}  ${_ai_c_yellow}[e]dit${_ai_c_reset}  ${_ai_c_cyan}[f]ollow-up${_ai_c_reset}  ${_ai_c_dim}[c]ancel${_ai_c_reset}" >&2
    local reply
    read -n 1 -s reply || { echo >&2; return 127; }
    echo "" >&2

    case "$reply" in
      r|R|y|Y)
        _ai_history_add "$suggestion"
        eval "$suggestion"
        return $?
        ;;
      e|E)
        read -e -i "$suggestion" -p "$ " edited_cmd
        if [[ -n "$edited_cmd" ]]; then
          _ai_history_add "$edited_cmd"
          eval "$edited_cmd"
        fi
        return $?
        ;;
      c|C)
          _ai_chain_original_cnf_handle "$cmd" "$@"
          return $?
        ;;
      *)
        local follow_up
        follow_up=$(_ai_read_follow_up)
        echo "" >&2
          if [[ -z "$follow_up" ]]; then
            _ai_chain_original_cnf_handle "$cmd" "$@"
            return $?
          fi
        prompt=$(_ai_compose_follow_up_request "$prompt" "$suggestion" "$follow_up")
        ;;
    esac
  done
}

command_not_found_handle() {
  local restore_monitor=""
  if [[ $- == *m* ]]; then
    restore_monitor=1
    set +m
  fi

  _ai_command_not_found_impl "$@"
  local rc=$?

  if [[ -n "$restore_monitor" ]]; then
    set -m
  fi

  return $rc
}

# --- Init message -----------------------------------------------------------

_ai_install_prompt_hook

if [[ $- == *i* ]] && [[ "$AI_SHELL_ENABLED" == "true" ]]; then
  if _ai_shell_check 2>/dev/null; then
    _ai_print_startup_banner "$(_ai_resolve_provider 2>/dev/null)"
  else
    _ai_log "${_ai_c_yellow}loaded with warnings${_ai_c_reset} — no AI provider; run ${_ai_c_dim}ai --status${_ai_c_reset}"
  fi
fi