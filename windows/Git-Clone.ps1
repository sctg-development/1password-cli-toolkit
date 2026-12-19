# SPDX-License-Identifier: MIT
# Copyright 2026 SCTG Development - Ronan LE MEILLAT
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
# THE SOFTWARE.

<#
.SYNOPSIS
  Clone a GitHub repository over SSH with the right 1Password key, then
  configure the clone (signing + authentication) with Git-Config.ps1.

.DESCRIPTION
  Windows counterpart of bin/git-clone.sh. On a machine with several GitHub
  accounts the agent holds several keys and a plain `git clone` may authenticate
  with the wrong one. Here the key is pinned BEFORE the clone starts
  (`git clone -c core.sshCommand=...`), so the first network call already uses
  it; Git-Config.ps1 then writes the rest of the repository configuration.

  The URL must be a GitHub SSH URL, in one of the two documented forms:
    git@github.com:<owner>/<repo>[.git]
    ssh://git@github.com[:22]/<owner>/<repo>[.git]
  Anything else is rejected before any network access.

.PARAMETER Url
  GitHub SSH URL of the repository.

.PARAMETER Directory
  Target directory. Defaults to the repository name, like `git clone`.

.PARAMETER GitHubUser
  GitHub account whose key is used ("<Dir>\id_ed25519_<account>_github.pub").
  Asked interactively (default: the repository owner) when omitted and no
  -KeyFile is given.

.PARAMETER Email
  Verified e-mail to commit with. Asked by Git-Config.ps1 when omitted.
  "auto" derives the GitHub no-reply address (<id>+<login>@users.noreply.github.com)
  from the account, see Git-Config.ps1.

.PARAMETER KeyFile, SignerPath, Dir, NoPinAuthKey
  Same meaning as in Git-Config.ps1 (-NoPinAuthKey also makes the clone use
  the default ssh configuration instead of the pinned key).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File C:\path\to\windows\Git-Clone.ps1 -GitHubUser aeltorio -Email 165936401+aeltorio@users.noreply.github.com git@github.com:sctg-development/1password-cli-toolkit.git

.NOTES
  Requires git >= 2.34 and Git-Config.ps1 in the same folder. Exit status:
  0 success, non-zero on invalid URL, missing key or failed clone.
  Tested on Windows 11 with Windows OpenSSH and the 1Password agent.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory, Position = 0)] [string] $Url,
  [Parameter(Position = 1)] [string] $Directory,
  [string] $GitHubUser,
  [string] $Email,
  [string] $KeyFile,
  [string] $SignerPath,
  [string] $Dir = (Join-Path $HOME ".ssh\pub"),
  [switch] $NoPinAuthKey
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw "'git' not found in PATH" }

# ---------------------------------------------------------- URL validation --
# Owner: 1-39 chars, alphanumerics and single hyphens, no leading/trailing
# hyphen (GitHub's rule). Repo: letters, digits, '.', '_', '-'; "." and ".."
# are refused because they would make the default target directory dangerous.
# \z (not `$`) avoids the trailing-newline match that `$` allows in .NET.
$owner = '[A-Za-z0-9](-?[A-Za-z0-9]){0,38}'
$repo  = '[A-Za-z0-9._-]+'
$m = [regex]::Match($Url, "^(?:git@github\.com:|ssh://git@github\.com(?::22)?/)(?<owner>$owner)/(?<repo>$repo)\z")
if (-not $m.Success) {
  throw "Not a valid GitHub SSH URL: $Url (expected git@github.com:<owner>/<repo>.git or ssh://git@github.com/<owner>/<repo>.git)"
}
$urlOwner = $m.Groups['owner'].Value
$urlRepo  = $m.Groups['repo'].Value -replace '\.git\z', ''
if ($urlRepo -in @('', '.', '..')) { throw "Invalid repository name in URL: $Url" }
if (-not $Directory) { $Directory = $urlRepo }

# ------------------------------------------------------------ key selection --
if (-not $KeyFile) {
  if (-not $GitHubUser) {
    $GitHubUser = Read-Host "GitHub account to use [$urlOwner]"
    if (-not $GitHubUser) { $GitHubUser = $urlOwner }
  }
  $KeyFile = Join-Path $Dir "id_ed25519_${GitHubUser}_github.pub"
}
if (-not (Test-Path -LiteralPath $KeyFile)) {
  throw "Public key not found: $KeyFile (run Sync-PubKeys.ps1)"
}
$configScript = Join-Path $PSScriptRoot "Git-Config.ps1"
if (-not (Test-Path -LiteralPath $configScript)) { throw "Git-Config.ps1 not found next to this script ($PSScriptRoot)" }
if ((Test-Path -LiteralPath $Directory) -and (Get-ChildItem -LiteralPath $Directory -Force | Select-Object -First 1)) {
  throw "Destination already exists and is not empty: $Directory"
}

# ------------------------------------------------------------------- clone --
# Forward slashes avoid quoting problems with backslashes inside core.sshCommand.
$cloneArgs = @('clone')
if (-not $NoPinAuthKey) {
  $keyForSsh = (Resolve-Path -LiteralPath $KeyFile).Path -replace '\\', '/'
  # Git for Windows bundles an MSYS ssh that cannot reach the 1Password agent
  # (Windows named pipe): use the Windows OpenSSH client explicitly.
  $sshExe = ("$env:SystemRoot\System32\OpenSSH\ssh.exe") -replace '\\', '/'
  $cloneArgs += @('-c', "core.sshCommand=$sshExe -o IdentitiesOnly=yes -i '$keyForSsh'")
}
$cloneArgs += @($Url, $Directory)
& git @cloneArgs
if ($LASTEXITCODE -ne 0) { throw "git clone failed (exit $LASTEXITCODE)" }

# ---------------------------------------------------------------- configure --
# Forward only what the user gave, so Git-Config.ps1's defaults and prompts
# (e.g. for a missing e-mail) keep applying.
$configArgs = @{ KeyFile = $KeyFile; Dir = $Dir }
if ($Email)         { $configArgs.Email = $Email }
if ($GitHubUser)    { $configArgs.GitHubUser = $GitHubUser }   # lets "-Email auto" know the account
if ($SignerPath)    { $configArgs.SignerPath = $SignerPath }
if ($NoPinAuthKey)  { $configArgs.NoPinAuthKey = $true }
Push-Location -LiteralPath $Directory
try { & $configScript @configArgs } finally { Pop-Location }
"Cloned and configured: $((Resolve-Path -LiteralPath $Directory).Path)"
