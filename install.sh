#!/bin/zsh
# autopilot bootstrap for macOS:  curl -fsSL <raw-url>/install.sh | zsh   (options: ... | zsh -s -- --ref v1)
#   install.sh [--ref <ref>] [--owner <github-user>] [--dry-run]
# Admin user: installs tools, the agent user and the toolkit. Any other user: hands off to `autopilot setup`.
# --dry-run prints every action as "+ <command>" and does none of them (read-only checks still run).
#
# Environment variables (tests only):
#   AUTOPILOT_TOOLKIT=<dir>             toolkit folder (default /usr/local/lib/autopilot)
#   AUTOPILOT_INSTALL_KEEP_PATH=1       do not add /opt/homebrew/bin and /usr/local/bin to PATH
#   AUTOPILOT_INSTALL_NO_MAIN=1         load the functions only; do not run main
#   AUTOPILOT_INSTALL_ANSWER=y|n        answer to the "use this account anyway" question (read only when set;
#                                       otherwise the answer is read from /dev/tty)
emulate -L zsh
setopt err_exit no_unset pipe_fail

REPO_OWNER='TODO-set-before-publishing'   # Task 20 sets this once, before publishing
LAUNCHER=/usr/local/bin/autopilot
DRY_RUN=0
# The trap must be set here, at script level: an EXIT trap set inside a function runs when that function returns.
TMP_DIR=''
trap '[[ -n $TMP_DIR ]] && rm -rf -- "$TMP_DIR"' EXIT

# Every side-effecting command goes through run (or run_tty / put_file).
run() {
  print -r -- "+ ${(q-)@}"
  (( DRY_RUN )) && return 0
  "$@"
}

# Like run, but standard input is the terminal (under `curl | zsh`, stdin is the script itself).
run_tty() {
  print -r -- "+ ${(q-)@}"
  (( DRY_RUN )) && return 0
  "$@" < /dev/tty
}

# put_file <path>: writes standard input to a root-owned path through sudo tee.
put_file() {
  print -r -- "+ sudo tee $1"
  if (( DRY_RUN )); then
    cat > /dev/null
    return 0
  fi
  sudo tee "$1" > /dev/null
}

die() {
  print -u2 -r -- "$*"
  exit 1
}

# The launcher text. $1 = brew prefix; $2 = pwsh path (default <prefix>/bin/pwsh).
# It runs with no zsh rc files and a scrubbed environment: only an allowlist of variables is carried over, so nothing an
# agent exports (AUTOPILOT_HOME, GIT_*, DOCKER_HOST, PSModulePath, ...) reaches autopilot. HOME comes from the user database
# (~<user>) and TMPDIR from the system, never from the caller: `HOME=<worktree> autopilot push` would otherwise point git at
# a .gitconfig the agent wrote (I3).
launcher_text() {
  local prefix=$1 pwsh=${2:-$1/bin/pwsh}
  cat <<LAUNCHER_EOF
#!/bin/zsh -f
typeset -a keep
for v in USER TERM LANG LC_ALL COLUMNS LINES; do
  [[ \${parameters[\$v]-} == *export* ]] && keep+=("\$v=\${(P)v}")
done
me=\$(/usr/bin/id -un) || exit 1
home=~\$me
tmp=\$(/usr/bin/getconf DARWIN_USER_TEMP_DIR) || tmp=''
[[ -n "\$home" && -d "\$home" ]] || { print -u2 -r -- "autopilot: cannot find the home folder of \$me."; exit 1 }
keep+=("HOME=\$home")
[[ -n "\$tmp" ]] && keep+=("TMPDIR=\$tmp")
# zsh invents LOGNAME (often "root") when the caller has none, so keep it only when it is the real user.
[[ -n "\${LOGNAME-}" && "\$LOGNAME" == "\$me" ]] && keep+=("LOGNAME=\$LOGNAME")
exec /usr/bin/env -i "\${keep[@]}" PATH="/usr/local/bin:${prefix}/bin:\$home/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin" ${pwsh} -NoProfile -File /usr/local/lib/autopilot/autopilot.ps1 "\$@"
LAUNCHER_EOF
}

# Creates a temporary folder in TMP_DIR; the script-level EXIT trap (set above) removes it when the script exits.
make_tmp() {
  TMP_DIR=$(mktemp -d) || die "could not create a temporary folder."
}

check_system() {
  local ver major arch
  ver=$(sw_vers -productVersion) || die "could not read the macOS version."
  major=${ver%%.*}
  [[ "$major" == <-> ]] && (( major >= 13 )) || die "autopilot needs macOS 13 or later (this is macOS $ver)."
  arch=$(uname -m) || die "could not read the machine architecture."
  [[ "$arch" == arm64 || "$arch" == x86_64 ]] || die "autopilot supports arm64 and x86_64 Macs (this is $arch)."
}

