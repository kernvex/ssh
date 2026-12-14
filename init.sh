#!/usr/bin/env bash
# init.sh — step zero on a machine.
#
#   ./init.sh --machine unmanaged
#   ./init.sh --machine managed
#
# One clone of this repo and one run of this script takes a machine that has nothing on
# it to a machine holding the personal bootstrap key, decrypted, at
# ~/.ssh/kernvex_id_ed25519. On the declaration that proceeds it does four things and
# then stops: it works out which of the two supported systems it is on, it reads what
# the machine already is, it puts `age` on the machine if `age` is not already there,
# and it restores the key. What comes after that is somebody else's script.
#
# A VAULT IN THE OLDER FORMAT ALSO NEEDS `ansible-vault`, and this script does not install
# it. See vault_gate. In one line: the decrypt script gets it from Homebrew, which this
# run puts on a Mac that has no `age` yet, and on an Ubuntu without Homebrew nothing
# would get it, so the run is refused there before the machine is changed.
#
# SCOPE. It reads a machine, installs a decryptor and opens one vault. Everything else a
# machine needs belongs to some other script, and nothing here depends on which: every
# statement in this file is a statement about a machine and about a key.
#
# WHICH KIND OF MACHINE THIS IS, IS DECLARED. See parse_args and recon_gate. In one
# line: the recon's findings are advisory and the declaration is the owner's, so the
# probe never overrules it — but declaring `unmanaged` where enrolment was detected is
# refused until the finding is named, and declaring `managed` is never refused at all.
#
# WHY IT REFUSES WITHOUT A TERMINAL. See require_tty. In one line: the step that cannot
# be automated is a human typing a passphrase, and a run that cannot reach one blocks
# after it has already changed the machine.
#
# WHY IT FINDS ITS VAULT BESIDE ITSELF. See restore_key. In one line: running it from
# somewhere else should not be a different procedure, and `./id_ed25519.vault` makes it
# one.
#
# WHY `age` IS INSTALLED HERE AND NOWHERE ELSE. Putting the decryptor on the machine is
# this script's job, and it is one job held by one script on purpose. The scripts that
# run later open vaults too; if any of them also installed `age` there would be two
# installers for one tool, reached in an order nobody controls, disagreeing about which
# version the machine has. They refuse by name instead and point at this.
#
# Exit codes, which the caller branches on:
#
#   0   the declaration is satisfied: the key is at the output path, or the machine was
#       declared managed, which installs nothing and restores no key
#   1   something this script needs is not where it has to be, or the command line does
#       not say what it has to say
#   2   there is no terminal, so nothing was attempted
#   3   this system is not one of the two supported
#   4   `age` is not on the machine and could not be put there
#   5   the vault was not opened: it is in no known format, or the tool its format needs
#       is missing and nothing here would install it, and in both cases nothing was
#       attempted, or the decrypt script failed
#   6   the declaration was refused: `unmanaged`, with enrolment detected here
#
# 2, 3 and 4 are deliberately distinct. A missing terminal is fixed by running it
# differently, an unsupported system is not fixed at all, and a failed install is
# retried — and a caller that cannot tell them apart tells the person to do the wrong
# one.
#
# 6 IS A NEW NUMBER RATHER THAN ONE OF THE ABOVE. It is cleared by re-running with one
# more argument, which is not what any of 1 through 5 is cleared by, and a caller that
# read it as 1 would tell the person to go and find a missing file. 1 covers the command
# line as well as a file this script needs and cannot find, because both are answered by
# changing what was typed or what is on disk. One case of 1 is reached after the probes
# have run — an acknowledgement naming a finding this machine has not got — and it is a 1
# rather than a 6 because what is wrong there is still the command line. 6 is the refusal
# the machine itself is the reason for.
#
# 5 IS THIS SCRIPT'S OWN CODE AND NEVER THE DELEGATE'S. decrypt_ssh_vault.sh has its own
# scheme, documented in vault-open.sh, and three of its codes are numbers this list has
# already spent on something else — its 2 is a file that is not a vault, which here
# would read as "there was no terminal". Passing a status through is the cheapest line of
# code and leaves a caller holding a number without knowing whose it is, so every failure
# of the delegate becomes 5 and the delegate's own status is printed instead. The
# refusals of a vault that come before the delegate are a 5 as well: the vault was not
# opened, and the message says why.
#
# Portability: bash 3.2, the macOS system bash, and POSIX utilities only. This is the
# first thing that runs on a machine with nothing installed on it.

set -euo pipefail

