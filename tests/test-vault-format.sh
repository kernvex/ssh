#!/usr/bin/env bash
# The contract of vault-open.sh, pinned in both directions.
#
#   ./tests/test-vault-format.sh     exit 0 = pass
#
# THIS FILE IS VENDORED. It is byte-identical in every repo that carries a copy of
# `vault-open.sh`, and it finds the helper beside itself rather than at a fixed path,
# so one file tests every copy. Change it in the canonical repo and re-copy; a copy
# that drifted is a copy whose behaviour nobody checked.
#
# WHAT IS PINNED, and why both directions matter. The helper decides which of two
# encryption formats a vault uses by reading its first line. That decision has two
# failure directions and a test for one is satisfied by the other going wrong:
#
#   TOO LOOSE — detection treats a file it does not recognise as one of the formats
#   and hands it to a decryptor anyway. The file that lands in a vault directory by
#   accident is a PLAINTEXT PRIVATE KEY, and the one thing that must never happen to
#   it is being passed to a tool that writes its "decryption" somewhere else. So the
#   loose side is pinned by asserting NO DECRYPTOR WAS CALLED AT ALL, not merely that
#   the run failed: a fall-through to a decryptor that happens to refuse the file
#   reports the same exit code and is a different program.
#
#   TOO TIGHT — detection stops recognising a header that is in use. Every vault in
#   existence carries the ansible-vault header, so tightening that one away breaks a
#   restore on a machine with no other copy of the key; tightening the `age` one away
#   silently un-ships the format this change exists to add. Both are pinned by name.
#
# Hermetic. Every decryptor the helper can reach is a stub in a temp directory, PATH
# is replaced rather than prepended, HOME is redirected, and every fixture vault is
# minted here from obvious dummy text. No real vault is read, no real key is written,
# no passphrase is involved and no packet leaves. The half this cannot test is the
# cryptography, which belongs to `ansible-vault` and to `age` and is unchanged by
# anything in this repo.
#
# Portability: bash 3.2, the macOS system bash. No `declare -A`, no `mapfile`.
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -P "$HERE/.." && pwd)"

# The helper sits at the root of some repos and under tools/ in others. Both places are
# tried so this file needs no per-repo edit — which is what lets it be vendored
# byte-identical.
HELPER=""
for cand in "$ROOT/vault-open.sh" "$ROOT/tools/vault-open.sh"; do
  [ -r "$cand" ] && { HELPER="$cand"; break; }
done
[ -n "$HELPER" ] || { echo "cannot find vault-open.sh above the tests"; echo "0 passed, 1 failed"; exit 1; }

# Normalised through `cd -P`: on macOS $TMPDIR is under /var, a symlink to /private/var,
# and an assertion on an exact logged path would otherwise compare two spellings of one
# file and report a bug in the helper.
T="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n    expected: %s\n    actual:   %s\n' "$1" "$2" "$3"; }
is()   { [ "$2" = "$3" ] && pass || bad "$1" "$2" "$3"; }
has()  { case "$2" in *"$3"*) pass ;; *) bad "$1" "contains $3" "$2" ;; esac; }
hasnt(){ case "$2" in *"$3"*) bad "$1" "must not contain $3" "$2" ;; *) pass ;; esac; }

# ------------------------------------------------------------------------ stubs ---
# Stand-ins for the two decryptors, so the SHAPE OF THE INVOCATION is what is tested:
# which file is read, which file is written, and what is done with the result. Each
# logs its argv to $PROBE_LOG and writes the fixture's plaintext. Neither ever sees a
# passphrase, because the fixtures are not encrypted.
#
# $STUB_FAIL is a space-separated list of vault BASENAMES the stub must fail on. The
# two stubs fail DIFFERENTLY on purpose, because the real tools do:
#
#   ansible-vault  writes no output file at all, which is what every caller downstream
#                  relies on when it decides whether a key is there
#   age            "partial output might still be generated ... No unauthenticated
#                  output is ever released" (age(1)), so a failed run CAN leave a file
#
# That asymmetry is the whole reason the helper cleans up after `age` and not after
# ansible-vault, and a stub that failed identically would make the cleanup untestable.
make_stubs() { # <dir>
  local dir="$1"
  mkdir -p "$dir"

  cat > "$dir/ansible-vault" <<'ANSIBLE'
#!/usr/bin/env bash
set -u
log="${PROBE_LOG:-/dev/null}"
{ printf 'CALL ansible-vault'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$log"
[ "${1:-}" = "decrypt" ] || exit 2
src="${2:-}"; [ -n "$src" ] || exit 2
shift 2
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --output) out="${2:-}"; shift 2 ;;
    --vault-password-file) shift 2 ;;
    *) exit 2 ;;
  esac
