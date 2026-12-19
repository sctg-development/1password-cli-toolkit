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
  Authenticode-sign PowerShell scripts with the code-signing certificate stored in 1Password.

.DESCRIPTION
  Why: a signed script runs under the RemoteSigned / AllSigned execution
  policies and proves where it comes from. This script is called by the Git
  pre-commit hook (.githooks/pre-commit) on Windows, but can be run by hand.

  SECURITY: the PFX and its password are read from a 1Password item
  ("op read"). The PFX is written to a private temporary folder only for the
  duration of the run and deleted afterwards (finally block). Nothing is stored
  in the Windows certificate store.

  A timestamp is always requested: without it the signature stops being valid
  the day the certificate expires (1 year). Use -TimestampServer '' to skip it
  (offline work); the file will then need re-signing before the certificate expires.

.PARAMETER Path
  The .ps1 files to sign (relative to the current directory, or absolute),
  given as plain arguments, no -Path name needed. An existing signature is replaced.

.PARAMETER Item
  op:// reference of the 1Password item holding the files "signing.pfx" and
  the field "password". Default: the toolkit's own signing item.

.PARAMETER TimestampServer
  RFC 3161 time-stamp authority URL. Any public TSA works with a private CA.

.EXAMPLE
  .\Sign-Scripts.ps1 windows\Git-Config.ps1 windows\Git-Clone.ps1
#>
# PositionalBinding off + ValueFromRemainingArguments: with `powershell -File`,
# several space-separated files would otherwise spill into the next parameter.
# Consequence: pass the files as plain arguments (Sign-Scripts.ps1 a.ps1 b.ps1).
[CmdletBinding(PositionalBinding = $false)]
param(
  [Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$Path,
  [string]$Item = 'op://GitHub SCTG-Development/1password-cli-toolkit code signing',
  [string]$TimestampServer = 'http://timestamp.digicert.com'
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command op -ErrorAction SilentlyContinue)) {
  throw "The 1Password CLI ('op') is required: winget install AgileBits.1Password.CLI"
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("sign-" + [guid]::NewGuid().ToString('N'))
try {
  # The per-run folder is created under the user's temp dir (ACL: current user).
  New-Item -ItemType Directory -Path $tmp | Out-Null
  $pfx = Join-Path $tmp 'signing.pfx'
  & op read --out-file $pfx "$Item/signing.pfx" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Cannot read $Item/signing.pfx (is 'op' signed in / allowed on this vault?)" }
  $pfxPassword = (& op read "$Item/password")
  if ($LASTEXITCODE -ne 0 -or -not $pfxPassword) { throw "Cannot read $Item/password" }

  # EphemeralKeySet keeps the private key in memory only: nothing is persisted
  # in the user's key container, so no cleanup is needed afterwards.
  $cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2 `
    -ArgumentList $pfx, $pfxPassword, ([Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)

  foreach ($file in $Path) {
    $full = (Resolve-Path -LiteralPath $file).ProviderPath
    # Windows PowerShell 5.1 produces a broken hash on LF-only files (editors,
    # `sed -i` or Linux checkouts can leave them), and a stale signature block
    # must not be stacked. Work on raw bytes (Latin-1 round-trips every byte, so
    # UTF-8 content and BOM are preserved): cut the old block, force CRLF endings.
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $text = $latin1.GetString([IO.File]::ReadAllBytes($full))
    # The marker is assembled at run time: written in full, it would match this
    # very script and the signer would cut itself in half when signing itself.
    $marker = '# SIG # ' + 'Begin signature block'
    $m = [regex]::Match($text, '(?m)^' + [regex]::Escape($marker))
    if ($m.Success) { $text = $text.Substring(0, $m.Index).TrimEnd("`r", "`n") + "`n" }
    $text = [regex]::Replace($text, "(?<!`r)`n", "`r`n")
    [IO.File]::WriteAllBytes($full, $latin1.GetBytes($text))
    $args2 = @{ FilePath = $full; Certificate = $cert; HashAlgorithm = 'SHA256' }
    if ($TimestampServer) { $args2.TimestampServer = $TimestampServer }
    $sig = Set-AuthenticodeSignature @args2
    # Status is NotTrusted/UnknownError when the CA root is not installed on
    # this machine: the signature itself is still correct, so only a missing
    # signer certificate counts as a failure.
    if (-not $sig.SignerCertificate) { throw "Signing failed for ${file}: $($sig.StatusMessage)" }
    "Signed $file ($($sig.Status))"
  }
} finally {
  if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
  $pfxPassword = $null
}