# The two systems this supports, as every refusal names them. The usage text below is
# quoted and spells them out again, so a change here is a change there too.
SUPPORTED_SYSTEMS="macOS, and Ubuntu LTS"

log()  { printf '%s\n' "init: $*"; }
warn() { printf '%s\n' "init: $*" >&2; }

usage() {
  cat <<'HELP'
Usage: ./init.sh --machine managed|unmanaged [--acknowledge <finding>]

Takes a machine from nothing to the personal bootstrap key, decrypted at
~/.ssh/kernvex_id_ed25519. Supported: macOS, and Ubuntu LTS.

  --machine managed        this machine is centrally managed. Nothing is installed
                           here and no key is restored.
  --machine unmanaged      it is not. Install `age` if it is missing, restore the key.
  --acknowledge <finding>  proceed past a finding the recon named. The only finding
                           there is to name is `enrolment`, and one that was not found
                           is refused rather than ignored.
  -h, --help               Show help

A vault in the older format also needs `ansible-vault`. On a Mac that is installed with
Homebrew if it is missing, unless `age` is already there and Homebrew is not on PATH.
On Ubuntu, install Ansible first: without it, and without a Homebrew to get it from, the
run stops before it installs anything.

The declaration is required and has no default: which kind of machine this is, is
stated and never guessed. There is no way to name the vault: it is always the one
beside this script, so that running this from another directory is the same procedure
rather than a different one.

Env:
  ESETUP_SSH_IDENTITY         Where the decrypted key goes
                              (default: ~/.ssh/kernvex_id_ed25519)
  MACHINE_INIT_OS_RELEASE     The os-release file to read (default: /etc/os-release)
  MACHINE_INIT_BREW_PREFIX    Where Homebrew is, if it is not on PATH
                              (default: /opt/homebrew on arm64, /usr/local otherwise)

The last two exist so that the Linux branch and the no-package-manager branch can be
driven by a test on a machine that is neither. Both resolve absolute paths, and an
absolute path is the one thing a test cannot fence off with PATH.
HELP
}

# WHERE THIS SCRIPT IS. Everything this script reads out of the repo is resolved from
# here and never from the working directory, and `cd -P` is what makes that true
# through a symlink: a clone reached by a symlinked path still finds its own files and
# not the ones beside the link.
script_dir() { cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd; }

# A RUN WITH NO TERMINAL IS REFUSED BEFORE ANYTHING IS INSTALLED OR WRITTEN.
#
# This is not politeness about interactive niceties. The one step in this procedure
# that cannot be automated is a human typing the vault's passphrase, and both
# decryptors read that passphrase from /dev/tty rather than from standard input — so a
# run inside a pipe, a CI job or an editor's task runner does not fail at the prompt,
# it BLOCKS at the prompt. By then it has installed a package manager and a package.
# Half-completing is the failure mode worth designing against, so the check is the
# first thing that happens and a refusal costs the machine nothing.
#
# STANDARD OUTPUT IS DELIBERATELY NOT CHECKED. Running this with its output teed into a
# log is a thing a person at a keyboard does on purpose, and the prompt they have to
# answer comes off the terminal and not off stdout. A gate that demanded a terminal
# there too would refuse that run for no benefit.
#
# THERE IS NO FLAG TO GET PAST THIS. An override is what gets reached for at the worst
# possible moment, by someone who has read far enough to find it and not far enough to
# know that the passphrase prompt is still coming.
require_tty() {
  [ -t 0 ] && return 0
  warn "this needs a terminal: nothing has been installed and nothing written."
  warn "The vault's passphrase is typed by a human and is read from the terminal, so a"
  warn "run with no terminal would stop at the prompt having already changed the"
  warn "machine. Run it directly, not through a pipe and not from a CI job."
  return 2
}

# One field of an os-release file, by name, with the quotes stripped.
#
# PARSED, NEVER SOURCED. os-release is valid shell and the obvious way to read it is
# `. /etc/os-release`, which is arbitrary code execution out of a file whose whole
# purpose is to be read. The file is normally root-owned and normally harmless; the
# version of this that cannot go wrong does not depend on either. Reading the text is
# no harder.
os_release_field() { # <file> <key>
  sed -n "s/^$2=//p" "$1" | sed -n '1{s/^"//;s/"$//;p;}'
}

