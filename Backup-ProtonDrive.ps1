#requires -Version 7.0

<#
.SYNOPSIS
Creates a timestamped ZIP archive and uploads it to Proton Drive.

.DESCRIPTION
Archives the source directory with its top-level directory included, creates any
missing Proton Drive destination folders under /my-files, uploads the archive,
and removes the local archive only after a successful upload.

The Proton Drive CLI must be authenticated under the same Windows account that
runs this script. Run "proton-drive auth login" interactively once before using
the script from Task Scheduler.

.PARAMETER SourcePath
Directory to archive. Defaults to C:\Projects.

.PARAMETER RemotePath
Proton Drive destination folder. It must be /my-files or a child of /my-files.

.PARAMETER ProtonDriveExecutable
Path or command name for the Proton Drive CLI.

.PARAMETER StagingDirectory
Local directory used for completed archives waiting to be uploaded.

.PARAMETER LogDirectory
Local directory where one log file per run is written.

.EXAMPLE
.\Backup-ProtonDrive.ps1

.EXAMPLE
.\Backup-ProtonDrive.ps1 -SourcePath 'D:\Code' -RemotePath '/my-files/Backups/Code'

.NOTES
Exit codes:
  0  Success
  10 Initialization or configuration failure
  20 Proton Drive destination/authentication failure
  30 Archive creation failure
  40 Upload failure
  50 Post-upload cleanup failure
  60 Another backup instance is already running
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $SourcePath = 'C:\Projects',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RemotePath = '/my-files/Backup',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $ProtonDriveExecutable = 'C:\Applications\ProtonDrive\proton-drive.exe',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $StagingDirectory = (Join-Path $env:LOCALAPPDATA 'ProtonDriveBackupTask\Staging'),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $LogDirectory = (Join-Path $env:LOCALAPPDATA 'ProtonDriveBackupTask\Logs')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:LogFilePath = $null

function Write-Log {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter()]
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO'
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
    Write-Host $line

    if ($null -ne $script:LogFilePath) {
        try {
            Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding utf8
        }
        catch {
            [Console]::Error.WriteLine("Unable to write to log file '$script:LogFilePath': $($_.Exception.Message)")
        }
    }
}

function Resolve-ExecutablePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Executable
    )

    if (Test-Path -LiteralPath $Executable -PathType Leaf) {
        return (Get-Item -LiteralPath $Executable).FullName
    }

    $command = Get-Command -Name $Executable -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -eq $command) {
        throw "Executable was not found: $Executable"
    }

    return $command.Source
}

function Format-NativeArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Argument
    )

    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    return '"{0}"' -f $Argument.Replace('"', '\"')
}

function Invoke-NativeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $FilePath,

        [Parameter()]
        [string[]] $ArgumentList = @(),

        [Parameter()]
        [switch] $IgnoreExitCode,

        [Parameter()]
        [switch] $LogOutput
    )

    $displayArguments = ($ArgumentList | ForEach-Object { Format-NativeArgument -Argument $_ }) -join ' '
    Write-Log -Message ("Running: {0} {1}" -f $FilePath, $displayArguments).TrimEnd()

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    foreach ($argument in $ArgumentList) {
        [void] $startInfo.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) {
            throw "Failed to start native command: $FilePath"
        }

        $standardOutputTask = $process.StandardOutput.ReadToEndAsync()
        $standardErrorTask = $process.StandardError.ReadToEndAsync()

        $process.WaitForExit()
        $standardOutput = $standardOutputTask.GetAwaiter().GetResult().Trim()
        $standardError = $standardErrorTask.GetAwaiter().GetResult().Trim()
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }

    if ($LogOutput) {
        foreach ($line in ($standardOutput -split '\r?\n' | Where-Object { $_ })) {
            Write-Log -Message $line
        }

        foreach ($line in ($standardError -split '\r?\n' | Where-Object { $_ })) {
            Write-Log -Message $line -Level WARN
        }
    }

    $result = [pscustomobject] @{
        ExitCode = $exitCode
        StdOut   = $standardOutput
        StdErr   = $standardError
    }

    if (($exitCode -ne 0) -and (-not $IgnoreExitCode)) {
        $details = @($standardError, $standardOutput) |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Select-Object -First 1

        if ($details) {
            throw "Command '$FilePath' failed with exit code $exitCode. $details"
        }

        throw "Command '$FilePath' failed with exit code $exitCode."
    }

    return $result
}

