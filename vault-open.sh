#!/usr/bin/env bash
# vault-open.sh — open an encrypted key vault, whichever format it is in.
#
# Source it; it defines functions and does nothing else:
#
#   . "$(dirname "$0")/vault-open.sh"
#   vault_format  <vault>                        # prints: ansible-vault | age
#   vault_decrypt <vault> <output> [passfile]    # writes the plaintext to <output>
#   vault_open_contract                          # prints the contract version
#
# WHY THIS FILE EXISTS AT ALL. Two encryption formats are in use at once, and the
# scripts that open a vault are spread across separate repositories cloned at
# different moments. If each one detected the format for itself there would be
# several answers to one question, they would drift apart one commit at a time, and
# the direction they drift in is the dangerous one: a site that guesses wrong hands a
# file to the wrong tool. So the decision is made here, once, and every site calls it.
#
# THE FORMAT IS READ FROM THE VAULT'S OWN FIRST LINE. Never from a flag, never from
# the filename. A flag can be wrong on the command line of a machine being set up for
# the first time, and a filename convention is a promise nobody can keep across three
# repositories — rename a file and the key stops opening. The first line is part of
# the ciphertext: it travels with the file, it is written by the tool that encrypted
# it, and it cannot disagree with the body. It also means NOTHING HAS TO BE
# RE-ENCRYPTED for a second format to start working.
#
# The three header literals below are the whole of the detection, and each is quoted
# from the format's own definition rather than remembered:
#
#   $ANSIBLE_VAULT;1.1;AES256                 ansible-vault's envelope header. Matched
#                                             by its `$ANSIBLE_VAULT;` prefix because
#                                             the version and cipher vary and a
#                                             vault-id label is appended after the
#                                             cipher when one is used.
#   age-encryption.org/v1                     the age v1 file's first line, given in
#                                             the format spec's ABNF as
#                                             `v1-line = %s"age-encryption.org/v1" LF`.
#                                             Matched EXACTLY: the spec fixes the whole
#                                             line, so a prefix match would only widen
#                                             what counts as a vault.
#   -----BEGIN AGE ENCRYPTED FILE-----        age's ASCII armor, which is strict PEM
#                                             with the label `AGE ENCRYPTED FILE`
#                                             (age's armor package names both the
#                                             header and the label). Armored output is
#                                             what a vault committed to a git
#                                             repository wants to be, so it is
#                                             recognised here rather than left for the
#                                             day somebody uses `-a`.
#
# ANYTHING ELSE IS REFUSED, AND REFUSED HERE. This matters more than it looks. The
# file that turns up in a vault directory by accident is a PLAINTEXT PRIVATE KEY — a
# key copied in to be encrypted later, a decrypt written back to the wrong path. Both
# decryptors would reject it, so a fall-through would even exit non-zero. What a
# fall-through would also do is run a tool over a private key with a passphrase prompt
# in front of a tired person at a terminal, and `ansible-vault decrypt <file>` with no
# output flag writes its result BACK OVER ITS INPUT. Refusing before any tool is
# reached is the only version of this that cannot go wrong, which is why the test
# suite asserts that no decryptor was invoked rather than that the run failed.
#
# THE OUTPUT PATH IS ALWAYS PASSED EXPLICITLY. `ansible-vault decrypt <file>` with no
# `--output` overwrites the vault with its own plaintext; `age --decrypt <file>` with
# no `--output` writes the plaintext to standard output, where it lands in a log, a
# scrollback or a pipe. Neither form is constructible through this file.
#
# A PASSPHRASE FILE IS PASSED TO ansible-vault ONLY. `age` itself has no flag and no
# environment variable for one: age(1) says "the passphrase will be requested
# interactively". There is a way round the prompt, `age-plugin-batchpass`, a first-party
# plugin released with age v1.3.0, and it is deliberately not used here. The canonical
# repo's ADDING_AN_IDENTITY.md says why. So a passphrase file for an age vault is
# refused by name instead of dropped, because dropping it would fall back to an
# interactive prompt, and an interactive prompt inside an unattended run hangs rather
# than fails.
#
# CLEANUP IS ASYMMETRIC BECAUSE THE TOOLS ARE. `ansible-vault` writes no output file
# when a decrypt fails. age(1) says the opposite in as many words: "If an error occurs
# during decryption, partial output might still be generated, but only if it was
# possible to securely authenticate it", and it exits non-zero unless the whole input
# decrypted. A half-written private key at the declared path is worse than no file,
# because every later check — a restore deciding whether to act, ssh deciding what to
# offer — reads a file being there as the key being there. So a failed age decrypt has
# its output removed.
#
# THE KEY IS CREATED 0600, NOT SET TO IT AFTERWARDS. `ansible-vault` does that itself.
# `age` leaves the mode to the umask, which is normally 0644, and a run killed before the
# caller's chmod would leave a key the whole machine can read. So `age` runs under a
# umask of 077, in a subshell because this file is sourced and the caller's own umask is
# not ours to change. An output that is already there keeps its mode, so a caller that
# means to replace one removes it first.
#
# Exit codes, which callers branch on:
#
#   0   decrypted
#   1   the decryptor ran and failed (a wrong passphrase, a corrupt vault)
#   2   the vault's format was not recognised, or the file is not readable
#   3   the tool that format needs is not on PATH
#   4   a passphrase file was supplied for an age vault, which is not supported here
#   64  called wrongly (missing argument), which is a defect in the caller
#
# 1 and 3 are deliberately distinct: a wrong passphrase is retried by the person at
# the keyboard, a missing tool is installed, and a caller that cannot tell them apart
# tells the person to do the wrong one.
#
# THIS FILE IS THE CANONICAL COPY. Other repositories that open a vault carry it
# verbatim, because the first vault on a new machine is opened before any of them is
# cloned and a shared dependency would therefore not be there yet. Change it here and
# re-copy; `tests/test-vault-format.sh` travels with it and is byte-identical too, so
# every copy is checked against the same contract.
#
# Portability: bash 3.2, the macOS system bash, and POSIX utilities only. This is the
# first thing that runs on a machine with nothing installed on it.

