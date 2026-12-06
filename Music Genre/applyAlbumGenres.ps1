<#
.SYNOPSIS
Applies classified primary and secondary genres to Jellyfin albums and songs.

.DESCRIPTION
Defaults to a dry run. -Apply replaces genres on the selected albums and all
Audio children. A timestamped CSV/JSON backup snapshot is created before writes.

.PARAMETER ServerUrl
Base URL of the Jellyfin server.

.PARAMETER InputPath
Classified album CSV containing PrimaryGenre and SecondaryGenres.

.PARAMETER Apply
Write the replacements. Without this switch, no Jellyfin data changes.

.PARAMETER PageSize
Number of records requested per Jellyfin API page.

.PARAMETER DelayMilliseconds
Optional delay after each song update.

.PARAMETER MaxAlbums
Optional test limit. Zero processes all rows.

.PARAMETER SnapshotDirectory
Directory for pre-update album and song JSON snapshots.

.PARAMETER MaxSnapshots
Maximum number of total snapshot files retained.
#>
param(
    [string]$ServerUrl = 'http://atropo:8096',
    [string]$InputPath = (Join-Path $PSScriptRoot 'albums.csv'),
    [switch]$Apply,
    [ValidateRange(1, 5000)]
    [int]$PageSize = 500,
    [ValidateRange(0, 10000)]
    [int]$DelayMilliseconds = 50,
    [ValidateRange(0, 100000)]
    [int]$MaxAlbums = 0,
    [string]$LogDirectory = (Join-Path $PSScriptRoot 'logs'),
    [ValidateRange(1, 365)]
    [int]$MaxLogFiles = 30,
    [string]$SnapshotDirectory = (Join-Path $PSScriptRoot 'backups\jellyfin-pre-apply'),
    [ValidateRange(1, 365)]
    [int]$MaxSnapshots = 100
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'JellyfinUtilities.psm1') -Force
$logPath = Initialize-JellyfinUtilityLog -ScriptName $MyInvocation.MyCommand.Name -LogDirectory $LogDirectory -MaxLogFiles $MaxLogFiles

trap {
    Add-JellyfinUtilityLog -LogPath $logPath -Level ERROR -Message $_.Exception.Message
    throw
}

Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message $(if ($Apply) { 'Starting APPLY run' } else { 'Starting DRY-RUN' })

$apiKey = $env:JFAPI
if ([string]::IsNullOrWhiteSpace($apiKey)) {
    $apiKey = [Environment]::GetEnvironmentVariable('JFAPI', 'User')
}

if ([string]::IsNullOrWhiteSpace($apiKey)) {
    throw 'The JFAPI environment variable is not set. Set it to a Jellyfin API key and run this script again.'
}

if (-not (Test-Path -LiteralPath $InputPath)) {
    throw "Input CSV not found: $InputPath"
}

$requiredColumns = @('AlbumName', 'PrimaryGenre')
$rows = @(Import-Csv -LiteralPath $InputPath)
if ($rows.Count -eq 0) {
    throw "Input CSV contains no album rows: $InputPath"
}

if ($Apply) {
    $classifiedBackup = Save-JellyfinUtilityFile -Path $InputPath
    Add-JellyfinUtilityLog -LogPath $logPath -Level INFO -Message "Backed up classified input to $classifiedBackup"
    if (-not (Test-Path -LiteralPath $SnapshotDirectory)) {
        New-Item -ItemType Directory -Path $SnapshotDirectory -Force | Out-Null
    }
    Remove-JellyfinUtilitySnapshots -SnapshotDirectory $SnapshotDirectory -MaxSnapshots $MaxSnapshots
}

$availableColumns = @($rows[0].PSObject.Properties.Name)
$missingColumns = @($requiredColumns | Where-Object { $_ -notin $availableColumns })
if ($missingColumns.Count -gt 0) {
    throw "Input CSV is missing required columns: $($missingColumns -join ', '). Run classifyAlbums.ps1 first."
}

$baseUrl = $ServerUrl.TrimEnd('/')
$headers = @{
    'X-Emby-Token' = $apiKey
    'Authorization' = 'MediaBrowser Token="{0}"' -f $apiKey
}

