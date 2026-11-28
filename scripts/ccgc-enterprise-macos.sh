#!/bin/bash

set -euo pipefail
umask 077

# Empty in the repository; scripts/build-installer.mjs builds each deployment's setup file with its LiteLLM URL.
DEFAULT_GATEWAY=''
MINIMUM_CLAUDE_VERSION='2.1.296'
INSTALL_PATH="$HOME/.local/share/ccgc/enterprise/ccgc-enterprise-macos.sh"
PROFILE_PATH="$HOME/.local/share/ccgc/enterprise/profile.json"
SETTINGS_PATH="$HOME/.claude/settings.json"
CLAUDE_STATE_PATH="$HOME/.claude.json"
GH_INSTALL_PATH="$HOME/.local/share/ccgc/enterprise/bin/gh"
GH_VERSION='2.103.3'
DESKTOP_PATH="$HOME/.local/share/ccgc/enterprise/desktop-gateway.json"
DESKTOP_DATA_PATH="$HOME/Library/Application Support/Claude-3p"
DESKTOP_ACTIVE_PATH=''
# Credentials, provider switches, and model overrides that bypass or break enterprise routing.
CONFLICTING_ENV_KEYS='ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_MODEL ANTHROPIC_SMALL_FAST_MODEL ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY'
MANAGED_ENV_KEYS='ANTHROPIC_BASE_URL ANTHROPIC_DEFAULT_MODEL CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY CLAUDE_CODE_API_KEY_HELPER_TTL_MS CLAUDE_CODE_AUTO_MODE_SERVER ANTHROPIC_CUSTOM_HEADERS CLAUDE_CODE_SUBPROCESS_ENV_SCRUB'
# Anthropic routing (hybrid mode): Authorization carries the employee's own claude.ai
# sign-in, so the personal LiteLLM key travels in this header instead of apiKeyHelper.
ANTHROPIC_ROUTE_PREFIX='ccgc-anthropic/'
HYBRID_HEADER_PATTERN='^x-litellm-api-key: Bearer sk-[A-Za-z0-9._-]{16,}$'
ANTHROPIC_ROUTING=0
TEMP_DIR=''
FRESH_START_APPROVED=0
SETTINGS_RESET=0
DESKTOP_RESET=0
SETTINGS_BACKUP_PATH=''
DESKTOP_BACKUP_PATH=''
DETECTED_CLAUDE_VERSION=''

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup_temp() {
  if [ -z "$TEMP_DIR" ]; then
    return 0
  fi
  /bin/rm -f \
    "$TEMP_DIR/body.json" \
    "$TEMP_DIR/disconnect.json" \
    "$TEMP_DIR/health.json" \
    "$TEMP_DIR/info.json" \
    "$TEMP_DIR/key-info.json" \
    "$TEMP_DIR/connections.json" \
    "$TEMP_DIR/routes.json" \
    "$TEMP_DIR/verified-profile.json" \
    "$TEMP_DIR/desktop.json" \
    "$TEMP_DIR/desktop-active.json" \
    "$TEMP_DIR/desktop-meta.json" \
    "$TEMP_DIR/desktop-preferences.json" \
    "$TEMP_DIR/previous-0.json" \
    "$TEMP_DIR/previous-1.json" \
    "$TEMP_DIR/previous-2.json" \
    "$TEMP_DIR/previous-3.json" \
    "$TEMP_DIR/previous-4.json" \
    "$TEMP_DIR/previous-5.json" \
    "$TEMP_DIR/previous-6.json" \
    "$TEMP_DIR/mcp-state.json" \
    "$TEMP_DIR/mcp-probe.json" \
    "$TEMP_DIR/mcp-body.json" \
    "$TEMP_DIR/models.json" \
    "$TEMP_DIR/probe.json" \
    "$TEMP_DIR/probe-body.json" \
    "$TEMP_DIR/profile.json" \
    "$TEMP_DIR/response.json" \
    "$TEMP_DIR/settings.json"
  /bin/rmdir "$TEMP_DIR" 2>/dev/null || true
  TEMP_DIR=''
  return 0
}

usage() {
  cat <<'EOF'
CCGC enterprise macOS enrollment

Usage:
  bash ccgc-enterprise-macos.sh
  bash ccgc-enterprise-macos.sh enroll [--gateway HTTPS_URL] [--no-browser] [--anthropic-routing]
  bash ccgc-enterprise-macos.sh mcp-headers
  bash ccgc-enterprise-macos.sh token
  bash ccgc-enterprise-macos.sh models
  bash ccgc-enterprise-macos.sh configure
  bash ccgc-enterprise-macos.sh doctor

Running without arguments starts enrollment and asks for your personal LiteLLM
key from your administrator (input is hidden). The setup file from your
administrator has your organization's LiteLLM gateway built in; a copy without
one needs enroll --gateway HTTPS_URL. GitHub opens automatically in your
browser; enter the displayed device code and approve with your Copilot account.
No repository checkout, Node.js, npm, or LiteLLM login is needed.
Claude Code must already be installed.
The enrollment command verifies the LiteLLM user and connection, stores the
90-day personal LiteLLM key in macOS Keychain, and configures the Claude Code CLI.
Enrollment also configures installed Claude Desktop's local Gateway profile and
retains a secret-free desktop-gateway.json. When Claude Code settings or Desktop
gateway profiles from another setup exist, enrollment asks once, backs them up
privately, and starts from a clean enterprise configuration. configure does the
same only for conflicting routing and keeps later personal settings. This script
does not disable Gatekeeper, remove quarantine attributes, or change MDM policy.
Existing employees do not repeat enrollment for routine service, model, script,
or Claude Code updates. Run doctor first; use models or configure when needed.
Enroll again only with a new personal key from Enterprise IT for credential,
identity, workstation, or explicitly announced migration recovery.
The doctor command checks local configuration, gateway health, model discovery,
and a real bounded inference request without printing credentials.
Every enrollment includes read-only GitHub MCP web search through LiteLLM.
Setup reuses GitHub CLI (gh), or installs a verified official copy for this user
if missing. A matching gh login is reused; otherwise setup opens GitHub CLI's
browser login. This is separate from the Copilot device flow. If interrupted,
rerun the same setup file: installed tools and completed logins are reused.
Setup finishes only after both inference and MCP verification pass. No GitHub
token is saved in Claude JSON files. Existing keys need IT to grant MCP access
before setup can finish; configure includes MCP without a separate option.

Anthropic routing is off unless Enterprise IT turns it on for you. With it,
enroll --anthropic-routing keeps GitHub Copilot for normal requests and lets
LiteLLM send web search, and models named ccgc-anthropic/<model>, to Anthropic
on your own Claude subscription. Sign in first with 'claude auth login'; this
script never signs in for you. In this mode the personal LiteLLM key is also
saved in the private (0600) Claude Code settings file as a request header,
because Claude Code sends your Claude sign-in instead of the credential helper.
Claude Desktop has no Claude sign-in, so it keeps the GitHub Copilot setup and
lists only the GitHub Copilot models. Run enroll again without the
option to switch back; configure and doctor keep the mode you enrolled with.
EOF
}

require_macos_tools() {
  [ "$(uname -s)" = 'Darwin' ] || fail 'this script supports macOS only'
  for tool in /usr/bin/curl /usr/bin/open /usr/bin/plutil /usr/bin/security /usr/bin/shasum; do
    [ -x "$tool" ] || fail "required macOS tool is unavailable: $tool"
  done
}

require_claude_version() {
  local output
  local version
  local current_major
  local current_minor
  local current_patch
  local minimum_major
  local minimum_minor
  local minimum_patch
  command -v claude >/dev/null 2>&1 ||
    fail "Claude Code $MINIMUM_CLAUDE_VERSION or newer is required; install it before enrollment"
  output="$(claude --version 2>/dev/null)" ||
    fail 'could not determine the installed Claude Code version'
  if [[ "$output" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    version="${BASH_REMATCH[1]}"
  else
    fail 'could not parse the installed Claude Code version'
  fi
  IFS='.' read -r current_major current_minor current_patch <<<"$version"
  IFS='.' read -r minimum_major minimum_minor minimum_patch <<<"$MINIMUM_CLAUDE_VERSION"
  if [ "$current_major" -lt "$minimum_major" ] ||
    { [ "$current_major" -eq "$minimum_major" ] && [ "$current_minor" -lt "$minimum_minor" ]; } ||
    { [ "$current_major" -eq "$minimum_major" ] && [ "$current_minor" -eq "$minimum_minor" ] &&
      [ "$current_patch" -lt "$minimum_patch" ]; }; then
    fail "Claude Code $MINIMUM_CLAUDE_VERSION or newer is required (found $version); run 'claude install $MINIMUM_CLAUDE_VERSION'"
  fi
  DETECTED_CLAUDE_VERSION="$version"
}

claude_desktop_version() {
  local app='/Applications/Claude.app'
  local info="$app/Contents/Info.plist"
  local bundle_id
  local version

  [ -d "$app" ] || return 1
  [ -f "$info" ] || fail 'Claude Desktop has an invalid application bundle'
  bundle_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$info" 2>/dev/null)" ||
    fail 'could not identify the installed Claude Desktop application'
  [ "$bundle_id" = 'com.anthropic.claudefordesktop' ] ||
    fail 'the installed Claude Desktop application is not the official Anthropic build'
  version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$info" 2>/dev/null)" ||
    fail 'could not determine the installed Claude Desktop version'
  [[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]] ||
    fail 'could not parse the installed Claude Desktop version'
  printf '%s' "$version"
}

json_raw() {
  /usr/bin/plutil -extract "$2" raw -o - "$1" 2>/dev/null
}

json_value() {
  local value
  value="$(json_raw "$1" "$2")" || fail "gateway response is missing $2"
  printf '%s' "$value"
}

json_array() {
  /usr/bin/plutil -extract "$2" json -o - "$1" 2>/dev/null
}

valid_json() {
  /usr/bin/plutil -convert json -o /dev/null "$1" >/dev/null 2>&1
}

sha256() {
  /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}

litellm_key_id() {
  printf 'enterprise-verified-key\n%s\n%s\n%s' "$1" "$2" "$3" | sha256
}

keychain_get() {
  /usr/bin/security find-generic-password -a owner -s "$1" -w 2>/dev/null
}

keychain_set() {
  printf 'add-generic-password -U -a owner -s %s -w %s\n' "$1" "$2" |
    /usr/bin/security -i >/dev/null
  [ "$(keychain_get "$1")" = "$2" ] || fail 'macOS Keychain did not persist the credential'
}

keychain_delete() {
  /usr/bin/security delete-generic-password -a owner -s "$1" >/dev/null 2>&1 || true
}

write_body() {
  printf '%s\n' "$2" >"$1"
}

file_stat() {
  local bsd_format="$1"
  local gnu_format="$2"
  local path="$3"
  if /usr/bin/stat --version >/dev/null 2>&1; then
    /usr/bin/stat -c "$gnu_format" "$path" 2>/dev/null
  else
    /usr/bin/stat -f "$bsd_format" "$path" 2>/dev/null
  fi
}

request_json_status() {
  local method="$1"
  local url="$2"
  local bearer="$3"
  local body_file="$4"
  local output_file="$5"
  local timeout="${6:-30}"
  local code
  local curl_args=(
    --silent
    --show-error
    --proto '=https'
    --connect-timeout 10
    --max-filesize 1048576
    --max-time "$timeout"
    --request "$method"
    --url "$url"
    --header 'Accept: application/json'
    --output "$output_file"
    --write-out '%{http_code}'
  )

  if [ -n "$body_file" ]; then
    curl_args+=(--header 'Content-Type: application/json' --data-binary "@$body_file")
  fi

  if [ -n "$bearer" ]; then
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$bearer" |
      /usr/bin/curl "${curl_args[@]}" --config -)"
  else
    code="$(/usr/bin/curl "${curl_args[@]}")"
  fi
  printf '%s' "$code"
}

request_json() {
  local method="$1"
  local url="$2"
  local bearer="$3"
  local body_file="$4"
  local output_file="$5"
  local timeout="${6:-30}"
  local code

  code="$(request_json_status "$method" "$url" "$bearer" "$body_file" "$output_file" "$timeout")"
  case "$code" in
    2??) ;;
    *) fail_http "$code" "$output_file" ;;
  esac
  valid_json "$output_file" ||
    fail 'enterprise gateway returned invalid JSON'
}

fail_http() {
  local message
  if valid_json "$2"; then
    message="$(json_raw "$2" error.message 2>/dev/null || true)"
    [ -z "$message" ] || fail "enterprise gateway returned HTTP $1: $message"
  fi
  fail "enterprise gateway returned HTTP $1"
}

