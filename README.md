# ssh repo (public)

This repo contains an encrypted payload for a **dedicated** SSH private key at **`~/.ssh/kernvex_id_ed25519`** (not `~/.ssh/id_ed25519`, so your default GitHub / SSH workflow elsewhere is unchanged).

> **How the identity system works:** [ARCHITECTURE.md](ARCHITECTURE.md) — the model behind `~/.ssh/config` + `~/.gitconfig`, and the public/private data strategy.
> **Adding a new company/client identity:** [ADDING_AN_IDENTITY.md](ADDING_AN_IDENTITY.md) — the invariants a folder-routed identity must satisfy (git, SSH, and the CLIs that have no folder awareness), plus a by-hand runbook that works on a machine holding nothing but this repo. `decrypt_ssh_vault.sh` here restores only the **personal** bootstrap key; every other key lives encrypted in a private repo, because this one is public.

## How Git uses this key (no global SSH side effects)

Bootstrap and `esetup/setup.sh` set **per-repository** `git config core.sshCommand` on:

- `~/kernvex/dotfiles` (submodules: `kickstart.nvim`, `tmux-sessionizer`)
- `~/kernvex/esetup` (after clone, in the bootstrap script)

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

`--vault-pass` is an ansible-vault mechanism. `age` takes its passphrase interactively
and has no file or environment equivalent, so passing `--vault-pass` for an `age` vault
is refused rather than ignored: a dropped passphrase falls back to a prompt, and a
prompt inside an unattended run hangs instead of failing.

`vault-open.sh` is the canonical copy. Every other repo that opens an encrypted key
carries it verbatim, because the first vault on a new machine is opened before any of
them is cloned — a shared library would not be there yet. Change it here and re-copy;
`tests/test-vault-format.sh` travels with it, so every copy is checked against one
contract.

## Tests

```bash
./tests/run-all.sh
```

Hermetic: both decryptors are stubs, `PATH` is replaced rather than prepended, `HOME`
is redirected, stdin is `/dev/null` and the fixture vaults are minted per run. No real
vault is read, no real key is written, nothing is installed and no packet leaves. A
suite that prints no footer is a failure whatever it exited with — read the output by
looking for failures, never by counting successes.

## Scripts

### 1) Decrypt only

Run after cloning this repo:

```bash
./decrypt_ssh_vault.sh
```

Default output: `~/.ssh/kernvex_id_ed25519`. Override with `--output-key PATH`.

You can optionally pass a vault password:

```bash
./decrypt_ssh_vault.sh --vault-pass 'YOUR_PASSWORD_HERE'
```

### 2) Full bootstrap (decrypt + clone + run `esetup`)

```bash
./bootstrap_esetup_from_ssh_repo.sh
```

Options:

- `--esetup-url URL` (default: https://github.com/kernvex/esetup.git)
- `--esetup-dir DIR` (default: ~/kernvex/esetup)
- `--output-key PATH` (default: ~/.ssh/kernvex_id_ed25519)
- `--vault-pass PASS` (optional)
- `--vault-file PATH` (default: ./id_ed25519.vault)
- `--skip-decrypt`
- `--skip-setup`

Environment:

- `ESETUP_DIR` — same as `--esetup-dir` (default `~/kernvex/esetup`)
- `TARGET_DOTFILES` — passed through to `esetup/setup.sh` (default `~/kernvex/dotfiles`)
- `ESETUP_SSH_IDENTITY` — same meaning as `--output-key`

Tip: clone this repo under `~/kernvex/ssh` so everything lives in `~/kernvex/`.
