#!/usr/bin/env bash
set -euo pipefail

# Which format the vault is in, and how to open it, is vault-open.sh's single answer
# rather than this script's own guess — see the header comment in that file. Found
# beside this script, not relative to the shell's working directory, so running it
# from elsewhere is the same procedure.
VAULT_OPEN_LIB="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/vault-open.sh"
if [[ ! -r "$VAULT_OPEN_LIB" ]]; then
  echo "vault-open.sh is missing from beside this script; this clone is incomplete." >&2
  exit 1
fi
# shellcheck source=./vault-open.sh
. "$VAULT_OPEN_LIB"

VAULT_FILE="./id_ed25519.vault"
OUTPUT_KEY="$HOME/.ssh/kernvex_id_ed25519"
KNOWN_HOSTS_FILE="$HOME/.ssh/known_hosts"

# THERE IS NO WAY TO SUPPLY THE PASSPHRASE HERE, and that is the interface rather than
# an omission. It is typed at the prompt the decryptor raises, and nothing else. The
# flag that used to take it wrote it into a temporary file for `ansible-vault`, which
# put the secret in this process's argv — readable by `ps` for every account on the
# machine — and then on disk. Its only caller was a person at a keyboard, because
# nothing here opens a key vault unattended: there is no launchd agent and no CI
# workflow that does, the private identity repo's restore prompts, and `init.sh`
# refuses outright when there is no terminal. The route that would serve an unattended
# caller, and why it is deliberately not wired up, are in ADDING_AN_IDENTITY.md under
# "The non-interactive route, and why it is unused".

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
Usage: ./decrypt_ssh_vault.sh [options]

Options:
  --vault-file PATH     Encrypted vault file (default: ./id_ed25519.vault)
  --output-key PATH    Output key path (default: ~/.ssh/kernvex_id_ed25519)
  --known-hosts PATH   known_hosts file (default: ~/.ssh/known_hosts)
  --skip-known-hosts    Do not add github.com to known_hosts
  -h, --help             Show help
HELP
}

SKIP_KNOWN_HOSTS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --vault-file)
      VAULT_FILE="$2"; shift 2 ;;
    --output-key)
      OUTPUT_KEY="$2"; shift 2 ;;
    --known-hosts)
      KNOWN_HOSTS_FILE="$2"; shift 2 ;;
    --skip-known-hosts)
      SKIP_KNOWN_HOSTS=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "Unknown arg: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ ! -f "$VAULT_FILE" ]]; then
  echo "Vault file not found: $VAULT_FILE" >&2
  exit 1
fi

# WHICH TOOL THIS VAULT NEEDS, asked of the vault rather than assumed. The old
# version demanded ansible-vault before it had looked at the file, so an age vault on
# a machine with no ansible installed a 200 MB dependency it would never call. Only
# the detected format's tool is required.
#
# ansible is auto-installed because a vault in the older format still has to open, and
# the brew path is the one already in use here. `age` is NOT auto-installed: putting
# it on the machine belongs to init.sh, which runs before this script, and a second
# installer competing for the same job is how two of them end up disagreeing. So a
# missing `age` refuses by name and points there.
#
# A tool that is missing is exit 3, which is vault-open.sh's number for it.
VAULT_FORMAT="$(vault_format "$VAULT_FILE")" || exit $?
if ! command -v "$VAULT_FORMAT" >/dev/null 2>&1; then
  case "$VAULT_FORMAT" in
    ansible-vault)
      echo "ansible-vault not found." >&2
      if command -v brew >/dev/null 2>&1; then
        echo "Installing ansible via Homebrew..."
        if command -v fish >/dev/null 2>&1; then
          SHELL="$(command -v fish)" export SHELL
        fi
        brew install ansible || { echo "Homebrew could not install ansible." >&2; exit 3; }
      else
        echo "Install ansible (provides ansible-vault) first." >&2
        exit 3
      fi
      ;;
    *)
      echo "$VAULT_FILE is $VAULT_FORMAT ciphertext and \`$VAULT_FORMAT\` is not installed." >&2
      echo "init.sh, beside this script, installs it. Nothing was decrypted." >&2
      exit 3
      ;;
  esac
fi

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh" 2>/dev/null || true

if [[ -e "$OUTPUT_KEY" ]]; then
  if ! prompt_yes_no "${OUTPUT_KEY} already exists. Overwrite it?" n; then
    echo "Skipping decrypt (key already exists)."
  else
    rm -f "$OUTPUT_KEY"
  fi
fi

if [[ ! -e "$OUTPUT_KEY" ]]; then
  # One call for both formats, and no passphrase file to build: this script writes no
  # temporary file on any path. The helper's third parameter is left unused on purpose
  # — see the note beside the defaults above.
  vault_decrypt "$VAULT_FILE" "$OUTPUT_KEY"

  chmod 600 "$OUTPUT_KEY" 2>/dev/null || true
fi

echo "SSH key ready: $OUTPUT_KEY"

if [[ "$SKIP_KNOWN_HOSTS" -eq 0 ]]; then
  if [[ ! -f "$KNOWN_HOSTS_FILE" ]]; then
    touch "$KNOWN_HOSTS_FILE" 2>/dev/null || true
  fi

  if ! ssh-keygen -F github.com -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1; then
    ssh-keyscan -H github.com >> "$KNOWN_HOSTS_FILE" 2>/dev/null || true
  fi

  chmod 644 "$KNOWN_HOSTS_FILE" 2>/dev/null || true
fi

echo "Done."

if prompt_yes_no "Run optional SSH auth test (this key only, via ssh -i)?" n; then
  if [[ -f "$OUTPUT_KEY" ]]; then
    # -F /dev/null bypasses ~/.ssh/config so its IdentityFile directives
    # don't shadow the key we actually want to test.
    ssh -F /dev/null \
        -i "$OUTPUT_KEY" \
        -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$KNOWN_HOSTS_FILE" \
        -T git@github.com || true
  else
    echo "Key not present at $OUTPUT_KEY; skipping test." >&2
  fi
fi
