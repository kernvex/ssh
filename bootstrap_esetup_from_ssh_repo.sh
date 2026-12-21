#!/usr/bin/env bash
set -euo pipefail

# The vault's format, and which tool opens it, come from vault-open.sh beside this
# script — the same single answer decrypt_ssh_vault.sh uses, so the tool this script
# installs and the tool that script calls cannot disagree. Script-relative: this runs
# on a machine where the working directory is whatever the person happened to be in.
VAULT_OPEN_LIB="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/vault-open.sh"
if [[ ! -r "$VAULT_OPEN_LIB" ]]; then
  echo "vault-open.sh is missing from beside this script; this clone is incomplete." >&2
  exit 1
fi
# shellcheck source=./vault-open.sh
. "$VAULT_OPEN_LIB"

ES_SETUP_URL="https://github.com/kernvex/esetup.git"
ES_SETUP_DIR="${ESETUP_DIR:-$HOME/kernvex/esetup}"
VAULT_FILE="./id_ed25519.vault"
ESETUP_SSH_IDENTITY="${ESETUP_SSH_IDENTITY:-$HOME/.ssh/kernvex_id_ed25519}"

# NO PASSPHRASE IS ACCEPTED OR FORWARDED. This script runs until the whole setup is done,
# the clone and the installer included, so a flag here kept the vault's passphrase in a
# process's argv for all of that time, where `ps` reads it for every account on the box
# — and then in a temporary file the decryptor wrote for `ansible-vault`. The passphrase
# is typed at the prompt the decryptor raises. The route an unattended caller would need,
# and why it is deliberately not wired up, are in ADDING_AN_IDENTITY.md under "The
# non-interactive route, and why it is unused".

SKIP_DECRYPT=0
SKIP_RUN_SETUP=0
SKIP_PREINSTALLED_BREW=0
SKIP_PREINSTALLED_ANSIBLE=0

log_info() { echo -e "\033[0;32m[INFO]\033[0m $*"; }
log_warn() { echo -e "\033[0;33m[WARN]\033[0m $*"; }
log_error() { echo -e "\033[0;31m[ERR]\033[0m $*" >&2; }

prompt_yes_no() {
  local msg="$1"
  local default="${2:-n}"
  local hint="[y/N]"
  [[ "$default" == "y" ]] && hint="[Y/n]"

  local ans=""
  read -r -p "${msg} ${hint} " ans || true
  ans="${ans:-}"

  if [[ -z "$ans" ]]; then
    [[ "$default" == "y" ]] && return 0
    return 1
  fi

  [[ "$ans" =~ ^[Yy]$ ]]
}

usage() {
  cat <<'HELP'
Usage: ./bootstrap_esetup_from_ssh_repo.sh [options]

Options:
  --esetup-url URL           esetup git URL (default: https://github.com/kernvex/esetup.git)
  --esetup-dir DIR          Where to clone and run esetup (default: ~/kernvex/esetup)
  --output-key PATH         Decrypted private key path (default: ~/.ssh/kernvex_id_ed25519)
  --vault-file PATH         Encrypted vault file (default: ./id_ed25519.vault)
  --skip-decrypt            Skip key decryption step
  --skip-setup              Skip running esetup/setup.sh (still clones)
  --help                    Show help

Env:
  ESETUP_DIR                Override esetup clone dir (same as --esetup-dir; default ~/kernvex/esetup)
  ESETUP_SSH_IDENTITY       Same as --output-key if set (default ~/.ssh/kernvex_id_ed25519)

An esetup checkout that already exists elsewhere:
  Point --esetup-dir (or ESETUP_DIR) at it. What happens depends on DIR/.git:
  - DIR/.git is a directory: you are asked whether to replace it (default No).
    No (or no answer) keeps it as it is, with no fetch and no remote change,
    and its setup.sh runs as usual.
    Yes deletes DIR entirely, uncommitted work included, and clones it again.
  - DIR/.git is a file (a submodule or a linked worktree): it is not recognised as
    a checkout. git clone refuses the non-empty directory and the script stops
    there, after the decrypt step and before setup.sh runs.
HELP
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --esetup-url) ES_SETUP_URL="$2"; shift 2 ;;
    --esetup-dir) ES_SETUP_DIR="$2"; shift 2 ;;
    --vault-file) VAULT_FILE="$2"; shift 2 ;;
    --output-key) ESETUP_SSH_IDENTITY="$2"; shift 2 ;;
    --skip-decrypt) SKIP_DECRYPT=1; shift ;;
    --skip-setup) SKIP_RUN_SETUP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown arg: $1" >&2
      usage
      exit 1
      ;;
  esac
