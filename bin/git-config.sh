#!/usr/bin/env bash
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
#
# git-config.sh
# =============
# Configure the CURRENT Git repository to sign commits and tags with an SSH key
# stored in 1Password, on macOS, Linux and Windows (Git Bash), desktop or headless.
#
# It picks the signing method automatically (-m to force one):
#
#   1password  1Password desktop app installed: Git calls 1Password's own helper
#              (op-ssh-sign), which signs through the 1Password SSH agent.
#              This is the original behaviour and is kept unchanged.
#
#   agent      No desktop app (headless server, CI box, ...): Git signs through
#              any running ssh-agent that holds your key, e.g. one fed by a
#              loader such as ~/.ssh/load-keys.sh (`op read ... | ssh-add -`).
#              Git can only point to a program, not to a socket, so a tiny
#              wrapper (~/.ssh/git-ssh-sign) is generated; for each signature
#              it selects the agent that holds the signing key among:
#                $SSH_AUTH_SOCK, the systemd user agent ($XDG_RUNTIME_DIR/
#                openssh_agent), ~/.ssh/agent.sock, and the 1Password
#                agent sockets (Linux and macOS).
#
# It also pins the key used to AUTHENTICATE (git fetch / push) through
# core.sshCommand, so a machine with several GitHub accounts (several keys in
# the agent) always presents the right key. Use -n to skip this.
#
# The key is the PUBLIC file ~/.ssh/pub/id_ed25519_<account>_github.pub, as
# exported by sync-pubkeys.sh. No private key is ever read by this script.
#
# USAGE (inside a Git repository)
#   ./git-config.sh [-e email|auto] [-u github_account] [-m auto|1password|agent] [-k pubkey_file] [-n]
#     -e auto  build the GitHub no-reply address "<id>+<login>@users.noreply.github.com"
#              by asking the GitHub API for the numeric id of the account. The account
#              is -u, or else the one named in the key file
#              (id_ed25519_<account>_github.pub). Needs curl and jq.
#     -n  do not set core.sshCommand (leave authentication to ~/.ssh/config)
#   Missing -e / -u values are asked interactively.
#
# REQUIREMENTS: git >= 2.34, OpenSSH ssh-keygen >= 8.2 (macOS 12+, any recent Linux).
#               curl and jq only when -e auto is used.
# Compatible with bash 3.2 (macOS default) and Git Bash on Windows.
set -euo pipefail

mode="auto"; verifiedEmail=""; githubUser=""; pubKeyFile=""; pinAuthKey=1
while getopts "e:u:m:k:nh" opt; do
  case "$opt" in
    e) verifiedEmail="$OPTARG" ;;
    u) githubUser="$OPTARG" ;;
    m) mode="$OPTARG" ;;
    k) pubKeyFile="$OPTARG" ;;
    n) pinAuthKey=0 ;;
    *) sed -n '/^# USAGE/,/^# REQUIREMENTS/p' "$0" | sed '$d' >&2; exit 1 ;;
  esac
done
case "$mode" in auto|1password|agent) ;; *) echo "Invalid mode: $mode" >&2; exit 1 ;; esac

# Must be run inside a Git repository
git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || { echo "Run this inside a Git repository." >&2; exit 1; }

# resolve_noreply_email <login>
#   Print the GitHub no-reply address of <login> ("<id>+<login>@users.noreply.github.com")
#   on stdout. The numeric id comes from the public GitHub API (unauthenticated:
#   60 requests per hour and per IP, plenty for a one-off configuration).
#   Why jq: it is the robust way to read a JSON field from the API answer in a
#   shell script; the script stops with install instructions when it is missing.
#   Returns: 0 on success; 1 (message on stderr) on a bad login, missing tool,
#   network failure or unknown account.
resolve_noreply_email() {
  local login="$1" json id canonical
  local login_re='^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$'   # GitHub's rule for account names
  [[ "$login" =~ $login_re ]] || { echo "Invalid GitHub account name: '$login'" >&2; return 1; }
  if ! command -v jq >/dev/null 2>&1; then
    {
      echo "'jq' is required for '-e auto' but was not found. Install it, then retry:"
      echo "  macOS:                  brew install jq"
      echo "  Debian / Ubuntu:        sudo apt install jq"
      echo "  Fedora / RHEL:          sudo dnf install jq"
      echo "  Windows (Git Bash):     winget install jqlang.jq   (then restart the terminal)"
      echo "  Other / manual:         https://jqlang.org/download/"
      echo "Or pass the address yourself: -e <id>+<login>@users.noreply.github.com"
    } >&2
    return 1
  fi
  command -v curl >/dev/null 2>&1 || { echo "'curl' is required for '-e auto' but was not found." >&2; return 1; }
  json="$(curl -fsS -H 'Accept: application/vnd.github+json' "https://api.github.com/users/$login")" \
    || { echo "Could not query the GitHub API for '$login' (unknown account, network down or rate limit)." >&2; return 1; }
  id="$(printf '%s' "$json" | jq -r '.id // empty')"
  canonical="$(printf '%s' "$json" | jq -r '.login // empty')"   # canonical letter case
  [ -n "$id" ] && [ -n "$canonical" ] || { echo "Unexpected GitHub API answer for '$login'." >&2; return 1; }
  printf '%s+%s@users.noreply.github.com' "$id" "$canonical"
}

