# Windows stand-in for herdr-agent-usage's `usagebar` (local addition; upstream is macOS/Linux only).
# Implements the two commands the vendored mods call, with upstream's JSON contract (docs/collect-json-v1.md):
#   usagebar.ps1 collect --format v1 [--all] --panes <json>
#   usagebar.ps1 notify --json [--panes <json>]
# Accounts: Codex (local session limits), Claude Code (get_usage), and agy wrappers (/usage).
# Neither call uses the model. Readings are cached so the panel's 15 s refresh doesn't rerun agy.
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Argv)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

$CacheDir = Join-Path $env:LOCALAPPDATA 'agent-usage'
$CacheFile = Join-Path $CacheDir 'readings.json'
$NotifyFile = Join-Path $CacheDir 'notified.json'
$TTL_MS = @{ codex = 30000; claude = 60000; agy = 180000 }
$THRESHOLDS = @(50, 20, 10, 5)
$null = New-Item -ItemType Directory -Force $CacheDir

$cmd = $Argv[0]
$opt = @{}
for ($i = 1; $i -lt $Argv.Count; $i++) {
  switch ($Argv[$i]) {
    '--all' { $opt.all = $true }
    '--refresh-codex' { $opt.refreshCodex = $true }
    '--json' { $opt.json = $true }
    '--format' { $opt.format = $Argv[++$i] }
    '--panes' { $opt.panes = $Argv[++$i] }
  }
}

function NowMs { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }

# Discover configured accounts.
function Get-Accounts {
  $list = @()
  $dir = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
  if (Test-Path -LiteralPath (Join-Path $dir 'sessions')) {
    $list += @{ id = 'codex'; family = 'codex'; label = 'Codex'; profile = 'codex'; home = $dir }
  }
  if (Get-Command claude -ErrorAction SilentlyContinue) {
    $list += @{ id = 'claude'; family = 'claude'; label = 'Claude'; profile = 'claude'; home = (Join-Path $HOME '.claude') }
  }
  $bin = Join-Path $env:LOCALAPPDATA 'agy\bin'
  foreach ($x in 'a', 'b', 'c', 'd', 'e') {
    $wrapper = Join-Path $bin "agy-$x.cmd"
    if (-not (Test-Path $wrapper)) { continue }
    $home_ = Join-Path $env:LOCALAPPDATA "agy-profiles\$x\.gemini"
    $list += @{ id = "agy-$x"; family = 'agy'; label = "agy-$x"; profile = "agy-$x"; home = $home_; wrapper = $wrapper }
  }
  $list
}

function Read-Json($path) { if (Test-Path $path) { try { Get-Content $path -Raw | ConvertFrom-Json -AsHashtable -DateKind String } catch { @{} } } else { @{} } }
function Write-JsonAtomic($path, $value) {
  $tmp = "$path.$PID.tmp"
  $value | ConvertTo-Json -Depth 10 -Compress | Set-Content $tmp -Encoding utf8
  Move-Item $tmp $path -Force
}

