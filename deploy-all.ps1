<#
  deploy-all.ps1 - deploys all three Hader services to LOCAL Floci, in the right order:

    1. Registration  (services\registration\infra\deploy-registration.ps1)   - Nourhan
    2. Attendance    (services\attendance\infra\deploy-attendance.ps1)       - Mohamed Ahmed
    3. Certificates  (certificate\backend\infra\scripts\setup-floci.ps1)     - Mohamed Waleed
       Certificates goes last: it calls the other two APIs, so it needs their current API IDs.

  Run from anywhere (PowerShell):
    powershell -ExecutionPolicy Bypass -File .\deploy-all.ps1
    .\deploy-all.ps1 -Skip attendance            # skip one or more services
    .\deploy-all.ps1 -Skip registration,attendance

  Needs: Docker Desktop running with Floci, AWS CLI, Node.js/npm, and each service's own config:
    services\registration\.env, services\attendance\.env,
    certificate\backend\infra\config\env.json + secrets.json
  Each service's script runs unchanged in its own PowerShell process, so one failing stops the run
  with a clear message and the other scripts' settings never mix. Only local Floci is touched.
#>
param([ValidateSet("registration", "attendance", "certificate")][string[]]$Skip = @())

$ErrorActionPreference = "Continue"
$Repo = $PSScriptRoot
$env:AWS_ACCESS_KEY_ID = "test"; $env:AWS_SECRET_ACCESS_KEY = "test"; $env:AWS_DEFAULT_REGION = "us-east-1"
function Floci { & aws --endpoint-url http://localhost:4566 --region us-east-1 @args }
function Title($t) { Write-Host "`n############ $t" -ForegroundColor Magenta }
$results = [ordered]@{}

# ---------------------------------------------------------------- 0. Docker + Floci
Title "Checking Docker and Floci"
& docker info 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "Docker is not running. Open Docker Desktop and wait for 'Engine running'." -ForegroundColor Red; exit 1 }
Floci sts get-caller-identity --query Account --output text 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Write-Host "Floci is not answering on :4566 - starting the 'floci' container..." -ForegroundColor Yellow
  & docker start floci 2>&1 | Write-Host
  for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    Floci sts get-caller-identity --query Account --output text 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { break }
  }
  if ($LASTEXITCODE -ne 0) {
    Write-Host "Floci did not start. If Docker says the port is not available, run as admin:" -ForegroundColor Red
    Write-Host "  net stop winnat; docker start floci; net start winnat" -ForegroundColor Red
    exit 1
  }
}
& docker start floci-aws-ui 2>&1 | Out-Null   # optional web UI on :4500
Write-Host "Docker and Floci are up" -ForegroundColor Green

# ---------------------------------------------------------------- run one service's own script
function Deploy([string]$name, [string]$script) {
  if ($Skip -contains $name) { $results[$name] = "skipped"; Write-Host "`n(skipping $name)" -ForegroundColor DarkGray; return $true }
  Title "Deploying $name"
  $path = Join-Path $Repo $script
  if (-not (Test-Path $path)) { $results[$name] = "script missing"; Write-Host "Missing: $script" -ForegroundColor Red; return $false }
  $t = Get-Date
  & powershell -NoProfile -ExecutionPolicy Bypass -File $path | Out-Host   # show its output; keep only the exit code
  $ok = ($LASTEXITCODE -eq 0)
  $secs = [int]((Get-Date) - $t).TotalSeconds
  $results[$name] = if ($ok) { "deployed ($secs s)" } else { "FAILED (exit $LASTEXITCODE)" }
  if (-not $ok) { Write-Host "`n$name failed - see the red message above. Stopping here." -ForegroundColor Red }
  return $ok
}

if (-not (Deploy "registration" "services\registration\infra\deploy-registration.ps1")) { $failed = $true }
if (-not $failed -and -not (Deploy "attendance" "services\attendance\infra\deploy-attendance.ps1")) { $failed = $true }

