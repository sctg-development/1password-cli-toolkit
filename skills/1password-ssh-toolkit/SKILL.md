---
name: 1password-ssh-toolkit
description: Set up, diagnose and repair SSH keys stored in 1Password with OpenSSH and Git (macOS, Linux, Windows, headless). Use when ssh or git fails with "Permission denied (publickey)", "invalid format", "The agent has no identities", "Too many authentication failures", when commits show Unverified, or when asked to sync public keys, load keys into an agent, or configure signing / authentication for a repository.
---

# 1Password SSH toolkit

Helpers of the repository `sctg-development/1password-cli-toolkit` (`bin/`, `windows/`, `docs/`). Installing this skill copies only this file, not the scripts: if the commands below are not on the machine, clone the repository (`git clone https://github.com/sctg-development/1password-cli-toolkit.git`) and run them from there. Read the matching file in `docs/` before changing anything non-trivial.

## Mental model (get this right first)

- The **private** key lives only in 1Password. An **SSH agent** signs with it.
- The **public** key file (`~/.ssh/pub/<item title>.pub`) is only a *selector*: it tells ssh which agent key to use (`IdentityFile x.pub` + `IdentitiesOnly yes`).
- A `.pub` file does not authenticate anything by itself. `Load key "...pub": invalid format` followed by `Permission denied (publickey)` almost always means **the agent holds no matching key**. On Windows there is a second cause: `ssh -T git@github.com` works but `git` fails the same way, because git runs Git for Windows' bundled MSYS ssh, which cannot reach the agent's named pipe. Fix: `core.sshCommand` must start with `C:/Windows/System32/OpenSSH/ssh.exe` (the scripts set it; `git ls-remote` with `-c core.sshCommand=...` confirms). If `ssh-add -L` is empty on Windows, `%LOCALAPPDATA%\1Password\config\ssh\agent.toml` probably does not exist yet: create it with a `[[ssh-keys]]` / `vault = "<name>"` block per vault.

## Safety rules

- Never print, log, copy or write a private key or a service account token. Only the `public key` field is ever needed.
- Never put a token in `op-vaults.conf`: it holds environment variable *names*.
- Do not edit `~/.ssh/config`, `agent.toml` or global git config without telling the user what you change. Repository-local git config (what `git-config.sh` writes) is fine when asked.
- Diagnostics below are read-only; run them first.

## Diagnose, in this order

1. Which agent does ssh use? `ssh -G github.com | grep -i identityagent`, and `grep -n IdentityAgent ~/.ssh/config`. `$SSH_AUTH_SOCK` is overridden by `IdentityAgent`, so a mismatch with the shell variable is normal.
2. Does that agent hold keys? Run `ssh-add -L` with `SSH_AUTH_SOCK` set to the agent socket:
   - macOS app: `~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock`
   - Linux app: `~/.1password/agent.sock`
   - headless: `$XDG_RUNTIME_DIR/openssh_agent`
   - Windows: named pipe, plain `ssh-add -L`
3. Empty agent (desktop app): the item is not category **SSH Key**, or its vault is missing from `~/.config/1Password/ssh/agent.toml` (`[[ssh-keys]]` + `vault = "<name>"`; restart the app), or *Use the SSH agent* is off in Settings > Developer. Headless: run `load-keys.sh`.
4. Agent has the key but login fails: wrong key offered. Pin it: `ssh -o IdentitiesOnly=yes -i ~/.ssh/pub/<item>.pub ...`, then check the key is registered on GitHub as an *Authentication Key* (signing needs a separate *Signing Key* registration).
5. `.pub` missing or stale: run `sync-pubkeys`.

## Tools

| Task | Command |
|------|---------|
| Export public keys (desktop app) | `~/.ssh/sync-pubkeys.sh -u -p` (`-u` ignores a service account token that would hide personal vaults; `-p` prunes files it generated). Windows: `windows\Sync-PubKeys.ps1 -IgnoreServiceAccount -Prune` |
| Load private keys into an agent (headless only) | `~/.ssh/load-keys.sh [-v vault] [-t 8h] [-r]` |
| Sign commits **and** pin the push/fetch key for one repo | inside the repo: `~/.ssh/git-config.sh -e <verified-email> -u <github-account>` (`-k file` instead of `-u`, `-n` skips `core.sshCommand`, `-m agent` forces headless mode). Windows: `windows\Git-Config.ps1 -Email ... -GitHubUser ...`. `-e auto` / `-Email auto` computes the `<id>+<login>@users.noreply.github.com` address from the GitHub API (the `.sh` scripts need `curl` + `jq` and print install help if `jq` is missing) |
| Clone a GitHub repo with the right key and configure it | `~/.ssh/git-clone.sh -u <github-account> -e <verified-email> git@github.com:<owner>/<repo>.git [dir]` (only GitHub SSH URLs accepted; `-k`, `-m`, `-n` as for git-config.sh). Windows: `windows\Git-Clone.ps1 -GitHubUser ... -Email ... <url>` |

Scripts print their options with `-h`. Exit codes of the sync/load scripts: 0 ok, 1 usage/prerequisite, 2 nothing found, 3 partial failure.

## What `git-config.sh` / `Git-Config.ps1` write (local config only)

`user.email`, `gpg.format=ssh`, `user.signingkey` (public key text), `gpg.ssh.program` (`op-ssh-sign` or the `~/.ssh/git-ssh-sign` wrapper), `commit.gpgsign`, `tag.gpgsign`, and `core.sshCommand = ssh -o IdentitiesOnly=yes -i '<key>.pub'`. After running it, verify with `git config --local --list` and a test signature, not by assuming.

## Common pitfalls

- `sync-pubkeys` returns nothing / `[]`: `OP_SERVICE_ACCOUNT_TOKEN` is set and hides the personal vaults. Use `-u`.
- "Unverified" on GitHub: key not registered as *Signing Key*, or the commit email is not verified for that account.
- Several GitHub accounts on one machine: always pin the authentication key per repository (`core.sshCommand`).
- `libssh` (Ansible `network_cli`) does not expand variables in `IdentityAgent`: use a literal path. A `.pub` passed as private key does not work with `libssh`.
- Git Bash: `bin/git-config.sh` works as is. Git needs `C:/...` style paths for `gpg.ssh.program`; the script converts them.
- Windows: the PowerShell scripts (`Sync-PubKeys.ps1`, `Git-Config.ps1`, `Git-Clone.ps1`) are validated on Windows 11 with Windows OpenSSH and the 1Password agent; trust them, and diagnose a failure with the steps above (agent pipe, `agent.toml`, `core.sshCommand`) rather than suspecting the scripts. Run them with `powershell -ExecutionPolicy Bypass -File ...`; `Git-Clone.ps1` needs `Git-Config.ps1` in the same folder, so never copy one without the other.
- Not exercised end to end yet: the macOS socket location and signing through `op-ssh-sign` on any platform. Say so when one of those steps fails, and ask the user for the exact error.
