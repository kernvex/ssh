#!/usr/bin/env bash
# decrypt_ssh_vault.sh and the bootstrap, driven end to end against fixtures.
#
#   ./tests/test-decrypt-script.sh     exit 0 = pass
#
# tests/test-vault-format.sh pins the CONTRACT of vault-open.sh. This file pins the
# WIRING: that these two scripts find the helper, call it with the vault and the key
# path the right way round, and install the tool the detected format needs rather than
# the one that used to be assumed. A helper that is perfect and a call site that passes
# its arguments backwards both pass the other suite.
#
# NOTHING HERE TOUCHES THE REAL MACHINE, and the hermeticity is the first thing to read
# rather than a footnote, because the unmodified scripts would otherwise:
#
#   - run `brew install ansible`, a 200 MB install, when ansible-vault is off PATH;
#   - reach the network through `ssh-keyscan github.com`;
#   - read ./id_ed25519.vault, the real encrypted bootstrap key;
#   - write into the real ~/.ssh.
#
# So: HOME is redirected, PATH is REPLACED by a directory of stubs plus a fenced
# directory holding one symlink per utility these scripts call (which leaves the real
# brew, the real ansible and the real age unreachable, on any machine rather than only
# on one where they are not in /usr/bin), the vault and output paths are passed
# explicitly, stdin is /dev/null so no prompt can block or be answered yes, and the
# vaults are minted here from obvious dummy text. No
# real vault is read, no real key is written and no packet leaves. The bootstrap script
# is NEVER run whole — it clones a repo and runs an installer. Only the one function
# this change touched is called, in a subshell, by sourcing the script with its `main`
# suppressed.
#
# Portability: bash 3.2, the macOS system bash.
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -P "$HERE/.." && pwd)"
SCRIPT="$ROOT/decrypt_ssh_vault.sh"
BOOTSTRAP="$ROOT/bootstrap_esetup_from_ssh_repo.sh"
[ -x "$SCRIPT" ] || { echo "cannot find decrypt_ssh_vault.sh above the tests"; echo "0 passed, 1 failed"; exit 1; }

T="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n    expected: %s\n    actual:   %s\n' "$1" "$2" "$3"; }
is()   { [ "$2" = "$3" ] && pass || bad "$1" "$2" "$3"; }
has()  { case "$2" in *"$3"*) pass ;; *) bad "$1" "contains $3" "$2" ;; esac; }
hasnt(){ case "$2" in *"$3"*) bad "$1" "must not contain $3" "$2" ;; *) pass ;; esac; }

PROBE_LOG="$T/probe.log"; : > "$PROBE_LOG"
export PROBE_LOG

# ------------------------------------------------------------------------ stubs ---
# `brew` is stubbed and logged rather than merely kept off PATH, so that "ansible was
# not installed" is an assertion about what the script decided and not about what the
# machine happened to have.
BIN="$T/bin"; mkdir -p "$BIN"
for tool in ansible-vault age brew ssh-keygen ssh-keyscan ssh; do
  cat > "$BIN/$tool" <<STUB