request_personal_key_info() {
  local code
  local error_type=''
  code="$(request_json_status GET "$1/key/info" "$2" '' "$3")"
  case "$code" in
    2??)
      valid_json "$3" || fail 'enterprise gateway returned invalid JSON'
      return
      ;;
    401|403)
      ! valid_json "$3" || error_type="$(json_raw "$3" error.type 2>/dev/null || true)"
      [ "$error_type" != 'expired_key' ] ||
        fail 'the supplied LiteLLM key has expired; ask your administrator for a new key'
      fail 'the supplied LiteLLM key was rejected (revoked, blocked, or mistyped); ask your administrator for a new key'
      ;;
    404) fail 'the supplied key is not a personal employee key; use the key from your enrollment workflow, never the administrator key' ;;
    *) fail_http "$code" "$3" ;;
  esac
}

validate_gateway() {
  [[ "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] ||
    fail 'gateway must be an HTTPS origin without credentials, path, query, or fragment'
}

validate_litellm_key() {
  [[ "$1" =~ ^sk-[A-Za-z0-9._-]{16,}$ ]] && [ "${#1}" -le 515 ] ||
    fail 'the supplied LiteLLM key is invalid'
}

validate_github_login() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]] ||
    fail 'gateway returned an invalid GitHub login'
}

lowercase() {
  /usr/bin/tr '[:upper:]' '[:lower:]'
}

require_safe_settings_file() {
  [ ! -L "$SETTINGS_PATH" ] ||
    fail 'existing Claude settings must not be a symlink'
  [ -e "$SETTINGS_PATH" ] || return 0
  [ -f "$SETTINGS_PATH" ] ||
    fail 'existing Claude settings must be a regular file'
  [ "$(file_stat '%u' '%u' "$SETTINGS_PATH")" = "$(/usr/bin/id -u)" ] ||
    fail 'existing Claude settings must be owned by the current user'
}

require_no_conflicting_shell_env() {
  local gateway="$1"
  local key
  for key in $CONFLICTING_ENV_KEYS; do
    [ -z "$(printenv "$key" 2>/dev/null || true)" ] ||
      fail "shell environment setting $key conflicts with the enterprise gateway; run 'unset $key' and retry"
  done
  if [ -n "${ANTHROPIC_BASE_URL-}" ] && [ "$ANTHROPIC_BASE_URL" != "$gateway" ]; then
    fail "shell environment setting ANTHROPIC_BASE_URL conflicts with the enterprise gateway; run 'unset ANTHROPIC_BASE_URL' and retry"
  fi
}

json_is_empty_object() {
  [ "$(/usr/bin/plutil -convert json -o - "$1" 2>/dev/null)" = '{}' ]
}

json_absent_or_null() {
  local type
  type="$(/usr/bin/plutil -type "$2" "$1" 2>/dev/null)" || return 0
  [ "$type" = '(any)' ]
}

profile_anthropic_routing() {
  [ -f "$PROFILE_PATH" ] && [ ! -L "$PROFILE_PATH" ] &&
    [ "$(json_raw "$PROFILE_PATH" anthropicRouting 2>/dev/null || true)" = true ]
}

# Hybrid mode relies on Claude Code's own claude.ai sign-in. The override hides this
# setup's credential helper so the check sees the real sign-in. It never signs in.
require_claude_ai_login() {
  local status
  local logged_in
  local method
  status="$(claude --settings '{"apiKeyHelper":""}' auth status --json 2>/dev/null || true)"
  logged_in="$(printf '%s' "$status" | /usr/bin/plutil -extract loggedIn raw -o - - 2>/dev/null)" &&
    method="$(printf '%s' "$status" | /usr/bin/plutil -extract authMethod raw -o - - 2>/dev/null)" ||
    fail 'could not check the Claude Code sign-in; update Claude Code and retry'
  [ "$logged_in" = true ] && [ "$method" = 'claude.ai' ] ||
    fail "Anthropic routing needs Claude Code signed in to your own Claude subscription; run 'claude auth login', then rerun setup with --anthropic-routing"
}

# Backups keep personal settings, not this setup's copy of the personal key. Runs
# before the new profile is installed, so the profile still shows who wrote the header.
remove_hybrid_header() {
  local value
  profile_anthropic_routing || return 0
  value="$(json_raw "$1" env.ANTHROPIC_CUSTOM_HEADERS)" || return 0
  [[ "$value" =~ $HYBRID_HEADER_PATTERN ]] || return 0
  /usr/bin/plutil -remove env.ANTHROPIC_CUSTOM_HEADERS "$1" >/dev/null 2>&1
}

# Writes the key with shell built-ins so it never appears in a process argument list.
set_hybrid_header() {
  local output="$1"
  local api_key="$2"
  local placeholder='ccgc-personal-key-placeholder'
  local content
  validate_litellm_key "$api_key"
  plist_set_string "$output" env.ANTHROPIC_CUSTOM_HEADERS "x-litellm-api-key: Bearer $placeholder"
  /usr/bin/plutil -convert json "$output"
  content="$(<"$output")"
  [ "${content//"$placeholder"/}" = "${content/"$placeholder"/}" ] &&
    [ "${content/"$placeholder"/}" != "$content" ] ||
    fail 'could not prepare the Claude Code request header'
  printf '%s\n' "${content/"$placeholder"/$api_key}" >"$output"
}

# Succeeds when Claude Code settings must be backed up and recreated. Both modes
# reset another gateway, credential helper, or any environment variable this
# script did not write. Enrollment (full) also resets every other leftover;
# configure (routing) keeps later user preferences such as plugins and hooks.
settings_need_reset() {
  local gateway="$1"
  local mode="$2"
  local probe
  local key
  local desired
  local existing
  local foreign=1
  [ -f "$SETTINGS_PATH" ] && [ ! -L "$SETTINGS_PATH" ] || return 1
  valid_json "$SETTINGS_PATH" || return 0
  case "$(/usr/bin/plutil -convert json -o - "$SETTINGS_PATH" 2>/dev/null)" in
    '{'*) ;;
    *) return 0 ;;
  esac
  for key in env permissions; do
    existing="$(/usr/bin/plutil -type "$key" "$SETTINGS_PATH" 2>/dev/null || true)"
    [ -z "$existing" ] || [ "$existing" = dictionary ] || return 0
  done
  existing="$(json_raw "$SETTINGS_PATH" apiKeyHelper || true)"
  [ -z "$existing" ] || [ "$existing" = "$(installed_helper)" ] || return 0
  # Only this setup's own hybrid header is managed; any other value came from another setup.
  existing="$(json_raw "$SETTINGS_PATH" env.ANTHROPIC_CUSTOM_HEADERS || true)"
  if [ -n "$existing" ]; then
    [[ "$existing" =~ $HYBRID_HEADER_PATTERN ]] && profile_anthropic_routing || return 0
  fi
  while IFS='=' read -r key desired; do
    existing="$(json_raw "$SETTINGS_PATH" "env.$key" || true)"
    [ -z "$existing" ] || [ "$existing" = "$desired" ] || return 0
  done <<EOF
ANTHROPIC_BASE_URL=$gateway
CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
CLAUDE_CODE_API_KEY_HELPER_TTL_MS=60000
CLAUDE_CODE_AUTO_MODE_SERVER=0
CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1
EOF
  probe="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/ccgc-settings.XXXXXX")" || return 0
  if /usr/bin/plutil -convert json -o "$probe" "$SETTINGS_PATH" >/dev/null 2>&1; then
    for key in $MANAGED_ENV_KEYS; do
      /usr/bin/plutil -remove "env.$key" "$probe" >/dev/null 2>&1 || true
    done
    existing="$(/usr/bin/plutil -extract env json -o - "$probe" 2>/dev/null || printf '{}')"
    if [ "$existing" != '{}' ]; then
      foreign=0
    elif [ "$mode" = full ]; then
      for key in env model apiKeyHelper permissions.defaultMode; do
        /usr/bin/plutil -remove "$key" "$probe" >/dev/null 2>&1 || true
      done
      if [ "$(/usr/bin/plutil -extract permissions json -o - "$probe" 2>/dev/null)" = '{}' ]; then
        /usr/bin/plutil -remove permissions "$probe" >/dev/null 2>&1 || true
      fi
      json_is_empty_object "$probe" || foreign=0
    fi
  else
    foreign=0
  fi
  /bin/rm -f "$probe"
  return "$foreign"
}

