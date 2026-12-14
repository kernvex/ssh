#!/usr/bin/env bash
# init.sh, driven end to end against staged copies of this repo.
#
#   ./tests/test-init-script.sh        exit 0 = pass
#
# NOTHING HERE TOUCHES THE REAL MACHINE, and that is the first thing to read rather
# than a footnote, because an unmodified `init.sh` run against this machine would:
#
#   - install Homebrew, by downloading and running an installer as the live user;
#   - `brew install age`, or `sudo apt-get install age`;
#   - read ./id_ed25519.vault, the real encrypted personal bootstrap key;
#   - write a decrypted private key into the real ~/.ssh.
#
# That has already gone wrong once in this repo's history with a different script, so
# the containment is enforced rather than remembered. Every spawn goes through `spawn`
# below and nothing else in this file names init.sh, sets HOME, or calls `script`:
#
#   - the environment starts from `/usr/bin/env -i`, so an ambient
#     ESETUP_SSH_IDENTITY cannot point the output key back at the real ~/.ssh even
#     though HOME has been redirected;
#   - HOME is a fresh directory under the per-run temp root, and `spawn` ABORTS THE
#     WHOLE SUITE if it is ever this machine's own home or anything outside that root;
#   - PATH is REPLACED by a stub directory plus a fenced directory holding one symlink
#     per utility these scripts call, so the real brew, the real age, the real
#     ansible-vault and the real curl are unreachable on any machine rather than only
#     on one where they happen not to be installed;
#   - the two paths init.sh resolves absolutely — /etc/os-release and the Homebrew
#     prefix — are redirected to temp paths through the seams init.sh exposes for
#     exactly that purpose, because a PATH fence does not fence an absolute path;
#   - init.sh is NEVER run from this repo. Every run is a STAGED COPY under the temp
#     root, carrying a fixture vault minted here from obvious dummy text, and `spawn`
#     aborts if the staged directory is the repo. init.sh has no --vault-file flag by
#     design, so a run of the real file would open the real vault;
#   - the working directory is a fresh temp directory per run and never inherited,
#     because tests/run-all.sh cd's to the repo root and the vault-path cases are
#     precisely the ones a leaked working directory would aim at the real vault;
#   - every spawn is under a watchdog. A mutation that reintroduces a blocking read
#     hangs rather than fails, and tests/run-all.sh has no timeout of its own.
#
# A terminal is allocated with script(1) rather than faked, because the gate under test
# is `[ -t 0 ]` and there is no flag to climb over it with — which is the point of the
# gate. The wrapper's own claim is asserted before anything relies on it.
#
# Portability: bash 3.2, the macOS system bash.
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -P "$HERE/.." && pwd)"
REAL_HOME="$HOME"

for f in init.sh decrypt_ssh_vault.sh vault-open.sh; do
  [ -f "$ROOT/$f" ] || { echo "cannot find $f above the tests"; echo "0 passed, 1 failed"; exit 1; }
done

T="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$T"' EXIT
# Command lines are assembled by concatenation for the Linux script(1) form, which
# takes one string. Whitespace in the temp root would make that assembly wrong in a
# way that looks like a test failure rather than a harness failure.
case "$T" in *[[:space:]]*) echo "temp root contains whitespace: $T"; echo "0 passed, 1 failed"; exit 1 ;; esac

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n    expected: %s\n    actual:   %s\n' "$1" "$2" "$3"; }
is()   { [ "$2" = "$3" ] && pass || bad "$1" "$2" "$3"; }
has()  { case "$2" in *"$3"*) pass ;; *) bad "$1" "contains $3" "$2" ;; esac; }
hasnt(){ case "$2" in *"$3"*) bad "$1" "must not contain $3" "$2" ;; *) pass ;; esac; }
absent(){ is "$1" "absent" "$([ -e "$2" ] && echo present || echo absent)"; }

PROBE_LOG="$T/probe.log"; : > "$PROBE_LOG"

# EVERY RUN OF init.sh NOW NAMES THE KIND OF MACHINE IT IS ON, and there is no default.
# The cases below are machine-layer cases, so they declare `unmanaged`: the declaration
# that goes on to install and restore. It is written at every call site rather than
# defaulted inside `reset_spawn`, because a harness that supplied one would hide the
# case asserting that a run which declares nothing refuses.
UNMANAGED='--machine unmanaged'

# ------------------------------------------------------------------------ stubs ---
# Every external command init.sh and the decrypt script can reach is a stub that LOGS
# its call. "Nothing was installed" is then an assertion about what the script decided
# and never about what this machine happened to be missing.
mk_stubs() { # mk_stubs <dir> <tool>...
  local d="$1"; shift
  mkdir -p "$d"
  local tool
  for tool in "$@"; do
    cat > "$d/$tool" <<STUB
#!/bin/bash
set -u
{ printf 'CALL $tool'; for a in "\$@"; do printf ' %s' "\$a"; done; printf '\n'; } >> "\${PROBE_LOG:-/dev/null}"
STUB
    chmod +x "$d/$tool"
  done
}

# The decryptors do the one thing the wiring is about: read the named input, write the
# named output. Any other invocation shape exits 2, so a call site that passes its
# arguments the wrong way round fails rather than passes.
#
# A BODY IS APPENDED ONLY TO A STUB THAT IS ALREADY THERE. `cat >>` creates the file
# otherwise, and bash's `command -v` answers for a file in PATH whether or not it is
# executable — so a stub directory built to be MISSING `age` would hand every case about
# an absent `age` an `age` that is present. That is not a theoretical ordering problem:
# it is what five cases below did before this guard, and they failed by finding no
# install rather than by finding the wrong one.
decryptor_bodies() { # <dir>
  [ -f "$1/ansible-vault" ] && cat >> "$1/ansible-vault" <<'A'
[ "${1:-}" = decrypt ] || exit 2
src="${2:-}"; shift 2; out=""
while [ $# -gt 0 ]; do case "$1" in --output) out="$2"; shift 2 ;; --vault-password-file) shift 2 ;; *) exit 2 ;; esac; done
[ -n "$out" ] || exit 2
tail -n +2 "$src" > "$out"
A
  [ -f "$1/age" ] && cat >> "$1/age" <<'G'
[ "${1:-}" = --decrypt ] || exit 2
shift; out=""; src=""
while [ $# -gt 0 ]; do case "$1" in --output) out="$2"; shift 2 ;; -*) exit 2 ;; *) src="$1"; shift ;; esac; done
[ -n "$out" ] && [ -n "$src" ] || exit 2
tail -n +2 "$src" > "$out"
G
  return 0
}

# `brew install age` and `apt-get install age` make `age` appear, in the only place a
# stub can put it: beside themselves, which is on the fenced PATH. Without that, every
# install case would end at init.sh's post-install check and the two outcomes
# "installed it" and "could not install it" would be indistinguishable. `brew install
# ansible` makes `ansible-vault` appear in the same way, and only that: a formula that
# put both tools down would let a run that installed the wrong one pass.
installer_bodies() { # <dir>
  [ -f "$1/brew" ] && cat >> "$1/brew" <<'B'
d="$(cd -P "$(dirname "$0")" && pwd)"
tool=""
case "${1:-} ${2:-}" in
  'install age')     tool=age ;;
  'install ansible') tool=ansible-vault ;;
esac
if [ -n "$tool" ]; then
  cp "$d/.$tool-template" "$d/$tool" 2>/dev/null && chmod +x "$d/$tool"
fi
if [ "${1:-}" = shellenv ]; then printf 'export PATH="%s:%s"\n' "$d" "$PATH"; fi
B
  [ -f "$1/apt-get" ] && cat >> "$1/apt-get" <<'P'
if [ "${1:-}" = install ]; then
  d="$(cd -P "$(dirname "$0")" && pwd)"
  cp "$d/.age-template" "$d/age" 2>/dev/null && chmod +x "$d/age"
fi
P
  # `sudo` runs what it is given, after logging it. A sudo that only logged would make
  # every apt-get assertion an assertion about sudo.
  [ -f "$1/sudo" ] && cat >> "$1/sudo" <<'S'
exec "$@"
S
  return 0
}

# The full set: a machine with everything already on it.
BIN="$T/bin"
mk_stubs "$BIN" ansible-vault age brew apt-get sudo curl ssh-keygen ssh-keyscan ssh uname
decryptor_bodies "$BIN"
installer_bodies "$BIN"
cp "$BIN/age" "$BIN/.age-template"
cp "$BIN/ansible-vault" "$BIN/.ansible-vault-template"

# A machine with no `age` on it. Everything else is present, including brew and
# apt-get, so "it installed age" is never confused with "it could not reach brew".
NO_AGE="$T/bin-no-age"
mk_stubs "$NO_AGE" ansible-vault brew apt-get sudo curl ssh-keygen ssh-keyscan ssh uname
decryptor_bodies "$NO_AGE"
installer_bodies "$NO_AGE"
cp "$BIN/.age-template" "$NO_AGE/.age-template"

# A machine with neither `age` nor a package manager: a Mac straight out of its box.
# `curl` is still a stub, so the Homebrew installer is observed and never fetched.
NO_BREW="$T/bin-no-brew"
mk_stubs "$NO_BREW" ansible-vault sudo curl ssh-keygen ssh-keyscan ssh uname
decryptor_bodies "$NO_BREW"

# A machine with `age` and no `ansible-vault`, and one with neither. The machines above
# all have both decryptors once `age` is installed, so none of them can say what happens
# to a vault whose own tool is the one that is missing. `apt-get` is here and Homebrew is
# not, which is Ubuntu as it comes: `age` can be installed on it and Ansible is not
# something any script here would install.
AGE_ONLY="$T/bin-age-only"
mk_stubs "$AGE_ONLY" age apt-get sudo curl ssh-keygen ssh-keyscan ssh
decryptor_bodies "$AGE_ONLY"
installer_bodies "$AGE_ONLY"
cp "$BIN/.age-template" "$AGE_ONLY/.age-template"

NO_TOOLS="$T/bin-no-tools"
mk_stubs "$NO_TOOLS" apt-get sudo curl ssh-keygen ssh-keyscan ssh
installer_bodies "$NO_TOOLS"
cp "$BIN/.age-template" "$NO_TOOLS/.age-template"

