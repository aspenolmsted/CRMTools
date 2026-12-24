#Requires -Version 5.1
<#
.SYNOPSIS
    Builds a Joomla extension zip and stamps its SHA-256 into the
    *-update.xml manifest so the Joomla update server can verify downloads.

.DESCRIPTION
    Stages the contents of -SourceDir into a temp folder, compresses it with
    forward-slash entry names (Compress-Archive emits backslashes, which some
    unzip implementations mishandle), then writes the zip's SHA-256 hash into
    the <sha256> element of the <update> node in the update manifest.

    The hash MUST match the file served at the manifest's <downloadurl>:
    for raw.githubusercontent.com URLs that means the zip must be committed
    and pushed; for alliance.biz-hosted packages the deployed file must be
    byte-identical to the local zip.

    Any zip rebuild changes the hash (zip timestamps differ), so always run
    this script AFTER the final source changes and re-run it whenever the
    zip is rebuilt.

.PARAMETER SourceDir
    Directory containing the extension files, e.g.
    C:\...\CRMEvent\joomla\com_crmevent

.PARAMETER ZipPath
    Output zip path. Default: <SourceDir>\<first *.zip found>, or
    <SourceDir>\<element>.zip if none exists.

.PARAMETER UpdateXml
    Path to the update manifest. Default: the single *-update.xml in
    SourceDir. Pass an explicit path or '' to skip stamping.

.PARAMETER RootFolder
    Optional top-level folder name inside the zip (e.g. com_crmcustserv.zip
    wraps everything in a com_crmcustserv/ folder).

.PARAMETER IncludeUpdateXml
    Include the *-update.xml file inside the zip. Default is to exclude it
    (com_crmevent ships without it; com_crmscheduler, lib_crmpayments,
    com_crmbi and com_crmcustserv include it).

.PARAMETER Exclude
    Additional paths (relative to SourceDir) or wildcard patterns to exclude.

.EXAMPLE
    .\tools\build_joomla_zip.ps1 -SourceDir ..\CRMEvent\joomla\com_crmevent

.EXAMPLE
    .\tools\build_joomla_zip.ps1 -SourceDir ..\CRMCustServ\joomla\com_crmcustserv `
        -RootFolder com_crmcustserv -IncludeUpdateXml
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$SourceDir,

    [string]$ZipPath,

    [string]$UpdateXml,

    [string]$RootFolder,

    [switch]$IncludeUpdateXml,

    [string[]]$Exclude = @()
)

$ErrorActionPreference = 'Stop'

$SourceDir = (Resolve-Path $SourceDir).Path

# --- Locate the update manifest -------------------------------------------
if (-not $PSBoundParameters.ContainsKey('UpdateXml')) {
    $candidates = Get-ChildItem -Path $SourceDir -Filter '*-update.xml' -File
    if ($candidates.Count -eq 1) {
        $UpdateXml = $candidates[0].FullName
    } elseif ($candidates.Count -gt 1) {
        throw "Multiple *-update.xml files in $SourceDir; pass -UpdateXml explicitly."
    } else {
        $UpdateXml = ''
        Write-Warning "No *-update.xml found in $SourceDir; zip will not be hash-stamped."
    }
}
if ($UpdateXml) { $UpdateXml = (Resolve-Path $UpdateXml).Path }

# --- Locate / choose the output zip ----------------------------------------
if (-not $ZipPath) {
    $existing = Get-ChildItem -Path $SourceDir -Filter '*.zip' -File | Select-Object -First 1
    if ($existing) {
        $ZipPath = $existing.FullName
    } else {
        $element = [IO.Path]::GetFileNameWithoutExtension($UpdateXml)
        $element = $element -replace '-update$', ''
        if (-not $element) { $element = [IO.Path]::GetFileName($SourceDir) }
        $ZipPath = Join-Path $SourceDir "$element.zip"
    }
}
$ZipPath = [IO.Path]::GetFullPath($ZipPath)

# --- Stage the package ------------------------------------------------------
$stage = Join-Path ([IO.Path]::GetTempPath()) "joomla-build-$PID"
$stageRoot = if ($RootFolder) { Join-Path $stage $RootFolder } else { $stage }

try {
    New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null

    Get-ChildItem -Path $SourceDir -Force | ForEach-Object {
        $name = $_.Name
        if ($name -eq [IO.Path]::GetFileName($ZipPath)) { return }          # never pack the zip itself
        if (-not $IncludeUpdateXml -and $name -like '*-update.xml') { return }
        if ($_.PSIsContainer) {
            if ($name -in @('.svn', '.git', 'node_modules')) { return }
            Copy-Item -Path $_.FullName -Destination $stageRoot -Recurse -Force
        } else {
            Copy-Item -Path $_.FullName -Destination $stageRoot -Force
        }
    }

    foreach ($pat in $Exclude) {
        Get-ChildItem -Path $stage -Recurse -Force -Filter $pat |
            Remove-Item -Force -Recurse
    }

    if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::Open($ZipPath, 'Create')
    try {
        Get-ChildItem -Path $stage -Recurse -File | ForEach-Object {
            $entryName = $_.FullName.Substring($stage.Length + 1) -replace '\\', '/'
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $_.FullName, $entryName,
                [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    }
    finally { $zip.Dispose() }

    Write-Host "Built $ZipPath"
}
finally {
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
}

# --- Stamp the SHA-256 into the update manifest ----------------------------
if (-not $UpdateXml) { return }

$hash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()

$xml = Get-Content $UpdateXml -Raw
$indent = '        '
$stamp  = "<sha256>$hash</sha256>"

if ($xml -match '<sha256>[^<]*</sha256>') {
    $xml = [regex]::Replace($xml, '<sha256>[^<]*</sha256>', $stamp)
}
elseif ($xml -match '(?m)^([ \t]*)</tags>') {
    $xml = [regex]::Replace($xml, '(?m)^([ \t]*)</tags>', "`$1</tags>`r`n$indent$stamp")
}
elseif ($xml -match '(?m)^([ \t]*)</update>') {
    $xml = [regex]::Replace($xml, '(?m)^([ \t]*)</update>', "$indent$stamp`r`n`$1</update>")
}
else {
    throw "Could not find a place to insert <sha256> in $UpdateXml"
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText($UpdateXml, $xml, $utf8NoBom)
Write-Host "Stamped sha256 $hash into $UpdateXml"
Write-Warning 'Commit and push the zip (and this manifest) so the served file matches the hash.'
