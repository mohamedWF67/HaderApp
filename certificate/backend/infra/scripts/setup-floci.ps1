<#
  setup-floci.ps1  -  (re)creates everything the Certificate Service needs on Floci:
    1. IAM roles + least-privilege policies (service + notifier)
    2. CloudWatch log groups (14-day retention)
    2b. SNS topics: certificate-events (issued/revoked) and certificate-alerts (alarms)
    2c. Secrets Manager (from infra\config\secrets.json): certificate-service/config (DATABASE_URL) and
        certificate-mailer/config (BREVO_API_KEY) - each function can read only its own secret
    2d. SQS: certificate-emails (+ dead-letter queue certificate-emails-dlq after 3 failed attempts)
    2e. DynamoDB: certificates-replica (copy of the certificates; verify falls back to it)
    3. Lambda functions: certificate-service, certificate-notifier (SNS subscriber),
       certificate-mailer (SQS consumer that sends the emails through Brevo),
       certificate-backup (fills the DynamoDB replica: EventBridge Scheduler every 15 min + SNS events)
    4. REST API "workshop-api" with the 7 certificate routes (+ OPTIONS), deployed to "prod"
    5. Stage throttling + access logs
    6. CloudWatch metric filters + alarms (alarms notify the certificate-alerts topic)

  Safe to run again: it reuses what already exists and only adds what's missing.
  Run from certificate\backend:   .\infra\scripts\setup-floci.ps1     (or: npm run deploy)
  Needs: Floci running, AWS CLI, npm, infra\config\env.json (settings) and infra\config\secrets.json (secrets) filled in,
         infra\policies\trust-policy.json, infra\policies\policy.json, infra\policies\notifier-policy.json, infra\policies\mailer-policy.json,
         infra\policies\backup-policy.json, infra\policies\scheduler-trust-policy.json, infra\policies\scheduler-policy.json
  First run after the switch to Secrets Manager: if infra\config\secrets.json does not exist yet, it is created
  from the DATABASE_URL / BREVO_API_KEY still in env.json, and those two are then removed from env.json.

  Folder layout (paths below are relative to certificate\backend):
    src\     Lambda / Express code (handler: src/index.handler)
    certs\   Supabase root CA, packed into the zip next to src\
    sql\     database scripts (run once in Supabase)
    infra\scripts\    this script and simulate-db-outage.ps1
    infra\policies\   IAM trust and permission policies (one per role)
    infra\config\     env.json (settings) and secrets.json (secrets), both git-ignored,
                      next to env.example.json / secrets.example.json
    infra\build\      generated: function.zip, api-url.txt, temporary files (git-ignored)
#>
param(
  [string]$Endpoint     = "http://localhost:4566",
  [string]$Region       = "us-east-1",
  [string]$FunctionName = "certificate-service",
  [string]$RoleName     = "certificate-service-role",
  [string]$NotifierName = "certificate-notifier",
  [string]$NotifierRole = "certificate-notifier-role",
  [string]$MailerName   = "certificate-mailer",
  [string]$MailerRole   = "certificate-mailer-role",
  [string]$BackupName   = "certificate-backup",
  [string]$BackupRole   = "certificate-backup-role",
  [string]$SchedRole    = "certificate-scheduler-role",
  [string]$Schedule     = "certificate-backup-every-15-min",
  [string]$ReplicaTable = "certificates-replica",
  [string]$ApiName      = "workshop-api",
  [string]$Stage        = "prod"
)

$ErrorActionPreference = "Continue"
$Root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent   # certificate\backend
Push-Location $Root
New-Item -ItemType Directory -Force infra\build | Out-Null   # generated files (git-ignored)
$Handler = "src/index.handler"
$env:AWS_ACCESS_KEY_ID = "test"; $env:AWS_SECRET_ACCESS_KEY = "test"; $env:AWS_DEFAULT_REGION = $Region
$Account  = "000000000000"
$FnArn    = "arn:aws:lambda:${Region}:${Account}:function:$FunctionName"
$RoleArn  = "arn:aws:iam::${Account}:role/$RoleName"
$LambdaLG = "/aws/lambda/$FunctionName"
$NotifierArn = "arn:aws:lambda:${Region}:${Account}:function:$NotifierName"
$NotifierRoleArn = "arn:aws:iam::${Account}:role/$NotifierRole"
$NotifierLG = "/aws/lambda/$NotifierName"
$EventsTopic = "certificate-events"
$AlertsTopic = "certificate-alerts"
$MailerRoleArn = "arn:aws:iam::${Account}:role/$MailerRole"
$MailerLG = "/aws/lambda/$MailerName"
$EmailQueue = "certificate-emails"
$EmailDlq = "certificate-emails-dlq"
$BackupArn = "arn:aws:lambda:${Region}:${Account}:function:$BackupName"
$BackupRoleArn = "arn:aws:iam::${Account}:role/$BackupRole"
$SchedRoleArn = "arn:aws:iam::${Account}:role/$SchedRole"
$BackupLG = "/aws/lambda/$BackupName"
$ApiLG    = "/aws/apigateway/$ApiName"