try {
    Invoke-RestMethod -Uri "$baseUrl/Items?IncludeItemTypes=MusicAlbum&Recursive=true&Limit=1" -Headers $headers -Method Get | Out-Null
} catch {
    if ($_.Exception.Response.StatusCode.value__ -eq 401) {
        throw 'Jellyfin rejected JFAPI (401 Unauthorized). Generate a valid API key and update JFAPI.'
    }

    throw "Could not authenticate to Jellyfin at $baseUrl`: $($_.Exception.Message)"
}

function Get-SeparatedGenres {
    param([AllowNull()][object]$Primary, [AllowNull()][object]$Secondary)

    $genres = [System.Collections.Generic.List[string]]::new()

    foreach ($value in @($Primary, $Secondary)) {
        foreach ($genre in ([string]$value -split ';')) {
            $genre = $genre.Trim()
            if (-not [string]::IsNullOrWhiteSpace($genre) -and
                -not $genres.Contains($genre)) {
                $genres.Add($genre)
            }
        }
    }

    return @($genres)
}

function Get-AlbumsByName {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][hashtable]$RequestHeaders,
        [Parameter(Mandatory)][int]$Limit
    )

    $albumsByName = @{}
    $startIndex = 0
    $totalRecordCount = $null

    do {
        $uri = '{0}/Items?IncludeItemTypes=MusicAlbum&Recursive=true&Fields=Genres,Artists,AlbumArtists&StartIndex={1}&Limit={2}' -f `
            $Url, $startIndex, $Limit
        $response = Invoke-RestMethod -Uri $uri -Headers $RequestHeaders -Method Get

        if ($null -eq $totalRecordCount) {
            $totalRecordCount = [int]$response.TotalRecordCount
        }

        foreach ($album in @($response.Items)) {
            $key = ([string]$album.Name).Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($key)) {
                continue
            }

            if (-not $albumsByName.ContainsKey($key)) {
                $albumsByName[$key] = [System.Collections.Generic.List[object]]::new()
            }

            $albumsByName[$key].Add($album)
        }

        $itemCount = @($response.Items).Count
        $startIndex += $itemCount
    } while ($startIndex -lt $totalRecordCount -and $itemCount -gt 0)

    return $albumsByName
}

function Get-AlbumArtistNames {
    param([AllowNull()][object]$Album)

    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($value in @($Album.AlbumArtists, $Album.Artists)) {
        foreach ($item in @($value)) {
            $name = ''
            if ($null -ne $item -and $item.PSObject.Properties.Name -contains 'Name') {
                $name = [string]$item.Name
            } elseif ($item -is [string]) {
                $name = [string]$item
            }

            if (-not [string]::IsNullOrWhiteSpace($name) -and -not $names.Contains($name)) {
                $names.Add($name)
            }
        }
    }

    return @($names)
}

$albumsByName = Get-AlbumsByName -Url $baseUrl -RequestHeaders $headers -Limit $PageSize
$total = $rows.Count
if ($MaxAlbums -gt 0) {
    $total = [math]::Min($rows.Count, $MaxAlbums)
}

$albumUpdates = 0
$songUpdates = 0
$skippedRows = 0
$missingAlbums = 0

for ($index = 0; $index -lt $total; $index++) {
    $row = $rows[$index]
    $albumName = [string]$row.AlbumName
    $primaryGenre = [string]$row.PrimaryGenre
    $secondaryGenre = [string]$row.SecondaryGenres
    $genres = @(Get-SeparatedGenres -Primary $primaryGenre -Secondary $secondaryGenre)

    Write-Progress -Activity 'Applying classified genres to Jellyfin' `
        -Status "Processing $albumName ($($index + 1) of $total)" `
        -PercentComplete ((($index + 1) / $total) * 100)

    if ([string]::IsNullOrWhiteSpace($albumName) -or $genres.Count -eq 0) {
        $skippedRows++
        continue
    }

    $album = $null
    $itemIdColumn = @('JellyfinItemId', 'AlbumId') |
        Where-Object { $_ -in $availableColumns } |
        Select-Object -First 1

    if (-not [string]::IsNullOrWhiteSpace($itemIdColumn) -and
        -not [string]::IsNullOrWhiteSpace([string]$row.$itemIdColumn)) {
        try {
            $album = Invoke-RestMethod -Uri "$baseUrl/Items/$([uri]::EscapeDataString([string]$row.$itemIdColumn))" `
                -Headers $headers -Method Get
        } catch {
            $album = $null
        }
    }

    if ($null -eq $album) {
        $nameKey = $albumName.Trim().ToLowerInvariant()
        $candidates = @()
        if ($albumsByName.ContainsKey($nameKey)) {
            $candidates = @($albumsByName[$nameKey])
        }

        $preferredArtists = @()
        foreach ($column in @('AlbumArtists', 'Artists')) {
            if ($column -in $availableColumns -and -not [string]::IsNullOrWhiteSpace([string]$row.$column)) {
                $preferredArtists = @([string]$row.$column -split ';')
                break
            }
        }

        foreach ($candidate in $candidates) {
            $candidateArtists = @(Get-AlbumArtistNames -Album $candidate)
            $artistMatch = $false
            foreach ($preferredArtist in $preferredArtists) {
                if ($candidateArtists -contains $preferredArtist.Trim()) {
                    $artistMatch = $true
                    break
                }
            }

            if ($candidates.Count -eq 1 -or $artistMatch) {
                $album = $candidate
                break
            }
        }
    }

    if ($null -eq $album) {
        $missingAlbums++
        Write-Warning "Could not find Jellyfin album '$albumName'"
        continue
    }

    $albumId = [string]$album.Id
    $genreText = $genres -join '; '

    if (-not $Apply) {
        Write-Host "[Dry Run] Album '$albumName' -> $genreText"
    } else {
        $albumDto = Invoke-RestMethod -Uri "$baseUrl/Items/$([uri]::EscapeDataString($albumId))" `
            -Headers $headers -Method Get
        $snapshotStamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $snapshotPath = Join-Path $SnapshotDirectory ("album-$albumId-$snapshotStamp.json")
        $albumDto | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $snapshotPath -Encoding UTF8
        $albumDto.Genres = @($genres)

        Invoke-RestMethod -Uri "$baseUrl/Items/$([uri]::EscapeDataString($albumId))" `
            -Headers $headers -Method Post `
            -ContentType 'application/json' `
            -Body ($albumDto | ConvertTo-Json -Depth 20) | Out-Null
        $albumUpdates++
    }

    $trackStartIndex = 0
    $trackTotal = $null
    do {
        $trackUri = '{0}/Items?ParentId={1}&IncludeItemTypes=Audio&Recursive=true&Fields=Genres&StartIndex={2}&Limit={3}' -f `
            $baseUrl, [uri]::EscapeDataString($albumId), $trackStartIndex, $PageSize
        $trackResponse = Invoke-RestMethod -Uri $trackUri -Headers $headers -Method Get

        if ($null -eq $trackTotal) {
            $trackTotal = [int]$trackResponse.TotalRecordCount
        }

        foreach ($track in @($trackResponse.Items)) {
            if (-not $Apply) {
                continue
            }

            $trackDto = Invoke-RestMethod -Uri "$baseUrl/Items/$([uri]::EscapeDataString([string]$track.Id))" `
                -Headers $headers -Method Get
            $trackSnapshotPath = Join-Path $SnapshotDirectory ("song-$([string]$track.Id)-$snapshotStamp.json")
            $trackDto | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $trackSnapshotPath -Encoding UTF8
            $trackDto.Genres = @($genres)

            Invoke-RestMethod -Uri "$baseUrl/Items/$([uri]::EscapeDataString([string]$track.Id))" `
                -Headers $headers -Method Post `
                -ContentType 'application/json' `
                -Body ($trackDto | ConvertTo-Json -Depth 20) | Out-Null
            $songUpdates++

            if ($DelayMilliseconds -gt 0) {
                Start-Sleep -Milliseconds $DelayMilliseconds
            }
        }

        $trackItemCount = @($trackResponse.Items).Count
        $trackStartIndex += $trackItemCount
    } while ($trackStartIndex -lt $trackTotal -and $trackItemCount -gt 0)

    if ($DelayMilliseconds -gt 0) {
        Start-Sleep -Milliseconds $DelayMilliseconds
    }
}

Write-Progress -Activity 'Applying classified genres to Jellyfin' -Completed

if ($Apply) {
    Write-Output "Updated $albumUpdates albums and $songUpdates songs. Skipped $skippedRows rows; missed $missingAlbums albums."
} else {
    Write-Output "Dry run complete. Planned updates: $($total - $skippedRows - $missingAlbums) albums and their songs. Use -Apply to write changes."
}
