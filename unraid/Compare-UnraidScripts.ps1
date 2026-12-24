<#
.SYNOPSIS
    Compares the scripts installed in Unraid's User Scripts plugin with this repo,
    and optionally updates the ones that have fallen behind.

.DESCRIPTION
    Reads every installed script over SSH in one call and compares it with
    unraid/<name>.sh in your working copy. Each one ends up as:

      Same            nothing to do
      Behind          the server has an older version from this repo's history
      EditedOnServer  the server's copy matches no version in git, so someone changed
                      it there. Copy that change into the repo first, or it is lost
      NotInstalled    in the repo, not on the server
      ServerOnly      on the server, not in the repo

    Settings that belong to the server (-KeepSetting, by default DRY_RUN) are not
    counted as a difference, and an update keeps the server's value. Trailing blank
    lines and line endings are ignored too.

    With -Apply, each script marked Behind is updated:
      1. the new copy is uploaded next to the old one, then checked (checksum, bash -n)
      2. the server's copy is re-read, and left alone if it changed since the comparison
      3. the old copy is kept as script.pre-<timestamp>, and the new one moved into place

    It never installs a new script, changes a schedule or runs anything.

.PARAMETER Server
    SSH destination, e.g. root@tower. Defaults to $env:HOMELAB_SSH. The login must work
    without a prompt (ssh-agent or key).

.PARAMETER Name
    Only look at these scripts, e.g. radarr-regrab. Wildcards work.

.PARAMETER ShowDiff
    Print the full diff for each script that differs (- server, + repo).

.PARAMETER Apply
    Update the scripts marked Behind. Without this switch nothing is changed.

.PARAMETER Force
    With -Apply, also overwrite scripts marked EditedOnServer. Needs -Name.

.PARAMETER KeepSetting
    Variables whose value on the server wins over the repo's.

.EXAMPLE
    .\unraid\Compare-UnraidScripts.ps1 -Server root@tower
    # What differs? Changes nothing

.EXAMPLE
    .\unraid\Compare-UnraidScripts.ps1 -Server root@tower -Name sonarr-reclaim -ShowDiff

.EXAMPLE
    .\unraid\Compare-UnraidScripts.ps1 -Server root@tower -Name sonarr-reclaim -Apply
#>

#Requires -Version 7.0

[CmdletBinding()]
param(
    [string]$Server = $env:HOMELAB_SSH,
    [SupportsWildcards()][string[]]$Name = '*',
    [switch]$ShowDiff,
    [switch]$Apply,
    [switch]$Force,
    [string[]]$KeepSetting = @('DRY_RUN')
)

$ErrorActionPreference = 'Stop'
$RemoteRoot = '/boot/config/plugins/user.scripts/scripts'
$RepoRoot   = Split-Path $PSScriptRoot -Parent
$Utf8       = [Text.UTF8Encoding]::new($false)

if (-not $Server) { throw 'Give -Server (e.g. root@tower) or set $env:HOMELAB_SSH.' }
if ($Server -notmatch '^[\w.@:-]+$' -or $Server.StartsWith('-')) { throw "Not a valid SSH destination: $Server" }
if ($Force -and ($Name -join '') -match '\*') { throw '-Force overwrites edits made on the server. Name the scripts with -Name.' }

# Windows' own OpenSSH talks to the Windows ssh-agent; the one bundled with Git doesn't.
$Ssh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
if (-not $env:SystemRoot -or -not (Test-Path $Ssh)) { $Ssh = 'ssh' }

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
function Invoke-Remote([string]$Command, [string]$StdIn = '') {
    $out = $StdIn | & $Ssh -o BatchMode=yes -o ConnectTimeout=10 $Server $Command
    if ($LASTEXITCODE -ne 0) { throw "ssh to $Server failed (exit $LASTEXITCODE): $($out -join ' ')" }
    $out
}

# LF endings, exactly one newline at the end
function ConvertTo-Normal([string]$Text) { ($Text -replace "`r", '').TrimEnd() + "`n" }

