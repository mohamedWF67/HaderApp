<#
  Simulate a Supabase outage for the demo, then end it.

    .\infra\scripts\simulate-db-outage.ps1 -Start   # the service's database secret points to a host that does not exist
    .\infra\scripts\simulate-db-outage.ps1 -Stop    # the real DATABASE_URL from infra\config\secrets.json is put back

  While the "outage" lasts:
    - GET /certificates/verify/{code} answers from the DynamoDB replica ("source": "replica")
    - logins and everything else that needs the database answer with an error
    - the backup sync fails and raises the cert-CertificateBackupFailed alarm
  Both functions get a new container (cold start) so they read the changed secret at once.
  Run from certificate\backend. Nothing in Supabase is touched.
#>
param([switch]$Start, [switch]$Stop)

$ErrorActionPreference = "Continue"
$Root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent   # certificate\backend
Push-Location $Root
New-Item -ItemType Directory -Force infra\build | Out-Null
if (-not $env:AWS_ACCESS_KEY_ID) { $env:AWS_ACCESS_KEY_ID = "test"; $env:AWS_SECRET_ACCESS_KEY = "test" }
function Floci { & aws --endpoint-url http://localhost:4566 --region us-east-1 @args }
$Utf8 = New-Object Text.UTF8Encoding $false
$tmp = Join-Path $Root "infra\build\secret.tmp.json"   # holds a secret: deleted straight after use

try {
  if ($Start -eq $Stop) { Write-Host "Use exactly one of -Start or -Stop" -ForegroundColor Red; return }

  if ($Start) {
    $value = [ordered]@{ DATABASE_URL = "postgresql://outage:outage@db-outage.invalid:5432/postgres" }
  } else {
    $all = Get-Content infra\config\secrets.json -Raw | ConvertFrom-Json
    $value = [ordered]@{ DATABASE_URL = $all.DATABASE_URL }
  }
  [IO.File]::WriteAllText($tmp, ($value | ConvertTo-Json), $Utf8)
  Floci secretsmanager put-secret-value --secret-id certificate-service/config --secret-string file://infra/build/secret.tmp.json | Out-Null
  if ($LASTEXITCODE -ne 0) { Write-Host "Could not update the secret" -ForegroundColor Red; return }

  # A configuration change makes Lambda start fresh containers, which load the secret again
  $stamp = Get-Date -Format "HH:mm:ss"
  foreach ($fn in "certificate-service", "certificate-backup") {
    Floci lambda update-function-configuration --function-name $fn `
      --description "$(if ($Start) { 'DB outage simulation' } else { 'normal' }) since $stamp" --cli-read-timeout 300 | Out-Null
  }
  if ($Start) {
    Write-Host "Outage simulated. Verify a certificate now: the answer includes ""source"": ""replica""." -ForegroundColor Yellow
    Write-Host "End it with: .\infra\scripts\simulate-db-outage.ps1 -Stop" -ForegroundColor Yellow
  } else {
    Write-Host "Outage over: the real DATABASE_URL is back." -ForegroundColor Green
  }
} finally {
  Remove-Item $tmp -ErrorAction SilentlyContinue
  Pop-Location
}
