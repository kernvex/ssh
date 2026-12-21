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
# is NEVER run whole — it clones a repo and runs an installer. It is sourced in a
# subshell, which runs its argument loop and not its `main`, and the two functions that
# deal with the vault are called from there: `ensure_vault_tool` and `decrypt_key`.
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
# `mktemp` is on this list and NOT on the fenced one below, which is the whole of how
# "no temporary password file is written" is asserted. Nothing in either script calls
# it any more; a stub that only logs makes a caller that comes back say so by name,
# where an absent `mktemp` would only make the run die somewhere unhelpful.
for tool in ansible-vault age brew ssh-keygen ssh-keyscan ssh mktemp; do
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
cp "$BIN/age" "$BIN/brew" "$BIN/ssh-keygen" "$BIN/ssh-keyscan" "$BIN/ssh" "$BIN/mktemp" "$ONLY_AGE/"
ONLY_ANSIBLE="$T/bin-ansible-only"; mkdir -p "$ONLY_ANSIBLE"
cp "$BIN/ansible-vault" "$BIN/brew" "$BIN/ssh-keygen" "$BIN/ssh-keyscan" "$BIN/ssh" "$BIN/mktemp" "$ONLY_ANSIBLE/"

# A machine with neither decryptor and no Homebrew, and one whose Homebrew fails.
NO_TOOLS="$T/bin-no-tools"; mkdir -p "$NO_TOOLS"
cp "$BIN/ssh-keygen" "$BIN/ssh-keyscan" "$BIN/ssh" "$BIN/mktemp" "$NO_TOOLS/"
BREW_FAILS="$T/bin-brew-fails"; mkdir -p "$BREW_FAILS"
cp "$NO_TOOLS"/* "$BIN/brew" "$BREW_FAILS/"
echo 'exit 1' >> "$BREW_FAILS/brew"

# THE WHOLE PATH is a stub directory plus this one, which holds a symlink per utility
# the scripts under test actually call, and nothing else. Prepending to the real PATH
# would not do: every case about a tool being ABSENT would then be measuring what this
# machine happens to have, and on a Linux box where `age` installs to /usr/bin those
# cases would quietly start finding the real binary and passing for the wrong reason.
# `bash` is on the list because the stubs' `#!/usr/bin/env bash` shebang resolves the
# interpreter through PATH.
UTILS="$T/utils"; mkdir -p "$UTILS"
for u in bash dirname basename tail mkdir chmod rm touch grep cat; do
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
# The same, without `--skip-known-hosts` injected, for the one case whose subject is
# the known_hosts path itself. Every other case wants that flag, which is exactly why
# the branch that reads `--known-hosts` had no test until this one.
rc_raw() {
  local stubdir="$1"; shift
  local home="$T/home-raw-$RANDOM"
  mkdir -p "$home"
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$home" \
      /bin/bash "$SCRIPT" "$@" </dev/null >/dev/null 2>&1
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
# The WHOLE log, not a prefix of it. A containment check passes an invocation that
# carries extra arguments after the ones named — a reinstated `--vault-password-file`
# among them — so the thing that was deleted could come back under this assertion.
is  "through ansible-vault, to the named key path, and with nothing else appended" \
    "CALL ansible-vault decrypt $V/ansible.vault --output $out" "$(cat "$PROBE_LOG")"
is  "the plaintext lands"      "$PLAIN" "$(cat "$out" 2>/dev/null)"
hasnt "and age is not called"  "$(cat "$PROBE_LOG")" "CALL age"
hasnt "nothing is installed"   "$(cat "$PROBE_LOG")" "CALL brew"

echo "== an age vault opens through the same entry point, no flag given =="
# Same script, same arguments, no new option. The only thing that differs is the
# vault's first line.
: > "$PROBE_LOG"
out="$T/key-age"
is  "it succeeds"              "0" "$(rc_of "$BIN" --vault-file "$V/age.vault" --output-key "$out")"
is  "through age, input last as age takes it, and with nothing else appended" \
    "CALL age --decrypt --output $out $V/age.vault" "$(cat "$PROBE_LOG")"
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

echo "== a missing tool is exit 3, and a missing \`age\` says which script installs it =="
# The helper's own scheme: 3 is a tool to install, 1 is a passphrase to type again.
: > "$PROBE_LOG"
res="$(run "$ONLY_ANSIBLE" --vault-file "$V/age.vault" --output-key "$T/key-no-age")"
is  "a missing age exits 3"    "3" "$(rc_of "$ONLY_ANSIBLE" --vault-file "$V/age.vault" --output-key "$T/key-no-age")"
has "pointing at init.sh"      "$res" "init.sh"
hasnt "and installs nothing"   "$(cat "$PROBE_LOG")" "CALL brew"
is  "a missing ansible-vault with no Homebrew exits 3" "3" \
    "$(rc_of "$NO_TOOLS" --vault-file "$V/ansible.vault" --output-key "$T/key-no-ansible")"
is  "and so does one Homebrew could not install" "3" \
    "$(rc_of "$BREW_FAILS" --vault-file "$V/ansible.vault" --output-key "$T/key-brew-fails")"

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

echo "== a passphrase cannot be handed to this script at all =="
# The LOOSENED side of the deletion, and the fixture it runs on is the whole of why it
# bites. On the ansible-vault vault a re-accepted `--vault-pass` SUCCEEDS and writes a
# key, so every assertion here flips. On the age vault it would exit non-zero anyway —
# the shared helper refuses a passphrase file for that format on its own account — so
# the same case driven there would stay green with the footgun back in place.
: > "$PROBE_LOG"
out="$T/key-vault-pass"
res="$(run "$BIN" --vault-file "$V/ansible.vault" --output-key "$out" --vault-pass hunter2)"
is  "the flag is refused"       "1" \
    "$(rc_of "$BIN" --vault-file "$V/ansible.vault" --output-key "$out" --vault-pass hunter2)"
has "by name, as an unknown argument" "$res" "Unknown arg: --vault-pass"
is  "and no decryptor ran"      "" "$(grep -c '^CALL ' "$PROBE_LOG" | grep -v '^0$')"
is  "and no key was written"    "absent" "$([ -e "$out" ] && echo present || echo absent)"
# The passphrase is the argument after the flag and the refusal prints the flag, so the
# one thing a refusal must still not do is read the secret back out. Literal, as
# negative assertions are.
hasnt "and the passphrase is in nothing it printed" "$res" "hunter2"

echo "== and no temporary password file is minted on any path =="
# The branch that is gone wrote the passphrase into a file under $TMPDIR and chmod'd
# it, which is a shorter-lived `ps` with the same readers. `mktemp` is stubbed rather
# than merely unreachable, so this says what the script decided and not what the fence
# happened to reach. The succeeding path is asserted too: the file could come back
# without the flag, fed from an environment variable instead.
: > "$PROBE_LOG"
is  "the path that succeeds mints none" "0" \
    "$(rc_of "$BIN" --vault-file "$V/ansible.vault" --output-key "$T/key-no-tmp")"
hasnt "no temporary file is created"    "$(cat "$PROBE_LOG")" "CALL mktemp"
: > "$PROBE_LOG"
rc_of "$BIN" --vault-file "$V/ansible.vault" --output-key "$T/key-no-tmp2" --vault-pass hunter2 >/dev/null
hasnt "nor on the path that refuses"    "$(cat "$PROBE_LOG")" "CALL mktemp"

echo "== the flags either side of the deleted one still work =="
# The TIGHTENED side. `--vault-pass` came out of the middle of that argument loop, and
# `--known-hosts` beside it was reached by no case at all: `run` and `rc_of` inject
# `--skip-known-hosts` into every one of them, and `--help` was reached by none. A
# deletion that took a neighbour with it left this suite green.
: > "$PROBE_LOG"
kh="$T/known_hosts"
is  "--known-hosts is still parsed" "0" \
    "$(rc_raw "$BIN" --vault-file "$V/ansible.vault" --output-key "$T/key-kh" --known-hosts "$kh")"
has "and the file it names is the one github.com is looked up in" "$(cat "$PROBE_LOG")" \
    "CALL ssh-keygen -F github.com -f $kh"

help="$(run "$BIN" --help)"
is  "--help still exits 0"       "0" "$(rc_of "$BIN" --help)"
has "listing the vault file"     "$help" "--vault-file"
has "the output key"             "$help" "--output-key"
has "and the known_hosts pair"   "$help" "--skip-known-hosts"
# The README announces the removal and therefore names the flag; the help text is the
# surface that must no longer advertise it.
hasnt "while advertising no passphrase flag" "$help" "vault-pass"

echo
echo "bootstrap_esetup_from_ssh_repo.sh — argument handling and the forwarded call"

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

# boot_rc, for the cases whose subject is the argument loop rather than a function:
# that loop runs on `source`, so a refusal is reachable without `main`.
boot_rc() { # <stub-dir> <args...>
  local stubdir="$1"; shift
  local home="$T/home-brc-$RANDOM"; mkdir -p "$home"
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$home" \
      /bin/bash -c 'b="$1"; shift; . "$b" "$@"' _ "$BOOTSTRAP" "$@" </dev/null >/dev/null 2>&1
    echo $? )
}
boot_out() { # the same, printing what it said
  local stubdir="$1"; shift
  local home="$T/home-bout-$RANDOM"; mkdir -p "$home"
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$home" \
      /bin/bash -c 'b="$1"; shift; . "$b" "$@"' _ "$BOOTSTRAP" "$@" </dev/null 2>&1 )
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
has  "and the script that installs it"                  "$res" "init.sh"
boot_tool_rc() { # <stub-dir> <vault-file>
  ( boot "$1" "$2" >/dev/null; echo $? )
}
is   "with the helper's code for a missing tool"        "3" "$(boot_tool_rc "$ONLY_ANSIBLE" "$V/age.vault")"
is   "which a failed Homebrew install gets too"         "3" "$(boot_tool_rc "$BREW_FAILS" "$V/ansible.vault")"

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

echo "== it takes no passphrase to forward =="
# The LOOSENED side here. This script's own flag put the secret on the command line of a
# process that runs for the whole setup, and it is gone too.
res="$(boot_out "$BIN" --vault-file "$V/ansible.vault" --vault-pass hunter2)"
is  "the flag is refused"              "1" \
    "$(boot_rc "$BIN" --vault-file "$V/ansible.vault" --vault-pass hunter2)"
has "by name, as an unknown argument"  "$res" "Unknown arg: --vault-pass"
hasnt "and the passphrase is in nothing it printed" "$res" "hunter2"

help="$(boot_out "$BIN" --help)"
is  "--help still exits 0"             "0" "$(boot_rc "$BIN" --help)"
has "listing the esetup directory"     "$help" "--esetup-dir"
has "the vault file"                   "$help" "--vault-file"
has "the output key"                   "$help" "--output-key"
has "and both skips"                   "$help" "--skip-setup"
hasnt "while advertising no passphrase flag" "$help" "vault-pass"
# --esetup-dir can name a checkout that already exists. The help says what happens to
# one, in both shapes: a `.git` directory is offered for replacement and kept by
# default, and a `.git` file (a submodule, a linked worktree) stops the clone.
has "an existing checkout is kept by default"  "$help" "default No"
has "and a .git file stops the run"           "$help" "DIR/.git is a file"

echo "== and the call it forwards carries the vault and the key path, and nothing else =="
# The TIGHTENED side, and the only case that sees the forwarded argv. A STAGED copy,
# because decrypt_key resolves the decryptor beside the bootstrap rather than through
# PATH, so a fake decryptor has to be beside a copy of the script. `env -i` because
# the script reads ESETUP_SSH_IDENTITY from the environment: inherited, this machine's
# own value would decide where the test believes the key goes.
STAGE="$T/stage"; mkdir -p "$STAGE"
cp "$BOOTSTRAP" "$ROOT/vault-open.sh" "$STAGE/"
cat > "$STAGE/decrypt_ssh_vault.sh" <<'D'
#!/usr/bin/env bash
{ printf 'CALL decrypt'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "${PROBE_LOG:-/dev/null}"
D
chmod +x "$STAGE/decrypt_ssh_vault.sh"
STAGED_BOOT="$STAGE/$(basename "$BOOTSTRAP")"

: > "$PROBE_LOG"
( set +e
  env -i PATH="$BIN:$FENCE" HOME="$T/home-fwd" PROBE_LOG="$PROBE_LOG" \
    /bin/bash -c 'b="$1"; shift; . "$b" "$@"; decrypt_key' \
      _ "$STAGED_BOOT" --vault-file "$V/ansible.vault" --output-key "$T/key-fwd" \
      </dev/null >/dev/null 2>&1 )
is "exactly the vault and the key path reach the decryptor" \
   "CALL decrypt --vault-file $V/ansible.vault --output-key $T/key-fwd" "$(cat "$PROBE_LOG")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