# Fetches readings for the given accounts in parallel. A reading is
# { status, plan, windows:[{group,span,usedPercent,resetsAt}], note, fetchedAtMs }.
function Fetch-Readings($accounts) {
  $manual = [bool]$opt.refreshCodex
  $accounts | ForEach-Object -ThrottleLimit 4 -Parallel {
    $a = $_
    $r = @{ id = $a.id; status = 'ok'; plan = $null; windows = @(); note = $null; fetchedAtMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
    function Run($file, [string[]]$arguments, $stdin, $seconds) {
      $psi = [Diagnostics.ProcessStartInfo]::new($file)
      foreach ($x in $arguments) { $psi.ArgumentList.Add($x) }
      $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
      $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
      $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
      $p = [Diagnostics.Process]::Start($psi)
      $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
      if ($stdin) { $p.StandardInput.WriteLine($stdin) }
      $p.StandardInput.Close()
      # On a timeout keep what it printed: a signed-out agy prints its login URL and then waits.
      if (-not $p.WaitForExit($seconds * 1000)) { try { $p.Kill($true) } catch {}; $null = $p.WaitForExit(3000) }
      @{ out = $out.Result; err = $err.Result }
    }
    try {
      if ($a.family -eq 'codex') {
        # Only explicit refreshes start the CLI. Polling stays local.
        if ($using:manual) {
          try {
            $cli = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            $exe = if ($cli) { $cli.Source } else { Join-Path $HOME 'AppData/Local/Programs/OpenAI/Codex/bin/codex.exe' }
            $psi = [Diagnostics.ProcessStartInfo]::new($exe, 'app-server')
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.RedirectStandardInput = $psi.RedirectStandardOutput = $psi.RedirectStandardError = $true
            $p = [Diagnostics.Process]::Start($psi)
            try {
              $err = $p.StandardError.ReadToEndAsync()
              $timer = [Diagnostics.Stopwatch]::StartNew()
              function Receive-CodexReply($id) {
                while ($timer.ElapsedMilliseconds -lt 10000) {
                  $line = $p.StandardOutput.ReadLineAsync()
                  if (!$line.Wait([int][math]::Max(1L,10000 - $timer.ElapsedMilliseconds)) -or $null -eq $line.Result) { break }
                  try { $msg = $line.Result | ConvertFrom-Json -AsHashtable } catch { continue }
                  if ($msg.id -ne $id) { continue }
                  if ($msg.error) { throw 'Codex request failed' }
                  return $msg.result
                }
                throw 'Codex did not respond'
              }
              $p.StandardInput.WriteLine('{"id":1,"method":"initialize","params":{"clientInfo":{"name":"herdr_usage","version":"1.0"}}}')
              $null = Receive-CodexReply 1
              $p.StandardInput.WriteLine('{"method":"initialized"}')
              $p.StandardInput.WriteLine('{"id":2,"method":"account/rateLimits/read"}')
              $reply = Receive-CodexReply 2
              $limits = $reply.rateLimitsByLimitId.codex ?? $reply.rateLimits
              $r.windows = @(foreach ($w in $limits.primary, $limits.secondary) {
                if ($null -eq $w.usedPercent -or $w.windowDurationMins -notin 300,10080) { continue }
                @{ group = ''; span = $(if ($w.windowDurationMins -eq 300) { '5h' } else { '7d' })
                  usedPercent = [double]$w.usedPercent
                  resetsAt = $(if ($w.resetsAt) { [DateTimeOffset]::FromUnixTimeSeconds($w.resetsAt).ToString('o') }) }
              })
              if (!$r.windows.Count) { throw 'No Codex limits' }
              $r.plan = $limits.planType
              $r.live = $true
              $r.sampleMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
              $r.note = 'Codex API ' + [datetime]::Now.ToString('MM-dd HH:mm:ss')
              return $r
            } finally {
              try { $p.StandardInput.Close() } catch {}
              if (!$p.WaitForExit(500)) { try { $p.Kill($true) } catch {} }
              $p.Dispose()
            }
          } catch { $r.refreshFailed = $true }
        }
        # Bound disk reads even when long conversations produce very large logs.
        $root = Join-Path $a.home 'sessions'
        $files = foreach ($day in 0..7) {
          $path = Join-Path $root ([datetime]::Now.AddDays(-$day).ToString('yyyy/MM/dd', [cultureinfo]::InvariantCulture))
          Get-ChildItem -LiteralPath $path -Filter '*.jsonl' -File -ErrorAction SilentlyContinue
        }
        $latest = 0
        foreach ($file in ($files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 8)) {
          try {
            $stream = [IO.File]::Open($file.FullName,'Open','Read','ReadWrite, Delete')
            try {
              $stream.Position = [math]::Max(0L, $stream.Length - 512KB)
              $reader = [IO.StreamReader]::new($stream)
              try { $lines = $reader.ReadToEnd().Split([char]10) } finally { $reader.Dispose() }
            } finally { $stream.Dispose() }
          } catch { continue }
          for ($i = $lines.Length - 1; $i -ge 0; $i--) {
            if (!$lines[$i].Contains('"token_count"')) { continue }
            try {
              $event = $lines[$i] | ConvertFrom-Json -AsHashtable -DateKind String
              $limits = $event.payload.rate_limits
              if ($event.payload.type -ne 'token_count' -or !$limits -or ($limits.limit_id -and $limits.limit_id -ne 'codex')) { continue }
              $stamp = [DateTimeOffset]::Parse($event.timestamp).ToUnixTimeMilliseconds()
              if ($stamp -le $latest) { break }
              $windows = @(foreach ($w in $limits.primary, $limits.secondary) {
                if ($null -eq $w.used_percent -or $w.window_minutes -notin 300,10080) { continue }
                if ($w.resets_at -and $w.resets_at -le ($r.fetchedAtMs / 1000)) { continue }
                @{ group = ''; span = $(if ($w.window_minutes -eq 300) { '5h' } else { '7d' })
                  usedPercent = [double]$w.used_percent
                  resetsAt = $(if ($w.resets_at) { [DateTimeOffset]::FromUnixTimeSeconds($w.resets_at).ToString('o') }) }
              })
              $latest = $stamp
              $r.windows = $windows
              $r.plan = $limits.plan_type
              break
            } catch { continue }
          }
        }
        if (!$r.windows.Count) { $r.status = 'no-data'; $r.note = 'No recent Codex limits' }
        else { $r.note = 'Session snapshot ' + [DateTimeOffset]::FromUnixTimeMilliseconds($latest).ToLocalTime().ToString('MM-dd HH:mm') }
        $r.sampleMs = $latest
        if ($r.refreshFailed) { $r.note = 'Live refresh failed · ' + $r.note }
        return $r
      }
      if ($a.family -eq 'claude') {
        $req = '{"type":"control_request","request_id":"usagebar","request":{"subtype":"get_usage","skip_behaviors":true}}'
        $o = Run (Get-Command claude).Source @('-p', '--safe-mode', '--no-session-persistence', '--input-format', 'stream-json',
          '--output-format', 'stream-json', '--verbose') $req 20
        $line = ($o.out -split "`n") | Where-Object { $_ -like '*"control_response"*' } | Select-Object -First 1
        if (-not $line) { throw 'no reply from claude' }
        $res = ($line | ConvertFrom-Json -AsHashtable -DateKind String).response
        if ($res.subtype -ne 'success') {
          if ("$($res.error)" -match '(?i)log ?in|auth') { $r.status = 'needs-login'; $r.note = 'Signed out: run `claude` and `/login`'; return $r }
          throw "$($res.error)"
        }
        $body = $res.response
        $r.plan = $body.subscription_type
        $r.windows = @(foreach ($l in @($body.rate_limits.limits)) {
            if ($null -eq $l.percent) { continue }
            $span = switch ($l.kind) { 'session' { '5h' } 'weekly_all' { '7d' } default { $null } }
            if (-not $span) { continue }
            @{ group = ''; span = $span; usedPercent = [double]($l.percent_precise ?? $l.percent); resetsAt = $l.resets_at }
          })
      } else {
        # agy checks for updates every 15 min by spawning `agy.exe --bg-updater` in a new console,
        # which Windows shows as a terminal window. When that check is due, mark it done so this
        # run skips it, and run the same updater here instead, in a hidden console, not waited on.
        $stamp = Join-Path $a.home 'antigravity-cli\last_check.timestamp'
        if ((Test-Path (Split-Path $stamp)) -and (-not (Test-Path $stamp) -or ([DateTime]::Now - (Get-Item $stamp).LastWriteTime).TotalMinutes -ge 14)) {
          if (Test-Path $stamp) { (Get-Item $stamp).LastWriteTime = [DateTime]::Now } else { $null = New-Item -ItemType File $stamp }
          $u = [Diagnostics.ProcessStartInfo]::new($env:ComSpec)
          foreach ($x in '/d', '/c', $a.wrapper, '--bg-updater', '--app_data_dir=antigravity-cli', '--gemini_dir=.gemini') { $u.ArgumentList.Add($x) }
          $u.UseShellExecute = $false; $u.CreateNoWindow = $true
          try { $null = [Diagnostics.Process]::Start($u) } catch {}
        }
        $log = Join-Path ([IO.Path]::GetTempPath()) "usagebar-$($a.id).log"
        $o = Run $env:ComSpec @('/d', '/c', $a.wrapper, '-p', '/usage', '--output-format', 'json', '--log-file', $log) $null 30
        Remove-Item $log -ErrorAction SilentlyContinue
        $line = ($o.out -split "`n") | Where-Object { $_.TrimStart().StartsWith('{') } | Select-Object -First 1
        if (-not $line) {
          if ("$($o.out)$($o.err)" -match '(?i)log ?in|sign ?in|authentication') { $r.status = 'needs-login'; $r.note = "Signed out: run ``$($a.id)`` once to sign in"; return $r }
          throw 'no reply from agy'
        }
        $j = $line | ConvertFrom-Json -AsHashtable -DateKind String
        if ($j.status -ne 'SUCCESS') { throw "agy: $($j.status)" }
        $r.plan = 'Antigravity'
        $r.windows = @(foreach ($g in @($j.command.data.groups)) {
            $group = if ($g.name -like 'Gemini*') { 'gemini' } else { 'claude-gpt' }
            foreach ($b in @($g.buckets)) {
              # A limit that does not apply right now (5h once the weekly one is used up) reads as 100% left.
              if ($b.disabled) { continue }
              $span = if ($b.window -eq 'weekly') { '7d' } else { $b.window }
              $reset = if ("$($b.reset_time)" -like '1970*') { $null } else { $b.reset_time }
              @{ group = $group; span = $span; usedPercent = [math]::Round((1 - $b.remaining_fraction) * 100, 1); resetsAt = $reset }
            }
          })
      }
    } catch {
      $r.status = 'unavailable'; $r.note = "$($_.Exception.Message)"
    }
    $r
  }
}

# Cached readings, refreshing those older than their TTL.
function Get-Readings($accounts) {
  $cache = Read-Json $CacheFile
  $now = NowMs
  $stale = @($accounts | Where-Object { ($opt.refreshCodex -and $_.id -eq 'codex') -or -not $cache[$_.id] -or ($now - $cache[$_.id].fetchedAtMs) -ge $TTL_MS[$_.family] })
  if ($stale.Count) {
    foreach ($r in @(Fetch-Readings $stale)) {
      # A background poll must not replace a live reading with an older session.
      $previous = $cache[$r.id]
      if ($r.id -eq 'codex' -and $previous.live -and !$r.live -and $previous.sampleMs -ge $r.sampleMs) {
        $previous.windows = @($previous.windows | Where-Object { !$_.resetsAt -or (To-Epoch $_.resetsAt) -gt ($now / 1000) })
        if ($previous.windows.Count) {
          $previous.fetchedAtMs = $now
          if ($r.refreshFailed) { $previous.fetchFailed = 'Showing previous Codex API reading' }
          continue
        }
      }
      # Keep the last good windows when a fetch fails, so a hiccup doesn't blank the panel.
      if ($r.status -eq 'unavailable' -and $cache[$r.id] -and $cache[$r.id].windows.Count) { $cache[$r.id].fetchFailed = $r.note; $cache[$r.id].fetchedAtMs = $r.fetchedAtMs; continue }
      $cache[$r.id] = $r
    }
    Write-JsonAtomic $CacheFile $cache
  }
  $cache
}

function ResetIn($resetsAt, $nowS) {
  if (-not $resetsAt) { return '' }
  $s = [long]$resetsAt - $nowS
  if ($s -le 0) { return 'now' }
  $d = [math]::Floor($s / 86400); $h = [math]::Floor(($s % 86400) / 3600); $m = [math]::Floor(($s % 3600) / 60)
  if ($d -gt 0) { return "${d}d ${h}h" }
  if ($h -gt 0) { return "${h}h ${m}m" }
  "${m}m"
}

function To-Epoch($v) {
  if (-not $v) { return $null }
  try { [DateTimeOffset]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture).ToUnixTimeSeconds() } catch { $null }
}