done
[ -n "$out" ] || exit 2
case " ${STUB_FAIL:-} " in *" $(basename "$src") "*) exit 1 ;; esac
# The real tool removes what is there and creates its output 0600, whatever the umask.
rm -f "$out"; ( umask 077; : > "$out" )
mode="$(/bin/ls -l "$out")"; printf 'CREATED %s\n' "${mode:0:10}" >> "$log"
tail -n +2 "$src" > "$out" || exit 1
ANSIBLE
  chmod +x "$dir/ansible-vault"

  cat > "$dir/age" <<'AGE'
#!/usr/bin/env bash
set -u
log="${PROBE_LOG:-/dev/null}"
{ printf 'CALL age'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$log"
[ "${1:-}" = "--decrypt" ] || exit 2
shift
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --output) out="${2:-}"; shift 2 ;;
    -*) exit 2 ;;
    *) src="$1"; shift ;;
  esac
done
[ -n "${src:-}" ] || exit 2
[ -n "$out" ] || exit 2
# The real tool opens its output with no mode of its own, so the umask decides, and an
# output that is already there keeps the mode it has.
: > "$out"
mode="$(/bin/ls -l "$out")"; printf 'CREATED %s\n' "${mode:0:10}" >> "$log"
case " ${STUB_FAIL:-} " in
  # Leaves a half-written output behind, as the real tool is documented to be able to.
  *" $(basename "$src") "*) printf 'partial' > "$out"; exit 1 ;;
esac
tail -n +2 "$src" > "$out" || exit 1
AGE
  chmod +x "$dir/age"
}

# --------------------------------------------------------------------- fixtures ---
# A vault in each format: the real header line, then obvious dummy text the stubs hand
# back as the "plaintext". No BEGIN/END armour on the payload and no base64 — nothing
# in this file or copied out of it should ever be mistakable for a key.
PLAIN='not-a-key: fixture plaintext written by tests/test-vault-format.sh'

mint() { # <path> <header line>
  printf '%s\n%s\n' "$2" "$PLAIN" > "$1"
}

V="$T/vaults"; mkdir -p "$V"
mint "$V/ansible.vault"     '$ANSIBLE_VAULT;1.1;AES256'
mint "$V/labelled.vault"    '$ANSIBLE_VAULT;1.2;AES256;prod'
mint "$V/age-binary.vault"  'age-encryption.org/v1'
mint "$V/age-armored.vault" '-----BEGIN AGE ENCRYPTED FILE-----'
printf '%s\n' "$PLAIN" > "$V/headerless.vault"
printf 'something else\n%s\n' 'age-encryption.org/v1' > "$V/header-on-line-2.vault"
printf 'prefixed $ANSIBLE_VAULT;1.1;AES256\n' > "$V/header-mid-line.vault"
: > "$V/empty.vault"

BIN="$T/bin"; make_stubs "$BIN"
ONLY_AGE="$T/bin-age-only"; mkdir -p "$ONLY_AGE"; cp "$BIN/age" "$ONLY_AGE/age"
ONLY_ANSIBLE="$T/bin-ansible-only"; mkdir -p "$ONLY_ANSIBLE"; cp "$BIN/ansible-vault" "$ONLY_ANSIBLE/ansible-vault"
NEITHER="$T/bin-neither"; mkdir -p "$NEITHER"