# The key is resolved before the e-mail because "-e auto" may need the account
# name found in the key file name.
if [ -z "$pubKeyFile" ]; then
  [ -n "$githubUser" ] || read -r -p "Enter your GitHub account: " githubUser
  pubKeyFile="$HOME/.ssh/pub/id_ed25519_${githubUser}_github.pub"
fi
[ -f "$pubKeyFile" ] || { echo "Public key not found: $pubKeyFile" >&2; exit 1; }

[ -n "$verifiedEmail" ] || read -r -p "Enter your GitHub verified email (or 'auto'): " verifiedEmail
if [ "$verifiedEmail" = auto ]; then
  if [ -z "$githubUser" ]; then
    # No -u: recover the account from "id_ed25519_<account>_github.pub".
    githubUser="$(basename "$pubKeyFile")"
    case "$githubUser" in
      id_ed25519_*_github.pub) githubUser="${githubUser#id_ed25519_}"; githubUser="${githubUser%_github.pub}" ;;
      *) echo "-e auto: cannot guess the GitHub account from '$pubKeyFile'; pass -u <account>." >&2; exit 1 ;;
    esac
  fi
  verifiedEmail="$(resolve_noreply_email "$githubUser")" || exit 1
  echo "Using GitHub no-reply address: $verifiedEmail"
fi

# ---------------------------------------------------- 1Password desktop app --
signer=""
case "$(uname -s)" in
  Darwin) signer="/Applications/1Password.app/Contents/MacOS/op-ssh-sign" ;;
  Linux)  signer="/opt/1Password/op-ssh-sign" ;;
  MINGW*|MSYS*|CYGWIN*)
    # Git Bash on Windows. $LOCALAPPDATA / $ProgramFiles hold Windows-style
    # paths (C:\...), which cygpath -u turns into the /c/... form bash can test.
    # Two known install locations, the per-user App Installer link first.
    for c in "${LOCALAPPDATA:-}/Microsoft/WindowsApps/op-ssh-sign.exe" \
             "${ProgramFiles:-}/1Password/app/8/op-ssh-sign.exe"; do
      [ "$c" != "/Microsoft/WindowsApps/op-ssh-sign.exe" ] || continue
      c="$(cygpath -u "$c" 2>/dev/null || printf '%s' "$c")"
      if [ -x "$c" ]; then signer="$c"; break; fi
    done ;;
  *)      echo "Unsupported OS: $(uname -s)" >&2; exit 1 ;;
esac
[ -n "$signer" ] && [ -x "$signer" ] || signer="$(command -v op-ssh-sign || command -v op-ssh-sign.exe || true)"
# Git itself is a native Windows program there: give it a C:/... path, not /c/...
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) [ -z "$signer" ] || signer="$(cygpath -m "$signer")" ;;
esac

if [ "$mode" = auto ]; then
  if [ -n "$signer" ]; then mode=1password; else mode=agent; fi
fi
if [ "$mode" = 1password ] && [ -z "$signer" ]; then
  echo "1Password's op-ssh-sign not found (is the desktop app installed?). Use -m agent." >&2
  exit 1
fi

