<#
  tasks-sync.ps1 — sync TASKS.md with Google Tasks from PowerShell (no installs needed).

  Secrets live OUTSIDE this repo, in %USERPROFILE%\.evan-tasks\
    credentials.json  (OAuth desktop client from Google Cloud)
    token.json        (refresh token, created by the "auth" command)

  TASKS.md format:
    ## List name                 one Google Tasks list per heading
    - [ ] Task title             one task per line ([x] = done)
      > a details line           details (Google "Details"), one "> " line each
      - [ ] Subtask              subtasks, indented two spaces

  Usage:
    .\tasks-sync.ps1 auth     One-time browser sign-in
    .\tasks-sync.ps1 lists    Show every Google list, tasks, details (read only)
    .\tasks-sync.ps1 push     TASKS.md -> Google (adds tasks/subtasks, sets details, marks done)
    .\tasks-sync.ps1 pull     Google -> TASKS.md (new tasks, completions, details from the phone)

  push: the file wins for details.  pull: Google wins for details.
  Only lists whose title matches a TASKS.md heading are touched. Nothing is ever deleted.
#>
param([Parameter(Position = 0)][string]$Command = 'lists')

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Web

$Dir       = Join-Path $env:USERPROFILE '.evan-tasks'
$CredPath  = Join-Path $Dir 'credentials.json'
$TokenPath = Join-Path $Dir 'token.json'
$MdPath    = Join-Path $Dir 'TASKS.md'   # lives outside the repo, next to the secrets
$Scope     = 'https://www.googleapis.com/auth/tasks'
$Api       = 'https://tasks.googleapis.com/tasks/v1'
$Utf8      = New-Object System.Text.UTF8Encoding($false)

function Get-Client {
    $c = Get-Content $CredPath -Raw | ConvertFrom-Json
    if ($c.installed) { return $c.installed }
    return $c.web
}

function Invoke-Auth {
    $client = Get-Client
    $port = Get-Random -Minimum 49200 -Maximum 49900
    $redirect = "http://127.0.0.1:$port/"
    $state = [guid]::NewGuid().ToString('N')
    $query = @(
        "client_id=$([uri]::EscapeDataString($client.client_id))"
        "redirect_uri=$([uri]::EscapeDataString($redirect))"
        'response_type=code'
        "scope=$([uri]::EscapeDataString($Scope))"
        'access_type=offline'
        'prompt=consent'
        "state=$state"
    ) -join '&'
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($redirect)
    $listener.Start()
    Write-Host 'Opening your browser to sign in...'
    Start-Process "https://accounts.google.com/o/oauth2/v2/auth?$query"
    $ctx = $listener.GetContext()
    $qs = [System.Web.HttpUtility]::ParseQueryString($ctx.Request.Url.Query)
    $html = '<html><body style="font-family:sans-serif"><h3>All set. You can close this tab and go back to Evan.</h3></body></html>'
    $buf = [Text.Encoding]::UTF8.GetBytes($html)
    $ctx.Response.ContentType = 'text/html'
    $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
    $ctx.Response.Close()
    $listener.Stop()
    if ($qs['state'] -ne $state) { throw 'State mismatch, aborting.' }
    if (-not $qs['code']) { throw "No code returned: $($qs['error'])" }
    $tok = Invoke-RestMethod -Method Post -Uri 'https://oauth2.googleapis.com/token' -Body @{
        code = $qs['code']; client_id = $client.client_id; client_secret = $client.client_secret
        redirect_uri = $redirect; grant_type = 'authorization_code'
    }
    if (-not $tok.refresh_token) { throw 'Google did not return a refresh token.' }
    @{ refresh_token = $tok.refresh_token } | ConvertTo-Json | Set-Content $TokenPath -Encoding UTF8
    Write-Host 'Signed in. Token saved.'
}

function Get-AccessToken {
    if (-not (Test-Path $TokenPath)) { throw 'Not signed in yet. Run: .\tasks-sync.ps1 auth' }
    $client = Get-Client
    $saved = Get-Content $TokenPath -Raw | ConvertFrom-Json
    $tok = Invoke-RestMethod -Method Post -Uri 'https://oauth2.googleapis.com/token' -Body @{
        refresh_token = $saved.refresh_token; client_id = $client.client_id
        client_secret = $client.client_secret; grant_type = 'refresh_token'
    }
    return $tok.access_token
}

function Invoke-Tasks {
    param([string]$Path, [string]$Method = 'Get', $Body = $null)
    $headers = @{ Authorization = "Bearer $script:AccessToken" }
    $uri = "$Api$Path"
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 5
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json))
    }
    return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers
}