admin_phase() {
  local toolkit=$1 ref=$2 owner=$3 prefix tmp sha f
  if ! command -v brew > /dev/null 2>&1; then
    print -r -- 'Homebrew is not installed. Install it with the official line, then run this line again:'
    print -r -- '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    exit 1
  fi
  prefix=$(brew --prefix) || die "brew --prefix failed."
  [[ $prefix =~ '^/[A-Za-z0-9._/-]+$' ]] || die "unexpected Homebrew prefix '$prefix'."

  if ! brew list powershell > /dev/null 2>&1; then run brew install powershell; fi
  local -a missing
  for f in gh git colima docker ripgrep; do
    brew list "$f" > /dev/null 2>&1 || missing+=("$f")
  done
  if (( ${#missing} )); then run brew install "${missing[@]}"; fi

  if ! dscl . -read /Users/agent > /dev/null 2>&1; then
    run_tty sudo sysadminctl -addUser agent -fullName "autopilot agent" -password -
  fi

  sha=$(curl -fsSL -H 'Accept: application/vnd.github.sha' "https://api.github.com/repos/$owner/autopilot/commits/$ref") ||
    die "could not resolve '$ref' of $owner/autopilot to a commit."
  [[ "$sha" =~ '^[0-9a-f]{40}$' ]] || die "could not resolve '$ref' of $owner/autopilot to a commit."
  if (( DRY_RUN )); then tmp=/tmp/autopilot-install.XXXXXX; else
    make_tmp
    tmp=$TMP_DIR
  fi
  run curl -fsSL -o "$tmp/autopilot.tgz" "https://codeload.github.com/$owner/autopilot/tar.gz/$sha"
  run sudo rm -rf "$toolkit"
  run sudo mkdir -p "$toolkit" /usr/local/bin
  run sudo tar -xzf "$tmp/autopilot.tgz" --strip-components 1 -C "$toolkit"
  print -r -- "$ref $sha" | put_file "$toolkit/VERSION"
  run sudo chown -R root:wheel "$toolkit"
  run sudo chmod -R go-w,a+rX "$toolkit"
  launcher_text "$prefix" | put_file "$LAUNCHER"
  run sudo chmod 755 "$LAUNCHER"
  run sudo chown root:wheel "$LAUNCHER"
  print -r -- "$prefix/bin" | put_file /etc/paths.d/autopilot

  if [[ -z "$(pwsh -NoProfile -c 'Get-Module -ListAvailable powershell-yaml' 2> /dev/null || true)" ]]; then
    run sudo "$prefix/bin/pwsh" -c 'Install-Module powershell-yaml -Scope AllUsers -Force'
  fi
  run sudo pmset -a sleep 0 disksleep 0 autorestart 1
  run sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool true

  print -r -- 'Log in as agent (fast user switching: Apple menu or Control Center -> agent), open Terminal and run the same line again.'
  exit 0
}

user_phase() {
  local toolkit=$1 ref=$2 first='' rc=0 answer=''
  if [[ -f "$toolkit/VERSION" ]]; then read -r first _ < "$toolkit/VERSION" || true; fi
  if [[ "$first" != "$ref" ]] || ! pwsh -v > /dev/null 2>&1; then
    die "autopilot is not installed for '$ref' (or pwsh is missing): run the same line once more as an admin user."
  fi

  if [[ "$(id -un)" != agent ]]; then
    if dscl . -read /Users/agent > /dev/null 2>&1; then
      die "The agent user exists: log in as agent and run this line there."
    fi
    if [[ -n "${AUTOPILOT_INSTALL_ANSWER:-}" ]]; then
      answer=$AUTOPILOT_INSTALL_ANSWER
    else
      print -n -u2 -r -- 'There is no agent user. Use this account anyway? [y/N] '
      read -r answer < /dev/tty || answer=n
    fi
    if [[ "$answer" == [yY]* ]]; then
      run "$LAUNCHER" state set useCurrentAccount true
    else
      die "Run this line as an admin user first, to create the agent user."
    fi
  fi

  if ! command -v claude > /dev/null 2>&1 && [[ ! -e "$HOME/.local/bin/claude" ]]; then
    run /bin/zsh -c 'curl -fsSL https://claude.ai/install.sh | bash'
  fi

  run_tty "$LAUNCHER" setup || rc=$?
  exit $rc
}

main() {
  local ref=main owner=$REPO_OWNER toolkit=${AUTOPILOT_TOOLKIT:-/usr/local/lib/autopilot}
  while (( $# )); do
    case "$1" in
      --ref) (( $# >= 2 )) || die "--ref needs a value"; ref=$2; shift 2 ;;
      --owner) (( $# >= 2 )) || die "--owner needs a value"; owner=$2; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      *) die "usage: install.sh [--ref <ref>] [--owner <github-user>] [--dry-run]" ;;
    esac
  done
  [[ $toolkit == /?*/autopilot && $toolkit != *..* && $toolkit != *//* ]] || die "AUTOPILOT_TOOLKIT must be an absolute path whose last folder is named autopilot, without '..'."
  [[ "$ref" =~ '^[A-Za-z0-9._/-]+$' ]] || die "invalid --ref '$ref'"
  [[ "$owner" =~ '^[A-Za-z0-9-]+$' ]] || die "invalid --owner '$owner'"

  if [[ "${AUTOPILOT_INSTALL_KEEP_PATH:-}" != 1 ]]; then
    path=(/opt/homebrew/bin /usr/local/bin $path)
  fi

  check_system
  if [[ " $(id -Gn) " == *" admin "* ]]; then
    admin_phase "$toolkit" "$ref" "$owner"
  else
    user_phase "$toolkit" "$ref"
  fi
}

[[ "${AUTOPILOT_INSTALL_NO_MAIN:-}" == 1 ]] || main "$@"