# Prints `macos` or `ubuntu-lts`. Anything else is refused, naming what is supported.
#
# WHETHER AN UBUNTU IS AN LTS IS READ FROM THE DISTRIBUTION'S OWN STATEMENT, not from a
# release scheme written down here. The test is `ID=ubuntu` with `LTS` in PRETTY_NAME,
# and PRETTY_NAME is the field because it is the only one that carries the word on
# every LTS release. From each series' own base-files package:
#
#   24.04 LTS   PRETTY_NAME="Ubuntu 24.04 LTS"   VERSION="24.04 LTS (Noble Numbat)"
#   22.04 LTS   PRETTY_NAME="Ubuntu 22.04 LTS"   VERSION="22.04 (Jammy Jellyfish)"
#   24.10       PRETTY_NAME="Ubuntu 24.10"       VERSION="24.10 (Oracular Oriole)"
#   23.04       PRETTY_NAME="Ubuntu 23.04"       VERSION="23.04 (Lunar Lobster)"
#
# VERSION carries `LTS` on noble and NOT on jammy, so reading VERSION would have turned
# a supported 22.04 away. The other candidate is an even-year `.04` rule on VERSION_ID,
# which is right about every release Canonical has made and is a prediction about the
# ones they have not; a distribution saying the word itself cannot go stale that way.
# RELEASE_TYPE=lts is specified for this and shipped by none of the four, so it is not
# read.
#
# ID is matched exactly rather than through ID_LIKE. Every Ubuntu derivative and Debian
# itself is `ID_LIKE=debian`, and this script claims nothing about any of them.
detect_platform() {
  local sys
  sys="$(uname -s 2>/dev/null || true)"
  case "$sys" in
    Darwin) printf '%s\n' "macos"; return 0 ;;
    Linux)  : ;;
    *)
      warn "this is \`$sys\`, which this does not support. Supported: $SUPPORTED_SYSTEMS."
      return 3
      ;;
  esac

  local rel="${MACHINE_INIT_OS_RELEASE:-/etc/os-release}"
  if [ ! -r "$rel" ]; then
    warn "this is Linux, but $rel is not readable, so which Linux cannot be"
    warn "established. Supported: $SUPPORTED_SYSTEMS."
    return 3
  fi

  local id pretty
  id="$(os_release_field "$rel" ID)"
  pretty="$(os_release_field "$rel" PRETTY_NAME)"
  : "${pretty:=$id}"

  if [ "$id" != "ubuntu" ]; then
    warn "this is \`$pretty\`, which this does not support. Supported: $SUPPORTED_SYSTEMS."
    return 3
  fi
  case "$pretty" in
    *LTS*) printf '%s\n' "ubuntu-lts"; return 0 ;;
  esac
  warn "this is \`$pretty\`, an Ubuntu that does not call itself LTS. Only the long-term"
  warn "support releases are supported. Supported: $SUPPORTED_SYSTEMS."
  return 3
}

# ------------------------------------------------------------------- the recon ---
# WHAT THIS MACHINE ALREADY IS, read before anything is installed or written. Seven
# facts, each the answer of one probe: the OS, whether the machine is enrolled, whether
# it was enrolled without anyone's hands on it, whether its disk is encrypted, whether
# an endpoint agent is registered, and whether `git` and `age` are here.
#
# A FACT IS `detected`, `none detected` OR `not determined`, and the third is not a
# synonym for the second. A probe that is not on the machine, one that fails without
# naming a finding, and one whose output has no line for the question all leave the fact
# unanswered, and saying `none` there would be a claim this run is in no position to
# make. What reads that distinction is recon_gate.
#
# EVERY PROBE'S STATUS IS READ AND NONE IS PROPAGATED. These tools exit non-zero for
# reasons of their own — no such subcommand, a service that is not running, a privilege
# the run does not have — and under `set -e` one of those would end a procedure that has
# not started.
#
# A FINDING COUNTS WHATEVER THE STATUS, AND ITS ABSENCE NEEDS AN EXIT 0. A probe that
# names an enrolment and then fails has still named it, and dropping that would let
# `unmanaged` through on a managed machine. A probe that failed with nothing to show has
# not established that there is nothing. See recon_settle.
#
# EACH PROBE IS CALLED BY BARE NAME. Not one of them is reached by absolute path, and
# that is deliberate rather than incidental: a bare name resolves through PATH, which is
# what a test can replace, and an absolute path is the one thing it cannot fence off.
# The two absolute paths this file does read keep their own seams (see usage).
#
# THE VALUES ARE RE-STATED. What is printed is this script's own vocabulary, so it cannot
# grow a line because a tool on some machine was more talkative than the one it was
# written against. The OS is the one fact that repeats what it read, and what it repeats
# is bounded: a macOS version only when the whole answer is a plain version number, and
# on Ubuntu the single PRETTY_NAME line of the os-release file.
RECON_OS=""
RECON_ENROLMENT=""
RECON_ZEROTOUCH=""
RECON_DISK=""
RECON_AGENTS=""
RECON_GIT=""
RECON_AGE=""

