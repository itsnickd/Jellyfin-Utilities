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
        Write-Error $Message
    } elseif ($Level -eq 'WARNING') {
        Write-Warning $Message
    } else {
        Write-Verbose $Message
    }
}

function Backup-JellyfinUtilityFile {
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

Export-ModuleMember -Function Initialize-JellyfinUtilityLog, Add-JellyfinUtilityLog, Backup-JellyfinUtilityFile