function Get-NormalizedRemotePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $normalizedPath = $Path.Trim()

    if ($normalizedPath.Length -gt 1) {
        $normalizedPath = $normalizedPath.TrimEnd('/')
    }

    if ($normalizedPath -notmatch '^/my-files(?:/[^/\\]+)*$') {
        throw "RemotePath must be '/my-files' or a child folder such as '/my-files/Backup'. Backslashes, empty path segments, and trailing-only paths are not supported."
    }

    $segments = @($normalizedPath.Substring('/my-files'.Length).Trim('/') -split '/') |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

    if ($segments | Where-Object { $_ -in '.', '..' }) {
        throw "RemotePath cannot contain '.' or '..' path segments."
    }

    return $normalizedPath
}

function Initialize-ProtonDriveFolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ExecutablePath,

        [Parameter(Mandatory)]
        [string] $Path
    )

    $segments = @($Path.Substring('/my-files'.Length).Trim('/') -split '/') |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

    $currentPath = '/my-files'

    foreach ($segment in $segments) {
        $listResult = Invoke-NativeCommand -FilePath $ExecutablePath -ArgumentList @(
            'filesystem', 'list', '-t', 'folder', $currentPath, '--json'
        )

        try {
            $folders = @($listResult.StdOut | ConvertFrom-Json)
        }
        catch {
            throw "Proton Drive returned invalid JSON while listing '$currentPath'. $($_.Exception.Message)"
        }

        $folderExists = $false

        foreach ($folder in $folders) {
            if (
                ($folder.type -eq 'folder') -and
                ($folder.name.ok -eq $true) -and
                [string]::Equals(
                    [string] $folder.name.value,
                    $segment,
                    [System.StringComparison]::Ordinal
                )
            ) {
                $folderExists = $true
                break
            }
        }

        if (-not $folderExists) {
            Write-Log -Message "Creating Proton Drive folder '$segment' under '$currentPath'."
            [void] (Invoke-NativeCommand -FilePath $ExecutablePath -ArgumentList @(
                'filesystem', 'create-folder', $currentPath, $segment
            ) -LogOutput)
        }

        $currentPath = "$currentPath/$segment"
    }
}

function Test-PathInsideDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $CandidatePath,

        [Parameter(Mandatory)]
        [string] $DirectoryPath
    )

    $candidate = [System.IO.Path]::GetFullPath($CandidatePath).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $directory = [System.IO.Path]::GetFullPath($DirectoryPath).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )

    if ([string]::Equals($candidate, $directory, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }

    return $candidate.StartsWith(
        $directory + [System.IO.Path]::DirectorySeparatorChar,
        [System.StringComparison]::OrdinalIgnoreCase
    )
}

function New-BackupArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $TarExecutable,

        [Parameter(Mandatory)]
        [System.IO.DirectoryInfo] $SourceDirectory,

        [Parameter(Mandatory)]
        [string] $ArchivePath
    )

    if ($null -eq $SourceDirectory.Parent) {
        throw "A filesystem root cannot be archived as a single top-level directory."
    }

    [void] (Invoke-NativeCommand -FilePath $TarExecutable -ArgumentList @(
        '-a',
        '-c',
        '-f',
        $ArchivePath,
        '-C',
        $SourceDirectory.Parent.FullName,
        $SourceDirectory.Name
    ) -LogOutput)

    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "Archive command completed without creating '$ArchivePath'."
    }

    $archive = Get-Item -LiteralPath $ArchivePath

    if ($archive.Length -eq 0) {
        throw "Archive '$ArchivePath' is empty."
    }

    return $archive
}

