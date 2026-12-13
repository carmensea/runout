param([string]$Command)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

function Invoke-RunoutCompose {
    $ErrorActionPreference = 'Continue'
    & $dockerPath compose -f "$env:RUNOUT_INSTALL_DIR\source\selfhost\compose.yaml" `
        --env-file "$env:RUNOUT_INSTALL_DIR\.env.settings" --env-file "$env:RUNOUT_INSTALL_DIR\.env.secrets" @args
}

function Show-BackupStatus {
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if (Test-Path -LiteralPath 'backups' -PathType Container) {
        $backups = Get-ChildItem -LiteralPath 'backups' -Directory | Sort-Object -Property Name -Descending
        foreach ($backup in $backups) {
            if (($backup.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                $backup.Name -cnotmatch '\A([0-9]{8}T[0-9]{6}Z)(-before-rollback)?\z') {
                continue
            }
            try {
                $stamp = [DateTime]::ParseExact($Matches[1], 'yyyyMMddTHHmmssZ',
                    [Globalization.CultureInfo]::InvariantCulture, $styles)
            } catch {
                if ($_.Exception.GetBaseException() -is [FormatException]) { continue }
                throw
            }
            $age = [Math]::Max(0, [Math]::Floor(([DateTime]::UtcNow - $stamp).TotalDays))
            Write-Output "Newest backup: $($backup.Name) ($age days old)"
            return
        }
    }
    Write-Output 'Newest backup: none'
}

function Show-RunoutStatus {
    $PSNativeCommandUseErrorActionPreference = $false
    $docker = Get-Command docker -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $docker) { throw 'Open Docker Desktop and make sure docker is available, then retry.' }
    $dockerPath = $docker.Source

    $version = 'unknown'
    if (Test-Path -LiteralPath '.runout-version' -PathType Leaf) {
        $version = (Get-Content -LiteralPath '.runout-version') -join "`n"
    }
    Write-Output "Runout version: $version"
    Invoke-RunoutCompose ps 2>$null

    $endpoint = (Invoke-RunoutCompose port app 3000 2>$null) -join "`n"
    $port = '3000'
    if ($LASTEXITCODE -eq 0 -and $endpoint -cmatch ':([0-9]+)\z') {
        $port = $Matches[1]
    } elseif (Test-Path -LiteralPath '.env.settings' -PathType Leaf) {
        $saved = Get-Content -LiteralPath '.env.settings' |
            Where-Object { $_ -cmatch '^RUNOUT_PORT=' } | Select-Object -Last 1
        if ($saved -cmatch '^RUNOUT_PORT=([0-9]+)\z') { $port = $Matches[1] }
    }
    Write-Output "Runout URL: http://localhost:$port"
    Show-BackupStatus
    if (Test-Path -LiteralPath 'previous' -PathType Container) {
        Write-Output 'Rollback available: yes'
    } else {
        Write-Output 'Rollback available: no'
    }

    $container = @(Invoke-RunoutCompose ps --status running --quiet app 2>$null)
    if ($LASTEXITCODE -ne 0 -or $container.Count -ne 1) { exit 1 }

    $ErrorActionPreference = 'Continue'
    $health = (& $dockerPath inspect --format '{{.State.Health.Status}}' $container[0] 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0 -or $health -cne 'healthy') { exit 1 }
}

try {
    if ($Command -ne 'status' -or $args.Count -ne 0) { throw 'Usage: runout.cmd status' }
    if (-not $env:RUNOUT_INSTALL_DIR) { throw 'Run this command through the installed runout.cmd wrapper.' }
    $names = 'COMPOSE_PROJECT_NAME', 'RUNOUT_PROJECT', 'RUNOUT_PORT', 'RUNOUT_IMAGE'
    $environment = @{}
    foreach ($name in $names) {
        $environment[$name] = [Environment]::GetEnvironmentVariable($name)
    }

    Push-Location -LiteralPath $env:RUNOUT_INSTALL_DIR
    try {
        foreach ($name in $names) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        Show-RunoutStatus
    } finally {
        Pop-Location
        foreach ($name in $names) {
            if ($null -ne $environment[$name]) {
                [Environment]::SetEnvironmentVariable($name, $environment[$name])
            }
        }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
