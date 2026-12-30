# sets up the Python packages and adds the panel to darktable. start it with install.bat
# usage: install.bat [darktable settings folder]   (default: %LOCALAPPDATA%\darktable)
param([string]$Config = (Join-Path $env:LOCALAPPDATA 'darktable'))
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not (Test-Path -LiteralPath $Config -PathType Container)) {
  Write-Host "There is no darktable settings folder at $Config. Start darktable once, or give the right folder."
  exit 1
}

# darktable's scripts can't open files in such folders on Windows
foreach ($folder in $here, $Config) {
  if ($folder -cmatch '[^\x20-\x7E]') {
    Write-Host "darktable for Windows can't run scripts from a folder with accented or other non-English letters:"
    Write-Host "  $folder"
    if ($folder -eq $here) { Write-Host 'Move this folder, for example to C:\photo-extract, and run install.bat again.' }
    else { Write-Host 'Start darktable with --configdir and a folder without such letters, then run install.bat with that folder.' }
    exit 1
  }
}

# uv downloads Python and the packages. it is only put in this folder
$uv = Get-Command uv -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
if (-not $uv) {
  $uv = Join-Path $here 'uv\uv.exe'
  if (-not (Test-Path -LiteralPath $uv)) {
    Write-Host 'Downloading uv, which sets up Python, from astral.sh'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $env:UV_UNMANAGED_INSTALL = Join-Path $here 'uv'
    $script = Join-Path $env:TEMP 'uv-install.ps1'
    Invoke-WebRequest -UseBasicParsing 'https://astral.sh/uv/install.ps1' -OutFile $script
    & powershell -NoProfile -ExecutionPolicy Bypass -File $script
    Remove-Item -LiteralPath $script
    if (-not (Test-Path -LiteralPath $uv)) { Write-Host 'uv could not be downloaded.'; exit 1 }
  }
}

$python = Join-Path $here 'venv\Scripts\python.exe'
Write-Host "Setting up Python packages in $here\venv"
if (-not (Test-Path -LiteralPath $python)) {
  & $uv venv -q --python 3.12 (Join-Path $here 'venv'); if ($LASTEXITCODE) { exit 1 }
}
& $uv pip install -q --python $python -r (Join-Path $here 'requirements.txt'); if ($LASTEXITCODE) { exit 1 }
& $python -c 'import cv2, numpy, PIL.ImageCms'; if ($LASTEXITCODE) { exit 1 }

$plain = New-Object Text.UTF8Encoding $false
$start = 'dofile("' + ($here -replace '\\', '/') + '/photo_extract.lua")'
if (Test-Path -LiteralPath (Join-Path $Config 'lua\tools\script_manager.lua')) {
  # this settings folder has its own copy of the darktable scripts: add one more script to it
  $text = @"
--[[ photo extract: straighten and crop photos and documents that were photographed.
     this only starts the real script in $($here -replace '\\', '/') ]]

local script_data = $start

script_data.metadata = {
  name = "photo extract",
  purpose = "straighten and crop photos and documents that were photographed",
  author = "photo-extract",
  help = ""
}

return script_data
"@
  $contrib = Join-Path $Config 'lua\contrib'
  New-Item -ItemType Directory -Force $contrib | Out-Null
  [IO.File]::WriteAllText((Join-Path $contrib 'photo_extract.lua'), ($text -replace "`r", '') + "`n", $plain)
  Write-Host "Done. Restart darktable, then switch on 'photo extract' in the scripts panel in the lighttable."
} else {
  # darktable's built-in script manager runs luarc when it starts
  $luarc = Join-Path $Config 'luarc'
  $text = if (Test-Path -LiteralPath $luarc) { [IO.File]::ReadAllText($luarc) } else { '' }
  # an earlier line may point to another folder
  $lines = @($text -split "`r?`n" | Where-Object { $_ -notmatch '^\s*dofile\s*\(.*photo_extract\.lua' })
  $text = ($lines -join "`n").TrimEnd("`n")
  if ($text) { $text += "`n" }
  [IO.File]::WriteAllText($luarc, $text + $start + "`n", $plain)
  Write-Host "Done. Restart darktable: 'photo extract' is in the right panel of the lighttable."
}
exit 0
