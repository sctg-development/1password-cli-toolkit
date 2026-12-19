# 1password-cli-toolkit

Small shell and PowerShell helpers to use SSH keys stored in **1Password** with
OpenSSH and Git, on **macOS, Linux and Windows**, with or without the 1Password
desktop app.

## The idea in 30 seconds

Your SSH key has two halves, and they live in different places:

| Half | Where it lives | Role |
|------|----------------|------|
| **Private** key | Only in 1Password | Signs the login / the commit. It never touches the disk. |
| **Public** key | A `.pub` file in `~/.ssh/pub/` | Tells `ssh` **which** key to ask the agent for. Not secret. |

An *SSH agent* is the program that holds the private keys and signs on behalf of
`ssh` and `git`. This toolkit makes sure that (1) an agent holds your keys and
(2) the matching `.pub` files exist.

> A `.pub` file alone does **not** let you log in. If the agent is empty,
> `ssh -i key.pub ...` fails with `invalid format` (ssh falls back to reading the
> `.pub` as a private key) followed by `Permission denied (publickey)`.

## Tools

| Tool | Platform | What it does |
|------|----------|--------------|
| [`bin/sync-pubkeys.sh`](bin/sync-pubkeys.sh) | macOS, Linux | Exports the **public** half of every SSH key of your vaults to `~/.ssh/pub/<item title>.pub` |
| [`windows/Sync-PubKeys.ps1`](windows/Sync-PubKeys.ps1) | Windows | Same, in PowerShell |
| [`bin/load-keys.sh`](bin/load-keys.sh) | macOS, Linux (**headless only**) | Loads the private keys into a local `ssh-agent` through a service account, never writing them to disk |
| [`bin/git-config.sh`](bin/git-config.sh) | macOS, Linux, **Git Bash (Windows)** | Configures one Git repository to sign commits and tags, and to authenticate (`core.sshCommand`), with an SSH key from 1Password |
| [`windows/Git-Config.ps1`](windows/Git-Config.ps1) | Windows | Same, in PowerShell (desktop app mode only) |
| [`bin/git-clone.sh`](bin/git-clone.sh) | macOS, Linux, **Git Bash (Windows)** | Clones a GitHub SSH URL with the right key, then runs `git-config.sh` in the clone |
| [`windows/Git-Clone.ps1`](windows/Git-Clone.ps1) | Windows | Same, in PowerShell |

## Which setup is mine?

```
Do you have the 1Password desktop app on this machine?
├── yes ──► Setup A: the app's SSH agent holds the keys.
│           You only need sync-pubkeys.sh (and git-config.sh for signing).
└── no  ──► Setup B: headless server / CI box.
            A service account feeds a plain ssh-agent with load-keys.sh
            (see docs/headless.md), then sync-pubkeys.sh and git-config.sh.
```

## Setup A: desktop app (macOS, Linux, Windows)

**1. Put the keys in 1Password.** Each key must be an item of category **SSH Key**
(not a Secure Note or a bare `.pub` file). Name items `id_ed25519_<account>_github`
style, or `user@host`; the item title becomes the `.pub` file name.

**2. Enable the app's agent.** Settings > Developer > *Use the SSH agent*.
Also enable *Integrate with 1Password CLI* (needed by `sync-pubkeys.sh`).

**3. Expose the right vaults.** By default the agent only offers keys from the
*Private* / *Personal* vault. For keys stored in other vaults, list them in
`~/.config/1Password/ssh/agent.toml` (Windows: `%LOCALAPPDATA%\1Password\config\ssh\agent.toml`):

```toml
[[ssh-keys]]
vault = "Infrastructure"

[[ssh-keys]]
vault = "GitHub"
```

**4. Point ssh at the app's agent** in `~/.ssh/config` (use a literal path):

```
Host *
  IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"   # macOS
  # IdentityAgent ~/.1password/agent.sock                                            # Linux
```

**5. Check that the agent really holds your keys.** This is the test to run first
whenever something fails:

```bash
# macOS; on Linux use SSH_AUTH_SOCK=~/.1password/agent.sock
SSH_AUTH_SOCK="$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock" ssh-add -L
```