function Floci { & aws --endpoint-url $Endpoint --region $Region @args }
function Step($text) { Write-Host "`n== $text" -ForegroundColor Cyan }
function Ok($text)   { Write-Host "   $text" -ForegroundColor Green }
function Fail($text) { Write-Host "   $text" -ForegroundColor Red; Pop-Location; exit 1 }

# ---------------------------------------------------------------- 0. checks
Step "Checking Floci and files"
Floci sts get-caller-identity --query Account --output text | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "Cannot reach Floci at $Endpoint - is it running?" }
$SrcFiles = "index.js", "app.js", "auth.js", "db.js", "services.js", "pdf.js"
$SrcFiles += "events.js", "notifier.js", "secrets.js", "aws.js", "queue.js", "brevo.js", "mailer.js", "replica.js", "backup.js"
foreach ($f in @("infra\config\env.json", "infra\policies\trust-policy.json", "infra\policies\policy.json", "infra\policies\notifier-policy.json", "infra\policies\mailer-policy.json",
                 "infra\policies\backup-policy.json", "infra\policies\scheduler-trust-policy.json", "infra\policies\scheduler-policy.json", "package.json", "certs\prod-ca-2021.crt") + ($SrcFiles | ForEach-Object { "src\$_" })) {
  if (-not (Test-Path $f)) { Fail "Missing file: $f" }
}
Ok "Floci is up, files found"

# ---------------------------------------------------------------- 1. IAM
Step "IAM role $RoleName"
Floci iam get-role --role-name $RoleName 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci iam create-role --role-name $RoleName --assume-role-policy-document file://infra/policies/trust-policy.json | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "create-role failed" }
  Ok "role created"
} else { Ok "role already exists" }
Floci iam put-role-policy --role-name $RoleName --policy-name certificate-policy --policy-document file://infra/policies/policy.json | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "put-role-policy failed" }
Ok "least-privilege policy attached (own logs, publish to $EventsTopic, send to $EmailQueue, read its own secret, read $ReplicaTable)"

Floci iam get-role --role-name $NotifierRole 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci iam create-role --role-name $NotifierRole --assume-role-policy-document file://infra/policies/trust-policy.json | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "create-role $NotifierRole failed" }
  Ok "role $NotifierRole created"
}
Floci iam put-role-policy --role-name $NotifierRole --policy-name notifier-policy --policy-document file://infra/policies/notifier-policy.json | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "put-role-policy $NotifierRole failed" }
Ok "${NotifierRole}: own log group only (no database, no secrets)"

Floci iam get-role --role-name $MailerRole 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci iam create-role --role-name $MailerRole --assume-role-policy-document file://infra/policies/trust-policy.json | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "create-role $MailerRole failed" }
  Ok "role $MailerRole created"
}
Floci iam put-role-policy --role-name $MailerRole --policy-name mailer-policy --policy-document file://infra/policies/mailer-policy.json | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "put-role-policy $MailerRole failed" }
Ok "${MailerRole}: own logs, read $EmailQueue, read its own secret (no database)"

foreach ($r in @(@($BackupRole, "infra/policies/trust-policy.json", "backup-policy", "infra/policies/backup-policy.json", "own logs, database secret, write $ReplicaTable"),
                 @($SchedRole, "infra/policies/scheduler-trust-policy.json", "scheduler-policy", "infra/policies/scheduler-policy.json", "may only invoke $BackupName"))) {
  Floci iam get-role --role-name $r[0] 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    Floci iam create-role --role-name $r[0] --assume-role-policy-document "file://$($r[1])" | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "create-role $($r[0]) failed" }
  }
  Floci iam put-role-policy --role-name $r[0] --policy-name $r[2] --policy-document "file://$($r[3])" | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "put-role-policy $($r[0]) failed" }
  Ok "$($r[0]): $($r[4])"
}

# ---------------------------------------------------------------- 2. log groups
Step "CloudWatch log groups"
foreach ($lg in $LambdaLG, $NotifierLG, $MailerLG, $BackupLG, $ApiLG) {
  Floci logs create-log-group --log-group-name $lg 2>$null | Out-Null
  Floci logs put-retention-policy --log-group-name $lg --retention-in-days 14 | Out-Null
  Ok "$lg (14-day retention)"
}

# ---------------------------------------------------------------- 2b. SNS topics
Step "SNS topics"
$EventsArn = Floci sns create-topic --name $EventsTopic --query TopicArn --output text   # returns the existing one if it exists
$AlertsArn = Floci sns create-topic --name $AlertsTopic --query TopicArn --output text
if (-not $EventsArn -or -not $AlertsArn) { Fail "create-topic failed" }
foreach ($t in $EventsArn, $AlertsArn) {
  # Encrypt messages at rest with the AWS-managed SNS key (may be recorded only on Floci)
  Floci sns set-topic-attributes --topic-arn $t --attribute-name KmsMasterKeyId --attribute-value alias/aws/sns 2>$null | Out-Null
  Ok "$t"
}