function Window-Json($w, $slot, $nowS) {
  $used = [math]::Max(0, [math]::Min(100, [double]$w.usedPercent))
  $left = [math]::Round(100 - $used)
  $resets = To-Epoch $w.resetsAt
  $minutes = if ($w.span -eq '5h') { 300 } else { 10080 }
  [ordered]@{
    slot = $slot; tag = $w.span; windowMinutes = $minutes
    usedPercentage = [math]::Round($used); remainingPercent = $left; displayPercent = $left
    barFill = [math]::Round($left / 100, 3)
    band = if ($left -ge 50) { 'high' } elseif ($left -ge 20) { 'mid' } else { 'low' }
    resetsAt = $resets; resetIn = (ResetIn $resets $nowS); runOut = $null
  }
}

function Provider-Json($a, $r, $multiAgy, $nowS) {
  $slots = 'primary', 'secondary', 'tertiary'
  $main = @($r.windows | Where-Object { $_.group -in '', 'gemini' } | Sort-Object { if ($_.span -eq '5h') { 0 } else { 1 } })
  $windows = for ($i = 0; $i -lt $main.Count; $i++) { Window-Json $main[$i] $slots[[math]::Min($i, 2)] $nowS }
  $note = $r.note
  # agy's second pool (Claude and GPT inside Antigravity): a note, only once it's been used.
  $other = @($r.windows | Where-Object { $_.group -eq 'claude-gpt' -and $_.usedPercent -gt 0 } | Sort-Object { if ($_.span -eq '5h') { 0 } else { 1 } })
  if ($other.Count) {
    $note = 'Claude/GPT pool: ' + (($other | ForEach-Object {
          $left = [math]::Round(100 - $_.usedPercent); $in = ResetIn (To-Epoch $_.resetsAt) $nowS
          "$($_.span) $left% left" + $(if ($in) { " ($in)" } else { '' })
        }) -join ' · ')
  }
  if ($r.fetchFailed) { $note = "last refresh failed: $($r.fetchFailed)" }
  $status = if ($r.status -eq 'ok' -and -not @($windows).Count) { 'no-data' } else { $r.status }
  $source = if ($r.live) { 'Codex app-server' } elseif ($a.family -eq 'codex') { 'Codex sessions' } elseif ($a.family -eq 'claude') { 'claude get_usage' } else { "$($a.id) /usage" }
  [ordered]@{
    providerId = $a.id; family = $a.family; label = $a.label
    groupLabel = if ($a.family -eq 'agy' -and $multiAgy) { 'Antigravity' } else { $null }
    accountLabel = $a.label; profileId = $a.profile; profileLabel = $a.profile
    identity = ($a.home -replace ('^' + [regex]::Escape($HOME)), '~' -replace '\\', '/'); account = ''; home = ($a.home -replace '\\', '/')
    configured = $true; inUse = $true; sameAccountAs = ''
    planType = if ($r.plan) { (Get-Culture).TextInfo.ToTitleCase("$($r.plan)") } else { $null }
    source = $source; fetchedAtMs = $r.fetchedAtMs; note = $note
    status = $status; staleMinutes = $null
    action = if ($status -eq 'needs-login') { $(if ($a.family -eq 'claude') { 'claude' } else { $a.id }) } else { '' }
    windows = @($windows); paneActivity = $null
  }
}

