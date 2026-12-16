# 1password-cli-toolkit

Small shell and PowerShell helpers that use SSH keys stored in **1Password**
with OpenSSH and Git, on **macOS, Linux and Windows**, with or without the
1Password desktop app.

| Tool | Platform | What it does |
|------|----------|--------------|
| [`bin/sync-pubkeys.sh`](bin/sync-pubkeys.sh) | macOS, Linux | Exports the **public** half of every SSH key of your vaults to `~/.ssh/pub/<item>.pub` |
| [`windows/Sync-PubKeys.ps1`](windows/Sync-PubKeys.ps1) | Windows | Same, in PowerShell |
| [`bin/load-keys.sh`](bin/load-keys.sh) | macOS, Linux (headless) | Loads the private keys into a local `ssh-agent` through a service account, never writing them to disk |
| [`bin/git-config.sh`](bin/git-config.sh) | macOS, Linux | Configures one Git repository to sign commits and tags with an SSH key from 1Password |

## Which setup is mine?

```
Do you have the 1Password desktop app on this machine?
├── yes ──► enable its SSH agent (Settings > Developer), then
│           run sync-pubkeys (so ssh knows WHICH key to ask for) and git-config
└── no  ──► headless server / CI box
            use a service account: load-keys.sh feeds a plain ssh-agent
            (see docs/headless.md), then sync-pubkeys + git-config as above
```

* **With the desktop app** the private keys never leave 1Password: the app's own
  agent signs. You only need the public key files on disk, so that OpenSSH can
  select the right key (`IdentityFile ~/.ssh/pub/<name>.pub` + `IdentitiesOnly yes`).
* **Without it** (no screen, no app) the 1Password agent is not available.
  `load-keys.sh` reads the keys with a read-only service account and pipes them
  straight into `ssh-add`, with a lifetime so the agent forgets them.

## Quick start

```bash
git clone git@github.com:sctg-development/1password-cli-toolkit.git
cd 1password-cli-toolkit
install -d -m 700 ~/.ssh
install -m 700 bin/*.sh ~/.ssh/        # the scripts look for each other in ~/.ssh

# 1. export public keys   (desktop app, or a service account token in the environment)
~/.ssh/sync-pubkeys.sh

# 2. headless only: load private keys into an agent (see docs/headless.md for the config file)
cp examples/op-vaults.conf.example ~/.ssh/op-vaults.conf && chmod 600 ~/.ssh/op-vaults.conf
~/.ssh/load-keys.sh

# 3. sign the commits of a repository
cd /path/to/your/repo
~/.ssh/git-config.sh -e <verified-email> -u <github-account>
```

On Windows: [docs/windows.md](docs/windows.md).

## Documentation

* [docs/headless.md](docs/headless.md) - service accounts, several vaults, systemd agent, `ssh_config`, Ansible.
* [docs/commit-signing.md](docs/commit-signing.md) - signing Git commits with a 1Password key, troubleshooting.
* [docs/windows.md](docs/windows.md) - `Sync-PubKeys.ps1` and the 1Password agent on Windows.
* [examples/](examples) - `op-vaults.conf` and `ssh_config` templates.

## Security model

* `sync-pubkeys.sh` and `Sync-PubKeys.ps1` request **only the `public key` field**; a private key never passes through them.
* `load-keys.sh` is the only tool that handles private keys: `op read | ssh-add -`, no file, no variable, nothing printed,
  limited lifetime (`-t`, default 8 h).
* Service account tokens are read from **environment variables whose names** are listed in `op-vaults.conf`; the file never
  contains a token. Give the service account **read-only** access to the vaults it needs.
* Anyone who can read a token can load every key of its vaults: keep the file that exports it at mode `600`.

## Status and limits

Written and tested on **Linux (Ubuntu, headless, service accounts)**. The desktop-app paths - `git-config.sh` with
1Password's `op-ssh-sign`, the macOS socket location, and everything on Windows - follow 1Password's documentation but have
**not been exercised end to end** in this release. Reports and fixes are welcome.

* `libssh` (used by Ansible's `network_cli` with `ansible-pylibssh`) does not expand environment variables in
  `IdentityAgent`: use a literal socket path (see docs/headless.md).
* Scripts are compatible with bash 3.2 (macOS default) and need `op` (1Password CLI v2) and `jq`.

## License

[MIT](LICENSE) - Copyright (c) 2026 SCTG Development - Ronan LE MEILLAT
