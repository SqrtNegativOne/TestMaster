[CmdletBinding()]
param(
  [switch]$Install,
  [switch]$Seed,
  [switch]$SkipMigrate
)

$ErrorActionPreference = "Stop"
Push-Location $PSScriptRoot

function Invoke-Step {
  param([string]$Label, [scriptblock]$Action)
  Write-Host "==> $Label" -ForegroundColor Cyan
  & $Action
  if ($LASTEXITCODE -ne 0) {
    throw "Step failed ($LASTEXITCODE): $Label"
  }
}

try {
  if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    throw "Node.js is not installed or not on PATH. Install Node 24+ first."
  }
  if (-not (Get-Command pnpm -ErrorAction SilentlyContinue)) {
    throw "pnpm is not installed or not on PATH."
  }

  # 1. Ensure local PostgreSQL service is running
  $pgService = Get-Service *postgres* -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($pgService) {
    if ($pgService.Status -ne "Running") {
      Write-Host "==> Starting PostgreSQL service ($($pgService.Name))..." -ForegroundColor Cyan
      Start-Service $pgService.Name
    } else {
      Write-Host "==> PostgreSQL service '$($pgService.Name)' is running." -ForegroundColor Green
    }
  } else {
    Write-Warning "No local PostgreSQL Windows service found. Assuming DATABASE_URL points to a reachable PostgreSQL server."
  }

  # 2. First-time backend/.env setup
  $envPath = Join-Path $PSScriptRoot "backend\.env"
  $firstRun = -not (Test-Path $envPath)
  if ($firstRun) {
    Write-Host "==> First-time setup: creating backend/.env" -ForegroundColor Cyan
    $pgUser = Read-Host "PostgreSQL username [postgres]"
    if ([string]::IsNullOrWhiteSpace($pgUser)) { $pgUser = "postgres" }

    $pgSec = Read-Host "PostgreSQL password" -AsSecureString
    $pgPass = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
      [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pgSec)
    )

    $pgHost = Read-Host "PostgreSQL host [localhost]"
    if ([string]::IsNullOrWhiteSpace($pgHost)) { $pgHost = "localhost" }

    $pgPort = Read-Host "PostgreSQL port [5432]"
    if ([string]::IsNullOrWhiteSpace($pgPort)) { $pgPort = "5432" }

    $pgDb = Read-Host "Database name [testmaster]"
    if ([string]::IsNullOrWhiteSpace($pgDb)) { $pgDb = "testmaster" }

    $encodedUser = [System.Uri]::EscapeDataString($pgUser)
    $encodedPass = [System.Uri]::EscapeDataString($pgPass)
    $dbUrl = "postgresql://${encodedUser}:${encodedPass}@${pgHost}:${pgPort}/${pgDb}"

    $jwtSecret = node -e "console.log(require('crypto').randomBytes(48).toString('base64url'))"
    $secretsKey = node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"

    $envContent = @"
DATABASE_URL="$dbUrl"
JWT_SECRET="$jwtSecret"
SECRETS_KEY="$secretsKey"
ANTHROPIC_API_KEY=""
OPENAI_API_KEY=""
PORT=4000
TRUST_PROXY=""
"@
    [System.IO.File]::WriteAllText($envPath, $envContent, (New-Object System.Text.UTF8Encoding($false)))

    # Create database if psql is available and db does not exist
    $psql = Get-Command psql -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -First 1
    if (-not $psql) {
      $psql = Get-ChildItem "C:\Program Files\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending |
        Select-Object -ExpandProperty FullName -First 1
    }
    if ($psql) {
      $env:PGPASSWORD = $pgPass
      try {
        $exists = & $psql -h $pgHost -p $pgPort -U $pgUser -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$pgDb'" 2>$null
        if ($LASTEXITCODE -eq 0 -and $exists -ne "1") {
          Write-Host "==> Creating database '$pgDb'..." -ForegroundColor Cyan
          & $psql -h $pgHost -p $pgPort -U $pgUser -d postgres -c "CREATE DATABASE `"$pgDb`";"
        }
      } finally {
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
      }
    } else {
      Write-Warning "psql.exe not found. Ensure database '$pgDb' already exists before migrations run."
    }
  }

  # 3. Install dependencies if missing or requested
  if ($Install -or -not (Test-Path (Join-Path $PSScriptRoot "node_modules"))) {
    Invoke-Step "Installing workspace dependencies" { pnpm install }
  }

  # 4. Generate Prisma client if missing or requested
  $prismaOut = Join-Path $PSScriptRoot "backend\src\generated\prisma"
  if ($Install -or -not (Test-Path $prismaOut)) {
    Invoke-Step "Generating Prisma client" { pnpm --filter backend build }
  }

  # 5. Apply database migrations
  if (-not $SkipMigrate) {
    Invoke-Step "Applying database migrations" { pnpm --filter backend db:deploy }
  }

  # 6. Seed sample test on first run or when -Seed is passed (idempotent)
  if ($firstRun -or $Seed) {
    Invoke-Step "Seeding sample GATE-style test" { pnpm --filter backend seed }
  }

  # 7. Start frontend + backend dev servers
  Write-Host ""
  Write-Host "Starting TestMaster..." -ForegroundColor Green
  Write-Host "  App: http://localhost:5173" -ForegroundColor Green
  Write-Host "  API: http://localhost:4000" -ForegroundColor Green
  Write-Host "Press Ctrl+C to stop." -ForegroundColor DarkGray
  Write-Host ""
  pnpm dev
} finally {
  Pop-Location
}