# ---------------------------------------------------------------- 2c. Secrets Manager
Step "Secrets Manager"
$SecretName = "certificate-service/config"
$SecretKeys = "DATABASE_URL", "BREVO_API_KEY"
$Utf8 = New-Object Text.UTF8Encoding $false
$cfg = Get-Content infra\config\env.json -Raw | ConvertFrom-Json
if (-not (Test-Path infra\config\secrets.json)) {
  # First run after the switch: move the secrets out of env.json into infra\config\secrets.json (git-ignored)
  $sec = [ordered]@{}
  foreach ($k in $SecretKeys) { if ($cfg.Variables.$k) { $sec[$k] = $cfg.Variables.$k } }
  if (-not $sec.Contains("DATABASE_URL")) { Fail "infra\config\secrets.json is missing (and env.json has no DATABASE_URL to move into it)" }
  [IO.File]::WriteAllText((Join-Path $Root "infra\config\secrets.json"), ($sec | ConvertTo-Json), $Utf8)
  Ok "infra\config\secrets.json created from the secrets in env.json"
}
# One secret per function, so each can read only what it needs (least privilege)
$MailerSecret = "certificate-mailer/config"
$all = Get-Content infra\config\secrets.json -Raw | ConvertFrom-Json
function Ensure-Secret([string]$name, [string[]]$keys, [string]$description) {
  $part = [ordered]@{}
  foreach ($k in $keys) { if ($all.$k) { $part[$k] = $all.$k } }
  $tmp = "infra\build\secret.tmp.json"   # holds a secret: deleted straight after use
  [IO.File]::WriteAllText((Join-Path $Root $tmp), ($part | ConvertTo-Json), $Utf8)
  try {
    Floci secretsmanager describe-secret --secret-id $name 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
      Floci secretsmanager create-secret --name $name --description $description --secret-string file://infra/build/secret.tmp.json | Out-Null
      if ($LASTEXITCODE -ne 0) { Fail "create-secret $name failed" }
      Ok "secret $name created ($($keys -join ', '))"
    } else {
      Floci secretsmanager put-secret-value --secret-id $name --secret-string file://infra/build/secret.tmp.json | Out-Null
      if ($LASTEXITCODE -ne 0) { Fail "put-secret-value $name failed" }
      Ok "secret $name updated ($($keys -join ', '))"
    }
  } finally {
    Remove-Item (Join-Path $Root $tmp) -ErrorAction SilentlyContinue
  }
}
Ensure-Secret $SecretName @("DATABASE_URL") "Certificate Service: database connection"
Ensure-Secret $MailerSecret @("BREVO_API_KEY") "Certificate mailer: Brevo API key"

# ---------------------------------------------------------------- 2d. SQS queues
Step "SQS queues"
function Ensure-Queue([string]$name, [hashtable]$attrs) {
  $tmp = "infra\build\queue-attrs.tmp.json"
  [IO.File]::WriteAllText((Join-Path $Root $tmp), ($attrs | ConvertTo-Json -Compress), $Utf8)
  $url = Floci sqs get-queue-url --queue-name $name --query QueueUrl --output text 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $url) {
    $url = Floci sqs create-queue --queue-name $name --attributes file://infra/build/queue-attrs.tmp.json --query QueueUrl --output text
    if ($LASTEXITCODE -ne 0) {
      # Emulator may not know the encryption attribute: create without it rather than stop
      $attrs.Remove("SqsManagedSseEnabled")
      [IO.File]::WriteAllText((Join-Path $Root $tmp), ($attrs | ConvertTo-Json -Compress), $Utf8)
      $url = Floci sqs create-queue --queue-name $name --attributes file://infra/build/queue-attrs.tmp.json --query QueueUrl --output text
      if ($LASTEXITCODE -ne 0) { Fail "create-queue $name failed" }
      Write-Host "   $name created without SqsManagedSseEnabled (not supported by the emulator)" -ForegroundColor DarkYellow
    }
  } else {
    Floci sqs set-queue-attributes --queue-url $url --attributes file://infra/build/queue-attrs.tmp.json 2>$null | Out-Null
  }
  Remove-Item (Join-Path $Root $tmp) -ErrorAction SilentlyContinue
  $arn = Floci sqs get-queue-attributes --queue-url $url --attribute-names QueueArn --query Attributes.QueueArn --output text
  return @($url, $arn)
}
# Dead-letter queue: failed emails are kept 14 days for inspection
$Dlq = Ensure-Queue $EmailDlq @{ MessageRetentionPeriod = "1209600"; SqsManagedSseEnabled = "true" }
Ok "$EmailDlq (keeps failed emails 14 days, encrypted)"
# Main queue: retried up to 3 times, then moved to the DLQ; 1 day max (messages hold an email address)
$Redrive = @{ deadLetterTargetArn = $Dlq[1]; maxReceiveCount = "3" } | ConvertTo-Json -Compress
$Queue = Ensure-Queue $EmailQueue @{
  VisibilityTimeout = "60"; MessageRetentionPeriod = "86400"; SqsManagedSseEnabled = "true"; RedrivePolicy = $Redrive
}
$QueueUrl = $Queue[0]; $QueueArn = $Queue[1]
Ok "$EmailQueue -> after 3 failed attempts -> $EmailDlq (retry after 60 s, encrypted, 1 day max)"