# ------------------------------------------------------------------------ utils ---
# THE WHOLE PATH is the stub directory plus this one, which holds a symlink per
# utility the helper and the stubs actually call — and nothing else. Prepending to the
# real PATH would not do: every case below about a tool being ABSENT would then be
# measuring whether this machine happens to have it, and on a Linux box where `age`
# installs to /usr/bin those cases would silently start finding the real binary and
# passing for the wrong reason. The list is explicit so that adding an external call
# to the helper fails here rather than reaching whatever is installed.
UTILS="$T/utils"; mkdir -p "$UTILS"
# `bash` is on the list because the stubs' `#!/usr/bin/env bash` shebang resolves the
# interpreter through PATH, so without it a stub is unrunnable and every dispatch case
# fails for a reason that has nothing to do with the helper.
for u in bash rm basename tail; do
  p="$(command -v "$u" 2>/dev/null)"
  [ -n "$p" ] || { echo "cannot find \`$u\` to build a fenced PATH"; echo "0 passed, 1 failed"; exit 1; }
  ln -sf "$p" "$UTILS/$u"
done
FENCE="$UTILS"

PROBE_LOG="$T/probe.log"; : > "$PROBE_LOG"
export PROBE_LOG

# run <stub-dir> <function> <args...>
# `/bin/bash` by absolute path, because the PATH handed to it does not contain a
# shell and a bare `bash` would be looked up in the caller's.
run() {
  local stubdir="$1"; shift
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$T/home" \
      /bin/bash -c '. "$1" || exit 90; shift; "$@"' _ "$HELPER" "$@" 2>&1 )
}
rc_of() {
  local stubdir="$1"; shift
  ( set +e
    PATH="$stubdir:$FENCE" HOME="$T/home" \
      /bin/bash -c '. "$1" || exit 90; shift; "$@"' _ "$HELPER" "$@" >/dev/null 2>&1
    echo $? )
}
mkdir -p "$T/home"

# The fence, asserted rather than assumed. If either decryptor is reachable through it,
# every "the tool is absent" case below is meaningless, and it would pass.
is "no age is reachable through the fence alone" "" \
   "$(PATH="$FENCE" /bin/bash -c 'command -v age' 2>/dev/null)"
is "nor any ansible-vault"                       "" \
   "$(PATH="$FENCE" /bin/bash -c 'command -v ansible-vault' 2>/dev/null)"

echo "== vault_format: every header in use is recognised (the TIGHTENED side) =="
# If detection is tightened to drop one of these, the matching case here goes red and
# names the format that stopped working. Every vault that exists today is the first
# one; the other two are the format being added beside it.
is "the ansible-vault header resolves to ansible-vault" \
   "ansible-vault" "$(run "$BIN" vault_format "$V/ansible.vault")"
is "a labelled ansible-vault header still resolves to ansible-vault" \
   "ansible-vault" "$(run "$BIN" vault_format "$V/labelled.vault")"
is "the age version line resolves to age" \
   "age" "$(run "$BIN" vault_format "$V/age-binary.vault")"
is "the age armor header resolves to age" \
   "age" "$(run "$BIN" vault_format "$V/age-armored.vault")"

echo "== vault_format: nothing else is recognised (the LOOSENED side) =="
# A file in a vault directory that is not a vault is a plaintext private key. These
# cases are what stand between it and a decryptor.
is "a headerless file is refused"            "2" "$(rc_of "$BIN" vault_format "$V/headerless.vault")"
is "an empty file is refused"                "2" "$(rc_of "$BIN" vault_format "$V/empty.vault")"
is "a header on line 2 is refused"           "2" "$(rc_of "$BIN" vault_format "$V/header-on-line-2.vault")"
is "a header mid-line is refused"            "2" "$(rc_of "$BIN" vault_format "$V/header-mid-line.vault")"
is "a file that is not there is refused"     "2" "$(rc_of "$BIN" vault_format "$V/nope.vault")"
is "a refused file names no format on stdout" "" \
   "$(PATH="$BIN:$FENCE" /bin/bash -c '. "$1" >/dev/null 2>&1; shift; vault_format "$@" 2>/dev/null' _ "$HELPER" "$V/headerless.vault")"
has "the refusal says which file"            "$(run "$BIN" vault_format "$V/headerless.vault")" "headerless.vault"

echo "== vault_decrypt: the detected format picks the tool, and only that tool runs =="
: > "$PROBE_LOG"
out="$T/home/out-ansible"
is "an ansible-vault vault decrypts"  "0" "$(rc_of "$BIN" vault_decrypt "$V/ansible.vault" "$out")"
has "through ansible-vault, to the named output" "$(cat "$PROBE_LOG")" \
    "CALL ansible-vault decrypt $V/ansible.vault --output $out"