# ------------------------------------------------- generic ssh-agent wrapper --
# write_wrapper
#   Create (or overwrite) ~/.ssh/git-ssh-sign, the program Git will call as
#   gpg.ssh.program in "agent" mode, and print its path on stdout.
#   Why a wrapper at all: Git signs by running `ssh-keygen -Y sign ... -U`,
#   which finds the agent ONLY through $SSH_AUTH_SOCK. Git cannot set an
#   environment variable per repository, and on a headless box that variable is
#   often unset or points to a different agent than the one holding the key.
#   Returns: 0; exits the script (set -e) if ~/.ssh cannot be written.
write_wrapper() {
  local w="$HOME/.ssh/git-ssh-sign"
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  cat > "$w" <<'WRAPPER'
#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright 2026 SCTG Development - Ronan LE MEILLAT
#
# git-ssh-sign: wrapper written by git-config.sh. Do not edit: it is
# overwritten each time git-config.sh runs.
#
# Git calls it as gpg.ssh.program, with the arguments it would give ssh-keygen
# (e.g. `-Y sign -n git -f <key file> -U`; also `-Y verify` / `-Y find-principals`
# when verifying, for which any agent is fine). It selects the ssh-agent that
# actually holds the signing key, exports SSH_AUTH_SOCK for it and then execs
# ssh-keygen, so Git works whatever the shell environment is.
#
# Agent selection: the first socket below that answers AND lists the key whose
# public part is in the file given after -f. If none holds it, the first
# reachable agent is used, and ssh-keygen then reports the missing key itself.

# Find the key file passed after "-f"; its 2nd field is the base64 key blob.
keyfile=""; prev=""
for a in "$@"; do
  [ "$prev" = "-f" ] && keyfile="$a"
  prev="$a"
done
blob=""; [ -n "$keyfile" ] && [ -f "$keyfile" ] && blob=$(awk '{print $2; exit}' "$keyfile")

# Candidate sockets, in order: caller's agent, systemd user agent, a manually
# started one, then the 1Password desktop agents (Linux, macOS).
first=""
for s in "${SSH_AUTH_SOCK:-}" \
         "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/openssh_agent" \
         "$HOME/.ssh/agent.sock" \
         "$HOME/.1password/agent.sock" \
         "$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"; do
  [ -n "$s" ] && [ -S "$s" ] || continue
  keys=$(SSH_AUTH_SOCK="$s" ssh-add -L 2>/dev/null); rc=$?
  [ $rc -le 1 ] || continue            # ssh-add -L: 0 keys, 1 none, 2 agent unreachable
  [ -n "$first" ] || first="$s"
  if [ -n "$blob" ] && printf '%s\n' "$keys" | grep -qF "$blob"; then
    export SSH_AUTH_SOCK="$s"; exec ssh-keygen "$@"
  fi
done
[ -z "$first" ] || export SSH_AUTH_SOCK="$first"
exec ssh-keygen "$@"
WRAPPER
  chmod 755 "$w"
  printf '%s' "$w"
}

# ------------------------------------------------------------ configuration --
git config --local user.email "$verifiedEmail"
git config --local gpg.format ssh
git config --local user.signingkey "$(head -n 1 "$pubKeyFile")"

if [ "$mode" = 1password ]; then
  git config --local gpg.ssh.program "$signer"
  echo "Signing mode: 1Password desktop app ($signer)"
else
  program="$(write_wrapper)"
  git config --local gpg.ssh.program "$program"
  echo "Signing mode: ssh-agent via $program"
  # End-to-end check: sign a dummy message with the key, through the agent.
  if printf 'test' | "$program" -Y sign -n git -f "$pubKeyFile" -U >/dev/null 2>&1; then
    echo "OK: the agent holds this key and can sign."
  else
    echo "warning: no running agent holds this key yet. Load it first, e.g.:" >&2
    if [ -x "$HOME/.ssh/load-keys.sh" ]; then
      echo "  ~/.ssh/load-keys.sh        (1Password service account)" >&2
    fi
    echo "  op read 'op://<vault>/<item>/private_key?ssh-format=openssh' | ssh-add -" >&2
  fi
fi

# Pin the authentication key for this repository.
# Why: the agent may hold keys of several GitHub accounts and ssh offers them in
# turn; GitHub authenticates the first one it knows, which may be the account
# that has no access to this repository. "IdentitiesOnly=yes" + "-i <file>.pub"
# restricts ssh to the one matching key (the agent still does the signing, so
# the .pub file is only a selector). Git runs this string through a shell, hence
# the quotes around the path (it may contain spaces).
# Git Bash on Windows: Git for Windows bundles an MSYS ssh that cannot reach the
# 1Password agent (a Windows named pipe), so use the Windows OpenSSH client.
sshBin="ssh"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    winSsh="$(cygpath -m "${SYSTEMROOT:-${SystemRoot:-C:/Windows}}")/System32/OpenSSH/ssh.exe"
    [ ! -x "$(cygpath -u "$winSsh")" ] || sshBin="$winSsh" ;;
esac
if [ "$pinAuthKey" = 1 ]; then
  git config --local core.sshCommand "$sshBin -o IdentitiesOnly=yes -i '$pubKeyFile'"
  echo "Authentication key pinned: core.sshCommand uses $pubKeyFile"
fi

git config --local commit.gpgsign true
git config --local tag.gpgsign true