function Get-GoogleLists { @((Invoke-Tasks '/users/@me/lists').items) }

function Get-GoogleTasks($listId) {
    @((Invoke-Tasks "/lists/$listId/tasks?showCompleted=true&showHidden=true&maxResults=100").items) | Where-Object { $_ }
}

function Norm($s) { if ($null -eq $s) { return '' }; $s.Trim().ToLower() }
function NormNotes($s) { if ($null -eq $s) { return '' }; (($s -replace "`r", '').Trim()) }

function Show-Lists {
    $script:AccessToken = Get-AccessToken
    foreach ($l in (Get-GoogleLists)) {
        Write-Host ''
        Write-Host "## $($l.title)"
        $tasks = Get-GoogleTasks $l.id
        if (-not $tasks) { Write-Host '  (empty)'; continue }
        foreach ($t in $tasks) {
            $box = if ($t.status -eq 'completed') { '[x]' } else { '[ ]' }
            $pad = if ($t.parent) { '      ' } else { '  ' }
            Write-Host "$pad$box $($t.title)"
            if ($t.notes) { foreach ($n in ((NormNotes $t.notes) -split "`n")) { Write-Host "$pad    > $n" } }
        }
    }
}

# --- TASKS.md parsing -------------------------------------------------------
function New-Item2($done, $title) {
    [pscustomobject]@{ Done = $done; Title = $title
        Notes = (New-Object System.Collections.Generic.List[string])
        Subs  = (New-Object System.Collections.Generic.List[object]) }
}

function Read-Md {
    $text = [IO.File]::ReadAllText($MdPath, $Utf8)
    $intro = New-Object System.Collections.Generic.List[string]
    $sections = New-Object System.Collections.Generic.List[object]
    $cur = $null; $task = $null
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^##\s+(.+?)\s*$') {
            $cur = [pscustomobject]@{ Title = $Matches[1]; Items = (New-Object System.Collections.Generic.List[object]) }
            $sections.Add($cur); $task = $null
        } elseif ($cur -and $line -match '^- \[( |x|X)\]\s+(.+?)\s*$') {
            $task = New-Item2 ($Matches[1] -ne ' ') $Matches[2]
            $cur.Items.Add($task)
        } elseif ($task -and $line -match '^\s{2,}- \[( |x|X)\]\s+(.+?)\s*$') {
            $task.Subs.Add((New-Item2 ($Matches[1] -ne ' ') $Matches[2]))
        } elseif ($task -and $line -match '^\s{2,}>\s?(.*)$') {
            $task.Notes.Add($Matches[1])
        } elseif (-not $cur) {
            $intro.Add($line)
        }
    }
    return [pscustomobject]@{ Intro = $intro; Sections = $sections }
}

function Write-Md($md) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($l in $md.Intro) { $out.Add($l) }
    foreach ($s in $md.Sections) {
        $out.Add("## $($s.Title)")
        $out.Add('')
        foreach ($i in $s.Items) {
            $out.Add("- [$(if ($i.Done) { 'x' } else { ' ' })] $($i.Title)")
            foreach ($n in $i.Notes) { $out.Add("  > $n") }
            foreach ($sub in $i.Subs) { $out.Add("  - [$(if ($sub.Done) { 'x' } else { ' ' })] $($sub.Title)") }
        }
        $out.Add('')
    }
    while ($out.Count -gt 0 -and $out[$out.Count - 1] -eq '') { $out.RemoveAt($out.Count - 1) }
    [IO.File]::WriteAllText($MdPath, (($out -join "`n") + "`n"), $Utf8)
}

function Find-List($lists, $title) {
    $lists | Where-Object { (Norm $_.title) -eq (Norm $title) } | Select-Object -First 1
}

function Get-NotesText($item) { NormNotes ($item.Notes -join "`n") }

