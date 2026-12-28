# SPDX-License-Identifier: AGPL-3.0-or-later
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('install', 'update', 'check', 'rollback', 'run', 'version')]
  [string]$Command = 'install',
  [ValidateSet('', 'stable', 'latest')]
  [string]$Channel = '',
  [string]$Version = '',
  [string]$Prefix = '',
  [string]$Bin = '',
  [switch]$NoBin,
  [int]$Wait = 0,
  [switch]$Restart,
  [switch]$Force,
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# A host started from PowerShell 7 hands on the module folders of that version,
# and Windows PowerShell finds no Get-FileHash there: this version's come first.
$env:PSModulePath = "$(Join-Path $PSHOME 'Modules');$env:PSModulePath"

$InstallerVersion = '1.0.5'
$Forge = if ($env:ISLANDS_FORGE) { $env:ISLANDS_FORGE } else { 'https://github.com' }
$Api = if ($env:ISLANDS_API) { $env:ISLANDS_API } else { 'https://api.github.com' }
$Owner = if ($env:ISLANDS_OWNER) { $env:ISLANDS_OWNER } else { 'ian-miller-gz' }
$Engine = if ($env:ISLANDS_ENGINE) { $env:ISLANDS_ENGINE } else { 'islands' }
$Packages = if ($env:ISLANDS_PACKAGES) { $env:ISLANDS_PACKAGES } else { 'islands-packages' }
$Installer = if ($env:ISLANDS_INSTALLER) { $env:ISLANDS_INSTALLER } else { 'islands-installer' }
$Platform = 'windows-x64'
$Extension = 'zip'
$Islands = @('build\Island.exe', 'build\islands.exe')
$Reefs = @('build\Reef.exe', 'build\reef.exe')
$Carried = @('cartridges', 'configs')
$Core = '.core'
$WaitLimit = 600    # tenths of a second, for the host that asked to go
$LeaveLimit = 50    # the same, after a failure
$Record = 'installed.yaml'
$Moving = '.moving' # stands in a replaced folder until all of the user's is out

if (-not $Prefix) {
  $Prefix = if ($env:ISLANDS_HOME) { $env:ISLANDS_HOME } else { Join-Path $env:LOCALAPPDATA 'Islands' }
  if ($PSCommandPath -and (Split-Path (Split-Path $PSCommandPath -Parent) -Leaf) -eq 'installer') {
    $seated = Split-Path (Split-Path $PSCommandPath -Parent) -Parent
    if (Test-Path (Join-Path $seated $Record)) { $Prefix = $seated }
  }
}
if ($NoBin) { $Bin = '' }
elseif (-not $Bin) {
  $Bin = if ($env:ISLANDS_BIN) { $env:ISLANDS_BIN } else { Join-Path $env:LOCALAPPDATA 'Islands\bin' }
}
$Prefix = [System.IO.Path]::GetFullPath($Prefix)
$Previous = "$Prefix.previous"
$Next = "$Prefix.next"
$Lock = "$Prefix.lock"
$Work = $null
$Held = $false      # this run holds the lock
$Settled = $false   # this run ended well

function Say([string]$text) { [Console]::Out.Write("$text`n") }
function Fail([string]$text, [int]$code = 1) {
  [Console]::Error.Write("install.ps1: $text`n")
  Finish
  exit $code
}
# Whatever ended the run: the user's things are back under the prefix, and
# whoever waited for a restart gets one, from the engine that stands.
function Finish {
  if ($Held) {
    try { Settle } catch { [Console]::Error.Write("install.ps1: $_`n") }
    if (Test-Path $Next) { Remove-Item -Recurse -Force $Next -ErrorAction SilentlyContinue }
    Remove-Item -Recurse -Force $Lock -ErrorAction SilentlyContinue
    $script:Held = $false
    if (-not $Settled) { Relaunch }
  }
  if ($Work -and (Test-Path $Work)) { Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue }
}

if ($Command -eq 'version') { Say $InstallerVersion; exit 0 }
if ($Channel -and $Version) { Fail '-Channel and -Version together' 2 }

function Recorded([string]$key) {
  $path = Join-Path $Prefix $Record
  if (-not (Test-Path $path)) { return '' }
  foreach ($row in Get-Content $path) {
    if ($row -match "^$key\s*:\s*(.*)$") { return $Matches[1].Trim() }
  }
  return ''
}

function Write-Record([string]$version, [string]$channel, [string]$sum, [string]$root) {
  $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  $text = "version: $version`nchannel: $channel`nplatform: $Platform`nsha256: $sum`ninstalled: $stamp`ninstaller: $InstallerVersion`n"
  [System.IO.File]::WriteAllText((Join-Path $root $Record), $text)
}

