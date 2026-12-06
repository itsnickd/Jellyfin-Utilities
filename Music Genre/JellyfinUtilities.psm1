function Initialize-JellyfinUtilityLog {
    <#
    .SYNOPSIS
    Creates a dated log file and rotates older logs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ScriptName,

        [string]$LogDirectory = (Join-Path $PSScriptRoot 'logs'),
        [ValidateRange(1, 365)]
        [int]$MaxLogFiles = 30
    )

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    }

    $name = [IO.Path]::GetFileNameWithoutExtension($ScriptName)
    Get-ChildItem -LiteralPath $LogDirectory -Filter "$name-*.log" -File |
        Sort-Object -Property LastWriteTime -Descending |
        Select-Object -Skip $MaxLogFiles |
        Remove-Item -Force

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $logPath = Join-Path $LogDirectory ("$name-$stamp.log")
    New-Item -ItemType File -Path $logPath -Force | Out-Null

    return $logPath
}

function Add-JellyfinUtilityLog {
    <#
    .SYNOPSIS
    Appends a timestamped message to a utility log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$LogPath,
        [Parameter(Mandatory)]
        [ValidateSet('DEBUG', 'INFO', 'WARNING', 'ERROR')]
        [string]$Level,
        [Parameter(Mandatory)]
        [string]$Message
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    if ($Level -eq 'ERROR') {
        Write-Verbose $Message
    } elseif ($Level -eq 'WARNING') {
        Write-Warning $Message
    } else {
        Write-Verbose $Message
    }
}

function Save-JellyfinUtilityFile {
    <#
    .SYNOPSIS
    Creates a timestamped backup copy of an existing file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$BackupDirectory = (Join-Path $PSScriptRoot 'backups'),
        [ValidateRange(1, 3650)]
        [int]$MaxBackups = 100
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    if (-not (Test-Path -LiteralPath $BackupDirectory)) {
        New-Item -ItemType Directory -Path $BackupDirectory -Force | Out-Null
    }

    $baseName = [IO.Path]::GetFileNameWithoutExtension($Path)
    $extension = [IO.Path]::GetExtension($Path)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $backupPath = Join-Path $BackupDirectory ("{0}-{1}{2}" -f $baseName, $stamp, $extension)
    Copy-Item -LiteralPath $Path -Destination $backupPath -Force

    $pattern = "$baseName-*" + $extension
    Get-ChildItem -LiteralPath $BackupDirectory -Filter $pattern -File |
        Sort-Object -Property LastWriteTime -Descending |
        Select-Object -Skip $MaxBackups |
        Remove-Item -Force

    return $backupPath
}

function Export-JellyfinUtilityCsv {
    <#
    .SYNOPSIS
    Writes a CSV atomically and backs up an existing destination.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$InputObject,

        [Parameter(Mandatory)]
        [string]$Path,

        [string]$LogPath,

        [ValidateRange(1, 3650)]
        [int]$MaxBackups = 100
    )

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }

    $backupPath = $null
    if (Test-Path -LiteralPath $Path) {
        $backupPath = Save-JellyfinUtilityFile -Path $Path -MaxBackups $MaxBackups
        if ($LogPath) {
            Add-JellyfinUtilityLog -LogPath $LogPath -Level INFO -Message "Backed up existing data to $backupPath"
        }
    }

    $temporaryPath = '{0}.{1}.tmp' -f $Path, [guid]::NewGuid().ToString('N')
    try {
        $InputObject |
            Export-Csv -LiteralPath $temporaryPath -NoTypeInformation -Encoding UTF8
        Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
    } catch {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
        throw
    }

    return [pscustomobject]@{
        OutputPath = (Resolve-Path -LiteralPath $Path).Path
        BackupPath = $backupPath
    }
}

function Invoke-JellyfinUtilityMain {
    <#
    .SYNOPSIS
    Adds consistent top-level try/catch/logging around a script action.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$LogPath,
        [Parameter(Mandatory)]
        [scriptblock]$Action
    )

    try {
        & $Action
        Add-JellyfinUtilityLog -LogPath $LogPath -Level INFO -Message 'Completed successfully'
    } catch {
        Add-JellyfinUtilityLog -LogPath $LogPath -Level ERROR -Message $_.Exception.Message
        throw
    }
}

function Remove-JellyfinUtilitySnapshots {
    <#
    .SYNOPSIS
    Removes snapshots older than a retention count.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SnapshotDirectory,
        [ValidateRange(1, 365)]
        [int]$MaxSnapshots = 100
    )

    if (-not (Test-Path -LiteralPath $SnapshotDirectory)) {
        New-Item -ItemType Directory -Path $SnapshotDirectory -Force | Out-Null
    }

    Get-ChildItem -LiteralPath $SnapshotDirectory -File |
        Sort-Object -Property LastWriteTime -Descending |
        Select-Object -Skip $MaxSnapshots |
        Remove-Item -Force
}

Export-ModuleMember -Function Initialize-JellyfinUtilityLog, Add-JellyfinUtilityLog, Save-JellyfinUtilityFile, Export-JellyfinUtilityCsv, Invoke-JellyfinUtilityMain, Remove-JellyfinUtilitySnapshots
