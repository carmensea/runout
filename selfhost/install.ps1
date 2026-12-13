param(
    [string]$Ref = 'main',
    [string]$Dir = (Join-Path $env:USERPROFILE 'runout'),
    [int]$Port = 3000,
    [switch]$NoStart,
    [switch]$InstallDocker
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

function Test-DockerEngine {
    param([string]$DockerPath, [int]$Timeout)

    $probe = New-Object System.Diagnostics.Process
    try {
        $probe.StartInfo.FileName = $DockerPath
        $probe.StartInfo.Arguments = 'info'
        $probe.StartInfo.UseShellExecute = $false
        $probe.StartInfo.CreateNoWindow = $true
        $probe.StartInfo.RedirectStandardOutput = $true
        $probe.StartInfo.RedirectStandardError = $true
        [void]$probe.Start()
        # Drain both streams so a full pipe cannot stall the probe.
        [void]$probe.StandardOutput.ReadToEndAsync()
        [void]$probe.StandardError.ReadToEndAsync()
        if ($probe.WaitForExit($Timeout)) {
            return ($probe.ExitCode -eq 0)
        }
        try {
            $probe.Kill()
        } catch [InvalidOperationException] {
            if (-not $probe.HasExited) { throw }
        }
        return $false
    } finally {
        $probe.Dispose()
    }
}

function Wait-DockerEngine {
    param([string]$DockerPath)

    if (Test-DockerEngine $DockerPath 3000) { return }

    $desktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
    if (Test-Path -LiteralPath $desktop -PathType Leaf) {
        try {
            Start-Process -FilePath $desktop
        } catch {
            Write-Host 'Open Docker Desktop from the Start menu.'
        }
    }
    Write-Host 'Waiting up to 120 seconds for Docker Desktop to start.'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    for ($nextProbe = 3000; $nextProbe -lt 120000; $nextProbe += 3000) {
        $delay = $nextProbe - $clock.ElapsedMilliseconds
        if ($delay -gt 0) { Start-Sleep -Milliseconds $delay }
        $remaining = 120000 - $clock.ElapsedMilliseconds
        if ($remaining -le 0) { break }
        if (Test-DockerEngine $DockerPath ([Math]::Min(3000, $remaining))) { return }
    }
    throw 'Docker is not ready. Open Docker Desktop, wait for Engine running, make sure docker info works, then retry.'
}

function Invoke-RunoutCompose {
    # Windows PowerShell can turn redirected native stderr into error records.
    # Check Docker's exit code at each call site.
    $ErrorActionPreference = 'Continue'
    & $dockerPath compose -f "$env:RUNOUT_INSTALL_DIR\source\selfhost\compose.yaml" `
        --env-file "$env:RUNOUT_INSTALL_DIR\.env.settings" --env-file "$env:RUNOUT_INSTALL_DIR\.env.secrets" @args
}

function New-RandomHex {
    param([int]$Length)

    $bytes = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
        return [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    } finally {
        $rng.Dispose()
    }
}

function Get-RegularItem {
    param([string]$Path, [switch]$Directory)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $item) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($item.PSIsContainer -ne $Directory.IsPresent)) {
            throw "Unexpected file type at $Path. Choose a regular file or directory as appropriate."
        }
        return $item
    }
}

function Assert-PrivateAccess {
    param([string]$Path)

    $acl = Get-Acl -LiteralPath $Path
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $allowedSids) {
            throw "Additional Windows permissions remain on $Path. Remove access for other users and retry."
        }
    }
}

function Save-EnvFile {
    param([string]$Name, [string]$Contents)

    $staged = Join-Path $lock $Name
    $text = ($Contents -replace '\r\n', "`n") + "`n"
    [IO.File]::WriteAllText($staged, $text, (New-Object System.Text.UTF8Encoding($false)))
    [IO.File]::Move($staged, (Join-Path $Dir $Name))
}

function Initialize-RunoutSettings {
    $settingsPath = Join-Path $Dir '.env.settings'
    $secretsPath = Join-Path $Dir '.env.secrets'
    $settings = Get-RegularItem $settingsPath
    $secrets = Get-RegularItem $secretsPath
    if ($null -ne $settings) { Assert-PrivateAccess $settingsPath }
    if ($null -ne $secrets) { Assert-PrivateAccess $secretsPath }

    if ($null -eq $settings) {
        Save-EnvFile '.env.settings' @"
RUNOUT_PROJECT=runout-$(New-RandomHex 16)
RUNOUT_PORT=$Port
RUNOUT_IMAGE=
RUNOUT_MODE=personal
RUNOUT_PASSKEYS_ENABLED=true

LASTFM_API_KEY=
LASTFM_SHARED_SECRET=
LASTFM_ALLOWED_USERNAME=
LASTFM_LOVED_IMPORT_ENABLED=false

SPOTIFY_CLIENT_ID=
SPOTIFY_CLIENT_SECRET=
SPOTIFY_INGESTION_ENABLED=false
SPOTIFY_PLAYLIST_IMPORT_ENABLED=false
SPOTIFY_HISTORY_IMPORT_ENABLED=true
LISTENBRAINZ_INGESTION_ENABLED=false
LISTENBRAINZ_IMPORT_ENABLED=true
NAVIDROME_INGESTION_ENABLED=false
SCROBBLER_INGESTION_ENABLED=false
METADATA_ENRICHMENT_ENABLED=false
CATALOGUE_DECISIONS_ENABLED=false
"@
    }

    if ($null -eq $secrets) {
        Save-EnvFile '.env.secrets' @"
SECRET_KEY_BASE=$(New-RandomHex 64)
ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=$(New-RandomHex 32)
ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=$(New-RandomHex 32)
ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=$(New-RandomHex 32)
RUNOUT_DB_PASSWORD=$(New-RandomHex 32)
"@
    }
}

function Install-RunoutSource {
    param([string]$Source)

    $sourceItem = Get-RegularItem $Source -Directory
    $helper = Join-Path $Source 'selfhost\runout-helper.ps1'
    if ($null -eq $sourceItem -or $null -eq (Get-RegularItem $helper)) {
        $zip = Join-Path $lock 'source.zip'
        $expanded = Join-Path $lock 'expanded'
        $protocol = [Net.ServicePointManager]::SecurityProtocol
        try {
            if ($PSVersionTable.PSVersion.Major -eq 5) {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor $protocol
            }
            Invoke-WebRequest -UseBasicParsing -Uri "https://codeload.github.com/carmensea/runout/zip/$Ref" -OutFile $zip
        } finally {
            [Net.ServicePointManager]::SecurityProtocol = $protocol
        }
        Expand-Archive -LiteralPath $zip -DestinationPath $expanded
        $entries = @(Get-ChildItem -LiteralPath $expanded -Force)
        if ($entries.Count -ne 1 -or -not $entries[0].PSIsContainer) {
            throw 'Expected one top-level folder in the Runout source archive.'
        }
        $checkout = $entries[0].FullName
        Assert-RunoutSource $checkout
        $downloadedHelper = Join-Path $checkout 'selfhost\runout-helper.ps1'
        if (-not (Test-Path -LiteralPath $downloadedHelper -PathType Leaf)) {
            throw 'Choose a source ref that includes selfhost/runout-helper.ps1.'
        }
        if ($null -eq $sourceItem) {
            [IO.Directory]::Move($checkout, $Source)
        } else {
            # Add status support to a saved source tree without replacing it.
            [IO.File]::Move($downloadedHelper, $helper)
        }
    }
}

function Assert-RunoutSource {
    param([string]$Source)

    foreach ($name in 'Dockerfile', 'selfhost\compose.yaml', 'selfhost\configure.sh') {
        if (-not (Test-Path -LiteralPath (Join-Path $Source $name) -PathType Leaf)) {
            throw "The Runout source is missing $name. Choose a ref with the self-host files."
        }
    }
}

function Install-RunoutWrapper {
    $wrapper = @'
@echo off
rem runout-wrapper windows v1
setlocal DisableDelayedExpansion
set "RUNOUT_INSTALL_DIR=%~dp0"
set "RUNOUT_INSTALL_DIR=%RUNOUT_INSTALL_DIR:~0,-1%"
set "COMPOSE_PROJECT_NAME="
set "RUNOUT_PROJECT="
set "RUNOUT_PORT="
set "RUNOUT_IMAGE="
cd /d "%RUNOUT_INSTALL_DIR%"
if errorlevel 1 exit /b 1
if /i "%~1"=="status" goto status
if /i "%~1"=="backup" goto coming_soon
if /i "%~1"=="upgrade" goto coming_soon
if /i "%~1"=="rollback" goto coming_soon
if /i "%~1"=="uninstall" goto coming_soon
docker compose -f "%RUNOUT_INSTALL_DIR%\source\selfhost\compose.yaml" --env-file "%RUNOUT_INSTALL_DIR%\.env.settings" --env-file "%RUNOUT_INSTALL_DIR%\.env.secrets" %*
exit /b %errorlevel%

:status
powershell -NoProfile -ExecutionPolicy Bypass -File "%RUNOUT_INSTALL_DIR%\source\selfhost\runout-helper.ps1" %*
exit /b %errorlevel%

:coming_soon
echo Coming soon on Windows.
exit /b 1
'@
    $wrapper = ($wrapper -replace '\r?\n', "`r`n") + "`r`n"
    $path = Join-Path $Dir 'runout.cmd'
    if ($null -eq (Get-RegularItem $path)) {
        $staged = Join-Path $lock 'runout.cmd'
        [IO.File]::WriteAllText($staged, $wrapper, [Text.Encoding]::ASCII)
        [IO.File]::Move($staged, $path)
    } elseif ([Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($path)) -cne $wrapper) {
        Write-Host 'To get the new wrapper, move your existing runout.cmd aside and rerun the installer.'
    }
}

function Test-RunoutPortInUse {
    param([int]$Number)

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connection = $client.ConnectAsync([Net.IPAddress]::Loopback, $Number)
        return ($connection.Wait(500) -and $client.Connected)
    } catch {
        # Task.Wait wraps a refused connection in an AggregateException.
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [Net.Sockets.SocketException] -and $cause.SocketErrorCode -eq 'ConnectionRefused') {
            return $false
        }
        throw "Could not check port $Number. Choose an available RUNOUT_PORT in .env.settings."
    } finally {
        $client.Dispose()
    }
}

function Start-Runout {
    $endpoint = (Invoke-RunoutCompose port app 3000 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { $endpoint = '' }
    $expected = "127.0.0.1:${savedPort}"
    $portChange = "Apply your saved port change with `"$Dir\runout.cmd`" up -d --no-build --pull never --wait."
    if (-not $endpoint) {
        if (Test-RunoutPortInUse $savedPort) {
            throw "Port $savedPort is in use. Free it or choose another RUNOUT_PORT in .env.settings."
        }
    } elseif ($endpoint -cne $expected) {
        throw "Runout currently publishes $endpoint. $portChange"
    }

    $marker = Join-Path $Dir '.images-prepared'
    if ($null -eq (Get-RegularItem $marker)) {
        $container = Invoke-RunoutCompose ps --all --quiet app 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Could not check for an existing Runout container.' }
        if (-not $container) {
            if ($image) {
                Invoke-RunoutCompose pull app
                if ($LASTEXITCODE -ne 0) { throw 'Could not pull the Runout image. Check RUNOUT_IMAGE and retry.' }
            } else {
                Invoke-RunoutCompose build app
                if ($LASTEXITCODE -ne 0) { throw 'Could not build the Runout image. Check the build output and retry.' }
            }
            Invoke-RunoutCompose pull db
            if ($LASTEXITCODE -ne 0) { throw 'Could not pull the database image. Check Docker registry access and retry.' }
        } else {
            Write-Host 'This install keeps its existing images.'
        }
        [IO.File]::WriteAllText($marker, '')
    } else {
        Write-Host 'This install keeps its existing images.'
    }

    Invoke-RunoutCompose up -d --no-build --pull never --no-recreate --wait --wait-timeout 240
    if ($LASTEXITCODE -ne 0) {
        throw "Check the service status and logs with `"$Dir\runout.cmd`" ps and `"$Dir\runout.cmd`" logs. Then retry the install."
    }
    $endpoint = (Invoke-RunoutCompose port app 3000 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the published Runout port. Check the service status.' }
    if ($endpoint -cne $expected) { throw "Runout currently publishes $endpoint. $portChange" }
    Write-Host "Runout is available at http://localhost:$savedPort"

    $setupOutput = (Invoke-RunoutCompose exec -T app bin/rails selfhost:setup_link 2>&1) -join "`n"
    $setupExitCode = $LASTEXITCODE
    if ($setupOutput) { Write-Host $setupOutput }
    if ($setupExitCode -ne 0 -and $setupOutput -cnotmatch 'selfhost: an account already exists\.') {
        throw 'Could not create the first-account setup link. Check the output above and retry.'
    }
}

function Install-Runout {
    param([ref]$ExitCode)

    if ($Ref -cnotmatch '\A(?![-/])(?!.*\.\.)[A-Za-z0-9._/-]+(?<!/)\z') {
        throw 'Choose a GitHub branch, tag, or commit SHA for -Ref.'
    }
    if ($Port -lt 1 -or $Port -gt 65535) { throw 'Choose a port from 1 to 65535.' }

    # These commands use explicit exit-code checks on both PowerShell versions.
    $PSNativeCommandUseErrorActionPreference = $false
    $docker = Get-Command docker -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $docker) {
        if (-not $InstallDocker) {
            $answer = Read-Host "Docker isn't installed. Install it now? [y/N]"
            if ($answer -notmatch '^(y|yes)$') {
                Write-Host 'Install Docker Desktop from https://www.docker.com/products/docker-desktop/ and run this installer again.'
                $ExitCode.Value = 3
                return
            }
        }
        if (-not (Get-Command winget -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host 'Download Docker Desktop from https://www.docker.com/products/docker-desktop/'
            $ExitCode.Value = 3
            return
        }
        Write-Host 'Installing Docker Desktop with winget.'
        winget install -e --id Docker.DockerDesktop
        Write-Host 'Open Docker Desktop from the Start menu, accept its terms, restart Windows if it asks, wait until it says Engine running, then open a new PowerShell window and run this installer again.'
        $ExitCode.Value = 3
        return
    }
    $dockerPath = $docker.Source
    Wait-DockerEngine $dockerPath
    # Suppress stderr without converting it into a terminating PowerShell 5.1 error.
    $ErrorActionPreference = 'Continue'
    try {
        $version = (& $dockerPath compose version --short 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0 -or $version -cnotmatch '\Av?[25]\.') {
            throw 'Install or enable the Docker Compose plugin (v2 or v5), then retry.'
        }
        $composeHelp = (& $dockerPath compose up --help 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0 -or $composeHelp -cnotmatch '--wait-timeout') {
            throw 'Update Docker Compose to a version that supports up --wait-timeout.'
        }
    } finally {
        $ErrorActionPreference = 'Stop'
    }

    $Dir = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dir))
    if ($Dir -notmatch '\A[A-Za-z]:\\.+') { throw 'Choose an install folder on a Windows drive.' }
    $Dir = $Dir.TrimEnd('\')
    $null = Get-RegularItem $Dir -Directory
    [void][IO.Directory]::CreateDirectory($Dir)
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $allowedSids = @($identity.User.Value, 'S-1-5-18', 'S-1-5-32-544')
    } finally {
        $identity.Dispose()
    }
    # Grant by SID: account names can differ from USERDOMAIN\USERNAME (Microsoft accounts).
    $userGrant = "*$($allowedSids[0]):(OI)(CI)F"
    $ErrorActionPreference = 'Continue'
    try {
        icacls $Dir /inheritance:r /grant:r $userGrant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not restrict permissions on $Dir with icacls. Check that you own the folder and retry." }
    } finally {
        $ErrorActionPreference = 'Stop'
    }
    Assert-PrivateAccess $Dir

    $lock = Join-Path $Dir '.install-lock'
    try {
        New-Item -ItemType Directory -Path $lock | Out-Null
    } catch {
        throw "Could not create $lock. Check permissions. If another install has stopped, remove its lock and retry."
    }

    try {
        $source = Join-Path $Dir 'source'
        if (Test-Path -LiteralPath $source) { Assert-RunoutSource $source }
        Install-RunoutSource $source
        Initialize-RunoutSettings
        Install-RunoutWrapper

        $environment = @{}
        $composeOverrides = 'COMPOSE_PROJECT_NAME', 'RUNOUT_PROJECT', 'RUNOUT_PORT', 'RUNOUT_IMAGE'
        $names = @('RUNOUT_INSTALL_DIR') + $composeOverrides
        foreach ($name in $names) {
            $environment[$name] = [Environment]::GetEnvironmentVariable($name)
        }

        Push-Location -LiteralPath $Dir
        try {
            $env:RUNOUT_INSTALL_DIR = $Dir
            foreach ($name in $composeOverrides) {
                Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
            }

            # Keep the resolved credentials out of installer output.
            $composeValues = Invoke-RunoutCompose config --environment 2>$null |
                Where-Object { $_ -cmatch '^RUNOUT_(PORT|IMAGE)=' }
            if ($LASTEXITCODE -ne 0) {
                throw 'Check .env.settings and .env.secrets, and update Docker Compose if config --environment is unavailable.'
            }
            $savedPort = '3000'
            $image = ''
            foreach ($line in $composeValues) {
                if ($line -cmatch '^RUNOUT_PORT=(.+)$') { $savedPort = $Matches[1] }
                if ($line -cmatch '^RUNOUT_IMAGE=(.*)$') { $image = $Matches[1] }
            }
            if ($savedPort -cnotmatch '\A[1-9][0-9]{0,4}\z' -or [int]$savedPort -gt 65535) {
                throw 'Set RUNOUT_PORT in .env.settings to a port from 1 to 65535.'
            }
            if ($portWasSpecified -and [int]$savedPort -ne $Port) {
                throw "This install uses port $savedPort. Edit RUNOUT_PORT in .env.settings to change the saved setting."
            }

            Write-Host "Runout files are in $Dir"
            Write-Host "Run commands with: $Dir\runout.cmd status"
            if ($NoStart) {
                Write-Host 'Run the installer again without -NoStart to start Runout.'
            } else {
                Start-Runout
            }
        } finally {
            Pop-Location
            foreach ($name in $names) {
                if ($null -eq $environment[$name]) {
                    Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
                } else {
                    [Environment]::SetEnvironmentVariable($name, $environment[$name])
                }
            }
        }
    } finally {
        Remove-Item -LiteralPath $lock -Recurse -Force
    }
}

# Invoke only after the complete script has been parsed.
$portWasSpecified = $PSBoundParameters.ContainsKey('Port')
$installExitCode = 0
try {
    if ($args.Count -ne 0) { throw 'Use only -Ref, -Dir, -Port, -NoStart, or -InstallDocker.' }
    Install-Runout ([ref]$installExitCode)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    $installExitCode = 1
}
# A downloaded script block runs in the caller's session. Leave it open.
if ((Test-Path Variable:PSCommandPath) -and $PSCommandPath) { exit $installExitCode }
$global:LASTEXITCODE = $installExitCode
