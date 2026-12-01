#!/usr/bin/env bash
# init.sh — step zero on a machine you own.
#
#   ./init.sh
#
# One clone of this repo and one run of this script takes a machine that has nothing on
# it to a machine holding the personal bootstrap key, decrypted, at
# ~/.ssh/kernvex_id_ed25519. It does three things and then stops: it works out which of
# the two supported systems it is on, it puts `age` on the machine if `age` is not
# already there, and it restores the key. What comes after that is somebody else's
# script.
#
# SCOPE. It installs a decryptor and opens one vault. Everything else a machine needs
# belongs to some other script, and nothing here depends on which: every statement in
# this file is a statement about a machine and about a key.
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
#   0   the key is at the output path
#   1   something this script needs is not where it has to be
#   2   there is no terminal, so nothing was attempted
#   3   this system is not one of the two supported
#   4   `age` is not on the machine and could not be put there
#   5   the vault was not opened
#
# 2, 3 and 4 are deliberately distinct. A missing terminal is fixed by running it
# differently, an unsupported system is not fixed at all, and a failed install is
# retried — and a caller that cannot tell them apart tells the person to do the wrong
# one.
#
# 5 IS THIS SCRIPT'S OWN CODE AND NEVER THE DELEGATE'S. decrypt_ssh_vault.sh has its own
# scheme, documented in vault-open.sh, and three of its codes are numbers this list has
# already spent on something else — its 2 is a file that is not a vault, which here
# would read as "there was no terminal". Passing a status through is the cheapest line of
# code and leaves a caller holding a number without knowing whose it is, so every failure
# of the delegate becomes 5 and the delegate's own status is printed instead.
#
# Portability: bash 3.2, the macOS system bash, and POSIX utilities only. This is the
# first thing that runs on a machine with nothing installed on it.

set -euo pipefail

# The two systems this supports, written once. The refusal and the installer read the
# same string, so the message cannot promise a system the installer has no branch for.
SUPPORTED_SYSTEMS="macOS, and Ubuntu LTS"

log()  { printf '%s\n' "init: $*"; }
warn() { printf '%s\n' "init: $*" >&2; }

usage() {
  cat <<'HELP'
Usage: ./init.sh

Takes a machine from nothing to the personal bootstrap key, decrypted at
~/.ssh/kernvex_id_ed25519. Supported: macOS, and Ubuntu LTS.

  -h, --help   Show help

It takes no other options. In particular there is no way to name the vault: it is
always the one beside this script, so that running this from another directory is the
same procedure rather than a different one.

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
  out="${ESETUP_SSH_IDENTITY:-$HOME/.ssh/kernvex_id_ed25519}"

  # An existing key is left where it is, and this is checked here rather than left to
  # the overwrite prompt, which cannot be answered through a closed stdin. A re-run
  # finishing with the key it already had is the right outcome; a re-run that silently
  # replaced a working key with whatever this clone's vault holds is not.
  if [ -e "$out" ]; then
    log "the key is already at $out; leaving it alone"
    return 0
  fi

  if [ ! -r "$vault" ]; then
    warn "there is no vault beside this script at $vault."
    warn "This clone is incomplete; nothing was decrypted."
    return 1
  fi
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

# Arguments are parsed before the terminal is checked, so that --help can be read by
# the person piping this into a pager to find out why their pipe refused.
parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      *)
        warn "unknown argument: $1"
        usage >&2
        exit 1
        ;;
    esac
  done
}

main() {
  local platform=""

  parse_args "$@"
  require_tty || exit $?

  platform="$(detect_platform)" || exit $?
  log "this is $platform"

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