done

ensure_xcode_cli() {
  log_info "Ensuring Xcode Command Line Tools..."
  xcode-select --install 2>/dev/null || true
}

ensure_brew() {
  if command -v brew >/dev/null 2>&1; then
    return 0
  fi

  local arch
  arch="$(uname -m)"
  local brew_prefix
  if [[ "$arch" == "arm64" ]]; then
    brew_prefix="/opt/homebrew"
  else
    brew_prefix="/usr/local"
  fi

  if [[ ! -x "${brew_prefix}/bin/brew" ]]; then
    log_info "Installing Homebrew (${brew_prefix})..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi

  eval "$("${brew_prefix}/bin/brew" shellenv)"
}

# Installs the tool THIS vault needs, which is not necessarily ansible. The old
# version installed ansible before anything had looked at the file, so an age vault on
# a machine without ansible pulled in a 200 MB dependency for a call it would never
# make.
#
# Only `ansible-vault` is installed from here. An `age` vault refuses by name instead,
# because installing `age` belongs to init.sh, which runs before this one, and two
# installers racing for one tool is how they end up disagreeing about which version is
# on the machine. A tool that is missing is exit 3, as it is in vault-open.sh.
#
# NOT skipped under --skip-decrypt, deliberately, and this is the one place the old
# behaviour is worth keeping rather than tidying. `--skip-decrypt` means this script
# will not open the vault; it does not mean nothing on the machine ever will. The
# routed identities carry their own vaults in a private repo, and the step that opens
# those is a MANUAL one the installer only records — so the person who comes back to it
# later is the one who would discover the tool missing, at the point where they are
# typing passphrases from memory. Installing for the format the vault in hand is in
# costs one brew formula and removes that.
ensure_vault_tool() {
  if [[ "$SKIP_PREINSTALLED_ANSIBLE" -eq 1 ]]; then
    return 0
  fi
  if [[ ! -f "$VAULT_FILE" ]]; then
    # decrypt_key reports this properly a moment later; nothing to install for a file
    # that is not there, and guessing a format from its absence is worse than waiting.
    return 0
  fi

  local fmt
  fmt="$(vault_format "$VAULT_FILE")" || exit $?

  if command -v "$fmt" >/dev/null 2>&1; then
    return 0
  fi

  case "$fmt" in
    ansible-vault)
      log_info "Installing ansible (provides ansible-vault)..."
      if command -v fish >/dev/null 2>&1; then
        SHELL="$(command -v fish)" export SHELL
      fi
      brew install ansible || { log_error "Homebrew could not install ansible."; exit 3; }
      ;;
    *)
      log_error "$VAULT_FILE is $fmt ciphertext and \`$fmt\` is not installed."
      log_error "init.sh, beside this script, installs it. Nothing was decrypted."
      exit 3
      ;;
  esac
}

ensure_brew_writable() {
  if ! command -v brew >/dev/null 2>&1; then
    return 0
  fi

  local bp
  bp="$(brew --prefix 2>/dev/null || true)"
  if [[ -z "$bp" ]]; then
    return 0
  fi

  if [[ -w "$bp" ]]; then
    return 0
  fi

  log_error "Homebrew prefix is not writable for this user: $bp"
  echo "Run these commands once, then re-run this script:"
  echo "  sudo chown -R $(id -un) \"$bp\""
  echo "  chmod u+w \"$bp\""
  exit 1
}