# ---------------------------------------------------------------- 2e. DynamoDB replica table
Step "DynamoDB table $ReplicaTable"
Floci dynamodb describe-table --table-name $ReplicaTable 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci dynamodb create-table --table-name $ReplicaTable `
    --attribute-definitions "AttributeName=verificationCode,AttributeType=S" `
    --key-schema "AttributeName=verificationCode,KeyType=HASH" --billing-mode PAY_PER_REQUEST | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "create-table $ReplicaTable failed" }
  Floci dynamodb wait table-exists --table-name $ReplicaTable 2>$null
  Ok "table created (key: verificationCode, on-demand, encrypted at rest by default)"
} else { Ok "table already exists" }
# Point-in-time recovery: the replica itself can be restored to any second of the last 35 days (AWS)
Floci dynamodb update-continuous-backups --table-name $ReplicaTable `
  --point-in-time-recovery-specification PointInTimeRecoveryEnabled=true 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) { Ok "point-in-time recovery on" } else { Write-Host "   point-in-time recovery not supported here (skipped)" -ForegroundColor DarkYellow }

# Settings only in env.json: the secrets come out, the secret's name, the topic, the queue and the table go in
$changed = $false
foreach ($k in @($SecretKeys) + "SNS_ENDPOINT") {
  if ($cfg.Variables.PSObject.Properties[$k]) { $cfg.Variables.PSObject.Properties.Remove($k); $changed = $true }
}
foreach ($kv in @(@("SECRET_ID", $SecretName), @("SNS_TOPIC_ARN", $EventsArn), @("EMAIL_QUEUE_URL", $QueueUrl), @("REPLICA_TABLE", $ReplicaTable), @("FLOCI_ENDPOINT", "http://host.docker.internal:4566"))) {
  if ($cfg.Variables.($kv[0]) -ne $kv[1]) {
    $cfg.Variables | Add-Member -NotePropertyName $kv[0] -NotePropertyValue $kv[1] -Force
    $changed = $true
  }
}
if ($changed) {
  [IO.File]::WriteAllText((Join-Path $Root "infra\config\env.json"), ($cfg | ConvertTo-Json -Depth 5), $Utf8)
  Ok "infra\config\env.json now holds settings only (SECRET_ID, SNS_TOPIC_ARN, EMAIL_QUEUE_URL, REPLICA_TABLE, FLOCI_ENDPOINT; no secrets)"
}

# ---------------------------------------------------------------- 3. Lambda
Step "Lambda $FunctionName"
$Needed = "serverless-http", "@aws-sdk\client-sns", "@aws-sdk\client-secrets-manager", "@aws-sdk\client-sqs", "@aws-sdk\client-dynamodb"
if ($Needed | Where-Object { -not (Test-Path "node_modules\$_") }) {
  Write-Host "   installing npm packages..." -ForegroundColor DarkGray
  & npm install --omit=dev --no-audit --no-fund | Out-Null
  if ($Needed | Where-Object { -not (Test-Path "node_modules\$_") }) { Fail "npm install failed" }
}
# Build the zip from a clean copy, leaving out parts of packages Lambda never loads
# (pdf-lib ships browser bundles + sources; Node only uses its cjs folder) -> much smaller upload.
$Build = Join-Path $env:TEMP "certificate-build"
Remove-Item $Build -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $Build | Out-Null
New-Item -ItemType Directory (Join-Path $Build "src") | Out-Null
Copy-Item ($SrcFiles | ForEach-Object { "src\$_" }) (Join-Path $Build "src")   # server.js (local only) is left out
Copy-Item package.json $Build
Copy-Item certs, node_modules $Build -Recurse
foreach ($d in "pdf-lib\dist", "pdf-lib\es", "pdf-lib\src", "pdf-lib\ts3.4", "@pdf-lib\standard-fonts\dist", "@pdf-lib\upng\dist") {
  Remove-Item (Join-Path $Build "node_modules\$d") -Recurse -Force -ErrorAction SilentlyContinue
}
$Zip = "infra\build\function.zip"
Remove-Item $Zip -ErrorAction SilentlyContinue
& tar -a -c -f $Zip -C $Build src package.json certs node_modules
Remove-Item $Build -Recurse -Force -ErrorAction SilentlyContinue
if (-not (Test-Path $Zip)) { Fail "could not create $Zip" }
Ok ("$Zip built ({0:N1} MB)" -f ((Get-Item $Zip).Length / 1MB))

# Floci restarts the function's container on every code change, which can take longer than the
# AWS CLI's default 60 s read timeout. Wait longer, then confirm the update really finished.
function Wait-Function([string]$fn = $FunctionName) {
  for ($i = 0; $i -lt 40; $i++) {
    $status = Floci lambda get-function-configuration --function-name $fn --query "LastUpdateStatus" --output text 2>$null
    if ($LASTEXITCODE -eq 0 -and $status -in @("Successful", "None", "null", "")) { return $true }
    if ($status -eq "Failed") { return $false }
    Start-Sleep -Seconds 3
  }
  return $false
}

Floci lambda get-function --function-name $FunctionName 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci lambda create-function --function-name $FunctionName --runtime nodejs20.x --handler $Handler `
    --role $RoleArn --zip-file fileb://infra/build/function.zip --timeout 10 --memory-size 256 `
    --environment file://infra/config/env.json --cli-read-timeout 300 | Out-Null
  if ($LASTEXITCODE -ne 0 -and -not (Wait-Function)) { Fail "create-function failed" }
  Ok "function created"
} else {
  Floci lambda update-function-code --function-name $FunctionName --zip-file fileb://infra/build/function.zip --cli-read-timeout 300 | Out-Null
  if ($LASTEXITCODE -ne 0) { Write-Host "   upload slow to answer - checking whether it finished..." -ForegroundColor DarkYellow }
  if (-not (Wait-Function)) { Fail "update-function-code did not finish" }
  Ok "function code updated"
  Floci lambda update-function-configuration --function-name $FunctionName --role $RoleArn --handler $Handler `
    --environment file://infra/config/env.json --timeout 10 --memory-size 256 --cli-read-timeout 300 | Out-Null
  if ($LASTEXITCODE -ne 0 -and -not (Wait-Function)) { Fail "update-function-configuration failed" }
  if (-not (Wait-Function)) { Fail "settings update did not finish" }
  Ok "function settings updated (handler $Handler, env.json, role, timeout)"
}

# Cap how far the function can scale during a flood: limits cost and Supabase connections (threat 6)
Floci lambda put-function-concurrency --function-name $FunctionName --reserved-concurrent-executions 20 | Out-Null
if ($LASTEXITCODE -eq 0) { Ok "reserved concurrency: 20 (flood cap)" } else { Write-Host "   concurrency cap not set" -ForegroundColor DarkYellow }

# ---------------------------------------------------------------- 3b. notifier Lambda + SNS subscriptions
Step "Lambda $NotifierName (SNS subscriber)"
Floci lambda get-function --function-name $NotifierName 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci lambda create-function --function-name $NotifierName --runtime nodejs20.x --handler src/notifier.handler `
    --role $NotifierRoleArn --zip-file fileb://infra/build/function.zip --timeout 10 --memory-size 128 --cli-read-timeout 300 | Out-Null
  if ($LASTEXITCODE -ne 0 -and -not (Wait-Function $NotifierName)) { Fail "create-function $NotifierName failed" }
  Ok "function created (same package, handler src/notifier.handler, no environment variables)"
} else {
  Floci lambda update-function-code --function-name $NotifierName --zip-file fileb://infra/build/function.zip --cli-read-timeout 300 | Out-Null
  if (-not (Wait-Function $NotifierName)) { Fail "update-function-code $NotifierName did not finish" }
  Ok "function code updated"
}
foreach ($t in @(@("events", $EventsArn), @("alerts", $AlertsArn))) {
  Floci lambda add-permission --function-name $NotifierName --statement-id "sns-$($t[0])" `
    --action lambda:InvokeFunction --principal sns.amazonaws.com --source-arn $t[1] 2>$null | Out-Null
  $existing = Floci sns list-subscriptions-by-topic --topic-arn $t[1] --query "Subscriptions[?Endpoint=='$NotifierArn'].SubscriptionArn | [0]" --output text
  if (-not $existing -or $existing -eq "None") {
    Floci sns subscribe --topic-arn $t[1] --protocol lambda --notification-endpoint $NotifierArn | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "subscribe to $($t[1]) failed" }
  }
  Ok "$($t[1]) -> $NotifierName"
}

# ---------------------------------------------------------------- 3c. mailer Lambda + SQS trigger
Step "Lambda $MailerName (SQS consumer)"
$mailerEnv = @{ Variables = [ordered]@{
  SECRET_ID = $MailerSecret
  BREVO_SENDER_EMAIL = $cfg.Variables.BREVO_SENDER_EMAIL
  FLOCI_ENDPOINT = "http://host.docker.internal:4566"
} }
[IO.File]::WriteAllText((Join-Path $Root "infra\build\mailer-env.json"), ($mailerEnv | ConvertTo-Json -Depth 5), $Utf8)
Floci lambda get-function --function-name $MailerName 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci lambda create-function --function-name $MailerName --runtime nodejs20.x --handler src/mailer.handler `
    --role $MailerRoleArn --zip-file fileb://infra/build/function.zip --timeout 15 --memory-size 128 `
    --environment file://infra/build/mailer-env.json --cli-read-timeout 300 | Out-Null
  if ($LASTEXITCODE -ne 0 -and -not (Wait-Function $MailerName)) { Fail "create-function $MailerName failed" }
  Ok "function created (handler src/mailer.handler)"
} else {
  Floci lambda update-function-code --function-name $MailerName --zip-file fileb://infra/build/function.zip --cli-read-timeout 300 | Out-Null
  if (-not (Wait-Function $MailerName)) { Fail "update-function-code $MailerName did not finish" }
  Floci lambda update-function-configuration --function-name $MailerName --role $MailerRoleArn `
    --environment file://infra/build/mailer-env.json --timeout 15 --cli-read-timeout 300 | Out-Null
  if (-not (Wait-Function $MailerName)) { Fail "update-function-configuration $MailerName did not finish" }
  Ok "function code + settings updated"
}
Remove-Item (Join-Path $Root "infra\build\mailer-env.json") -ErrorAction SilentlyContinue
$esm = Floci lambda list-event-source-mappings --function-name $MailerName --event-source-arn $QueueArn --query "EventSourceMappings[0].UUID" --output text
if (-not $esm -or $esm -eq "None") {
  Floci lambda create-event-source-mapping --function-name $MailerName --event-source-arn $QueueArn --batch-size 1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "create-event-source-mapping failed" }
}
Ok "$EmailQueue triggers $MailerName (one email per run)"

# ---------------------------------------------------------------- 3d. backup Lambda + EventBridge schedule
Step "Lambda $BackupName (DynamoDB replica)"
$backupEnv = @{ Variables = [ordered]@{
  SECRET_ID = $SecretName
  REPLICA_TABLE = $ReplicaTable
  FLOCI_ENDPOINT = "http://host.docker.internal:4566"
} }
[IO.File]::WriteAllText((Join-Path $Root "infra\build\backup-env.json"), ($backupEnv | ConvertTo-Json -Depth 5), $Utf8)
Floci lambda get-function --function-name $BackupName 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
  Floci lambda create-function --function-name $BackupName --runtime nodejs20.x --handler src/backup.handler `
    --role $BackupRoleArn --zip-file fileb://infra/build/function.zip --timeout 60 --memory-size 256 `
    --environment file://infra/build/backup-env.json --cli-read-timeout 300 | Out-Null
  if ($LASTEXITCODE -ne 0 -and -not (Wait-Function $BackupName)) { Fail "create-function $BackupName failed" }
  Ok "function created (handler src/backup.handler)"
} else {
  Floci lambda update-function-code --function-name $BackupName --zip-file fileb://infra/build/function.zip --cli-read-timeout 300 | Out-Null
  if (-not (Wait-Function $BackupName)) { Fail "update-function-code $BackupName did not finish" }
  Floci lambda update-function-configuration --function-name $BackupName --role $BackupRoleArn `
    --environment file://infra/build/backup-env.json --timeout 60 --cli-read-timeout 300 | Out-Null
  if (-not (Wait-Function $BackupName)) { Fail "update-function-configuration $BackupName did not finish" }
  Ok "function code + settings updated"
}
Remove-Item (Join-Path $Root "infra\build\backup-env.json") -ErrorAction SilentlyContinue

# Instant updates: issued / revoked events from SNS
Floci lambda add-permission --function-name $BackupName --statement-id "sns-events" `
  --action lambda:InvokeFunction --principal sns.amazonaws.com --source-arn $EventsArn 2>$null | Out-Null
$sub = Floci sns list-subscriptions-by-topic --topic-arn $EventsArn --query "Subscriptions[?Endpoint=='$BackupArn'].SubscriptionArn | [0]" --output text
if (-not $sub -or $sub -eq "None") {
  Floci sns subscribe --topic-arn $EventsArn --protocol lambda --notification-endpoint $BackupArn | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "subscribe $BackupName to $EventsTopic failed" }
}
Ok "$EventsTopic -> $BackupName (issued / revoked copied at once)"