function Fetch([string]$url, [string]$path) {
  try {
    Invoke-WebRequest -Uri $url -OutFile $path -UseBasicParsing
    return $true
  } catch {
    return $false
  }
}

function Digest([string]$path) {
  return (Get-FileHash -Algorithm SHA256 $path).Hash.ToLower()
}

function Sort-Versions([string[]]$tags) {
  return $tags | Sort-Object { [version]($_ -replace '[^0-9.].*$', '') }
}

function By-Git([string]$channel) {
  $ErrorActionPreference = 'Continue'
  $url = "$Forge/$Owner/$Engine.git"
  $head = (& git ls-remote $url "refs/heads/$channel" 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $head) { return $null }
  $sha = ($head -split "`t")[0]
  $tags = @()
  foreach ($row in (& git ls-remote --refs --tags $url 2>$null)) {
    $cells = $row -split "`t"
    if ($cells[0] -eq $sha) { $tags += $cells[1] -replace '^refs/tags/', '' }
  }
  if (-not $tags) { return '' }
  return @(Sort-Versions $tags)[-1]
}

function By-Api([string]$channel) {
  try {
    $ref = Invoke-RestMethod -Uri "$Api/repos/$Owner/$Engine/git/ref/heads/$channel" -UseBasicParsing
    $all = Invoke-RestMethod -Uri "$Api/repos/$Owner/$Engine/git/matching-refs/tags" -UseBasicParsing
  } catch {
    return $null
  }
  $tags = @($all | Where-Object { $_.object.sha -eq $ref.object.sha } |
    ForEach-Object { $_.ref -replace '^refs/tags/', '' })
  if (-not $tags) { return '' }
  return @(Sort-Versions $tags)[-1]
}

function Resolve-Channel([string]$channel) {
  $found = if (Get-Command git -ErrorAction SilentlyContinue) { By-Git $channel } else { By-Api $channel }
  if ($null -eq $found) { return $null }
  if ($found -eq '') { Fail "no tag on the tip of $channel" }
  return $found
}

function Asset-Name([string]$version) { return "$Engine-$version-$Platform.$Extension" }
function Asset-Url([string]$version) { return "$Forge/$Owner/$Packages/releases/download/$version/$(Asset-Name $version)" }

function Download([string]$version) {
  $name = Asset-Name $version
  $path = Join-Path $Work $name
  if (-not (Fetch (Asset-Url $version) $path)) { Fail "no asset $name on the release $version" 12 }
  if (-not (Fetch "$(Asset-Url $version).sha256" "$path.sha256")) { Fail "no $name.sha256 beside the asset" 12 }
  $expected = ((Get-Content "$path.sha256" -First 1) -split '\s+')[0].ToLower()
  $actual = Digest $path
  if ($expected -ne $actual) { Fail "$name does not match its sha256" 20 }
  return $actual
}

# The new engine is laid out beside the folder it replaces, on the same disk:
# every move of the swap is then a rename, which happens whole or not at all.
function Unpack([string]$version) {
  if (Test-Path $Next) { Remove-Item -Recurse -Force $Next }
  Expand-Archive -Path (Join-Path $Work (Asset-Name $version)) -DestinationPath $Next
  $root = Join-Path $Next $Engine
  if (-not (Test-Path $root)) { Fail "the asset has no $Engine/ folder" }
  if (-not (Host-Of $root $Islands)) { Fail "the asset has no build\Island.exe" }
  if (-not (Host-Of $root $Reefs)) { Fail "the asset has no build\Reef.exe" }
  return $root
}

function Host-Of([string]$root, [string[]]$names) {
  foreach ($name in $names) {
    $path = Join-Path $root $name
    if (Test-Path $path) { return $path }
  }
  return $null
}

function Carry-Entry([string]$from, [string]$to) {
  if (-not (Test-Path $from)) { return }
  if (Test-Path $to) { return }
  $parent = Split-Path $to -Parent
  if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
  Move-Item -Path $from -Destination $to
}

function Carry([string]$from, [string]$to) {
  if (-not (Test-Path $from)) { return }
  foreach ($entry in Get-ChildItem -Force $from) {
    if ($entry.Name -eq $Record -or $entry.Name -eq $Moving) { continue }
    if ($Carried -contains $entry.Name) {
      foreach ($inner in Get-ChildItem -Force $entry.FullName) {
        Carry-Entry $inner.FullName (Join-Path $to (Join-Path $entry.Name $inner.Name))
      }
      $seat = Join-Path $entry.Name $Core
      if (-not (Test-Path (Join-Path $from $seat))) { continue }
      foreach ($inner in Get-ChildItem -Force (Join-Path $from $seat)) {
        Carry-Entry $inner.FullName (Join-Path $to (Join-Path $seat $inner.Name))
      }
    } else {
      Carry-Entry $entry.FullName (Join-Path $to $entry.Name)
    }
  }
}

