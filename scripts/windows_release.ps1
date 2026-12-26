param([switch]$Publish, [switch]$Verify)
$ErrorActionPreference = 'Stop'
$tag = $env:GITHUB_REF_NAME
$repo = $env:GITHUB_REPOSITORY
$sha = $env:GITHUB_SHA
$gh = 'C:\Program Files\GitHub CLI\gh.exe'
function Get-ReleaseData([string]$endpoint) {
    $data = & $gh api "repos/$repo/$endpoint"
    if ($LASTEXITCODE) { throw "Cannot read $endpoint" }
    return ($data | ConvertFrom-Json)
}

if ($env:GITHUB_EVENT_NAME -ne 'push' -or $env:GITHUB_REF -cne "refs/tags/$tag" -or
    $tag -cnotmatch '^v(\d+\.\d+\.\d+)\+([1-9]\d*)$') { throw 'Expected a version tag push' }
$version = $Matches[1]
$build = [int]$Matches[2]
if ((Get-Content pubspec.yaml) -notcontains "version: $version+$build") { throw 'Version mismatch' }
function Assert-ReleaseHead {
    if (!$sha -or (git rev-parse HEAD) -ne $sha -or
        (Get-ReleaseData 'commits/main').sha -ne $sha -or
        (Get-ReleaseData "commits/$tag").sha -ne $sha) { throw 'Release must match main and tag' }
}
Assert-ReleaseHead
$latest = Get-ReleaseData 'releases/latest'
$previous = $latest.tag_name
$name = "PageClock-$tag.apk"
$folder = Join-Path $env:RUNNER_TEMP "pc-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
$apk = Join-Path $folder $name
if ($Verify) {
    for ($i=0; $i -lt 12 -and $latest.tag_name -ne $tag; $i++) {
        Start-Sleep -Seconds 5
        $latest = Get-ReleaseData 'releases/latest'
    }
    if ($latest.tag_name -ne $tag -or $latest.draft -or $latest.prerelease) { throw 'Updater cannot see stable release' }
    $check = New-Item -ItemType Directory -Path "$folder\published"
    & $gh release download $tag -R $repo -D $check.FullName -p $name -p "$name.sha256"
    if ($LASTEXITCODE) { throw 'Missing assets' }
    $digest = (Get-FileHash $apk).Hash.ToLowerInvariant()
    if ((Get-FileHash "$check\$name").Hash -ne $digest -or
        (Get-Content "$check\$name.sha256" -Raw).Trim() -cne "$digest  $name") { throw 'Published assets differ' }
    Assert-ReleaseHead
    Write-Output "Verified $name $digest"
    exit 0
}
if ($previous -cnotmatch '^v(\d+\.\d+\.\d+)\+(\d+)$' -or
    [version]$version -lt [version]$Matches[1] -or $build -le [int]$Matches[2]) { throw 'Release must advance' }
if (!$Publish) {
    New-Item -ItemType Directory -Path $folder | Out-Null
    & $gh release download $previous -R $repo -D $folder -p '*.apk*'
    if ($LASTEXITCODE) { throw 'Cannot fetch previous release' }
    exit 0
}
$old = "$folder\PageClock-$previous.apk"
$hash = (Get-FileHash $old).Hash.ToLowerInvariant()
if ((Get-Content "$old.sha256" -Raw).Trim() -cne "$hash  PageClock-$previous.apk") { throw 'Previous checksum mismatch' }
$tools = "$env:LOCALAPPDATA\Android\Sdk\build-tools\35.0.0"
$candidate = 'build\app\outputs\flutter-apk\app-release.apk'
$env:JAVA_HOME = 'C:\Program Files\Java\jdk-17'
$previousSigners = $null
foreach ($file in @($old,$candidate)) {
    $report = & "$tools\apksigner.bat" verify --print-certs $file
    if ($LASTEXITCODE) { throw 'APK signature invalid' }
    $signers = ($report | Where-Object { $_ -match '^Signer #\d+ certificate SHA-256 digest: [a-fA-F0-9]{64}$' } | Sort-Object) -join ','
    if (!$signers -or ($previousSigners -and $previousSigners -ne $signers)) { throw 'Signing continuity failed' }
    $previousSigners = $signers
    $info = & "$tools\aapt.exe" dump badging $file
    if ($LASTEXITCODE -or $info[0] -notmatch "^package: name='com.example.pageclock' versionCode='(\d+)' versionName='([^']+)'") { throw 'Unexpected application ID' }
    $expected = if ($file -eq $old) { $previous } else { $tag }
    if ("v$($Matches[2])+$($Matches[1])" -ne $expected) { throw 'APK version mismatch' }
}
Copy-Item $candidate $apk
$digest = (Get-FileHash $apk).Hash.ToLowerInvariant()
Set-Content "$apk.sha256" "$digest  $name" -Encoding ascii -NoNewline
Assert-ReleaseHead
& $gh release create $tag $apk "$apk.sha256" -R $repo --verify-tag --latest --title "PageClock $tag" --generate-notes
if ($LASTEXITCODE) { throw 'Release creation failed' }