# Full sync every 15 minutes: EventBridge Scheduler, through a role that may only invoke this function
[IO.File]::WriteAllText((Join-Path $Root "infra\build\schedule-target.tmp.json"), (@{ Arn = $BackupArn; RoleArn = $SchedRoleArn } | ConvertTo-Json -Compress), $Utf8)
$schedArgs = @("--name", $Schedule, "--schedule-expression", "rate(15 minutes)", "--flexible-time-window", "Mode=OFF", "--target", "file://infra/build/schedule-target.tmp.json")
Floci scheduler get-schedule --name $Schedule 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Floci scheduler create-schedule @schedArgs | Out-Null } else { Floci scheduler update-schedule @schedArgs | Out-Null }
if ($LASTEXITCODE -ne 0) { Fail "EventBridge schedule $Schedule failed" }
Remove-Item (Join-Path $Root "infra\build\schedule-target.tmp.json") -ErrorAction SilentlyContinue
Ok "EventBridge Scheduler: $Schedule -> $BackupName"

# Fill the replica now instead of waiting up to 15 minutes
Floci lambda invoke --function-name $BackupName --cli-read-timeout 120 infra\build\backup-result.tmp.json | Out-Null
if ($LASTEXITCODE -eq 0 -and (Test-Path infra\build\backup-result.tmp.json)) { Ok "first sync: $(Get-Content infra\build\backup-result.tmp.json -Raw)" }
else { Write-Host "   first sync did not finish now; the schedule will run it" -ForegroundColor DarkYellow }
Remove-Item infra\build\backup-result.tmp.json -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- 4. REST API
Step "REST API $ApiName"
$Api = Floci apigateway get-rest-apis --query "items[?name=='$ApiName'].id | [0]" --output text
if (-not $Api -or $Api -eq "None") {
  $Api = Floci apigateway create-rest-api --name $ApiName --endpoint-configuration types=REGIONAL --query id --output text
  if ($LASTEXITCODE -ne 0) { Fail "create-rest-api failed" }
  Ok "API created: $Api"
} else { Ok "API already exists: $Api" }