decrypt_key() {
  if [[ "$SKIP_DECRYPT" -eq 1 ]]; then
    log_warn "Skipping decrypt step (--skip-decrypt)."
    return 0
  fi

  if [[ ! -f "$VAULT_FILE" ]]; then
    log_error "Vault file not found: $VAULT_FILE"
    exit 1
  fi

  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local decrypt_script
  decrypt_script="${script_dir}/decrypt_ssh_vault.sh"

  if [[ ! -x "$decrypt_script" ]]; then
    log_error "decrypt script missing or not executable: $decrypt_script"
    exit 1
  fi

  # Two arguments, both of them paths. Nothing secret crosses this call.
  local args=()
  args+=("--vault-file" "$VAULT_FILE")
  args+=("--output-key" "$ESETUP_SSH_IDENTITY")

  "$decrypt_script" "${args[@]}"
}

_kernvex_ssh_command() {
  # -F /dev/null: ignore ~/.ssh/config so its IdentityFile directives don't
  #   override -i.
  echo "ssh -F /dev/null -i \"$ESETUP_SSH_IDENTITY\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=\"$HOME/.ssh/known_hosts\""
}

configure_git_ssh_for_repo() {
  local repo_dir="$1"
  if [[ ! -f "$ESETUP_SSH_IDENTITY" ]]; then
    return 0
  fi
  if [[ ! -d "$repo_dir/.git" ]]; then
    return 0
  fi
  log_info "Configuring ${repo_dir} git to use ${ESETUP_SSH_IDENTITY} for SSH (per-repo only)."
  git -C "$repo_dir" config core.sshCommand "$(_kernvex_ssh_command)"
}

clone_esetup() {
  if [[ -d "$ES_SETUP_DIR/.git" ]]; then
    if prompt_yes_no "${ES_SETUP_DIR} already exists. Re-clone/replace?" n; then
      rm -rf "$ES_SETUP_DIR"
    else
      log_warn "Keeping existing ${ES_SETUP_DIR}."
      return 0
    fi
  fi

  mkdir -p "$(dirname "$ES_SETUP_DIR")"
  log_info "Cloning esetup into ${ES_SETUP_DIR}..."
  git clone "$ES_SETUP_URL" "$ES_SETUP_DIR"

  local ssh_url
  ssh_url="$(printf '%s' "$ES_SETUP_URL" | sed -E 's|^https://github\.com/(.+)$|git@github.com:\1|')"
  if [[ "$ssh_url" != "$ES_SETUP_URL" ]]; then
    git -C "$ES_SETUP_DIR" remote set-url origin "$ssh_url"
    log_info "Switched esetup remote to SSH: $ssh_url"
  fi
}

run_esetup() {
  if [[ "$SKIP_RUN_SETUP" -eq 1 ]]; then
    log_warn "Skipping running esetup (--skip-setup)."
    return 0
  fi

  log_info "Running esetup/setup.sh..."
  if [[ -x "$ES_SETUP_DIR/setup.sh" ]]; then
    chmod +x "$ES_SETUP_DIR/setup.sh" 2>/dev/null || true
    "$ES_SETUP_DIR/setup.sh"
    return 0
  fi

  if [[ -x "$ES_SETUP_DIR/esetup/setup.sh" ]]; then
    chmod +x "$ES_SETUP_DIR/esetup/setup.sh" 2>/dev/null || true
    "$ES_SETUP_DIR/esetup/setup.sh"
    return 0
  fi

  log_error "Could not find setup.sh in cloned repo."
  log_error "Checked: $ES_SETUP_DIR/setup.sh and $ES_SETUP_DIR/esetup/setup.sh"
  exit 1
}

main() {
  log_info "Bootstrap started (esetup + encrypted ssh key)."

  ensure_xcode_cli
  ensure_brew
  ensure_brew_writable
  ensure_vault_tool

  decrypt_key

  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  configure_git_ssh_for_repo "$script_dir"

  clone_esetup
  configure_git_ssh_for_repo "$ES_SETUP_DIR"
  export ESETUP_SSH_IDENTITY
  export TARGET_DOTFILES="${TARGET_DOTFILES:-$HOME/kernvex/dotfiles}"
  run_esetup

  log_info "All steps complete."
}

# Only when EXECUTED, never when sourced. Without this guard the one way to reach a
# single function from a test is to source the file, and sourcing it ran the whole
# bootstrap: it cloned a repository and started the installer. A script whose smallest
# testable unit is "clone a repo and install a machine" is a script with no tests, and
# this change touched the function that decides which decryption tool to install.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