# `present` or `absent`, for a tool the procedure after this one needs.
recon_tool() { command -v "$1" >/dev/null 2>&1 && printf 'present' || printf 'absent'; }

# A `… : Yes|No` line, as a finding. A missing line is `not determined` rather than a
# `No`, which is the whole of the distinction above in one function.
#
# THE LINE IS FOUND BY A SUBSTRING OF ITS LABEL, NOT BY THE WHOLE OF IT. The trigger of
# the one refusal rests on this match, and a label held letter-perfect here that the tool
# later rewords reads as `not determined` — which gates nothing, so the refusal would
# stop firing and nothing would say so. `MDM` and `DEP` each appear in one of the two
# lines of that output and in neither of the others, which is as much of a label as has
# to be right.
recon_yes_no() { # <text> <label substring>
  local v
  v="$(printf '%s\n' "$1" | grep -i -- "$2" | sed -n '1s/^[^:]*:[[:space:]]*//p')" || v=""
  case "$v" in
    Yes*|yes*|YES*) printf 'detected' ;;
    No*|no*|NO*)    printf 'none detected' ;;
    *)              printf 'not determined' ;;
  esac
}

# A finding, settled against the exit status of the probe it was read from: a negative one
# from a probe that failed is `not determined`, and everything else stands.
recon_settle() { # <finding> <exit status>
  if [ "$2" -ne 0 ]; then
    case "$1" in 'none detected'|off) printf 'not determined'; return 0 ;; esac
  fi
  printf '%s' "$1"
}

recon_macos() {
  local v st fv sx prc

  # Digits with single dots between them, or no version at all. The first pattern also
  # catches a second line, since a newline is neither.
  RECON_OS="macOS"
  if command -v sw_vers >/dev/null 2>&1 && v="$(sw_vers -productVersion 2>/dev/null)"; then
    case "$v" in
      ''|*[!0-9.]*|.*|*.|*..*) : ;;
      *) RECON_OS="macOS $v" ;;
    esac
  fi

  # One call answers both enrolment questions: `profiles status -type enrollment`
  # reports the enrolment itself and whether it arrived through the zero-touch path.
  if command -v profiles >/dev/null 2>&1; then
    prc=0; st="$(profiles status -type enrollment 2>/dev/null)" || prc=$?
    RECON_ENROLMENT="$(recon_settle "$(recon_yes_no "$st" 'MDM')" "$prc")"
    RECON_ZEROTOUCH="$(recon_settle "$(recon_yes_no "$st" 'DEP')" "$prc")"
  fi

  if command -v fdesetup >/dev/null 2>&1; then
    prc=0; fv="$(fdesetup status 2>/dev/null)" || prc=$?
    case "$fv" in
      *"FileVault is On"*)  RECON_DISK="on" ;;
      *"FileVault is Off"*) RECON_DISK="$(recon_settle off "$prc")" ;;
    esac
  fi

  # THE CATEGORY, NOT A LIST OF PRODUCTS. An endpoint agent on this OS registers a
  # system extension of the endpoint-security category, so the question "is one of
  # these here" is answered by the category's own name appearing in the registry. A
  # list of names to match would be a list to keep up to date, and would answer `no`
  # for everything not on it.
  if command -v systemextensionsctl >/dev/null 2>&1; then
    prc=0; sx="$(systemextensionsctl list 2>/dev/null)" || prc=$?
    case "$sx" in
      *endpoint_security*) RECON_AGENTS="detected" ;;
      *)                   RECON_AGENTS="$(recon_settle 'none detected' "$prc")" ;;
    esac
  fi
}