# Bumped when the contract above changes, so that a copy left behind at an older
# contract is visible to a reviewer of either repository rather than only to someone
# holding both.
vault_open_contract() { printf '%s\n' "1"; }

# vault_format <vault> — prints the format name on stdout, nothing on refusal.
vault_format() {
  local file="${1:-}"
  [ -n "$file" ] || { echo "vault_format: no vault named" >&2; return 64; }
  if [ ! -r "$file" ]; then
    echo "vault: cannot read $file" >&2
    return 2
  fi
  # The FIRST line and only the first line. `read` stops at the first newline, so a
  # header further down the file — which is what a plaintext key with a stray quoted
  # header in it looks like — is not a header.
  local line=""
  IFS= read -r line < "$file" 2>/dev/null
  case "$line" in
    '$ANSIBLE_VAULT;'*)                  printf '%s\n' "ansible-vault"; return 0 ;;
    'age-encryption.org/v1')             printf '%s\n' "age"; return 0 ;;
    '-----BEGIN AGE ENCRYPTED FILE-----') printf '%s\n' "age"; return 0 ;;
  esac
  echo "vault: $file is in no format this knows — its first line is neither an" >&2
  echo "       ansible-vault header nor an age header, so it has not been handed to" >&2
  echo "       any decryptor. If it is a plaintext key, it does not belong here." >&2
  return 2
}

# vault_decrypt <vault> <output> [passphrase-file]
vault_decrypt() {
  local file="${1:-}" out="${2:-}" passfile="${3:-}"
  [ -n "$file" ] || { echo "vault_decrypt: no vault named" >&2; return 64; }
  # An empty output path is the in-place form by another route: the flag would be
  # built with an empty value, or dropped. Refused before anything runs.
  [ -n "$out" ] || { echo "vault_decrypt: no output path named for $file" >&2; return 64; }

  local fmt
  fmt="$(vault_format "$file")" || return 2

  local tool="$fmt"
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "vault: $file is $fmt ciphertext and \`$tool\` is not on PATH." >&2
    echo "       Install $tool and re-run. Nothing was decrypted." >&2
    return 3
  fi

  case "$fmt" in
    ansible-vault)
      if [ -n "$passfile" ]; then
        ansible-vault decrypt "$file" --output "$out" --vault-password-file "$passfile" || return 1
      else
        ansible-vault decrypt "$file" --output "$out" || return 1
      fi
      return 0
      ;;
    age)
      if [ -n "$passfile" ]; then
        echo "vault: $file is age ciphertext. age itself has no passphrase-file option," >&2
        echo "       and the plugin that can read one is deliberately not used here, so the" >&2
        echo "       passphrase is requested interactively. Re-run without the file, at a" >&2
        echo "       terminal. Nothing was decrypted." >&2
        return 4
      fi
      if ( umask 077; age --decrypt --output "$out" "$file" ); then
        return 0
      fi
      # age can leave authenticated partial output behind; ansible-vault cannot. A
      # half-written key at the declared path reads as a working key to everything
      # downstream, so it goes.
      rm -f "$out"
      return 1
      ;;
  esac
  return 2
}