function Get-SettingValue([string]$Text, [string]$Setting) {
    if ($Text -match "(?m)^$([regex]::Escape($Setting))=(\S+)") { $Matches[1] }
}

# $Text with the values of -KeepSetting taken from $Source. A trailing comment stays in
# the same column, as it would if you had flipped the value by hand.
function Copy-Setting([string]$Text, [string]$Source) {
    foreach ($s in $KeepSetting) {
        $value = Get-SettingValue $Source $s
        if ($null -eq $value) { continue }
        $rx = [regex]"(?m)^($([regex]::Escape($s))=)(\S+)([ \t]*)"
        $Text = $rx.Replace($Text, {
            param($m)
            $gap = $m.Groups[3].Length
            if ($gap) { $gap = [Math]::Max(1, $m.Groups[2].Length + $gap - $value.Length) }
            $m.Groups[1].Value + $value + ' ' * $gap
        }, 1)
    }
    $Text
}

# For comparing only: blanks out the kept settings and the spacing after them
function Hide-Setting([string]$Text) {
    foreach ($s in $KeepSetting) {
        $Text = ([regex]"(?m)^($([regex]::Escape($s))=)\S+[ \t]*").Replace($Text, '$1', 1)
    }
    $Text
}

# Is this text (ignoring kept settings) any committed version of the file?
function Test-InHistory([string]$Path, [string]$Text) {
    $wanted = Hide-Setting $Text
    foreach ($commit in (git -C $RepoRoot log --format=%H -- $Path)) {
        $old = (git -C $RepoRoot show "${commit}:$Path" 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0) { continue }   # the commit that deleted or renamed it
        if ((Hide-Setting (ConvertTo-Normal $old)) -ceq $wanted) { return $true }
    }
    $false
}

function Get-Sha256([byte[]]$Bytes) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLower()
}

function Get-DiffLine([string]$Old, [string]$New) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) "unraid-compare-$PID"
    New-Item -ItemType Directory -Force $dir | Out-Null
    try {
        [IO.File]::WriteAllText("$dir/server", $Old, $Utf8)
        [IO.File]::WriteAllText("$dir/repo", $New, $Utf8)
        git -c core.autocrlf=false diff --no-index --no-color -- "$dir/server" "$dir/repo" | Select-Object -Skip 4
    }
    finally { Remove-Item $dir -Recurse -Force }
}