# SIG # Begin signature block
# MIImkwYJKoZIhvcNAQcCoIImhDCCJoACAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBXygFWdO6Qsyy0
# VqKuIfKfdELQrTrjRx5X1tsEcbsuqqCCH9IwggWNMIIEdaADAgECAhAOmxiO+dAt
# 5+/bUOIIQBhaMA0GCSqGSIb3DQEBDAUAMGUxCzAJBgNVBAYTAlVTMRUwEwYDVQQK
# EwxEaWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xJDAiBgNV
# BAMTG0RpZ2lDZXJ0IEFzc3VyZWQgSUQgUm9vdCBDQTAeFw0yMjA4MDEwMDAwMDBa
# Fw0zMTExMDkyMzU5NTlaMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQKEwxEaWdpQ2Vy
# dCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNVBAMTGERpZ2lD
# ZXJ0IFRydXN0ZWQgUm9vdCBHNDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoC
# ggIBAL/mkHNo3rvkXUo8MCIwaTPswqclLskhPfKK2FnC4SmnPVirdprNrnsbhA3E
# MB/zG6Q4FutWxpdtHauyefLKEdLkX9YFPFIPUh/GnhWlfr6fqVcWWVVyr2iTcMKy
# unWZanMylNEQRBAu34LzB4TmdDttceItDBvuINXJIB1jKS3O7F5OyJP4IWGbNOsF
# xl7sWxq868nPzaw0QF+xembud8hIqGZXV59UWI4MK7dPpzDZVu7Ke13jrclPXuU1
# 5zHL2pNe3I6PgNq2kZhAkHnDeMe2scS1ahg4AxCN2NQ3pC4FfYj1gj4QkXCrVYJB
# MtfbBHMqbpEBfCFM1LyuGwN1XXhm2ToxRJozQL8I11pJpMLmqaBn3aQnvKFPObUR
# WBf3JFxGj2T3wWmIdph2PVldQnaHiZdpekjw4KISG2aadMreSx7nDmOu5tTvkpI6
# nj3cAORFJYm2mkQZK37AlLTSYW3rM9nF30sEAMx9HJXDj/chsrIRt7t/8tWMcCxB
# YKqxYxhElRp2Yn72gLD76GSmM9GJB+G9t+ZDpBi4pncB4Q+UDCEdslQpJYls5Q5S
# UUd0viastkF13nqsX40/ybzTQRESW+UQUOsxxcpyFiIJ33xMdT9j7CFfxCBRa2+x
# q4aLT8LWRV+dIPyhHsXAj6KxfgommfXkaS+YHS312amyHeUbAgMBAAGjggE6MIIB
# NjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBTs1+OC0nFdZEzfLmc/57qYrhwP
# TzAfBgNVHSMEGDAWgBRF66Kv9JLLgjEtUYunpyGd823IDzAOBgNVHQ8BAf8EBAMC
# AYYweQYIKwYBBQUHAQEEbTBrMCQGCCsGAQUFBzABhhhodHRwOi8vb2NzcC5kaWdp
# Y2VydC5jb20wQwYIKwYBBQUHMAKGN2h0dHA6Ly9jYWNlcnRzLmRpZ2ljZXJ0LmNv
# bS9EaWdpQ2VydEFzc3VyZWRJRFJvb3RDQS5jcnQwRQYDVR0fBD4wPDA6oDigNoY0
# aHR0cDovL2NybDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0QXNzdXJlZElEUm9vdENB
# LmNybDARBgNVHSAECjAIMAYGBFUdIAAwDQYJKoZIhvcNAQEMBQADggEBAHCgv0Nc
# Vec4X6CjdBs9thbX979XB72arKGHLOyFXqkauyL4hxppVCLtpIh3bb0aFPQTSnov
# Lbc47/T/gLn4offyct4kvFIDyE7QKt76LVbP+fT3rDB6mouyXtTP0UNEm0Mh65Zy
# oUi0mcudT6cGAxN3J0TU53/oWajwvy8LpunyNDzs9wPHh6jSTEAZNUZqaVSwuKFW
# juyk1T3osdz9HNj0d1pcVIxv76FQPfx2CWiEn2/K2yCNNWAcAgPLILCsWKAOQGPF
# mCLBsln1VWvPJ6tsds5vIy30fnFqI2si/xK4VC0nftg62fC2h5b9W9FcrBjDTZ9z
# twGpn1eqXijiuZQwggYJMIID8aADAgECAhEAhJZgjeF7MqzNrC+Bpde4GzANBgkq
# hkiG9w0BAQsFADCBpDELMAkGA1UEBhMCRlIxGDAWBgNVBAgMD0hhdXRzLWRlLUZy
# YW5jZTEPMA0GA1UEBwwGSGFybmVzMRkwFwYDVQQKDBBTQ1RHIERldmVsb3BtZW50
# MRAwDgYDVQQLDAdTZWN1cml5MRcwFQYDVQQDDA5sZXNtdWlkcy1BRC1DQTEkMCIG
# CSqGSIb3DQEJARYVYWRtaW4tY2FAbGVzbXVpZHMuY29tMB4XDTI2MTIxOTA4MTQy
# MVoXDTI3MTIxOTA4MTUyMVowMzExMC8GA1UEAxMoU0NURy1EZXZlbG9wbWVudCAt
# IDFwYXNzd29yZC1jbGktdG9vbGtpdDCCAaIwDQYJKoZIhvcNAQEBBQADggGPADCC
# AYoCggGBAK45jyz9sGctQS0hJ+QIguYCmbNJexGslaJ6bwei63YpzX9h4DLPTSAj
# S4DkWS40141b3cdWCRgXNcrIcglWL9FJEuZ2WRXIWhF9wlA5UcvG/V8CSL8SamOk
# J3bY9H4TSMt2fbjyIeM/xmIjo+14g94K8uT2Flw9ixjqqPCXkLaillKR8HswsqiX
# 2Ro+jGZw0uik/S+KY/ib9WhAwKoXdLQG0KPWcqyMSZ8KbVBB0mFaQPeGtRrtlVJM
# zoQ9M+54Jd0N/VGwTkZ/MBG09wHrXr1qT+k9fDfpPHO2L5wiH8/rc91vYwshP33m
# 6gEiCGYxSjI7eAJWqylslbzvRBt4oXuhIs1qUPVLMiGXRUiZh83SdHOFGsKE+9o1
# aJfKPSjbPvXu/AZyJ+ataYsWrrzKCYbbqDaUyxnSfxK180HFJJSiZ0ba+DPcZsgB
# 4H7mf5Xs+REpN7GaZwkVRUI+HIdpkzIaU+7e0+bX2uyHGVXxhpNOV0iuSOrPjCBS
# U1M17G1GhwIDAQABo4IBJDCCASAwDgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoG
# CCsGAQUFBwMDMB0GA1UdDgQWBBRu/hKPVcfis1Am/7VISOLU5BZl1zAfBgNVHSME
# GDAWgBTLKnB2foN1P1rIR6d3ZxoQ0K0MjjAzBgNVHREELDAqgihTQ1RHLURldmVs
# b3BtZW50IC0gMXBhc3N3b3JkLWNsaS10b29sa2l0MCsGA1UdHwQkMCIwIKAeoByG
# Gmh0dHA6Ly9jYS5sZXNtdWlkcy5jb20vY3JsMFcGDCsGAQQBgqRkxihAAQRHMEUC
# AQEEE2p3ay11aS1jb2Rlc2lnbi13aW4EK2ctNnpYSWxBSU5qV29DanJ3d2xXQWp4
# Tm5SYkFrdFBkbDFLRjh6RERpSGMwDQYJKoZIhvcNAQELBQADggIBAAIjsSniiAM8
# CU1P2BtcmBAH9ykZUN1Vdl6TFpJvD2yfAraPaZQGKuwYhV/gbiLILNgq5RLyDs5V
# gLkQFKUzb1dO/dwfTLgHPLyvuXoSxwoGQol1rXQk4RJp97vwozAGj/nSa3cpDa9H
# g4ZA85XeB59vpy2KVsFMm3Q2JOk4srJ7GKbmJbyFH2mun7W6kZK6G70kZN/3MSyd
# QTZaLdBZa7NPGueDm6R+zFHpikCL9MIRJ+ibmjDCz2QE2CYRwX8qcJ7QIWUbAi+x
# B1XmqOxx1N+PRxKBcThS2pni17PIOqEwBmjDNst3Xr6+dyJjtl/S89b72UrAZo1S
# +M7+o/vLXChQXNfQFchakAfbtf1lEUiJEdZf7tGWIRMiSDj569hNuKyurvTH8A+e
# ox2sjBHVxnR8mC09PcM3kVCJlS7KQVJEA+zwD7BnDEXrQUbcwgIWV7SExPJ1LZan
# fA9BWLY4KSrADv5FcSyLels7XZLqRZ8adyNXOcjpqnscw+VZFV/mlqBDU9WUrSbw
# gVNSXoeKtBb8IKTC5OAPvzrPxA+aYXRaU4Ggf4K0irrMKQFfOREAcll07VYidYjH
# Wu/sjo9dG/J8LK9DXR2E1GGZVv9Uz0J2K0LOEMTzJxiwO+JHVxXXCgcfBiIeOFix
# LmNgUE+2tnrwcIctgvkdKARgcPx7RPp0MIIGhzCCBG+gAwIBAgIJAL2Xx7vPa8y7
# MA0GCSqGSIb3DQEBCwUAMIG9MQswCQYDVQQGEwJGUjEYMBYGA1UECAwPSGF1dHMt
# ZGUtRnJhbmNlMQ8wDQYDVQQHDAZIYXJuZXMxGTAXBgNVBAoMEFNDVEctS0VSQlJB
# IE9yZy4xCzAJBgNVBAsMAkhRMTMwMQYDVQQDDCpsZXNtdWlkcy5jb20gUm9vdCBh
# dXRob3JpdHkgY2VydGlmaWNhdGUgVjQxJjAkBgkqhkiG9w0BCQEWF2NlcnQtYWRt
# aW5AbGVzbXVpZHMuY29tMB4XDTI2MTAzMDE4MTU1OVoXDTQ3MTIxOTE4MTU1OVow
# gaQxCzAJBgNVBAYTAkZSMRgwFgYDVQQIDA9IYXV0cy1kZS1GcmFuY2UxDzANBgNV
# BAcMBkhhcm5lczEZMBcGA1UECgwQU0NURyBEZXZlbG9wbWVudDEQMA4GA1UECwwH
# U2VjdXJpeTEXMBUGA1UEAwwObGVzbXVpZHMtQUQtQ0ExJDAiBgkqhkiG9w0BCQEW
# FWFkbWluLWNhQGxlc211aWRzLmNvbTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCC
# AgoCggIBANoiqHHRb+P0Gf9YrJrCbKKgib95h5x71wmXq7lqNjZSE2dVbEFbTz40
# 2eXOEzhdmbhIJH92vSnc4c7QBDrwWIiovDB21nY6N45/Fw6GFxBPCM79hCQb4xY3
# +uCaQtIvSg+Tti9J5Cr/0Fe+ydmehI8uATVN38Te5uHp4DtjpS8G5SWXGQwy5ULW
# 80IYUtPfRH+kIAePIrYkLL7iVlavhZGgELia7gTWxyLKQIwoYGDiUxwmR+kPFxhI
# b9+Z1DJy0LXka3KOo4SmZfHtZEDummszdGGTV3yJfMIN2ppuvN/gCJv1IJ3W2moG
# V8feegBz/JvUkfT3m0+D9GxDLLfvmL3joF0gajO5NB9+fGqyTd4xzajbOWYeYUn/
# /5qPrC7oi5JsPOJtUrvTK7yDI4OxEZG9IZzCoHEv/jSN+DvzVdgUiafP9hlNHMua
# CySoos7ScmxQ7Yp1OlHXNdEd7oMSGiWecgvd2QU3AuVUl3VasgRNl+ohpYkkvzVk
# LaUsg5kMLRoUirEUvc6Ea7VHYIsZf5Sl+aI8X69jQC8FF5kBEDYJyHK436zvi912
# nkiFoIBnsInVMJ0uBsBFcW/VqNuxzRV2B+x8ETk29aepRRUkAfdjhrZEuVMxTHHq
# Yp1BpSwsHmhvEiJC6Jy67XPAiyszaCrW59wyC7U7+C3B1IbR+v15AgMBAAGjgaAw
# gZ0wHQYDVR0OBBYEFMsqcHZ+g3U/WshHp3dnGhDQrQyOMB8GA1UdIwQYMBaAFKne
# ytoxG9d1oy0jkiMzCKM2MadxMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQD
# AgEGMDoGA1UdHwQzMDEwL6AtoCuGKWh0dHA6Ly9jYS5sZXNtdWlkcy5jb20vbGVz
# bXVpZHMtQUQtQ0EuY3JsMA0GCSqGSIb3DQEBCwUAA4ICAQC8g403lW7+uHwShhgn
# 5BDjMd9Dic1U0TDWaSe7DGlMnisVVNPslXlODw+V/fsYiuOzjlu7LOpqrA3ie312
# DbzSU+DDsnWF4Tm2Km3+EN/L0W+0aAxxSf6Recs0PJDwMj9Oz2SjgtFPZJRC19Oo
# xFtb5TzkeQiBiSrP6vSarcZfcrtaTL4s0MJqUVzBiKJkj94PnQgJS+oqsP4epUUr
# CrsQibNfLXbMaYD2h9FvHOMmqQBDBc4QV2WBQSVmW87c1qZW0hw7fRfeAs0ESm4R
# hpTqm2br/F3ghsrjTNo6rRnG3rcgSjgQCY1X/PYwiHuIpgL2iMh6WDPaoehXZ0Kr
# mSy2r2oufO6pFhbxVbjnHzdM/ZldH8sfvJ9IukY1HzVd5+paeFmN1MpOCDLJUxPm
# XVECt+zZns0/Vnb3mr6eH7jPEWoXq57HD3ZdDeCppSHP4r4djZ5qOYknEwj269GD
# 9rivrPeraPR9H7U0iJk+gk/8npyao8RmO1U8PMHEUtjHxWWMD5ngif4Rbcrcpvdk
# sco1BdivLU56R4BT3I4ChjD2mPMv6VF0+u1lvgOYl6c7OyI6NytEcbThrB0Tt1z4
# VGsGlZAXDNhTD5Q6E40x0xTVybotF17RxQGCeJ87+EJTP7vwAZy2gTXpyF2Q5z43
# LRkKB+93bKYx9pTu9HTkj6axqzCCBrQwggScoAMCAQICEA3HrFcF/yGZLkBDIgw6
# SYYwDQYJKoZIhvcNAQELBQAwYjELMAkGA1UEBhMCVVMxFTATBgNVBAoTDERpZ2lD
# ZXJ0IEluYzEZMBcGA1UECxMQd3d3LmRpZ2ljZXJ0LmNvbTEhMB8GA1UEAxMYRGln
# aUNlcnQgVHJ1c3RlZCBSb290IEc0MB4XDTI1MDUwNzAwMDAwMFoXDTM4MDExNDIz
# NTk1OVowaTELMAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEw
# PwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVkIEc0IFRpbWVTdGFtcGluZyBSU0E0MDk2
# IFNIQTI1NiAyMDI1IENBMTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIB
# ALR4MdMKmEFyvjxGwBysddujRmh0tFEXnU2tjQ2UtZmWgyxU7UNqEY81FzJsQqr5
# G7A6c+Gh/qm8Xi4aPCOo2N8S9SLrC6Kbltqn7SWCWgzbNfiR+2fkHUiljNOqnIVD
# /gG3SYDEAd4dg2dDGpeZGKe+42DFUF0mR/vtLa4+gKPsYfwEu7EEbkC9+0F2w4QJ
# LVSTEG8yAR2CQWIM1iI5PHg62IVwxKSpO0XaF9DPfNBKS7Zazch8NF5vp7eaZ2CV
# NxpqumzTCNSOxm+SAWSuIr21Qomb+zzQWKhxKTVVgtmUPAW35xUUFREmDrMxSNlr
# /NsJyUXzdtFUUt4aS4CEeIY8y9IaaGBpPNXKFifinT7zL2gdFpBP9qh8SdLnEut/
# GcalNeJQ55IuwnKCgs+nrpuQNfVmUB5KlCX3ZA4x5HHKS+rqBvKWxdCyQEEGcbLe
# 1b8Aw4wJkhU1JrPsFfxW1gaou30yZ46t4Y9F20HHfIY4/6vHespYMQmUiote8lad
# jS/nJ0+k6MvqzfpzPDOy5y6gqztiT96Fv/9bH7mQyogxG9QEPHrPV6/7umw052Ak
# yiLA6tQbZl1KhBtTasySkuJDpsZGKdlsjg4u70EwgWbVRSX1Wd4+zoFpp4Ra+MlK
# M2baoD6x0VR4RjSpWM8o5a6D8bpfm4CLKczsG7ZrIGNTAgMBAAGjggFdMIIBWTAS
# BgNVHRMBAf8ECDAGAQH/AgEAMB0GA1UdDgQWBBTvb1NK6eQGfHrK4pBW9i/USezL
# TjAfBgNVHSMEGDAWgBTs1+OC0nFdZEzfLmc/57qYrhwPTzAOBgNVHQ8BAf8EBAMC
# AYYwEwYDVR0lBAwwCgYIKwYBBQUHAwgwdwYIKwYBBQUHAQEEazBpMCQGCCsGAQUF
# BzABhhhodHRwOi8vb2NzcC5kaWdpY2VydC5jb20wQQYIKwYBBQUHMAKGNWh0dHA6
# Ly9jYWNlcnRzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRSb290RzQuY3J0
# MEMGA1UdHwQ8MDowOKA2oDSGMmh0dHA6Ly9jcmwzLmRpZ2ljZXJ0LmNvbS9EaWdp
# Q2VydFRydXN0ZWRSb290RzQuY3JsMCAGA1UdIAQZMBcwCAYGZ4EMAQQCMAsGCWCG
# SAGG/WwHATANBgkqhkiG9w0BAQsFAAOCAgEAF877FoAc/gc9EXZxML2+C8i1NKZ/
# zdCHxYgaMH9Pw5tcBnPw6O6FTGNpoV2V4wzSUGvI9NAzaoQk97frPBtIj+ZLzdp+
# yXdhOP4hCFATuNT+ReOPK0mCefSG+tXqGpYZ3essBS3q8nL2UwM+NMvEuBd/2vmd
# YxDCvwzJv2sRUoKEfJ+nN57mQfQXwcAEGCvRR2qKtntujB71WPYAgwPyWLKu6Rna
# ID/B0ba2H3LUiwDRAXx1Neq9ydOal95CHfmTnM4I+ZI2rVQfjXQA1WSjjf4J2a7j
# LzWGNqNX+DF0SQzHU0pTi4dBwp9nEC8EAqoxW6q17r0z0noDjs6+BFo+z7bKSBwZ
# XTRNivYuve3L2oiKNqetRHdqfMTCW/NmKLJ9M+MtucVGyOxiDf06VXxyKkOirv6o
# 02OoXN4bFzK0vlNMsvhlqgF2puE6FndlENSmE+9JGYxOGLS/D284NHNboDGcmWXf
# wXRy4kbu4QFhOm0xJuF2EZAOk5eCkhSxZON3rGlHqhpB/8MluDezooIs8CVnrpHM
# iD2wL40mm53+/j7tFaxYKIqL0Q4ssd8xHZnIn/7GELH3IdvG2XlM9q7WP/UwgOkw
# /HQtyRN62JK4S1C8uw3PdBunvAZapsiI5YKdvlarEvf8EA+8hcpSM9LHJmyrxaFt
# oza2zNaQ9k+5t1wwggbtMIIE1aADAgECAhAIT9wzT35FTtvDD4/5khg1MA0GCSqG
# SIb3DQEBCwUAMGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwgSW5j
# LjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBUaW1lU3RhbXBpbmcgUlNB
# NDA5NiBTSEEyNTYgMjAyNSBDQTEwHhcNMjYwODA1MDAwMDAwWhcNMzcxMTA0MjM1
# OTU5WjBjMQswCQYDVQQGEwJVUzEXMBUGA1UEChMORGlnaUNlcnQsIEluYy4xOzA5
# BgNVBAMTMkRpZ2lDZXJ0IFNIQTI1NiBSU0E0MDk2IFRpbWVzdGFtcCBSZXNwb25k
# ZXIgMjAyNiAxMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAtnum8sn+
# zUr41JtMZbP9OMYw+HwJDpG5xkIu/lqcfNYmMX81YmsUiHLbh9ykpeWBGKTLhYBr
# AN9Tdg/QEzG32XcObmgIblnr0CoQ3WSAeDZ6nH6X6VkFyYkJw3QBJREwvm4UhLzS
# xmwPA7cFKRTEOMsmEEj6qJk/dqLEAL+oQYuOwE2UuiX1Vnul8YReIyWd4kgLn9gq
# 6LNXM0UplkR6jL/QHxmb6fMoGBJYbnaUI7XD6cKDpekK2SVMld4iDbzeHDtOaaxl
# dH5IxuNusQ69nd8/ZXEiB5Hbxj3RlK13cX1W4DlFXKdv/CEhM8Cj1vvlmvhNroyP
# dRGbbpBlgyf8Wdu5N6ByhFwURn0U6ozlPoxN22v+fviUhP+6DR547OZnpBMWDfei
# 1f5sVGwiiW/KQTWOK97g+4RJpPzPNV4VYMAwO2jM2Aty2QYPVmOQTJm0msuXnJrS
# bl2gf9JylpkJlWXqk1Q4LJsxz+TELoQCZIljbgvTJgoPU2R12ydv8i1UqL/adelA
# 0y7U9Pmmtbze9Xx3rtajC5SzQd1jgfwAwsa90v9YcSPdmeoyoBBA/27cCL237l5D
# TYYPDLQ4ON3OLTGWnvRb6jDrf/T75gMRfUzSLCBQfBusm9+mSWRlC/Df6S/e9Q8i
# 13CuhzOT2Jx+V/nlbXM4QoBwlUAhelwwJT0CAwEAAaOCAZUwggGRMAwGA1UdEwEB
# /wQCMAAwHQYDVR0OBBYEFBTJY4owLtRK+26U8+bjQH717M3iMB8GA1UdIwQYMBaA
# FO9vU0rp5AZ8esrikFb2L9RJ7MtOMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8E
# DDAKBggrBgEFBQcDCDCBlQYIKwYBBQUHAQEEgYgwgYUwJAYIKwYBBQUHMAGGGGh0
# dHA6Ly9vY3NwLmRpZ2ljZXJ0LmNvbTBdBggrBgEFBQcwAoZRaHR0cDovL2NhY2Vy
# dHMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0VHJ1c3RlZEc0VGltZVN0YW1waW5nUlNB
# NDA5NlNIQTI1NjIwMjVDQTEuY3J0MF8GA1UdHwRYMFYwVKBSoFCGTmh0dHA6Ly9j
# cmwzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydFRydXN0ZWRHNFRpbWVTdGFtcGluZ1JT
# QTQwOTZTSEEyNTYyMDI1Q0ExLmNybDAgBgNVHSAEGTAXMAgGBmeBDAEEAjALBglg
# hkgBhv1sBwEwDQYJKoZIhvcNAQELBQADggIBAI3FOmEenVIK35msCYB+fShAsWvS
# YvLBItoNdAgQ2jIqrGsVsluXMJU/+mRebBc52s6lbKAvOVPXaizmKkMLLflEEKDZ
# Qx4CkS2t8aHPjkXha3hYZ010htFa3dhNgmalH5vuWvh3tTCf4frTS7gPtGc4Z/xa
# PhQ2AB1mR8eEe/WbH0RWHvVIl6VwQ3+g5FKNfN2N/DWJkf13w2H+2GfqEfbd35Ww
# 8CvoYBjLNIDTadcPWdgsjsiOaK/7EsKJgLjUNIVgvcaFOLLQ/GlrA+0ZHJoFUbOr
# 5SJN8zykPspXIXlpDJY/gqFUZRROeab9GVgmhbdOJcD/63RhxPahFUGbckRONqMe
# 6DYAv6/mOG0pWd3cPStsdcS7buj5DyniwRY8yooMH6ptx5vpP/pZzBPBeZD2U4Is
# thyxB5Jaa8qrOkB5z160TXiM5ADMspZ0TfD9MJoq0tFpFPssKRFhWeEDYPvcUuN7
# U7lvcdHl4ezQ3NT/7Ffs1sR1yh/LRbdZ3B3Vc6q2WmD8mDC0p9kzl2o73iVtS946
# IkEj7FkRsZGww1teYxERROC745xrtjvcw9ZyyUjHZWGRIpJeMNsPquCDf0fkyHtB
# +J4AiNZqCQk23rxh+KbpyMTNVKItJ5l92Svl20U9NbqMBOVYl1h54NEYLJq1/xHW
# FKPNK903zJZA9P2DMYIGFzCCBhMCAQEwgbowgaQxCzAJBgNVBAYTAkZSMRgwFgYD
# VQQIDA9IYXV0cy1kZS1GcmFuY2UxDzANBgNVBAcMBkhhcm5lczEZMBcGA1UECgwQ
# U0NURyBEZXZlbG9wbWVudDEQMA4GA1UECwwHU2VjdXJpeTEXMBUGA1UEAwwObGVz
# bXVpZHMtQUQtQ0ExJDAiBgkqhkiG9w0BCQEWFWFkbWluLWNhQGxlc211aWRzLmNv
# bQIRAISWYI3hezKszawvgaXXuBswDQYJYIZIAWUDBAIBBQCggYQwGAYKKwYBBAGC
# NwIBDDEKMAigAoAAoQKAADAZBgkqhkiG9w0BCQMxDAYKKwYBBAGCNwIBBDAcBgor
# BgEEAYI3AgELMQ4wDAYKKwYBBAGCNwIBFTAvBgkqhkiG9w0BCQQxIgQgtr/tjkFP
# pGrhJUrWDQnZn9q0Qc65PgFnKdyOZYLQAwMwDQYJKoZIhvcNAQEBBQAEggGAneEy
# Rl4gipj/a/CQQqRqiN2J+aA0ZpUJPzkfmfHUdQc0GJ32RlsyijbRAviBnviZN4L+
# gwuFhTZtgkEH9CxiKBGXn5hARFdlvnsqJPeygDeU/Ry/wyMzI6ASlxnFvNS/I5vZ
# oNniEmcrp9boSPCL0fLKHQb3XtAp0tlBUGqUbq06FG1UiKDx66nfAlq+vVHvqBUq
# dmmO9v/OC+o/wtmPD+1w2Aw7Zu9t5z46MqeTgspoaUXHPQ+P/nOqEgFeDm2jR/Rs
# vkY7uADgLtwflAr1ASMpdiexyT8fSTHkaoxzDxxynAfPeLvZb/rmTXBhTUUvQZAD
# LOC/XwExMuqyzEqBLu8dX/9y9kD+fpWLclanAsAWt/p5C1skwQyv95kMjDQWNyvK
# e3AvBLoji9zTYvm4xQpSOebvKmbbHT/qHluRCmN2BwFyRV6q+NAudFpmE0j/9/mQ
# ueMQlDS68LXyJXBYRSFuh4L1GrOFQarZ7kO0PaJGHS0dnJLVXlOvu3M7tLcYoYID
# JjCCAyIGCSqGSIb3DQEJBjGCAxMwggMPAgEBMH0waTELMAkGA1UEBhMCVVMxFzAV
# BgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEwPwYDVQQDEzhEaWdpQ2VydCBUcnVzdGVk
# IEc0IFRpbWVTdGFtcGluZyBSU0E0MDk2IFNIQTI1NiAyMDI1IENBMQIQCE/cM09+
# RU7bww+P+ZIYNTANBglghkgBZQMEAgEFAKBpMBgGCSqGSIb3DQEJAzELBgkqhkiG
# 9w0BBwEwHAYJKoZIhvcNAQkFMQ8XDTI2MTIxOTA4MzQ0OFowLwYJKoZIhvcNAQkE
# MSIEIEnOtVlcF+3yOMtdwjXP6TgGMdwdY26gTrvd6VnwSGp8MA0GCSqGSIb3DQEB
# AQUABIICAIwoRtcsFSXxLsfdoQtoPkIk48Z1/A81kcj/EswjUjJgqLBgb1uHYAsY
# SrWSTOIJVnMhDvxQv0Fynty+8Ziu7+BGVldi8OWyMnkJcy+bQbecU84QXZ6pA7Pn
# qDXNRbbq3T4K8luPG+TfDI2lf/aVfqU0Iy26H4mZabsbkDuh95VL58QfITLwh3qg
# IszZP0OMKgSkI4fb6gI54oI40ZQ1FLERvcvEoVDley4N1eSWyHiVrufSJBAJKHeV
# xbciYCJnenqKHEn8bQwXazoIRy3wFH6DrWjGPxIrrnn+MHZaerEAV2PnNsfuoJxV
# PTgBTy21IEadej+H/fpOZ2fGxiDTFy+8HxnBEMdvz8lMRXDr/EiT1gY0vMdCjlOv
# AJ3x1eHSgZKu8PTLGH7QrrvA6Y7CXbfYLphnpzbBpcoWTdU8v/bhlX+FqR1QoBwp
# n87w/jxm6A/jrPtR2v4XkQt+52pruNv/oUaCz1bOm0RZRI4iT21RNrsKjOQhT1i8
# E3cao8qe9Nt0uFqMdI8xPq2DW/3vdmdq7FKsLcNzSwnxDIHutmmOubJuwwuYYQbJ
# F3llM5D/xIJhVWmkYdpxbbdTUOpNDJfdukS/batGee5tuXtMFg4yATMVz7y907Dr
# DMiEGC+KfoTlIF+I5ao9FiF7rphNzqsNtkMPo7HWN+86mRZ1vhDw
# SIG # End signature block