function Get-ResId([string]$path) {
  $id = Floci apigateway get-resources --rest-api-id $Api --limit 500 --query "items[?path=='$path'].id | [0]" --output text
  if ($id -and $id -ne "None") { return $id }
  return $null
}
function Ensure-Res([string]$parentPath, [string]$part) {
  $path = if ($parentPath -eq "/") { "/$part" } else { "$parentPath/$part" }
  $id = Get-ResId $path
  if (-not $id) {
    $parent = Get-ResId $parentPath
    $id = Floci apigateway create-resource --rest-api-id $Api --parent-id $parent --path-part $part --query id --output text
    Ok "resource $path"
  }
  return $id
}
$Uri = "arn:aws:apigateway:${Region}:lambda:path/2015-03-31/functions/$FnArn/invocations"
function Ensure-Method([string]$resId, [string]$path, [string]$method) {
  Floci apigateway get-method --rest-api-id $Api --resource-id $resId --http-method $method 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    Floci apigateway put-method --rest-api-id $Api --resource-id $resId --http-method $method --authorization-type NONE | Out-Null
  }
  Floci apigateway put-integration --rest-api-id $Api --resource-id $resId --http-method $method `
    --type AWS_PROXY --integration-http-method POST --uri $Uri | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "integration failed for $method $path" }
}

$certs  = Ensure-Res "/" "certificates"
$me     = Ensure-Res "/certificates" "me"
$id     = Ensure-Res "/certificates" "{id}"
[void](Ensure-Res "/certificates" "eligibility")
$elig   = Ensure-Res "/certificates/eligibility" "{workshopId}"
[void](Ensure-Res "/certificates" "verify")
$verify = Ensure-Res "/certificates/verify" "{code}"
$revoke = Ensure-Res "/certificates/{id}" "revoke"
[void](Ensure-Res "/certificates" "workshop")
$wsList = Ensure-Res "/certificates/workshop" "{workshopId}"

$routes = @(
  @($certs,  "/certificates",                          "POST"),
  @($me,     "/certificates/me",                       "GET"),
  @($id,     "/certificates/{id}",                     "GET"),
  @($elig,   "/certificates/eligibility/{workshopId}", "GET"),
  @($verify, "/certificates/verify/{code}",            "GET"),
  @($revoke, "/certificates/{id}/revoke",              "PATCH"),   # organizer of the workshop
  @($wsList, "/certificates/workshop/{workshopId}",    "GET")      # organizer of the workshop
)
foreach ($r in $routes) {
  Ensure-Method $r[0] $r[1] $r[2]
  Ensure-Method $r[0] $r[1] "OPTIONS"     # CORS preflight, answered by the Lambda
  Ok "$($r[2]) $($r[1])  (+ OPTIONS)"
}

Floci lambda add-permission --function-name $FunctionName --statement-id "apigw-$Api" `
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com `
  --source-arn "arn:aws:execute-api:${Region}:${Account}:$Api/*/*/certificates*" 2>$null | Out-Null
Ok "API Gateway allowed to invoke the Lambda"

Floci apigateway create-deployment --rest-api-id $Api --stage-name $Stage | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "create-deployment failed" }
Ok "deployed to stage '$Stage'"

# ---------------------------------------------------------------- 5. stage settings
Step "Stage throttling + access logs"
$fmt = '{\"requestId\":\"$context.requestId\",\"ip\":\"$context.identity.sourceIp\",\"method\":\"$context.httpMethod\",\"path\":\"$context.resourcePath\",\"status\":\"$context.status\"}'
@"
[
  { "op": "replace", "path": "/*/*/throttling/rateLimit",  "value": "50" },
  { "op": "replace", "path": "/*/*/throttling/burstLimit", "value": "100" },
  { "op": "replace", "path": "/~1certificates~1verify~1{code}/GET/throttling/rateLimit",  "value": "5" },
  { "op": "replace", "path": "/~1certificates~1verify~1{code}/GET/throttling/burstLimit", "value": "10" },
  { "op": "replace", "path": "/accessLogSettings/destinationArn", "value": "arn:aws:logs:${Region}:${Account}:log-group:$ApiLG" },
  { "op": "replace", "path": "/accessLogSettings/format", "value": "$fmt" }
]
"@ | Set-Content -Encoding ascii infra\build\stage-patch.json
Floci apigateway update-stage --rest-api-id $Api --stage-name $Stage --patch-operations file://infra/build/stage-patch.json | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "   stage settings failed (API still works)" -ForegroundColor DarkYellow }
else { Ok "50 req/s overall, 5 req/s on verify; access logs -> $ApiLG" }

# ---------------------------------------------------------------- 6. metric filters + alarms
Step "CloudWatch metric filters + alarms"
$filters = @(
  @("CertificateAccessDenied", '{ $.event = "certificate_access_denied" }', 5,  "5+ attempts to open other users' certificates in 5 min (threat 3)"),
  @("CertificateRoleDenied",   '{ $.event = "role_denied" }',               10, "10+ wrong-role requests in 5 min (threat 2)"),
  @("CertificateVerifyFailed", '{ $.event = "certificate_verify_failed" }', 20, "20+ failed verifications in 5 min - code guessing? (threat 4)"),
  @("CertificateAuthFailed",   '{ $.event = "auth_failed" }',               20, "20+ invalid logins in 5 min (threat 2)"),
  @("CertificateRateLimited",  '{ $.event = "rate_limited" }',              20, "20+ requests refused by the rate limiter in 5 min - flood or code guessing (threats 4, 6)"),
  @("OrganizerAccessDenied",   '{ $.event = "organizer_access_denied" }',   5,  "5+ organizer requests on workshops they do not own in 5 min (threat 3)"),
  @("CertificateRevoked",      '{ $.event = "certificate_revoked" }',       10, "10+ certificates revoked in 5 min - misuse of an organizer account?")
)
foreach ($f in $filters) {
  Floci logs put-metric-filter --log-group-name $LambdaLG --filter-name $f[0] --filter-pattern $f[1] `
    --metric-transformations "metricName=$($f[0]),metricNamespace=Certificates,metricValue=1" | Out-Null
  Floci cloudwatch put-metric-alarm --alarm-name "cert-$($f[0])" --namespace Certificates --metric-name $f[0] `
    --statistic Sum --period 300 --evaluation-periods 1 --threshold $f[2] `
    --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching `
    --alarm-actions $AlertsArn --alarm-description $f[3] | Out-Null
  if ($LASTEXITCODE -eq 0) { Ok "$($f[0]) -> alarm at $($f[2]) in 5 min" } else { Write-Host "   $($f[0]) failed" -ForegroundColor DarkYellow }
}

# Alarms on the Lambda's own metrics: crashes and hitting the concurrency cap (threat 6)
foreach ($m in @(@("Errors", 1, "certificate Lambda errors (crashes / 500s)"), @("Throttles", 1, "certificate Lambda hit its concurrency cap - possible flood (threat 6)"))) {
  Floci cloudwatch put-metric-alarm --alarm-name "cert-Lambda$($m[0])" --namespace AWS/Lambda --metric-name $m[0] `
    --dimensions "Name=FunctionName,Value=$FunctionName" --statistic Sum --period 300 --evaluation-periods 1 `
    --threshold $m[1] --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching `
    --alarm-actions $AlertsArn --alarm-description $m[2] | Out-Null
  if ($LASTEXITCODE -eq 0) { Ok "Lambda $($m[0]) -> alarm at $($m[1]) in 5 min" } else { Write-Host "   Lambda $($m[0]) alarm failed" -ForegroundColor DarkYellow }
}

