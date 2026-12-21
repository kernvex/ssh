# ssh repo (public)

This repo contains an encrypted payload for a **dedicated** SSH private key at **`~/.ssh/kernvex_id_ed25519`** (not `~/.ssh/id_ed25519`, so your default GitHub / SSH workflow elsewhere is unchanged).

> **How the identity system works:** [ARCHITECTURE.md](ARCHITECTURE.md) — the model behind `~/.ssh/config` + `~/.gitconfig`, and the public/private data strategy.
> **Adding a new company/client identity:** [ADDING_AN_IDENTITY.md](ADDING_AN_IDENTITY.md) — the invariants a folder-routed identity must satisfy (git, SSH, and the CLIs that have no folder awareness), plus a by-hand runbook that works on a machine holding nothing but this repo. `decrypt_ssh_vault.sh` here restores only the **personal** bootstrap key; every other key lives encrypted in a private repo, because this one is public.

## How Git uses this key (no global SSH side effects)

Bootstrap and `esetup/setup.sh` set **per-repository** `git config core.sshCommand` on:

- `~/kernvex/dotfiles` (submodules: `kickstart.nvim`, `tmux-sessionizer`)
- the esetup directory, `~/kernvex/esetup` unless `--esetup-dir` names another (in the bootstrap script, after the clone or on a checkout it keeps; see [below](#an-esetup-checkout-that-already-exists) for a checkout whose `.git` is a file)

That limits use of this key to those repos only. Your normal `ssh`, `scp`, and other Git repos keep using `~/.ssh/config` and the agent as before.

Override the key path anytime with the environment variable **`ESETUP_SSH_IDENTITY`** (same default path as above).

### Optional: `~/.ssh/config` host alias

If you prefer not to use `core.sshCommand`, you can add a **separate** host (does not override `Host github.com`):

```sshconfig
Host github.com-kernvex
  HostName github.com
  User git
  IdentityFile ~/.ssh/kernvex_id_ed25519
  IdentitiesOnly yes
```

Then use remotes like `git@github.com-kernvex:kernvex/esetup.git`. The scripts above do **not** require this block.

## Vault formats

The vault is ciphertext in one of two formats, and which one is a fact about the file's own first line:

| first line | format | tool |
|---|---|---|
| `$ANSIBLE_VAULT;1.1;AES256` | ansible-vault | `ansible-vault` |
| `age-encryption.org/v1` | age | `age` |
| `-----BEGIN AGE ENCRYPTED FILE-----` | age, ASCII-armored | `age` |

`vault-open.sh` is the one place that decision is made. Every script here calls it
rather than detecting the format for itself, and **only the detected format's tool has
to be installed** — an `age` vault does not need `ansible` on the machine, which is a
200 MB dependency for one call. The format is never read from a flag or from the
filename, so nothing has to be re-encrypted for the second format to start working and
a vault can change format with nothing else changing.

Anything whose first line is none of the above is **refused before any decryptor is
reached**. The file that turns up beside a vault by accident is a plaintext private
key, and the one thing that must never happen to it is being handed to a tool that
writes its output somewhere else.

`vault-open.sh` is the canonical copy. Every other repo that opens an encrypted key
carries it verbatim, because the first vault on a new machine is opened before any of
them is cloned — a shared library would not be there yet. Change it here and re-copy;
`tests/test-vault-format.sh` travels with it, so every copy is checked against one
contract.

## The passphrase is typed, and `--vault-pass` is gone

**Breaking change.** `decrypt_ssh_vault.sh --vault-pass PASS` and
`bootstrap_esetup_from_ssh_repo.sh --vault-pass PASS` are **removed**, not deprecated.
Both scripts refuse the flag by name as an unknown argument, and neither writes a
temporary password file on any path. A command line carrying it has to drop it, and the
passphrase is typed at the prompt the decryptor raises. Nothing about either vault
format changed, so the same vaults still open the same way.

The flag put the passphrase into a running process's `ps` output, where every account
on the machine can read it, and then into a file on disk for `ansible-vault` to read
back. Its only caller was a person at a keyboard, because nothing here opens a key
vault unattended: there is no launchd agent and no CI workflow that does, the private
identity repo's restore prompts, and `init.sh` refuses to run at all without a
terminal. What a caller with genuinely no terminal would need, and why it is
deliberately unused, is in
[ADDING_AN_IDENTITY.md](ADDING_AN_IDENTITY.md#the-non-interactive-route-and-why-it-is-unused).

## Tests

```bash
./tests/run-all.sh
```

Hermetic: both decryptors are stubs, `PATH` is replaced rather than prepended, `HOME`
is redirected, stdin is `/dev/null` and the fixture vaults are minted per run. No real
vault is read, no real key is written, nothing is installed and no packet leaves. A
suite that prints no footer is a failure whatever it exited with — read the output by
looking for failures, never by counting successes.

`init.sh` is never run from this clone. Its cases run a staged copy under a temp root
carrying a fixture vault, from a working directory that is also under that root, with
the environment started from `env -i` and the two absolute paths it resolves redirected
through the seams above. The harness aborts the whole suite rather than failing a case
if the fake home is ever this machine's own, because that is not a failing test — it is
a test that must not run. It needs `script(1)` to allocate a terminal, because the gate
under test is a real `[ -t 0 ]` and there is nothing to fake it with.

The machine probes are stubs too, and the fence is asserted not to reach a single one of
them: `profiles`, `fdesetup` and the rest read this machine's own state, so the suite
never runs one. `fdesetup status`'s two answers are quoted from its man page; the two
enrolment labels are the shape the parser was written against, which is why it matches a
substring of each label and why a case drives a reworded one. The fixture values are
obvious fixtures — an `example.com` realm, a `com.example` extension — so that a report
built by echoing a probe's raw output back can be told apart from one built by reading
it.

## Scripts

### 0) A machine with nothing on it

```bash
./init.sh --machine unmanaged
```

Clone this repo, run that, and the personal bootstrap key is decrypted at
`~/.ssh/kernvex_id_ed25519`. It detects the system, reads what the machine already is,
puts `age` on the machine if `age` is not already there, and restores the key.
Supported: **macOS**, and **Ubuntu LTS** — anything else is refused by name rather than
attempted.

The vault here is in `age` format, so `age` is the only tool the key needs.

Four things about it are worth knowing before you run it:

- **Which kind of machine this is, is declared.** `--machine managed` or
  `--machine unmanaged`, required, with no default, because the two do different things
  and a guess that lands on the wrong one is invisible in the output of a run that
  worked. Under `managed` the run prints its verdict and stops, installing nothing
  and restoring no key.
- **It refuses without a terminal.** The vault's passphrase is typed by a human and is
  read from the terminal, so a run inside a pipe or an unattended runner would stop at
  the prompt having already installed a package manager and a package. The refusal is
  the first thing that happens, so it costs the machine nothing, and there is no flag to
  get past it.
- **It finds its vault beside itself**, never at `./id_ed25519.vault`. Running it from
  another directory is the same procedure with the same outcome. There is deliberately
  no option to name a different vault: a clone somewhere else is how you point it at
  one.
- **It is the only thing here that installs `age`.** The scripts below refuse by name
  instead and point at this one, so there is never a second installer disagreeing about
  which version the machine has. On macOS it installs Homebrew first if there is none,
  because on a Mac out of its box there is no other way to get a package.

Re-running it is safe: a present `age` is left alone, and a key already at the output
path is left alone rather than replaced with whatever this clone's vault holds.

Whether an Ubuntu counts as LTS is read from the distribution's own `PRETTY_NAME`, which
is the only os-release field that carries the word on every LTS release — `VERSION` has
it on 24.04 and not on 22.04.

#### What it reads about the machine, and the one declaration it refuses

Before anything is installed, it reports seven facts about the machine as found:

| | |
|---|---|
| OS | the macOS version if the machine states a plain one, or Ubuntu's `PRETTY_NAME` |
| enrolment | `detected`, `none detected` or `not determined` |
| zero-touch provisioning | the same three |
| disk encryption | `on`, `off` or `not determined` |
| endpoint agents | whether an extension of the endpoint-security category is registered |
| `git` | `present` or `absent` |
| `age` | the same, as found before this run installs it |

`not determined` is not a synonym for `none detected`. A probe that is missing or has no
line for the question has told the run nothing, and reporting `none` there would be a
claim it is in no position to make. When a probe exits non-zero, what it found still
counts, but a "no", an "off" or an empty list from it is `not determined`.

Every probe is a bare command name — `profiles`, `fdesetup`, `systemextensionsctl` and
`sw_vers` on macOS, `realm` and `lsblk` on Ubuntu — so it resolves through `PATH`, which
is the thing a test can replace. Their answers are re-stated in this script's own words.
The one exception is the macOS version, which is printed only when it is nothing but a
version number. On Ubuntu, zero-touch provisioning and
endpoint agents read `not determined`: there is no registry there answering either
question, and the alternative is a list of product names to keep up to date that answers
"no" for everything not on it.

**The finding is advisory; the declaration is yours. One direction is refused.**
Declaring `unmanaged` where enrolment was detected stops the run before anything is
installed or written, prints the finding, and names the argument that lets the
declaration stand as it is:

```bash
./init.sh --machine unmanaged --acknowledge enrolment
```

Declaring `managed` is never refused, and prints a verdict rather than the seven facts.
The asymmetry is the point: stating the stricter of the two declarations must cost
nothing. **There is no flag that overrides the refusal**, and `--acknowledge` is not
one — it names a finding, and on a machine where that finding was not detected it is
refused rather than ignored, so it cannot be kept in a runbook as a standing yes.

Exit codes: `0` the declaration is satisfied, `1` the command line or this clone is
incomplete, `2` no terminal, `3` an unsupported system, `4` `age` could not be
installed, `5` the vault was not opened, `6` the declaration was refused. A `5` covers a
vault in no known format and one whose tool is missing with nothing here to install it,
where nothing was installed or written, and also a decrypt step that ran and failed. A
clone with no vault in it is a `1`, and that too is found before anything is installed.

| | |
|---|---|
| `ESETUP_SSH_IDENTITY` | where the decrypted key goes (default `~/.ssh/kernvex_id_ed25519`) |
| `MACHINE_INIT_OS_RELEASE` | the os-release file to read (default `/etc/os-release`) |
| `MACHINE_INIT_BREW_PREFIX` | where Homebrew is, if it is not on `PATH` |

The last two are seams rather than conveniences: they resolve absolute paths, and an
absolute path is the one thing a test cannot fence off with `PATH`. They are what lets
the Linux branch and the no-package-manager branch be driven on a machine that is
neither.

### 1) Decrypt only

Run after cloning this repo:

```bash
./decrypt_ssh_vault.sh
```

Default output: `~/.ssh/kernvex_id_ed25519`. Override with `--output-key PATH`. It asks
for the vault's passphrase and there is no argument that supplies one — see
[the section above](#the-passphrase-is-typed-and---vault-pass-is-gone).

### 2) Full bootstrap (decrypt + clone + run `esetup`)

```bash
./bootstrap_esetup_from_ssh_repo.sh
```

Options:

- `--esetup-url URL` (default: https://github.com/kernvex/esetup.git)
- `--esetup-dir DIR` (default: ~/kernvex/esetup)
- `--output-key PATH` (default: ~/.ssh/kernvex_id_ed25519)
- `--vault-file PATH` (default: ./id_ed25519.vault)
- `--skip-decrypt`
- `--skip-setup`

Environment:

- `ESETUP_DIR` — same as `--esetup-dir` (default `~/kernvex/esetup`)
- `TARGET_DOTFILES` — passed through to `esetup/setup.sh` (default `~/kernvex/dotfiles`)
- `ESETUP_SSH_IDENTITY` — same meaning as `--output-key`

Tip: clone this repo under `~/kernvex/ssh` so everything lives in `~/kernvex/`.

#### An esetup checkout that already exists

The default, `~/kernvex/esetup`, is the standalone layout: the bootstrap clones esetup
there. When esetup is already checked out somewhere else, for example as a component of a
larger checkout, point the bootstrap at it with `--esetup-dir DIR` or `ESETUP_DIR=DIR`.
What it then does depends on `DIR/.git`, and `test -d DIR/.git` tells you which case you
are in.

- **`DIR/.git` is a directory** (an ordinary clone). The bootstrap asks whether to replace
  it, defaulting to No.
  - **No**, or no answer at all (an empty line, or stdin at end of file), keeps the
    checkout exactly as it is: nothing is fetched or pulled and its remote is not switched
    to SSH. If the decrypted key exists, `core.sshCommand` is written into that
    checkout's git config, as it is after a fresh clone. Its `setup.sh` then runs, unless
    `--skip-setup` was given.
  - **Yes** runs `rm -rf DIR`, uncommitted and unpushed work included, and clones esetup
    into `DIR` again from `--esetup-url`.
- **`DIR/.git` is a file**, as it is in a git submodule and in a linked worktree. The
  bootstrap only recognises a checkout by a `.git` *directory*, so it does not ask
  anything: it goes straight to `git clone`, which refuses because `DIR` is not empty, and
  the script stops there with git's `already exists and is not an empty directory` error.
  Nothing in `DIR` is changed or deleted. By then the decrypt step has already run, so
  the key is in place, but `core.sshCommand` is not set on `DIR` and `setup.sh` has not
  run. No option skips the clone (`--skip-setup` still clones), so for such a checkout run
  its `setup.sh` yourself, with the `ESETUP_SSH_IDENTITY` and `TARGET_DOTFILES` the
  bootstrap would have exported.

A directory that exists with no `.git` at all behaves the same way: an empty one is cloned
into, and a non-empty one stops the run at `git clone`.
