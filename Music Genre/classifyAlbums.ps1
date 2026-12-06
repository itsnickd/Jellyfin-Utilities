<#
.SYNOPSIS
Classifies Jellyfin albums with a normalized canonical genre taxonomy.

.DESCRIPTION
Matches album releases to MusicBrainz, consolidates subgenres, and writes
classification columns. The default output is a separate classified CSV.

.PARAMETER InputPath
Raw album CSV exported by getAlbums.ps1.

.PARAMETER OutputPath
Destination classified CSV.

.PARAMETER DelayMilliseconds
Delay after each MusicBrainz request.

.PARAMETER MaxAlbums
Optional test limit. Zero processes all albums.

.PARAMETER Contact
Application name used in the required MusicBrainz User-Agent.
#>
param(
    [string]$InputPath = (Join-Path $PSScriptRoot 'albums.csv'),
    [string]$OutputPath = (Join-Path $PSScriptRoot 'albums-classified.csv'),
    [ValidateRange(100, 60000)]
    [int]$DelayMilliseconds = 1100,
    [ValidateRange(0, 100000)]
    [int]$MaxAlbums = 0,
    [string]$Contact = 'Jellyfin-album-classifier',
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

Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Starting album classification to $OutputPath"
$baseUrl = 'https://musicbrainz.org/ws/2'
$headers = @{
    'User-Agent' = '{0}/1.0 ( {1} )' -f $Contact, $Contact
    'Accept' = 'application/json'
}

if (-not (Test-Path -LiteralPath $InputPath)) {
    throw "Input CSV not found: $InputPath"
}

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = $InputPath
}

$taxonomy = [ordered]@{
    'Metal' = @('heavy metal', 'power metal', 'thrash metal', 'black metal', 'death metal', 'doom metal', 'speed metal', 'groove metal', 'symphonic metal', 'progressive metal', 'nu metal', 'metalcore', 'industrial metal', 'sludge metal', 'metal')
    'Rock' = @('rock', 'hard rock', 'soft rock', 'classic rock', 'alternative rock', 'alt. rock', 'progressive rock', 'arena rock', 'garage rock', 'psychedelic rock', 'indie rock')
    'Pop' = @('pop', 'synthpop', 'synth-pop', 'dance pop', 'teen pop', 'art pop', 'chamber pop', 'pop rock')
    'Punk' = @('punk', 'punk rock', 'post-punk', 'hardcore punk', 'new wave')
    'Electronic' = @('electronic', 'electronica', 'edm', 'house', 'techno', 'trance', 'drum and bass', 'dubstep', 'ambient', 'downtempo', 'synthwave', 'industrial')
    'Hip-Hop' = @('hip hop', 'hip-hop', 'rap', 'trap', 'conscious hip hop')
    'R&B/Soul' = @('r&b', 'rhythm and blues', 'soul', 'neo soul', 'neo-soul', 'funk')
    'Jazz' = @('jazz', 'bebop', 'smooth jazz', 'vocal jazz', 'cool jazz', 'fusion')
    'Blues' = @('blues', 'blues rock')
    'Country' = @('country', 'country rock', 'country pop', 'outlaw country', 'americana', 'bluegrass')
    'Folk' = @('folk', 'folk rock', 'acoustic', 'singer-songwriter', 'traditional')
    'Reggae' = @('reggae', 'ska', 'dancehall', 'dub')
    'Classical' = @('classical', 'opera', 'orchestral', 'symphony', 'chamber music', 'baroque', 'romantic')
    'Musical' = @('musical', 'showtunes', 'show tunes', 'cast recording', 'broadway')
    'Soundtrack' = @('soundtrack', 'film score', 'original score', 'game soundtrack')
    'World' = @('world', 'world music', 'latin', 'african', 'celtic')
}