# Email delivery: failures in the mailer's log, and anything landing in the dead-letter queue
Floci logs put-metric-filter --log-group-name $MailerLG --filter-name CertificateEmailFailed --filter-pattern '{ $.event = "email_failed" }' `
  --metric-transformations "metricName=CertificateEmailFailed,metricNamespace=Certificates,metricValue=1" | Out-Null
Floci cloudwatch put-metric-alarm --alarm-name "cert-CertificateEmailFailed" --namespace Certificates --metric-name CertificateEmailFailed `
  --statistic Sum --period 300 --evaluation-periods 1 --threshold 3 --comparison-operator GreaterThanOrEqualToThreshold `
  --treat-missing-data notBreaching --alarm-actions $AlertsArn --alarm-description "3+ failed email attempts in 5 min (Brevo down or rejecting)" | Out-Null
if ($LASTEXITCODE -eq 0) { Ok "CertificateEmailFailed -> alarm at 3 in 5 min" }
Floci cloudwatch put-metric-alarm --alarm-name "cert-EmailDeadLetters" --namespace AWS/SQS --metric-name ApproximateNumberOfMessagesVisible `
  --dimensions "Name=QueueName,Value=$EmailDlq" --statistic Maximum --period 300 --evaluation-periods 1 --threshold 1 `
  --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching --alarm-actions $AlertsArn `
  --alarm-description "An email failed 3 times and is in the dead-letter queue" | Out-Null
