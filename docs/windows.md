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

## 4. Signing commits and pinning the authentication key

Run, inside the repository (PowerShell):

```powershell
powershell -ExecutionPolicy Bypass -File C:\path\to\windows\Git-Config.ps1 -Email <verified-email> -GitHubUser <account>
```

It finds `op-ssh-sign.exe` (`%LOCALAPPDATA%\Microsoft\WindowsApps\` or `%ProgramFiles%\1Password\app\8\`; use
`-SignerPath` otherwise) and sets `user.email`, `gpg.format`, `user.signingkey`, `gpg.ssh.program`, `commit.gpgsign`,
`tag.gpgsign` and `core.sshCommand` (the authentication key, `-NoPinAuthKey` to skip). Parameters: `-Email`, `-GitHubUser`,
`-KeyFile`, `-SignerPath`, `-Dir`, `-NoPinAuthKey`.

**Git Bash alternative:** `bin/git-config.sh` runs unchanged in Git Bash and finds `op-ssh-sign.exe` the same way:
`bash bin/git-config.sh -e <verified-email> -u <account>`.

**Cloning:** `windows\Git-Clone.ps1` validates a GitHub SSH URL, clones with the key pinned, then calls `Git-Config.ps1`
in the clone (it must stay in the same folder):

```powershell
powershell -ExecutionPolicy Bypass -File C:\path\to\windows\Git-Clone.ps1 -GitHubUser <account> -Email <verified-email> git@github.com:<owner>/<repo>.git
```

Parameters: `-Url`, `-Directory`, `-GitHubUser`, `-Email`, `-KeyFile`, `-SignerPath`, `-Dir`, `-NoPinAuthKey`.
Git Bash alternative: `bash bin/git-clone.sh -u <account> -e <email> <url>`.

See [commit-signing.md](commit-signing.md) for the GitHub-side requirements.

> This page follows 1Password's documentation; the Windows tooling has not been tested end to end in this release
> (the PowerShell scripts were only syntax-checked with PowerShell 7.4, and `Git-Config.ps1` run on macOS with `-SignerPath`).