function Invoke-MusicBrainz {
    param([Parameter(Mandatory)][string]$Uri)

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

function Get-CanonicalGenres {
    param([AllowNull()][object]$RawGenres)

    $canonical = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($rawGenre in @($RawGenres)) {
        $name = ([string]$rawGenre).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($name)) {
            continue
        }

        foreach ($category in $taxonomy.Keys) {
            foreach ($term in $taxonomy[$category]) {
                if ($name -eq $term -or $name.Contains($term)) {
                    [void]$canonical.Add($category)
                    break
                }
            }
        }
    }

    return @($canonical)
}

function Get-MusicBrainzAlbum {
    param(
        [Parameter(Mandatory)][string]$AlbumName,
        [AllowEmptyString()][string]$AlbumArtists,
        [AllowEmptyString()][string]$ExistingMbId
    )

    if (-not [string]::IsNullOrWhiteSpace($ExistingMbId)) {
        $lookupUri = '{0}/release/{1}?inc=genres+artist-credits+release-groups&fmt=json' -f `
            $baseUrl, [uri]::EscapeDataString($ExistingMbId)
        try {
            $release = Invoke-MusicBrainz -Uri $lookupUri
            Start-Sleep -Milliseconds $DelayMilliseconds
            return [pscustomobject]@{
                Release = $release
                MbId = $ExistingMbId
                Status = 'Exact'
                Score = 100
            }
        } catch {
            Start-Sleep -Milliseconds $DelayMilliseconds
        }
    }

    $parts = @('release:"' + $AlbumName.Replace('"', '') + '"')
    $firstArtist = ($AlbumArtists -split ';')[0].Trim()
    if (-not [string]::IsNullOrWhiteSpace($firstArtist)) {
        $parts += 'artist:"' + $firstArtist.Replace('"', '') + '"'
    }

    $searchUri = '{0}/release/?query={1}&fmt=json&limit=5' -f `
        $baseUrl, [uri]::EscapeDataString(($parts -join ' AND '))
    $search = Invoke-MusicBrainz -Uri $searchUri
    Start-Sleep -Milliseconds $DelayMilliseconds

    if ($null -eq $search.releases -or @($search.releases).Count -eq 0) {
        return $null
    }

    $releaseCandidate = @($search.releases |
        Sort-Object -Property score -Descending |
        Select-Object -First 1)[0]

    $score = [int]$releaseCandidate.score
    $status = if ($score -ge 95) { 'Exact' } elseif ($score -ge 80) { 'Probable' } else { 'Fallback' }

    $lookupUri = '{0}/release/{1}?inc=genres+artist-credits+release-groups&fmt=json' -f `
        $baseUrl, [uri]::EscapeDataString($releaseCandidate.id)
    $release = Invoke-MusicBrainz -Uri $lookupUri
    Start-Sleep -Milliseconds $DelayMilliseconds

    return [pscustomobject]@{
        Release = $release
        MbId = $releaseCandidate.id
        Status = $status
        Score = $score
    }
}

function Get-ReleaseGenres {
    param([AllowNull()][object]$Release)

    $rawNames = [System.Collections.Generic.List[string]]::new()

    foreach ($genre in @($Release.genres)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$genre.name)) {
            $rawNames.Add([string]$genre.name)
        }
    }

    if ($rawNames.Count -eq 0 -and
        $null -ne $Release.'release-group' -and
        $null -ne $Release.'release-group'.genres) {
        foreach ($genre in @($Release.'release-group'.genres)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$genre.name)) {
                $rawNames.Add([string]$genre.name)
            }
        }
    }

    return @($rawNames | Sort-Object -Unique)
}

$rows = @(Import-Csv -LiteralPath $InputPath)
$total = $rows.Count
if ($MaxAlbums -gt 0) {
    $total = [math]::Min($rows.Count, $MaxAlbums)
}

$outputRows = [System.Collections.Generic.List[object]]::new()
$cache = @{}

for ($index = 0; $index -lt $total; $index++) {
    $row = $rows[$index]
    $albumName = [string]$row.AlbumName
    $albumArtists = [string]$row.AlbumArtists
    $artists = [string]$row.Artists

    Write-Progress -Activity 'Classifying Jellyfin albums' `
        -Status "Processing $albumName ($($index + 1) of $total)" `
        -PercentComplete ((($index + 1) / $total) * 100)

    $musicBrainzGenres = @()
    $mbReleaseId = [string]$row.MusicBrainzAlbumId
    $matchStatus = 'Fallback'
    $matchScore = 0

    if ([string]::IsNullOrWhiteSpace($mbReleaseId)) {
        $mbReleaseId = ''
    }

    $cacheKey = ('{0}|{1}|{2}' -f $mbReleaseId, $albumName, $albumArtists).ToLowerInvariant()
    if ($cache.ContainsKey($cacheKey)) {
        $matchStatus = [string]$cache[$cacheKey].MatchStatus
        $matchScore = [int]$cache[$cacheKey].MatchScore
        $mbReleaseId = [string]$cache[$cacheKey].MbReleaseId
        $musicBrainzGenres = @($cache[$cacheKey].MusicBrainzGenres)
    } elseif (-not [string]::IsNullOrWhiteSpace($albumName)) {
        try {
            $match = Get-MusicBrainzAlbum `
                -AlbumName $albumName `
                -AlbumArtists $(if (-not [string]::IsNullOrWhiteSpace($albumArtists)) { $albumArtists } else { $artists }) `
                -ExistingMbId $mbReleaseId

            if ($null -ne $match) {
                $mbReleaseId = [string]$match.MbId
                $matchStatus = [string]$match.Status
                $matchScore = [int]$match.Score
                $musicBrainzGenres = @(Get-ReleaseGenres -Release $match.Release)
            } else {
                $matchStatus = 'Fallback'
            }
        } catch {
            $matchStatus = 'Fallback'
            Write-Warning "MusicBrainz lookup failed for '$albumName': $($_.Exception.Message)"
        }

        $cache[$cacheKey] = [pscustomobject]@{
            MatchStatus = $matchStatus
            MatchScore = $matchScore
            MbReleaseId = $mbReleaseId
            MusicBrainzGenres = $musicBrainzGenres
        }
    }

    $canonicalGenres = @()
    if (@($musicBrainzGenres).Count -gt 0) {
        $canonicalGenres = @(Get-CanonicalGenres -RawGenres $musicBrainzGenres)
    }

    if (@($canonicalGenres).Count -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$row.AlbumGenres)) {
        $jellyfinGenres = ([string]$row.AlbumGenres -split ';')
        $canonicalGenres = @(Get-CanonicalGenres -RawGenres $jellyfinGenres)
    }

    $primaryGenre = ''
    $secondaryGenres = @()
    if (@($canonicalGenres).Count -gt 0) {
        $priority = @('Musical', 'Soundtrack', 'Metal', 'Rock', 'Pop', 'Punk', 'Electronic', 'Hip-Hop', 'R&B/Soul', 'Jazz', 'Blues', 'Country', 'Folk', 'Reggae', 'Classical', 'World')
        foreach ($priorityGenre in $priority) {
            if ($canonicalGenres -contains $priorityGenre) {
                $primaryGenre = $priorityGenre
                break
            }
        }

        if ([string]::IsNullOrWhiteSpace($primaryGenre)) {
            $primaryGenre = $canonicalGenres[0]
        }

        $secondaryGenres = @($canonicalGenres | Where-Object { $_ -ne $primaryGenre } | Select-Object -First 2)
    }

    $outputRows.Add([pscustomobject]@{
        AlbumName = $row.AlbumName
        AlbumArtists = $row.AlbumArtists
        Artists = $row.Artists
        AlbumGenres = $row.AlbumGenres
        MusicBrainzAlbumId = $row.MusicBrainzAlbumId
        MBReleaseId = $mbReleaseId
        MusicBrainzGenres = ($musicBrainzGenres -join '; ')
        PrimaryGenre = $primaryGenre
        SecondaryGenres = ($secondaryGenres -join '; ')
        MatchStatus = $matchStatus
        MatchScore = $matchScore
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

Write-Progress -Activity 'Classifying Jellyfin albums' -Completed
Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Classified $($outputRows.Count) albums"
Write-Output ("Classified {0} albums and wrote {1}" -f $outputRows.Count, $exportResult.OutputPath)
