#!/usr/bin/env bash

byok_add_tool_directory() {
  local directory="$1"
  [[ "$directory" == /* && -d "$directory" ]] || return 0
  case ":${PATH:-}:" in
    *":$directory:"*) ;;
    *) export PATH="${PATH:+$PATH:}$directory" ;;
  esac
}

byok_initialize_tool_path() {
  local home="${HOME:-}" directory prefix
  local volta="${VOLTA_HOME:-${HOME:+$HOME/.volta}}"
  local nvm="${NVM_DIR:-${HOME:+$HOME/.nvm}}"
  local directories=(
    "${NVM_BIN:-}"
    "${FNM_MULTISHELL_PATH:+$FNM_MULTISHELL_PATH/bin}"
    "${volta:+$volta/bin}"
    "${NPM_CONFIG_PREFIX:+$NPM_CONFIG_PREFIX/bin}"
    "${npm_config_prefix:+$npm_config_prefix/bin}"
    "${home:+$home/.npm-global/bin}"
    "${home:+$home/.local/bin}"
  )
  if [[ -n "$nvm" ]]; then directories+=("$nvm"/versions/node/v*/bin); fi
  for directory in "${directories[@]}"; do byok_add_tool_directory "$directory"; done
  for prefix in "${HOMEBREW_PREFIX:-}" /opt/homebrew /usr/local; do
    [[ -n "$prefix" ]] || continue
    byok_add_tool_directory "$prefix/bin"
    for directory in "$prefix"/opt/node@*/bin; do byok_add_tool_directory "$directory"; done
  done
  hash -r
}

byok_node_major_version() {
  local version pattern='^v([0-9]+)\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
  if ! version="$("$1" --version 2>/dev/null)" || [[ ! "$version" =~ $pattern ]]; then
    printf '%s\n' 'Could not verify the existing Node.js runtime version. Repair it or select Node.js 22+ before retrying.' >&2
    return 1
  fi
  printf '%s' "${BASH_REMATCH[1]}"
}

byok_require_node() {
  local major directory
  local directories=()
  if command -v node >/dev/null 2>&1; then
    major="$(byok_node_major_version node)" || return 1
    if (( 10#$major >= 22 )); then return 0; fi
    if [[ "$(type -t node)" != file ]]; then
      printf '%s\n' 'The active shell-defined Node.js command requires Node.js 22+. Activate a compatible runtime before retrying; changing PATH cannot replace that command.' >&2
      return 1
    fi
  fi
  IFS=: read -r -a directories <<< "${PATH:-}"
  for directory in "${directories[@]}"; do
    [[ -n "$directory" && -f "$directory/node" && -x "$directory/node" ]] || continue
    major="$(byok_node_major_version "$directory/node")" || return 1
    if (( 10#$major >= 22 )); then
      export PATH="$directory${PATH:+:$PATH}"
      hash -r
      return 0
    fi
  done
  printf '%s\n' 'Node.js 22+ is required. Install or activate a compatible runtime using your approved tools before retrying.' >&2
  return 1
}

byok_prepare_macos_okta() (
  [[ "${OSTYPE:-}" == darwin* ]] || return 0
  byok_require_node || return 1
  local directory="$1" install="${2:-1}" file
  local probe='const { loadKeyring } = await import("./token.mjs"); await loadKeyring();'
  if ! cd -- "$directory"; then
    printf '%s\n' 'Could not open the Okta helper directory. Deploy the starter and matching helper package together.' >&2
    return 1
  fi
  for file in package.json package-lock.json token.mjs; do
    [[ -f "$file" && -r "$file" ]] || {
      printf 'The Okta helper package is missing a readable %s. Restore the matching package before retrying.\n' "$file" >&2
      return 1
    }
  done
  if node --input-type=module -e "$probe" >/dev/null 2>&1; then return 0; fi
  if [[ "$install" != 1 ]]; then
    printf '%s\n' 'macOS Okta dependencies could not load and automatic installation is disabled (BYOK_INSTALL_DEPS=0). Have support provision the locked native dependencies before retrying.' >&2
    return 1
  fi
  command -v npm >/dev/null 2>&1 || {
    printf '%s\n' 'npm is required to prepare macOS Okta dependencies. Install or activate the npm supplied with your approved Node.js runtime, then retry.' >&2
    return 1
  }
  [[ -w . ]] || {
    printf '%s\n' 'The Okta helper directory is not writable. Have support provision its dependencies or provide an approved writable package copy. Do not use sudo.' >&2
    return 1
  }
  if ! node -e 'if (!process.allowedNodeEnvironmentFlags.has("--use-system-ca")) process.exitCode = 1;' >/dev/null 2>&1; then
    printf '%s\n' 'Automatic macOS dependency preparation requires Node.js with --use-system-ca support. Use an approved Node.js 22.19+ or current 24+ runtime; TLS verification will not be disabled.' >&2
    return 1
  fi
  printf '%s\n' 'Preparing macOS Okta native-keystore dependencies using trusted system certificates...' >&2
  # Earlier Node 22 releases support the flag before its environment equivalent.
  if ! NODE_USE_SYSTEM_CA=1 NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--use-system-ca" \
      npm ci --include=optional --ignore-scripts --no-fund; then
    printf '%s\n' 'macOS Okta dependency installation failed. Check the npm error, approved registry/certificate access and package write permissions. Do not disable TLS verification or use sudo.' >&2
    return 1
  fi
  if ! node --input-type=module -e "$probe" >/dev/null 2>&1; then
    printf '%s\n' 'macOS Okta native-keystore verification still failed after installation. Have support check the target OS/Node architecture and native-module loading before retrying; enrollment was not started.' >&2
    return 1
  fi
  printf '%s\n' 'macOS Okta native-keystore dependencies are ready.' >&2
)

byok_resolve_copilot() {
  if command -v copilot >/dev/null 2>&1; then return 0; fi
  if command -v npm >/dev/null 2>&1; then
    byok_require_node || return 1
    local prefix
    if ! prefix="$(npm config get prefix 2>/dev/null)"; then
      printf '%s\n' 'Could not determine the installed npm global prefix. Verify the Node.js/npm installation before retrying.' >&2
      return 1
    fi
    if [[ "$prefix" != /* || "$prefix" == *$'\n'* || "$prefix" == *$'\r'* ]]; then
      printf '%s\n' 'npm returned an invalid global prefix; expected one absolute directory path.' >&2
      return 1
    fi
    byok_add_tool_directory "$prefix/bin"
    hash -r
  fi
  command -v copilot >/dev/null 2>&1 || {
    printf '%s\n' 'Copilot CLI was not found on PATH or in the installed Homebrew/npm tool directories. Install or activate the CLI using your approved tools before retrying.' >&2
    return 1
  }
}
