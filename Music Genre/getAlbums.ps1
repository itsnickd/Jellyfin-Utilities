<#
.SYNOPSIS
Exports Jellyfin music albums and album artists to CSV.

.DESCRIPTION
Retrieves album metadata in pages and includes Jellyfin item IDs and provider
IDs. Existing output files are backed up before replacement.

.PARAMETER ServerUrl
Base URL of the Jellyfin server.

.PARAMETER OutputPath
Destination CSV file.

.PARAMETER PageSize
Number of album records requested per page.

.PARAMETER LogDirectory
Directory for timestamped log files.

.PARAMETER MaxLogFiles
Maximum number of retained logs for this script.
#>
param(
    [string]$ServerUrl = 'http://atropo:8096',
    [string]$OutputPath = (Join-Path $PSScriptRoot 'albums.csv'),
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

Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Starting album export to $OutputPath"

$apiKey = $env:JFAPI
if ([string]::IsNullOrWhiteSpace($apiKey)) {
    $apiKey = [Environment]::GetEnvironmentVariable('JFAPI', 'User')
}

if ([string]::IsNullOrWhiteSpace($apiKey)) {
    throw 'The JFAPI environment variable is not set. Set it to a Jellyfin API key and run this script again.'
}

function ConvertTo-SeparatedNames {
    param([AllowNull()][object]$Values)

    if ($null -eq $Values) {
        return ''
    }

    $names = @($Values |
        ForEach-Object {
            if ($_.PSObject.Properties.Name -contains 'Name') {
                [string]$_.Name
            } elseif ($_ -is [string]) {
                [string]$_
            }
        } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Sort-Object -Unique)

    return ($names -join '; ')
}

$baseUrl = $ServerUrl.TrimEnd('/')
$headers = @{
    'X-Emby-Token' = $apiKey
    'Authorization' = 'MediaBrowser Token="{0}"' -f $apiKey
}
$albums = [System.Collections.Generic.List[object]]::new()
$startIndex = 0
$totalRecordCount = $null

try {
    Invoke-RestMethod -Uri "$baseUrl/Items?IncludeItemTypes=MusicAlbum&Recursive=true&Limit=1" -Headers $headers -Method Get | Out-Null
} catch {
    if ($_.Exception.Response.StatusCode.value__ -eq 401) {
        throw 'Jellyfin rejected JFAPI (401 Unauthorized). Generate a valid API key and update JFAPI.'
    }

    throw "Could not authenticate to Jellyfin at $baseUrl`: $($_.Exception.Message)"
}

do {
    $uri = '{0}/Items?IncludeItemTypes=MusicAlbum&Recursive=true&Fields=Genres,Artists,AlbumArtists,ProviderIds&StartIndex={1}&Limit={2}' -f `
        $baseUrl, $startIndex, $PageSize
    $response = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get

    if ($null -eq $response -or $null -eq $response.Items) {
        throw "Jellyfin returned an unexpected response while retrieving albums from $uri"
    }

    if ($null -eq $totalRecordCount) {
        $totalRecordCount = [int]$response.TotalRecordCount
    }

    foreach ($album in $response.Items) {
        $albumArtists = ConvertTo-SeparatedNames -Values $album.AlbumArtists
        if ([string]::IsNullOrWhiteSpace($albumArtists)) {
            $albumArtists = ConvertTo-SeparatedNames -Values $album.Artists
        }

        $allArtists = ConvertTo-SeparatedNames -Values $album.Artists
        if ([string]::IsNullOrWhiteSpace($allArtists)) {
            $allArtists = $albumArtists
        }

        $genres = ConvertTo-SeparatedNames -Values $album.Genres
        $musicBrainzAlbumId = ''
        if ($null -ne $album.ProviderIds) {
            $musicBrainzAlbumId = [string]$album.ProviderIds.MusicBrainzAlbum
            if ([string]::IsNullOrWhiteSpace($musicBrainzAlbumId)) {
                $musicBrainzAlbumId = [string]$album.ProviderIds.MusicBrainzRelease
            }
        }

        $albums.Add([pscustomobject]@{
            JellyfinItemId = [string]$album.Id
            AlbumName     = $album.Name
            AlbumArtists  = $albumArtists
            Artists       = $allArtists
            AlbumGenres   = $genres
            MusicBrainzAlbumId = $musicBrainzAlbumId
        })
    }

    $itemCount = @($response.Items).Count
    $startIndex += $itemCount
} while ($startIndex -lt $totalRecordCount -and $itemCount -gt 0)

$outputDirectory = Split-Path -Parent $OutputPath
if ($outputDirectory -and -not (Test-Path -LiteralPath $outputDirectory)) {
    New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
}

$backupPath = $null
if (Test-Path -LiteralPath $OutputPath) {
    $backupPath = Save-JellyfinUtilityFile -Path $OutputPath
    Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Backed up existing data to $backupPath"
}

$sortedAlbums = @($albums | Sort-Object -Property AlbumName, AlbumArtists)
$exportResult = Export-JellyfinUtilityCsv -InputObject $sortedAlbums -Path $OutputPath -LogPath $logPath
Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Exported $($sortedAlbums.Count) albums"
Write-Output ("Exported {0} albums to {1}" -f $sortedAlbums.Count, $exportResult.OutputPath)