# Homebrew, as a directory that can be put on a machine: a `brew` that installs either
# decryptor beside itself.
add_brew() { # <dir>
  mk_stubs "$1" brew
  installer_bodies "$1"
  cp "$BIN/.age-template" "$BIN/.ansible-vault-template" "$1/"
}

# A `curl` whose download WORKS. The other `curl` stubs print nothing, so the Homebrew
# installer they hand over is an empty script and every run ends with Homebrew missing.
# This one prints an installer that puts the stub Homebrew at the prefix, which is what
# lets a run go on past that point. It writes under the temp root and nowhere else.
curl_installs_brew() { # <dir> <prefix>
  local src="$T/homebrew-download"
  [ -d "$src" ] || add_brew "$src"
  mk_stubs "$1" curl
  printf '%s\n' "printf '%s\\n' 'mkdir -p $2/bin && cp -R $src/. $2/bin/'" >> "$1/curl"
}

# A PRIVATE COPY OF A MACHINE, for any case where the run can change it. The install
# stubs put `age` into the directory they live in, so a shared one-sided machine stops
# being one-sided the moment a case installs into it — and the case that then finds
# `age` already present fails for a reason that has nothing to do with it. Found by a
# mutation: removing the terminal gate turned a later install case red, because the run
# that should have refused installed into the machine the install case was going to use.
fresh() { # fresh <template-dir> <name> -> prints a private copy
  local d="$T/bin-$2"
  cp -R "$1" "$d"
  printf '%s\n' "$d"
}

# THE WHOLE PATH is one of the above plus this, which holds a symlink per utility the
# scripts under test actually call and nothing else. Prepending to the real PATH would
# not do: every case about a tool being ABSENT would then measure what this machine
# happens to have, and on a box where `age` installs to /usr/bin those cases would
# quietly start finding the real binary and passing for the wrong reason.
FENCE="$T/utils"; mkdir -p "$FENCE"
for u in bash dirname basename tail head sed grep cat mkdir chmod mktemp rm touch cp ln env printf uname; do
  p="$(command -v "$u" 2>/dev/null)"
  [ -n "$p" ] || { echo "cannot find \`$u\` to build a fenced PATH"; echo "0 passed, 1 failed"; exit 1; }
  ln -sf "$p" "$FENCE/$u"
done
# `uname` is on the fence AND in every stub directory. The stub shadows it so a test
# can say which system it is; the fence copy is there so that a stub directory which
# deliberately omits a tool still has a working `uname`.
for d in "$BIN" "$NO_AGE" "$NO_BREW"; do rm -f "$d/uname"; done

# uname_stub <dir> <sysname> [machine] — a `uname` that answers for a chosen system.
uname_stub() {
  cat > "$1/uname" <<U
#!/bin/bash
case "\${1:-}" in
  -s) printf '%s\n' "$2" ;;
  -m) printf '%s\n' "${3:-arm64}" ;;
  *)  printf '%s\n' "$2" ;;
esac
U
  chmod +x "$1/uname"
}

# ------------------------------------------------------------------ the probes ---
# THE PROBES ARE NEVER RUN FOR REAL, by this suite or by a developer reading it. Each
# one is a bare command name, so the replaced PATH fences it exactly as it fences brew
# and age, and the cases below hand it a stub. What the real tools READ is this
# machine's own enrolment, disk and extension state; there is nothing to be learnt from
# running them here and the rule is that they are reached through a stub.
#
# The fixture output shapes, and where each one comes from. `fdesetup status` is quoted
# from its own man page, which says the command "will indicate if FileVault is On or
# Off". `man profiles` describes what `status -type enrollment` displays and quotes the
# `(User Approved)` suffix, but it does not print the labels, so those two lines are the
# shape this was written against rather than a quotation — which is why init.sh matches
# a substring of each label and why the reworded-label case below exists.
#
#   profiles status -type enrollment    `Enrolled via DEP: Yes|No`, and
#                                       `MDM enrollment: Yes|No`, one per line
#   fdesetup status                     `FileVault is On.` / `FileVault is Off.`
#   systemextensionsctl list            a count, then a category header naming
#                                       com.apple.system_extension.endpoint_security
#                                       when an extension of that category is
#                                       registered, then a row per extension
#   sw_vers -productVersion             the version alone
#   realm list                          a stanza per joined realm, nothing when none
#   lsblk --noheadings --output TYPE    one device type per line; `crypt` is a mapped
#                                       encrypted volume
#
# THE FIXTURE VALUES ARE OBVIOUS FIXTURES — a 99.9 that no release carries, an
# example.com realm, an extension under com.example — so that a report built by echoing
# a probe's raw output back can be told apart from a report built by reading it. The
# cases assert that the realm and the extension never appear. The 99.9 does: a plain
# version number is the one thing a probe says that is printed as it came.
FIXTURE_EXTENSION="com.example.fixture-probe"
FIXTURE_REALM="fixture.example.com"

mac_probes() { # <dir> <dep Yes|No> <mdm Yes|No> <filevault On|Off> <agents yes|no>
  mk_stubs "$1" profiles fdesetup systemextensionsctl sw_vers
  cat >> "$1/profiles" <<P
[ "\${1:-}" = status ] || exit 1
printf 'Enrolled via DEP: $2\n'
printf 'MDM enrollment: $3\n'
P
  cat >> "$1/fdesetup" <<F
[ "\${1:-}" = status ] || exit 1
printf 'FileVault is $4.\n'
F
  if [ "$5" = yes ]; then
    cat >> "$1/systemextensionsctl" <<X
printf '1 extension(s)\n'
printf -- '--- com.apple.system_extension.endpoint_security\n'
printf '*\t*\tFIXTURETEAM\t$FIXTURE_EXTENSION (1.0/1.0)\tFixtureAgent\t[activated enabled]\n'
X
  else
    cat >> "$1/systemextensionsctl" <<X
printf '0 extension(s)\n'
X
  fi
  cat >> "$1/sw_vers" <<V
[ "\${1:-}" = -productVersion ] || exit 1
printf '99.9\n'
V
  return 0
}

# The same two lines with their labels REWORDED, each still carrying the one substring
# the parser looks for. A label held letter-perfect in init.sh and reworded by the tool
# would read as `not determined`, which gates nothing, so the refusal would stop firing
# with nothing saying so.
mac_probes_reworded() { # <dir> <mdm Yes|No> <dep Yes|No>
  mk_stubs "$1" profiles
  cat >> "$1/profiles" <<P
printf 'MDM Enrollment Status: $2\n'
printf 'Device Enrolment via DEP (zero-touch): $3\n'
P
  return 0
}

# A probe that fails, which is every reason one of these tools exits non-zero: no such
# subcommand, a service that is not running, a privilege the run has not got. With no
# third argument it prints nothing, which is the failure that looks like "none".
probe_fails() { # <dir> <tool> [what it prints first]
  mk_stubs "$1" "$2"
  [ -z "${3:-}" ] || printf '%s\n' "printf '%s\\n' '$3'" >> "$1/$2"
  printf '%s\n' 'exit 1' >> "$1/$2"
  return 0
}

linux_probes() { # <dir> <realm joined|none> <crypt yes|no>
  mk_stubs "$1" realm lsblk
  if [ "$2" = joined ]; then
    cat >> "$1/realm" <<R
printf '$FIXTURE_REALM\n'
printf '  type: kerberos\n'
printf '  realm-name: FIXTURE.EXAMPLE.COM\n'
R
  fi
  if [ "$3" = yes ]; then
    cat >> "$1/lsblk" <<L
printf 'disk\npart\ncrypt\nlvm\n'
L
  else
    cat >> "$1/lsblk" <<L
printf 'disk\npart\n'
L
  fi
  return 0
}

# --------------------------------------------------------------- os-release files ---
# Taken from each series' own base-files package rather than from memory, because the
# field the detection reads is the one these files disagree about. See the comment in
# init.sh for which field and why.
os_release() { # <name> <contents-via-stdin> -> prints the path
  local p="$T/os-release-$1"
  cat > "$p"
  printf '%s\n' "$p"
}
OSR_NOBLE="$(os_release noble <<'EOF'
PRETTY_NAME="Ubuntu 24.04 LTS"
NAME="Ubuntu"
VERSION_ID="24.04"
VERSION="24.04 LTS (Noble Numbat)"
VERSION_CODENAME=noble
ID=ubuntu
ID_LIKE=debian
HOME_URL="https://www.ubuntu.com/"
UBUNTU_CODENAME=noble
LOGO=ubuntu-logo
EOF
)"
OSR_JAMMY="$(os_release jammy <<'EOF'
PRETTY_NAME="Ubuntu 22.04 LTS"
NAME="Ubuntu"
VERSION_ID="22.04"
VERSION="22.04 (Jammy Jellyfish)"
VERSION_CODENAME=jammy
ID=ubuntu
ID_LIKE=debian
UBUNTU_CODENAME=jammy
EOF
)"
OSR_ORACULAR="$(os_release oracular <<'EOF'
PRETTY_NAME="Ubuntu 24.10"
NAME="Ubuntu"
VERSION_ID="24.10"
VERSION="24.10 (Oracular Oriole)"
VERSION_CODENAME=oracular
ID=ubuntu
ID_LIKE=debian
UBUNTU_CODENAME=oracular
LOGO=ubuntu-logo
EOF
)"
OSR_LUNAR="$(os_release lunar <<'EOF'
PRETTY_NAME="Ubuntu 23.04"
NAME="Ubuntu"
VERSION_ID="23.04"
VERSION="23.04 (Lunar Lobster)"
VERSION_CODENAME=lunar
ID=ubuntu
ID_LIKE=debian
UBUNTU_CODENAME=lunar
EOF
)"
OSR_BOOKWORM="$(os_release bookworm <<'EOF'
PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
NAME="Debian GNU/Linux"
VERSION_ID="12"
VERSION="12 (bookworm)"
VERSION_CODENAME=bookworm
ID=debian
EOF
)"
# CONSTRUCTED, not quoted from a distribution: 24.04's own file with ID changed. Debian
# above cannot pin the ID check on its own, because it does not call itself LTS either —
# so a run that stopped reading ID would still turn it away, for the other reason, and
# the check would be pinned by nothing. This is the shape of an Ubuntu derivative: an ID
# of its own, `ubuntu` only in ID_LIKE, and LTS in the name it prints. The claim under
# test is that ID is what decides.
OSR_DERIVATIVE="$(os_release derivative <<'EOF'
PRETTY_NAME="Some Derivative 24.04 LTS"
NAME="Some Derivative"
VERSION_ID="24.04"
VERSION="24.04 LTS (Noble Numbat)"
VERSION_CODENAME=noble
ID=some-derivative
ID_LIKE="ubuntu debian"
UBUNTU_CODENAME=noble
EOF
)"
# An os-release that is valid shell and would act if it were sourced instead of parsed.
# `$(...)` inside a double-quoted value is substituted by `.` and is inert to a parser
# that only ever reads the text.
PWNED="$T/pwned"
OSR_HOSTILE="$(os_release hostile <<EOF
PRETTY_NAME="Ubuntu 24.04 LTS"
NAME="Ubuntu"
ID=ubuntu
HOME_URL="\$(touch $PWNED)"
EOF
)"

