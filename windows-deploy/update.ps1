<#
  Runs every 5 minutes via Task Scheduler.
  1. Takes GitHub's main (picks up code/UI changes pushed from Mac, also after a history rewrite)
  2. Pulls the latest workbook from SharePoint via Microsoft Graph (graph_fetch.py)
  3. Rebuilds index.html from it (only if the file actually changed)

  Graph auth config: windows-deploy/graph_config.json (see graph_config.example.json).
  One-time interactive sign-in: python tb-dashboard-deploy\build\graph_fetch.py --login
#>

# CONFIG
$GitDir       = "C:\TBDashboard\repo"
$GraphScript  = "C:\TBDashboard\repo\tb-dashboard-deploy\build\graph_fetch.py"
$InboxDir     = "C:\TBDashboard\repo\windows-deploy\inbox"
$SiteDir      = "C:\TBDashboard\repo\tb-dashboard-deploy\site"
$BuildScript  = "C:\TBDashboard\repo\tb-dashboard-deploy\build\build_dashboard.py"
$Python       = "python"
$LogFile      = "C:\TBDashboard\update.log"
$StampFile    = "C:\TBDashboard\.last_source.sha256"
$LiveCopy     = "C:\TBDashboard\index.live.html"

function Log([string]$m) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m"
    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}
function GitRun([string[]]$argv) {
    # Run git; return what it printed as plain text, and set $gitOk from its exit code.
    $out = & git @argv 2>&1 | ForEach-Object { "$_" } | Out-String
    $script:gitOk = ($LASTEXITCODE -eq 0)
    return $out.Trim()
}
. "$PSScriptRoot\notify.ps1"

# 1. git pull
if (Test-Path "$GitDir\.git") {
    Push-Location $GitDir
    $before = & git rev-parse HEAD 2>$null
    $out = GitRun @("fetch", "-q", "origin", "main")
    if (-not $gitOk) { Log "git: fetch failed: $out" }
    elseif ($before -ne (& git rev-parse origin/main 2>$null)) {
        # The dashboard page is rebuilt here from the workbook, so git always sees it as changed,
        # which made "git pull" fail whenever a commit touched it, and always once main's history
        # was rewritten on GitHub. Keep the live page aside, take GitHub's main as it is, put the
        # live page back, and rebuild it below with the new code.
        $page = "tb-dashboard-deploy/site/index.html"
        if (Test-Path $page) { Copy-Item $page $LiveCopy -Force }
        & git checkout -q -- $page 2>$null
        if (& git status --porcelain --untracked-files=no) {
            $out = GitRun @("-c", "user.name=update", "-c", "user.email=update@localhost", "stash", "push", "-q", "-m", "set aside by update.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm')")
            Log "git: files changed on this server were set aside in git stash (see: git stash list) $out"
        }
        $out = GitRun @("reset", "-q", "--hard", "origin/main")
        if (-not $gitOk) { Log "git: couldn't move to GitHub's main: $out. Fix by hand: git reset --hard origin/main" }
        if (Test-Path $LiveCopy) { Copy-Item $LiveCopy $page -Force; Remove-Item $LiveCopy -ErrorAction SilentlyContinue }
        if ($gitOk) { Remove-Item $StampFile -Force -ErrorAction SilentlyContinue }
    }
    $after = & git rev-parse HEAD 2>$null
    Pop-Location
    if ($before -ne $after) {
        Log "Code updated - restarting tb-dashboard service"
        Restart-Service tb-dashboard -ErrorAction SilentlyContinue
        Send-WhatsApp "[MIS] Updated $($before.Substring(0,7)) -> $($after.Substring(0,7)) on $env:COMPUTERNAME"
    }
}

# 2. Pull latest workbook from SharePoint via Microsoft Graph
New-Item -ItemType Directory -Force -Path $InboxDir | Out-Null
$xlsxPath = Join-Path $InboxDir "latest.xlsx"

$ErrorActionPreference = 'Continue'
& $Python $GraphScript -o $xlsxPath 2>&1 | ForEach-Object { Log "graph: $_" }
$fetchCode = $LASTEXITCODE
$ErrorActionPreference = 'Stop'

if ($fetchCode -ne 0 -or -not (Test-Path $xlsxPath)) {
    Log "Could not fetch workbook from SharePoint this cycle; previous dashboard stays online"
    exit 0
}
$xlsx = Get-Item $xlsxPath

# 3. Skip rebuild if Excel unchanged
$hash = (Get-FileHash $xlsx.FullName -Algorithm SHA256).Hash
if ((Test-Path $StampFile) -and ((Get-Content $StampFile -Raw).Trim() -eq $hash)) {
    exit 0
}

Log "Rebuilding from $($xlsx.Name)..."

# Build to temp then swap so live page never goes down mid-write
$dest = Join-Path $SiteDir "index.html"
$tmp  = Join-Path $SiteDir "index.building.tmp"

$ErrorActionPreference = 'Continue'
& $Python $BuildScript $xlsx.FullName -o $tmp 2>&1
$code = $LASTEXITCODE
$ErrorActionPreference = 'Stop'

if ($code -eq 0 -and (Test-Path $tmp)) {
    Move-Item -Path $tmp -Destination $dest -Force
    Set-Content $StampFile $hash
    Log "Published - dashboard.cred-desk.com updated"
    Send-WhatsApp "[MIS Dashboard] Published from $($xlsx.Name) on $env:COMPUTERNAME"
} else {
    Remove-Item $tmp -ErrorAction SilentlyContinue
    Log "Build FAILED for $($xlsx.Name); previous dashboard stays online"
    Send-WhatsApp "[MIS Dashboard] Build FAILED on $env:COMPUTERNAME for $($xlsx.Name)"
    exit 1
}
