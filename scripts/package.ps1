<#
.SYNOPSIS
  Pack every mod into a zip ready to unpack into <game>\LocalMods.

.DESCRIPTION
  C# plugins: <Mod>/<Mod>.dll + tracked files from plugins/<Mod>/mod/ (build first: dotnet build -c Release).
  Lua mods:   tracked files of lua/<Mod>/ as they are (user data and logs are not tracked, so never packed).
  Each zip contains a single top-level folder named after the mod.

.EXAMPLE
  dotnet build -c Release -p:NoDeploy=true
  pwsh scripts/package.ps1            # -> dist/<Mod>.zip
#>
param(
    [string]$Configuration = "Release",
    [string]$Out = "dist"
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
$out = if ([System.IO.Path]::IsPathRooted($Out)) { $Out } else { Join-Path $root $Out }
$stage = Join-Path $out "_stage"
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force $stage | Out-Null

function Copy-Tracked([string]$from, [string]$to) {
    # only files under version control: no logs, no personal settings, no build junk
    $files = git ls-files -- $from
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed for $from" }
    foreach ($f in $files) {
        $rel = $f.Substring($from.Length).TrimStart('/')
        if ($rel -like "screenshot.*") { continue }   # картинки для README в мод не нужны
        $dst = Join-Path $to $rel
        New-Item -ItemType Directory -Force (Split-Path -Parent $dst) | Out-Null
        Copy-Item -LiteralPath (Join-Path $root $f) -Destination $dst
    }
}

function New-ModZip([string]$name) {
    $zip = Join-Path $out "$name.zip"
    if (Test-Path $zip) { Remove-Item -Force $zip }
    # entries written by hand: Windows PowerShell 5.1 would put backslashes into entry names
    $base = (Resolve-Path $stage).Path.TrimEnd('\', '/')
    $archive = [System.IO.Compression.ZipFile]::Open($zip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $stage $name) -Recurse -File) {
            $entry = $file.FullName.Substring($base.Length + 1).Replace('\', '/')
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.FullName, $entry,
                [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    } finally { $archive.Dispose() }
    Write-Host "  $name.zip"
}

Write-Host "Packing into $out"

foreach ($proj in Get-ChildItem plugins -Directory) {
    $name = $proj.Name
    $dll = Join-Path $proj.FullName "bin/$Configuration/net8.0/$name.dll"
    if (-not (Test-Path $dll)) { throw "$dll not found - build the plugins first (dotnet build -c $Configuration)" }
    $dir = Join-Path $stage $name
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item $dll $dir
    Copy-Tracked "plugins/$name/mod" $dir
    New-ModZip $name
}

foreach ($mod in Get-ChildItem lua -Directory) {
    $name = $mod.Name
    Copy-Tracked "lua/$name" (Join-Path $stage $name)
    New-ModZip $name
}

Remove-Item -Recurse -Force $stage