# --------------------------------------------------------------------- fixtures ---
PLAIN='not-a-key: fixture plaintext written by tests/test-init-script.sh'
DECOY='not-a-key: DECOY plaintext that lives in the working directory'

mint_vault() { # <format> <path> [plaintext]
  case "$1" in
    ansible) printf '$ANSIBLE_VAULT;1.1;AES256\n%s\n' "${3:-$PLAIN}" > "$2" ;;
    age)     printf 'age-encryption.org/v1\n%s\n'     "${3:-$PLAIN}" > "$2" ;;
    # A file in no format at all, which is what a plaintext key copied in to be
    # encrypted later looks like. vault-open.sh refuses it before any decryptor is
    # reached and exits 2 doing so, and 2 is a number init.sh has already spent.
    garbage) printf '%s\n' "${3:-$PLAIN}" > "$2" ;;
    none)    : ;;
  esac
}

# A stand-in for decrypt_ssh_vault.sh that reports what its standard input was. The real
# script cannot answer that question: it never looks, and nothing it does afterwards
# differs. Without this the closed stdin at the call site is asserted by nothing — and
# it is load-bearing, because the two yes/no prompts in the real script have to take
# their defaults while the passphrase prompt, which comes off the terminal, must not.
probe_decryptor() { # <staged dir>
  cat > "$1/decrypt_ssh_vault.sh" <<'D'
#!/bin/bash
{ printf 'CALL decrypt'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "${PROBE_LOG:-/dev/null}"
if [ -t 0 ]; then
  printf 'DECRYPT-STDIN-IS-A-TERMINAL\n' >> "${PROBE_LOG:-/dev/null}"
else
  printf 'DECRYPT-STDIN-IS-NOT-A-TERMINAL\n' >> "${PROBE_LOG:-/dev/null}"
fi
out=""
while [ $# -gt 0 ]; do case "$1" in --output-key) out="$2"; shift 2 ;; *) shift ;; esac; done
[ -n "$out" ] || exit 64
mkdir -p "$(dirname "$out")"
printf 'probe-decryptor wrote this\n' > "$out"
exit 0
D
  chmod +x "$1/decrypt_ssh_vault.sh"
}

# stage <name> [format] [plaintext] — a copy of this repo to run init.sh out of.
# Never the repo itself: init.sh has no --vault-file flag, so the vault beside the
# real script is the real encrypted personal key.
stage() {
  local d="$T/stage-$1"
  mkdir -p "$d"
  cp "$ROOT/init.sh" "$ROOT/decrypt_ssh_vault.sh" "$ROOT/vault-open.sh" "$d/"
  chmod +x "$d/init.sh" "$d/decrypt_ssh_vault.sh"
  mint_vault "${2:-ansible}" "$d/id_ed25519.vault" "${3:-}"
  printf '%s\n' "$d"
}

# ----------------------------------------------------------------------- spawn ---
# The run counter and the exit code both live in files for the same reason: `spawn` is
# usually called inside a command substitution, so anything it assigns to a variable is
# discarded with the subshell.
RUN_COUNTER="$T/run-counter"; printf '%s' 0 > "$RUN_COUNTER"
RC_FILE="$T/last-rc"
rc() { cat "$RC_FILE" 2>/dev/null; }
# spawn — the only place in this file that runs init.sh. Inputs, all optional but
# SP_STUBS and SP_STAGE:
#
#   SP_STUBS    stub directory prepended to the fence
#   SP_STAGE    staged copy of this repo to run
#   SP_CWD      working directory (default: a fresh empty one)
#   SP_HOME     fake home (default: a fresh one)
#   SP_OSR      value for the os-release seam (default: a path that does not exist)
#   SP_PREFIX   value for the Homebrew-prefix seam (default: a path with no brew in it)
#   SP_TTY      1 = give it a terminal (default), 0 = no terminal
#   SP_REDIR    1 = the run's own stdout and stderr go to a file, not the terminal
#   SP_SOURCE   shell to run after SOURCING init.sh, instead of executing it
#   SP_ARGS     arguments for init.sh
#
# Prints the run's combined output. The exit code is read back with `rc`, through a
# file rather than a variable: every caller here reads the output through a command
# substitution, which is a subshell, and a variable set inside one is gone by the time
# the assertion runs — a mistake that makes every exit-code assertion read 0 and pass
# for runs that refused.
spawn() {
  local RUN; RUN=$(( $(cat "$RUN_COUNTER") + 1 )); printf '%s' "$RUN" > "$RUN_COUNTER"
  local stubs="$SP_STUBS" stage="$SP_STAGE"
  local cwd="${SP_CWD:-}" home="${SP_HOME:-}"
  local runner="$T/runner-$RUN.sh" outf="$T/out-$RUN"

  [ -n "$cwd" ]  || { cwd="$T/cwd-$RUN";   mkdir -p "$cwd"; }
  [ -n "$home" ] || { home="$T/home-$RUN"; mkdir -p "$home"; }

  # The assertions that make every other assertion in this file safe. They abort the
  # suite rather than failing a case: a spawn that could reach this machine is not a
  # failing test, it is a test that must not run.
  if [ "$home" = "$REAL_HOME" ]; then
    echo "HARNESS REFUSED: the fake home is this machine's own home" >&2; echo "0 passed, 1 failed"; exit 1
  fi
  case "$home" in "$T"/*) : ;; *) echo "HARNESS REFUSED: home outside the temp root: $home" >&2; echo "0 passed, 1 failed"; exit 1 ;; esac
  case "$stage" in "$T"/*) : ;; *) echo "HARNESS REFUSED: stage outside the temp root: $stage" >&2; echo "0 passed, 1 failed"; exit 1 ;; esac
  if [ "$stage" = "$ROOT" ]; then
    echo "HARNESS REFUSED: the stage is this repo, whose vault is the real key" >&2; echo "0 passed, 1 failed"; exit 1
  fi

  {
    printf 'export HOME=%s\n'   "$home"
    printf 'export PATH=%s\n'   "$stubs:$FENCE"
    printf 'export PROBE_LOG=%s\n' "$PROBE_LOG"
    printf 'export TERM=dumb\n'
    printf 'export MACHINE_INIT_OS_RELEASE=%s\n'  "${SP_OSR:-$T/no-such-os-release}"
    printf 'export MACHINE_INIT_BREW_PREFIX=%s\n' "${SP_PREFIX:-$T/no-such-prefix}"
    # Belt and braces behind `env -i`: if any of the above were ever written wrong,
    # HOME is unset rather than real, and this refuses either way.
    printf 'case "$HOME" in %s/*) : ;; *) echo RUNNER-REFUSED-HOME; exit 98 ;; esac\n' "$T"
    printf 'cd %s || exit 99\n' "$cwd"
    if [ -n "${SP_SOURCE:-}" ]; then
      printf '. %s/init.sh\n' "$stage"
      printf '%s\n' "$SP_SOURCE"
    elif [ -n "${SP_REDIR:-}" ]; then
      printf 'exec /bin/bash %s/init.sh %s >%s 2>&1\n' "$stage" "${SP_ARGS:-}" "$T/redirected-$RUN"
    else
      printf 'exec /bin/bash %s/init.sh %s\n' "$stage" "${SP_ARGS:-}"
    fi
  } > "$runner"

  kill_tree() { # <pid> — depth first, so no child is reparented and missed
    local p="$1" c
    for c in $(pgrep -P "$p" 2>/dev/null); do kill_tree "$c"; done
    kill -9 "$p" 2>/dev/null
    return 0
  }

  local inner="/usr/bin/env -i /bin/bash $runner"
  local line="$inner"
  if [ "${SP_TTY:-1}" = 1 ]; then
    case "$(uname -s)" in
      Darwin) line="script -q /dev/null $inner" ;;
      *)      line="script -qec '$inner' /dev/null" ;;
    esac
  fi

  ( eval "$line" >"$outf" 2>&1 </dev/null ) & local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    [ "$waited" -ge 15 ] && break
    sleep 1; waited=$((waited+1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    # THE WHOLE TREE, not the subshell. `script` is a grandchild holding the pty open;
    # killing only its parent leaves it running, and the next case's assertions are then
    # read off a probe log an abandoned run is still appending to. Asserted by the
    # harness's own watchdog case below, which is the only reason this is known to work:
    # the first version of it killed the subshell alone and was never exercised.
    kill_tree "$pid"
    wait "$pid" 2>/dev/null
    printf '%s' 124 > "$RC_FILE"
    printf 'WATCHDOG: the spawn did not finish; something read from stdin\n' >> "$outf"
  else
    wait "$pid"; printf '%s' "$?" > "$RC_FILE"
  fi
  # script(1) echoes the pty's own EOT and line discipline into its transcript.
  tr -d '\004\r' < "$outf"
}

reset_spawn() {
  SP_STUBS=""; SP_STAGE=""; SP_CWD=""; SP_HOME=""; SP_OSR=""; SP_PREFIX=""
  SP_TTY=1; SP_REDIR=""; SP_SOURCE=""; SP_ARGS=""
  : > "$PROBE_LOG"
}
probe() { cat "$PROBE_LOG"; }

echo "init.sh"

echo "== the fence and the harness, asserted rather than assumed =="
# If any of these is reachable through the fenced PATH alone, every case below about a
# tool being absent is meaningless — and would pass.
for tool in age brew apt-get curl ansible-vault profiles fdesetup systemextensionsctl sw_vers realm lsblk; do
  is "no $tool is reachable through the fence alone" "" \
     "$(PATH="$FENCE" /bin/bash -c "command -v $tool" 2>/dev/null)"
done

# And the one-sided machines really are one-sided. This is asserted because the way
# they stop being one-sided is silent: a `cat >>` that creates the file it meant to
# append to, or an install case above that left its `age` behind for the next one.
is "the no-age machine has no age"   "" "$(PATH="$NO_AGE:$FENCE"  /bin/bash -c 'command -v age'  2>/dev/null)"
is "it does have brew"               "$NO_AGE/brew" \
   "$(PATH="$NO_AGE:$FENCE" /bin/bash -c 'command -v brew' 2>/dev/null)"
is "the bare machine has no age"     "" "$(PATH="$NO_BREW:$FENCE" /bin/bash -c 'command -v age'  2>/dev/null)"
is "nor any brew"                    "" "$(PATH="$NO_BREW:$FENCE" /bin/bash -c 'command -v brew' 2>/dev/null)"

is "the age-only machine has no ansible-vault" "" \
   "$(PATH="$AGE_ONLY:$FENCE" /bin/bash -c 'command -v ansible-vault' 2>/dev/null)"
is "and does have age"               "$AGE_ONLY/age" \
   "$(PATH="$AGE_ONLY:$FENCE" /bin/bash -c 'command -v age' 2>/dev/null)"

is "nor any brew"                    "" "$(PATH="$AGE_ONLY:$FENCE" /bin/bash -c 'command -v brew' 2>/dev/null)"
for tool in age ansible-vault brew; do
  is "the machine with neither has no $tool" "" \
     "$(PATH="$NO_TOOLS:$FENCE" /bin/bash -c "command -v $tool" 2>/dev/null)"
done

reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage fence)"
# The pty wrapper's own claim. Everything about the terminal gate rests on it.
SP_SOURCE='if [ -t 0 ]; then echo HARNESS-TTY-ON-STDIN; fi; if [ -t 1 ]; then echo HARNESS-TTY-ON-STDOUT; fi'
out="$(spawn)"
has "the wrapper really gives the run a terminal on stdin" "$out" "HARNESS-TTY-ON-STDIN"
has "and on stdout"                                        "$out" "HARNESS-TTY-ON-STDOUT"

reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage fence2)"; SP_TTY=0
SP_SOURCE='if [ -t 0 ]; then echo HARNESS-TTY-ON-STDIN; else echo HARNESS-NO-TTY; fi'
out="$(spawn)"
has "and withholds one when asked to" "$out" "HARNESS-NO-TTY"

# The staged copy is a copy. If this ever reads the real vault the whole file is void.
S="$(stage fixture)"
is "a staged vault is the fixture and not the real one" "$PLAIN" \
   "$(tail -n +2 "$S/id_ed25519.vault")"

# The watchdog, fired on purpose. Everything above is written as though a spawn that
# does not finish becomes a failure rather than a hung runner, and run-all.sh has no
# timeout of its own, so that claim is worth the fifteen seconds it costs to hold. It is
# also the only thing that catches the version of the watchdog that kills the subshell
# and leaves `script` behind — which is what the first draft did, and what would leave
# an abandoned run appending to the probe log the next case reads its assertions off.
#
# IT HANGS ON A sleep AND NOT ON A read, which is itself worth writing down: a `read`
# under this pty does NOT block. script(1) forwards one EOF from the spawn's /dev/null
# stdin, so the first `read` returns non-zero and `set -euo pipefail` ends the run. The
# consequence is that dropping the closed stdin at the delegate's call site would not
# hang either — which is why that call site is pinned by the stand-in decryptor further
# down rather than by this.
#
# THE SLEEP IS REACHED THROUGH THIS RUN'S OWN TEMP ROOT, because `pgrep -f` searches the
# whole machine. Matching a plain `/bin/sleep 60` also found the one belonging to a second
# copy of this suite running at the same time, and failed a run that had cleaned up. The
# link keeps the name `sleep`, which a multi-call binary picks its behaviour by.
WATCHDOG_SLEEP="$T/watchdog/sleep"; mkdir -p "$T/watchdog"; ln -s /bin/sleep "$WATCHDOG_SLEEP"
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage watchdog)"
SP_SOURCE="$WATCHDOG_SLEEP 60; echo SHOULD-NEVER-GET-HERE"
out="$(spawn)"
is    "a spawn that does not finish is killed"  "124" "$(rc)"
has   "and says so"                             "$out" "WATCHDOG"
hasnt "rather than reaching its next line"      "$out" "SHOULD-NEVER-GET-HERE"
# The grandchild, not the subshell. `script` and what it started are two generations
# below the process the watchdog holds a pid for.
is    "and nothing it started is left running"  "" "$(pgrep -f "$WATCHDOG_SLEEP 60" 2>/dev/null)"

echo "== a run with no terminal refuses, and leaves nothing behind =="
# The reason the gate exists: both decryptors read their passphrase from the terminal
# rather than from stdin, so a run inside a pipe or a CI job gets as far as the
# passphrase prompt and BLOCKS there — having already installed a package manager and
# written into ~/.ssh. Refusing first is what makes "no terminal" cost nothing.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" notty)"; SP_STAGE="$(stage notty)"; SP_TTY=0; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-notty"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
is  "it refuses"                     "2" "$(rc)"
has "saying it needs a terminal"     "$out" "terminal"
is  "and nothing at all was called"  "" "$(probe)"
absent "and no key was written" "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== a run at a terminal whose output is redirected still proceeds =="
# The tightened side of the same gate. Teeing this script's output into a log is
# something a person at a keyboard does on purpose, and the prompt they have to answer
# comes off the terminal and not off stdout. A gate that also demanded a terminal on
# stdout would refuse that run for nothing.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage redir)"; SP_REDIR=1; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-redir"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
spawn >/dev/null
is "it succeeds with its own stdout redirected to a file" "0" "$(rc)"
is "and the key is restored" "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== --help answers without a terminal, and writes nothing =="
# Help that only works at a terminal cannot be read by the person piping it to a pager
# to find out why their pipe refused.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage help)"; SP_TTY=0; SP_ARGS="--help"
SP_HOME="$T/home-help"; mkdir -p "$SP_HOME"
out="$(spawn)"
is  "it succeeds"                "0" "$(rc)"
has "and names its own command"  "$out" "init.sh"
is  "and called nothing"         "" "$(probe)"
absent "and wrote no key" "$SP_HOME/.ssh/kernvex_id_ed25519"


echo "== which system this is, by the distribution's own statement =="
# Driven through the sourced function rather than through fifteen spawns of the whole
# script: the question here is only what `detect_platform` answers, and the end-to-end
# case below is what pins that `main` asks it.
PBIN="$T/bin-platform"
mk_stubs "$PBIN" ansible-vault age brew apt-get sudo curl
PSTAGE="$(stage platform)"
platform_of() { # <sysname> [os-release-file]
  reset_spawn; SP_STUBS="$PBIN"; SP_STAGE="$PSTAGE"; SP_OSR="${2:-}"
  uname_stub "$PBIN" "$1"
  SP_SOURCE='if out="$(detect_platform 2>/dev/null)"; then echo "ANSWER=$out"; else echo "REFUSED=$?"; fi'
  spawn
}
has "macOS is macos"                    "$(platform_of Darwin)"                "ANSWER=macos"
has "Ubuntu 24.04 LTS is ubuntu-lts"    "$(platform_of Linux "$OSR_NOBLE")"    "ANSWER=ubuntu-lts"
# The case that decides which field is read. 22.04's VERSION does NOT carry `LTS`; its
# PRETTY_NAME does. Reading VERSION would turn a supported release away here.
has "Ubuntu 22.04 LTS is ubuntu-lts"    "$(platform_of Linux "$OSR_JAMMY")"    "ANSWER=ubuntu-lts"
has "Ubuntu 24.10 is refused"           "$(platform_of Linux "$OSR_ORACULAR")" "REFUSED=3"
has "Ubuntu 23.04 is refused"           "$(platform_of Linux "$OSR_LUNAR")"    "REFUSED=3"
# ID_LIKE=debian is carried by every Ubuntu and by Debian itself, so matching on it
# would accept this.
has "Debian is refused"                 "$(platform_of Linux "$OSR_BOOKWORM")" "REFUSED=3"
# And an LTS that is not an Ubuntu. This is the only case that pins the ID check: Debian
# does not call itself LTS, so a run that had stopped reading ID would still refuse it —
# for the other reason — and leave the check asserted by nothing.
has "a derivative that calls itself LTS is refused" \
    "$(platform_of Linux "$OSR_DERIVATIVE")" "REFUSED=3"
has "a Linux with no os-release is refused" "$(platform_of Linux "$T/nope")"   "REFUSED=3"
has "FreeBSD is refused"                "$(platform_of FreeBSD)"               "REFUSED=3"

echo "== the os-release file is parsed and never sourced =="
# It is valid shell, and `. /etc/os-release` is the obvious way to read it. This
# os-release says it is 24.04 LTS, so a run that sources it is accepted AND has run the
# command in it: the refusal is the sentinel's absence, not the exit code.
rm -f "$PWNED"
out="$(platform_of Linux "$OSR_HOSTILE")"
has    "it is still read as 24.04 LTS"            "$out" "ANSWER=ubuntu-lts"
absent "and the command in it did not run"        "$PWNED"

echo "== an unsupported system refuses end to end, and leaves nothing behind =="
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" bsd)"; SP_STAGE="$(stage bsd)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-bsd"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" FreeBSD
out="$(spawn)"
is  "it refuses"                      "3" "$(rc)"
has "naming what is supported: macOS" "$out" "macOS"
has "and Ubuntu"                      "$out" "Ubuntu"
is  "nothing was installed"           "" "$(probe)"
absent "and no key was written"       "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== what the machine already is, reported on the way through =="
# Seven facts on the declaration that proceeds. The report is the machine AS FOUND:
# `age` reads absent here and is installed immediately afterwards, because what is
# reported is the state the run started from and not the state it left.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" recon-mac)"; SP_STAGE="$(stage recon-mac)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-recon-mac"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" No No On no
mk_stubs   "$SP_STUBS" git
out="$(spawn)"
is    "the run proceeds"                  "0" "$(rc)"
has   "the OS, at the version the machine states" "$out" "macOS 99.9"
has   "enrolment"                         "$out" "enrolment: none detected"
has   "zero-touch provisioning"           "$out" "zero-touch: none detected"
has   "disk encryption"                   "$out" "disk encryption: on"
has   "endpoint agents"                   "$out" "endpoint agents: none detected"
has   "git"                               "$out" "git: present"
has   "age, as it was found rather than as it was left" "$out" "age: absent"
# A report assembled by echoing a probe's output back would carry this. The values are
# read and re-stated, so the fixture's own strings reach nothing a person sees.
hasnt "and no probe's raw output is echoed back" "$out" "$FIXTURE_EXTENSION"

# The same seven on Ubuntu LTS, where two of them have no probe to read.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" recon-ubuntu)"; SP_STAGE="$(stage recon-ubuntu)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-recon-ubuntu"; mkdir -p "$SP_HOME"
uname_stub   "$SP_STUBS" Linux
linux_probes "$SP_STUBS" none no
out="$(spawn)"
is    "the run proceeds"                  "0" "$(rc)"
has   "the OS is what the distribution calls itself" "$out" "Ubuntu 24.04 LTS"
has   "enrolment"                         "$out" "enrolment: none detected"
has   "disk encryption, read off the device types" "$out" "disk encryption: off"
# NOT "none detected". A fact with no probe behind it on this platform is unanswered,
# and saying `none` would be a claim the run is in no position to make.
has   "zero-touch provisioning is unanswered here" "$out" "zero-touch: not determined"
has   "and so are endpoint agents"        "$out" "endpoint agents: not determined"
hasnt "and no probe's raw output is echoed back" "$out" "$FIXTURE_REALM"

echo "== a probe that fails has told the run nothing, and does not end it =="
# Every probe's status is captured here and none is propagated. Under `set -e` a tool
# exiting non-zero for a reason of its own would end a procedure that has not started,
# and the fact it could not answer is `not determined` rather than the end of the run.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" probe-fails)"; SP_STAGE="$(stage probe-fails)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-probe-fails"; mkdir -p "$SP_HOME"
uname_stub  "$SP_STUBS" Darwin
mac_probes  "$SP_STUBS" No No On no
probe_fails "$SP_STUBS" profiles 'this is not an answer to anything'
out="$(spawn)"
is  "the probe's status does not end the run" "0" "$(rc)"
has "and the fact it could not answer says so" "$out" "enrolment: not determined"
# The facts whose probes did answer are still answered, so this is a failed probe and
# not a recon that gave up.
has "while the others are still read"          "$out" "disk encryption: on"
is  "and the key is restored"                  "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

# EVERY PROBE, FAILING IN SILENCE. The empty output of a probe that failed is not the
# empty output of one with nothing to list, and only the exit status tells them apart.
# The other half is pinned by the two reports above, whose machines have no extension and
# no realm and say \`none detected\`.
reset_spawn; SP_STUBS="$(fresh "$BIN" probes-fail-mac)"; SP_STAGE="$(stage probes-fail-mac)"; SP_ARGS="$UNMANAGED"
uname_stub "$SP_STUBS" Darwin
for p in profiles fdesetup systemextensionsctl; do probe_fails "$SP_STUBS" "$p"; done
probe_fails "$SP_STUBS" sw_vers 99.9
out="$(spawn)"
is    "with every macOS probe failing the run proceeds" "0" "$(rc)"
has   "enrolment is unanswered"         "$out" "enrolment: not determined"
has   "and zero-touch"                  "$out" "zero-touch: not determined"
has   "and disk encryption"             "$out" "disk encryption: not determined"
has   "and endpoint agents"             "$out" "endpoint agents: not determined"
hasnt "and no version is reported"      "$out" "99.9"

# A negative answer printed before the failure is not believed either.
reset_spawn; SP_STUBS="$(fresh "$BIN" probes-half-mac)"; SP_STAGE="$(stage probes-half-mac)"; SP_ARGS="$UNMANAGED"
uname_stub "$SP_STUBS" Darwin
probe_fails "$SP_STUBS" profiles 'MDM enrollment: No'
probe_fails "$SP_STUBS" fdesetup 'FileVault is Off.'
out="$(spawn)"
has   "a No before the failure is not believed" "$out" "enrolment: not determined"
has   "nor disk encryption"             "$out" "disk encryption: not determined"

reset_spawn; SP_STUBS="$(fresh "$BIN" probes-fail-linux)"; SP_STAGE="$(stage probes-fail-linux)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"
uname_stub "$SP_STUBS" Linux
for p in realm lsblk; do probe_fails "$SP_STUBS" "$p"; done
out="$(spawn)"
is    "with both Ubuntu probes failing the run proceeds" "0" "$(rc)"
has   "enrolment is unanswered"         "$out" "enrolment: not determined"
has   "and disk encryption"             "$out" "disk encryption: not determined"

echo "== a finding counts even when the probe that printed it then failed =="
# The other side of the rule. Enrolment that was named is enrolment, and dropping it over
# an exit status would let \`unmanaged\` through on a managed machine.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" yes-fails)"; SP_STAGE="$(stage yes-fails)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-yes-fails"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
probe_fails "$SP_STUBS" profiles 'MDM enrollment: Yes'
out="$(spawn)"
is     "a Yes from a failing profiles refuses" "6" "$(rc)"
has    "naming the finding"              "$out" "the finding: enrolment: detected"
hasnt  "and installs nothing"            "$(probe)" "CALL brew"
absent "and no key was written"          "$SP_HOME/.ssh/kernvex_id_ed25519"

reset_spawn; SP_STUBS="$(fresh "$NO_AGE" realm-fails)"; SP_STAGE="$(stage realm-fails)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-realm-fails"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
probe_fails "$SP_STUBS" realm "$FIXTURE_REALM"
out="$(spawn)"
is     "a domain from a failing realm refuses" "6" "$(rc)"
has    "naming the finding"              "$out" "the finding: enrolment: detected"
hasnt  "and installs nothing"            "$(probe)" "CALL apt-get"
absent "and no key was written"          "$SP_HOME/.ssh/kernvex_id_ed25519"

# The three findings that gate nothing follow the same rule.
reset_spawn; SP_STUBS="$(fresh "$BIN" found-fails-mac)"; SP_STAGE="$(stage found-fails-mac)"; SP_ARGS="$UNMANAGED"
uname_stub "$SP_STUBS" Darwin
probe_fails "$SP_STUBS" fdesetup 'FileVault is On.'
probe_fails "$SP_STUBS" systemextensionsctl '--- com.apple.system_extension.endpoint_security'
out="$(spawn)"
has    "FileVault being on"              "$out" "disk encryption: on"
has    "an endpoint extension"           "$out" "endpoint agents: detected"
reset_spawn; SP_STUBS="$(fresh "$BIN" found-fails-linux)"; SP_STAGE="$(stage found-fails-linux)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"
uname_stub "$SP_STUBS" Linux
probe_fails "$SP_STUBS" lsblk crypt
has    "and an encrypted volume"         "$(spawn)" "disk encryption: on"

echo "== the macOS version is printed only when it is a plain version number =="
VSTAGE="$(stage version)"; VBIN="$T/bin-version"; mkdir -p "$VBIN"
version_line() { # <what sw_vers prints, as a printf format>
  reset_spawn; SP_STUBS="$VBIN"; SP_STAGE="$VSTAGE"
  mk_stubs "$VBIN" sw_vers
  printf '%s\n' "printf '$1'" >> "$VBIN/sw_vers"
  SP_SOURCE='recon_probe macos; printf "OS=[%s]\n" "$RECON_OS"'
  spawn
}
has "a version is printed"                 "$(version_line '99.9.1\n')"             "OS=[macOS 99.9.1]"
has "a second line drops the whole answer" "$(version_line '99.9\nFIXTURE-NOISE\n')" "OS=[macOS]"
has "even when it is a number too"         "$(version_line '99.9\n88.8\n')"         "OS=[macOS]"
has "and so do words"                      "$(version_line 'Version 99.9\n')"        "OS=[macOS]"
has "and dots with no number between them" "$(version_line '99..9\n')"              "OS=[macOS]"

echo "== the enrolment lines are found by a substring of their labels =="
# Not by the whole label. `MDM` and `DEP` each appear in one of those two lines and in
# neither of the others, and that is as much of a label as has to stay right for the
# refusal to keep firing.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" reworded)"; SP_STAGE="$(stage reworded)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-reworded"; mkdir -p "$SP_HOME"
uname_stub          "$SP_STUBS" Darwin
mac_probes          "$SP_STUBS" No No On no
mac_probes_reworded "$SP_STUBS" Yes No
out="$(spawn)"
is     "a reworded label is still read"   "6" "$(rc)"
has    "and each line still answers its own question" "$out" \
       "the finding: enrolment: detected; zero-touch: none detected"
absent "and no key was written"           "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== declaring unmanaged where enrolment was detected is refused =="
# The tightened side of the asymmetry: this is the one direction that is stopped. It is
# stopped BEFORE the install and the key, so a refusal costs the machine nothing, and it
# says which argument clears it rather than leaving the reader to find one.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" enrolled)"; SP_STAGE="$(stage enrolled)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-enrolled"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" Yes Yes On yes
out="$(spawn)"
is     "it refuses with a code of its own"   "6" "$(rc)"
# `enrolment: detected` ALONE PINS NOTHING: the report prints that line too, so it is
# carried by the run this case exists to tell apart from a refusal. The finding is
# asserted through the phrase only the refusal prints it behind.
has    "printing the finding"                "$out" "the finding: enrolment: detected"
has    "and the argument that clears it"     "$out" "--acknowledge enrolment"
# The finding, and not the whole seven-line report: what was found about enrolment is
# what the reader has to answer, and the rest of the inventory is not needed to answer
# it. The anchor is a label no other line carries.
hasnt  "and not the rest of the inventory"   "$out" "disk encryption"
hasnt  "no package manager was asked"        "$(probe)" "CALL brew"
hasnt  "nor apt-get"                         "$(probe)" "CALL apt-get"
hasnt  "and no decryptor ran"                "$(probe)" "CALL ansible-vault"
absent "and no key was written"              "$SP_HOME/.ssh/kernvex_id_ed25519"

# Zero-touch provisioning on its own, with the enrolment line saying No. It is an
# enrolment that happened without anybody's hands on the machine, so it is read as one.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" ztp)"; SP_STAGE="$(stage ztp)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-ztp"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" Yes No On no
out="$(spawn)"
is     "zero-touch provisioning alone refuses too" "6" "$(rc)"
has    "naming what was detected, and what was not" "$out" \
       "the finding: enrolment: none detected; zero-touch: detected"
absent "and no key was written"                    "$SP_HOME/.ssh/kernvex_id_ed25519"

# And on Ubuntu, where the enrolment probe is a different one.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" realm)"; SP_STAGE="$(stage realm)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-realm"; mkdir -p "$SP_HOME"
uname_stub   "$SP_STUBS" Linux
linux_probes "$SP_STUBS" joined no
out="$(spawn)"
is     "a joined realm refuses"     "6" "$(rc)"
has    "naming what was detected"   "$out" "the finding: enrolment: detected"
absent "and no key was written"     "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== naming the finding clears the refusal =="
# The same machine as the refusal above, with the finding named on the command line. The
# declaration is the owner's to make, so once the finding has been read and answered the
# run proceeds and installs and restores as it would on any machine.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" ack)"; SP_STAGE="$(stage ack)"
SP_ARGS="$UNMANAGED --acknowledge enrolment"
SP_HOME="$T/home-ack"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" Yes Yes On yes
out="$(spawn)"
is    "the run proceeds"                     "0" "$(rc)"
is    "and the key is restored"              "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"
# The finding is still reported; what the acknowledgement changes is whether the run
# stops, and nothing else.
has   "with the finding still reported"      "$out" "recon: enrolment: detected"
hasnt "and the refusal not printed"          "$out" "the finding: enrolment: detected"

echo "== an acknowledgement that names nothing found is refused =="
# WHAT KEEPS THIS FROM BEING AN OVERRIDE UNDER ANOTHER NAME. A flag that passed
# everywhere could be written into a runbook once and would then be there on the machine
# where the finding is real, having been read by nobody. An acknowledgement only parses
# on a machine that has the finding it names.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" ack-nothing)"; SP_STAGE="$(stage ack-nothing)"
SP_ARGS="$UNMANAGED --acknowledge enrolment"
SP_HOME="$T/home-ack-nothing"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" No No On no
out="$(spawn)"
is     "it refuses"                          "1" "$(rc)"
has    "saying there is nothing to acknowledge" "$out" "no \`enrolment\` finding"
hasnt  "nothing was installed"               "$(probe)" "CALL brew"
absent "and no key was written"              "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== there is no flag that overrides the refusal =="
# The four shapes somebody reaches for at the worst possible moment. None of them is an
# argument this script takes, and an unknown argument is a usage error rather than
# something ignored on the way past.
OVERRIDE_STAGE="$(stage override)"
for flag in --force --yes -f --skip-recon; do
  reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$OVERRIDE_STAGE"; SP_ARGS="$UNMANAGED $flag"
  SP_HOME="$T/home-override"; mkdir -p "$SP_HOME"
  uname_stub "$BIN" Darwin
  out="$(spawn)"
  is     "\`$flag\` is refused as an unknown argument" "1" "$(rc)"
  absent "and wrote no key"                            "$SP_HOME/.ssh/kernvex_id_ed25519"
done
# And an acknowledgement of something that is not a finding at all, which is the same
# refusal one layer in: the word after --acknowledge is checked against the findings
# this script knows, not accepted as a label for whatever the reader meant.
#
# IT RUNS ON AN ENROLLED MACHINE on purpose. On a clean one the gate would refuse this
# command line anyway — for having nothing to acknowledge — and a parser that accepted
# any word at all would pass the case for the other reason. Here there IS a finding, so
# a parser that took `everything` would proceed and restore the key.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" ack-everything)"; SP_STAGE="$(stage ack-everything)"
SP_ARGS="$UNMANAGED --acknowledge everything"
SP_HOME="$T/home-ack-everything"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" Yes Yes On yes
out="$(spawn)"
is     "an acknowledgement of \`everything\` is refused" "1" "$(rc)"
has    "as a word that names no finding"                 "$out" "no finding called"
absent "and wrote no key"                                "$SP_HOME/.ssh/kernvex_id_ed25519"
# A declaration that is neither value is refused rather than read as the nearer one.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$OVERRIDE_STAGE"; SP_ARGS="--machine unmanged"
SP_HOME="$T/home-typo"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
out="$(spawn)"
is     "a misspelt declaration is refused" "1" "$(rc)"
absent "and wrote no key"                  "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== declaring managed is never refused, and its output is a verdict =="
# THE LOOSENED SIDE OF THE ASYMMETRY, and the same machine the case above refused —
# every probe answering exactly as it did there — declared the other way round. Stating
# the stricter of the two declarations has to cost nothing, so this run is not refused,
# asks nothing, and installs nothing and restores no key. The tightened side of that
# last claim is every case above, where the same script under `unmanaged` does install
# and does restore.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" managed)"; SP_STAGE="$(stage managed)"
SP_ARGS="--machine managed"
SP_HOME="$T/home-managed"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" Yes Yes On yes
out="$(spawn)"
is     "it succeeds"                          "0" "$(rc)"
has    "with a verdict"                       "$out" "declared managed"
# A VERDICT AND NOT AN INVENTORY. Each needle below is a label the report prints on the
# other declaration, and the run that found all of it prints none of it.
hasnt  "and no enrolment line"                "$out" "enrolment"
hasnt  "nor zero-touch"                        "$out" "zero-touch"
hasnt  "nor disk encryption"                   "$out" "disk encryption"
hasnt  "nor endpoint agents"                   "$out" "endpoint agents"
hasnt  "nor which system this is"              "$out" "macos"
# The claim that holds for a fact ADDED to the recon later: not one line of the report
# is printed here, whatever the report comes to hold.
hasnt  "and no line of the report at all"      "$out" "recon:"
hasnt  "and nothing a probe printed itself"    "$out" "$FIXTURE_EXTENSION"
hasnt  "no package manager was asked"          "$(probe)" "CALL brew"
hasnt  "no decryptor ran"                      "$(probe)" "CALL ansible-vault"
absent "and no key was written"                "$SP_HOME/.ssh/kernvex_id_ed25519"

# Over-declaring: managed, on a machine where the probes found nothing at all. It is the
# same silence, and in particular there is no second question to answer.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" managed-clean)"; SP_STAGE="$(stage managed-clean)"
SP_ARGS="--machine managed"
SP_HOME="$T/home-managed-clean"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" No No Off no
out="$(spawn)"
is     "it succeeds with no extra question"   "0" "$(rc)"
has    "and the same verdict"                 "$out" "declared managed"
hasnt  "with nothing of what it found"        "$out" "enrolment"
absent "and no key was written"               "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== an acknowledgement cannot turn the declaration that is never refused into one that is =="
# `managed` is never refused, and that has to hold for every command line, not only for
# the ones that got as far as the refusal. An acknowledgement naming a finding this
# machine has not got is refused on the declaration that can be refused — and on this
# one it is inert, because there is no refusal here for it to clear. A run that answered
# it with a usage error would be a refused managed declaration printing two facts.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" managed-ack)"; SP_STAGE="$(stage managed-ack)"
SP_ARGS="--machine managed --acknowledge enrolment"
SP_HOME="$T/home-managed-ack"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
mac_probes "$SP_STUBS" No No Off no
out="$(spawn)"
is     "it succeeds"                        "0" "$(rc)"
has    "with the verdict"                   "$out" "declared managed"
hasnt  "and not one fact it read"           "$out" "enrolment"
absent "and no key was written"             "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== a probe that is not on the machine answers \`not determined\`, and gates nothing =="
# The loosened side of the refusal's trigger: it reads what was DETECTED, so a probe
# that could not answer is not a finding and does not stand in for one. A run that
# refused here would refuse on every machine whose probe is missing or broken, which is
# the shape that gets an override added to it.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" recon-noprobe)"; SP_STAGE="$(stage recon-noprobe)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-recon-noprobe"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
is  "it proceeds"                         "0" "$(rc)"
has "with enrolment unanswered"           "$out" "enrolment: not determined"
is  "and the key is restored"             "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== a present \`age\` is left alone =="
# The loosened side of the install rule. An install that ran on every run would replace
# the decryptor underneath a vault on a run whose purpose was to open it.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage have-age)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-have-age"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
out="$(spawn)"
is    "the run succeeds"              "0" "$(rc)"
has   "and says it left it alone"     "$out" "leaving it alone"
hasnt "no package manager was asked"  "$(probe)" "CALL brew"
hasnt "nor apt-get"                   "$(probe)" "CALL apt-get"

echo "== a missing \`age\` is installed, on each supported system =="
# The tightened side of the same rule.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" mac-no-age)"; SP_STAGE="$(stage mac-no-age)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-mac-no-age"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
is  "on macOS the run succeeds"  "0" "$(rc)"
has "through Homebrew"           "$(probe)" "CALL brew install age"
is  "and the key is restored"    "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

reset_spawn; SP_STUBS="$(fresh "$NO_AGE" ubuntu-no-age)"; SP_STAGE="$(stage ubuntu-no-age)"; SP_OSR="$OSR_NOBLE"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-ubuntu-no-age"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is    "on Ubuntu LTS the run succeeds" "0" "$(rc)"
has   "through apt-get"                "$(probe)" "CALL apt-get install -y age"
hasnt "and Homebrew is not involved"   "$(probe)" "CALL brew"
is    "and the key is restored"        "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== a Mac with no package manager either =="
# The branch that cannot be fenced off with PATH, which is why the prefix is a seam: a
# test that probed /opt/homebrew would find the real Homebrew on this machine and run a
# real install.
reset_spawn; SP_STUBS="$(fresh "$NO_BREW" no-brew)"; SP_STAGE="$(stage no-brew)"; SP_PREFIX="$T/empty-prefix"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-no-brew"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
has   "the Homebrew installer is fetched" "$(probe)" "Homebrew/install"
is    "and with brew still absent it refuses" "4" "$(rc)"
absent "writing no key"                   "$SP_HOME/.ssh/kernvex_id_ed25519"

# Homebrew present at the prefix but not yet on PATH, which is what a machine looks
# like in the shell that installed it.
PREFIX_OK="$T/brew-prefix"; mkdir -p "$PREFIX_OK/bin"
cp "$BIN/.age-template" "$PREFIX_OK/bin/.age-template"
cat > "$PREFIX_OK/bin/brew" <<'B'
#!/bin/bash
{ printf 'CALL brew'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "${PROBE_LOG:-/dev/null}"
d="$(cd -P "$(dirname "$0")" && pwd)"
[ "${1:-}" = shellenv ] && printf 'export PATH="%s:%s"\n' "$d" "$PATH"
[ "${1:-}" = install ] && { cp "$d/.age-template" "$d/age" && chmod +x "$d/age"; }
exit 0
B
chmod +x "$PREFIX_OK/bin/brew"
reset_spawn; SP_STUBS="$(fresh "$NO_BREW" prefix-brew)"; SP_STAGE="$(stage prefix-brew)"; SP_PREFIX="$PREFIX_OK"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-prefix-brew"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
hasnt "a Homebrew at the prefix is used rather than re-installed" "$(probe)" "CALL curl"
has   "and \`age\` is installed with it" "$(probe)" "CALL brew install age"
is    "and the key is restored"          "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

# The same machine with \`age\` already in that Homebrew. It was installed all along and
# only PATH was hiding it, so there is nothing to install.
PREFIX_AGE="$T/brew-prefix-with-age"; mkdir -p "$PREFIX_AGE/bin"
cp "$PREFIX_OK/bin/brew" "$BIN/age" "$PREFIX_AGE/bin/"
reset_spawn; SP_STUBS="$(fresh "$NO_BREW" prefix-age)"; SP_STAGE="$(stage prefix-age)"; SP_PREFIX="$PREFIX_AGE"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-prefix-age"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
is    "with \`age\` in that Homebrew already the run succeeds" "0" "$(rc)"
hasnt "and nothing is installed"         "$(probe)" "CALL brew install"
has   "because it was left alone"        "$out" "\`age\` is already here"
is    "and the key is restored"          "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== the vault is the one beside the script, not the one in the working directory =="
# `./id_ed25519.vault` is what the older scripts here default to. A file of that name
# in whatever directory somebody happened to be in is then handed to a decryptor, and
# the directory a person reading a runbook is in is not a fact anybody checked.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage beside)"; SP_ARGS="$UNMANAGED"
SP_CWD="$T/cwd-with-decoy"; mkdir -p "$SP_CWD"
mint_vault ansible "$SP_CWD/id_ed25519.vault" "$DECOY"
SP_HOME="$T/home-beside"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
out="$(spawn)"
is    "it succeeds"                        "0" "$(rc)"
is    "and the key is the vault beside the script" "$PLAIN" \
      "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"
has   "the decryptor was handed that vault" "$(probe)" "$SP_STAGE/id_ed25519.vault"
hasnt "and never the one in the working directory" "$(probe)" "$SP_CWD/id_ed25519.vault"

echo "== a working directory with no vault in it at all is not a different procedure =="
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage empty-cwd)"; SP_ARGS="$UNMANAGED"
SP_CWD="$T/cwd-empty"; mkdir -p "$SP_CWD"
SP_HOME="$T/home-empty-cwd"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
spawn >/dev/null
is "it succeeds and restores the key" "$PLAIN" \
   "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== a second clone elsewhere opens its own vault =="
# The other side of the same rule. Here the working directory IS the script's directory,
# so a path resolved against the working directory would pass this; a path resolved
# against anything else — the home directory, a fixed location, the first clone — fails
# it. Which is what "beside the script" has to mean to be worth asserting.
RELOCATED='not-a-key: the plaintext of a SECOND clone, somewhere else entirely'
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage relocated ansible "$RELOCATED")"; SP_ARGS="$UNMANAGED"
SP_CWD="$SP_STAGE"
SP_HOME="$T/home-relocated"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
spawn >/dev/null
is "the key is that clone's own vault" "$RELOCATED" \
   "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== a vault that nothing could open is refused before anything is installed =="
# No vault, and a vault in no known format, on both systems and on machines with no
# \`age\`. Each has an installer within reach, so the empty call log is what the run
# decided. The exit codes alone pin nothing: both were the same when the refusal came
# after the install.
for sys in Darwin Linux; do
  for v in none garbage; do
    reset_spawn; SP_STUBS="$(fresh "$NO_AGE" "early-$sys-$v")"; SP_STAGE="$(stage "early-$sys-$v" "$v")"; SP_ARGS="$UNMANAGED"
    SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-early-$sys-$v"; mkdir -p "$SP_HOME"
    uname_stub "$SP_STUBS" "$sys"
    out="$(spawn)"
    case "$v" in
      none)    is  "$sys, no vault: it refuses with 1" "1" "$(rc)"
               has "naming the path it looked at"      "$out" "there is no vault beside this script at $SP_STAGE/id_ed25519.vault" ;;
      garbage) is  "$sys, no known format: it refuses with 5" "5" "$(rc)"
               is  "with the helper's reason given once" "1" \
                   "$(printf '%s\n' "$out" | grep -c 'is in no format this knows')" ;;
    esac
    has    "saying the machine is as it was"   "$out" "Nothing has been installed and nothing written."
    is     "and nothing at all was called"     "" "$(probe)"
    absent "and no key was written"            "$SP_HOME/.ssh/kernvex_id_ed25519"
  done
done

# With the key already there neither vault is a question the run has.
for v in none garbage; do
  reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage "early-already-$v" "$v")"; SP_ARGS="$UNMANAGED"
  SP_HOME="$T/home-early-already-$v"; mkdir -p "$SP_HOME/.ssh"
  printf '%s\n' "ALREADY-THERE" > "$SP_HOME/.ssh/kernvex_id_ed25519"
  uname_stub "$BIN" Darwin
  out="$(spawn)"
  is "an existing key comes first ($v)"  "0" "$(rc)"
  is "and is untouched"                  "ALREADY-THERE" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519")"
done

echo "== either vault format opens through the one entry point =="
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage fmt-ansible ansible)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-fmt-ansible"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
spawn >/dev/null
has   "an ansible-vault vault goes to ansible-vault" "$(probe)" \
      "CALL ansible-vault decrypt $SP_STAGE/id_ed25519.vault --output $SP_HOME/.ssh/kernvex_id_ed25519"
hasnt "and not to age"                               "$(probe)" "CALL age --decrypt"

reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage fmt-age age)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-fmt-age"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
spawn >/dev/null
has   "an age vault goes to age, with the input last as age takes it" "$(probe)" \
      "CALL age --decrypt --output $SP_HOME/.ssh/kernvex_id_ed25519 $SP_STAGE/id_ed25519.vault"
hasnt "and not to ansible-vault"                     "$(probe)" "CALL ansible-vault"

echo "== on Ubuntu a vault whose tool is missing is refused before anything is installed =="
# `apt-get` gets `age` and nothing here gets Ansible without a Homebrew, so a vault in the
# older format cannot be opened by anything the run is about to do.
#
# THE EXIT CODE, THE TOOL'S NAME AND THE ABSENT KEY PIN NOTHING ON THEIR OWN. A run that
# went ahead fails at the decrypt script with the same 5, that script says
# `ansible-vault` too, and no key is written either way. What tells the two apart is the
# phrase only this refusal prints and, on a machine with no `age`, the empty call log.
reset_spawn; SP_STUBS="$(fresh "$AGE_ONLY" unopenable)"; SP_STAGE="$(stage unopenable ansible)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-unopenable"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is     "with \`age\` there it refuses"       "5" "$(rc)"
has    "naming the tool that is missing"     "$out" "this vault needs \`ansible-vault\`"
has    "and saying the machine is as it was" "$out" "Nothing has been installed and nothing written."
is     "and nothing at all was called"       "" "$(probe)"
absent "and no key was written"              "$SP_HOME/.ssh/kernvex_id_ed25519"

# With neither tool. Installing `age` first is what this must not do: it is the one thing
# the run could install, and it would not open this vault.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" neither)"; SP_STAGE="$(stage neither ansible)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-neither"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is     "with neither tool it refuses"        "5" "$(rc)"
has    "naming the one this vault needs"     "$out" "this vault needs \`ansible-vault\`"
is     "and \`age\` is not installed first"  "" "$(probe)"
absent "and no key was written"              "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== a Mac with no decryptor and no Homebrew goes all the way to the key =="
# THE MACHINE THIS SCRIPT EXISTS FOR, with the vault in the older format. Nothing it needs
# is there when the run starts, and all of it can be got: this script installs Homebrew
# and `age`, and the decrypt script installs Ansible with the Homebrew it now finds. A
# check that refused over the missing tool here would refuse a run that works.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" new-mac)"; SP_STAGE="$(stage new-mac ansible)"; SP_ARGS="$UNMANAGED"
SP_PREFIX="$T/new-mac-prefix"; SP_HOME="$T/home-new-mac"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
curl_installs_brew "$SP_STUBS" "$SP_PREFIX"
absent "there is no Homebrew at the start"   "$SP_PREFIX/bin/brew"
out="$(spawn)"
is    "the run succeeds"                     "0" "$(rc)"
is    "having installed Homebrew, then \`age\`, then Ansible" \
      "CALL curl Homebrew/install
CALL brew install age
CALL brew install ansible" \
      "$(probe | sed -n 's|^CALL curl .*/Homebrew/install/.*|CALL curl Homebrew/install|p;/^CALL brew install/p')"
has   "the vault goes to \`ansible-vault\`"  "$(probe)" "CALL ansible-vault decrypt $SP_STAGE/id_ed25519.vault"
is    "and the key is restored"              "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== an Ubuntu that has Homebrew is not refused either =="
# The refusal is about whether anything will install the tool and not about the name of
# the system. The decrypt script uses a Homebrew wherever it finds one.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" ubuntu-brew)"; SP_STAGE="$(stage ubuntu-brew ansible)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-ubuntu-brew"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
add_brew "$SP_STUBS"
out="$(spawn)"
is    "the run succeeds"                     "0" "$(rc)"
has   "\`age\` comes from apt-get"           "$(probe)" "CALL apt-get install -y age"
has   "and Ansible from Homebrew"            "$(probe)" "CALL brew install ansible"
is    "and the key is restored"              "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== an age vault on an Ubuntu with neither tool proceeds =="
# The same machine as the refusal, with the other vault. A check that refused whenever the
# vault's tool was missing would refuse here, over the one tool the run is about to
# install.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" neither-age)"; SP_STAGE="$(stage neither-age age)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-neither-age"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is    "it succeeds"              "0" "$(rc)"
has   "\`age\` is installed"     "$(probe)" "CALL apt-get install -y age"
is    "and the key is restored"  "$PLAIN" "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519" 2>/dev/null)"

echo "== a vault that cannot be opened does not matter when the key is already there =="
# The vault is not going to be opened, so the tool it would have needed is not missing
# from anything. A refusal here would turn a safe re-run into a failed one.
reset_spawn; SP_STUBS="$(fresh "$AGE_ONLY" unopenable-already)"; SP_STAGE="$(stage unopenable-already ansible)"; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-unopenable-already"; mkdir -p "$SP_HOME/.ssh"
printf '%s\n' "ALREADY-THERE: a key this run must not touch" > "$SP_HOME/.ssh/kernvex_id_ed25519"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is    "the run succeeds"              "0" "$(rc)"
is    "the key is untouched"          "ALREADY-THERE: a key this run must not touch" \
      "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519")"
has   "and it says the key was already there" "$out" "the key is already at"
is    "and nothing at all was called" "" "$(probe)"

echo "== a vault that cannot be opened adds nothing to a managed verdict =="
# Nothing is restored on this declaration, so what the vault needs is not a question the
# run has. The whole output is compared, because a check that had moved above the verdict
# would print a line of its own.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" unopenable-managed)"; SP_STAGE="$(stage unopenable-managed ansible)"
SP_ARGS="--machine managed"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-unopenable-managed"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is     "it succeeds"                         "0" "$(rc)"
is     "with the verdict and no other line"  \
       "init: declared managed: the declaration stands.
init: Nothing was installed here and no key was restored." \
       "$(printf '%s\n' "$out" | sed 's/^.*init: /init: /')"
is     "and nothing at all was called"       "" "$(probe)"
absent "and no key was written"              "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== the terminal is still asked about first =="
# The no-terminal case near the top of this file has `ansible-vault`, so it would pass
# with the vault read before the terminal. Here both refusals apply, and only the order
# decides which one is given.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" unopenable-notty)"; SP_STAGE="$(stage unopenable-notty ansible)"; SP_TTY=0; SP_ARGS="$UNMANAGED"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-unopenable-notty"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is     "it refuses for the terminal"         "2" "$(rc)"
hasnt  "and says nothing about the vault's tool" "$out" "ansible-vault"
is     "and nothing at all was called"       "" "$(probe)"

echo "== which format the vault is in is the shared helper's answer =="
# A STAND-IN HELPER THAT DISAGREES WITH THE FILE. The fixture's first line is an age
# header and the helper beside the script calls it ansible-vault, so a run that matched
# the header for itself would install `age` and carry on. No real vault can show this,
# because on every real vault the two answers are the same one.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" helper-says)"; SP_STAGE="$(stage helper-says age)"; SP_ARGS="$UNMANAGED"
printf '%s\n' "vault_format() { printf 'ansible-vault\\n'; }" > "$SP_STAGE/vault-open.sh"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-helper-says"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is     "the helper's answer is the one acted on" "5" "$(rc)"
has    "for the tool it named"               "$out" "this vault needs \`ansible-vault\`"
is     "and nothing at all was called"       "" "$(probe)"

echo "== a clone with no helper in it is left to the decrypt script =="
# Without the helper the early check has nothing to ask, and the decrypt script already
# refuses this by name.
reset_spawn; SP_STUBS="$(fresh "$NO_TOOLS" no-helper)"; SP_STAGE="$(stage no-helper)"; SP_ARGS="$UNMANAGED"
rm -f "$SP_STAGE/vault-open.sh"
SP_OSR="$OSR_NOBLE"; SP_HOME="$T/home-no-helper"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Linux
out="$(spawn)"
is     "with no helper it refuses"           "5" "$(rc)"
has    "saying what is missing"              "$out" "vault-open.sh is missing from beside this script"
hasnt  "and not through the shell's own error" "$out" "No such file"
absent "and no key was written"              "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== a key that is already there is left alone =="
# A second run finishing with the key it already had is the right outcome. Replacing a
# working key with whatever this clone's vault holds is not, and the overwrite prompt
# that used to decide it cannot be answered through a closed stdin.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage already)"; SP_ARGS="$UNMANAGED"
SP_HOME="$T/home-already"; mkdir -p "$SP_HOME/.ssh"
printf '%s\n' "ALREADY-THERE: a key this run must not touch" > "$SP_HOME/.ssh/kernvex_id_ed25519"
uname_stub "$BIN" Darwin
out="$(spawn)"
is    "the run succeeds"              "0" "$(rc)"
is    "the key is untouched"          "ALREADY-THERE: a key this run must not touch" \
      "$(cat "$SP_HOME/.ssh/kernvex_id_ed25519")"
hasnt "and no decryptor ran"          "$(probe)" "CALL ansible-vault"
# The anchor is the one phrase only this branch prints. "leaving it alone" was tried
# first and pinned nothing, because the message about a present `age` carries it too —
# so init.sh could stop checking the key at all with this case still green.
has   "and it says the key was already there" "$out" "the key is already at"
# What must not have happened is that the decrypt script was reached. It is reached
# WITHOUT doing damage, because its own overwrite prompt defaults to no on a closed
# stdin — which is exactly why the absence of damage is not the thing to assert. This
# is its own success line.
hasnt "and the decrypt script was never invoked" "$out" "SSH key ready"

echo "== the decrypt script's failure is this script's own exit code =="
# The delegate has an exit-code scheme of its own, and three of its numbers are numbers
# this script has already spent. Its 2 is a file that is not a vault; this script's 2 is
# "there was no terminal, nothing was attempted". Passing a status through is one
# character of code and leaves a caller holding a number without knowing whose scheme it
# belongs to. A stand-in gives the 2, because a vault that would is refused earlier.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage delegate-fails)"; SP_ARGS="$UNMANAGED"
printf '%s\n' '#!/bin/bash' 'exit 2' > "$SP_STAGE/decrypt_ssh_vault.sh"
SP_HOME="$T/home-delegate-fails"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
out="$(spawn)"
is     "it refuses with 5, not with the delegate's 2" "5" "$(rc)"
hasnt  "and does not report that it is done"          "$out" "init: done."
has    "while reporting the delegate's own status"    "$out" "exited 2"
absent "and no key was written"                       "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== the delegate is run with no terminal on its standard input =="
# The real decrypt script never looks at its stdin and nothing it does afterwards
# differs, so this is the one claim about the call site that only a stand-in can answer.
# It matters because the two yes/no prompts in that script must take their defaults while
# the passphrase prompt, which comes off the terminal and not off stdin, must not be
# affected at all.
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage stdin-probe)"; SP_ARGS="$UNMANAGED"
probe_decryptor "$SP_STAGE"
SP_HOME="$T/home-stdin-probe"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
spawn >/dev/null
has "the delegate is reached"                     "$(probe)" "CALL decrypt --vault-file"
has "with nothing on its standard input"          "$(probe)" "DECRYPT-STDIN-IS-NOT-A-TERMINAL"
is  "and the run itself still had a terminal"     "0" "$(rc)"