# --- push: TASKS.md -> Google ------------------------------------------------
function Invoke-Push {
    $script:AccessToken = Get-AccessToken
    $md = Read-Md
    $lists = Get-GoogleLists
    $added = 0; $completed = 0; $noted = 0
    foreach ($s in $md.Sections) {
        $list = Find-List $lists $s.Title
        if (-not $list) {
            $list = Invoke-Tasks '/users/@me/lists' 'Post' @{ title = $s.Title }
            Write-Host "Created list: $($s.Title)"
        }
        $existing = Get-GoogleTasks $list.id
        $tops = @{}; $kids = @{}
        foreach ($t in $existing) {
            if ($t.parent) { $kids["$($t.parent)|$(Norm $t.title)"] = $t }
            else { $tops[(Norm $t.title)] = $t }
        }

        # file order -> insert missing tasks in reverse so they appear in file order
        $order = @($s.Items | ForEach-Object { $_ }); [array]::Reverse($order)
        foreach ($i in $order) {
            $g = $tops[(Norm $i.Title)]
            if (-not $g) {
                $body = @{ title = $i.Title }
                $nt = Get-NotesText $i
                if ($nt) { $body.notes = $nt }
                if ($i.Done) { $body.status = 'completed' }
                $g = Invoke-Tasks "/lists/$($list.id)/tasks" 'Post' $body
                $added++
            } else {
                $patch = @{}
                $nt = Get-NotesText $i
                if ($nt -and $nt -ne (NormNotes $g.notes)) { $patch.notes = $nt; $noted++ }
                if ($i.Done -and $g.status -ne 'completed') { $patch.status = 'completed'; $completed++ }
                if ($patch.Count) { Invoke-Tasks "/lists/$($list.id)/tasks/$($g.id)" 'Patch' $patch | Out-Null }
            }
            # subtasks (reverse again so they land in file order)
            $subs = @($i.Subs | ForEach-Object { $_ }); [array]::Reverse($subs)
            foreach ($sub in $subs) {
                $gs = $kids["$($g.id)|$(Norm $sub.Title)"]
                if (-not $gs) {
                    $body = @{ title = $sub.Title }
                    if ($sub.Done) { $body.status = 'completed' }
                    Invoke-Tasks "/lists/$($list.id)/tasks?parent=$($g.id)" 'Post' $body | Out-Null
                    $added++
                } elseif ($sub.Done -and $gs.status -ne 'completed') {
                    Invoke-Tasks "/lists/$($list.id)/tasks/$($gs.id)" 'Patch' @{ status = 'completed' } | Out-Null
                    $completed++
                }
            }
        }
    }
    Write-Host "Push done. Added $added, completed $completed, details updated $noted."
}

# --- pull: Google -> TASKS.md ------------------------------------------------
function Invoke-Pull {
    $script:AccessToken = Get-AccessToken
    $md = Read-Md
    $lists = Get-GoogleLists
    $added = 0; $checked = 0; $noted = 0
    foreach ($s in $md.Sections) {
        $list = Find-List $lists $s.Title
        if (-not $list) { continue }
        $gAll = Get-GoogleTasks $list.id
        $byId = @{}
        foreach ($t in $gAll) { $byId[$t.id] = $t }
        $local = @{}
        foreach ($i in $s.Items) { $local[(Norm $i.Title)] = $i }

        foreach ($t in ($gAll | Where-Object { -not $_.parent })) {
            if (-not (Norm $t.title)) { continue }
            $i = $local[(Norm $t.title)]
            if (-not $i) {
                $i = New-Item2 ($t.status -eq 'completed') $t.title.Trim()
                $s.Items.Add($i); $local[(Norm $t.title)] = $i; $added++
            } elseif ($t.status -eq 'completed' -and -not $i.Done) { $i.Done = $true; $checked++ }

            $gn = NormNotes $t.notes
            # Google wins, but an empty Google "details" never blanks what the file has
            if ($gn -and $gn -ne (Get-NotesText $i)) {
                $i.Notes.Clear()
                foreach ($n in ($gn -split "`n")) { $i.Notes.Add($n) }
                $noted++
            }
            $subLocal = @{}
            foreach ($sub in $i.Subs) { $subLocal[(Norm $sub.Title)] = $sub }
            foreach ($gs in ($gAll | Where-Object { $_.parent -eq $t.id })) {
                if (-not (Norm $gs.title)) { continue }
                $sub = $subLocal[(Norm $gs.title)]
                if (-not $sub) { $i.Subs.Add((New-Item2 ($gs.status -eq 'completed') $gs.title.Trim())); $added++ }
                elseif ($gs.status -eq 'completed' -and -not $sub.Done) { $sub.Done = $true; $checked++ }
            }
        }
    }
    if ($added -or $checked -or $noted) { Write-Md $md }
    Write-Host "Pull done. Added $added, checked off $checked, details updated $noted."
}

switch ($Command) {
    'auth'  { Invoke-Auth }
    'lists' { Show-Lists }
    'push'  { Invoke-Push }
    'pull'  { Invoke-Pull }
    default { Write-Host 'Commands: auth, lists, push, pull' }
}