You must see one line per key. `The agent has no identities` means step 1 or 3 is
wrong (see [Troubleshooting](#troubleshooting)).

**6. Export the public keys and select them per host.**

```bash
git clone git@github.com:sctg-development/1password-cli-toolkit.git
cd 1password-cli-toolkit
install -d -m 700 ~/.ssh
install -m 700 bin/*.sh ~/.ssh/        # the scripts look for each other in ~/.ssh

~/.ssh/sync-pubkeys.sh -u -p           # -u: use the app, not a service account; -p: prune stale files
```

```
# ~/.ssh/config
Host github.com
  IdentityFile ~/.ssh/pub/id_ed25519_<account>_github.pub
  IdentitiesOnly yes          # offer ONLY this key, see "Too many authentication failures"
```

Test: `ssh -T git@github.com`.

**7. (Optional) Sign commits** with the same key:

```bash
cd /path/to/your/repo
~/.ssh/git-config.sh -e <verified-email> -u <github-account>
```

`-e auto` builds your GitHub no-reply address (`<id>+<login>@users.noreply.github.com`) for you from the account (`-u`, or the one named in the key file), by reading the numeric id from the GitHub API. The `.sh` scripts then need `curl` and `jq` (the script prints how to install `jq` if it is missing); the PowerShell scripts need nothing extra (`-Email auto`).

**Cloning a new repository** does both steps at once (the key is pinned before the clone, so the right account is used from the first call):

```bash
~/.ssh/git-clone.sh -u <github-account> -e <verified-email> git@github.com:<owner>/<repo>.git [directory]
```

The URL must be a GitHub SSH URL (`git@github.com:owner/repo.git` or `ssh://git@github.com/owner/repo.git`); anything else is refused.

Windows: follow [docs/windows.md](docs/windows.md) instead of steps 3 to 6.

## Setup B: headless machine (service account)

No desktop app means no 1Password agent. Follow [docs/headless.md](docs/headless.md):
create read-only service accounts, declare their token variables in
`~/.ssh/op-vaults.conf` (template: [examples/op-vaults.conf.example](examples/op-vaults.conf.example)),
then:

```bash
~/.ssh/load-keys.sh          # private keys -> local ssh-agent, 8 h lifetime
~/.ssh/sync-pubkeys.sh       # public keys  -> ~/.ssh/pub
```

## Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| `Load key "...pub": invalid format` then `Permission denied (publickey)` | The agent holds no matching key, so ssh tried to parse the `.pub` as a private key. Run the `ssh-add -L` check (step 5). |
| `ssh-add -L`: `The agent has no identities` | The item is not of category *SSH Key*, or its vault is not listed in `agent.toml`. Restart 1Password after editing `agent.toml`. |
| Windows: `ssh -T git@github.com` works but `git clone` / `git push` fails with `invalid format` then `Permission denied (publickey)` | `git` runs Git for Windows' bundled MSYS ssh, which cannot reach the agent's named pipe. Set `core.sshCommand` to `C:/Windows/System32/OpenSSH/ssh.exe ...` (the scripts do it, see [docs/windows.md](docs/windows.md)). |
| `ssh-add -L` fails with `Error connecting to agent` | The *Use the SSH agent* option is off, or the app is not running / locked. |
| `ssh-add -L` works only with the explicit socket, not in your shell | `SSH_AUTH_SOCK` points to the system agent. That is fine: `IdentityAgent` in `~/.ssh/config` overrides it for `ssh` and `git`. |
| `Too many authentication failures` | The agent offered all its keys and the server gave up (`MaxAuthTries`). Add `IdentitiesOnly yes` and an `IdentityFile ...pub` to the host. |
| `sync-pubkeys.sh` finds nothing (`[]`) | `OP_SERVICE_ACCOUNT_TOKEN` is set and hides your own vaults. Use `-u`. |
| Commit shows *Unverified* on GitHub | See [docs/commit-signing.md](docs/commit-signing.md). |

## Documentation

* [docs/headless.md](docs/headless.md) - service accounts, several vaults, systemd agent, `ssh_config`, Ansible.
* [docs/commit-signing.md](docs/commit-signing.md) - signing Git commits with a 1Password key, troubleshooting.
* [docs/code-signing.md](docs/code-signing.md) - Authenticode signing of the `.ps1` scripts (pre-commit hook, 1Password, trust for cloners).
* [docs/windows.md](docs/windows.md) - `Sync-PubKeys.ps1` and the 1Password agent on Windows.
* [examples/](examples) - `op-vaults.conf` and `ssh_config` templates.

* [skills/1password-ssh-toolkit/SKILL.md](skills/1password-ssh-toolkit/SKILL.md) - an agent skill (Claude Code and compatible):
  diagnosis order, safety rules and commands. Install it with
  `cp -r skills/1password-ssh-toolkit ~/.claude/skills/` (or into a project's `.claude/skills/`).

Every script prints its options with `-h`.

## Security model

* `sync-pubkeys.sh` and `Sync-PubKeys.ps1` request **only the `public key` field**; a private key never passes through them.
* `load-keys.sh` is the only tool that handles private keys: `op read | ssh-add -`, no file, no variable, nothing printed,
  limited lifetime (`-t`, default 8 h).
* Service account tokens are read from **environment variables whose names** are listed in `op-vaults.conf`; the file never
  contains a token. Give the service account **read-only** access to the vaults it needs.
* Anyone who can read a token can load every key of its vaults: keep the file that exports it at mode `600`.

## Status and limits

Tested on **Linux (Ubuntu, headless, service accounts)** and on **Windows 11** (PowerShell scripts, Windows OpenSSH and the
1Password agent). The macOS socket location and commit signing through 1Password's `op-ssh-sign` follow 1Password's
documentation but have **not been exercised end to end** yet. Reports and fixes are welcome.

* `libssh` (used by Ansible's `network_cli` with `ansible-pylibssh`) does not expand environment variables in
  `IdentityAgent`: use a literal socket path (see docs/headless.md).
* Scripts are compatible with bash 3.2 (macOS default) and need `op` (1Password CLI v2) and `jq`.

## License

[MIT](LICENSE) - Copyright (c) 2026 SCTG Development - Ronan LE MEILLAT