hasnt "and age is never called for it"  "$(cat "$PROBE_LOG")" "CALL age"
is "the plaintext lands"               "$PLAIN" "$(cat "$out" 2>/dev/null)"

: > "$PROBE_LOG"
out="$T/home/out-age"
is "an age vault decrypts"             "0" "$(rc_of "$BIN" vault_decrypt "$V/age-binary.vault" "$out")"
has "through age, to the named output" "$(cat "$PROBE_LOG")" \
    "CALL age --decrypt --output $out $V/age-binary.vault"
hasnt "and ansible-vault is never called for it" "$(cat "$PROBE_LOG")" "CALL ansible-vault"
is "the plaintext lands"               "$PLAIN" "$(cat "$out" 2>/dev/null)"

: > "$PROBE_LOG"
out="$T/home/out-armored"
is "an armored age vault decrypts"     "0" "$(rc_of "$BIN" vault_decrypt "$V/age-armored.vault" "$out")"
has "through age"                      "$(cat "$PROBE_LOG")" "CALL age --decrypt --output $out"

echo "== vault_decrypt: an unrecognised file reaches NO decryptor =="
# The loosened-side guard that matters. Asserting a non-zero exit is not enough: the
# real ansible-vault refuses a plaintext file too, so a fall-through would pass that.
# The probe log holding no CALL line is what says the refusal was the helper's.
: > "$PROBE_LOG"
out="$T/home/out-headerless"
is "a headerless file is refused"      "2" "$(rc_of "$BIN" vault_decrypt "$V/headerless.vault" "$out")"
is "and NO decryptor was invoked"      "" "$(grep -c '^CALL ' "$PROBE_LOG" | grep -v '^0$')"
is "and nothing was written"           "absent" "$([ -e "$out" ] && echo present || echo absent)"

echo "== vault_decrypt: only the detected format's tool has to be installed =="
# Before this, a vault directory holding one `age` vault still demanded ansible on the
# machine, which is the dependency this change exists to drop.
: > "$PROBE_LOG"
is "an age vault opens with no ansible-vault on PATH" \
   "0" "$(rc_of "$ONLY_AGE" vault_decrypt "$V/age-binary.vault" "$T/home/out-only-age")"
is "an ansible-vault vault opens with no age on PATH" \
   "0" "$(rc_of "$ONLY_ANSIBLE" vault_decrypt "$V/ansible.vault" "$T/home/out-only-ansible")"

: > "$PROBE_LOG"
is "a missing age refuses"             "3" "$(rc_of "$ONLY_ANSIBLE" vault_decrypt "$V/age-binary.vault" "$T/home/x1")"
has "naming the tool"                  "$(run "$ONLY_ANSIBLE" vault_decrypt "$V/age-binary.vault" "$T/home/x1")" "age"
is "and ansible-vault is not reached for it" "" "$(grep -c '^CALL ansible-vault' "$PROBE_LOG" | grep -v '^0$')"

: > "$PROBE_LOG"
is "a missing ansible-vault refuses"   "3" "$(rc_of "$ONLY_AGE" vault_decrypt "$V/ansible.vault" "$T/home/x2")"
has "naming the tool"                  "$(run "$ONLY_AGE" vault_decrypt "$V/ansible.vault" "$T/home/x2")" "ansible-vault"
is "and age is not reached for it"     "" "$(grep -c '^CALL age' "$PROBE_LOG" | grep -v '^0$')"
is "neither tool installed refuses"    "3" "$(rc_of "$NEITHER" vault_decrypt "$V/ansible.vault" "$T/home/x3")"

echo "== vault_decrypt: never the in-place form =="
# `ansible-vault decrypt <file>` with no --output writes the PLAINTEXT BACK OVER THE
# VAULT, which on a real machine commits a private key. `age --decrypt <file>` with no
# --output sends it to standard output, where it lands in a log or a scrollback. Both
# are one dropped argument away, so the output flag is pinned on every call shape.
: > "$PROBE_LOG"
rc_of "$BIN" vault_decrypt "$V/ansible.vault" "$T/home/o1" >/dev/null
rc_of "$BIN" vault_decrypt "$V/age-binary.vault" "$T/home/o2" >/dev/null
rc_of "$BIN" vault_decrypt "$V/age-armored.vault" "$T/home/o3" >/dev/null
is "every call carried an output flag" "" "$(grep '^CALL ' "$PROBE_LOG" | grep -v -- ' --output ' )"
is "three calls, one per vault"        "3" "$(grep -c '^CALL ' "$PROBE_LOG")"