function Take-Lock {
  $parent = Split-Path $Prefix -Parent
  if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
  # The lock names its holder: one an installer was killed over is taken over.
  $file = Join-Path $Lock 'pid'
  if (Test-Path $file) {
    $holder = [int](Get-Content $file -First 1)
    if (-not (Get-Process -Id $holder -ErrorAction SilentlyContinue)) {
      Remove-Item -Recurse -Force $Lock -ErrorAction SilentlyContinue
    }
  }
  try {
    New-Item -ItemType Directory -Path $Lock -ErrorAction Stop | Out-Null
  } catch {
    [Console]::Error.Write("install.ps1: another installer holds $Lock`n")
    exit 1
  }
  $script:Held = $true
  [System.IO.File]::WriteAllText($file, "$PID`n")
  Settle
}

# Launchers up to 0.2.20 start this inside the folder that is to be moved, and
# hand on their open log. Windows moves no folder that a process works in or
# holds a file of. So such a run starts again outside, through the shell of the
# system, which hands on no file, and this one ends.
function Leave {
  if ($Wait -le 0 -or -not $PSCommandPath) { return }
  $here = [System.IO.Path]::GetFullPath([System.IO.Directory]::GetCurrentDirectory())
  if (-not "$here\".StartsWith("$Prefix\", [System.StringComparison]::OrdinalIgnoreCase)) { return }
  $self = [System.IO.Path]::GetFullPath($PSCommandPath)
  $given = "-NoProfile -ExecutionPolicy Bypass -File `"$self`" $Command -Prefix `"$Prefix`" -Wait $Wait"
  if ($Channel) { $given += " -Channel $Channel" }
  if ($Version) { $given += " -Version $Version" }
  if ($NoBin) { $given += ' -NoBin' } elseif ($Bin) { $given += " -Bin `"$Bin`"" }
  if ($Restart) { $given += ' -Restart' }
  if ($Force) { $given += ' -Force' }
  Start-Process powershell -ArgumentList $given -WorkingDirectory ([System.IO.Path]::GetTempPath()) -WindowStyle Hidden
  exit 0
}

function Outlast([int]$limit) {
  foreach ($tenth in 1..$limit) {
    if (-not (Get-Process -Id $Wait -ErrorAction SilentlyContinue)) { return $true }
    Start-Sleep -Milliseconds 100
  }
  return $false
}

function Await {
  if ($Wait -le 0) { return }
  Say "ready $Version"
  if (-not (Outlast $WaitLimit)) { Fail "pid $Wait still runs" 13 }
}

# Put the engine at $root in the prefix's place and bring over what the user
# has. Nothing of the user's ever stands anywhere but in the prefix or in the
# folder beside it that was the prefix, and that one says so.
function Swap([string]$root) {
  if (Test-Path $Previous) { Remove-Item -Recurse -Force $Previous }
  if (Test-Path $Prefix) {
    [System.IO.File]::WriteAllText((Join-Path $Prefix $Moving), '')
    Rename $Prefix $Previous
  }
  Rename $root $Prefix
  Settle
}

# A folder something still holds open for a moment (a scanner, the host on
# its way out) refuses its new name: ask again before giving up.
function Rename([string]$from, [string]$to) {
  foreach ($try in 1..20) {
    try { [System.IO.Directory]::Move($from, $to); return } catch { $refused = $_ }
    Start-Sleep -Milliseconds 250
  }
  throw $refused
}

# Finish a swap, also one an earlier run was stopped in.
function Settle {
  $mark = Join-Path $Previous $Moving
  if (-not (Test-Path $mark)) { return }
  if (Test-Path $Prefix) {
    Carry $Previous $Prefix
    Remove-Item -Force $mark
  } else {
    Rename $Previous $Prefix
  }
  Remove-Item -Force (Join-Path $Prefix $Moving) -ErrorAction SilentlyContinue
}

# The installer's own copy, in the engine at $root.
function Seat([string]$root) {
  $seat = Join-Path $root 'installer'
  if (-not (Test-Path $seat)) { New-Item -ItemType Directory -Path $seat | Out-Null }
  $self = Join-Path $seat 'install.ps1'
  $kept = Join-Path $Work 'self.ps1'
  if (Test-Path $kept) {
    Copy-Item -Path $kept -Destination $self -Force
  } elseif (-not (Fetch "$Forge/$Owner/$Installer/releases/latest/download/install.ps1" $self)) {
    Remove-Item -Recurse -Force $seat -ErrorAction SilentlyContinue
    Say 'installer not placed'
  }
}

function Link {
  $self = Join-Path $Prefix 'installer\install.ps1'
  if (-not $Bin) { return }
  if (-not (Test-Path $Bin)) { New-Item -ItemType Directory -Path $Bin | Out-Null }
  $island = Host-Of $Prefix $Islands
  [System.IO.File]::WriteAllText((Join-Path $Bin 'islands.cmd'),
    "@echo off`r`n`"$island`" %*`r`n")
  if (Test-Path $self) {
    [System.IO.File]::WriteAllText((Join-Path $Bin 'islands-installer.cmd'),
      "@echo off`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"$self`" %*`r`n")
  }
}

function Launch {
  if (-not $Restart) { return }
  $island = Host-Of $Prefix $Islands
  Start-Process -FilePath $island -WorkingDirectory $Prefix | Out-Null
}

# After a failure. The host that asked may still be there, or on its way out.
function Relaunch {
  if (-not $Restart) { return }
  if (-not (Test-Path $Prefix) -or -not (Host-Of $Prefix $Islands)) { return }
  if ($Wait -gt 0 -and -not (Outlast $LeaveLimit)) { return }
  Launch
}

function Do-Check {
  $current = Recorded 'version'
  if (-not $current) { Say 'installed none'; exit 11 }
  $line = if ($Channel) { $Channel } else { Recorded 'channel' }
  if (-not $line) { $line = 'stable' }
  $wanted = Resolve-Channel $line
  Say "installed $current"
  if ($null -eq $wanted) { Say "$line unreached"; exit 12 }
  Say "$line $wanted"
  if ($wanted -eq $current) { exit 0 }
  exit 10
}

function Do-Install {
  $current = Recorded 'version'
  $line = ''
  if (-not $Version) {
    $line = if ($Channel) { $Channel } else { Recorded 'channel' }
    if (-not $line) { $line = 'stable' }
    $script:Version = Resolve-Channel $line
    if ($null -eq $Version) { Fail "$line unreached" 12 }
  }
  if ($Version -eq $current -and -not $Force) {
    Say "up to date $current"
    $script:Settled = $true
    Launch
    if ($Command -eq 'run') { return }
    Finish
    exit 0
  }
  $sum = Download $Version
  $root = Unpack $Version
  Write-Record $Version $line $sum $root
  Seat $root
  Await
  Swap $root
  Link
  $script:Settled = $true
  Say "installed $Version"
  Launch
}

function Do-Run {
  if (-not (Recorded 'version')) {
    Take-Lock
    Do-Install
    Finish
  } elseif ((Recorded 'installer') -ne $InstallerVersion) {
    Seat $Prefix
    Link
    $path = Join-Path $Prefix $Record
    $text = (Get-Content $path) -replace '^installer: .*', "installer: $InstallerVersion"
    [System.IO.File]::WriteAllText($path, (($text -join "`n") + "`n"))
  }
  $island = Host-Of $Prefix $Islands
  if ($Rest.Count -gt 0) {
    Start-Process -FilePath $island -WorkingDirectory $Prefix -ArgumentList $Rest | Out-Null
  } else {
    Start-Process -FilePath $island -WorkingDirectory $Prefix | Out-Null
  }
}

function Do-Rollback {
  if (-not (Test-Path $Previous)) { Fail "nothing at $Previous" }
  if (-not (Test-Path $Prefix)) { Fail "nothing at $Prefix" }
  $was = Get-Content (Join-Path $Previous $Record) | Where-Object { $_ -match '^version:' } | Select-Object -First 1
  $script:Version = ($was -replace '^version:\s*', '')
  Await
  if (Test-Path $Next) { Remove-Item -Recurse -Force $Next }
  New-Item -ItemType Directory -Path $Next | Out-Null
  $root = Join-Path $Next $Engine
  Rename $Previous $root
  Seat $root
  Swap $root
  Link
  $script:Settled = $true
  Say "installed $(Recorded 'version')"
  Launch
}

Leave
$Work = Join-Path ([System.IO.Path]::GetTempPath()) ("islands-installer-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
if ($PSCommandPath -and (Test-Path $PSCommandPath)) { Copy-Item -Path $PSCommandPath -Destination (Join-Path $Work 'self.ps1') }
try {
  switch ($Command) {
    'check' { Do-Check }
    'run' { Do-Run }
    'rollback' { Take-Lock; Do-Rollback }
    default { Take-Lock; Do-Install }
  }
} finally {
  Finish
}
