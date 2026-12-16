# Signing Git commits with a 1Password key

`bin/git-config.sh` configures **the current repository only** to sign commits and tags with an SSH key whose private half
lives in 1Password.

## Prerequisites

* Git 2.34+ and OpenSSH `ssh-keygen` 8.2+ (macOS 12+, any recent Linux).
* The key exists in 1Password and its **public** half is at `~/.ssh/pub/id_ed25519_<github-account>_github.pub`
  (`sync-pubkeys.sh` creates it from an item titled `id_ed25519_<github-account> github`; or pass any file with `-k`).
* The same public key is registered on GitHub as a **Signing Key** (Settings > SSH and GPG keys > New SSH key >
  *Key type: Signing Key*). Being registered as an authentication key is not enough.
* The commit email is a **verified** email of that GitHub account. The `ID+login@users.noreply.github.com` address always
  qualifies and keeps your real address private.

## Usage

```bash
cd /path/to/repo
~/.ssh/git-config.sh -e <verified-email> -u <github-account>      # or answer the prompts
```

Options: `-e` email, `-u` GitHub account, `-k` public key file (instead of `-u`), `-m auto|1password|agent`, `-n` do not pin the authentication key.

The script also sets `core.sshCommand` to `ssh -o IdentitiesOnly=yes -i <same .pub file>`, so `git fetch` / `git push` authenticate with that key and no other. The key must therefore also be registered on GitHub as an **Authentication Key** (a key can be registered twice, once per type).

## Two modes

| Mode | Chosen when | How Git signs |
|------|-------------|---------------|
| `1password` | 1Password's `op-ssh-sign` helper is found (desktop app installed) | Git runs `op-ssh-sign`, which signs through the app's agent |
| `agent` | otherwise (headless) | Git runs `~/.ssh/git-ssh-sign`, a small wrapper written by the script. It finds the agent that holds the key among `$SSH_AUTH_SOCK`, `$XDG_RUNTIME_DIR/openssh_agent`, `~/.ssh/agent.sock` and the 1Password sockets, then runs `ssh-keygen -Y sign` |

`-m auto` (default) picks `1password` when the helper exists. In `agent` mode the script ends by signing a test message and
tells you whether the agent holds the key.

## Several GitHub accounts on one machine

Signing uses the key you pass, but `git push` authenticates with whatever ssh offers first. `git-config.sh` therefore pins
the authentication key per repository (`core.sshCommand`, see above). To change it by hand:

```bash
git config --local core.sshCommand "ssh -o IdentitiesOnly=yes -i $HOME/.ssh/pub/id_ed25519_<account>_github.pub"
```

## Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| `warning: no running agent holds this key yet` | The agent is empty or expired. Headless: run `load-keys.sh`. The repository is already configured; just retry. |
| `error: Couldn't find key in agent?` then `fatal: failed to write commit object` | Same cause, seen at commit time. Git does **not** create an unsigned commit. |
| Commit shows "Unverified" on GitHub | The key is not registered as a *Signing Key*, or the commit email is not verified on that account. |
| `1Password's op-ssh-sign not found` with `-m 1password` | Desktop app missing. Use `-m agent`. |
| `Public key not found: ~/.ssh/pub/...` | Run `sync-pubkeys.sh`, or check the item title (`id_ed25519_<account> github`). |

Verify locally: `git -c gpg.ssh.allowedSignersFile=<file> verify-commit HEAD`, where the file contains
`<email> <public key>`.
