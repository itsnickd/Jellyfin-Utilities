<#
.SYNOPSIS
Exports every Jellyfin music artist and its existing genres to CSV.

.DESCRIPTION
Creates a paged Jellyfin API export. Existing output files are backed up before
replacement. Progress and errors are written to a timestamped rotating log.

.PARAMETER ServerUrl
Base URL of the Jellyfin server.

.PARAMETER OutputPath
CSV file to create or replace.

.PARAMETER PageSize
Number of artists requested per Jellyfin API page.

.PARAMETER LogDirectory
Directory containing utility log files.

.PARAMETER MaxLogFiles
Maximum number of log files retained for this script.
#>
param(
    [string]$ServerUrl = 'http://atropo:8096',
    [string]$OutputPath = (Join-Path $PSScriptRoot 'artists-genres.csv'),
    [ValidateRange(1, 5000)]
    [int]$PageSize = 500,
    [string]$LogDirectory = (Join-Path $PSScriptRoot 'logs'),
    [ValidateRange(1, 365)]
    [int]$MaxLogFiles = 30
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'JellyfinUtilities.psm1') -Force
$logPath = Initialize-JellyfinUtilityLog -ScriptName $MyInvocation.MyCommand.Name -LogDirectory $LogDirectory -MaxLogFiles $MaxLogFiles

trap {
    Add-JellyfinUtilityLog -LogPath $logPath -Level ERROR -Message $_.Exception.Message
    throw
}

Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Starting artist export to $OutputPath"

$apiKey = $env:JFAPI
if ([string]::IsNullOrWhiteSpace($apiKey)) {
    $apiKey = [Environment]::GetEnvironmentVariable('JFAPI', 'User')
}

if ([string]::IsNullOrWhiteSpace($apiKey)) {
    throw 'The JFAPI environment variable is not set. Set it to a Jellyfin API key and run this script again.'
}

$baseUrl = $ServerUrl.TrimEnd('/')
$headers = @{
    'X-Emby-Token' = $apiKey
    'Authorization' = 'MediaBrowser Token="{0}"' -f $apiKey
}

try {
    Invoke-RestMethod -Uri "$baseUrl/Artists?Recursive=true&Limit=1&Fields=Genres" -Headers $headers -Method Get | Out-Null
} catch {
    if ($_.Exception.Response.StatusCode.value__ -eq 401) {
        throw 'Jellyfin rejected JFAPI (401 Unauthorized). Generate a valid API key in Jellyfin Dashboard and update JFAPI.'
    }

    throw "Could not authenticate to Jellyfin at $baseUrl`: $($_.Exception.Message)"
}

$artists = [System.Collections.Generic.List[object]]::new()
$startIndex = 0
$totalRecordCount = $null

do {
    $uri = '{0}/Artists?Fields=Genres&Recursive=true&StartIndex={1}&Limit={2}' -f `
        $baseUrl, $startIndex, $PageSize
    $response = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get

    if ($null -eq $response -or $null -eq $response.Items) {
        throw "Jellyfin returned an unexpected response while retrieving artists from $uri"
    }

    if ($null -eq $totalRecordCount) {
        $totalRecordCount = [int]$response.TotalRecordCount
    }

    foreach ($artist in $response.Items) {
        $genres = @()
        if ($null -ne $artist.Genres) {
            $genres = @($artist.Genres | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }

        $artists.Add([pscustomobject]@{
            Name   = $artist.Name
            Genres = $genres -join '; '
        })
    }

    $startIndex += @($response.Items).Count
} while ($startIndex -lt $totalRecordCount -and @($response.Items).Count -gt 0)

$outputDirectory = Split-Path -Parent $OutputPath
if ($outputDirectory -and -not (Test-Path -LiteralPath $outputDirectory)) {
    New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
}

$backupPath = $null
if (Test-Path -LiteralPath $OutputPath) {
    $backupPath = Save-JellyfinUtilityFile -Path $OutputPath
    Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Backed up existing data to $backupPath"
}

$sortedArtists = @($artists | Sort-Object -Property Name)
$exportResult = Export-JellyfinUtilityCsv -InputObject $sortedArtists -Path $OutputPath -LogPath $logPath
Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Exported $($sortedArtists.Count) artists"
Write-Output ("Exported {0} artists to {1}" -f $sortedArtists.Count, $exportResult.OutputPath)