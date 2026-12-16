# Headless machines: service accounts and a local ssh-agent

The 1Password SSH agent needs the desktop app. On a server without one, use a **service account** and let
`load-keys.sh` feed an ordinary `ssh-agent`.

## 1. Service accounts

A service account only sees the vaults it was granted, and a vault can only be reached with a token that covers it. With
several vaults you therefore have **one token per vault**. Create read-only service accounts, then export each token in an
environment variable of your own choosing, e.g. in a file sourced by your shell and kept at mode `600`:

```bash
export OP_SERVICE_ACCOUNT_TOKEN_INFRA='ops_...'
export OP_SERVICE_ACCOUNT_TOKEN_GITHUB='ops_...'
```

Declare them in `~/.ssh/op-vaults.conf` (override the location with `$OP_VAULTS_CONF`), one line per vault:

```
<vault uuid>  <NAME_OF_THE_ENV_VARIABLE>  [label]
```

Only the **variable name** goes in this file, never the token. Both `sync-pubkeys.sh` and `load-keys.sh` read it and switch
token vault by vault. Find a vault UUID with `op vault list` (run with the matching token exported).
Without the file, both scripts use whatever `op` is already authenticated with.

`-v` selects vaults by UUID or label: `load-keys.sh -v "Infra" -v "GitHub"`.

> A service account is read-only here: it cannot create keys. Create keys in the desktop app on another machine, then
> run `sync-pubkeys.sh` to get the public half.

## 2. The agent

`load-keys.sh` talks to the socket `$XDG_RUNTIME_DIR/openssh_agent` by default. On systemd distributions this is the socket
of the user unit `ssh-agent.socket`, which starts the agent on first use:

```bash
systemctl --user enable --now ssh-agent.socket
```

If nothing answers on that path the script starts its own `ssh-agent` there. Use `-s <path>` for another socket.

```bash
~/.ssh/load-keys.sh                    # every vault of op-vaults.conf, 8 h
~/.ssh/load-keys.sh -v "Infra" -t 1h   # one vault, 1 h
~/.ssh/load-keys.sh -r                 # empty the agent first
ssh-add -l                             # what the agent holds
```

The agent forgets keys after their lifetime (`-t 0` = never) and when it stops. The systemd user agent stops when your
last session closes unless you enable lingering: `loginctl enable-linger <user>`.

## 3. Telling ssh which agent and which key

```
# ~/.ssh/config
Host *
  IdentityAgent /run/user/1000/openssh_agent     # replace 1000 by your uid
```

Use a **literal path**. OpenSSH expands `${XDG_RUNTIME_DIR}` but `libssh` does not and then fails with
`Error from connect(${XDG_RUNTIME_DIR}/openssh_agent): No such file or directory`.

An agent may hold many keys, and a server gives up after `MaxAuthTries` (6 by default). Select one key by passing its
**public** file (that is what `sync-pubkeys.sh` produces):

```bash
ssh -o IdentitiesOnly=yes -i ~/.ssh/pub/<item>.pub user@host
```

## 4. Ansible

* **Default SSH connection**: `ansible-playbook ... --private-key ~/.ssh/pub/<item>.pub`. Ansible then passes
  `IdentitiesOnly=yes` and ssh picks the matching key from the agent. No private key file is needed.
* **`network_cli` with `ansible_network_cli_ssh_type: libssh`** (needed for devices that only accept `ssh-rsa`, such as
  Cisco IOS 15.x): do not set `ansible_ssh_private_key_file`; `libssh` uses the agent by itself, but it needs the literal
  `IdentityAgent` path above. A `.pub` passed as private key does **not** work with `libssh`.

## 5. Exit status

| Code | Meaning |
|------|---------|
| 0 | every key was read / loaded |
| 1 | usage or missing prerequisite (`op`, `jq`, `ssh-add`) |
| 2 | no item found at all |
| 3 | at least one vault or key could not be read or loaded (the others were processed) |