function Invoke-ProtonDriveBackup {
    [CmdletBinding()]
    param()

    $phase = 'Initialization'
    $exitCode = 10
    $lockStream = $null
    $lockFilePath = $null
    $lockAcquired = $false
    $archivePath = $null
    $archiveComplete = $false

    try {
        if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            throw 'LOCALAPPDATA is not available for the current Windows account.'
        }

        [void] (New-Item -ItemType Directory -Path $StagingDirectory -Force)
        [void] (New-Item -ItemType Directory -Path $LogDirectory -Force)

        $resolvedStagingDirectory = (Resolve-Path -LiteralPath $StagingDirectory).ProviderPath
        $resolvedLogDirectory = (Resolve-Path -LiteralPath $LogDirectory).ProviderPath

        $lockFilePath = Join-Path $resolvedStagingDirectory 'backup.lock'

        try {
            $lockStream = [System.IO.File]::Open(
                $lockFilePath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
            $lockAcquired = $true
        }
        catch [System.IO.IOException] {
            $phase = 'AlreadyRunning'
            $exitCode = 60
            throw 'Another Proton Drive backup instance is already running.'
        }

        $runTimestamp = Get-Date
        $script:LogFilePath = Join-Path $resolvedLogDirectory (
            'Backup_{0}.log' -f $runTimestamp.ToString('yyyyMMdd_HHmmss_fff')
        )

        Write-Log -Message 'Starting Proton Drive backup.'

        $sourceItem = Get-Item -LiteralPath $SourcePath

        if (-not $sourceItem.PSIsContainer) {
            throw "SourcePath must be a directory: $SourcePath"
        }

        if (Test-PathInsideDirectory -CandidatePath $resolvedStagingDirectory -DirectoryPath $sourceItem.FullName) {
            throw 'StagingDirectory must be outside SourcePath to prevent the archive from including itself.'
        }

        if (Test-PathInsideDirectory -CandidatePath $resolvedLogDirectory -DirectoryPath $sourceItem.FullName) {
            throw 'LogDirectory must be outside SourcePath to prevent active log files from entering the archive.'
        }

        $resolvedProtonDriveExecutable = Resolve-ExecutablePath -Executable $ProtonDriveExecutable
        $resolvedTarExecutable = Resolve-ExecutablePath -Executable 'tar.exe'
        $normalizedRemotePath = Get-NormalizedRemotePath -Path $RemotePath

        $safeSourceName = $sourceItem.Name -replace '[<>:"/\\|?*]', '_'
        $archiveName = '{0}_{1}.zip' -f $safeSourceName, $runTimestamp.ToString('yyyyMMdd_HHmmss')
        $archivePath = Join-Path $resolvedStagingDirectory $archiveName

        if (Test-Path -LiteralPath $archivePath) {
            throw "Archive path already exists: $archivePath"
        }

        Write-Log -Message "Source directory: '$($sourceItem.FullName)'."
        Write-Log -Message "Remote destination: '$normalizedRemotePath'."
        Write-Log -Message "Archive path: '$archivePath'."

        $phase = 'RemotePreparation'
        $exitCode = 20
        Initialize-ProtonDriveFolder -ExecutablePath $resolvedProtonDriveExecutable -Path $normalizedRemotePath

        $phase = 'ArchiveCreation'
        $exitCode = 30
        $archive = New-BackupArchive `
            -TarExecutable $resolvedTarExecutable `
            -SourceDirectory $sourceItem `
            -ArchivePath $archivePath
        $archiveComplete = $true
        Write-Log -Message "Archive created successfully ($($archive.Length) bytes)."

        $phase = 'Upload'
        $exitCode = 40
        [void] (Invoke-NativeCommand -FilePath $resolvedProtonDriveExecutable -ArgumentList @(
            'filesystem',
            'upload',
            '--conflict-strategy',
            'keep-both',
            '--skip-thumbnails',
            $archivePath,
            $normalizedRemotePath
        ) -LogOutput)
        Write-Log -Message 'Upload completed successfully.'

        $phase = 'Cleanup'
        $exitCode = 50
        Remove-Item -LiteralPath $archivePath -Force
        $archivePath = $null
        Write-Log -Message 'Local archive removed after successful upload.'

        $exitCode = 0
        Write-Log -Message 'Backup completed successfully.'
    }
    catch {
        $message = "Backup failed during $phase. $($_.Exception.Message)"

        if ($null -ne $script:LogFilePath) {
            Write-Log -Message $message -Level ERROR
        }
        else {
            [Console]::Error.WriteLine($message)
        }

        if ($archiveComplete -and $null -ne $archivePath -and (Test-Path -LiteralPath $archivePath)) {
            if ($phase -eq 'Upload') {
                Write-Log -Message "The completed archive was retained for manual retry: '$archivePath'." -Level WARN
            }
            elseif ($phase -eq 'Cleanup') {
                Write-Log -Message "Upload succeeded, but the local archive could not be removed: '$archivePath'." -Level WARN
            }
        }
    }
    finally {
        if (
            (-not $archiveComplete) -and
            ($null -ne $archivePath) -and
            (Test-Path -LiteralPath $archivePath)
        ) {
            try {
                Remove-Item -LiteralPath $archivePath -Force
                Write-Log -Message "Removed incomplete archive '$archivePath'." -Level WARN
            }
            catch {
                Write-Log -Message "Unable to remove incomplete archive '$archivePath': $($_.Exception.Message)" -Level WARN
            }
        }

        if ($null -ne $lockStream) {
            $lockStream.Dispose()
        }

        if (
            $lockAcquired -and
            $null -ne $lockFilePath -and
            (Test-Path -LiteralPath $lockFilePath)
        ) {
            try {
                Remove-Item -LiteralPath $lockFilePath -Force
            }
            catch {
                Write-Log -Message "Unable to remove lock file '$lockFilePath': $($_.Exception.Message)" -Level WARN
            }
        }
    }

    return $exitCode
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-ProtonDriveBackup)
}