echo "== the kind of machine is declared, never inferred =="
# No default and no heuristic. A run that says nothing about the machine it is on stops
# before the terminal gate, because an unparseable command line is answered by the
# usage text rather than by a machine.
reset_spawn; SP_STUBS="$(fresh "$NO_AGE" nodecl)"; SP_STAGE="$(stage nodecl)"
SP_HOME="$T/home-nodecl"; mkdir -p "$SP_HOME"
uname_stub "$SP_STUBS" Darwin
out="$(spawn)"
is     "a run that declares nothing refuses"   "1" "$(rc)"
has    "naming the declaration it needs"       "$out" "--machine"
is     "and nothing at all was called"         "" "$(probe)"
absent "and no key was written"                "$SP_HOME/.ssh/kernvex_id_ed25519"

echo "== sourcing this file runs nothing =="
# Asserted under a TERMINAL, because without one the terminal gate would refuse first
# and "nothing ran, nothing written" would pass for a file whose guard had gone. The
# sentinel after the `.` is what distinguishes "the guard held" from "the run refused".
reset_spawn; SP_STUBS="$BIN"; SP_STAGE="$(stage sourced)"
SP_HOME="$T/home-sourced"; mkdir -p "$SP_HOME"
uname_stub "$BIN" Darwin
SP_SOURCE='echo SOURCED-AND-RETURNED'
out="$(spawn)"
has    "sourcing it returns"              "$out" "SOURCED-AND-RETURNED"
hasnt  "without detecting the system"     "$out" "this is macos"
hasnt  "nor opening a vault"              "$out" "the key is at"
is     "nothing at all was called"        "" "$(probe)"
absent "and no key was written"           "$SP_HOME/.ssh/kernvex_id_ed25519"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
