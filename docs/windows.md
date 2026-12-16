# Windows

On Windows the 1Password desktop app provides the SSH agent itself, so no loader is needed: you only need the **public** key
files that tell OpenSSH which key to ask the agent for.

## 1. Enable the agent

1Password > Settings > Developer > *Set up the SSH agent*. Windows' own *OpenSSH Authentication Agent* service uses the same
named pipe, so disable it (`Stop-Service ssh-agent; Set-Service ssh-agent -StartupType Disabled`). Follow 1Password's
documentation if the steps differ for your version.

## 2. Export the public keys

Requires the 1Password CLI (`op`) with *Integrate with 1Password CLI* enabled in the app (Settings > Developer).

```powershell
powershell -ExecutionPolicy Bypass -File .\windows\Sync-PubKeys.ps1 -IgnoreServiceAccount -Prune
```

Files are written to `%USERPROFILE%\.ssh\pub\<item title>.pub` (UTF-8 without BOM, which OpenSSH requires).
Parameters: `-Dir`, `-Vault` (several allowed), `-Account`, `-Category`, `-IgnoreServiceAccount`, `-Prune`; see
`Get-Help .\windows\Sync-PubKeys.ps1 -Full`.

Exit status: 0 success, 2 nothing found, 3 some item could not be read.
`-IgnoreServiceAccount` hides `OP_SERVICE_ACCOUNT_TOKEN` and the Connect variables for the run and restores them afterwards.

## 3. ssh config

```
# %USERPROFILE%\.ssh\config
Host github.com
  IdentityFile ~/.ssh/pub/id_ed25519_<account>_github.pub
  IdentitiesOnly yes
```

## 4. Signing commits

`git-config.sh` is a bash script (Git for Windows ships a bash). Without it, set the same options by hand, using the helper
path that 1Password shows under *key > ... > Configure Commit Signing > Copy Snippet*:

```powershell
git config --local user.email "<verified-email>"
git config --local gpg.format ssh
git config --local user.signingkey (Get-Content "$HOME\.ssh\pub\id_ed25519_<account>_github.pub" -TotalCount 1)
git config --local gpg.ssh.program "<path to op-ssh-sign.exe from the snippet>"
git config --local commit.gpgsign true
git config --local tag.gpgsign true
```

See [commit-signing.md](commit-signing.md) for the GitHub-side requirements.

> This page follows 1Password's documentation; the Windows tooling has not been tested end to end in this release.
