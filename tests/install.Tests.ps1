# SPDX-License-Identifier: AGPL-3.0-or-later
# install.ps1 against the fake forge (tests/forge.py, windows-x64 assets).
BeforeAll {
  $script:Here = $PSScriptRoot
  $script:Install = Join-Path (Split-Path $Here -Parent) 'install.ps1'
  $script:Python = if (Get-Command python -ErrorAction SilentlyContinue) { 'python' } else { 'python3' }

  function Run {
    param([string[]]$Words)
    $kept = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = & powershell -NoProfile -ExecutionPolicy Bypass -File $Install @Words 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $kept
    return [pscustomobject]@{ Code = $code; Text = ($output | Out-String) }
  }

  function Record {
    $rows = Get-Content (Join-Path $Prefix 'installed.yaml')
    $record = @{}
    foreach ($row in $rows) { $key, $value = $row -split ': ', 2; $record[$key] = $value }
    return $record
  }
}

Describe 'install.ps1' {
  BeforeEach {
    $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("islands-test-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $Root | Out-Null
    $script:ForgeRoot = Join-Path $Root 'forge'
    $laid = & $Python -I (Join-Path $Here 'forge.py') $ForgeRoot --version 0.4.1 --version 0.4.2 `
      --stable 0.4.1 --latest 0.4.2 --platform windows-x64 2>&1
    Write-Host "forge: $($laid | Out-String)"
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $script:Port = $listener.LocalEndpoint.Port
    $listener.Stop()
    $script:Server = Start-Process -FilePath $Python -PassThru -NoNewWindow `
      -ArgumentList @('-I', (Join-Path $Here 'forge.py'), $ForgeRoot, '--serve', "$Port")
    $refs = "http://127.0.0.1:$Port/ian-miller-gz/islands.git/info/refs"
    $up = $false
    foreach ($try in 1..20) {
      Start-Sleep -Milliseconds 500
      try { Invoke-WebRequest -Uri $refs -UseBasicParsing | Out-Null; $up = $true; break } catch { }
    }
    if (-not $up) { throw "forge not served at $refs" }
    $probe = & git ls-remote "http://127.0.0.1:$Port/ian-miller-gz/islands.git" refs/heads/stable 2>&1
    Write-Host "ls-remote: $($probe | Out-String) exit $LASTEXITCODE"
    $env:ISLANDS_FORGE = "http://127.0.0.1:$Port"
    $env:ISLANDS_API = "http://127.0.0.1:$Port/api"
    $env:ISLANDS_HOME = Join-Path $Root 'Islands'
    $env:ISLANDS_BIN = Join-Path $Root 'bin'
    $script:Prefix = $env:ISLANDS_HOME
  }

  AfterEach {
    if ($Server -and -not $Server.HasExited) { Stop-Process -Id $Server.Id -Force }
    Remove-Item -Recurse -Force $Root -ErrorAction SilentlyContinue
  }

  It 'lays the stable prefix' {
    $done = Run @()
    $done.Code | Should -Be 0 -Because $done.Text
    $done.Text.Trim() | Should -Be 'installed 0.4.1'
    Test-Path (Join-Path $Prefix 'build\Island.exe') | Should -BeTrue
    (Record)['version'] | Should -Be '0.4.1'
    (Record)['channel'] | Should -Be 'stable'
    Test-Path (Join-Path $env:ISLANDS_BIN 'islands.cmd') | Should -BeTrue
    Test-Path (Join-Path $Prefix 'installer\install.ps1') | Should -BeTrue
    Test-Path "$Prefix.lock" | Should -BeFalse
  }

  It 'lays the prefix for a host started from PowerShell 7' {
    # Such a host hands on the module folders of that version. PowerShell 7
    # corrects them for a Windows PowerShell it starts itself, so cmd stands between.
    $kept = $env:PSModulePath
    try {
      $env:PSModulePath = "$env:ProgramFiles\PowerShell\Modules;$env:ProgramFiles\PowerShell\7\Modules;$kept"
      $said = & cmd /c "powershell -NoProfile -ExecutionPolicy Bypass -File `"$Install`" 2>&1"
      $LASTEXITCODE | Should -Be 0 -Because ($said | Out-String)
    } finally { $env:PSModulePath = $kept }
    (Record)['version'] | Should -Be '0.4.1'
  }

  It 'checks the line' {
    (Run @('check')).Code | Should -Be 11
    Run @() | Out-Null
    $current = Run @('check')
    $current.Code | Should -Be 0
    $current.Text.Trim() | Should -Be "installed 0.4.1`r`nstable 0.4.1"
    $ahead = Run @('check', '-Channel', 'latest')
    $ahead.Code | Should -Be 10
  }

  It 'updates and carries what the asset does not ship' {
    Run @() | Out-Null
    $store = Join-Path $Prefix 'cartridges\.store\sound'
    New-Item -ItemType Directory -Path $store | Out-Null
    Set-Content (Join-Path $store 'manifest.yaml') 'name: sound'
    $core = Join-Path $Prefix 'cartridges\.core\monitor'
    New-Item -ItemType Directory -Path $core | Out-Null
    Set-Content (Join-Path $core 'manifest.yaml') 'name: monitor'
    Set-Content (Join-Path $Prefix 'configs\links.yaml') 'links: [sound]'
    (Run @('update')).Text.Trim() | Should -Be 'up to date 0.4.1'
    & $Python -I (Join-Path $Here 'forge.py') $ForgeRoot --version 0.4.1 --version 0.4.2 `
      --stable 0.4.2 --latest 0.4.2 --platform windows-x64 | Out-Null
    $updated = Run @('update')
    $updated.Code | Should -Be 0 -Because $updated.Text
    (Record)['version'] | Should -Be '0.4.2'
    Test-Path (Join-Path $store 'manifest.yaml') | Should -BeTrue
    Test-Path (Join-Path $core 'manifest.yaml') | Should -BeTrue
    Test-Path (Join-Path $Prefix 'cartridges\.core\launcher\manifest.yaml') | Should -BeTrue
    Test-Path (Join-Path $Prefix 'configs\links.yaml') | Should -BeTrue
    Get-Content (Join-Path $Prefix 'configs\make.yaml') | Should -Be 'ENGINE_VERSION: 0.4.2'
    Get-Content (Join-Path "$Prefix.previous" 'configs\make.yaml') | Should -Be 'ENGINE_VERSION: 0.4.1'
  }

  It 'updates for a launcher that starts it inside the folder' {
    # Launchers up to 0.2.20 do: the installer works in the folder that is to be
    # moved, and it is handed a log that stands there, open.
    Run @() | Out-Null
    & $Python -I (Join-Path $Here 'forge.py') $ForgeRoot --version 0.4.1 --version 0.4.2 `
      --stable 0.4.2 --latest 0.4.2 --platform windows-x64 | Out-Null
    New-Item -ItemType Directory -Force (Join-Path $Prefix 'logs') | Out-Null
    $launcher = Start-Process ping -ArgumentList '-n', '6', '127.0.0.1' -PassThru -WindowStyle Hidden
    $line = "start `"`" /b powershell -NoProfile -ExecutionPolicy Bypass -File installer\install.ps1 update -Channel stable -Wait $($launcher.Id) > logs\islands.log 2>&1"
    Start-Process cmd -ArgumentList "/c $line" -WorkingDirectory $Prefix -WindowStyle Hidden
    foreach ($try in 1..80) {
      Start-Sleep -Milliseconds 500
      if ((Test-Path "$Prefix.previous") -and (Test-Path (Join-Path $Prefix 'installed.yaml')) -and
          (Record)['version'] -eq '0.4.2' -and -not (Test-Path "$Prefix.lock")) { break }
    }
    $said = Get-Content (Join-Path $Prefix 'logs\islands.log') -ErrorAction SilentlyContinue | Out-String
    (Record)['version'] | Should -Be '0.4.2' -Because $said
  }

  It 'rolls back' {
    Run @() | Out-Null
    Run @('-Version', '0.4.2') | Out-Null
    (Record)['version'] | Should -Be '0.4.2'
    $back = Run @('rollback')
    $back.Code | Should -Be 0 -Because $back.Text
    (Record)['version'] | Should -Be '0.4.1'
  }

  It 'leaves everything where it was when a file is held open' {
    Run @() | Out-Null
    $program = Join-Path $Prefix 'cartridges\sound'
    New-Item -ItemType Directory -Path $program | Out-Null
    $file = Join-Path $program 'manifest.yaml'
    Set-Content $file 'name: sound'
    $held = [System.IO.File]::Open($file, 'Open', 'Read', 'None')
    try { $refused = Run @('-Version', '0.4.2') } finally { $held.Close() }
    $refused.Code | Should -Not -Be 0
    (Record)['version'] | Should -Be '0.4.1'
    Get-Content $file | Should -Be 'name: sound'
    Test-Path "$Prefix.lock" | Should -BeFalse
    Test-Path "$Prefix.next" | Should -BeFalse
    $done = Run @('-Version', '0.4.2')
    $done.Code | Should -Be 0 -Because $done.Text
    Get-Content $file | Should -Be 'name: sound'
  }

  It 'makes good an update that was killed between its moves' {
    Run @() | Out-Null
    $program = Join-Path $Prefix 'cartridges\sound'
    New-Item -ItemType Directory -Path $program | Out-Null
    Set-Content (Join-Path $program 'manifest.yaml') 'name: sound'
    Set-Content (Join-Path $Prefix '.moving') ''
    [System.IO.Directory]::Move($Prefix, "$Prefix.previous")
    $done = Run @('-Version', '0.4.2')
    $done.Code | Should -Be 0 -Because $done.Text
    Get-Content (Join-Path $program 'manifest.yaml') | Should -Be 'name: sound'
    New-Item -ItemType Directory -Path (Join-Path "$Prefix.previous" 'recordings') | Out-Null
    Set-Content (Join-Path "$Prefix.previous" 'recordings\take.wav') 'mine'
    Set-Content (Join-Path "$Prefix.previous" '.moving') ''
    (Run @('update', '-Channel', 'latest')).Text.Trim() | Should -Be 'up to date 0.4.2'
    Get-Content (Join-Path $Prefix 'recordings\take.wav') | Should -Be 'mine'
    Test-Path (Join-Path "$Prefix.previous" '.moving') | Should -BeFalse
  }

  It 'takes over the lock of an installer that is gone' {
    New-Item -ItemType Directory -Path "$Prefix.lock" | Out-Null
    $gone = Start-Process -FilePath cmd -ArgumentList '/c', 'exit' -PassThru -Wait
    Set-Content (Join-Path "$Prefix.lock" 'pid') $gone.Id
    (Run @()).Code | Should -Be 0
    New-Item -ItemType Directory -Path "$Prefix.lock" | Out-Null
    Set-Content (Join-Path "$Prefix.lock" 'pid') $PID
    (Run @('update')).Code | Should -Be 1
  }

  It 'refuses a wrong sum and leaves the prefix alone' {
    Run @() | Out-Null
    $sidecar = Join-Path $ForgeRoot 'ian-miller-gz\islands-packages\releases\download\0.4.2\islands-0.4.2-windows-x64.zip.sha256'
    Set-Content $sidecar (('0' * 64) + '  islands-0.4.2-windows-x64.zip')
    $refused = Run @('-Version', '0.4.2')
    $refused.Code | Should -Be 20
    (Record)['version'] | Should -Be '0.4.1'
    Test-Path "$Prefix.lock" | Should -BeFalse
  }

  It 'reports an unreached forge' {
    Run @() | Out-Null
    $env:ISLANDS_FORGE = 'http://127.0.0.1:9'
    $env:ISLANDS_API = 'http://127.0.0.1:9'
    (Run @('check')).Code | Should -Be 12
    (Run @('update')).Code | Should -Be 12
  }

  It 'refuses a channel with a version' {
    (Run @('-Channel', 'latest', '-Version', '0.4.1')).Code | Should -Be 2
    (Run @('version')).Text.Trim() | Should -Be '1.0.5'
  }
}