if ($LASTEXITCODE -eq 0) { Ok "EmailDeadLetters -> alarm when the DLQ is not empty" }

# Backups: any failed sync raises an alarm
Floci logs put-metric-filter --log-group-name $BackupLG --filter-name CertificateBackupFailed --filter-pattern '{ $.event = "backup_failed" }' `
  --metric-transformations "metricName=CertificateBackupFailed,metricNamespace=Certificates,metricValue=1" | Out-Null
Floci cloudwatch put-metric-alarm --alarm-name "cert-CertificateBackupFailed" --namespace Certificates --metric-name CertificateBackupFailed `
  --statistic Sum --period 900 --evaluation-periods 1 --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold `
  --treat-missing-data notBreaching --alarm-actions $AlertsArn --alarm-description "A replica sync to DynamoDB failed" | Out-Null
if ($LASTEXITCODE -eq 0) { Ok "CertificateBackupFailed -> alarm on any failed sync" }

# ---------------------------------------------------------------- done
$Url = "$Endpoint/execute-api/$Api/$Stage"
Remove-Item infra\build\stage-patch.json -ErrorAction SilentlyContinue
Step "Done"
Write-Host "   API id : $Api"
Write-Host "   URL    : $Url" -ForegroundColor Green
Write-Host "   Test   : curl.exe -i `"$Url/certificates/verify/AAAAAAAAAAAAAAAAAAAA`"   (expect 404)"
Set-Content -Encoding ascii infra\build\api-url.txt $Url
Write-Host "   (URL also saved to infra\build\api-url.txt)"
Write-Host "   SNS    : $EventsTopic and $AlertsTopic -> $NotifierName (see its log group $NotifierLG)"
Write-Host "   SQS    : $EmailQueue -> $MailerName -> Brevo; failures after 3 tries -> $EmailDlq"
Write-Host "   Backup : $Schedule + $EventsTopic -> $BackupName -> DynamoDB $ReplicaTable`n"
Pop-Location
exit 0
