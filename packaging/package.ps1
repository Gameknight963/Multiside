[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$OutputDirectory = 'artifacts/packages'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$repoPrefix = $repoRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
$config = Get-Content -LiteralPath (Join-Path $repoRoot 'packaging/package.json') -Raw | ConvertFrom-Json
$extras = @()
$nativeFiles = @()
if ($config.PSObject.Properties.Name -contains 'extras') { $extras = @($config.extras) }
if ($config.PSObject.Properties.Name -contains 'nativeFiles') { $nativeFiles = @($config.nativeFiles) }

function Get-RepoPath([string]$RelativePath) {
    $resolved = [IO.Path]::GetFullPath((Join-Path $repoRoot $RelativePath))
    if (-not $resolved.StartsWith($repoPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path must stay inside this checkout: $RelativePath"
    }
    return $resolved
}

$sourceVersion = [regex]::Match(
    (Get-Content -LiteralPath (Get-RepoPath $config.versionSource) -Raw),
    $config.versionPattern
).Groups[1].Value
if ($sourceVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Cannot determine the source version.' }
if ([string]::IsNullOrWhiteSpace($Version)) { $Version = $sourceVersion }
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Package version must be three numeric components.' }
if ($Version -ne $sourceVersion) { throw "Requested version $Version does not match source version $sourceVersion." }
if ($config.name -notmatch '^\w+$' -or $config.namespace -ne 'gameknight963' -or $config.community -ne 'miside-zero') {
    throw 'Unexpected package identity or community.'
}
if ($config.description.Length -gt 250) { throw 'Description exceeds 250 characters.' }
foreach ($dependency in $config.dependencies) {
    if ($dependency -notmatch '^\w+-\w+-\d+\.\d+\.\d+$') { throw "Invalid dependency: $dependency" }
}

Push-Location $repoRoot
try {
    foreach ($project in $config.projects) {
        & dotnet build (Get-RepoPath $project) -c Release --nologo --ignore-failed-sources -p:DeployOnBuild=false -p:NuGetAudit=false
        if ($LASTEXITCODE -ne 0) { throw "Build failed: $project" }
    }
} finally { Pop-Location }

$outputRoot = Get-RepoPath $OutputDirectory
New-Item -ItemType Directory -Path $outputRoot -Force | Out-Null
$stage = Join-Path $outputRoot ('.stage-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
$entries = @{}

function Add-PackageFile([string]$Source, [string]$Destination) {
    $destinationName = $Destination.Replace('\', '/')
    if ($destinationName.StartsWith('/') -or $destinationName.Contains(':') -or $destinationName.Split('/') -contains '..') {
        throw "Unsafe ZIP path: $Destination"
    }
    if ($entries.ContainsKey($destinationName)) { throw "Duplicate ZIP entry: $Destination" }
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "Missing package file: $Source" }
    $target = Join-Path $stage $destinationName
    New-Item -ItemType Directory -Path ([IO.Path]::GetDirectoryName($target)) -Force | Out-Null
    Copy-Item -LiteralPath $Source -Destination $target
    $entries[$destinationName] = $target
}

function Add-Mappings($Mappings) {
    foreach ($mapping in $Mappings) {
        $source = Get-RepoPath $mapping.source
        if (Test-Path -LiteralPath $source -PathType Container) {
            $files = @(Get-ChildItem -LiteralPath $source -Recurse -File)
            if ($files.Count -eq 0) { throw "Empty resource directory: $source" }
            foreach ($file in $files) {
                if ($mapping.PSObject.Properties.Name -contains 'extensions' -and $file.Extension -notin $mapping.extensions) {
                    throw "Unexpected resource file: $($file.FullName)"
                }
                $relative = $file.FullName.Substring($source.TrimEnd('\', '/').Length + 1)
                Add-PackageFile $file.FullName ($mapping.destination.TrimEnd('/') + '/' + $relative)
            }
        } else {
            Add-PackageFile $source $mapping.destination
        }
    }
}

function Assert-Payload {
    foreach ($entry in @($entries.Keys)) {
        if ($entry -match '(^|/)(Assembly-CSharp[^/]*|MelonLoader|UnityEngine[^/]*|Unity\.[^/]*|Il2Cpp[^/]*)\.dll$') {
            throw "Game or loader DLL must not be distributed: $entry"
        }
        if ($entry.EndsWith('.dll') -and $entry -notin $nativeFiles) {
            $assembly = [Reflection.Assembly]::ReflectionOnlyLoad([IO.File]::ReadAllBytes($entries[$entry]))
            if (@($assembly.GetReferencedAssemblies() | Where-Object { $_.Name.StartsWith('Il2Cpp') -or ($_.Name -eq 'System.Runtime' -and $_.Version.Major -ge 6) }).Count) {
                throw "IL2CPP or modern .NET dependency in Mono package: $entry"
            }
        }
    }
}

function Write-PackageZip([string]$Path) {
    # Create explicit slash-separated entries; do not rely on Windows ZIP path conventions.
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path }
    $archive = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($entry in ($entries.Keys | Sort-Object)) {
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $archive, $entries[$entry], $entry, [IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
        }
    } finally { $archive.Dispose() }
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $names = @($archive.Entries | ForEach-Object { $_.FullName })
        if ($names.Count -ne $entries.Count -or @(Compare-Object $names @($entries.Keys)).Count) {
            throw 'ZIP verification failed: entries do not match the staging list.'
        }
    } finally { $archive.Dispose() }
}

function Get-Inventory {
    return @($entries.Keys | Sort-Object | ForEach-Object {
        [ordered]@{ path = $_; bytes = (Get-Item -LiteralPath $entries[$_]).Length; sha256 = (Get-FileHash -LiteralPath $entries[$_] -Algorithm SHA256).Hash.ToLowerInvariant() }
    })
}

try {
    Add-Mappings $config.files
    Assert-Payload
    Add-PackageFile (Get-RepoPath $config.readme) 'README.md'
    Add-PackageFile (Get-RepoPath 'packaging/icon.png') 'icon.png'
    $png = [IO.File]::ReadAllBytes($entries['icon.png'])
    if ($png.Length -lt 24 -or [BitConverter]::ToString($png[0..7]) -ne '89-50-4E-47-0D-0A-1A-0A') { throw 'Icon is not a PNG.' }
    if ([Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($png, 16)) -ne 256 -or [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($png, 20)) -ne 256) {
        throw 'Icon must be 256 by 256 pixels.'
    }
    $manifest = [ordered]@{
        name = $config.name; version_number = $Version; website_url = $config.website;
        description = $config.description; dependencies = @($config.dependencies)
    }
    $manifestPath = Join-Path $stage 'manifest.json'
    [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    $entries['manifest.json'] = $manifestPath
    $zipPath = Join-Path $outputRoot ($config.namespace + '-' + $config.name + '-' + $Version + '.zip')
    Write-PackageZip $zipPath
    $report = [ordered]@{
        package = $config.namespace + '-' + $config.name; version = $Version;
        community = $config.community;
        dependencies = @($config.dependencies);
        zip = [IO.Path]::GetFileName($zipPath); sha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant();
        files = @(Get-Inventory)
    }
    if ($extras.Count -gt 0) {
        # Keep optional GitHub downloads separate from the Thunderstore core package.
        $entries = @{}
        Add-Mappings $extras
        Assert-Payload
        $extrasPath = Join-Path $outputRoot 'OptionalDependencies.zip'
        Write-PackageZip $extrasPath
        $report['optionalDependencies'] = [ordered]@{ zip = 'OptionalDependencies.zip'; sha256 = (Get-FileHash -LiteralPath $extrasPath).Hash.ToLowerInvariant(); files = @(Get-Inventory) }
    }
    $reportPath = Join-Path $outputRoot 'package-report.json'
    [IO.File]::WriteAllText($reportPath, ($report | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding $false))
    Write-Output "Created $zipPath"
    Write-Output "Validated $($report.files.Count) files. Report: $reportPath"
    if ($env:GITHUB_STEP_SUMMARY) {
        @("### $($report.package) $Version", '', "SHA256: $($report.sha256)", '', 'Dependencies:', ($config.dependencies | ForEach-Object { "- $_" }), '', 'Files:', ($report.files | ForEach-Object { "- $($_.path) ($($_.bytes) bytes)" })) | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
    }
} finally {
    $resolvedStage = [IO.Path]::GetFullPath($stage)
    if (-not $resolvedStage.StartsWith($outputRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe staging cleanup path.' }
    Remove-Item -LiteralPath $resolvedStage -Recurse -Force
}
