#!/bin/bash

# BEGIN_CCGC_COMMON
source "$(dirname "${BASH_SOURCE[0]}")/ccgc-enterprise-macos.sh"
# END_CCGC_COMMON

DEFAULT_CODEX_MODEL='gpt-6.1-sol'
DEFAULT_CHATGPT_SIGN_IN=true
DEFAULT_MODEL="$DEFAULT_CODEX_MODEL"
CLIENT_NAME='Codex'
INSTALL_PATH="$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh"
PROFILE_PATH="$HOME/.local/share/ccgc/codex/profile.json"
SETTINGS_PATH="$HOME/.codex/config.toml"
GH_INSTALL_PATH="$HOME/.local/share/ccgc/codex/bin/gh"
CLIENT_JS_PATH="$HOME/.local/share/ccgc/codex/codex-client.mjs"
NODE_BIN=''
CODEX_BIN=''
KEY_STDIN=0
CONFIRM_CONFIG=0
CHATGPT_SIGN_IN=false

# BEGIN_CODEX_JAVASCRIPT
codex_node_source() {
  /bin/cat "$(dirname "${BASH_SOURCE[0]}")/codex-client.mjs"
}
# END_CODEX_JAVASCRIPT

usage() {
  cat <<'EOF'
CCGC Codex macOS setup (CLI and desktop, alongside Claude Code)

Usage:
  bash ccgc-codex-setup.command [enroll] [--gateway HTTPS_URL] [--no-browser] [--chatgpt-sign-in | --no-chatgpt-sign-in]
  bash ccgc-codex-setup.command enroll --key-stdin --confirm-config [--gateway HTTPS_URL] [--chatgpt-sign-in | --no-chatgpt-sign-in]
  bash ccgc-codex-setup.command configure [--confirm-config] [--chatgpt-sign-in | --no-chatgpt-sign-in]
  bash ccgc-codex-setup.command doctor
  bash ccgc-codex-setup.command models
  bash ccgc-codex-setup.command token

Install the official Codex CLI and Node.js 24 first. Codex must recognize the
chosen model; GPT 6.1 Sol is verified with CLI 0.172.0. Install the desktop app
separately from OpenAI if desired. Both read ~/.codex/config.toml.
CCGC_CODEX_BIN may select an absolute official CLI executable during setup.

The administrator must enable GPT Responses routes and issue a separate Codex
key. Setup reuses your existing Copilot connection or requests your own GitHub
authorization. It never modifies Claude configuration, keys, or sessions.
Provider tokens are read from Keychain, not stored in TOML or tool environments.
The local stdio helper is only for GitHub MCP web search; inference goes
directly from Codex to the HTTPS Azure gateway. Native web search is disabled.

Codex model requests always go to the gateway. By default Codex also keeps
ChatGPT workspace sign-in, and the separate gateway key travels in the
x-litellm-api-key header. Use --no-chatgpt-sign-in if you have no ChatGPT
workspace account; Codex then authenticates with the gateway key only.
--chatgpt-sign-in switches back. The choice is saved: rerunning setup
(including key renewal) or configure keeps it unless either flag is given.

Existing Codex configuration is backed up privately before a native Codex
configuration merge. --confirm-config explicitly approves this merge without
a terminal prompt; --key-stdin reads the key from stdin, never an argument.
Do not set a custom CODEX_HOME: CLI and desktop must use the same configuration.
doctor and enrollment make a bounded request that may consume Copilot allowance.
EOF
}

approved_model() {
  [[ "$1" =~ ^gpt-[a-z0-9][a-z0-9.-]{1,63}$ ]]
}