recon_ubuntu() {
  local rel pretty rl types prc
  rel="${MACHINE_INIT_OS_RELEASE:-/etc/os-release}"

  RECON_OS="Linux"
  if [ -r "$rel" ]; then
    pretty="$(os_release_field "$rel" PRETTY_NAME 2>/dev/null || true)"
    [ -n "$pretty" ] && RECON_OS="$pretty"
  fi

  if command -v realm >/dev/null 2>&1; then
    prc=0; rl="$(realm list 2>/dev/null)" || prc=$?
    if [ -n "$rl" ]; then RECON_ENROLMENT="detected"
    else RECON_ENROLMENT="$(recon_settle 'none detected' "$prc")"; fi
  fi

  if command -v lsblk >/dev/null 2>&1; then
    prc=0; types="$(lsblk --noheadings --output TYPE 2>/dev/null)" || prc=$?
    case "$types" in
      *crypt*) RECON_DISK="on" ;;
      *)       RECON_DISK="$(recon_settle off "$prc")" ;;
    esac
  fi

  # Zero-touch provisioning and endpoint agents stay `not determined` here. This system
  # has no registry equivalent to the two the macOS branch reads, and the alternative —
  # matching the names of particular products — is the list this file refuses to keep.
  # An unanswered fact says so; it does not report `none`.
}

recon_probe() { # <platform>
  RECON_OS="not determined"
  RECON_ENROLMENT="not determined"
  RECON_ZEROTOUCH="not determined"
  RECON_DISK="not determined"
  RECON_AGENTS="not determined"
  RECON_GIT="$(recon_tool git)"
  RECON_AGE="$(recon_tool age)"

  case "$1" in
    macos)      recon_macos ;;
    ubuntu-lts) recon_ubuntu ;;
  esac
}

# THE PROBE NEVER OVERRULES THE DECLARATION, AND THE REFUSAL IS ASYMMETRIC.
#
# `managed` is never refused, whatever the probes said, and nothing it found is printed
# on that run. `unmanaged` is refused when enrolment was DETECTED, and that run prints
# what was found and the argument that lets the declaration stand.
#
# The asymmetry is the behaviour, not an accident of where the branch was written. The
# two declarations are not two values of one knob: one of them says the machine is more
# tightly held than it is, and the other says it is less. Refusing both would make
# stating the stricter of the two cost something, and the stricter one has to stay free.
#
# IT READS `detected` AND NOTHING ELSE. `not determined` is not a finding: a probe that
# is missing, or that failed without naming one, has told this run nothing, and a refusal
# on nothing is a refusal on every machine whose probe is absent — which is how a
# procedure acquires the override flag this one does not have.
#
# ZERO-TOUCH PROVISIONING COUNTS AS ENROLMENT. It is an enrolment, reported on its own
# line by the same command, and reading one of the two lines would mean the answer to
# "is this machine enrolled" depended on which of them the output carried.
#
# AN ACKNOWLEDGEMENT IS NOT AN OVERRIDE, and the difference is enforced here rather than
# left to the name: it has to name a finding that was actually detected. One that names
# nothing on this machine is refused, so the argument cannot be carried in a runbook as
# a standing `yes` — on the next machine, the one where the finding is real, it would
# have passed without anybody reading the finding at all.
recon_gate() {
  local enrolled="no"
  [ "$RECON_ENROLMENT" = "detected" ] && enrolled="yes"
  [ "$RECON_ZEROTOUCH" = "detected" ] && enrolled="yes"

  # NEVER REFUSED COMES FIRST, and the order is the rule rather than a tidying. The
  # acknowledgement check below is a refusal, so reading it before this line would make
  # `--machine managed --acknowledge enrolment` on a machine with no enrolment a refused
  # managed declaration that printed two of the facts — both of the things this gate is
  # for, broken by one command line nobody would think to try. On this declaration there
  # is no refusal for an acknowledgement to clear, so it is inert here.
  [ "$DECLARATION" = "unmanaged" ] || return 0

  if [ -n "$ACKNOWLEDGED" ] && [ "$enrolled" != "yes" ]; then
    warn "there is no \`$ACKNOWLEDGED\` finding on this machine to acknowledge."
    warn "The recon found enrolment: $RECON_ENROLMENT; zero-touch: $RECON_ZEROTOUCH."
    warn "An acknowledgement names something that was found, so there is nothing for"
    warn "this one to clear. Run it again without it."
    return 1
  fi

  [ "$enrolled" = "yes" ] || return 0
  [ -z "$ACKNOWLEDGED" ] || return 0

  warn "declared unmanaged, and this machine is enrolled."
  warn "the finding: enrolment: $RECON_ENROLMENT; zero-touch: $RECON_ZEROTOUCH"
  warn "Nothing has been installed and nothing written."
  warn "If the declaration stands as it is, say so by naming the finding:"
  warn "  ./init.sh --machine unmanaged --acknowledge enrolment"
  return 6
}

