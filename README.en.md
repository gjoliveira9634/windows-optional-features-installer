# Windows Optional Features Installer

[Português (Brasil)](README.md) · [MIT License](LICENSE)

Install Windows **Features on Demand** from a terminal instead of selecting each item in Settings. The script reads the local capability catalog, skips installed items, and uses the built-in DISM tool to acquire and install missing items one at a time. After a requested restart, rerun the same command to continue without reinstalling completed items.

The default queue includes language capabilities: basic language features, supplemental fonts, handwriting, OCR, text-to-speech, and speech recognition. The script does not change your Windows display language. Its scope is `Get-WindowsCapability -Online`, not classic Windows optional components, Microsoft Store apps, or display-language packs outside that catalog.

## Requirements

- Start a terminal **as administrator**. The script needs native **Windows PowerShell 5.1**; the commands below call `powershell.exe` even from a PowerShell 7 prompt.
- Connect to a network that can reach the configured DISM content source, usually Windows Update. Existing Windows policies are respected.
- The script requires **at least 20 GiB free** on the Windows volume as a safety threshold, not a capacity estimate. Hundreds of capabilities can take many hours and consume several gigabytes of data.
- Keep the PC plugged in and the terminal and laptop lid open. A temporary power request helps prevent idle sleep, but it does not prevent manual sleep or a restart initiated by Windows.

The project is based on an installer used on Windows 11 x64. This version was tested in check-only mode on that platform and with simulated installations. The catalog and available packages depend on the OS version, edition, architecture, and servicing source. Offline images are not supported.

## Run

Clone the repository and review the [script](Install-WindowsOptionalFeatures.ps1) before running it:

```powershell
git clone https://github.com/gjoliveira9634/windows-optional-features-installer.git
Set-Location .\windows-optional-features-installer
```

**Check the inventory and readiness first, without installing anything:**

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File .\Install-WindowsOptionalFeatures.ps1 -CheckOnly
```

**Install the catalog capabilities, including language features:**

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File .\Install-WindowsOptionalFeatures.ps1
```

| Option | Behavior |
| --- | --- |
| `-CheckOnly` | Read the inventory and the component-store health already flagged by DISM. Does not request installation. Alias: `-SomenteVerificar`. |
| `-SkipLanguageFeatures` | Do not request language, speech, handwriting, text-to-speech, or OCR capabilities. Can be combined with `-CheckOnly`. |
| `-IncludeSenseClient` | Allow the pending Microsoft Defender for Endpoint SENSE client to be installed. On supported editions, Microsoft documents that it **cannot be uninstalled** once added. Without this switch, the script leaves a pending SENSE client uninstalled. |

**Network features:** installing the OpenSSH Server capability can enable an inbound TCP port 22 firewall rule. The script does not start or configure the SSH service. Review services and firewall rules if remote access is not needed. Most PCs do not need every available capability.

## Restarts, errors, and reports

The script does not initiate restarts, change the power plan, or disable Windows Update. It checks for servicing activity, checks the component store, and verifies the `Installed` state through a new inventory rather than relying solely on the DISM return code.

- **`3010` / `0x00000BC2`:** wait for the script to exit, restart from the Windows menu, then run the **same command**. It will skip finished items.
- **Corruption or a servicing failure:** the queue stops. Do not delete pending flags or files from `WinSxS`. Check the logs and [Microsoft's Windows image repair guidance](https://learn.microsoft.com/windows-hardware/manufacture/desktop/repair-a-windows-image?view=windows-11) before retrying.
- **Unavailable or inapplicable package:** Windows may enumerate capabilities that the configured source cannot provide. The script reports what is pending and does not force installation. `Staged` is not the same as `Installed`.

Each run writes a report folder beneath `%LOCALAPPDATA%\WindowsOptionalFeaturesInstaller\Reports\`. Start with **`summary.txt`**. **`pending.csv`** lists items not confirmed as installed, **`attempts.csv`** contains attempt codes, and `before.csv` and `after.csv` are inventory snapshots. Per-item DISM logs are saved alongside them. Redact personal data before sharing logs.

Exit codes: `0` = selected scope complete or check-only succeeded; `1` = health or servicing error; `2` = incomplete or needs action, such as waiting for servicing or restarting when requested.

## Tests and contributions

The tests replace maintenance calls with simulations. They do not install capabilities or run real DISM. From the repository root in a Windows terminal:

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File .\tests\Run-Tests.ps1
```

When reporting an issue, include the Windows version, capability name, error code, and a **redacted** log excerpt. Pull requests are welcome.

References: [DISM capability commands](https://learn.microsoft.com/windows-hardware/manufacture/desktop/dism-capabilities-package-servicing-command-line-options?view=windows-11) · [Language capability dependencies](https://learn.microsoft.com/windows-hardware/manufacture/desktop/features-on-demand-language-fod?view=windows-11) · [SENSE and other capabilities](https://learn.microsoft.com/windows-hardware/manufacture/desktop/features-on-demand-non-language-fod?view=windows-11) · [OpenSSH on Windows](https://learn.microsoft.com/windows-server/administration/openssh/openssh_install_firstuse?pivots=windows-11)