# Succeeds when Claude Desktop's saved gateway profiles must be backed up and
# recreated. Full mode resets any difference from the clean enterprise profile
# or any other saved profile; routing mode resets only conflicting routing in
# the active profile. Invalid or unsafe state is left to the strict checks.
desktop_needs_reset() {
  local desired="$1"
  local mode="$2"
  local library="$DESKTOP_DATA_PATH/configLibrary"
  local active
  local id
  local key
  local existing
  local path
  desktop_installed || return 1
  [ -f "$library/_meta.json" ] && [ ! -L "$library/_meta.json" ] && valid_json "$library/_meta.json" || return 1
  [ -z "$(json_raw "$library/_meta.json" hybridPointer || true)" ] || return 1
  id="$(json_raw "$library/_meta.json" appliedId || true)"
  [[ "$id" =~ ^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ ]] || return 1
  active="$library/$id.json"
  [ -f "$active" ] && [ ! -L "$active" ] && valid_json "$active" || return 1
  case "$(/usr/bin/plutil -convert json -o - "$active" 2>/dev/null)" in
    '{'*) ;;
    *) return 0 ;;
  esac
  if [ "$mode" = routing ]; then
    for key in inferenceGatewayApiKey inferenceGatewayOidc inferenceCustomHeaders; do
      ! /usr/bin/plutil -type "$key" "$active" >/dev/null 2>&1 || return 0
    done
    for key in inferenceProvider inferenceGatewayBaseUrl inferenceGatewayAuthScheme \
      inferenceCredentialKind inferenceCredentialHelper; do
      existing="$(json_raw "$active" "$key" || true)"
      [ -z "$existing" ] || [ "$existing" = "$(json_value "$desired" "$key")" ] || return 0
    done
    if /usr/bin/plutil -type inferenceCredentialHelperArgs "$active" >/dev/null 2>&1; then
      [ "$(json_array "$active" inferenceCredentialHelperArgs)" = \
        "$(json_array "$desired" inferenceCredentialHelperArgs)" ] || return 0
    fi
    return 1
  fi
  for path in "$library"/*.json; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    [ "$path" != "$library/_meta.json" ] && [ "$path" != "$active" ] || continue
    # Desktop creates an empty Default profile itself; any saved settings are old configuration.
    json_is_empty_object "$path" || return 0
  done
  ! json_is_empty_object "$active" || return 1
  [ "$(desktop_profile_xml "$active")" = "$(desktop_profile_xml "$desired")" ] && return 1
  return 0
}

# The model list is always rewritten from the verified profile, so it is not
# configuration from another setup.
desktop_profile_xml() {
  local copy
  copy="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/ccgc-desktop-compare.XXXXXX")" ||
    fail 'could not create a private temporary file'
  /bin/cp "$1" "$copy"
  /usr/bin/plutil -remove inferenceModels "$copy" >/dev/null 2>&1 || true
  /usr/bin/plutil -convert xml1 -o - "$copy" 2>/dev/null || true
  /bin/rm -f "$copy"
}

confirm_fresh_start() {
  local context="$1"
  local settings_reset="$2"
  local desktop_reset="$3"
  local choice
  [ "$FRESH_START_APPROVED" -eq 0 ] || return 0
  [ "$settings_reset" -eq 1 ] || [ "$desktop_reset" -eq 1 ] || return 0

  printf 'Existing Claude configuration from another setup was found:\n' >&2
  [ "$settings_reset" -eq 0 ] || printf '  - Claude Code settings (%s)\n' "$SETTINGS_PATH" >&2
  [ "$desktop_reset" -eq 0 ] || printf '  - Claude Desktop gateway profiles\n' >&2
  printf 'It will be backed up privately and replaced with a clean enterprise configuration;\n' >&2
  printf 'copy back any personal settings you still need from the backup afterwards.\n' >&2
  printf 'Claude conversations, ~/.claude.json (including MCP servers), and Desktop app preferences are not changed.\n' >&2
  if [ "$context" = enroll ]; then
    printf '\nChoose an action before the LiteLLM key is used:\n' >&2
    printf '  1. After gateway verification, back up this configuration and start from scratch.\n' >&2
    printf '  2. Cancel without using the LiteLLM key or changing Claude configuration.\n' >&2
  else
    printf '\nChoose an action:\n' >&2
    printf '  1. Back up this configuration and start from scratch.\n' >&2
    printf '  2. Cancel without changing Claude configuration.\n' >&2
  fi
  printf 'Enter 1 or 2: ' >&2
  if ! IFS= read -r choice; then
    printf '\n' >&2
    fail 'interactive confirmation is required to replace existing Claude configuration'
  fi
  [ -t 0 ] || printf '\n' >&2
  case "$choice" in
    1) FRESH_START_APPROVED=1 ;;
    2) fail 'setup cancelled; the LiteLLM key and Claude configuration were not changed' ;;
    *) fail 'invalid choice; the LiteLLM key and Claude configuration were not changed' ;;
  esac
}

reset_fresh_start_state() {
  FRESH_START_APPROVED=0
  SETTINGS_RESET=0
  DESKTOP_RESET=0
  SETTINGS_BACKUP_PATH=''
  DESKTOP_BACKUP_PATH=''
}

# Asks once, before any change, whether to back up and recreate configuration.
preflight_fresh_start() {
  local gateway="$1"
  local mode="$2"
  local context="$3"
  local desired
  local settings_reset=0
  local desktop_reset=0
  require_no_conflicting_shell_env "$gateway"
  require_safe_settings_file
  if settings_need_reset "$gateway" "$mode"; then settings_reset=1; fi
  desired="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/ccgc-desktop.XXXXXX")" ||
    fail 'could not create a private temporary file'
  prepare_desktop_config "$gateway" "$desired"
  if desktop_needs_reset "$desired" "$mode"; then desktop_reset=1; fi
  /bin/rm -f "$desired"
  confirm_fresh_start "$context" "$settings_reset" "$desktop_reset"
}

preflight_enrollment_settings() {
  preflight_fresh_start "$1" "${2:-full}" enroll
}

require_private_file() {
  local path="$1"
  local label="$2"
  [ -f "$path" ] && [ ! -L "$path" ] ||
    fail "$label must be a non-symlink regular file"
  [ "$(file_stat '%u' '%u' "$path")" = "$(/usr/bin/id -u)" ] ||
    fail "$label must be owned by the current user"
  [ "$(file_stat '%Lp' '%a' "$path")" = '600' ] ||
    fail "$label must have mode 0600"
}

prepare_private_directories() {
  local directory
  local mode
  for directory in "$HOME/.local" "$HOME/.local/share" "$HOME/.local/share/ccgc" \
    "$(dirname "$PROFILE_PATH")" "$(dirname "$SETTINGS_PATH")" "$(dirname "$GH_INSTALL_PATH")"; do
    [ ! -L "$directory" ] || fail 'configuration directories must not be symlinks'
    if [ ! -e "$directory" ]; then
      /bin/mkdir -m 700 "$directory"
    fi
    [ -d "$directory" ] && [ "$(file_stat '%u' '%u' "$directory")" = "$(/usr/bin/id -u)" ] ||
      fail 'configuration directories must be owned by the current user'
    mode="$(file_stat '%Lp' '%a' "$directory")"
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] && [ $(( 8#$mode & 0022 )) -eq 0 ] ||
      fail 'configuration directories must not be writable by other users'
  done
}

require_direct_profile() {
  [ "$(json_raw "$PROFILE_PATH" authMethod 2>/dev/null || true)" = 'litellmKey' ] &&
    [ "$(json_raw "$PROFILE_PATH" inferenceAuthentication 2>/dev/null || true)" = 'directKey' ] ||
    fail 'this enrollment is no longer supported; ask Enterprise IT for a new personal LiteLLM key and run enroll again'
}

direct_profile_key() {
  local key_id
  local user_id
  local gateway
  local api_key
  require_private_file "$PROFILE_PATH" 'enterprise profile'
  [ "$(json_value "$PROFILE_PATH" inferenceAuthentication)" = 'directKey' ] ||
    fail 'personal LiteLLM profile has an invalid authentication mode'
  key_id="$(json_value "$PROFILE_PATH" keychainId)"
  [[ "$key_id" =~ ^[a-f0-9]{64}$ ]] || fail 'personal LiteLLM profile has no verified Keychain identifier; run setup again'
  user_id="$(json_value "$PROFILE_PATH" liteLLMUserId)"
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  validate_gateway "$gateway"
  api_key="$(keychain_get "ccgc.remote.$key_id" || true)"
  validate_litellm_key "$api_key"
  [ "$(litellm_key_id "$gateway" "$user_id" "$api_key")" = "$key_id" ] ||
    fail 'Keychain credential does not match the verified profile'
  printf '%s' "$api_key"
}

prepare_litellm_profile() {
  local output="$1"
  local gateway="$2"
  local enrollment="$3"
  local api_key="$4"
  local user_id
  local login
  local credential
  local model
  local index=0

  user_id="$(json_value "$enrollment" litellmUserId | lowercase)"
  [[ "$user_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
    fail 'gateway returned an invalid LiteLLM user'
  login="$(json_value "$enrollment" githubLogin)"
  validate_github_login "$login"
  credential="$(json_value "$enrollment" litellmCredentialName)"
  [[ "$credential" =~ ^[A-Za-z0-9._-]{1,128}$ ]] ||
    fail 'gateway returned an invalid Copilot credential name'
  while model="$(json_raw "$enrollment" "models.$index" 2>/dev/null)"; do
    [[ "$model" =~ ^claude-[a-z0-9.-]+$ ]] || fail 'gateway returned an invalid model'
    index=$(( index + 1 ))
  done
  [ "$index" -gt 0 ] || fail 'gateway returned no approved Claude models'
  require_unexpired "$(json_raw "$enrollment" apiKeyExpiresAt 2>/dev/null || true)" \
    'the enrolled LiteLLM key has expired; ask your administrator for a new key and rerun setup'

  printf '{"authMethod":"litellmKey","inferenceAuthentication":"directKey"}\n' >"$output"
  /usr/bin/plutil -insert gateway -string "$gateway" "$output"
  /usr/bin/plutil -insert liteLLMUserId -string "$user_id" "$output"
  /usr/bin/plutil -insert githubLogin -string "$login" "$output"
  /usr/bin/plutil -insert copilotCredentialName -string "$credential" "$output"
  /usr/bin/plutil -insert keychainId -string "$(litellm_key_id "$gateway" "$user_id" "$api_key")" "$output"
  /usr/bin/plutil -insert models -json "$(json_array "$enrollment" models)" "$output"
  [ "$ANTHROPIC_ROUTING" -eq 0 ] || /usr/bin/plutil -insert anthropicRouting -bool true "$output"
  /usr/bin/plutil -convert json "$output"
}

verify_litellm_profile() {
  local gateway="$1"
  local api_key="$2"
  local expected="$3"
  local tmp_dir="$4"
  local output="$5"
  local user_id
  local login
  local credential
  local role
  local index=0
  local route_index
  local model
  local route
  local matches
  local count=0
  local connected=0
  local seen='|'

  user_id="$(json_value "$expected" liteLLMUserId)"
  login="$(json_value "$expected" githubLogin)"
  validate_github_login "$login"
  credential="$(json_value "$expected" copilotCredentialName)"
  request_personal_key_info "$gateway" "$api_key" "$tmp_dir/key-info.json"
  request_json GET "$gateway/user/info" "$api_key" '' "$tmp_dir/info.json"
  [ "$(json_value "$tmp_dir/key-info.json" info.user_id)" = "$user_id" ] &&
    [ "$(json_value "$tmp_dir/info.json" user_info.user_id)" = "$user_id" ] ||
    fail 'the personal key belongs to a different LiteLLM user than the enrollment'
  role="$(json_value "$tmp_dir/info.json" user_info.user_role)"
  [ "$role" = 'internal_user' ] || [ "$role" = 'internal_user_viewer' ] ||
    fail 'a shared administrator key cannot be used for employee enrollment'
  request_json GET "$gateway/credentials/user_connections" "$api_key" '' "$tmp_dir/connections.json"
  while json_array "$tmp_dir/connections.json" "connections.$index" >/dev/null 2>&1; do
    if [ "$(json_value "$tmp_dir/connections.json" "connections.$index.credential_name")" = "$credential" ]; then
      [ "$(json_value "$tmp_dir/connections.json" "connections.$index.provider")" = 'github_copilot' ] &&
        [ "$(json_value "$tmp_dir/connections.json" "connections.$index.connected")" = 'true' ] &&
        [ "$(json_value "$tmp_dir/connections.json" "connections.$index.github_login" | lowercase)" = "$(printf '%s' "$login" | lowercase)" ] ||
        fail 'the LiteLLM Copilot connection does not match the enrolled GitHub account'
      connected=$(( connected + 1 ))
    fi
    index=$(( index + 1 ))
  done
  [ "$connected" -eq 1 ] || fail 'the enrolled per-user GitHub connection is missing or ambiguous'

  request_json GET "$gateway/v1/model/info" "$api_key" '' "$tmp_dir/routes.json"
  request_json GET "$gateway/v1/models" "$api_key" '' "$tmp_dir/models.json"
  /bin/cp "$expected" "$output"
  /usr/bin/plutil -replace models -json '[]' "$output"
  index=0
  while json_array "$tmp_dir/models.json" "data.$index" >/dev/null 2>&1; do
    model="$(json_value "$tmp_dir/models.json" "data.$index.id")"
    index=$(( index + 1 ))
    [[ "$model" =~ ^claude-[a-z0-9.-]+$ ]] || continue
    case "$seen" in *"|$model|"*) continue ;; esac
    route_index=0
    matches=0
    while json_array "$tmp_dir/routes.json" "data.$route_index" >/dev/null 2>&1; do
      route="$(json_value "$tmp_dir/routes.json" "data.$route_index.model_name")"
      if [ "$route" = "$model" ]; then
        [ "$(json_value "$tmp_dir/routes.json" "data.$route_index.litellm_params.model")" = "github_copilot/$model" ] &&
          [ "$(json_value "$tmp_dir/routes.json" "data.$route_index.litellm_params.litellm_credential_name")" = "$credential" ] ||
          fail 'a Claude model has a conflicting provider or GitHub credential route'
        matches=$(( matches + 1 ))
      fi
      route_index=$(( route_index + 1 ))
    done
    [ "$matches" -gt 0 ] || fail 'a Claude model has no approved per-user GitHub Copilot route'
    /usr/bin/plutil -insert "models.$count" -string "$model" "$output"
    seen="${seen}${model}|"
    count=$(( count + 1 ))
  done
  [ "$count" -gt 0 ] || fail 'this personal key has no approved Claude models'
  /usr/bin/plutil -remove anthropicModels "$output" >/dev/null 2>&1 || true
  if [ "$(json_raw "$expected" anthropicRouting 2>/dev/null || true)" = true ]; then
    verify_anthropic_routes "$tmp_dir" "$output"
  fi
  /usr/bin/plutil -convert json "$output"
  /bin/chmod 0600 "$output"
}

# The client can only see what LiteLLM reports: each ccgc-anthropic/ route must go to
# Anthropic's own API with no stored credential, so only the employee's sign-in is used.
verify_anthropic_routes() {
  local tmp_dir="$1"
  local output="$2"
  local index=0
  local route_index
  local model
  local model_id
  local params
  local matches
  local count=0
  local seen='|'
  /usr/bin/plutil -insert anthropicModels -json '[]' "$output"
  while json_array "$tmp_dir/models.json" "data.$index" >/dev/null 2>&1; do
    model="$(json_value "$tmp_dir/models.json" "data.$index.id")"
    index=$(( index + 1 ))
    if ! [[ "$model" =~ ^ccgc-anthropic/claude-[a-z0-9.-]+$ ]]; then
      # Every request carries the claude.ai sign-in, and LiteLLM sends it to any route with
      # provider anthropic, so the key may reach only routes this script has checked.
      [[ "$model" =~ ^claude-[a-z0-9.-]+$ ]] ||
        fail 'this personal key can also use models this setup cannot check, which would receive your Claude sign-in; ask IT to check CCGC employee access'
      continue
    fi
    case "$seen" in *"|$model|"*) continue ;; esac
    route_index=0
    matches=0
    while json_array "$tmp_dir/routes.json" "data.$route_index" >/dev/null 2>&1; do
      if [ "$(json_value "$tmp_dir/routes.json" "data.$route_index.model_name")" = "$model" ]; then
        params="data.$route_index.litellm_params"
        model_id="${model#"$ANTHROPIC_ROUTE_PREFIX"}"
        [ "$(json_raw "$tmp_dir/routes.json" "$params.model" || true)" = "anthropic/${model_id//./-}" ] &&
          [ "$(json_raw "$tmp_dir/routes.json" "$params.custom_llm_provider" || true)" = anthropic ] &&
          json_absent_or_null "$tmp_dir/routes.json" "$params.api_base" &&
          json_absent_or_null "$tmp_dir/routes.json" "$params.api_key" &&
          json_absent_or_null "$tmp_dir/routes.json" "$params.litellm_credential_name" ||
          fail 'an Anthropic route does not go straight to Anthropic with your own sign-in; ask IT to check the gateway'
        matches=$(( matches + 1 ))
      fi
      route_index=$(( route_index + 1 ))
    done
    [ "$matches" -gt 0 ] || fail 'an Anthropic model has no route; ask IT to check the gateway'
    /usr/bin/plutil -insert "anthropicModels.$count" -string "$model" "$output"
    seen="${seen}${model}|"
    count=$(( count + 1 ))
  done
  [ "$count" -gt 0 ] || fail_no_anthropic_routes
}

fail_no_anthropic_routes() {
  fail 'this personal key has no Anthropic routes; ask IT to enroll you with anthropic_routing, or enroll again without --anthropic-routing'
}

# Claude Desktop has no claude.ai sign-in, so it must not list ccgc-anthropic/*
# routes. A non-empty inferenceModels list replaces Desktop's discovered picker.
# Without labelOverride Desktop would relabel each ID (claude-opus-5.5 as
# "Opus 5.5"), so the picker keeps the exact gateway model names.
desktop_models_json() {
  local profile="$1"
  local index=0
  local model
  local list='['
  while model="$(json_raw "$profile" "models.$index")"; do
    index=$(( index + 1 ))
    [[ "$model" =~ ^claude-[a-z0-9.-]+$ ]] || continue
    [ "$list" = '[' ] || list="${list},"
    list="${list}{\"name\":\"${model}\",\"labelOverride\":\"${model}\"}"
  done
  [ "$list" != '[' ] || fail 'enterprise profile has no GitHub Copilot models for Claude Desktop'
  printf '%s]' "$list"
}

prepare_desktop_config() {
  local gateway="$1"
  local output="$2"
  local profile="${3-}"
  printf '{"inferenceProvider":"gateway","inferenceGatewayAuthScheme":"bearer","inferenceCredentialKind":"helper-script","modelDiscoveryEnabled":true}\n' >"$output"
  /usr/bin/plutil -insert inferenceGatewayBaseUrl -string "$gateway" "$output"
  /usr/bin/plutil -insert inferenceCredentialHelper -string /bin/bash "$output"
  /usr/bin/plutil -insert inferenceCredentialHelperArgs -json '[]' "$output"
  /usr/bin/plutil -insert inferenceCredentialHelperArgs.0 -string "$INSTALL_PATH" "$output"
  /usr/bin/plutil -insert inferenceCredentialHelperArgs.1 -string token "$output"
  if [ -n "$profile" ]; then
    /usr/bin/plutil -insert inferenceModels -json "$(desktop_models_json "$profile")" "$output"
  fi
  /usr/bin/plutil -convert json "$output"
}

desktop_installed() {
  [ -d '/Applications/Claude.app' ]
}

require_local_desktop_policy() {
  local policy
  for policy in \
    '/Library/Managed Preferences/com.anthropic.claudefordesktop.plist' \
    "/Library/Managed Preferences/$(/usr/bin/id -un)/com.anthropic.claudefordesktop.plist"; do
    [ ! -e "$policy" ] && [ ! -L "$policy" ] ||
      fail 'Claude Desktop has managed policy; ask IT to configure its gateway, local policy will not be overridden'
  done
}

desktop_active_path() {
  local meta="$DESKTOP_DATA_PATH/configLibrary/_meta.json"
  local id
  [ -f "$meta" ] || fail 'Claude Desktop gateway is not configured; run configure'
  valid_json "$meta" || fail 'Claude Desktop config library is invalid'
  [ -z "$(json_raw "$meta" hybridPointer || true)" ] ||
    fail 'Claude Desktop uses remote configuration; ask IT to update it'
  id="$(json_value "$meta" appliedId)"
  [[ "$id" =~ ^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ ]] ||
    fail 'Claude Desktop active configuration ID is invalid'
  DESKTOP_ACTIVE_PATH="$DESKTOP_DATA_PATH/configLibrary/$id.json"
}

require_desktop_paths() {
  local path="$DESKTOP_DATA_PATH/configLibrary"
  while [ "$path" != "$HOME" ] && [ "$path" != '/' ]; do
    [ ! -L "$path" ] || fail 'Claude Desktop configuration directories must not be symlinks'
    if [ -e "$path" ]; then
      [ -d "$path" ] && [ "$(file_stat '%u' '%u' "$path")" = "$(/usr/bin/id -u)" ] ||
        fail 'Claude Desktop configuration directories must be owned by the current user'
      [ $(( 8#$(file_stat '%Lp' '%a' "$path") & 0022 )) -eq 0 ] ||
        fail 'Claude Desktop configuration directories must not be writable by other users'
    fi
    path="$(dirname "$path")"
  done
}

prepare_desktop_install() {
  local tmp_dir="$1"
  local mode="$2"
  local meta="$DESKTOP_DATA_PATH/configLibrary/_meta.json"
  local preferences="$DESKTOP_DATA_PATH/claude_desktop_config.json"
  local id key path
  local has_active_profile=0
  desktop_installed || return 0
  claude_desktop_version >/dev/null
  require_local_desktop_policy
  require_desktop_paths
  for path in "$meta" "$preferences"; do
    [ ! -L "$path" ] || fail 'Claude Desktop configuration must not be a symlink'
    if [ -e "$path" ]; then
      require_private_file "$path" 'Claude Desktop configuration'
      valid_json "$path" || fail 'Claude Desktop configuration is invalid JSON'
    fi
  done
  if [ -f "$meta" ]; then
    if [ "$(/usr/bin/plutil -convert json -o - "$meta" | /usr/bin/tr -d '[:space:]')" != '{"entries":[]}' ]; then
      has_active_profile=1
    fi
  fi
  if [ "$has_active_profile" -eq 1 ]; then
    desktop_active_path
    require_private_file "$DESKTOP_ACTIVE_PATH" 'Claude Desktop active configuration'
    valid_json "$DESKTOP_ACTIVE_PATH" || fail 'Claude Desktop active configuration is invalid JSON'
    for key in bootstrapUrl selfHostedUrl; do
      [ -z "$(json_raw "$DESKTOP_ACTIVE_PATH" "$key" || true)" ] ||
        fail 'Claude Desktop uses remote configuration; ask IT to update it'
    done
    if desktop_needs_reset "$tmp_dir/desktop.json" "$mode"; then
      confirm_fresh_start configure 0 1
      DESKTOP_RESET=1
    fi
  fi
  if [ "$has_active_profile" -eq 1 ] && [ "$DESKTOP_RESET" -eq 0 ]; then
    /bin/cp "$meta" "$tmp_dir/desktop-meta.json"
    /bin/cp "$DESKTOP_ACTIVE_PATH" "$tmp_dir/desktop-active.json"
    for key in inferenceModels inferenceCredentialHelperArgs modelDiscoveryEnabled inferenceProvider \
      inferenceGatewayBaseUrl inferenceGatewayAuthScheme inferenceCredentialKind inferenceCredentialHelper; do
      /usr/bin/plutil -remove "$key" "$tmp_dir/desktop-active.json" >/dev/null 2>&1 || true
    done
    # plutil cannot edit a bare {} file, so an emptied profile is replaced by the clean one.
    if json_is_empty_object "$tmp_dir/desktop-active.json"; then
      /bin/cp "$tmp_dir/desktop.json" "$tmp_dir/desktop-active.json"
    else
      for key in inferenceProvider inferenceGatewayBaseUrl inferenceGatewayAuthScheme \
        inferenceCredentialKind inferenceCredentialHelper; do
        /usr/bin/plutil -insert "$key" -string "$(json_value "$tmp_dir/desktop.json" "$key")" "$tmp_dir/desktop-active.json"
      done
      /usr/bin/plutil -insert inferenceCredentialHelperArgs -json \
        "$(json_array "$tmp_dir/desktop.json" inferenceCredentialHelperArgs)" "$tmp_dir/desktop-active.json"
      /usr/bin/plutil -insert modelDiscoveryEnabled -bool true "$tmp_dir/desktop-active.json"
      /usr/bin/plutil -insert inferenceModels -json \
        "$(json_array "$tmp_dir/desktop.json" inferenceModels)" "$tmp_dir/desktop-active.json"
    fi
  else
    id="$(/usr/bin/uuidgen | lowercase)"
    DESKTOP_ACTIVE_PATH="$DESKTOP_DATA_PATH/configLibrary/$id.json"
    printf '{"appliedId":"%s","entries":[{"id":"%s","name":"GitHub Copilot via LiteLLM"}]}\n' \
      "$id" "$id" >"$tmp_dir/desktop-meta.json"
    /bin/cp "$tmp_dir/desktop.json" "$tmp_dir/desktop-active.json"
  fi
  if [ -f "$preferences" ] && ! json_is_empty_object "$preferences"; then
    /bin/cp "$preferences" "$tmp_dir/desktop-preferences.json"
    plist_set_string "$tmp_dir/desktop-preferences.json" deploymentMode 3p
  else
    printf '{"deploymentMode":"3p"}\n' >"$tmp_dir/desktop-preferences.json"
  fi
  for path in desktop-active desktop-meta desktop-preferences; do
    /usr/bin/plutil -convert json "$tmp_dir/$path.json"
    /bin/chmod 0600 "$tmp_dir/$path.json"
  done
  /bin/mkdir -p "$DESKTOP_DATA_PATH/configLibrary"
}

verify_desktop_config() {
  local gateway="$1" key model
  local index=0
  desktop_installed || return 0
  require_local_desktop_policy
  require_desktop_paths
  require_private_file "$DESKTOP_DATA_PATH/configLibrary/_meta.json" 'Claude Desktop config library'
  desktop_active_path
  require_private_file "$DESKTOP_ACTIVE_PATH" 'Claude Desktop active configuration'
  [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceGatewayBaseUrl || true)" = "$gateway" ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceProvider || true)" = gateway ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceCredentialKind || true)" = helper-script ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceGatewayAuthScheme || true)" = bearer ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceCredentialHelper || true)" = /bin/bash ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceCredentialHelperArgs.0 || true)" = "$INSTALL_PATH" ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" inferenceCredentialHelperArgs.1 || true)" = token ] &&
    ! json_raw "$DESKTOP_ACTIVE_PATH" inferenceCredentialHelperArgs.2 >/dev/null 2>&1 &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" modelDiscoveryEnabled || true)" = true ] &&
    [ "$(json_raw "$DESKTOP_DATA_PATH/claude_desktop_config.json" deploymentMode || true)" = 3p ] ||
      fail 'Claude Desktop gateway or credential helper is outdated; run configure, then restart Desktop'
  for key in bootstrapUrl selfHostedUrl inferenceGatewayApiKey inferenceGatewayOidc inferenceCustomHeaders; do
    ! /usr/bin/plutil -type "$key" "$DESKTOP_ACTIVE_PATH" >/dev/null 2>&1 ||
      fail 'Claude Desktop has conflicting gateway configuration; run configure or contact IT'
  done
  while model="$(json_raw "$PROFILE_PATH" "models.$index")"; do
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" "inferenceModels.$index.name" || true)" = "$model" ] &&
    [ "$(json_raw "$DESKTOP_ACTIVE_PATH" "inferenceModels.$index.labelOverride" || true)" = "$model" ] ||
      fail 'Claude Desktop model list does not match the approved GitHub Copilot models; run configure, then restart Desktop'
    index=$(( index + 1 ))
  done
  [ "$index" -gt 0 ] && ! /usr/bin/plutil -type "inferenceModels.$index" "$DESKTOP_ACTIVE_PATH" >/dev/null 2>&1 ||
    fail 'Claude Desktop model list does not match the approved GitHub Copilot models; run configure, then restart Desktop'
}

backup_desktop_library() {
  local library="$DESKTOP_DATA_PATH/configLibrary"
  local path
  DESKTOP_BACKUP_PATH="$(/usr/bin/mktemp -d \
    "$DESKTOP_DATA_PATH/configLibrary.ccgc-backup.$(/bin/date -u '+%Y%m%dT%H%M%SZ').XXXXXX")" || return 1
  for path in "$library"/*; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    /bin/cp -p "$path" "$DESKTOP_BACKUP_PATH/" || return 1
  done
}

# Runs only after the clean profile is installed; leftovers are already backed up.
remove_old_desktop_profiles() {
  local library="$DESKTOP_DATA_PATH/configLibrary"
  local path
  for path in "$library"/*; do
    [ "$path" != "$library/_meta.json" ] && [ "$path" != "$DESKTOP_ACTIVE_PATH" ] || continue
    if [ -L "$path" ] || [ -f "$path" ]; then
      /bin/rm -f "$path" ||
        printf 'WARNING: could not remove old Claude Desktop profile %s\n' "$path" >&2
    fi
  done
}

report_backups() {
  if [ -n "$SETTINGS_BACKUP_PATH" ]; then
    printf 'Previous Claude Code settings backed up to %s\n' "$SETTINGS_BACKUP_PATH"
  fi
  if [ -n "$DESKTOP_BACKUP_PATH" ]; then
    printf 'Previous Claude Desktop gateway profiles backed up to %s\n' "$DESKTOP_BACKUP_PATH"
  fi
}

configuration_files_equal() {
  if [ "$2" = "$CLAUDE_STATE_PATH" ]; then
    # Claude's state can contain JSON null, which XML property lists cannot represent.
    /usr/bin/cmp -s "$1" "$2"
  else
    [ "$(/usr/bin/plutil -convert xml1 -o - "$1")" = "$(/usr/bin/plutil -convert xml1 -o - "$2")" ]
  fi
}

install_enrollment_files() {
  local tmp_dir="$1"
  local index
  local restore
  local sources=("$tmp_dir/verified-profile.json" "$tmp_dir/settings.json" "$tmp_dir/desktop.json")
  local targets=("$PROFILE_PATH" "$SETTINGS_PATH" "$DESKTOP_PATH")
  local existed=()
  local backup
  if [ -f "$tmp_dir/desktop-active.json" ]; then
    sources+=("$tmp_dir/desktop-active.json" "$tmp_dir/desktop-meta.json" "$tmp_dir/desktop-preferences.json")
    targets+=("$DESKTOP_ACTIVE_PATH" "$DESKTOP_DATA_PATH/configLibrary/_meta.json" "$DESKTOP_DATA_PATH/claude_desktop_config.json")
    if [ "$DESKTOP_RESET" -eq 1 ]; then
      backup_desktop_library || return 1
    fi
  fi

  if [ -f "$tmp_dir/mcp-state.json" ]; then
    sources+=("$tmp_dir/mcp-state.json")
    targets+=("$CLAUDE_STATE_PATH")
  fi

  for (( index=0; index<${#sources[@]}; index++ )); do
    [ ! -L "${targets[$index]}" ] || return 1
    existed[index]=0
    if [ -e "${targets[$index]}" ]; then
      [ -f "${targets[$index]}" ] &&
        [ "$(file_stat '%u' '%u' "${targets[$index]}")" = "$(/usr/bin/id -u)" ] || return 1
      /bin/cp "${targets[$index]}" "$tmp_dir/previous-$index.json" || return 1
      existed[index]=1
      if [ "$index" -eq 1 ] && { [ "$SETTINGS_RESET" -eq 1 ] ||
        { [ -f "$tmp_dir/mcp-state.json" ] && ! configuration_files_equal "${sources[$index]}" "${targets[$index]}"; }; }; then
        SETTINGS_BACKUP_PATH="$(/usr/bin/mktemp \
          "$SETTINGS_PATH.ccgc-backup.$(/bin/date -u '+%Y%m%dT%H%M%SZ').XXXXXX")" || return 1
        /bin/cp "${targets[$index]}" "$SETTINGS_BACKUP_PATH" &&
          /bin/chmod 0600 "$SETTINGS_BACKUP_PATH" || return 1
        remove_hybrid_header "$SETTINGS_BACKUP_PATH" || return 1
      elif { [ "${targets[$index]}" = "$CLAUDE_STATE_PATH" ] || [ "$index" -ge 3 ]; } && { [ "$DESKTOP_RESET" -eq 0 ] || [ "$index" -eq 5 ] || [ "${targets[$index]}" = "$CLAUDE_STATE_PATH" ]; } &&
        ! json_is_empty_object "${targets[$index]}" &&
        ! configuration_files_equal "${sources[$index]}" "${targets[$index]}"; then
        backup="$(/usr/bin/mktemp "${targets[$index]}.ccgc-backup.XXXXXX")" || return 1
        /bin/cp "${targets[$index]}" "$backup" && /bin/chmod 0600 "$backup" || return 1
      fi
    fi
  done
  for (( index=0; index<${#sources[@]}; index++ )); do
    if ! /bin/mv "${sources[$index]}" "${targets[$index]}"; then
      for (( restore=0; restore<=index; restore++ )); do
        if [ "${existed[$restore]}" -eq 1 ]; then
          /bin/cp "$tmp_dir/previous-$restore.json" "${targets[$restore]}" ||
            fail 'could not restore the previous local configuration'
        else
          /bin/rm -f "${targets[$restore]}"
        fi
      done
      return 1
    fi
  done
  if [ "$DESKTOP_RESET" -eq 1 ] && [ "${#targets[@]}" -gt 3 ]; then
    remove_old_desktop_profiles
  fi
}

model_display_name() {
  local model="$1"
  local family
  local version
  family="${model#claude-}"
  version="${family#*-}"
  family="${family%%-*}"
  case "$family" in
    sonnet) printf 'Claude Sonnet %s' "$version" ;;
    haiku) printf 'Claude Haiku %s' "$version" ;;
    opus) printf 'Claude Opus %s' "$version" ;;
    *) printf '%s' "$model" ;;
  esac
}

verify_gateway_health() {
  local gateway="$1"
  local output="$2"
  local status
  # Liveness returns a JSON string; readiness also checks PostgreSQL.
  status="$(request_json_status GET "$gateway/health/readiness" '' '' "$output")"
  case "$status" in
    2??)
      valid_json "$output" || fail 'LiteLLM returned invalid health JSON'
      [ "$(json_raw "$output" status || true)" = 'healthy' ] &&
        [ "$(json_raw "$output" db || true)" = 'connected' ] ||
        fail 'LiteLLM is not ready or its database is disconnected'
      ;;
    *)
      fail "LiteLLM health check returned HTTP $status"
      ;;
  esac
}

verify_gateway_access() {
  local gateway="$1"
  local api_key="$2"
  local default_model="$3"
  local tmp_dir="$4"
  local client_id
  local display_name
  local expected_display
  local found=0
  local index=0
  local model_id
  local output_limit=16
  local response_model
  local response_text=''
  local block_type

  validate_litellm_key "$api_key"
  request_json GET "$gateway/v1/models" "$api_key" '' "$tmp_dir/models.json"
  client_id="$(client_model "$default_model")"
  expected_display="$(model_display_name "$default_model")"
  while model_id="$(json_raw "$tmp_dir/models.json" "data.$index.id" 2>/dev/null)"; do
    if [ "$model_id" = "$client_id" ] || [ "$model_id" = "$default_model" ]; then
      display_name="$(json_raw "$tmp_dir/models.json" "data.$index.display_name" 2>/dev/null || true)"
      if [ -n "$display_name" ] && [ "$display_name" != "$expected_display" ]; then
        fail "gateway model display mismatch: expected $expected_display, received $display_name"
      fi
      found=1
      break
    fi
    index=$(( index + 1 ))
  done
  [ "$found" -eq 1 ] ||
    fail "approved model $default_model is missing from gateway discovery"

  [ "$default_model" != 'claude-sonnet-5.5' ] || output_limit=128000
  write_body "$tmp_dir/probe-body.json" \
    "{\"model\":\"$default_model\",\"max_tokens\":$output_limit,\"messages\":[{\"role\":\"user\",\"content\":\"Reply exactly CCGC_CLIENT_READY.\"}]}"
  request_json POST "$gateway/v1/messages" "$api_key" \
    "$tmp_dir/probe-body.json" "$tmp_dir/probe.json" 180
  response_model="$(json_value "$tmp_dir/probe.json" model)"
  [ "$response_model" = "$default_model" ] ||
    fail "gateway inference returned unexpected model $response_model"
  index=0
  while block_type="$(json_raw "$tmp_dir/probe.json" "content.$index.type" 2>/dev/null)"; do
    if [ "$block_type" = 'text' ]; then
      response_text="${response_text}$(json_value "$tmp_dir/probe.json" "content.$index.text")"
    fi
    index=$(( index + 1 ))
  done
  [ "$response_text" = 'CCGC_CLIENT_READY' ] ||
    fail 'gateway inference probe returned an unexpected response'
}

shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | /usr/bin/sed "s/'/'\"'\"'/g")"
}

installed_helper() {
  printf "%s token" "$(shell_quote /bin/bash) $(shell_quote "$INSTALL_PATH")"
}

install_self() {
  local source_path
  source_path="${BASH_SOURCE[0]}"
  [ -f "$source_path" ] || fail 'save this script to a file before running enrollment'
  prepare_private_directories
  [ ! -L "$INSTALL_PATH" ] || fail 'installed helper must not be a symlink'
  if [ -e "$INSTALL_PATH" ]; then
    [ -f "$INSTALL_PATH" ] && [ "$(file_stat '%u' '%u' "$INSTALL_PATH")" = "$(/usr/bin/id -u)" ] ||
      fail 'installed helper must be a regular file owned by the current user'
  fi
  if ! [ "$source_path" -ef "$INSTALL_PATH" ]; then
    /bin/cp "$source_path" "$INSTALL_PATH"
  fi
  /bin/chmod 0600 "$INSTALL_PATH"
}

client_model() {
  printf '%s' "$1"
}

plist_set_string() {
  local file="$1"
  local path="$2"
  local value="$3"
  if /usr/bin/plutil -extract "$path" raw -o - "$file" >/dev/null 2>&1; then
    /usr/bin/plutil -replace "$path" -string "$value" "$file"
  else
    /usr/bin/plutil -insert "$path" -string "$value" "$file"
  fi
}

prepare_settings() {
  local gateway="$1"
  local default_model="$2"
  local output="$3"
  local mode="$4"
  local api_key="${5-}"
  local key
  local desired
  local existing
  local permission_mode=''
  local scrub=''

  require_no_conflicting_shell_env "$gateway"
  while IFS='=' read -r key desired; do
    existing="$(printenv "$key" 2>/dev/null || true)"
    if [ -n "$existing" ] && [ "$existing" != "$desired" ]; then
      fail "shell environment setting $key conflicts with the enterprise gateway; run 'unset $key' and retry"
    fi
  done <<EOF
ANTHROPIC_DEFAULT_MODEL=$(client_model "$default_model")
CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
CLAUDE_CODE_API_KEY_HELPER_TTL_MS=60000
CLAUDE_CODE_AUTO_MODE_SERVER=0
EOF
  require_safe_settings_file

  if settings_need_reset "$gateway" "$mode"; then
    confirm_fresh_start configure 1 0
    SETTINGS_RESET=1
    printf '{"env":{},"permissions":{}}\n' >"$output"
  elif [ -f "$SETTINGS_PATH" ] && ! json_is_empty_object "$SETTINGS_PATH"; then
    /usr/bin/plutil -convert json -o "$output" "$SETTINGS_PATH"
    for key in env permissions; do
      /usr/bin/plutil -type "$key" "$output" >/dev/null 2>&1 ||
        /usr/bin/plutil -insert "$key" -dictionary "$output"
    done
    scrub="$(json_raw "$output" env.CLAUDE_CODE_SUBPROCESS_ENV_SCRUB || true)"
    for key in model apiKeyHelper $(printf 'env.%s ' $MANAGED_ENV_KEYS); do
      /usr/bin/plutil -remove "$key" "$output" >/dev/null 2>&1 || true
    done
    if [ "$(/usr/bin/plutil -type permissions.defaultMode "$output" 2>/dev/null || true)" != string ]; then
      /usr/bin/plutil -remove permissions.defaultMode "$output" >/dev/null 2>&1 || true
    fi
  else
    printf '{"env":{},"permissions":{}}\n' >"$output"
  fi

  while IFS='=' read -r key desired; do
    plist_set_string "$output" "env.$key" "$desired"
  done <<EOF
ANTHROPIC_BASE_URL=$gateway
ANTHROPIC_DEFAULT_MODEL=$(client_model "$default_model")
CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
CLAUDE_CODE_AUTO_MODE_SERVER=0
EOF
  permission_mode="$(json_raw "$output" permissions.defaultMode || true)"
  if [ -z "$permission_mode" ]; then
    plist_set_string "$output" permissions.defaultMode manual
  fi
  plist_set_string "$output" model "$(client_model "$default_model")"
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    # Subprocesses such as the Bash tool must not inherit the header holding the key.
    plist_set_string "$output" env.CLAUDE_CODE_SUBPROCESS_ENV_SCRUB 1
    set_hybrid_header "$output" "$api_key"
    return
  fi
  plist_set_string "$output" env.CLAUDE_CODE_API_KEY_HELPER_TTL_MS 60000
  [ "$scrub" != 1 ] || plist_set_string "$output" env.CLAUDE_CODE_SUBPROCESS_ENV_SCRUB 1
  plist_set_string "$output" apiKeyHelper "$(installed_helper)"
  /usr/bin/plutil -convert json "$output"
}

refresh_profile() {
  local tmp_dir="$1"
  local gateway
  local api_key
  local output="$tmp_dir/profile.json"

  require_private_file "$PROFILE_PATH" 'enterprise profile'
  valid_json "$PROFILE_PATH" || fail 'enterprise profile is invalid'
  require_direct_profile
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  validate_gateway "$gateway"
  api_key="$(direct_profile_key)"
  verify_litellm_profile "$gateway" "$api_key" "$PROFILE_PATH" "$tmp_dir" "$output"
  /bin/mv "$output" "$PROFILE_PATH"
}

read_litellm_key() {
  local key
  [ -t 0 ] || fail 'run this script in Terminal to enter your personal LiteLLM key'
  printf 'Personal LiteLLM key from your administrator (input hidden): ' >&2
  if ! IFS= read -rs key; then
    printf '\n' >&2
    fail 'enrollment cancelled before using the key'
  fi
  printf '\n' >&2
  validate_litellm_key "$key"
  printf '%s' "$key"
}

open_github() {
  if ! /usr/bin/open 'https://github.com/login/device'; then
    printf 'Could not open the browser. Open https://github.com/login/device manually.\n' >&2
  fi
}

enroll() {
  local gateway="$DEFAULT_GATEWAY"
  local enrollment_mode=full
  local api_key=''
  local tmp_dir
  local response
  local body
  local status
  local interval
  local expires_in
  local deadline
  local service
  local previous_key=''
  local default_model
  local model_count
  local expected_login
  local login
  local user_code
  local no_browser=0
  local next_interval
  local user_id
  local credential='github-copilot-user'
  local expiry
  local models_json='['
  local model
  local seen='|'
  local index=0
  local connected_login=''
  local flow_handle=''
  local anthropic_count=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --gateway)
        [ "$#" -ge 2 ] || fail '--gateway requires a value'
        gateway="${2%/}"
        shift 2
        ;;
      --no-browser) no_browser=1; shift ;;
      --anthropic-routing) ANTHROPIC_ROUTING=1; shift ;;
      *) fail "unknown enrollment option: $1" ;;
    esac
  done

  [ -n "$gateway" ] ||
    fail 'this script has no LiteLLM gateway built in; use the setup file from your administrator, or pass --gateway https://LITELLM_HOST'
  validate_gateway "$gateway"
  require_macos_tools
  require_claude_version
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    require_no_conflicting_shell_env "$gateway"
    require_claude_ai_login
  fi
  reset_fresh_start_state
  # A completed enrollment for this gateway may be rerun without resetting
  # personal preferences. Credential and identity checks still run below.
  if [ -f "$PROFILE_PATH" ] && [ ! -L "$PROFILE_PATH" ] &&
    [ "$(json_raw "$PROFILE_PATH" authMethod 2>/dev/null || true)" = litellmKey ] &&
    [ "$(json_raw "$PROFILE_PATH" gateway 2>/dev/null || true)" = "$gateway" ]; then
    enrollment_mode=routing
  fi
  preflight_enrollment_settings "$gateway" "$enrollment_mode"
  ensure_github_cli
  api_key="$(read_litellm_key)"

  tmp_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/ccgc-enroll.XXXXXX")"
  TEMP_DIR="$tmp_dir"
  response="$tmp_dir/response.json"
  body="$tmp_dir/body.json"
  trap cleanup_temp EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  verify_gateway_health "$gateway" "$tmp_dir/health.json"
  request_personal_key_info "$gateway" "$api_key" "$tmp_dir/key-info.json"
  request_json GET "$gateway/user/info" "$api_key" '' "$tmp_dir/info.json"
  user_id="$(json_value "$tmp_dir/key-info.json" info.user_id | lowercase)"
  [[ "$user_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
    fail 'the LiteLLM key does not belong to an enterprise employee user'
  [ "$(json_value "$tmp_dir/info.json" user_info.user_id)" = "$user_id" ] ||
    fail 'the LiteLLM key and user information do not match'
  case "$(json_value "$tmp_dir/info.json" user_info.user_role)" in
    internal_user|internal_user_viewer) ;;
    *) fail 'the supplied key is not for an employee LiteLLM user' ;;
  esac
  expected_login="$(json_raw "$tmp_dir/info.json" user_info.metadata.github_login 2>/dev/null \
    || json_value "$tmp_dir/info.json" user_info.user_alias)"
  validate_github_login "$expected_login"
  expiry="$(json_raw "$tmp_dir/key-info.json" info.expires 2>/dev/null || true)"
  require_unexpired "$expiry" 'the supplied LiteLLM key has expired; ask your administrator for a new key'

  request_json GET "$gateway/v1/models" "$api_key" '' "$tmp_dir/models.json"
  while model="$(json_raw "$tmp_dir/models.json" "data.$index.id" 2>/dev/null)"; do
    index=$(( index + 1 ))
    if [[ "$model" =~ ^ccgc-anthropic/claude-[a-z0-9.-]+$ ]]; then
      anthropic_count=$(( anthropic_count + 1 ))
      continue
    fi
    [[ "$model" =~ ^claude-[a-z0-9.-]+$ ]] || continue
    case "$seen" in *"|$model|"*) continue ;; esac
    seen="${seen}${model}|"
    [ "$models_json" = '[' ] || models_json="${models_json},"
    models_json="${models_json}\"${model}\""
  done
  [ "$models_json" != '[' ] || fail 'LiteLLM has no approved Claude models available to this key'
  models_json="${models_json}]"
  # Checked again with the routes after GitHub sign-in; failing here avoids a needless device flow.
  [ "$ANTHROPIC_ROUTING" -eq 0 ] || [ "$anthropic_count" -gt 0 ] || fail_no_anthropic_routes

  ensure_github_cli_login "$expected_login"
  install_self
  request_json GET "$gateway/credentials/user_connections" "$api_key" '' "$tmp_dir/connections.json"
  index=0
  while json_array "$tmp_dir/connections.json" "connections.$index" >/dev/null 2>&1; do
    if [ "$(json_raw "$tmp_dir/connections.json" "connections.$index.credential_name" 2>/dev/null || true)" = "$credential" ] &&
      [ "$(json_raw "$tmp_dir/connections.json" "connections.$index.connected" 2>/dev/null || true)" = 'true' ]; then
      connected_login="$(json_value "$tmp_dir/connections.json" "connections.$index.github_login")"
      break
    fi
    index=$(( index + 1 ))
  done

  if [ -n "$connected_login" ]; then
    [ "$(printf '%s' "$connected_login" | lowercase)" = "$(printf '%s' "$expected_login" | lowercase)" ] ||
      fail 'the LiteLLM user is connected to a different GitHub account; contact IT'
    login="$connected_login"
  else
    request_json POST "$gateway/credentials/$credential/user_connection/start" "$api_key" '' "$response"
    [ "$(json_value "$response" verification_uri)" = 'https://github.com/login/device' ] ||
      fail 'LiteLLM returned an unexpected GitHub authorization URL'
    interval="$(json_value "$response" interval)"
    expires_in="$(json_value "$response" expires_in)"
    [[ "$interval" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$interval" -le 60 ] ||
      fail 'LiteLLM returned an invalid polling interval'
    [[ "$expires_in" =~ ^[1-9][0-9]{0,3}$ ]] && [ "$expires_in" -le 1800 ] ||
      fail 'LiteLLM returned an invalid authorization expiry'
    deadline=$(( $(/bin/date +%s) + expires_in ))
    flow_handle="$(json_value "$response" flow_handle)"
    [[ "$flow_handle" =~ ^(v2:gcm:)?[A-Za-z0-9._:-]+=*$ ]] ||
      fail 'LiteLLM returned an invalid device-flow handle'
    user_code="$(json_value "$response" user_code)"
    [[ "$user_code" =~ ^[A-Z0-9-]{4,32}$ ]] || fail 'LiteLLM returned an invalid GitHub device code'

    printf 'Authorize GitHub Copilot as %s.\n' "$expected_login"
    printf 'Open https://github.com/login/device and enter code: %s\n' \
      "$user_code"
    [ "$no_browser" -eq 1 ] || open_github

    while :; do
      [ "$interval" -le 60 ] && [ $(( $(/bin/date +%s) + interval )) -lt "$deadline" ] ||
        fail 'GitHub authorization expired; rerun setup with your LiteLLM key'
      /bin/sleep "$interval"
      [ "$(/bin/date +%s)" -lt "$deadline" ] ||
        fail 'GitHub authorization expired; rerun setup with your LiteLLM key'
      printf '{"flow_handle":"%s"}\n' "$flow_handle" >"$body"
      request_json POST "$gateway/credentials/$credential/user_connection/poll" "$api_key" "$body" "$response"
      status="$(json_value "$response" status)"
      case "$status" in
        connected)
          login="$(json_value "$response" github_login)"
          break
          ;;
        pending) ;;
        slow_down) interval=$(( interval + 5 )) ;;
        denied) fail 'GitHub authorization was denied' ;;
        expired) fail 'GitHub authorization expired; rerun setup with your LiteLLM key' ;;
        no_copilot_seat) fail 'the GitHub account has no GitHub Copilot entitlement' ;;
        *) fail "LiteLLM returned unsupported connection status: $status" ;;
      esac
      next_interval="$(json_raw "$response" interval 2>/dev/null || printf '%s' "$interval")"
      [[ "$next_interval" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$next_interval" -le 60 ] ||
        fail 'LiteLLM returned an invalid polling interval'
      [ "$next_interval" -le "$interval" ] || interval="$next_interval"
    done
    validate_github_login "$login"
    if [ "$(printf '%s' "$login" | lowercase)" != "$(printf '%s' "$expected_login" | lowercase)" ]; then
      request_json DELETE "$gateway/credentials/$credential/user_connection" "$api_key" '' "$tmp_dir/disconnect.json"
      fail 'the approving GitHub account does not match the employee account; the connection was removed'
    fi
  fi

  printf '{"status":"connected"}\n' >"$response"
  /usr/bin/plutil -insert apiKeyExpiresAt -string "$expiry" "$response"
  /usr/bin/plutil -insert litellmUserId -string "$user_id" "$response"
  /usr/bin/plutil -insert litellmCredentialName -string "$credential" "$response"
  /usr/bin/plutil -insert githubLogin -string "$expected_login" "$response"
  /usr/bin/plutil -insert models -json "$models_json" "$response"
  /usr/bin/plutil -convert json "$response"

  login="$expected_login"
  validate_github_login "$login"
  prepare_litellm_profile "$tmp_dir/profile.json" "$gateway" "$response" "$api_key"
  verify_litellm_profile "$gateway" "$api_key" "$tmp_dir/profile.json" "$tmp_dir" "$tmp_dir/verified-profile.json"
  default_model="$(json_value "$tmp_dir/verified-profile.json" models.0)"
  verify_gateway_access "$gateway" "$api_key" "$default_model" "$tmp_dir"
  prepare_settings "$gateway" "$default_model" "$tmp_dir/settings.json" "$enrollment_mode" "$api_key"
  prepare_desktop_config "$gateway" "$tmp_dir/desktop.json" "$tmp_dir/verified-profile.json"
  prepare_desktop_install "$tmp_dir" "$enrollment_mode"
  verify_github_mcp "$gateway" "$api_key" "$tmp_dir"
  /usr/bin/plutil -insert githubMcpEnabled -bool true "$tmp_dir/verified-profile.json"
  prepare_github_mcp "$gateway" "$tmp_dir"

  service="ccgc.remote.$(json_value "$tmp_dir/verified-profile.json" keychainId)"
  previous_key="$(keychain_get "$service" || true)"
  keychain_set "$service" "$api_key"
  if ! install_enrollment_files "$tmp_dir"; then
    [ "$previous_key" = "$api_key" ] || keychain_delete "$service"
    fail 'could not install the enterprise profile and Claude settings'
  fi

  model_count="$(json_array "$PROFILE_PATH" models | /usr/bin/grep -o '"claude-[^"]*"' | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
  printf 'Enrollment complete for GitHub account %s.\n' "$login"
  printf 'Configured %s approved model(s). The employee key expires at %s.\n' \
    "$model_count" "$expiry"
  report_backups
  if [ -d '/Applications/Claude.app' ]; then
    printf 'Claude Desktop gateway configuration updated automatically. Quit and reopen Desktop to apply it.\n'
  fi
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    report_anthropic_routing
  fi
  printf 'Restart existing Claude sessions, then run: claude\n'
}

report_anthropic_routing() {
  printf 'Anthropic routing is on: web search and these models use your own Claude subscription: %s\n' \
    "$(anthropic_model_list)"
  printf 'Other requests stay on GitHub Copilot. Example: claude --model %s\n' \
    "$(json_raw "$PROFILE_PATH" anthropicModels.0)"
}

anthropic_model_list() {
  local index=0
  local model
  local list=''
  while model="$(json_raw "$PROFILE_PATH" "anthropicModels.$index" 2>/dev/null)"; do
    list="${list:+$list, }$model"
    index=$(( index + 1 ))
  done
  printf '%s' "$list"
}

# LiteLLM emits ISO 8601 as ...Z (/key/list) or ...+00:00 with microseconds (/key/info).
expiry_epoch() {
  local pattern='^([0-9]{4}-[0-9]{2}-[0-9]{2})[T ]([0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:?[0-9]{2})?$'
  local zone
  local timestamp
  local parsed
  local seconds
  local offset
  [[ "$1" =~ $pattern ]] || return 1
  timestamp="${BASH_REMATCH[1]}T${BASH_REMATCH[2]}"
  zone="${BASH_REMATCH[4]:-Z}"
  [ "$zone" = 'Z' ] && zone='+0000'
  zone="${zone/:/}"
  [[ "$zone" =~ ^[+-](0[0-9]|1[0-9]|2[0-3])[0-5][0-9]$ ]] || return 1
  parsed="$(TZ=UTC /bin/date -j -f '%Y-%m-%dT%H:%M:%S' "$timestamp" '+%s %Y-%m-%dT%H:%M:%S' 2>/dev/null)" ||
    return 1
  # BSD date normalizes impossible calendar dates; require an exact round trip.
  [ "${parsed#* }" = "$timestamp" ] || return 1
  seconds="${parsed%% *}"
  [[ "$seconds" =~ ^-?[0-9]+$ ]] || return 1
  offset=$(( 10#${zone:1:2} * 3600 + 10#${zone:3:2} * 60 ))
  case "$zone" in
    +*) seconds=$(( seconds - offset )) ;;
    -*) seconds=$(( seconds + offset )) ;;
  esac
  printf '%s' "$seconds"
}

require_unexpired() {
  local seconds
  [ -n "$1" ] || fail 'LiteLLM key has no expiry'
  seconds="$(expiry_epoch "$1")" || fail 'gateway returned an invalid credential expiry'
  [ "$seconds" -gt "$(/bin/date +%s)" ] || fail "$2"
}

token() {
  require_macos_tools
  [ -f "$PROFILE_PATH" ] || fail 'enterprise profile is unavailable; run enrollment first'
  require_private_file "$PROFILE_PATH" 'enterprise profile'
  valid_json "$PROFILE_PATH" || fail 'enterprise profile is invalid'
  require_direct_profile
  direct_profile_key
  printf '\n'
}

models() {
  [ -f "$PROFILE_PATH" ] || fail 'enterprise profile is unavailable; run enrollment first'
  require_macos_tools
  TEMP_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/ccgc-models.XXXXXX")"
  trap cleanup_temp EXIT
  refresh_profile "$TEMP_DIR"
  printf 'GitHub account: %s\n' "$(json_value "$PROFILE_PATH" githubLogin)"
  printf 'Default: %s\n' "$(json_value "$PROFILE_PATH" models.0)"
  printf 'Approved models: %s\n' "$(json_array "$PROFILE_PATH" models)"
  if profile_anthropic_routing; then
    printf 'Anthropic models (your own Claude subscription): %s\n' "$(anthropic_model_list)"
  fi
}

configure() {
  local gateway
  local default_model
  local tmp_dir
  local api_key
  require_macos_tools
  require_claude_version
  install_self
  [ -f "$PROFILE_PATH" ] || fail 'enterprise profile is unavailable; run enrollment first'
  if profile_anthropic_routing; then
    ANTHROPIC_ROUTING=1
    require_claude_ai_login
  fi
  tmp_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/ccgc-configure.XXXXXX")"
  TEMP_DIR="$tmp_dir"
  trap cleanup_temp EXIT
  refresh_profile "$tmp_dir"
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  default_model="$(json_value "$PROFILE_PATH" models.0)"
  api_key="$(direct_profile_key)"
  reset_fresh_start_state
  preflight_fresh_start "$gateway" routing configure
  prepare_settings "$gateway" "$default_model" "$tmp_dir/settings.json" routing "$api_key"
  prepare_desktop_config "$gateway" "$tmp_dir/desktop.json" "$PROFILE_PATH"
  prepare_desktop_install "$tmp_dir" routing
  /bin/cp "$PROFILE_PATH" "$tmp_dir/verified-profile.json"
  ensure_github_cli_login "$(json_value "$PROFILE_PATH" githubLogin)"
  verify_github_mcp "$gateway" "$api_key" "$tmp_dir"
  /usr/bin/plutil -remove githubMcpEnabled "$tmp_dir/verified-profile.json" >/dev/null 2>&1 || true
  /usr/bin/plutil -insert githubMcpEnabled -bool true "$tmp_dir/verified-profile.json"
  prepare_github_mcp "$gateway" "$tmp_dir"
  /bin/mkdir -p "$(dirname "$SETTINGS_PATH")"
  install_enrollment_files "$tmp_dir" || fail 'could not install Claude configuration'
  printf 'Claude Code configuration updated.\n'
  report_backups
  if [ -d '/Applications/Claude.app' ]; then
    printf 'Claude Desktop gateway configuration updated automatically. Quit and reopen Desktop to apply it.\n'
  fi
}

doctor() {
  local gateway
  local default_model
  local expected_model
  local helper
  local existing
  local api_key
  local tmp_dir
  local desktop_version

  require_macos_tools
  require_claude_version
  require_private_file "$PROFILE_PATH" 'enterprise profile'
  valid_json "$PROFILE_PATH" || fail 'enterprise profile is invalid'
  require_direct_profile
  require_private_file "$INSTALL_PATH" 'installed enterprise helper'
  require_private_file "$SETTINGS_PATH" 'Claude settings'
  valid_json "$SETTINGS_PATH" || fail 'Claude settings are invalid'
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  validate_gateway "$gateway"
  default_model="$(json_value "$PROFILE_PATH" models.0)"
  [[ "$default_model" =~ ^claude-[a-z0-9.-]+$ ]] ||
    fail 'enterprise profile contains an invalid default model'
  expected_model="$(client_model "$default_model")"
  helper="$(installed_helper)"
  if profile_anthropic_routing; then ANTHROPIC_ROUTING=1; fi

  for existing in $CONFLICTING_ENV_KEYS; do
    [ -z "$(printenv "$existing" 2>/dev/null || true)" ] ||
      fail "shell environment setting $existing conflicts with the enterprise gateway; run 'unset $existing'"
    # In hybrid mode this setup writes its own request header; it is compared with the Keychain key below.
    [ "$ANTHROPIC_ROUTING" -eq 1 ] && [ "$existing" = ANTHROPIC_CUSTOM_HEADERS ] && continue
    if json_raw "$SETTINGS_PATH" "env.$existing" >/dev/null 2>&1; then
      fail "Claude settings contain $existing from another setup; run configure to back them up and start from scratch"
    fi
  done
  if settings_need_reset "$gateway" routing; then
    fail 'Claude settings contain configuration from another setup; run configure to back them up and start from scratch'
  fi
  if [ -n "${ANTHROPIC_BASE_URL-}" ] && [ "$ANTHROPIC_BASE_URL" != "$gateway" ]; then
    fail "shell environment setting ANTHROPIC_BASE_URL conflicts with the enterprise gateway; run 'unset ANTHROPIC_BASE_URL'"
  fi
  if [ -n "${ANTHROPIC_DEFAULT_MODEL-}" ] && [ "$ANTHROPIC_DEFAULT_MODEL" != "$expected_model" ]; then
    fail "shell environment setting ANTHROPIC_DEFAULT_MODEL conflicts with the approved model; run 'unset ANTHROPIC_DEFAULT_MODEL'"
  fi

  [ "$(json_value "$SETTINGS_PATH" env.ANTHROPIC_BASE_URL)" = "$gateway" ] ||
    fail 'Claude settings do not route to the enrolled enterprise gateway'
  [ "$(json_value "$SETTINGS_PATH" env.ANTHROPIC_DEFAULT_MODEL)" = "$expected_model" ] ||
    fail 'Claude settings do not select the approved default model'
  [ "$(json_value "$SETTINGS_PATH" model)" = "$expected_model" ] ||
    fail 'Claude settings retain a conflicting default model'
  [ "$(json_value "$SETTINGS_PATH" env.CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY)" = '1' ] ||
    fail 'Claude gateway model discovery is not enabled'
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    ! json_raw "$SETTINGS_PATH" apiKeyHelper >/dev/null 2>&1 &&
      ! json_raw "$SETTINGS_PATH" env.CLAUDE_CODE_API_KEY_HELPER_TTL_MS >/dev/null 2>&1 ||
      fail 'Claude settings mix the credential helper with Anthropic routing; run configure'
    [ "$(json_raw "$SETTINGS_PATH" env.CLAUDE_CODE_SUBPROCESS_ENV_SCRUB || true)" = '1' ] ||
      fail 'Claude subprocess credential scrubbing is not enabled; run configure'
  else
    [ "$(json_value "$SETTINGS_PATH" env.CLAUDE_CODE_API_KEY_HELPER_TTL_MS)" = '60000' ] ||
      fail 'Claude credential-helper caching is not configured safely'
    [ "$(json_value "$SETTINGS_PATH" apiKeyHelper)" = "$helper" ] ||
      fail 'Claude settings do not use the installed enterprise credential helper'
  fi
  [ "$(json_value "$SETTINGS_PATH" env.CLAUDE_CODE_AUTO_MODE_SERVER)" = '0' ] ||
    fail 'Claude local auto-mode routing is not configured'
  json_raw "$SETTINGS_PATH" permissions.defaultMode >/dev/null 2>&1 ||
    fail 'Claude permission default is missing'
  if json_raw "$PROFILE_PATH" apiKey >/dev/null 2>&1 ||
    json_raw "$PROFILE_PATH" token >/dev/null 2>&1; then
    fail 'enterprise profile must not contain credentials'
  fi

  tmp_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/ccgc-doctor.XXXXXX")"
  TEMP_DIR="$tmp_dir"
  trap cleanup_temp EXIT
  verify_gateway_health "$gateway" "$tmp_dir/health.json"
  api_key="$(direct_profile_key)"
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    [ "$(json_raw "$SETTINGS_PATH" env.ANTHROPIC_CUSTOM_HEADERS || true)" = "x-litellm-api-key: Bearer $api_key" ] ||
      fail 'Claude settings do not send the personal key from Keychain; run configure'
    require_claude_ai_login
  fi
  verify_litellm_profile "$gateway" "$api_key" "$PROFILE_PATH" "$tmp_dir" "$tmp_dir/verified-profile.json"
  [ "$(json_array "$PROFILE_PATH" models)" = "$(json_array "$tmp_dir/verified-profile.json" models)" ] ||
    fail 'enterprise profile models changed; run configure to refresh them'
  [ "$(json_array "$PROFILE_PATH" anthropicModels 2>/dev/null || true)" = \
    "$(json_array "$tmp_dir/verified-profile.json" anthropicModels 2>/dev/null || true)" ] ||
    fail 'enterprise profile Anthropic models changed; run configure to refresh them'
  verify_gateway_access "$gateway" "$api_key" "$default_model" "$tmp_dir"
  verify_desktop_config "$gateway"
  [ "$(json_raw "$PROFILE_PATH" githubMcpEnabled 2>/dev/null || true)" = true ] ||
    fail 'GitHub MCP configuration is missing; run configure'
  [ "$(json_value "$CLAUDE_STATE_PATH" mcpServers.github.url)" = "$gateway/github/mcp" ] ||
    fail 'GitHub MCP is not routed through the enrolled gateway; run configure'
  verify_github_mcp "$gateway" "$api_key" "$tmp_dir"

  printf 'CCGC doctor passed.\n'
  printf 'Claude Code: %s (minimum supported: %s)\n' \
    "$DETECTED_CLAUDE_VERSION" "$MINIMUM_CLAUDE_VERSION"
  if desktop_version="$(claude_desktop_version)"; then
    printf 'Claude Desktop: %s (saved gateway and helper verified; restart required after configuration changes)\n' "$desktop_version"
  else
    printf 'Claude Desktop Code: not installed; CLI profile verified\n'
  fi
  printf 'GitHub account: %s\n' "$(json_value "$PROFILE_PATH" githubLogin)"
  printf 'Default model: %s (%s)\n' "$default_model" "$(model_display_name "$default_model")"
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    printf 'Anthropic routing: on (Claude subscription sign-in verified; web search and %s use Anthropic)\n' \
      "$(anthropic_model_list)"
  fi
  printf 'Local settings, Keychain, binding, model discovery, output limit, and inference are healthy.\n'
}

# The GitHub CLI token is separate from LiteLLM's server-side Copilot connection.
# No token is written to the profile, settings, or command arguments.
github_cli_path() {
  if command -v gh >/dev/null 2>&1; then
    command -v gh
    return 0
  fi
  local candidate
  for candidate in /opt/homebrew/bin/gh /usr/local/bin/gh "$GH_INSTALL_PATH"; do
    if [ -x "$candidate" ] && [ ! -d "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

github_cli() {
  local executable
  executable="$(github_cli_path)" || fail 'GitHub CLI is missing; rerun setup'
  "$executable" "$@"
}

# Pin official cli/cli release assets and their SHA-256 digests. No package
# manager, sudo, shell startup changes, or downloaded install script is needed.
github_cli_archive() {
  case "$(uname -m)" in
    arm64) printf 'gh_%s_macOS_arm64.zip %s\n' "$GH_VERSION" 'd700207eae9ae98fe2b89535c2c087c07823d4628c56364695a5a07ef311c062' ;;
    x86_64) printf 'gh_%s_macOS_amd64.zip %s\n' "$GH_VERSION" 'a2f86418f4350ae6e9ec60d5000bdf7665728436946a97fc27fe50e6ae752682' ;;
    *) fail 'automatic GitHub CLI installation supports Apple Silicon and Intel Macs' ;;
  esac
}

download_github_cli() {
  /usr/bin/curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 10 --max-time 180 --max-filesize 104857600 --output "$2" "$1"
}

install_github_cli() (
  # A subshell gives the download its own cleanup traps without replacing
  # enrollment's credential/configuration cleanup. Install only after validation.
  [ "$(uname -s)" = Darwin ] || fail 'automatic GitHub CLI installation supports macOS only'
  prepare_private_directories
  [ ! -L "$GH_INSTALL_PATH" ] || fail 'managed GitHub CLI must not be a symlink'
  if [ -e "$GH_INSTALL_PATH" ]; then
    [ -f "$GH_INSTALL_PATH" ] && [ "$(file_stat '%u' '%u' "$GH_INSTALL_PATH")" = "$(/usr/bin/id -u)" ] ||
      fail 'managed GitHub CLI must be a regular file owned by the current user'
  fi
  local spec asset expected actual version
  spec="$(github_cli_archive)" || exit 1
  asset="${spec%% *}"
  expected="${spec#* }"
  gh_install_staging="$(/usr/bin/mktemp -d "$(dirname "$GH_INSTALL_PATH")/.gh-install.XXXXXX")" ||
    fail 'could not create the GitHub CLI installation directory'
  trap '/bin/rm -f "$gh_install_staging/archive.zip" "$gh_install_staging/gh" "$gh_install_staging/LICENSE"; /bin/rmdir "$gh_install_staging" 2>/dev/null || true' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  printf 'Installing official GitHub CLI %s for this user...\n' "$GH_VERSION" >&2
  download_github_cli "https://github.com/cli/cli/releases/download/v$GH_VERSION/$asset" "$gh_install_staging/archive.zip" ||
    fail 'GitHub CLI download did not finish; check your connection and rerun the same setup file'
  actual="$(/usr/bin/shasum -a 256 "$gh_install_staging/archive.zip")" || fail 'could not verify GitHub CLI download'
  [ "${actual%% *}" = "$expected" ] || fail 'GitHub CLI checksum mismatch; no executable was installed; rerun setup'
  /usr/bin/unzip -p "$gh_install_staging/archive.zip" "${asset%.zip}/bin/gh" >"$gh_install_staging/gh" ||
    fail 'GitHub CLI archive is invalid; rerun setup'
  /usr/bin/unzip -p "$gh_install_staging/archive.zip" "${asset%.zip}/LICENSE" >"$gh_install_staging/LICENSE" ||
    fail 'GitHub CLI archive has no license; rerun setup'
  /bin/chmod 0700 "$gh_install_staging/gh" || fail 'could not prepare GitHub CLI executable'
  version="$("$gh_install_staging/gh" --version)" || fail 'GitHub CLI could not run; contact IT or rerun setup after resolving the reported error'
  case "$version" in "gh version $GH_VERSION "*) ;; *) fail 'GitHub CLI version did not match the verified release' ;; esac
  /bin/mv "$gh_install_staging/LICENSE" "$(dirname "$GH_INSTALL_PATH")/gh-LICENSE" || fail 'could not install GitHub CLI license'
  /bin/mv "$gh_install_staging/gh" "$GH_INSTALL_PATH" || fail 'could not install GitHub CLI; rerun setup'
  printf 'GitHub CLI installed. Setup will find it automatically on future runs.\n' >&2
)

ensure_github_cli() {
  if github_cli_path >/dev/null; then return 0; fi
  install_github_cli || fail 'GitHub CLI installation did not complete; rerun the same setup file to continue'
  github_cli_path >/dev/null || fail 'installed GitHub CLI could not be found; rerun setup'
}

github_cli_token() {
  local expected="$1"
  local actual
  local credential
  github_cli_path >/dev/null || fail 'GitHub CLI is missing; rerun setup to install it'
  credential="$(github_cli auth token --hostname github.com 2>/dev/null)" ||
    fail 'GitHub CLI is not signed in; run gh auth login --hostname github.com --web'
  [[ "$credential" =~ ^[A-Za-z0-9_]+$ ]] && [ "${#credential}" -ge 20 ] && [ "${#credential}" -le 512 ] || fail 'GitHub CLI returned an invalid token'
  actual="$(github_cli api --hostname github.com user --jq .login 2>/dev/null)" ||
    fail 'could not verify the GitHub CLI account'
  [ "$(printf '%s' "$actual" | lowercase)" = "$(printf '%s' "$expected" | lowercase)" ] ||
    fail 'GitHub CLI account differs from the enrolled employee; use gh auth switch --hostname github.com --user YOUR_LOGIN'
  printf '%s' "$credential"
}

ensure_github_cli_login() {
  ensure_github_cli
  if ! github_cli auth token --hostname github.com >/dev/null 2>&1; then
    printf 'GitHub web search needs a GitHub CLI login as %s. This is separate from Copilot authorization.\n' "$1"
    github_cli auth login --hostname github.com --git-protocol https --web || fail 'GitHub CLI sign-in was not completed; rerun the same setup file to continue'
  fi
  github_cli_token "$1" >/dev/null
}

mcp_headers() {
  local gateway
  local key
  local github_token
  require_private_file "$PROFILE_PATH" 'enterprise profile'
  require_direct_profile
  [ "$(json_raw "$PROFILE_PATH" githubMcpEnabled 2>/dev/null || true)" = true ] ||
    fail 'GitHub MCP is not enabled in this profile; run configure'
  gateway="$(json_value "$PROFILE_PATH" gateway)"
  validate_gateway "$gateway"
  # Claude supplies these at connect time. Refuse a copied helper at a different URL.
  [ "${CLAUDE_CODE_MCP_SERVER_URL-}" = "$gateway/github/mcp" ] ||
    fail 'MCP credential helper must be used only with the enrolled gateway GitHub endpoint'
  [ "${CLAUDE_CODE_MCP_SERVER_NAME-}" = github ] || fail 'unexpected MCP server name'
  key="$(token)"
  github_token="$(github_cli_token "$(json_value "$PROFILE_PATH" githubLogin)")"
  printf '{"x-litellm-api-key":"Bearer %s","x-mcp-github-authorization":"Bearer %s"}\n' "$key" "$github_token"
}

append_permission() {
  local file="$1" path="$2" rule="$3" index=0 existing
  if ! /usr/bin/plutil -type "$path" "$file" >/dev/null 2>&1; then
    /usr/bin/plutil -insert "$path" -array "$file"
  fi
  [ "$(/usr/bin/plutil -type "$path" "$file")" = array ] || fail "$path must be an array"
  while existing="$(json_raw "$file" "$path.$index" 2>/dev/null)"; do
    [ "$existing" != "$rule" ] || return 0
    index=$(( index + 1 ))
  done
  /usr/bin/plutil -insert "$path.$index" -string "$rule" "$file"
}

remove_permission() {
  local file="$1" path="$2" rule="$3" index=0 existing
  /usr/bin/plutil -type "$path" "$file" >/dev/null 2>&1 || return 0
  [ "$(/usr/bin/plutil -type "$path" "$file")" = array ] || fail "$path must be an array"
  while existing="$(json_raw "$file" "$path.$index" 2>/dev/null)"; do
    if [ "$existing" = "$rule" ]; then
      /usr/bin/plutil -remove "$path.$index" "$file"
    else
      index=$(( index + 1 ))
    fi
  done
}

prepare_github_mcp() {
  local gateway="$1" tmp_dir="$2"
  local output="$tmp_dir/mcp-state.json"
  local helper
  [ ! -L "$CLAUDE_STATE_PATH" ] || fail 'Claude user configuration must not be a symlink'
  if [ -e "$CLAUDE_STATE_PATH" ]; then
    [ -f "$CLAUDE_STATE_PATH" ] && [ "$(file_stat '%u' '%u' "$CLAUDE_STATE_PATH")" = "$(/usr/bin/id -u)" ] ||
      fail 'Claude user configuration must be a regular file owned by the current user'
    valid_json "$CLAUDE_STATE_PATH" || fail 'Claude user configuration is invalid JSON'
    /usr/bin/plutil -convert json -o "$output" "$CLAUDE_STATE_PATH"
  else
    printf '{"mcpServers":{}}\n' >"$output"
  fi
  # plutil cannot edit a bare {}.
  json_is_empty_object "$output" && printf '{"mcpServers":{}}\n' >"$output"
  if ! /usr/bin/plutil -type mcpServers "$output" >/dev/null 2>&1; then
    /usr/bin/plutil -insert mcpServers -dictionary "$output"
  fi
  [ "$(/usr/bin/plutil -type mcpServers "$output")" = dictionary ] || fail 'mcpServers must be an object'
  /usr/bin/plutil -remove mcpServers.github "$output" >/dev/null 2>&1 || true
  /usr/bin/plutil -insert mcpServers.github -dictionary "$output"
  /usr/bin/plutil -insert mcpServers.github.type -string http "$output"
  /usr/bin/plutil -insert mcpServers.github.url -string "$gateway/github/mcp" "$output"
  helper="$(shell_quote /bin/bash) $(shell_quote "$INSTALL_PATH") mcp-headers"
  /usr/bin/plutil -insert mcpServers.github.headersHelper -string "$helper" "$output"
  append_permission "$tmp_dir/settings.json" permissions.allow 'mcp__github__github-web_search'
  # Without Anthropic routing, Claude's built-in web search cannot run on GitHub Copilot.
  if [ "$ANTHROPIC_ROUTING" -eq 1 ]; then
    remove_permission "$tmp_dir/settings.json" permissions.deny WebSearch
  else
    append_permission "$tmp_dir/settings.json" permissions.deny WebSearch
  fi
  /bin/chmod 0600 "$output"
}

verify_github_mcp() {
  local gateway="$1" key="$2" tmp_dir="$3"
  local github_token code
  local expected
  expected="$(json_raw "$tmp_dir/verified-profile.json" githubLogin 2>/dev/null || json_value "$PROFILE_PATH" githubLogin)"
  github_token="$(github_cli_token "$expected")"
  printf '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}\n' >"$tmp_dir/mcp-body.json"
  code="$(printf 'header = "x-litellm-api-key: Bearer %s"\nheader = "x-mcp-github-authorization: Bearer %s"\n' "$key" "$github_token" |
    /usr/bin/curl --silent --show-error --proto '=https' --connect-timeout 10 --max-time 45 \
      --max-filesize 1048576 --request POST --url "$gateway/github/mcp" \
      --header 'Content-Type: application/json' --header 'Accept: application/json, text/event-stream' \
      --data-binary "@$tmp_dir/mcp-body.json" --config - --output "$tmp_dir/mcp-probe.json" --write-out '%{http_code}')" ||
    fail 'GitHub MCP connection failed'
  [ "$code" = 200 ] || fail "GitHub MCP returned HTTP $code; ask IT to check this key's MCP route and server access"
  if ! valid_json "$tmp_dir/mcp-probe.json"; then
    /usr/bin/sed -n 's/^data: //p' "$tmp_dir/mcp-probe.json" >"$tmp_dir/mcp-body.json"
    /bin/mv "$tmp_dir/mcp-body.json" "$tmp_dir/mcp-probe.json"
  fi
  [ "$(json_raw "$tmp_dir/mcp-probe.json" result.tools.0.name 2>/dev/null || true)" = github-web_search ] &&
    ! json_raw "$tmp_dir/mcp-probe.json" result.tools.1.name >/dev/null 2>&1 ||
    fail 'GitHub MCP must expose exactly github-web_search; check the LiteLLM tool allowlist and GitHub entitlement'
  printf 'GitHub MCP verified: read-only web search through the enterprise gateway.\n'
}

main() {
  local command="${1:-enroll}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$command" in
    enroll|setup) enroll "$@" ;;
    mcp-headers) [ "$#" -eq 0 ] || fail 'mcp-headers does not accept options'; mcp_headers ;;
    token) [ "$#" -eq 0 ] || fail 'token does not accept options'; token ;;
    models) [ "$#" -eq 0 ] || fail 'models does not accept options'; models ;;
    configure) [ "$#" -eq 0 ] || fail 'configure does not accept options'; configure ;;
    doctor) [ "$#" -eq 0 ] || fail 'doctor does not accept options'; doctor ;;
    help|-h|--help) usage ;;
    *) fail "unknown command: $command" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