# WHAT A MANAGED DECLARATION PRINTS: the decision, and not one of the seven facts.
#
# A run told the machine is centrally managed prints the verdict it reached and nothing
# it read to reach it. The facts are not assembled into a report here and then trimmed —
# this function has nothing to trim, which is what makes the rule hold for a fact added
# to the recon later.
recon_verdict() {
  log "declared managed: the declaration stands."
  log "Nothing was installed here and no key was restored."
}

# The facts, as found. `age` reads `absent` on a machine this run is about to install it
# on, because what is reported is the state the run started from.
recon_report() {
  log "recon: OS: $RECON_OS"
  log "recon: enrolment: $RECON_ENROLMENT"
  log "recon: zero-touch: $RECON_ZEROTOUCH"
  log "recon: disk encryption: $RECON_DISK"
  log "recon: endpoint agents: $RECON_AGENTS"
  log "recon: git: $RECON_GIT"
  log "recon: age: $RECON_AGE"
}

# Where the key goes. Two functions ask whether it is already there, and they have to be
# asking about the same file.
key_path() { printf '%s\n' "${ESETUP_SSH_IDENTITY:-$HOME/.ssh/kernvex_id_ed25519}"; }

# CAN THIS RUN OPEN THE VAULT AT ALL, asked before anything is installed. Refused when the
# answer is already no, for one of three reasons: there is no vault beside this script, it
# is in no known format, or it needs an `ansible-vault` that is missing and that nothing
# this run calls would install. A run that found any of these out later would have
# installed `age` by then for nothing. The answer is in the vault's first line and on
# PATH, so it costs nothing to read early.
#
# THE LAST OF THE THREE IS AN UBUNTU WITH NO HOMEBREW, AND NEVER A MAC. This script does
# not install Ansible itself, but decrypt_ssh_vault.sh does, with Homebrew, wherever it
# finds one. On a Mac without `age` ensure_brew puts Homebrew there first, so a Mac with
# nothing on it ends with the key restored and a refusal would stop a run that works.
# What it costs is the whole of Ansible installed for one call, and only for a vault in
# the older format. On Ubuntu `age` comes from apt-get and nothing here installs a Homebrew.
#
# A Mac with `age` and no Homebrew on PATH is let through as well, and is not changed
# either: there is no `age` to install, and the decrypt script refuses by name.
#
# THE FORMAT IS vault-open.sh'S ANSWER, through the same function the decrypt script
# asks. A header matched here would be a second answer to the same question.
#
# A KEY THAT IS ALREADY THERE ENDS THE QUESTION. No vault is opened on that run, so what
# is wrong with this one does not matter to it.
#
# A CLONE MISSING THE HELPER OR THE DECRYPT SCRIPT is not caught here. Each is refused by
# name later, which can be after `age` is installed. Without the helper there is nothing
# to ask about the format.
vault_gate() { # <platform>
  local here vault fmt
  [ ! -e "$(key_path)" ] || return 0

  here="$(script_dir)"
  vault="$here/id_ed25519.vault"
  if [ ! -r "$vault" ]; then
    warn "there is no vault beside this script at $vault."
    warn "This clone is incomplete. Nothing has been installed and nothing written."
    return 1
  fi

  [ -r "$here/vault-open.sh" ] || return 0
  # shellcheck source=./vault-open.sh
  . "$here/vault-open.sh"
  # The helper says what is wrong with the file, on stderr.
  if ! fmt="$(vault_format "$vault")"; then
    warn "the vault was not opened. Nothing has been installed and nothing written."
    return 5
  fi

  [ "$fmt" = "ansible-vault" ] || return 0
  [ "$1" != "macos" ] || return 0
  command -v brew >/dev/null 2>&1 && return 0
  command -v ansible-vault >/dev/null 2>&1 && return 0

  warn "this vault needs \`ansible-vault\`, which is not on PATH, and nothing here would"
  warn "install it. Nothing has been installed and nothing written."
  warn "Install Ansible, which provides \`ansible-vault\`, and run this again."
  return 5
}