#!/usr/bin/env bash
set -u
{ printf 'CALL $tool'; for a in "\$@"; do printf ' %s' "\$a"; done; printf '\n'; } >> "\${PROBE_LOG:-/dev/null}"
STUB
done
# The two decryptors do the one thing the wiring is about: read the named input, write
# the named output. Anything but the exact invocation shape exits 2.
cat >> "$BIN/ansible-vault" <<'A'
[ "${1:-}" = decrypt ] || exit 2
src="${2:-}"; shift 2; out=""
while [ $# -gt 0 ]; do case "$1" in --output) out="$2"; shift 2 ;; --vault-password-file) shift 2 ;; *) exit 2 ;; esac; done
[ -n "$out" ] || exit 2
tail -n +2 "$src" > "$out"
A
cat >> "$BIN/age" <<'G'
[ "${1:-}" = --decrypt ] || exit 2
shift; out=""; src=""
while [ $# -gt 0 ]; do case "$1" in --output) out="$2"; shift 2 ;; -*) exit 2 ;; *) src="$1"; shift ;; esac; done
[ -n "$out" ] && [ -n "$src" ] || exit 2
tail -n +2 "$src" > "$out"
G
chmod +x "$BIN"/*

# Two one-sided machines: each has one decryptor and not the other. `brew` is present
# in both, so "nothing was installed" is always a statement about the decision and
# never about brew being unreachable.
ONLY_AGE="$T/bin-age-only"; mkdir -p "$ONLY_AGE"
cp "$BIN/age" "$BIN/brew" "$BIN/ssh-keygen" "$BIN/ssh-keyscan" "$BIN/ssh" "$ONLY_AGE/"
ONLY_ANSIBLE="$T/bin-ansible-only"; mkdir -p "$ONLY_ANSIBLE"
cp "$BIN/ansible-vault" "$BIN/brew" "$BIN/ssh-keygen" "$BIN/ssh-keyscan" "$BIN/ssh" "$ONLY_ANSIBLE/"

# THE WHOLE PATH is a stub directory plus this one, which holds a symlink per utility
# the scripts under test actually call, and nothing else. Prepending to the real PATH
# would not do: every case about a tool being ABSENT would then be measuring what this
# machine happens to have, and on a Linux box where `age` installs to /usr/bin those
# cases would quietly start finding the real binary and passing for the wrong reason.
# `bash` is on the list because the stubs' `#!/usr/bin/env bash` shebang resolves the
# interpreter through PATH.
UTILS="$T/utils"; mkdir -p "$UTILS"
for u in bash dirname basename tail mkdir chmod mktemp rm touch grep cat; do
  p="$(command -v "$u" 2>/dev/null)"
  [ -n "$p" ] || { echo "cannot find \`$u\` to build a fenced PATH"; echo "0 passed, 1 failed"; exit 1; }
  ln -sf "$p" "$UTILS/$u"
done
FENCE="$UTILS"

# --------------------------------------------------------------------- fixtures ---
PLAIN='not-a-key: fixture plaintext written by tests/test-decrypt-script.sh'
V="$T/vaults"; mkdir -p "$V"
printf '$ANSIBLE_VAULT;1.1;AES256\n%s\n' "$PLAIN" > "$V/ansible.vault"
printf 'age-encryption.org/v1\n%s\n'     "$PLAIN" > "$V/age.vault"
printf '%s\n'                            "$PLAIN" > "$V/not-a-vault.vault"

# run <stub-dir> <args...> — the script, on a fake machine, with no stdin.
run() {
  local stubdir="$1"; shift
  local home="$T/home-$RANDOM"
  mkdir -p "$home"
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$home" \
      /bin/bash "$SCRIPT" --skip-known-hosts "$@" </dev/null 2>&1 )
}
rc_of() {
  local stubdir="$1"; shift
  local home="$T/home-rc-$RANDOM"
  mkdir -p "$home"
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$home" \
      /bin/bash "$SCRIPT" --skip-known-hosts "$@" </dev/null >/dev/null 2>&1
    echo $? )
}

echo "decrypt_ssh_vault.sh"

echo "== the fence, asserted rather than assumed =="
# If either decryptor is reachable through the fenced PATH alone, every "the tool is
# absent" case below is meaningless — and would pass.
is "no age is reachable through the fence alone" "" \
   "$(PATH="$FENCE" /bin/bash -c 'command -v age' 2>/dev/null)"
is "nor any ansible-vault"                       "" \
   "$(PATH="$FENCE" /bin/bash -c 'command -v ansible-vault' 2>/dev/null)"
is "nor brew"                                    "" \
   "$(PATH="$FENCE" /bin/bash -c 'command -v brew' 2>/dev/null)"

echo "== an ansible-vault vault still opens exactly as it did =="
# The existing vault is this format and nothing about it was re-encrypted, so this is
# the case that must be indistinguishable from before the change.
: > "$PROBE_LOG"
out="$T/key-ansible"
is  "it succeeds"              "0" "$(rc_of "$BIN" --vault-file "$V/ansible.vault" --output-key "$out")"
has "through ansible-vault, to the named key path" "$(cat "$PROBE_LOG")" \
    "CALL ansible-vault decrypt $V/ansible.vault --output $out"
is  "the plaintext lands"      "$PLAIN" "$(cat "$out" 2>/dev/null)"
hasnt "and age is not called"  "$(cat "$PROBE_LOG")" "CALL age"
hasnt "nothing is installed"   "$(cat "$PROBE_LOG")" "CALL brew"

echo "== an age vault opens through the same entry point, no flag given =="
# Same script, same arguments, no new option. The only thing that differs is the
# vault's first line.
: > "$PROBE_LOG"
out="$T/key-age"
is  "it succeeds"              "0" "$(rc_of "$BIN" --vault-file "$V/age.vault" --output-key "$out")"
has "through age, input last as age takes it" "$(cat "$PROBE_LOG")" \
    "CALL age --decrypt --output $out $V/age.vault"
is  "the plaintext lands"      "$PLAIN" "$(cat "$out" 2>/dev/null)"
hasnt "and ansible-vault is not called" "$(cat "$PROBE_LOG")" "CALL ansible-vault"

echo "== an age vault does NOT drag ansible onto the machine =="
# This is the whole point of the ticket at this call site. Before the change the script
# demanded ansible-vault before it had looked at the file, so an age vault on a machine
# without ansible ran `brew install ansible` for a tool it would never call.
: > "$PROBE_LOG"
is  "it succeeds with no ansible-vault on PATH" "0" \
    "$(rc_of "$ONLY_AGE" --vault-file "$V/age.vault" --output-key "$T/key-only-age")"
hasnt "and brew was never asked to install anything" "$(cat "$PROBE_LOG")" "CALL brew"

echo "== a file that is not a vault reaches no decryptor =="
# The loosened side at this call site. A non-zero exit would also be produced by
# handing the file to a decryptor that rejected it, so the assertion is the empty
# probe log: the refusal happened before either tool was reached.
: > "$PROBE_LOG"
out="$T/key-nope"
is  "it refuses"               "2" "$(rc_of "$BIN" --vault-file "$V/not-a-vault.vault" --output-key "$out")"
is  "and no decryptor ran"     "" "$(grep -c '^CALL ' "$PROBE_LOG" | grep -v '^0$')"
is  "and no key was written"   "absent" "$([ -e "$out" ] && echo present || echo absent)"
has "while saying which file"  "$(run "$BIN" --vault-file "$V/not-a-vault.vault" --output-key "$out")" "not-a-vault.vault"

echo "== --vault-pass is an ansible-vault mechanism and says so =="
: > "$PROBE_LOG"
is  "it reaches ansible-vault" "0" \
    "$(rc_of "$BIN" --vault-file "$V/ansible.vault" --output-key "$T/key-pass" --vault-pass hunter2)"
has "as a password FILE, never on the command line" "$(cat "$PROBE_LOG")" "--vault-password-file"
hasnt "so the passphrase itself is in no argv"      "$(cat "$PROBE_LOG")" "hunter2"

: > "$PROBE_LOG"
res="$(run "$BIN" --vault-file "$V/age.vault" --output-key "$T/key-age-pass" --vault-pass hunter2)"
is  "an age vault refuses it rather than ignoring it" "4" \
    "$(rc_of "$BIN" --vault-file "$V/age.vault" --output-key "$T/key-age-pass2" --vault-pass hunter2)"
has "explaining that age asks interactively"          "$res" "interactively"
hasnt "and never echoing the passphrase"              "$res" "hunter2"

echo
echo "bootstrap_esetup_from_ssh_repo.sh — ensure_vault_tool only"

# SOURCED, which runs its definitions and its argument parsing and nothing else: the
# script's `main "$@"` is behind a `BASH_SOURCE == $0` guard. That guard is why this
# section can exist at all. Before it, sourcing the file ran the whole bootstrap —
# `git clone` and the installer — which is not a thing a test may do, so the function
# this change touched had no way to be reached.
#
# Asserted rather than assumed, because the guard is load-bearing and silent: if it
# ever goes, these cases stop being tests and become a machine setup.
boot() { # <stub-dir> <vault-file>
  local stubdir="$1" vault="$2"
  local home="$T/home-boot-$RANDOM"; mkdir -p "$home"
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$home" \
      /bin/bash -c '. "$1" --vault-file "$2"; ensure_vault_tool' \
        _ "$BOOTSTRAP" "$vault" </dev/null 2>&1 )
}

: > "$PROBE_LOG"
res="$(boot "$BIN" "$V/ansible.vault")"
hasnt "sourcing it does not start a bootstrap"  "$res" "Bootstrap started"
hasnt "nor clone anything"                      "$res" "Cloning"
hasnt "nor run the installer"                   "$(cat "$PROBE_LOG")" "CALL git clone"

: > "$PROBE_LOG"
boot "$ONLY_AGE" "$V/ansible.vault" >/dev/null
has "an ansible-vault vault with no ansible installs it" "$(cat "$PROBE_LOG")" "CALL brew install ansible"

# The case that was the whole point: an age vault on a machine with ansible and no
# age. Nothing is installed from here — putting `age` on the machine belongs to the
# init script that runs before this one — and the refusal names the tool.
: > "$PROBE_LOG"
res="$(boot "$ONLY_ANSIBLE" "$V/age.vault")"
hasnt "an age vault installs nothing"                   "$(cat "$PROBE_LOG")" "CALL brew"
has  "and refuses by naming the tool it needs"          "$res" "\`age\` is not installed"

: > "$PROBE_LOG"
boot "$BIN" "$V/ansible.vault" >/dev/null
hasnt "nothing is installed when the tool is already there" "$(cat "$PROBE_LOG")" "CALL brew"

# --skip-decrypt does NOT skip the install, which is the old behaviour kept on
# purpose. It means this script will not open the vault; it does not mean nothing on
# the machine ever will, and the step that opens the other vaults is a manual one
# somebody comes back to later. Discovering the tool missing then, while typing
# passphrases from memory, is the outcome this case exists to prevent.
: > "$PROBE_LOG"
( set +e
  PATH="$ONLY_AGE:$FENCE" HOME="$T/home-skip" \
    /bin/bash -c '. "$1" --vault-file "$2" --skip-decrypt; ensure_vault_tool' \
      _ "$BOOTSTRAP" "$V/ansible.vault" </dev/null >/dev/null 2>&1 )
has "--skip-decrypt still installs the tool the vault needs" "$(cat "$PROBE_LOG")" \
    "CALL brew install ansible"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
