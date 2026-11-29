$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
$repo = Split-Path $PSScriptRoot -Parent
$config = Get-Content (Join-Path $PSScriptRoot 'package.json') -Raw | ConvertFrom-Json
$version = [regex]::Match((Get-Content (Join-Path $repo $config.versionSource) -Raw), $config.versionPattern).Groups[1].Value
$tag = 'v' + $version
$zipName = $config.namespace + '-' + $config.name + '-' + $version + '.zip'
$assetRoot = Join-Path $repo 'artifacts/release-workflow-test'
New-Item -ItemType Directory -Path $assetRoot -Force | Out-Null
Copy-Item "$repo/artifacts/packages/*" -Destination $assetRoot
$env:GH_TOKEN = 'test-placeholder'
$env:TCLI_AUTH_TOKEN = 'test-placeholder'
$env:GITHUB_REPOSITORY = 'Gameknight963/' + ($config.website -split '/')[-1]
$global:liveVersion = '0.0.0'
$global:published = $false
$global:downloaded = $false
$global:prerelease = $false
$global:networkFailure = $false
function global:Invoke-RestMethod {
 param($Uri, $Headers)
 if ($global:networkFailure) { throw 'Simulated network failure' }
 if ($Uri -like '*api.github.com*') {
   $response = New-Object System.Net.Http.HttpResponseMessage ([Net.HttpStatusCode]::NotFound)
   # Match the Windows PowerShell WebException.Response shape used by the script.
   $exception = New-Object System.Exception 'Not found'
   Add-Member -InputObject $exception -NotePropertyName Response -NotePropertyValue $response
   throw $exception
 }
 if ($Uri -like '*category/*') { return @{results=@(@{name='Mods';slug='mods'})} }
 if ($null -eq $global:liveVersion) { return $null }
 return @{latest=@{version_number=$global:liveVersion};community_listings=@(@{community='miside-zero';categories=@('Mods')})}
}
function global:gh {
 $global:LASTEXITCODE = 0
 if ($args[0] -eq 'release' -and $args[1] -eq 'view') {
  if ($args.Count -ne 5 -or $args[4] -is [array] -or $args[4] -ne 'isDraft,isPrerelease,tagName') {
   throw 'Release view JSON fields must be one quoted CLI argument'
  }
  return (@{isDraft=$false;isPrerelease=$global:prerelease;tagName=$tag} | ConvertTo-Json)
 }
 if ($args[1] -eq 'download') { $global:downloaded = $true; return }
 if ($args[1] -eq 'create') { $global:drafted = $true; return }
 throw 'Unexpected gh invocation'
}
function global:tcli {
 $global:LASTEXITCODE = 0
 if ($args[0] -ne 'publish') { throw 'Unexpected tcli invocation' }
 $expected = (Get-FileHash (Join-Path "$repo/artifacts/packages" $zipName)).Hash
 if ((Get-FileHash $args[2]).Hash -ne $expected) { throw 'Not the original ZIP' }
 $global:published = $true
}
function Expect-Failure($Label, [scriptblock]$Action, $Pattern) {
 try { & $Action } catch {
  if ($_.Exception.Message -notmatch $Pattern) { throw }
  Write-Output "PASS: $Label"
  return
 }
 throw "Expected failure: $Label"
}
$releaseScript = Join-Path $repo 'packaging/release.ps1'
$assetArg = 'artifacts/release-workflow-test'
& $releaseScript -Mode Validate -Tag $tag
$global:liveVersion = $null
& $releaseScript -Mode Validate -Tag $tag
$global:liveVersion = $version
Expect-Failure 'unchanged version' { & $releaseScript -Mode Validate -Tag $tag } 'must be newer'
$global:liveVersion = '99999.0.0'
Expect-Failure 'older version' { & $releaseScript -Mode Validate -Tag $tag } 'must be newer'
Expect-Failure 'tag mismatch' { & $releaseScript -Mode Validate -Tag v99998.0.0 } 'does not match'
Expect-Failure 'invalid tag' { & $releaseScript -Mode Validate -Tag nope } 'form v1.2.3'
$global:networkFailure = $true
Expect-Failure 'network failure stops release' { & $releaseScript -Mode Validate -Tag $tag } 'network failure'
$global:networkFailure = $false
$global:liveVersion = '0.0.0'
& $releaseScript -Mode Publish -Tag $tag -AssetDirectory $assetArg
if (-not $global:downloaded -or -not $global:published) { throw 'Publish flow did not complete' }
Write-Output 'PASS: downloaded release ZIP passed unchanged to tcli'
$global:prerelease = $true
Expect-Failure 'prerelease rejected' { & $releaseScript -Mode Publish -Tag $tag -AssetDirectory $assetArg } 'stable releases'
$global:prerelease = $false
$reportPath = Join-Path $assetRoot 'package-report.json'
$report = Get-Content $reportPath -Raw | ConvertFrom-Json
$report.sha256 = '0000'
$report | ConvertTo-Json -Depth 10 | Set-Content $reportPath
Expect-Failure 'tampered ZIP/report rejected' { & $releaseScript -Mode Verify -Tag $tag -AssetDirectory $assetArg } 'SHA256'
Copy-Item "$repo/artifacts/packages/package-report.json" -Destination $reportPath -Force
$global:drafted = $false
& $releaseScript -Mode Draft -Tag $tag -AssetDirectory $assetArg
if (-not $global:drafted) { throw 'Draft flow did not complete' }
Write-Output 'PASS: draft creation with verified assets'

$global:published = $false
& $releaseScript -Mode Plan -Tag $tag -AssetDirectory $assetArg
if ($global:published) { throw 'Dry run attempted an upload' }
Write-Output 'PASS: dry run never calls tcli'
$env:TCLI_AUTH_TOKEN = $null
Expect-Failure 'missing token rejected' { & $releaseScript -Mode Publish -Tag $tag -AssetDirectory $assetArg } 'Missing TCLI_AUTH_TOKEN'
$env:GH_TOKEN = $null
