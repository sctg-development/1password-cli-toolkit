# Signing the PowerShell scripts (Authenticode)

The scripts in `windows/` are signed with a code-signing certificate issued by the
SCTG step-ca (EKU *Code Signing*, RSA 3072, valid one year). A Git `pre-commit` hook signs them
automatically, on Windows and on macOS / Linux.

## Where the key lives

| What | Where |
|------|-------|
| Private key, PFX, certificates | 1Password, vault `GitHub SCTG-Development`, item `1password-cli-toolkit code signing` (files `privkey.pem`, `cert.pem`, `chain.pem`, `signing.pfx`; field `password` = PFX password) |
| Public certificate, CA chain | [`certs/`](../certs) (`code-signing.pem` / `.cer`, `ca-root.pem`, `ca-intermediate.pem`) - public, safe to commit |

The private key is never written to the repository: `.gitignore` blocks `*.pfx`, `*.p12`, `*.key`, `privkey.pem`.
The signers read it with `op read` into a private temporary folder deleted at the end of the run.
Writing to the vault needs your interactive 1Password account (the service account is read-only).

## Enable the hook (maintainers)

```sh
git config core.hooksPath .githooks      # once per clone
```

From then on, `git commit` signs every staged `*.ps1` whose code changed, then re-stages it:

* Windows (Git Bash): `windows/Sign-Scripts.ps1` (`Set-AuthenticodeSignature`, no extra tool).
* macOS / Linux: `bin/sign-scripts.sh` (needs `osslsigncode`: `brew install osslsigncode` / `sudo apt install osslsigncode`).
* Both need the 1Password CLI (`op`) with access to the vault. Skip once with `SKIP_PS1_SIGNING=1 git commit ...`.
* A file with unstaged edits makes the hook stop (signing rewrites the whole file).
* A time stamp (`timestamp.digicert.com`) is embedded so signatures outlive the certificate.

`.gitattributes` marks `*.ps1` as `-text`: Git must never convert their line endings, otherwise the
signature (computed over the exact bytes) would break. Scripts are stored with CRLF.

## Renewal

Issue a new certificate on the step-ca form, then replace the files of the 1Password item (keep the same
file names, and rebuild `signing.pfx` with
`openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 ...`, the legacy algorithms are
needed by Windows PowerShell 5.1), refresh `certs/`, then re-sign all scripts:
`powershell -File windows/Sign-Scripts.ps1 (git ls-files '*.ps1')`.

## For people who clone the repository

Signatures are optional for them: files obtained through `git clone` are not marked as downloaded, so
`RemoteSigned` does not block them. To get a `Valid` status, trust the SCTG CA:

```powershell
Import-Certificate -FilePath certs\ca-root.pem -CertStoreLocation Cert:\CurrentUser\Root
Import-Certificate -FilePath certs\ca-intermediate.pem -CertStoreLocation Cert:\CurrentUser\CA
Get-AuthenticodeSignature windows\*.ps1
```

Under `AllSigned`, also import `certs\code-signing.cer` into `Cert:\CurrentUser\TrustedPublisher`.
