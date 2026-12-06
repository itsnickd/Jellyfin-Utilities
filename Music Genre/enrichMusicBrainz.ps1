<#
.SYNOPSIS
Adds MusicBrainz genres to artist CSV rows.

.DESCRIPTION
Uses MusicBrainz search and lookup endpoints with throttling and retry handling.
The output is a separate file when MaxArtists is used; otherwise the existing
input file is backed up and replaced atomically.

.PARAMETER InputPath
Artist CSV to read.

.PARAMETER OutputPath
Optional destination CSV. By default, it overwrites the input with a backup.

.PARAMETER DelayMilliseconds
Delay after each MusicBrainz request.

.PARAMETER MaxArtists
Optional test limit. Zero processes all artists.

.PARAMETER Contact
Application name used in the required MusicBrainz User-Agent.
#>
param(
    [string]$InputPath = (Join-Path $PSScriptRoot 'artists-genres.csv'),
    [string]$OutputPath = $null,
    [ValidateRange(100, 60000)]
    [int]$DelayMilliseconds = 1100,
    [ValidateRange(0, 100000)]
    [int]$MaxArtists = 0,
    [string]$Contact = 'Jellyfin-genre-enrichment',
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

Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Starting artist MusicBrainz enrichment"
$baseUrl = 'https://musicbrainz.org/ws/2'
$headers = @{
    'User-Agent' = '{0}/1.0 ( {1} )' -f $Contact, $Contact
    'Accept' = 'application/json'
}

if (-not (Test-Path -LiteralPath $InputPath)) {
    throw "Input CSV not found: $InputPath"
}

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    if ($MaxArtists -gt 0) {
        $directory = Split-Path -Parent $InputPath
        $name = [IO.Path]::GetFileNameWithoutExtension($InputPath)
        $extension = [IO.Path]::GetExtension($InputPath)
        $OutputPath = Join-Path $directory ("{0}-musicbrainz{1}" -f $name, $extension)
    } else {
        $OutputPath = $InputPath
    }
}

function Invoke-MusicBrainz {
    param(
        [Parameter(Mandatory)]
        [string]$Uri
    )

    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            return Invoke-RestMethod -Uri $Uri -Headers $headers -Method Get -TimeoutSec 30
        } catch {
            $statusCode = $null
            if ($null -ne $_.Exception.Response -and
                $null -ne $_.Exception.Response.StatusCode) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }

            if ($statusCode -in 429, 503 -and $attempt -lt 4) {
                Start-Sleep -Seconds (5 * $attempt)
                continue
            }

            throw
        }
    }
}

function Get-MusicBrainzGenres {
    param(
        [Parameter(Mandatory)]
        [string]$ArtistName
    )

    $searchQuery = [uri]::EscapeDataString('artist:"' + $ArtistName + '"')
    $searchUri = '{0}/artist/?query={1}&fmt=json&limit=5' -f $baseUrl, $searchQuery
    $search = Invoke-MusicBrainz -Uri $searchUri
    Start-Sleep -Milliseconds $DelayMilliseconds

    $match = $null
    if ($null -ne $search.artists) {
        $match = @($search.artists |
            Where-Object { $_.name -and $_.name.Trim() -ieq $ArtistName.Trim() } |
            Select-Object -First 1)

        if ($match.Count -eq 0) {
            $match = @($search.artists |
                Where-Object { [int]$_.score -ge 95 } |
                Select-Object -First 1)
        }
    }

    if ($null -eq $match -or $match.Count -eq 0 -or [string]::IsNullOrWhiteSpace($match[0].id)) {
        return ''
    }

    $lookupUri = '{0}/artist/{1}?inc=genres&fmt=json' -f $baseUrl, $match[0].id
    $artist = Invoke-MusicBrainz -Uri $lookupUri
    Start-Sleep -Milliseconds $DelayMilliseconds

    if ($null -eq $artist.genres) {
        return ''
    }

    $genreNames = @($artist.genres |
        Sort-Object -Property count -Descending |
        Select-Object -ExpandProperty name -Unique)

    return ($genreNames -join '; ')
}

$rows = @(Import-Csv -LiteralPath $InputPath)
$total = $rows.Count
if ($MaxArtists -gt 0) {
    $total = [math]::Min($rows.Count, $MaxArtists)
}

$outputRows = [System.Collections.Generic.List[object]]::new()

for ($index = 0; $index -lt $total; $index++) {
    $row = $rows[$index]
    $name = [string]$row.Name
    Write-Progress -Activity 'Getting MusicBrainz genres' `
        -Status "Processing $name ($($index + 1) of $total)" `
        -PercentComplete ((($index + 1) / $total) * 100)

    if ([string]::IsNullOrWhiteSpace($name)) {
        $musicBrainzGenres = ''
    } else {
        try {
            $musicBrainzGenres = Get-MusicBrainzGenres -ArtistName $name
        } catch {
            $musicBrainzGenres = ''
            Write-Warning "MusicBrainz lookup failed for '$name': $($_.Exception.Message)"
        }
    }

    $outputRows.Add([pscustomobject]@{
        Name               = $row.Name
        Genres             = $row.Genres
        MusicBrainzGenres  = $musicBrainzGenres
    })
}

$outputDirectory = Split-Path -Parent $OutputPath
if ($outputDirectory -and -not (Test-Path -LiteralPath $outputDirectory)) {
    New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
}

$temporaryPath = $null
if ($OutputPath -ieq $InputPath) {
    $exportResult = Export-JellyfinUtilityCsv -InputObject @($outputRows) -Path $OutputPath -LogPath $logPath
} else {
    $exportResult = Export-JellyfinUtilityCsv -InputObject @($outputRows) -Path $OutputPath -LogPath $logPath
}

Write-Progress -Activity 'Getting MusicBrainz genres' -Completed
Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Updated $($outputRows.Count) artists"
Write-Output ("Updated {0} artists in {1}" -f $outputRows.Count, $exportResult.OutputPath)