echo "== vault_decrypt: a passphrase file is an ansible-vault-only mechanism =="
# `ansible-vault` takes --vault-password-file. `age` itself has no flag and no
# environment variable for a passphrase: "the passphrase will be requested
# interactively", says age(1). A first-party plugin does offer a way round the prompt,
# and the helper deliberately does not use it. So a passphrase file for an age vault is
# refused. Silently dropping it would prompt instead, which is the shape that hangs an
# unattended run.
: > "$PROBE_LOG"
pf="$T/home/pass"; printf 'not-a-real-passphrase' > "$pf"
is "ansible-vault takes the passphrase file" \
   "0" "$(rc_of "$BIN" vault_decrypt "$V/ansible.vault" "$T/home/o4" "$pf")"
has "and it reaches the tool"          "$(cat "$PROBE_LOG")" "--vault-password-file $pf"

: > "$PROBE_LOG"
is "age refuses a passphrase file"     "4" "$(rc_of "$BIN" vault_decrypt "$V/age-binary.vault" "$T/home/o5" "$pf")"
is "without invoking anything"         "" "$(grep -c '^CALL ' "$PROBE_LOG" | grep -v '^0$')"
has "and says why"                     "$(run "$BIN" vault_decrypt "$V/age-binary.vault" "$T/home/o5" "$pf")" "interactively"
hasnt "never echoing the passphrase file's contents" \
      "$(run "$BIN" vault_decrypt "$V/age-binary.vault" "$T/home/o5" "$pf")" "not-a-real-passphrase"

echo "== vault_decrypt: a failed decrypt leaves no usable half-file =="
# The two tools differ here and the helper closes the gap. ansible-vault writes no
# output on failure. age(1) says partial output might still be generated, so the
# helper removes it: a half-written private key at the declared path is worse than
# none, because `restore` and ssh both read "there is a key there".
: > "$PROBE_LOG"
out="$T/home/out-failed-ansible"
is "a failed ansible-vault decrypt reports failure" \
   "1" "$(STUB_FAIL="ansible.vault" rc_of "$BIN" vault_decrypt "$V/ansible.vault" "$out")"
is "and left nothing behind"           "absent" "$([ -e "$out" ] && echo present || echo absent)"

out="$T/home/out-failed-age"
is "a failed age decrypt reports failure" \
   "1" "$(STUB_FAIL="age-binary.vault" rc_of "$BIN" vault_decrypt "$V/age-binary.vault" "$out")"
is "and the partial output is removed" "absent" "$([ -e "$out" ] && echo present || echo absent)"

echo "== vault_decrypt: the key is never readable by anyone else, not even for a moment =="
# THE MODE AS THE FILE IS CREATED, recorded by the stub before it writes a byte. A mode
# set afterwards leaves a gap, and a run killed inside it leaves a key open to the whole
# machine. The umask is set here, so that a strict one in the caller's shell cannot pass
# this for the helper.
created() { # <vault> <output>
  : > "$PROBE_LOG"
  ( umask 022; rc_of "$BIN" vault_decrypt "$1" "$2" >/dev/null )
  sed -n 's/^CREATED //p' "$PROBE_LOG"
}
is "age creates the key 0600"           "-rw-------" "$(created "$V/age-binary.vault" "$T/home/m-age")"
is "and so does ansible-vault, as it always did" \
   "-rw-------" "$(created "$V/ansible.vault" "$T/home/m-ansible")"
# The helper is sourced, so a umask it changed would go on applying to its caller.
is "while the caller's own umask is left as it was" "0022" \
   "$( umask 022; PATH="$BIN:$FENCE" /bin/bash -c '. "$1"; vault_decrypt "$2" "$3" >/dev/null 2>&1; umask' \
       _ "$HELPER" "$V/age-binary.vault" "$T/home/m-umask")"

echo "== the contract marker =="
# The copies of this helper are kept byte-identical. The marker is what a reviewer of
# one repo can see: a change to the contract has to bump it, and a bump that did not
# travel is a copy left behind.
is "the helper declares its contract version" "1" "$(run "$BIN" vault_open_contract)"

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