require_claude_version() {
  local version output saved=''
  [ -z "${CODEX_HOME-}" ] || [ "$CODEX_HOME" = "$HOME/.codex" ] ||
    fail 'unset custom CODEX_HOME so Codex CLI and desktop share their configuration'
  if [ -f "$PROFILE_PATH" ]; then
    require_private_file "$PROFILE_PATH" 'Codex profile'
    saved="$(json_raw "$PROFILE_PATH" codexPath 2>/dev/null || true)"
  fi
  CODEX_BIN="${CCGC_CODEX_BIN:-${saved:-$(command -v codex || true)}}"
  [[ "$CODEX_BIN" = /* ]] && [ -x "$CODEX_BIN" ] || fail 'install the official Codex CLI first'
  output="$("$CODEX_BIN" --version)" || fail 'could not determine the Codex version'
  [[ "$output" =~ ^codex-cli[[:space:]]([0-9]+)\.([0-9]+)\.([0-9]+) ]] ||
    fail 'CCGC_CODEX_BIN must point to the official Codex CLI'
  [ "${BASH_REMATCH[1]}" -gt 0 ] || [ "${BASH_REMATCH[2]}" -ge 146 ] ||
    fail 'Codex 0.146.0 or newer is required; update further if your model is not recognized'
  NODE_BIN="$(command -v node || true)"
  if [ -z "$NODE_BIN" ] && [ -f "$PROFILE_PATH" ]; then
    NODE_BIN="$(json_raw "$PROFILE_PATH" nodePath 2>/dev/null || true)"
  fi
  [[ "$NODE_BIN" = /* ]] && [ -x "$NODE_BIN" ] || fail 'Node.js 24 is required for Codex setup and MCP'
  version="$("$NODE_BIN" -p 'process.versions.node.split(".")[0]')"
  [ "$version" = 24 ] || fail 'Node.js 24 is required for Codex setup and MCP'
}

verify_client_key() {
  local index=0 model
  [ "$(json_raw "$1" info.metadata.ccgc_purpose 2>/dev/null || true)" = codex ] ||
    fail 'use a dedicated Codex key from IT, not your Claude or administrator key'
  while model="$(json_raw "$1" "info.models.$index" 2>/dev/null)"; do
    approved_model "$model" || fail 'the Codex key must be scoped only to approved GPT models'
    index=$(( index + 1 ))
  done
  [ "$index" -gt 0 ] || fail 'the Codex key has no explicitly approved models'
}

verify_client_route() {
  local provider
  [ "$(json_raw "$1" "data.$2.model_info.mode" 2>/dev/null || true)" = responses ] ||
    fail 'Codex requires native Responses routes; a Chat/Messages bridge is not supported'
  provider="$(json_raw "$1" "data.$2.litellm_params.custom_llm_provider" 2>/dev/null || true)"
  [ -z "$provider" ] || [ "$provider" = github_copilot ] || fail 'conflicting Codex upstream provider'
}

preflight_enrollment_settings() {
  local answer='' mode
  prepare_private_directories
  [ ! -L "$SETTINGS_PATH" ] || fail 'Codex config.toml must not be a symlink'
  if [ -e "$SETTINGS_PATH" ]; then
    [ -f "$SETTINGS_PATH" ] && [ "$(file_stat '%u' '%u' "$SETTINGS_PATH")" = "$(/usr/bin/id -u)" ] ||
      fail 'Codex config.toml must be a regular file owned by the current user'
    mode="$(file_stat '%Lp' '%a' "$SETTINGS_PATH")"
    [ $(( 8#$mode & 0022 )) -eq 0 ] || fail 'Codex config.toml must not be writable by other users'
    if [ "$CONFIRM_CONFIG" -ne 1 ]; then
      [ -t 0 ] || fail 'use --confirm-config to approve backing up and merging existing Codex configuration'
      printf 'Back up Codex configuration and select the enterprise provider for CLI/desktop? [y/N] ' >&2
      IFS= read -r answer || fail 'configuration approval cancelled'
      case "$answer" in y|Y|yes|YES) ;; *) fail 'Codex configuration was not changed' ;; esac
    fi
  fi
}

read_litellm_key() {
  local key
  if [ "$KEY_STDIN" -eq 1 ]; then
    IFS= read -r key || fail 'stdin must contain one newline-terminated personal key'
  else
    [ -t 0 ] || fail 'run in Terminal, or pass the personal key on stdin with --key-stdin'
    printf 'Personal Codex key from your administrator (input hidden): ' >&2
    IFS= read -rs key || fail 'enrollment cancelled'
    printf '\n' >&2
  fi
  validate_litellm_key "$key"
  printf '%s' "$key"
}

install_self() {
  local source_path="${BASH_SOURCE[0]}" source_dir destination common
  source_dir="$(dirname "$source_path")"
  prepare_private_directories
  for destination in "$INSTALL_PATH" "$CLIENT_JS_PATH"; do
    [ ! -L "$destination" ] || fail 'Codex helpers must not be symlinks'
    if [ -e "$destination" ]; then require_private_file "$destination" 'Codex helper'; fi
  done
  # Repository execution has a sibling library; the distributed setup embeds it.
  common="$source_dir/ccgc-enterprise-macos.sh"
  if [ -f "$common" ]; then
    destination="$(dirname "$INSTALL_PATH")/ccgc-enterprise-macos.sh"
    [ ! -L "$destination" ] || fail 'Codex common helper must not be a symlink'
    if ! [ "$common" -ef "$destination" ]; then /bin/cp "$common" "$destination"; fi
    /bin/chmod 0600 "$destination"
  fi
  if ! [ "$source_path" -ef "$INSTALL_PATH" ]; then /bin/cp "$source_path" "$INSTALL_PATH"; fi
  if ! [ "$source_dir/codex-client.mjs" -ef "$CLIENT_JS_PATH" ]; then
    codex_node_source >"$CLIENT_JS_PATH"
  fi
  /bin/chmod 0600 "$INSTALL_PATH" "$CLIENT_JS_PATH"
}

prepare_settings() { :; }
prepare_desktop_config() { :; }
prepare_desktop_install() { :; }
prepare_github_mcp() { :; }

install_enrollment_files() {
  local file="$1/verified-profile.json"
  # plutil -bool silently stores any value other than true/YES as false.
  case "$CHATGPT_SIGN_IN" in
    true|false) ;;
    *) printf 'ERROR: invalid Codex authentication mode\n' >&2; return 1 ;;
  esac
  /usr/bin/plutil -replace defaultModel -string "$DEFAULT_MODEL" "$file" || return 1
  /usr/bin/plutil -replace nodePath -string "$NODE_BIN" "$file" || return 1
  /usr/bin/plutil -replace codexPath -string "$CODEX_BIN" "$file" || return 1
  /usr/bin/plutil -insert chatGptSignIn -bool "$CHATGPT_SIGN_IN" "$file" 2>/dev/null ||
    /usr/bin/plutil -replace chatGptSignIn -bool "$CHATGPT_SIGN_IN" "$file" || return 1
  "$NODE_BIN" "$CLIENT_JS_PATH" install "$file" "$1/routes.json" "$PROFILE_PATH"
}

verify_gateway_access() {
  local gateway="$1" key="$2" model="$3" tmp_dir="$4"
  approved_model "$model" || fail 'invalid Codex model'
  printf '{"model":"%s","input":"Reply with exactly CCGC_CODEX_READY and nothing else.","max_output_tokens":256,"store":false}\n' \
    "$model" >"$tmp_dir/probe-body.json"
  request_json POST "$gateway/v1/responses" "$key" "$tmp_dir/probe-body.json" "$tmp_dir/probe.json"
  "$NODE_BIN" "$CLIENT_JS_PATH" check-response "$tmp_dir/probe.json"
}

report_auth_mode() {
  if [ "$CHATGPT_SIGN_IN" = true ]; then
    printf 'Authentication: ChatGPT sign-in plus your gateway key; models still run through the gateway. Sign in to ChatGPT if Codex asks.\n'
  else
    printf 'Authentication: gateway key only (ChatGPT sign-in off; --chatgpt-sign-in turns it on).\n'
  fi
}

report_enrollment() {
  printf 'Codex enrollment complete for %s; personal key expires %s.\n' "$1" "$2"
  printf 'CLI and desktop use %s through the Azure gateway. Claude is unchanged.\n' "$DEFAULT_MODEL"
  report_auth_mode
  printf 'Start a new Codex conversation (reopen Codex desktop if it was running), or run: codex\n'
}

configure() {
  local gateway
  require_macos_tools
  require_claude_version
  preflight_enrollment_settings
  install_self
  TEMP_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/ccgc-codex.XXXXXX")"
  trap cleanup_temp EXIT
  refresh_profile "$TEMP_DIR"
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  /bin/cp "$PROFILE_PATH" "$TEMP_DIR/verified-profile.json"
  ensure_github_cli_login "$(json_value "$PROFILE_PATH" githubLogin)"
  verify_github_mcp "$gateway" "$(direct_profile_key)" "$TEMP_DIR"
  /usr/bin/plutil -replace githubMcpEnabled -bool true "$TEMP_DIR/verified-profile.json"
  install_enrollment_files "$TEMP_DIR"
  printf 'Codex configuration updated; Claude is unchanged.\n'
  report_auth_mode
}

doctor() {
  local gateway key
  require_macos_tools
  require_claude_version
  require_private_file "$CLIENT_JS_PATH" 'Codex runtime'
  TEMP_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/ccgc-codex.XXXXXX")"
  trap cleanup_temp EXIT
  refresh_profile "$TEMP_DIR"
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  key="$(direct_profile_key)"
  "$NODE_BIN" "$CLIENT_JS_PATH" verify "$PROFILE_PATH" "$TEMP_DIR/routes.json"
  verify_gateway_health "$gateway" "$TEMP_DIR/health.json"
  verify_gateway_access "$gateway" "$key" "$DEFAULT_MODEL" "$TEMP_DIR"
  verify_github_mcp "$gateway" "$key" "$TEMP_DIR"
  printf 'Codex configuration, Copilot Responses, and restricted GitHub MCP are healthy.\n'
}

codex_mcp() {
  require_private_file "$PROFILE_PATH" 'Codex profile'
  require_direct_profile
  NODE_BIN="$(json_value "$PROFILE_PATH" nodePath)"
  [[ "$NODE_BIN" = /* ]] && [ -x "$NODE_BIN" ] || fail 'configured Node.js is unavailable; rerun configure'
  require_private_file "$CLIENT_JS_PATH" 'Codex MCP runtime'
  exec "$NODE_BIN" "$CLIENT_JS_PATH" mcp "$PROFILE_PATH" "$@"
}

read_saved_auth_mode() {
  # Ignore a profile that another user could have written.
  [ -f "$PROFILE_PATH" ] && (require_private_file "$PROFILE_PATH" 'Codex profile') 2>/dev/null || return 0
  json_raw "$PROFILE_PATH" chatGptSignIn || true
}

# A flag wins, then the saved choice, so enrollment (including key renewal) and configure keep the mode.
select_auth_mode() {
  local command="$1" override="$2" saved
  case "$DEFAULT_CHATGPT_SIGN_IN" in
    true|false) ;;
    *) fail 'invalid built-in Codex authentication mode' ;;
  esac
  if [ -n "$override" ]; then
    CHATGPT_SIGN_IN="$override"
    return 0
  fi
  saved="$(read_saved_auth_mode)"
  case "$saved" in
    true|false) CHATGPT_SIGN_IN="$saved" ;;
    '') CHATGPT_SIGN_IN="$DEFAULT_CHATGPT_SIGN_IN" ;;
    *)
      # Enrollment repairs a damaged profile, so it falls back to the default instead of failing.
      [ "$command" = enroll ] ||
        fail 'invalid authentication mode in the Codex profile; rerun configure with an explicit mode'
      CHATGPT_SIGN_IN="$DEFAULT_CHATGPT_SIGN_IN"
      ;;
  esac
}

assert_codex_target() {
  require_private_file "$PROFILE_PATH" 'Codex profile'
  [ "$(json_value "$PROFILE_PATH" gateway)" = "$1" ] &&
    [ "$(json_value "$PROFILE_PATH" liteLLMUserId)" = "$2" ] ||
    fail 'Codex configuration targets a different gateway or employee; start a new session after configure'
}

codex_token_for() (
  # Bash 3.2 drops function locals before an EXIT trap on failure.
  profile_snapshot=''
  require_private_file "$PROFILE_PATH" 'Codex profile'
  profile_snapshot="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/ccgc-codex-profile.XXXXXX")" ||
    fail 'could not create a private Codex profile snapshot'
  trap '/bin/rm -f "$profile_snapshot"' EXIT
  /bin/cp "$PROFILE_PATH" "$profile_snapshot" || fail 'could not snapshot the Codex profile'
  PROFILE_PATH="$profile_snapshot"
  assert_codex_target "$1" "$2"
  token
)

codex_main() {
  local command="${1:-enroll}" arg argument_count=0
  local auth_mode_override=''
  local args=()
  if [ "$#" -gt 0 ]; then
    case "$1" in --*) command=enroll ;; *) shift ;; esac
  fi
  # main accepts setup as an alias; enrollment-only options and mode handling must see enroll.
  if [ "$command" = setup ]; then command=enroll; fi
  for arg in "$@"; do
    case "$arg" in
      --key-stdin) [ "$command" = enroll ] || fail '--key-stdin is only for enrollment'; KEY_STDIN=1 ;;
      --confirm-config) CONFIRM_CONFIG=1 ;;
      --chatgpt-sign-in|--no-chatgpt-sign-in)
        [ "$command" = enroll ] || [ "$command" = configure ] ||
          fail 'authentication mode can only be selected during enrollment or configure'
        if [ "$arg" = --chatgpt-sign-in ]; then
          [ -z "$auth_mode_override" ] || [ "$auth_mode_override" = true ] || fail 'choose only one Codex authentication mode'
          auth_mode_override=true
        else
          [ -z "$auth_mode_override" ] || [ "$auth_mode_override" = false ] || fail 'choose only one Codex authentication mode'
          auth_mode_override=false
        fi
        ;;
      *) args[$argument_count]="$arg"; argument_count=$(( argument_count + 1 )) ;;
    esac
  done
  case "$command" in
    enroll|configure) select_auth_mode "$command" "$auth_mode_override" ;;
  esac
  if [ -f "$PROFILE_PATH" ] && [ "$command" != enroll ]; then
    require_private_file "$PROFILE_PATH" 'Codex profile'
    DEFAULT_MODEL="$(json_value "$PROFILE_PATH" defaultModel)"
    approved_model "$DEFAULT_MODEL" || fail 'invalid default model in the Codex profile'
  fi
  case "$command" in
    token-for|mcp-for)
      [ "$argument_count" -eq 2 ] || fail 'bound helpers require the configured gateway and employee ID'
      if [ "$command" = token-for ]; then
        codex_token_for "${args[0]}" "${args[1]}"
      else
        assert_codex_target "${args[0]}" "${args[1]}"
        # The runtime repeats the check against the profile it actually reads.
        codex_mcp "${args[0]}" "${args[1]}"
      fi
      ;;
    mcp) [ "$argument_count" -eq 0 ] || fail 'mcp takes no options'; codex_mcp ;;
    mcp-headers)
      [ "$argument_count" -eq 3 ] || fail 'mcp-headers requires the original gateway, employee ID, and GitHub login'
      export CLAUDE_CODE_MCP_SERVER_URL="${args[0]}/github/mcp"
      export CLAUDE_CODE_MCP_SERVER_NAME=github
      mcp_headers "${args[0]}" "${args[1]}" "${args[2]}"
      ;;
    *) main "$command" "${args[@]+"${args[@]}"}" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then codex_main "$@"; fi
