[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Validate', 'Draft', 'Publish', 'Verify', 'Plan')]
    [string]$Mode,
    [Parameter(Mandatory = $true)]
    [string]$Tag,
    [string]$AssetDirectory = 'artifacts/packages',
    [string]$RepositoryDirectory = (Split-Path $PSScriptRoot -Parent)
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$repoRoot = [IO.Path]::GetFullPath($RepositoryDirectory)
$config = Get-Content (Join-Path $repoRoot 'packaging/package.json') -Raw | ConvertFrom-Json
if ($Tag -notmatch '^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') {
    throw 'Release tags must have the form v1.2.3.'
}
$version = $Tag.Substring(1)
$sourceVersion = [regex]::Match(
    (Get-Content (Join-Path $repoRoot $config.versionSource) -Raw), $config.versionPattern
).Groups[1].Value
if ($version -ne $sourceVersion) { throw "Tag $Tag does not match source version $sourceVersion." }
if ($config.namespace -ne 'gameknight963' -or $config.community -ne 'miside-zero' -or $config.name -notmatch '^\w+$') {
    throw 'Unexpected package identity or community.'
}

# An unexpected package name must fail rather than create a new listing.
$expectedNames = @{
    InventoryFramework = 'InventoryFramework'; InventoryUI = 'InventoryUI'
    mszbhop = 'mszbhop'; Multiside = 'Multiside'; Zerocraft = 'Zerocraft'
    Voidlib2 = 'VoidLib2'; mszak47 = 'mszguns'
}
$repositoryName = ($config.website.TrimEnd('/') -split '/')[-1]
if (-not $expectedNames.ContainsKey($repositoryName) -or $config.name -cne $expectedNames[$repositoryName] -or
    $config.website -ine "https://github.com/Gameknight963/$repositoryName") {
    throw 'Package identity does not match its GitHub repository.'
}
if ($env:GITHUB_REPOSITORY -and $env:GITHUB_REPOSITORY -ine "Gameknight963/$repositoryName") {
    throw 'The running GitHub repository does not match package.json.'
}

function Invoke-Gh {
    & gh @args
    if ($LASTEXITCODE -ne 0) { throw 'GitHub CLI command failed.' }
}

function Get-LivePackage {
    try {
        return Invoke-RestMethod "https://thunderstore.io/api/experimental/package/$($config.namespace)/$($config.name)/?check=$([guid]::NewGuid().ToString('N'))"
    } catch {
        $response = $_.Exception.PSObject.Properties['Response']
        if ($response -and $response.Value -and [int]$response.Value.StatusCode -eq 404) { return $null }
        throw
    }
}

function Assert-NewVersion($Live) {
    if ($null -ne $Live -and [version]$version -le [version]$Live.latest.version_number) {
        throw "Version $version must be newer than Thunderstore version $($Live.latest.version_number)."
    }
}

if ($Mode -eq 'Validate') {
    Assert-NewVersion (Get-LivePackage)
    Write-Output "Validated $Tag for $($config.namespace)-$($config.name)."
    exit
}

$assetRoot = [IO.Path]::GetFullPath((Join-Path $repoRoot $AssetDirectory))
$zipName = "$($config.namespace)-$($config.name)-$version.zip"
$zipPath = Join-Path $assetRoot $zipName
$reportPath = Join-Path $assetRoot 'package-report.json'

if ($Mode -eq 'Publish') {
    if ([string]::IsNullOrWhiteSpace($env:TCLI_AUTH_TOKEN)) { throw 'Missing TCLI_AUTH_TOKEN secret.' }
    $release = (Invoke-Gh release view $Tag --json 'isDraft,isPrerelease,tagName') | ConvertFrom-Json
    if ($release.isDraft -or $release.isPrerelease -or $release.tagName -ne $Tag) {
        throw 'Only published stable releases can be uploaded to Thunderstore.'
    }
    New-Item -ItemType Directory -Path $assetRoot -Force | Out-Null
    # Download the exact attached assets; never rebuild in the publishing workflow.
    Invoke-Gh release download $Tag --pattern $zipName --pattern 'package-report.json' --dir $assetRoot
}

$report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
if ($report.package -ne "$($config.namespace)-$($config.name)" -or $report.version -ne $version -or $report.zip -ne $zipName) {
    throw 'Build report does not match the release.'
}
if ((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash -ne $report.sha256) {
    throw 'Release ZIP does not match the build report SHA256.'
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $entry = $zip.GetEntry('manifest.json')
    if ($null -eq $entry) { throw 'Release ZIP has no manifest.json.' }
    $reader = New-Object IO.StreamReader($entry.Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
    if ($manifest.name -ne $config.name -or $manifest.version_number -ne $version) {
        throw 'Release ZIP manifest does not match the release.'
    }
    if (@(Compare-Object @($manifest.dependencies) @($config.dependencies)).Count -gt 0) {
        throw 'Release ZIP dependencies do not match package.json.'
    }
} finally { $zip.Dispose() }

if ($Mode -eq 'Verify') {
    Write-Output "Verified $zipName and its build report."
    exit
}

$live = Get-LivePackage
Assert-NewVersion $live
if ($Mode -eq 'Draft') {
    # Check HTTP status explicitly so authentication/network failures cannot be
    # mistaken for a missing release. Never overwrite an existing draft's assets.
    try {
        $null = Invoke-RestMethod "https://api.github.com/repos/$env:GITHUB_REPOSITORY/releases/tags/$Tag" -Headers @{ Authorization = "Bearer $env:GH_TOKEN" }
        throw 'A release already exists for this tag; its assets were left untouched.'
    } catch {
        $response = $_.Exception.PSObject.Properties['Response']
        if (-not $response -or -not $response.Value -or [int]$response.Value.StatusCode -ne 404) { throw }
    }
    $assets = @($zipPath, $reportPath)
    if ($report.PSObject.Properties.Name -contains 'optionalDependencies') {
        $optionalPath = Join-Path $assetRoot 'OptionalDependencies.zip'
        if ((Get-FileHash $optionalPath -Algorithm SHA256).Hash -ne $report.optionalDependencies.sha256) {
            throw 'Optional dependencies do not match the build report.'
        }
        $assets += $optionalPath
    }
    $notesPath = Join-Path $assetRoot 'release-notes.md'
    [IO.File]::WriteAllText($notesPath, '')
    Invoke-Gh release create $Tag @assets --verify-tag --draft --title $Tag --notes-file $notesPath
    exit
}

# Preserve existing community categories; use sensible categories for first uploads.
$categories = @('mods')
if ($config.name -eq 'VoidLib2') { $categories += 'libraries' }
if ($null -ne $live) {
    $listing = @($live.community_listings | Where-Object { $_.community -eq $config.community })
    if ($listing.Count -gt 0) {
        $available = Invoke-RestMethod "https://thunderstore.io/api/experimental/community/$($config.community)/category/"
        $categories = @($available.results | Where-Object { $_.name -in $listing[0].categories } | ForEach-Object { $_.slug })
    }
}
function ConvertTo-TomlString([string]$Value) { return ConvertTo-Json -InputObject $Value -Compress }
$toml = @(
    '[config]', 'schemaVersion = "0.0.1"', '[package]',
    "namespace = $(ConvertTo-TomlString $config.namespace)",
    "name = $(ConvertTo-TomlString $config.name)",
    "versionNumber = $(ConvertTo-TomlString $version)",
    "description = $(ConvertTo-TomlString $manifest.description)",
    "websiteUrl = $(ConvertTo-TomlString $manifest.website_url)",
    'containsNsfwContent = false', '[package.dependencies]'
)
foreach ($dependency in $manifest.dependencies) {
    $separator = $dependency.LastIndexOf('-')
    $toml += "$(ConvertTo-TomlString $dependency.Substring(0, $separator)) = $(ConvertTo-TomlString $dependency.Substring($separator + 1))"
}
$toml += @('[publish]', 'repository = "https://thunderstore.io"',
    "communities = [$(ConvertTo-TomlString $config.community)]", '[publish.categories]',
    "$(ConvertTo-TomlString $config.community) = [$((@($categories | ForEach-Object { ConvertTo-TomlString $_ })) -join ', ')]")
$tomlPath = Join-Path $assetRoot 'thunderstore.toml'
[IO.File]::WriteAllLines($tomlPath, $toml, (New-Object Text.UTF8Encoding $false))
if ($Mode -eq 'Plan') {
    Write-Output "DRY RUN: $zipPath -> https://thunderstore.io / $($config.community) / $($config.namespace)-$($config.name) $version"
    Write-Output "Generated $tomlPath. No token was read and no upload was attempted."
    exit
}
# Require every declared dependency to exist before making any upload request.
foreach ($dependency in $manifest.dependencies) {
    $parts = $dependency -split '-'
    $null = Invoke-RestMethod "https://thunderstore.io/api/experimental/package/$($parts[0])/$($parts[1])/$($parts[2])/"
}
& tcli publish --file $zipPath --config-path $tomlPath
if ($LASTEXITCODE -ne 0) { throw 'Thunderstore upload failed.' }