# -----------------------------------------------------------------------------
# Compare
# -----------------------------------------------------------------------------
# git output is read as text below; make sure it's decoded as UTF-8
$oldEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = $Utf8
try {
    $live = @{}
    # One line per script: name, checksum, content
    $read = "cd $RemoteRoot && for d in */; do n=`${d%/}; [ -f `"`$n/script`" ] && " +
            "printf '%s\t%s\t%s\n' `"`$n`" `"`$(sha256sum < `"`$n/script`" | cut -c1-64)`" `"`$(base64 -w0 < `"`$n/script`")`"; done; true"
    foreach ($line in (Invoke-Remote $read)) {
        $n, $sha, $b64 = $line -split "`t"
        $live[$n] = @{ Sha = $sha; Text = ConvertTo-Normal $Utf8.GetString([Convert]::FromBase64String($b64)) }
    }
    if ($live.Count -eq 0) { throw "No scripts found in $RemoteRoot on $Server." }

    $repo = @{}
    foreach ($f in Get-ChildItem (Join-Path $PSScriptRoot '*.sh')) {
        $repo[$f.BaseName] = ConvertTo-Normal ([IO.File]::ReadAllText($f.FullName))
    }

    $results = foreach ($n in (@($live.Keys) + @($repo.Keys) | Sort-Object -Unique)) {
        if (-not ($Name | Where-Object { $n -like $_ })) { continue }
        $r = [pscustomobject]@{ Name = $n; Status = ''; Changed = ''; Kept = ''; Target = $null; Diff = @() }
        if     (-not $repo.ContainsKey($n)) { $r.Status = 'ServerOnly' }
        elseif (-not $live.ContainsKey($n)) { $r.Status = 'NotInstalled' }
        else {
            $r.Target = Copy-Setting $repo[$n] $live[$n].Text
            $r.Kept = ($KeepSetting | ForEach-Object {
                $l = Get-SettingValue $live[$n].Text $_
                if ($l -and $l -cne (Get-SettingValue $repo[$n] $_)) { "$_=$l" }
            }) -join ', '
            if ((Hide-Setting $repo[$n]) -ceq (Hide-Setting $live[$n].Text)) { $r.Status = 'Same' }
            else {
                $r.Status = (Test-InHistory "unraid/$n.sh" $live[$n].Text) ? 'Behind' : 'EditedOnServer'
                $r.Diff = @(Get-DiffLine $live[$n].Text $r.Target)
                $r.Changed = '+{0} -{1}' -f @($r.Diff -match '^\+').Count, @($r.Diff -match '^-').Count
            }
        }
        $r
    }
    if (-not $results) { throw "Nothing matches -Name $($Name -join ', ')." }

    $colour = @{ Behind = 'Yellow'; EditedOnServer = 'Red'; Same = 'Green' }
    Write-Host ("`n{0,-24} {1,-15} {2,-12} {3}" -f 'Script', 'Status', 'Repo vs live', 'Server setting kept')
    foreach ($r in $results) {
        Write-Host ('{0,-24} {1,-15} {2,-12} {3}' -f $r.Name, $r.Status, $r.Changed, $r.Kept) -ForegroundColor ($colour[$r.Status] ?? 'Gray')
    }

    if ($ShowDiff) {
        foreach ($r in $results | Where-Object { $_.Diff }) {
            Write-Host "`n--- $($r.Name): - server, + repo" -ForegroundColor Cyan
            foreach ($l in $r.Diff) {
                Write-Host $l -ForegroundColor ($l[0] -eq '+' ? 'Green' : $l[0] -eq '-' ? 'Red' : 'Gray')
            }
        }
    }

    # -------------------------------------------------------------------------
    # Update
    # -------------------------------------------------------------------------
    $edited = @($results | Where-Object Status -eq 'EditedOnServer')
    $todo   = @($results | Where-Object { $_.Status -eq 'Behind' -or ($Force -and $_.Status -eq 'EditedOnServer') })
    Write-Host ''
    if ($edited -and -not $Force) {
        Write-Host "Changed on the server, not updated: $($edited.Name -join ', '). Use -ShowDiff, then copy the change into the repo." -ForegroundColor Red
    }
    if (-not $todo) { Write-Host 'Nothing to update.'; return }
    if (-not $Apply) {
        Write-Host "PREVIEW: -Apply would update $($todo.Name -join ', '). Nothing was changed." -ForegroundColor Yellow
        return
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $failed = 0
    foreach ($r in $todo) {
        if ($r.Name -notmatch '^[\w-]+$') { Write-Warning "$($r.Name): unexpected name, skipped"; $failed++; continue }
        $bytes = $Utf8.GetBytes($r.Target)
        $install = "cd $RemoteRoot/$($r.Name) || exit 1; trap 'rm -f script.new' EXIT; " +
            'base64 -di > script.new || exit 1; ' +
            "[ `"`$(sha256sum < script.new | cut -c1-64)`" = $(Get-Sha256 $bytes) ] || { echo 'upload was damaged'; exit 1; }; " +
            "bash -n script.new || { echo 'bash syntax check failed'; exit 1; }; " +
            "[ `"`$(sha256sum < script | cut -c1-64)`" = $($live[$r.Name].Sha) ] || { echo 'the server copy changed since it was compared'; exit 1; }; " +
            "cp -p script script.pre-$stamp && mv -f script.new script"
        try {
            Invoke-Remote $install ([Convert]::ToBase64String($bytes)) | Out-Null
            Write-Host "$($r.Name): updated, old copy kept as script.pre-$stamp$($r.Kept ? "; kept $($r.Kept)" : '')" -ForegroundColor Green
        }
        catch { Write-Warning "$($r.Name): not updated. $_"; $failed++ }
    }
    if ($failed) { throw "$failed script(s) were not updated." }
}
finally { [Console]::OutputEncoding = $oldEncoding }