# Homebrew, installed if it is missing.
#
# That is a large side effect for a script whose subject is one small binary, and it is
# here because the alternative is worse. A Mac out of its box has no package manager at
# all, so without this the first command on a new machine is a different command, which
# is the thing this script exists to stop being true. The two ways to get `age` without
# a package manager are a Go toolchain and an unverified tarball off the internet, and
# the second one is how a decryptor gets replaced.
#
# THE PREFIX IS A SEAM. `brew` is looked for on PATH first and only then at the prefix,
# and the prefix can be pointed elsewhere, because an absolute path is exactly what a
# test cannot fence off: a test for "this machine has no Homebrew" that probes
# /opt/homebrew finds the real one and runs a real install.
ensure_brew() {
  command -v brew >/dev/null 2>&1 && return 0

  local prefix="${MACHINE_INIT_BREW_PREFIX:-}"
  if [ -z "$prefix" ]; then
    case "$(uname -m 2>/dev/null || true)" in
      arm64) prefix="/opt/homebrew" ;;
      *)     prefix="/usr/local" ;;
    esac
  fi

  if [ ! -x "$prefix/bin/brew" ]; then
    log "no Homebrew on this machine; installing it into $prefix"
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi

  if [ ! -x "$prefix/bin/brew" ]; then
    warn "Homebrew is still not at $prefix/bin/brew, so \`age\` cannot be installed."
    warn "Install Homebrew and re-run; nothing was decrypted."
    return 4
  fi
  # A brand-new Homebrew is not on PATH yet, and the whole point of installing it was
  # to run one command out of it.
  eval "$("$prefix/bin/brew" shellenv)"
}

# `age` on the machine, installed only if it is not already there.
#
# A PRESENT `age` IS LEFT ALONE, and that is a rule rather than an optimisation. This
# script is run more than once — a second machine, a re-run after a failure — and an
# install that ran every time would upgrade the decryptor underneath a vault on a run
# whose purpose was to open it.
#
# The post-install check is here because both package managers can exit 0 having done
# nothing useful: a formula renamed, a repository not enabled, a mirror that served a
# stale index. "The installer succeeded" and "the tool is on PATH" are different
# claims, and the second one is the one restore_key needs.
ensure_age() { # <platform>
  if command -v age >/dev/null 2>&1; then
    log "\`age\` is already here; leaving it alone"
    return 0
  fi

  case "$1" in
    macos)
      ensure_brew || return $?
      # Looked for again, because ensure_brew may have just put a Homebrew on PATH that
      # had `age` in it all along.
      if command -v age >/dev/null 2>&1; then
        log "\`age\` is already here, in Homebrew; leaving it alone"
        return 0
      fi
      log "installing \`age\` with Homebrew"
      brew install age || true
      ;;
    ubuntu-lts)
      log "installing \`age\` with apt-get"
      sudo apt-get update || true
      sudo apt-get install -y age || true
      ;;
    *)
      warn "no way to install \`age\` on \`$1\`. Supported: $SUPPORTED_SYSTEMS."
      return 3
      ;;
  esac

  if ! command -v age >/dev/null 2>&1; then
    warn "\`age\` is still not on PATH after trying to install it, so no vault in that"
    warn "format can be opened. Install it by hand and re-run; nothing was decrypted."
    return 4
  fi
  log "\`age\` installed"
}

# The key, decrypted to the output path.
#
# THE VAULT IS THE ONE BESIDE THIS SCRIPT. Not `./id_ed25519.vault`, which is what the
# older scripts here default to and what makes running them from another directory a
# different procedure with a different outcome — including the outcome where a file of
# that name in whatever directory somebody happened to be in is handed to a decryptor.
# This is step zero on a machine being set up, run by a person reading a runbook, and
# the directory they are in is not a fact anybody checked.
#
# THERE IS NO FLAG TO NAME A DIFFERENT VAULT. One would be convenient and would also
# mean the script-relative resolution is never the path anything actually takes, so the
# tests that pin it would be testing a branch nobody uses. A clone somewhere else is
# how you run this against a different vault, and a clone somewhere else is a thing
# this handles by construction.
#
# OPENING THE VAULT IS DELEGATED, and only the delegation is new. decrypt_ssh_vault.sh
# beside this script already asks vault-open.sh which format the vault is in, installs
# nothing it will not call, creates ~/.ssh with the right mode and sets the key to 600.
# A second implementation of that here would be a second answer to the same question.
#
# ITS STANDARD INPUT IS CLOSED, deliberately. That script asks two yes/no questions
# whose safe answer is the default — whether to overwrite an existing key, and whether
# to make an outbound SSH connection to test the new one — and neither is a question
# this script wants answered on the person's behalf. With no stdin they take their
# defaults and the run does not stop. The one prompt that matters is unaffected,
# because the passphrase is read from the terminal and not from stdin, which is also
# why there has to be a terminal at all.
restore_key() {
  local here vault decrypt out
  here="$(script_dir)"
  vault="$here/id_ed25519.vault"
  decrypt="$here/decrypt_ssh_vault.sh"
  out="$(key_path)"

  # An existing key is left where it is, and this is checked here rather than left to
  # the overwrite prompt, which cannot be answered through a closed stdin. A re-run
  # finishing with the key it already had is the right outcome; a re-run that silently
  # replaced a working key with whatever this clone's vault holds is not.
  if [ -e "$out" ]; then
    log "the key is already at $out; leaving it alone"
    return 0
  fi

  # That there is a vault was settled by vault_gate, before anything was installed.
  if [ ! -x "$decrypt" ]; then
    warn "decrypt_ssh_vault.sh is missing from beside this script, or is not"
    warn "executable: $decrypt. This clone is incomplete; nothing was decrypted."
    return 1
  fi

  # The delegate's status is reported and never returned. See the exit codes at the top
  # of this file: its 2 is a file that is not a vault and this script's 2 is "there was
  # no terminal", so `|| return $?` would hand a caller a number belonging to a scheme
  # it is not reading.
  local drc=0
  "$decrypt" --vault-file "$vault" --output-key "$out" < /dev/null || drc=$?
  if [ "$drc" -ne 0 ]; then
    warn "the vault was not opened: decrypt_ssh_vault.sh exited $drc."
    return 5
  fi
  log "the key is at $out"
}

