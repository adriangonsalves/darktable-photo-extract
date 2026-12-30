@echo off
setlocal
rem downloads the latest photo extract, replaces the files in this folder and runs the installer. double-click it.
rem if your darktable settings are in another folder than usual, give that folder, as for install.bat
set "PSModulePath="
set "PE_SELF=%~f0"
set "PE_CONFIG=%~1"
rem all on one line, because this file is replaced while it runs
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t = [IO.File]::ReadAllText($env:PE_SELF); & ([scriptblock]::Create($t.Substring($t.IndexOf('#' + 'POWERSHELL'))))" & call set PE_RESULT=%%ERRORLEVEL%%& (if "%~1"=="" pause) & call exit /b %%PE_RESULT%%

#POWERSHELL
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$here = Split-Path -Parent $env:PE_SELF
$site = 'https://github.com/adriangonsalves/darktable-photo-extract/archive/refs/heads'

function Stop-Update($text) { Write-Host $text; exit 1 }
if (-not (Test-Path -LiteralPath (Join-Path $here 'photo_extract.lua'))) {
  Stop-Update 'Put update.bat into your photo extract folder, next to photo_extract.lua, and start it there.'
}
if (Test-Path -LiteralPath (Join-Path $here '.git')) { Stop-Update 'This folder came from git. Use git pull to update it.' }
if (Get-Process darktable -ErrorAction SilentlyContinue) { Stop-Update 'Close darktable first, then start update.bat again.' }

$work = Join-Path $env:TEMP ('photo-extract-update-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $work | Out-Null
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $zip = Join-Path $work 'new.zip'
  Write-Host 'Downloading the latest version'
  # the windows branch is there while Windows support is being tried out
  foreach ($branch in 'windows', 'main') {
    try { Invoke-WebRequest -UseBasicParsing "$site/$branch.zip" -OutFile $zip; break }
    catch {
      $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
      if ($code -ne 404 -or $branch -eq 'main') { throw "The download failed: $($_.Exception.Message)" }
    }
  }
  Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'new')
  $new = (Get-ChildItem -LiteralPath (Join-Path $work 'new') -Directory | Select-Object -First 1).FullName
  foreach ($f in 'photo_extract.lua', 'find_edges.py', 'install.ps1', 'requirements.txt') {
    if (-not (Test-Path -LiteralPath (Join-Path $new $f))) { throw "The download is not complete: $f is missing." }
  }
  Get-ChildItem -LiteralPath $new -Force | Copy-Item -Destination $here -Recurse -Force
  Write-Host 'The files are up to date'
} catch {
  Write-Host $_.Exception.Message
  Write-Host 'Nothing else was changed. You can try again later.'
  exit 1
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

$install = Join-Path $here 'install.ps1'
if ($env:PE_CONFIG) { & $install $env:PE_CONFIG } else { & $install }
exit $LASTEXITCODE