function Wanted-Families($panesJson) {
  $panes = @()
  if ($panesJson -and $panesJson -ne '-') { try { $panes = @($panesJson | ConvertFrom-Json) } catch {} }
  @($panes | ForEach-Object {
    if ($_.agent -in 'antigravity', 'agy') { 'agy' }
    elseif ($_.agent -eq 'claude-code') { 'claude' }
    elseif ($_.agent -in 'codex-cli', 'openai-codex') { 'codex' }
    else { $_.agent }
  } | Select-Object -Unique)
}

$accounts = @(Get-Accounts)
switch ($cmd) {
  'collect' {
    if ($opt.format -ne 'v1') { [Console]::Error.WriteLine('only --format v1 is supported'); exit 2 }
    if (-not $opt.panes -or $opt.panes -eq 'null') { [Console]::Error.WriteLine('--panes needs a JSON array'); exit 2 }
    $families = Wanted-Families $opt.panes
    $shown = if ($opt.all) { $accounts } else { @($accounts | Where-Object { $_.family -in $families }) }
    $readings = if ($shown.Count) { Get-Readings $shown } else { @{} }
    $nowS = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $multiAgy = @($shown | Where-Object family -eq 'agy').Count -gt 1
    $providers = @(foreach ($a in $shown) { if ($readings[$a.id]) { Provider-Json $a $readings[$a.id] $multiAgy $nowS } })
    [ordered]@{
      version = 1; generatedAtMs = (NowMs); filter = $(if ($opt.all) { 'all' } else { 'open-panes' })
      limitPercent = 'remaining'
      emptyMessage = $(if (-not $opt.all -and -not $shown.Count) { '(no agent panes open)' } else { $null })
      providers = $providers; apiUsage = @(); lowCachePanes = @(); watchFiles = @(); watchDirs = @()
    } | ConvertTo-Json -Depth 10 -Compress
  }
  'notify' {
    # Reads the cache only (the panel's collect keeps it fresh); never fetches.
    $cache = Read-Json $CacheFile
    $shownBefore = Read-Json $NotifyFile
    $nowS = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $toasts = @()
    foreach ($a in $accounts) {
      $r = $cache[$a.id]
      if (-not $r -or $r.status -ne 'ok') { continue }
      foreach ($w in @($r.windows | Where-Object { $_.group -in '', 'gemini' })) {
        $left = [math]::Round(100 - [double]$w.usedPercent)
        $resets = To-Epoch $w.resetsAt
        $bucket = @($THRESHOLDS | Where-Object { $left -le $_ } | Sort-Object)[0]
        if ($null -eq $bucket) { continue }
        $key = "$($a.id)|$($w.span)|$resets"
        if ($shownBefore[$key] -and $shownBefore[$key] -le $bucket) { continue }
        $shownBefore[$key] = $bucket
        $kind = if ($w.span -eq '5h') { 'Session' } else { 'Weekly' }
        $in = ResetIn $resets $nowS
        $toasts += [ordered]@{
          providerId = $a.id; profileLabel = $a.profile; window = $(if ($w.span -eq '5h') { 'primary' } else { 'secondary' })
          bucket = $bucket; resetsAt = $resets; level = $(if ($bucket -le 10) { 'error' } else { 'warning' })
          title = "$kind limit · $($a.label)"
          body = "$left% remaining" + $(if ($in) { " · resets in $in" } else { '' })
        }
      }
    }
    # Forget windows that have reset.
    foreach ($k in @($shownBefore.Keys)) { $t = ($k -split '\|')[2]; if ($t -and [long]$t -lt $nowS) { $shownBefore.Remove($k) } }
    Write-JsonAtomic $NotifyFile $shownBefore
    [ordered]@{ version = 1; toasts = $toasts } | ConvertTo-Json -Depth 6 -Compress
  }
  default { [Console]::Error.WriteLine("usage: usagebar.ps1 collect|notify"); exit 2 }
}
