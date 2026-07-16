# Proton Drive Backup Task

`Backup-ProtonDrive.ps1` creates a timestamped ZIP of `C:\Projects`, uploads it
to `/my-files/Backup`, and deletes the local ZIP after Proton Drive reports a
successful upload.

The ZIP contains one top-level `Projects` directory. Run logs and temporary
archives are stored outside the source tree under:

```text
%LOCALAPPDATA%\ProtonDriveBackupTask\
```

## Prerequisites

- PowerShell 7 or newer (`pwsh.exe`)
- Proton Drive CLI

ZIP archives are created with PowerShell's built-in .NET compression API. No
separate archiving utility is required.

Authenticate the CLI once under the same Windows account that will run the
scheduled task:

```powershell
& 'C:\Applications\ProtonDrive\proton-drive.exe' auth login
```

Proton does not document a separate fixed lifetime for CLI logins. Its general
session policy expires sessions after 60 days of inactivity, and a session can
also end after logout, revocation, or account security changes. Check the CLI
session at any time with:

```powershell
& 'C:\Applications\ProtonDrive\proton-drive.exe' filesystem info '/my-files'
```

References: [Proton Drive CLI documentation](https://proton.me/support/drive-cli)
and [Proton session management](https://proton.me/support/log-out-all-other-sessions).

## Run manually

Use the defaults:

```powershell
.\Backup-ProtonDrive.ps1
```

Override the source or destination:

```powershell
.\Backup-ProtonDrive.ps1 `
    -SourcePath 'D:\Code' `
    -RemotePath '/my-files/Backups/Code'
```

The script creates missing remote folder segments under `/my-files`. A failed
upload leaves the completed ZIP in the staging directory for manual recovery.
An archive that was not completed is removed.

## Schedule the backup

First run the script manually and verify the archive appears in Proton Drive.
Then create a daily task, adjusting the time and paths as needed:

```powershell
$scriptPath = (Resolve-Path '.\Backup-ProtonDrive.ps1').ProviderPath
$pwshPath = (Get-Command pwsh.exe).Source

$action = New-ScheduledTaskAction `
    -Execute $pwshPath `
    -Argument "-NoLogo -NoProfile -NonInteractive -File `"$scriptPath`""

$trigger = New-ScheduledTaskTrigger -Daily -At '2:00 AM'

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew

Register-ScheduledTask `
    -TaskName 'Proton Drive Projects Backup' `
    -Description 'Archives C:\Projects and uploads it to Proton Drive.' `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings
```

The task must run as the same account used for `proton-drive auth login`.
Review the run-specific log files if Task Scheduler reports a nonzero result.