# WHAT THE OWNER DECLARED, and what they acknowledged. Empty until parse_args has run.
DECLARATION=""
ACKNOWLEDGED=""

# Arguments are parsed before the terminal is checked, so that --help can be read by
# the person piping this into a pager to find out why their pipe refused.
#
# THERE IS NO DEFAULT DECLARATION. A missing --machine is a usage error and not an
# assumption, because the two values do different things to the machine and a guess
# that lands on the wrong one is not visible in the output of a run that worked.
#
# THE ACKNOWLEDGEMENT TAKES THE NAME OF A FINDING. A bare flag — --force, --yes,
# --skip-recon — would be reached for by someone who has read far enough to find it and
# not far enough to know what it switched off, and it would still be there on every
# later run. Naming the finding means the argument says what is being accepted, and an
# acknowledgement of a finding that is not there is refused (see recon_gate), so it
# cannot be kept in a runbook as a permanent `yes`.
parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      --machine)
        [ "$#" -ge 2 ] || { warn "--machine takes a value: managed or unmanaged"; usage >&2; exit 1; }
        case "$2" in
          managed|unmanaged) DECLARATION="$2" ;;
          *) warn "--machine takes managed or unmanaged, not \`$2\`"; usage >&2; exit 1 ;;
        esac
        shift 2
        ;;
      --acknowledge)
        [ "$#" -ge 2 ] || { warn "--acknowledge takes the name of a finding"; usage >&2; exit 1; }
        case "$2" in
          enrolment) ACKNOWLEDGED="$2" ;;
          *) warn "there is no finding called \`$2\` to acknowledge"; usage >&2; exit 1 ;;
        esac
        shift 2
        ;;
      *)
        warn "unknown argument: $1"
        usage >&2
        exit 1
        ;;
    esac
  done

  if [ -z "$DECLARATION" ]; then
    warn "say which kind of machine this is: --machine managed, or --machine unmanaged."
    warn "It is declared rather than detected, and there is no default."
    usage >&2
    exit 1
  fi
}

main() {
  local platform=""

  parse_args "$@"
  require_tty || exit $?

  platform="$(detect_platform)" || exit $?

  recon_probe "$platform"
  recon_gate || exit $?

  # The managed route stops here, with the verdict and nothing else — including which
  # system this is, which is the first of the seven facts and is printed below rather
  # than above for that reason. What the rest of this script does is put a package
  # manager and a decryptor on the machine and write the personal bootstrap key into
  # ~/.ssh, and a run that fell through to it would be doing all of that on a machine
  # declared to be centrally managed.
  if [ "$DECLARATION" = "managed" ]; then
    recon_verdict
    exit 0
  fi

  log "this is $platform"
  recon_report

  vault_gate "$platform" || exit $?
  ensure_age "$platform" || exit $?
  restore_key || exit $?

  log "done."
}

# Only when EXECUTED, never when sourced.
#
# This file installs a package manager and writes a private key, so sourcing it to
# reach one function would, without this, be a machine setup. That is not a hypothetical
# about this repo: a sibling script here was once sourced in order to call one function
# and ran a full installer three times against a live machine, overwriting settings
# whose previous values were gone. The guard is why the suite can call these functions
# one at a time, and a test asserts that sourcing this file still runs nothing.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
