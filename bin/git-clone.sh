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
#
# git-clone.sh
# ============
# Clone a GitHub repository over SSH with the right 1Password key, then
# configure the clone (signing + authentication) by running git-config.sh in it.
#
# Why a dedicated script: on a machine with several GitHub accounts the agent
# holds several keys, and a plain `git clone` may authenticate with the wrong
# one (access denied, or a clone made under the wrong identity). Here the key
# is pinned BEFORE the clone starts, so the very first network call already
# uses it.
#
# The URL must be a GitHub SSH URL, in one of the two forms GitHub documents:
#   git@github.com:<owner>/<repo>[.git]
#   ssh://git@github.com[:22]/<owner>/<repo>[.git]
# Anything else (https://, another host, another user, extra path segments)
# is rejected before any network access.
#
# USAGE
#   ./git-clone.sh [-e email] [-u github_account] [-m auto|1password|agent] [-k pubkey_file] [-n] <url> [directory]
#     -u  GitHub account whose key is used (file ~/.ssh/pub/id_ed25519_<account>_github.pub).
#         Asked interactively (default: the repository owner) when omitted.
#     -e  verified e-mail to commit with; asked by git-config.sh when omitted.
#         "-e auto" derives the GitHub no-reply address from the account (needs curl and jq).
#     -k, -m, -n  passed through to git-config.sh (see its header).
#   directory defaults to the repository name, like `git clone`.
#
# REQUIREMENTS: git, git-config.sh next to this script (both are installed in ~/.ssh).
#               curl and jq only when -e auto is used.
# Compatible with bash 3.2 (macOS default) and Git Bash on Windows.
set -euo pipefail

usage() { sed -n '/^# USAGE/,/^# REQUIREMENTS/p' "$0" | sed '$d' >&2; }

email=""; githubUser=""; mode=""; pubKeyFile=""; pin=1
while getopts "e:u:m:k:nh" opt; do
  case "$opt" in
    e) email="$OPTARG" ;;
    u) githubUser="$OPTARG" ;;
    m) mode="$OPTARG" ;;
    k) pubKeyFile="$OPTARG" ;;
    n) pin=0 ;;
    *) usage; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
[ $# -ge 1 ] && [ $# -le 2 ] || { usage; exit 1; }
url="$1"; target="${2:-}"

# ---------------------------------------------------------- URL validation --
# Owner: 1-39 chars, alphanumerics and single hyphens, no leading/trailing
# hyphen (GitHub's rule for user and organisation names).
# Repo: letters, digits, '.', '_' and '-'; "." and ".." are refused because
# they would make the default target directory dangerous.
owner_re='[A-Za-z0-9](-?[A-Za-z0-9]){0,38}'
repo_re='[A-Za-z0-9._-]+'
if   [[ "$url" =~ ^git@github\.com:(${owner_re})/(${repo_re})$ ]]; then :
elif [[ "$url" =~ ^ssh://git@github\.com(:22)?/(${owner_re})/(${repo_re})$ ]]; then :
else
  echo "Not a valid GitHub SSH URL: $url" >&2
  echo "Expected git@github.com:<owner>/<repo>.git or ssh://git@github.com/<owner>/<repo>.git" >&2
  exit 1
fi
# Re-split the validated URL instead of using BASH_REMATCH: owner_re contains
# nested groups, so capture indexes are not stable across the two forms.
path="${url#*github.com}"
case "$url" in ssh://*) path="${path#:22}" ;; esac   # a ":22" only exists in the ssh:// form
path="${path#[:/]}"
owner="${path%%/*}"; repo="${path#*/}"; repo="${repo%.git}"
case "$repo" in ""|.|..) echo "Invalid repository name in URL: $url" >&2; exit 1 ;; esac
[ -n "$target" ] || target="$repo"

# ------------------------------------------------------------ key selection --
if [ -z "$pubKeyFile" ]; then
  if [ -z "$githubUser" ]; then
    read -r -p "GitHub account to use [$owner]: " githubUser
    githubUser="${githubUser:-$owner}"
  fi
  pubKeyFile="$HOME/.ssh/pub/id_ed25519_${githubUser}_github.pub"
fi
[ -f "$pubKeyFile" ] || { echo "Public key not found: $pubKeyFile (run sync-pubkeys.sh)" >&2; exit 1; }

# "-e auto" needs jq: fail now, with install instructions, rather than after the clone.
if [ "$email" = auto ] && ! command -v jq >/dev/null 2>&1; then
  echo "'jq' is required for '-e auto' but was not found. Install it, then retry:" >&2
  echo "  macOS: brew install jq | Debian/Ubuntu: sudo apt install jq | Fedora: sudo dnf install jq" >&2
  echo "  Windows (Git Bash): winget install jqlang.jq (then restart the terminal) | other: https://jqlang.org/download/" >&2
  echo "Or pass the address yourself: -e <id>+<login>@users.noreply.github.com" >&2
  exit 1
fi

here="$(cd "$(dirname "$0")" && pwd)"
[ -x "$here/git-config.sh" ] || { echo "git-config.sh not found next to this script ($here)" >&2; exit 1; }
if [ -e "$target" ] && [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
  echo "Destination already exists and is not empty: $target" >&2; exit 1
fi

# ------------------------------------------------------------------- clone --
# `-c core.sshCommand=...` applies to the clone itself AND is stored in the new
# repository's config. "IdentitiesOnly=yes -i <file>.pub" makes ssh offer only
# that key (the agent still does the signing; the .pub file is just a selector).
# With -n the user chose to leave authentication to ~/.ssh/config: plain clone.
# Git Bash on Windows: Git for Windows' bundled MSYS ssh cannot reach the 1Password
# agent (a Windows named pipe), so use the Windows OpenSSH client explicitly.
sshBin="ssh"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    winSsh="$(cygpath -m "${SYSTEMROOT:-${SystemRoot:-C:/Windows}}")/System32/OpenSSH/ssh.exe"
    [ ! -x "$(cygpath -u "$winSsh")" ] || sshBin="$winSsh" ;;
esac
if [ "$pin" = 1 ]; then
  git clone -c core.sshCommand="$sshBin -o IdentitiesOnly=yes -i '$pubKeyFile'" "$url" "$target"
else
  git clone "$url" "$target"
fi

# ---------------------------------------------------------------- configure --
# Forward only the options the user gave, so git-config.sh's own defaults and
# prompts (e.g. for a missing e-mail) keep applying.
args=(-k "$pubKeyFile")
[ -z "$email" ] || args+=(-e "$email")
[ -z "$mode" ]  || args+=(-m "$mode")
[ -z "$githubUser" ] || args+=(-u "$githubUser")   # lets "-e auto" know the account
[ "$pin" = 1 ]  || args+=(-n)
cd "$target"
"$here/git-config.sh" "${args[@]}"
echo "Cloned and configured: $PWD"