# ---------------------------------------------------------------- keep the Certificate service pointed at the current APIs
function Get-HttpApiId([string]$name) {
  $id = Floci apigatewayv2 get-apis --query "Items[?Name=='$name'].ApiId | [0]" --output text 2>$null
  if ($id -and $id -ne "None") { return $id.Trim() } else { return $null }
}
$regId = Get-HttpApiId "hader-http-api"
$attId = Get-HttpApiId "hader-attendance-http-api"

if (-not $failed -and $regId -and $attId) {
  $envFile = Join-Path $Repo "certificate\backend\infra\config\env.json"
  if (Test-Path $envFile) {
    $cfg = Get-Content $envFile -Raw | ConvertFrom-Json
    $want = @{
      REGISTRATION_API_URL = "http://host.docker.internal:4566/execute-api/$regId/`$default"
      ATTENDANCE_API_URL   = "http://host.docker.internal:4566/execute-api/$attId/`$default"
    }
    $changed = $false
    foreach ($k in $want.Keys) {
      if ($cfg.Variables.$k -ne $want[$k]) {
        $cfg.Variables | Add-Member -NotePropertyName $k -NotePropertyValue $want[$k] -Force
        Write-Host "certificate env.json: $k -> $($want[$k])" -ForegroundColor Yellow
        $changed = $true
      }
    }
    if ($changed) {
      [IO.File]::WriteAllText($envFile, ($cfg | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    }
  }
}

if (-not $failed -and -not (Deploy "certificate" "certificate\backend\infra\scripts\setup-floci.ps1")) { $failed = $true }

# ---------------------------------------------------------------- smoke tests
$certId = Floci apigateway get-rest-apis --query "items[?name=='workshop-api'].id | [0]" --output text 2>$null
$base = "http://localhost:4566/execute-api"
$checks = @()
if ($regId) { $checks += , @("Registration  GET /health", "$base/$regId/`$default/health", 200) }
if ($attId) { $checks += , @("Attendance    GET /health", "$base/$attId/`$default/health", 200) }
if ($certId -and $certId -ne "None") { $checks += , @("Certificates  GET /certificates/verify/AAAA... (unknown code)", "$base/$certId/prod/certificates/verify/AAAAAAAAAAAAAAAAAAAA", 404) }

Title "Smoke tests (first calls can take a few seconds: cold starts)"
foreach ($c in $checks) {
  try {
    $status = (Invoke-WebRequest -Uri $c[1] -UseBasicParsing -TimeoutSec 60).StatusCode
  } catch {
    $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { "no answer" }
  }
  $ok = ($status -eq $c[2])
  Write-Host ("  {0,-62} {1,-10} {2}" -f $c[0], $status, $(if ($ok) { "OK" } else { "expected $($c[2])" })) -ForegroundColor $(if ($ok) { "Green" } else { "Yellow" })
}

# ---------------------------------------------------------------- frontend config still matches?
$front = @(
  @("shared\config.js (REGISTRATION_API)", $regId),
  @("attendance\attendance-config.js (ATTENDANCE_API)", $attId),
  @("certificate\certificate-config.js (CERTIFICATE_API)", $certId)
)
foreach ($f in $front) {
  $file = Join-Path $Repo ($f[0] -replace " \(.*", "")
  if ($f[1] -and $f[1] -ne "None" -and (Test-Path $file) -and -not (Select-String -Path $file -SimpleMatch $f[1] -Quiet)) {
    Write-Host "  NOTE: $($f[0]) does not contain the current API id $($f[1]) - update it and redeploy the website." -ForegroundColor Yellow
  }
}

# ---------------------------------------------------------------- summary
Title "Summary"
foreach ($k in $results.Keys) {
  Write-Host ("  {0,-14} {1}" -f $k, $results[$k]) -ForegroundColor $(if ($results[$k] -like "FAILED*") { "Red" } else { "Green" })
}
Write-Host "  Registration API : $base/$regId/`$default"
Write-Host "  Attendance API   : $base/$attId/`$default"
Write-Host "  Certificate API  : $base/$certId/prod"
Write-Host "  Floci UI         : http://localhost:4500`n"
if ($failed) { exit 1 } else { exit 0 }
