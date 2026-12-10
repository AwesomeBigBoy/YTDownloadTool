<#
.SYNOPSIS
    Weekly yt-dlp update: when yt-dlp has a newer stable release, verify and test it, pin it in
    build/external-deps.json and publish the next YtDlpTool release.

.DESCRIPTION
    YouTube changes its site often and yt-dlp follows with fixes (a stable release every 12
    days or so); a yt-dlp a few weeks old starts failing to parse or download. Users get a new
    yt-dlp only through a YtDlpTool release (the in-app update compares the manifest's
    ytDlpVersion with the installed one), so this script cuts one. It publishes nothing it has
    not checked, in this order:

      1. the newest stable yt-dlp release that has been out -VettingHours (72) without yt-dlp
         replacing it, and is newer than the pinned one: a release pulled or hot-fixed in its
         first days, broken or caught being malicious, never qualifies (24 h when the pinned
         one has a published vulnerability);
      2. no published vulnerability affects it (GitHub's advisory database);
      3. its SHA2-256SUMS is signed by yt-dlp's release key (build/yt-dlp-signing-key.asc,
         fingerprint pinned below) and its yt-dlp_win.zip line equals GitHub's own digest;
      4. this PC's endpoint security sees the zip and every file in it written here (never
         run) and leaves them all in place, unchanged;
      5. in a disposable Windows Sandbox, never on this PC: build/fetch-external-deps.ps1 runs
         as release.yml runs it (download, SHA-256, `yt-dlp --version` equal to the pin), then
         a smoke test runs that yt-dlp the way the app does (its arguments, a PATH without a
         JavaScript runtime): two videos parse with video and audio formats, one of them up to
         1080p or more, and a short video downloads and merges into an mp4 with both streams.
         Meanwhile it may connect only to YouTube/Google names ($AllowedHosts) and start only
         ffmpeg/ffprobe; afterwards every file it came with must still be there, unchanged;
      6. dotnet test -c Release passes (it does not involve the candidate).

    Then it commits build/external-deps.json alone, tags the next patch version with the notes
    in build/ytdlp-update-notes.zh-TW.txt, pushes branch and tag together, waits for
    release.yml and checks the published release. All of this happens in a temporary git
    worktree of origin's release branch: the working copy it is started from is not touched
    (after a release it is behind origin; pull before committing there). Pushes use the git
    credentials of the user running it.

    Log: %LOCALAPPDATA%\YtDlpToolMaintenance\logs, the outcome in last-run.json beside it, and
    a Windows notification when a release is published or something fails.

    Security: it ships only the yt-dlp pin (any other change waiting on the branch stops it);
    takes upstream data only in yt-dlp's tag and download-address shapes; holds no token (git
    pushes with the signed-in user's credential manager, never prompting); and runs as a
    plain, visible, unelevated PowerShell under the existing execution policy.

.EXAMPLE
    powershell -NoProfile -File build\update-ytdlp.ps1 -DryRun
    Every check, then shows the commit and the tag it would push; pushes nothing.

.EXAMPLE
    powershell -NoProfile -File build\update-ytdlp.ps1 -CheckVersion 2026.12.06
    Every check on that yt-dlp version, whatever is pinned; commits and pushes nothing.

.EXAMPLE
    powershell -NoProfile -File build\update-ytdlp.ps1 -RegisterTask
    Runs this script every Tuesday at 12:00 as the current user (Task Scheduler).
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'Run')]
    [switch] $DryRun,

    # A release qualifies once it has been out this long without yt-dlp replacing it: one
    # pulled or hot-fixed in its first days (broken, or caught being malicious) never does.
    # 0 takes the newest at once; every other check still applies.
    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(0, 720)]
    [int] $VettingHours = 72,

    # Runs every check on this yt-dlp version and stops before committing: nothing is pushed.
    [Parameter(ParameterSetName = 'Run')]
    [ValidatePattern('^\d{4}\.\d{2}\.\d{2}(\.\d+)?$')]
    [string] $CheckVersion,

    [Parameter(ParameterSetName = 'Run')]
    [string] $Branch = 'feat/initial-implementation',

    [Parameter(ParameterSetName = 'Register', Mandatory = $true)]
    [switch] $RegisterTask,

    [Parameter(ParameterSetName = 'Register')]
    [System.DayOfWeek] $Day = [System.DayOfWeek]::Tuesday,

    [Parameter(ParameterSetName = 'Register')]
    [ValidatePattern('^\d{1,2}:\d{2}$')]
    [string] $At = '12:00',

    [Parameter(ParameterSetName = 'Unregister', Mandatory = $true)]
    [switch] $UnregisterTask,

    # Internal: what runs inside the Windows Sandbox (Invoke-InSandbox writes the job file).
    [Parameter(ParameterSetName = 'Sandbox', Mandatory = $true)]
    [string] $SandboxJob
)

# In the sandbox, before anything says 'Stop': its Windows runs en-US but carries only this PC's
# (zh-TW) strings for the archive module, and once 'Stop' is in effect that missing
# en-US\ArchiveResources.psd1 fails the whole module, Expand-Archive included, which
# fetch-external-deps.ps1 needs. Loaded now, it falls back to its built-in strings.
if ($PSCmdlet.ParameterSetName -eq 'Sandbox') { Import-Module Microsoft.PowerShell.Archive -ErrorAction SilentlyContinue }

Set-StrictMode -Version 1
$ErrorActionPreference = 'Stop'
# Windows PowerShell's Invoke-WebRequest is many times slower while it draws progress.
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$TaskName = 'YtDlpTool weekly yt-dlp update'
$Upstream = 'yt-dlp/yt-dlp'
# yt-dlp's release signing key. public.key was byte-identical at every tag from 2024.12.06 to
# 2026.12.06. If the sums are ever signed by another key, the update stops: check by hand.
$SigningKeyFingerprint = 'AC0CBBE6848D6A873464AF4E57CF65933B5A7581'
$SmallVideo = 'jNQXAC9IVRw'   # "Me at the zoo": YouTube's first video, 19 s, up to 240p
$LargeVideo = 'aqz-KE-bpKQ'   # Big Buck Bunny (Blender Foundation), up to 2160p
# Where the tested yt-dlp may connect: YouTube and the Google hosts its YouTube code uses. A
# connection anywhere else, or a program other than ffmpeg/ffprobe, stops the update; a host
# yt-dlp starts to need legitimately is added here after a look.
$AllowedHosts = '(^|\.)(youtube\.com|youtu\.be|youtube-nocookie\.com|googlevideo\.com|ytimg\.com|ggpht\.com|youtubei\.googleapis\.com|jnn-pa\.googleapis\.com|www\.google\.com)$'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$StateDir = Join-Path $env:LOCALAPPDATA 'YtDlpToolMaintenance'
$LogDir = Join-Path $StateDir 'logs'
$Utf8 = New-Object System.Text.UTF8Encoding $false

$script:LogFile = $null
$script:Work = $null
$script:Worktree = $null
$script:LocalTag = $null
$script:Tag = $null
$script:Pushed = $false
$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:Net = $null
$script:RunId = Get-Date -Format 'yyyyMMdd-HHmmss'

# ── plumbing ───────────────────────────────────────────────────────────────────────

function Write-Log([string] $Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line
    if ($script:LogFile) { [IO.File]::AppendAllText($script:LogFile, $line + "`r`n", $Utf8) }
}

function Get-Tail([string] $Text, [int] $Lines = 8) {
    $all = @(($Text -split "`r?`n") | Where-Object { $_.Trim() })
    ($all | Select-Object -Last $Lines) -join ' | '
}

# Windows command-line quoting (CommandLineToArgvW), for ProcessStartInfo.Arguments.
function ConvertTo-Argument([string] $Arg) {
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $slashes = 0
    foreach ($c in $Arg.ToCharArray()) {
        if ($c -eq [char]'\') { $slashes++; continue }
        if ($c -eq [char]'"') { [void]$sb.Append([char]'\', 2 * $slashes + 1) }
        elseif ($slashes -gt 0) { [void]$sb.Append([char]'\', $slashes) }
        [void]$sb.Append($c)
        $slashes = 0
    }
    [void]$sb.Append([char]'\', 2 * $slashes)
    [void]$sb.Append('"')
    $sb.ToString()
}

# Runs a program with a time limit and returns its exit code and output. Not the call
# operator: Windows PowerShell turns a native program's stderr into errors, and a hung
# program would hold the scheduled task for ever.
function Invoke-Tool {
    param(
        [Parameter(Mandatory = $true)] [string] $FilePath,
        [string[]] $ArgumentList = @(),
        [string] $WorkingDirectory = $RepoRoot,
        [hashtable] $Environment,
        [int] $TimeoutSec = 600,
        # Called with the process id every 100 ms until it exits.
        [scriptblock] $WhileRunning,
        [switch] $AllowFailure
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($ArgumentList) | ForEach-Object { ConvertTo-Argument $_ }) -join ' '
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $Utf8
    $psi.StandardErrorEncoding = $Utf8
    if ($Environment) {
        foreach ($key in @($Environment.Keys)) {
            if ($null -eq $Environment[$key]) { $psi.EnvironmentVariables.Remove($key) }
            else { $psi.EnvironmentVariables[$key] = [string]$Environment[$key] }
        }
    }
    $name = [IO.Path]::GetFileName($FilePath)
    $p = [System.Diagnostics.Process]::Start($psi)
    try {
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
        while (-not $p.WaitForExit(100)) {
            if ($WhileRunning) { & $WhileRunning $p.Id }
            if ([DateTime]::UtcNow -gt $deadline) {
                Start-Process -FilePath 'taskkill.exe' -ArgumentList '/T', '/F', '/PID', $p.Id -NoNewWindow -Wait
                throw "$name did not finish within $TimeoutSec s ($($psi.Arguments))"
            }
        }
        $p.WaitForExit()
        $result = New-Object psobject -Property @{ ExitCode = $p.ExitCode; StdOut = $out.Result; StdErr = $err.Result }
    }
    finally { $p.Dispose() }
    if (-not $AllowFailure -and $result.ExitCode -ne 0) {
        throw "$name exited with $($result.ExitCode): $(Get-Tail ($result.StdErr + "`n" + $result.StdOut))"
    }
    $result
}

# -UserAgent, not -Headers: Windows PowerShell refuses User-Agent as a header. no-cache: the
# API otherwise serves a release from before its uploads finished.
function Invoke-GitHubApi([string] $Path) {
    Invoke-RestMethod -Uri "https://api.github.com/$Path" -UseBasicParsing -TimeoutSec 60 `
        -UserAgent 'YtDlpTool-update-ytdlp' -Headers @{ 'Cache-Control' = 'no-cache' }
}

function Save-File([string] $Url, [string] $Path) {
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing -TimeoutSec 300 -UserAgent 'YtDlpTool-update-ytdlp'
}

# A string in Windows PowerShell, a DateTime in PowerShell 7: the cast takes both, offset kept.
function Get-AgeHours($PublishedAt) { ([DateTimeOffset]::UtcNow - [DateTimeOffset]$PublishedAt).TotalHours }

function Get-Release([string] $Owner, [string] $Repo, [string] $Tag) {
    try { return Invoke-GitHubApi "repos/$Owner/$Repo/releases/tags/$Tag" }
    catch {
        $response = $_.Exception.Response
        if ($response -and [int]$response.StatusCode -eq 404) { return $null }
        throw
    }
}

function Find-ReleaseRun([string] $Owner, [string] $Repo, [string] $Tag) {
    $runs = Invoke-GitHubApi "repos/$Owner/$Repo/actions/runs?event=push&per_page=30"
    @($runs.workflow_runs) | Where-Object { $_.head_branch -eq $Tag -and $_.name -eq 'Release' } | Select-Object -First 1
}

function Show-Notification([string] $Title, [string] $Body) {
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml('<toast><visual><binding template="ToastGeneric"><text>' +
            [Security.SecurityElement]::Escape($Title) + '</text><text>' +
            [Security.SecurityElement]::Escape($Body) + '</text></binding></visual></toast>')
        # Windows PowerShell's own app id: a script has none of its own.
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show(
            (New-Object Windows.UI.Notifications.ToastNotification $xml))
    }
    catch { Write-Log "(notification not shown: $($_.Exception.Message))" }
}

function Save-State([hashtable] $State) {
    $State['time'] = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    $State['log'] = $script:LogFile
    [IO.File]::WriteAllText((Join-Path $StateDir 'last-run.json'), (ConvertTo-Json $State), $Utf8)
}

function Add-Warnings([string] $Stderr) {
    foreach ($line in ($Stderr -split "`r?`n")) {
        $line = $line.Trim()
        if ($line -like 'WARNING:*' -and -not $script:Warnings.Contains($line)) { $script:Warnings.Add($line) }
    }
}

function Get-Field($Dictionary, [string] $Key) {
    if ($Dictionary -is [System.Collections.Generic.IDictionary[string, object]] -and $Dictionary.ContainsKey($Key)) { return $Dictionary[$Key] }
    $null
}

# ── checks ─────────────────────────────────────────────────────────────────────────

function Find-Gpg {
    # Git for Windows carries gpg: <root>\usr\bin\gpg.exe beside <root>\cmd or <root>\mingw64.
    $dir = Split-Path (Get-Command git.exe).Source
    while ($dir) {
        $candidate = Join-Path $dir 'usr\bin\gpg.exe'
        if (Test-Path $candidate) { return $candidate }
        $parent = Split-Path $dir
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    $cmd = Get-Command gpg.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'gpg.exe not found (Git for Windows includes it), so the yt-dlp signature cannot be checked'
}

# Git's gpg is an MSYS program: it reads C:\x as a relative path, and /c/x as C:\x.
function ConvertTo-MsysPath([string] $Path) {
    if ($Path -match '^([A-Za-z]):[\\/](.*)$') { return '/' + $Matches[1].ToLowerInvariant() + '/' + ($Matches[2] -replace '\\', '/') }
    $Path -replace '\\', '/'
}

function Assert-YtDlpSignature([string] $Sums, [string] $Signature) {
    $gpg = Find-Gpg
    $gpgHome = Join-Path $script:Work 'gnupg'
    New-Item -ItemType Directory -Force -Path $gpgHome | Out-Null
    $key = Join-Path $PSScriptRoot 'yt-dlp-signing-key.asc'
    $homeArg = ConvertTo-MsysPath $gpgHome
    Invoke-Tool $gpg @('--homedir', $homeArg, '--batch', '--quiet', '--import', (ConvertTo-MsysPath $key)) -TimeoutSec 120 | Out-Null
    $v = Invoke-Tool $gpg @('--homedir', $homeArg, '--batch', '--status-fd', '1', '--verify',
        (ConvertTo-MsysPath $Signature), (ConvertTo-MsysPath $Sums)) -TimeoutSec 120 -AllowFailure
    $fingerprints = @()
    foreach ($line in ($v.StdOut -split "`r?`n")) {
        if ($line -match '^\[GNUPG:\] VALIDSIG ([0-9A-F]{40}) ') { $fingerprints += $Matches[1] }
    }
    if ($v.ExitCode -ne 0 -or $fingerprints -notcontains $SigningKeyFingerprint) {
        throw "SHA2-256SUMS is not signed by yt-dlp's release key ${SigningKeyFingerprint}: $(Get-Tail ($v.StdOut + "`n" + $v.StdErr) 4)"
    }
}

function Get-VideoInfo([string] $YtDlp, [hashtable] $Sandbox, [string[]] $Common, [string] $Id) {
    $r = Invoke-Tool $YtDlp (@('--dump-single-json', '--skip-download', '--no-playlist') + $Common + @('--', "https://www.youtube.com/watch?v=$Id")) `
        -Environment $Sandbox -TimeoutSec 300 -WhileRunning $script:WatchNet -AllowFailure
    Update-DnsNames $script:Net
    Add-Warnings $r.StdErr
    if ($r.ExitCode -ne 0) { throw "yt-dlp could not read ${Id}: $(Get-Tail $r.StdErr 4)" }
    Add-Type -AssemblyName System.Web.Extensions
    $json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $json.MaxJsonLength = [int]::MaxValue
    $json.RecursionLimit = 512
    $formats = @((Get-Field $json.DeserializeObject($r.StdOut) 'formats'))
    $video = @($formats | Where-Object { $v = [string](Get-Field $_ 'vcodec'); $v -and $v -ne 'none' -and [int](Get-Field $_ 'height') -gt 0 })
    $audio = @($formats | Where-Object { $a = [string](Get-Field $_ 'acodec'); [string](Get-Field $_ 'vcodec') -eq 'none' -and $a -and $a -ne 'none' })
    $max = 0
    foreach ($f in $video) { $h = [int](Get-Field $f 'height'); if ($h -gt $max) { $max = $h } }
    Write-Log "  ${Id}: $($formats.Count) formats, $($video.Count) with video (up to ${max}p), $($audio.Count) audio only"
    New-Object psobject -Property @{ Id = $Id; Video = $video; Audio = $audio; MaxHeight = $max }
}

# ── what the tested yt-dlp does ─────────────────────────────────────────────────────

# Remote addresses of the TCP connections given processes own, IPv4 and IPv6, from
# iphlpapi: quick enough to read every 100 ms while yt-dlp runs.
function Initialize-TcpOwners {
    if ('TcpOwners' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Runtime.InteropServices;
public static class TcpOwners {
    [DllImport("iphlpapi.dll")]
    static extern uint GetExtendedTcpTable(IntPtr table, ref int size, bool sort, int family, int tableClass, uint reserved);
    public static List<string> RemoteAddresses(int[] pids) {
        var found = new List<string>();
        Read(2, 24, 12, 4, 20, pids, found);    // AF_INET, MIB_TCPROW_OWNER_PID
        Read(23, 56, 24, 16, 52, pids, found);  // AF_INET6, MIB_TCP6ROW_OWNER_PID
        return found;
    }
    static void Read(int family, int rowSize, int remoteOffset, int remoteLength, int pidOffset, int[] pids, List<string> found) {
        int size = 0;
        GetExtendedTcpTable(IntPtr.Zero, ref size, false, family, 5, 0);   // TCP_TABLE_OWNER_PID_ALL
        if (size <= 0) return;
        size += 16384;
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try {
            if (GetExtendedTcpTable(buffer, ref size, false, family, 5, 0) != 0) return;
            int count = Marshal.ReadInt32(buffer);
            IntPtr row = IntPtr.Add(buffer, 4);
            for (int i = 0; i < count; i++) {
                if (Array.IndexOf(pids, Marshal.ReadInt32(row, pidOffset)) >= 0) {
                    var bytes = new byte[remoteLength];
                    Marshal.Copy(IntPtr.Add(row, remoteOffset), bytes, 0, remoteLength);
                    var address = new IPAddress(bytes);
                    if (!address.Equals(IPAddress.Any) && !address.Equals(IPAddress.IPv6Any)) found.Add(address.ToString());
                }
                row = IntPtr.Add(row, rowSize);
            }
        } finally { Marshal.FreeHGlobal(buffer); }
    }
}
'@
}

# Which names resolved to which addresses, from Windows' DNS cache (A and AAAA records).
function Update-DnsNames($Net) {
    foreach ($e in @(Get-DnsClientCache -ErrorAction SilentlyContinue)) {
        if (($e.Type -eq 1 -or $e.Type -eq 28) -and $e.Data) {
            $ip = [string]$e.Data
            if (-not $Net.Dns.ContainsKey($ip)) { $Net.Dns[$ip] = @{} }
            $Net.Dns[$ip][[string]$e.Entry] = $true
        }
    }
}

function New-NetWatch {
    Initialize-TcpOwners
    $net = @{ Remote = @{}; Children = @{}; Dns = @{}; Clock = [Diagnostics.Stopwatch]::StartNew(); LastSlow = -10000 }
    Update-DnsNames $net
    $net
}

# Every 100 ms while a tested yt-dlp runs: the connections of it and of the programs it
# started; once a second, those programs and the DNS cache.
$script:WatchNet = {
    param([int] $ProcessId)
    $net = $script:Net
    $ids = [int[]](@($ProcessId) + @($net.Children.Keys))
    foreach ($ip in [TcpOwners]::RemoteAddresses($ids)) { $net.Remote[$ip] = $true }
    if ($net.Clock.ElapsedMilliseconds - $net.LastSlow -ge 1000) {
        $net.LastSlow = $net.Clock.ElapsedMilliseconds
        foreach ($c in @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId=$ProcessId" -ErrorAction SilentlyContinue)) {
            # A program that is already ending (ffmpeg -version lasts milliseconds) may have no
            # readable path any more; its command line, or at least its name, still tells.
            $path = [string]$c.ExecutablePath
            if (-not $path -and [string]$c.CommandLine -match '^\s*(?:"([^"]+)"|(\S+))') { $path = "$($Matches[1])$($Matches[2])" }
            if ($path -and -not [IO.Path]::IsPathRooted($path)) { $path = '' }
            $seen = $net.Children[[int]$c.ProcessId]
            if (-not $seen -or (-not $seen.Path -and $path)) {
                $net.Children[[int]$c.ProcessId] = New-Object psobject -Property @{ Name = [string]$c.Name; Path = $path }
            }
        }
        Update-DnsNames $net
    }
}

function ConvertTo-Number([string] $Ip) {
    $b = ([Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    [uint64]$b[0] * 16777216 + [uint64]$b[1] * 65536 + [uint64]$b[2] * 256 + [uint64]$b[3]
}

function ConvertTo-Ranges($Prefixes) {
    foreach ($p in @($Prefixes)) {
        if ([string]$p.ipv4Prefix -match '^(\d+\.\d+\.\d+\.\d+)/(\d+)$') {
            $size = [uint64][math]::Pow(2, 32 - [int]$Matches[2])
            New-Object psobject -Property @{ Base = (ConvertTo-Number $Matches[1]); Size = $size }
        }
    }
}

function Test-InRanges([uint64] $Number, $Ranges) {
    foreach ($r in $Ranges) { if ($Number -ge $r.Base -and $Number -lt $r.Base + $r.Size) { return $true } }
    $false
}

# Google's own service addresses: goog.json minus the ranges Google Cloud customers rent.
function Get-GoogleServiceRanges {
    try {
        $goog = Invoke-RestMethod -Uri 'https://www.gstatic.com/ipranges/goog.json' -UseBasicParsing -TimeoutSec 60
        $cloud = Invoke-RestMethod -Uri 'https://www.gstatic.com/ipranges/cloud.json' -UseBasicParsing -TimeoutSec 60
        return @{ Own = @(ConvertTo-Ranges $goog.prefixes); Cloud = @(ConvertTo-Ranges $cloud.prefixes) }
    }
    catch {
        Write-Log "  (Google's address list is not available: $($_.Exception.Message))"
        return @{ Own = @(); Cloud = @() }
    }
}

# Throws unless the tested yt-dlp connected only to allowed YouTube/Google names (or, when the
# name was not seen, to Google's own service addresses) and started only ffmpeg/ffprobe.
# Returns the domains it reached.
function Assert-NetBehaviour($Net, [string] $BinDir) {
    $problems = New-Object System.Collections.Generic.List[string]
    $system = [Environment]::GetFolderPath('System')
    foreach ($child in @($Net.Children.Values)) {
        $name = ([string]$child.Name).ToLowerInvariant()
        $path = [string]$child.Path
        $tool = $name -in @('ffmpeg.exe', 'ffprobe.exe')
        $console = $name -eq 'conhost.exe'
        if ($path) {
            $ok = ($tool -and $path.StartsWith($BinDir, [StringComparison]::OrdinalIgnoreCase)) -or
                  ($console -and $path.StartsWith($system, [StringComparison]::OrdinalIgnoreCase))
            Write-Log "  yt-dlp started $path"
        }
        else {
            # Seen only as it ended: the name is all there is.
            $ok = $tool -or $console
            Write-Log "  yt-dlp started $name (it ended before its path could be read)"
        }
        if (-not $ok) { $problems.Add("started $(if ($path) { $path } else { "$name (path unreadable)" })") }
    }
    $google = $null
    $domains = New-Object System.Collections.Generic.List[string]
    foreach ($ip in @($Net.Remote.Keys)) {
        if ($ip -match '^127\.' -or $ip -eq '::1') { continue }
        $names = @()
        if ($Net.Dns.ContainsKey($ip)) { $names = @($Net.Dns[$ip].Keys) }
        $known = $false
        foreach ($n in $names) {
            if ($n -match $AllowedHosts) {
                $known = $true
                if (-not $domains.Contains($Matches[2])) { $domains.Add($Matches[2]) }
            }
        }
        if ($known) { continue }
        if ($ip -notmatch ':') {
            if (-not $google) { $google = Get-GoogleServiceRanges }
            $number = ConvertTo-Number $ip
            if ((Test-InRanges $number $google.Own) -and -not (Test-InRanges $number $google.Cloud)) {
                Write-Log "  $ip is a Google service address (the name it was reached by was not seen)"
                continue
            }
        }
        $problems.Add("connected to $ip ($(if ($names.Count) { $names -join ', ' } else { 'no DNS name' }))")
    }
    if ($problems.Count -gt 0) { throw "yt-dlp did something unexpected while tested: $($problems -join '; ')" }
    @($domains | Sort-Object)
}

function Get-FileHashes([string] $Dir) {
    $hashes = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -File)) {
        $hashes[$f.FullName.Substring($Dir.Length)] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    $hashes
}

# Endpoint security scans what runs: a file it quarantined is missing afterwards. A file that
# changed or appeared would be yt-dlp writing into its own folder, which it never does.
function Assert-FilesIntact($Before, [string] $Dir) {
    $after = Get-FileHashes $Dir
    $missing = @($Before.Keys | Where-Object { -not $after.ContainsKey($_) })
    $changed = @($Before.Keys | Where-Object { $after.ContainsKey($_) -and $after[$_] -ne $Before[$_] })
    $added = @($after.Keys | Where-Object { -not $Before.ContainsKey($_) })
    if ($missing.Count -or $changed.Count -or $added.Count) {
        throw "files changed while yt-dlp was tested (quarantined by endpoint security, or written by yt-dlp): missing [$($missing -join ', ')], changed [$($changed -join ', ')], new [$($added -join ', ')]"
    }
    "$($after.Count) files"
}

# Published vulnerabilities affecting this yt-dlp version (GitHub's advisory database).
function Get-KnownAdvisories([string] $Version) {
    $list = Invoke-GitHubApi "advisories?ecosystem=pip&affects=yt-dlp@$Version&per_page=100"
    @(@($list) | Where-Object { $_ } | ForEach-Object { '{0} ({1})' -f $_.ghsa_id, $_.severity })
}

function Format-Window([int] $Hours) {
    if ($Hours % 24 -eq 0) { return "$($Hours / 24) 天" }
    "$Hours 小時"
}

# ── this PC's endpoint security, and the Windows Sandbox ───────────────────────────

# The PC's endpoint security looks at the new yt-dlp without anything running it: the zip and
# every file in it are written here (scanned on write) and must all still be there, unchanged,
# a while later. Nothing on this PC ever runs the candidate; the sandbox does.
function Assert-HostScan([string] $Url, [string] $Sha) {
    $dir = Join-Path $script:Work 'scan'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $zip = Join-Path $dir 'yt-dlp_win.zip'
    Save-File $Url $zip
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $Sha.ToUpperInvariant()) {
        throw 'the downloaded yt-dlp_win.zip does not match its signed SHA-256'
    }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $expected = @{}
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        foreach ($entry in $archive.Entries) {
            if (-not $entry.Name) { continue }   # a folder
            $hasher = [Security.Cryptography.SHA256]::Create()
            $stream = $entry.Open()
            try { $expected[$entry.FullName.Replace('/', '\')] = [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-', '') }
            finally { $stream.Dispose(); $hasher.Dispose() }
        }
    }
    finally { $archive.Dispose() }
    $target = Join-Path $dir 'yt-dlp'
    # Refuses entries that would land outside $target.
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $target)
    Start-Sleep -Seconds 15
    $missing = @(); $changed = @()
    if (-not (Test-Path -LiteralPath $zip)) { $missing += 'yt-dlp_win.zip' }
    foreach ($name in $expected.Keys) {
        $path = Join-Path $target $name
        if (-not (Test-Path -LiteralPath $path)) { $missing += $name }
        elseif ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $expected[$name]) { $changed += $name }
    }
    if ($missing.Count -or $changed.Count) {
        throw "this PC's endpoint security removed or changed files of the new yt-dlp: missing [$($missing -join ', ')], changed [$($changed -join ', ')]"
    }
    Remove-Item -Recurse -Force -LiteralPath $dir -ErrorAction SilentlyContinue
    "$($expected.Count) files of yt-dlp_win.zip written here and left alone by endpoint security; nothing ran them"
}

# The DNS servers this PC uses: Windows Sandbox's own DNS proxy (its gateway) does not answer
# here, so the sandbox is pointed at the same resolvers instead (read at run time, never stored).
function Get-HostDnsServers {
    $route = Find-NetRoute -RemoteIPAddress '142.250.0.1' -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceIndex } | Select-Object -First 1
    if (-not $route) { return @() }
    @((Get-DnsClientServerAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses |
        Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
}

# Runs build/fetch-external-deps.ps1 (as release.yml does) and the watched smoke test inside a
# disposable Windows Sandbox: the candidate yt-dlp never runs where this PC's files and git
# credentials are. The sandbox reads a copy of this script and the pin from a read-only folder
# and writes its verdict to another; that verdict is data from where the candidate ran, so it is
# parsed strictly and only "every check passed" is accepted.
function Invoke-InSandbox([string] $Version, [string] $FetchScript, [string] $DepsJson) {
    $wsbCmd = Get-Command wsb.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $wsbCmd) {
        throw 'Windows Sandbox (wsb.exe) is not available here; a new yt-dlp is never run outside it, so nothing is published'
    }
    $wsb = $wsbCmd.Source
    # Not under AppData: the Windows Sandbox app cannot share folders from there ("file not found").
    $share = Join-Path $env:USERPROFILE "YtDlpToolSandbox\run-$($script:RunId)"
    $in = Join-Path $share 'in'
    $out = Join-Path $share 'out'
    New-Item -ItemType Directory -Force -Path $in, $out | Out-Null
    Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $in 'update-ytdlp.ps1')
    Copy-Item -LiteralPath $FetchScript -Destination (Join-Path $in 'fetch-external-deps.ps1')
    Copy-Item -LiteralPath $DepsJson -Destination (Join-Path $in 'external-deps.json')
    $job = @{ Version = $Version; DnsServers = @(Get-HostDnsServers); In = 'C:\YtIn'; Out = 'C:\YtOut' }
    [IO.File]::WriteAllText((Join-Path $in 'job.json'), (ConvertTo-Json $job), $Utf8)

    $esc = { param($s) [Security.SecurityElement]::Escape($s) }
    # Nothing shared but the two folders: no clipboard, printer, microphone, camera or GPU.
    $config = '<Configuration><VGpu>Disable</VGpu><Networking>Enable</Networking>' +
        '<ClipboardRedirection>Disable</ClipboardRedirection><PrinterRedirection>Disable</PrinterRedirection>' +
        '<AudioInput>Disable</AudioInput><VideoInput>Disable</VideoInput><MemoryInMB>4096</MemoryInMB><MappedFolders>' +
        "<MappedFolder><HostFolder>$(& $esc $in)</HostFolder><SandboxFolder>C:\YtIn</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>" +
        "<MappedFolder><HostFolder>$(& $esc $out)</HostFolder><SandboxFolder>C:\YtOut</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>" +
        '</MappedFolders></Configuration>'
    $started = Invoke-Tool $wsb @('start', '--config', $config, '--raw') -TimeoutSec 300 -AllowFailure
    $id = $null
    try { $id = [string](($started.StdOut | ConvertFrom-Json).Id) } catch { }
    if ($started.ExitCode -ne 0 -or $id -notmatch '^[0-9a-fA-F-]{36}$') {
        Remove-Item -Recurse -Force -LiteralPath $share -ErrorAction SilentlyContinue
        throw "Windows Sandbox did not start: $(Get-Tail ($started.StdOut + "`n" + $started.StdErr) 3)"
    }
    Write-Log "  sandbox $id started"
    try {
        # RemoteSigned inside the sandbox only, for the copy of this script; never on this PC.
        $command = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File C:\YtIn\update-ytdlp.ps1 -SandboxJob C:\YtIn\job.json'
        $ran = Invoke-Tool $wsb @('exec', '--id', $id, '-c', $command, '-r', 'System', '--raw') -TimeoutSec 2400 -AllowFailure
        $log = Join-Path $out 'sandbox.log'
        if (Test-Path -LiteralPath $log) {
            foreach ($line in @([IO.File]::ReadAllLines($log, $Utf8) | Select-Object -Last 400)) {
                Write-Log ("  [sandbox] " + ($line -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '?'))
            }
        }
        $verdictFile = Join-Path $out 'result.json'
        if (-not (Test-Path -LiteralPath $verdictFile)) {
            throw "the sandbox left no verdict (wsb exit $($ran.ExitCode): $(Get-Tail ($ran.StdOut + "`n" + $ran.StdErr) 3))"
        }
        $verdict = [IO.File]::ReadAllText($verdictFile, $Utf8) | ConvertFrom-Json
        if ($verdict.ok -isnot [bool] -or -not $verdict.ok) {
            $why = ([string]$verdict.error)
            if ($why.Length -gt 600) { $why = $why.Substring(0, 600) }
            throw "in the sandbox: $why"
        }
        $domains = @($verdict.domains | ForEach-Object { [string]$_ })
        if ($domains.Count -eq 0 -or @($domains | Where-Object { $_ -notmatch $AllowedHosts }).Count -gt 0) {
            throw "the sandbox's verdict does not hold together (domains: $($domains -join ', '))"
        }
        New-Object psobject -Property @{ Smoke = [string]$verdict.smoke; Domains = $domains; Files = [string]$verdict.files }
    }
    finally {
        Invoke-Tool $wsb @('stop', '--id', $id, '--raw') -TimeoutSec 300 -AllowFailure | Out-Null
        Write-Log "  sandbox $id stopped"
        Remove-Item -Recurse -Force -LiteralPath $share -ErrorAction SilentlyContinue
    }
}

# Inside the sandbox: its own DNS proxy does not answer, so use the host's resolvers.
function Set-SandboxDns([string[]] $Servers) {
    $servers = @($Servers | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
    if ($servers.Count -gt 0) {
        foreach ($adapter in @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' })) {
            Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $servers
        }
        Clear-DnsClientCache
    }
    for ($i = 0; $i -lt 30; $i++) {
        try { Resolve-DnsName -Name 'www.youtube.com' -Type A -ErrorAction Stop | Out-Null; return }
        catch { Start-Sleep -Seconds 2 }
    }
    throw 'the sandbox cannot resolve www.youtube.com'
}

# Inside the sandbox, as SYSTEM of a throwaway Windows: everything that runs the candidate.
function Invoke-SandboxJob([string] $JobFile) {
    $job = [IO.File]::ReadAllText($JobFile, $Utf8) | ConvertFrom-Json
    $script:LogFile = Join-Path $job.Out 'sandbox.log'
    $script:Work = 'C:\YtWork'
    $verdict = @{ ok = $false; error = '' }
    try {
        New-Item -ItemType Directory -Force -Path $script:Work | Out-Null
        Write-Log "inside the sandbox as $([Security.Principal.WindowsIdentity]::GetCurrent().Name), checking yt-dlp $($job.Version)"
        Set-SandboxDns @($job.DnsServers)
        # Loaded at the top of the script (see there); fetch-external-deps.ps1 needs it.
        if (-not (Get-Module Microsoft.PowerShell.Archive)) { throw 'the sandbox cannot load Microsoft.PowerShell.Archive (Expand-Archive)' }
        Write-Log 'fetch-external-deps.ps1'
        $deps = Join-Path $script:Work 'deps'
        & (Join-Path $job.In 'fetch-external-deps.ps1') -OutputDir $deps -ManifestPath (Join-Path $job.In 'external-deps.json') *>&1 |
            ForEach-Object { Write-Log "  $_" }
        Write-Log 'smoke test'
        $bin = Join-Path $deps 'bin'
        $before = Get-FileHashes $bin
        $smoke = Invoke-SmokeTest $bin ([string]$job.Version)
        Write-Log "  $smoke"
        foreach ($w in $script:Warnings) { Write-Log "  yt-dlp $w" }
        $intact = Assert-FilesIntact $before $bin
        $domains = @(Assert-NetBehaviour $script:Net $bin)
        if ($domains.Count -eq 0) { throw 'no connection of yt-dlp was seen while it parsed and downloaded: the network check did not work' }
        Write-Log "  connected only to $($domains -join ', '); started nothing but ffmpeg/ffprobe; $intact intact afterwards"
        $verdict = @{ ok = $true; smoke = $smoke; domains = $domains; files = $intact }
    }
    catch {
        Write-Log "FAILED: $($_.Exception.Message)"
        $verdict = @{ ok = $false; error = $_.Exception.Message }
    }
    [IO.File]::WriteAllText((Join-Path $job.Out 'result.json'), (ConvertTo-Json $verdict -Depth 4), $Utf8)
    if ($verdict.ok) { 0 } else { 1 }
}

# Runs the new yt-dlp the way ProcessSandbox does: PATH is its own folder and System32 only,
# so no JavaScript runtime is found, with the arguments YtDlpRunner passes.
function Invoke-SmokeTest([string] $BinDir, [string] $Version) {
    $ytDlp = Join-Path $BinDir 'yt-dlp\yt-dlp.exe'
    $tmp = Join-Path $script:Work 'smoke'
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $system = [Environment]::GetFolderPath('System')
    $sandbox = @{
        Path             = "$(Split-Path $ytDlp);$system;$(Join-Path $env:SystemRoot 'System32')"
        PYTHONPATH       = $null
        PYTHONHOME       = $null
        PYTHONSTARTUP    = $null
        PYTHONIOENCODING = 'utf-8'
        PYTHONUTF8       = '1'
        TEMP             = $tmp
        TMP              = $tmp
        # No shell for the tested yt-dlp: Python asks Windows for its version with
        # `cmd.exe /c "ver"` through ComSpec (seen 2026-12-10 with 2026.12.06), harmless, but a
        # cmd.exe is also what malicious code starts. Pointed nowhere, that lookup quietly
        # fails (yt-dlp works the same), and any cmd.exe that still appears was started on
        # purpose by path, which Assert-NetBehaviour refuses.
        COMSPEC          = (Join-Path $tmp 'no-shell-in-tests\cmd.exe')
    }
    $common = @('--ignore-config', '--no-plugin-dirs', '--force-ipv4')
    $script:Net = New-NetWatch

    $reported = (Invoke-Tool $ytDlp @('--version') -Environment $sandbox -TimeoutSec 300 -WhileRunning $script:WatchNet).StdOut.Trim()
    if ($reported -ne $Version) { throw "yt-dlp --version says '$reported', expected $Version" }

    $small = Get-VideoInfo $ytDlp $sandbox $common $SmallVideo
    $large = Get-VideoInfo $ytDlp $sandbox $common $LargeVideo
    foreach ($info in @($small, $large)) {
        if ($info.Video.Count -eq 0 -or $info.Audio.Count -eq 0) {
            throw "$($info.Id) parsed with $($info.Video.Count) video and $($info.Audio.Count) audio formats"
        }
    }
    if ($large.MaxHeight -lt 1080) { throw "$LargeVideo offers at most $($large.MaxHeight)p (1080p or more expected)" }

    # The app's 影片 download: a video-only format, H.264 first, plus bestaudio, merged by ffmpeg.
    $pick = $small.Video |
        Where-Object { [string](Get-Field $_ 'acodec') -eq 'none' } |
        Sort-Object @{ Expression = { if ([string](Get-Field $_ 'vcodec') -like 'avc1*') { 0 } else { 1 } } },
                    @{ Expression = { [int](Get-Field $_ 'height') } } |
        Select-Object -First 1
    if (-not $pick) { throw "$SmallVideo has no video-only format to download" }
    $id = [string](Get-Field $pick 'format_id')
    $download = @('-f', "$id+bestaudio[ext=m4a]/$id+bestaudio[acodec=aac]/$id+bestaudio",
                  '--merge-output-format', 'mp4', '--ffmpeg-location', $BinDir, '--no-playlist',
                  '--output', (Join-Path $tmp 'smoke.%(ext)s')) + $common +
                @('--concurrent-fragments', '8', '--continue', '--throttled-rate', '200K',
                  '--', "https://www.youtube.com/watch?v=$SmallVideo")
    $d = Invoke-Tool $ytDlp $download -Environment $sandbox -TimeoutSec 600 -WhileRunning $script:WatchNet -AllowFailure
    Update-DnsNames $script:Net
    Add-Warnings $d.StdErr
    if ($d.ExitCode -ne 0) { throw "downloading $SmallVideo failed: $(Get-Tail $d.StdErr 4)" }
    $file = Join-Path $tmp 'smoke.mp4'
    if (-not (Test-Path $file)) { throw "the download left no smoke.mp4" }
    $probe = (Invoke-Tool (Join-Path $BinDir 'ffprobe.exe') @('-v', 'error', '-show_entries', 'stream=codec_type:format=duration', '-of', 'json', $file) -TimeoutSec 120).StdOut | ConvertFrom-Json
    $types = @($probe.streams | ForEach-Object { $_.codec_type })
    $seconds = [double]::Parse([string]$probe.format.duration, [Globalization.CultureInfo]::InvariantCulture)
    if ($types -notcontains 'video' -or $types -notcontains 'audio' -or $seconds -lt 15 -or $seconds -gt 25) {
        throw "smoke.mp4 has streams [$($types -join ', ')] and lasts $seconds s"
    }
    "$SmallVideo and $LargeVideo parsed (up to $($large.MaxHeight)p); format $id + audio downloaded and merged to mp4 ($([math]::Round($seconds)) s, video and audio)"
}

# ── the run ────────────────────────────────────────────────────────────────────────

function Invoke-WeeklyUpdate {
    $git = (Get-Command git.exe).Source
    $dotnet = (Get-Command dotnet.exe).Source
    # Fail instead of waiting for a sign-in window nobody will see.
    $gitEnv = @{ GIT_TERMINAL_PROMPT = '0'; GCM_INTERACTIVE = 'never' }

    $origin = (Invoke-Tool $git @('remote', 'get-url', 'origin')).StdOut.Trim()
    if ($origin -notmatch 'github\.com[/:](?<owner>[^/]+)/(?<repo>[^/]+?)(\.git)?$') { throw "origin is not a GitHub repository: $origin" }
    $owner = $Matches['owner']
    $repo = $Matches['repo']

    Write-Log "fetching origin"
    Invoke-Tool $git @('fetch', '--quiet', '--prune', '--tags', '--force', 'origin') -Environment $gitEnv -TimeoutSec 600 | Out-Null

    # A new release must not go out over one that never did.
    $tags = @(((Invoke-Tool $git @('tag', '--list', 'v*')).StdOut -split "`r?`n") | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' })
    $lastTag = $tags | Sort-Object { [version]$_.Substring(1) } | Select-Object -Last 1
    if (-not (Get-Release $owner $repo $lastTag)) {
        $run = Find-ReleaseRun $owner $repo $lastTag
        if ($run -and $run.status -ne 'completed') {
            Write-Log "$lastTag is still being released; nothing to do this time"
            Save-State @{ outcome = 'waiting'; detail = "$lastTag is still being released" }
            return
        }
        $how = if ($run) { "its release run ended '$($run.conclusion)': $($run.html_url)" } else { 'no release run found' }
        throw "$lastTag has no GitHub release ($how). Sort that release out first."
    }

    $pinnedText = (Invoke-Tool $git @('show', "origin/${Branch}:build/external-deps.json")).StdOut
    $pinned = ($pinnedText | ConvertFrom-Json).'yt-dlp'
    Write-Log "pinned yt-dlp $($pinned.version); last release $lastTag"

    # Ten is plenty at a weekly pace, and keeps the answer small for Windows PowerShell's JSON.
    # What the API says ends up in a public commit, a tag and a download: only yt-dlp's own
    # tag shape (2026.12.06, or 2026.12.06.1 for a hotfix) is taken.
    $all = Invoke-GitHubApi "repos/$Upstream/releases?per_page=10"
    $stable = @($all | Where-Object { -not $_.draft -and -not $_.prerelease -and $_.tag_name -match '^\d{4}\.\d{2}\.\d{2}(\.\d+)?$' } |
        Sort-Object { Get-AgeHours $_.published_at })
    if ($stable.Count -eq 0) { throw "no stable yt-dlp release listed" }

    # A known vulnerability in what users have now shortens the wait for its fix.
    $pinnedAdvisories = @(Get-KnownAdvisories ([string]$pinned.version))
    $window = $VettingHours
    if ($pinnedAdvisories.Count -gt 0) {
        Write-Log "the shipped yt-dlp $($pinned.version) has known vulnerabilities: $($pinnedAdvisories -join ', ')"
        $window = [Math]::Min($window, 24)
    }

    if ($CheckVersion) {
        $candidate = $stable | Where-Object { $_.tag_name -eq $CheckVersion } | Select-Object -First 1
        if (-not $candidate) { $candidate = Invoke-GitHubApi "repos/$Upstream/releases/tags/$CheckVersion" }
    }
    else {
        # Vetting: a release qualifies once it has been out $window hours without yt-dlp
        # replacing it. One pulled or hot-fixed in its first days never does.
        $candidate = $null
        for ($i = 0; $i -lt $stable.Count; $i++) {
            $r = $stable[$i]
            if ((Get-AgeHours $r.published_at) -lt $window) { continue }
            if ($i -gt 0 -and (([DateTimeOffset]($stable[$i - 1].published_at)) - ([DateTimeOffset]($r.published_at))).TotalHours -lt $window) { continue }
            $candidate = $r
            break
        }
        if (-not $candidate -or [version]$candidate.tag_name -le [version]$pinned.version) {
            $detail = "yt-dlp $($pinned.version) is current"
            $newest = $stable[0]
            if ([version]$newest.tag_name -gt [version]$pinned.version) {
                $detail += "; $($newest.tag_name) ($([int](Get-AgeHours $newest.published_at)) h old) is not vetted yet ($window h without being replaced)"
            }
            if ($pinnedAdvisories.Count -gt 0) {
                throw "the shipped yt-dlp $($pinned.version) has known vulnerabilities ($($pinnedAdvisories -join ', ')) and no vetted newer release exists yet; $detail"
            }
            Write-Log $detail
            Save-State @{ outcome = 'up-to-date'; ytdlp = $pinned.version; detail = $detail }
            return
        }
    }
    $new = [string]$candidate.tag_name
    $published = ([DateTimeOffset]$candidate.published_at).ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Log "yt-dlp $new (published $published, $([int](Get-AgeHours $candidate.published_at)) h ago) against the shipped $($pinned.version)"

    if (-not $CheckVersion) {
        # This job ships a new yt-dlp and nothing else. Anything else changed on the branch
        # since the last release (app code, tests, workflows, other build files) is released by
        # hand, once the maintainer decides it is ready; only the files below never reach users.
        $notShipped = '^(\.local-docs/|docs/|README\.md$|build/update-ytdlp\.ps1$|build/ytdlp-update-notes\.zh-TW\.txt$|build/yt-dlp-signing-key\.asc$)'
        $changed = @(((Invoke-Tool $git @('diff', '--name-only', $lastTag, "origin/$Branch")).StdOut -split "`r?`n") | Where-Object { $_ })
        $pending = @($changed | Where-Object { $_ -notmatch $notShipped })
        if ($pending.Count -gt 0) {
            throw "the branch has changes not released since ${lastTag} ($($pending -join ', ')): release them by hand first; this job only ships a new yt-dlp"
        }
    }

    # 1. No published vulnerability in the candidate.
    $advisories = @(Get-KnownAdvisories $new)
    if ($advisories.Count -gt 0) { throw "yt-dlp $new has known vulnerabilities: $($advisories -join ', ')" }
    Write-Log "no known vulnerabilities in yt-dlp $new (GitHub advisory database)"

    # 2. Signed checksums, and the same file GitHub says it holds.
    $assets = @($candidate.assets)
    $zipAsset = $assets | Where-Object { $_.name -eq 'yt-dlp_win.zip' } | Select-Object -First 1
    $sumsAsset = $assets | Where-Object { $_.name -eq 'SHA2-256SUMS' } | Select-Object -First 1
    $sigAsset = $assets | Where-Object { $_.name -eq 'SHA2-256SUMS.sig' } | Select-Object -First 1
    if (-not ($zipAsset -and $sumsAsset -and $sigAsset)) { throw "yt-dlp $new lacks yt-dlp_win.zip, SHA2-256SUMS or SHA2-256SUMS.sig" }
    # Downloads only from yt-dlp's own release page; the zip's address goes into the pin.
    $base = "https://github.com/$Upstream/releases/download/$new/"
    foreach ($a in @($zipAsset, $sumsAsset, $sigAsset)) {
        if ([string]$a.browser_download_url -cne $base + $a.name) { throw "unexpected download address for $($a.name): $($a.browser_download_url)" }
    }
    $sums = Join-Path $script:Work 'SHA2-256SUMS'
    Save-File $sumsAsset.browser_download_url $sums
    Save-File $sigAsset.browser_download_url "$sums.sig"
    Assert-YtDlpSignature $sums "$sums.sig"
    $sha = $null
    foreach ($line in [IO.File]::ReadAllLines($sums)) {
        if ($line -match '^([0-9a-f]{64})\s+\*?yt-dlp_win\.zip$') { $sha = $Matches[1] }
    }
    if (-not $sha) { throw "SHA2-256SUMS of $new has no yt-dlp_win.zip line" }
    $digest = $zipAsset.PSObject.Properties['digest']
    if ($digest -and $digest.Value -and $digest.Value -ne "sha256:$sha") {
        throw "yt-dlp_win.zip: signed sums say $sha, GitHub says $($digest.Value)"
    }
    Write-Log "signature OK (key $SigningKeyFingerprint); yt-dlp_win.zip sha256 $sha"

    # Work on a fresh copy of the release branch, never on the working copy.
    $wt = Join-Path $script:Work 'repo'
    Invoke-Tool $git @('worktree', 'add', '--detach', $wt, "origin/$Branch") -TimeoutSec 600 | Out-Null
    $script:Worktree = $wt
    $depsPath = Join-Path $wt 'build\external-deps.json'
    $text = [IO.File]::ReadAllText($depsPath, $Utf8)
    $url = [string]$zipAsset.browser_download_url
    foreach ($pair in @(
            @(('"version": "{0}"' -f $pinned.version), ('"version": "{0}"' -f $new)),
            @([string]$pinned.url, $url),
            @([string]$pinned.sha256, $sha))) {
        $count = ([regex]::Matches($text, [regex]::Escape($pair[0]))).Count
        if ($count -ne 1) { throw "external-deps.json: expected '$($pair[0])' once, found it $count times" }
        $text = $text.Replace($pair[0], $pair[1])
    }
    [IO.File]::WriteAllText($depsPath, $text, $Utf8)
    $written = ($text | ConvertFrom-Json).'yt-dlp'
    if ($written.version -ne $new -or $written.url -ne $url -or $written.sha256 -ne $sha) { throw "external-deps.json did not take the new values" }

    # 3. This PC's endpoint security looks at the new yt-dlp; nothing here runs it.
    Write-Log "endpoint security on this PC (the files are written, never run)"
    $scanned = Assert-HostScan $url $sha
    Write-Log "  $scanned"

    # 4. Everything that runs the new yt-dlp happens in a disposable Windows Sandbox, away from
    #    this PC's files and git credentials: fetch-external-deps.ps1 as release.yml runs it,
    #    then the smoke test, watched (connections, programs started, files intact).
    Write-Log "Windows Sandbox: fetch-external-deps.ps1 and the watched smoke test"
    $box = Invoke-InSandbox $new (Join-Path $wt 'build\fetch-external-deps.ps1') $depsPath
    $smoke = $box.Smoke
    $domains = @($box.Domains)
    $intact = $box.Files
    Write-Log "  sandbox verdict: passed; connected only to $($domains -join ', ')"

    # 5. The test suite.
    Write-Log "dotnet test -c Release"
    $t = Invoke-Tool $dotnet @('test', '-c', 'Release', '--nologo', '--disable-build-servers') -WorkingDirectory $wt `
        -Environment @{ DOTNET_CLI_UI_LANGUAGE = 'en'; DOTNET_NOLOGO = '1'; DOTNET_CLI_TELEMETRY_OPTOUT = '1' } -TimeoutSec 2400 -AllowFailure
    [IO.File]::WriteAllText(($script:LogFile -replace '\.log$', '-tests.log'), $t.StdOut + "`r`n" + $t.StdErr, $Utf8)
    # One summary line per test project; English if DOTNET_CLI_UI_LANGUAGE took, else zh-TW.
    $summary = @(($t.StdOut -split "`r?`n") | Where-Object { $_ -match '(Passed|Failed|已通過|失敗)!\s+-' } | ForEach-Object { $_.Trim() })
    foreach ($s in $summary) { Write-Log "  $s" }
    if ($t.ExitCode -ne 0 -or $summary.Count -eq 0) { throw "tests failed (exit $($t.ExitCode)): $(Get-Tail $t.StdOut 6)" }
    $passed = 0
    foreach ($s in $summary) { if ($s -match '(Passed|通過):\s+(\d+)') { $passed += [int]$Matches[2] } }

    if ($CheckVersion) {
        Write-Log "yt-dlp $new passed every check; nothing is committed or pushed (-CheckVersion)"
        Save-State @{ outcome = 'checked'; ytdlp = $new; detail = "$smoke; connected only to $($domains -join ', ')" }
        Show-Notification "yt-dlp $new 檢查通過" "簽章、漏洞、防毒、連線、實測與測試都通過了（只檢查，沒有發布）。"
        return
    }

    # Only the pin may change.
    Invoke-Tool $git @('add', '--', 'build/external-deps.json') -WorkingDirectory $wt | Out-Null
    $staged = @(((Invoke-Tool $git @('diff', '--cached', '--name-only') -WorkingDirectory $wt).StdOut -split "`r?`n") | Where-Object { $_ })
    if ($staged.Count -ne 1 -or $staged[0] -ne 'build/external-deps.json') { throw "unexpected changes staged: $($staged -join ', ')" }

    $last = [version]$lastTag.Substring(1)
    $appVersion = '{0}.{1}.{2}' -f $last.Major, $last.Minor, ($last.Build + 1)
    $tag = "v$appVersion"
    if ($tags -contains $tag) { throw "$tag already exists" }
    $script:Tag = $tag

    $message = @(
        "chore(deps): yt-dlp $new",
        '',
        "Weekly yt-dlp update by build/update-ytdlp.ps1: $($pinned.version) -> $new",
        "(published $published).",
        '',
        'Checked before this commit:',
        "- SHA2-256SUMS signed by yt-dlp's release key $SigningKeyFingerprint;",
        "  yt-dlp_win.zip $sha matches it and GitHub's digest.",
        "- No published vulnerability (GitHub advisory database, pip yt-dlp@$new).",
        $(if ($window -gt 0) { "- Out $([int](Get-AgeHours $candidate.published_at)) h; not replaced by yt-dlp within $window h." }
          else { '- Taken without the vetting wait (-VettingHours 0).' }),
        "- This PC's endpoint security: $scanned.",
        '- In a disposable Windows Sandbox (the candidate never ran on this PC):',
        '  fetch-external-deps.ps1 (download, SHA-256, yt-dlp --version), then a',
        "  smoke test with the app's arguments and no JavaScript runtime:",
        "  $smoke.",
        "  It connected only to $($domains -join ', '), started nothing but",
        "  ffmpeg/ffprobe, and its $intact were intact afterwards.",
        "- dotnet test -c Release: $passed passed.",
        '',
        'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>'
    ) -join "`n"
    # What the users' release notes say was checked.
    $checks = @('- 是 yt-dlp 官方發布的檔案（已核對官方的數位簽章）。', '- 沒有已公開的資安漏洞（GitHub 資安通報資料庫）。')
    if ($window -gt 0) { $checks += "- 已發布滿 $(Format-Window $window)，期間沒有被 yt-dlp 官方撤換。" }
    $checks += '- 防毒軟體掃描過，沒有攔截。'
    $checks += '- 在隔離的 Windows 沙箱裡實際解析網址與下載影片都正常，測試期間連線只到 YouTube 與 Google。'
    $template = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ytdlp-update-notes.zh-TW.txt'), $Utf8)
    $notes = $template.Replace('{APP_VERSION}', $appVersion).Replace('{NEW_YTDLP}', $new)
    $notes = $notes.Replace('{OLD_YTDLP}', [string]$pinned.version).Replace('{CHECKS}', ($checks -join "`n"))
    $messageFile = Join-Path $script:Work 'commit.txt'
    $notesFile = Join-Path $script:Work 'tag.txt'
    [IO.File]::WriteAllText($messageFile, $message + "`n", $Utf8)
    [IO.File]::WriteAllText($notesFile, $notes, $Utf8)

    if ($DryRun) {
        Write-Log "dry run: would commit and push $tag"
        Write-Log ("diff:`r`n" + (Invoke-Tool $git @('diff', '--cached') -WorkingDirectory $wt).StdOut)
        Write-Log "commit message:`r`n$message"
        Write-Log "tag message:`r`n$notes"
        Save-State @{ outcome = 'dry-run'; ytdlp = $new; previous = [string]$pinned.version; tag = $tag; detail = $smoke }
        return
    }

    Invoke-Tool $git @('commit', '--quiet', '-F', $messageFile) -WorkingDirectory $wt | Out-Null
    Invoke-Tool $git @('tag', '-a', $tag, '-F', $notesFile) -WorkingDirectory $wt | Out-Null
    $script:LocalTag = $tag
    Write-Log "pushing $tag"
    Invoke-Tool $git @('push', '--atomic', 'origin', "HEAD:refs/heads/$Branch", "refs/tags/$tag") -WorkingDirectory $wt `
        -Environment $gitEnv -TimeoutSec 900 | Out-Null
    $script:Pushed = $true

    # Watch release.yml and check what it published.
    Write-Log "waiting for the release run"
    $deadline = (Get-Date).AddMinutes(45)
    $run = $null
    while ($true) {
        Start-Sleep -Seconds 60
        try { $run = Find-ReleaseRun $owner $repo $tag } catch { Write-Log "  (GitHub API: $($_.Exception.Message))" }
        if ($run -and $run.status -eq 'completed') { break }
        if ((Get-Date) -gt $deadline) { throw "the release run for $tag did not finish within 45 minutes" }
    }
    if ($run.conclusion -ne 'success') { throw "the release run for $tag ended '$($run.conclusion)': $($run.html_url)" }
    $release = $null
    for ($i = 0; $i -lt 10; $i++) {
        $release = Get-Release $owner $repo $tag
        if ($release) {
            $published = @($release.assets)
            if ($published.Count -ge 11 -and @($published | Where-Object { $_.state -ne 'uploaded' }).Count -eq 0) { break }
        }
        Start-Sleep -Seconds 30
    }
    $manifestAsset = @($release.assets) | Where-Object { $_.name -eq 'manifest.json' } | Select-Object -First 1
    if (-not $manifestAsset) { throw "release $tag has no manifest.json" }
    $manifestFile = Join-Path $script:Work 'manifest.json'
    Save-File $manifestAsset.browser_download_url $manifestFile
    $manifest = [IO.File]::ReadAllText($manifestFile, $Utf8) | ConvertFrom-Json
    if ($manifest.appVersion -ne $appVersion -or $manifest.ytDlpVersion -ne $new) {
        throw "release $tag's manifest says app $($manifest.appVersion), yt-dlp $($manifest.ytDlpVersion)"
    }
    $latest = $null
    for ($i = 0; $i -lt 10; $i++) {
        $latest = (Invoke-GitHubApi "repos/$owner/$repo/releases/latest").tag_name
        if ($latest -eq $tag) { break }
        Start-Sleep -Seconds 30
    }
    if ($latest -ne $tag) { throw "GitHub's latest release is $latest, not ${tag}: the app will not offer it" }

    Write-Log "released $tag with yt-dlp ${new}: $($release.html_url)"
    Save-State @{ outcome = 'released'; tag = $tag; ytdlp = $new; previous = [string]$pinned.version; release = $release.html_url }
    Show-Notification "YtDlpTool $tag 已發布" "yt-dlp 已更新到 $new（原本 $($pinned.version)），簽章、實測與測試都通過了。"
}

function Register-WeeklyTask {
    # No -ExecutionPolicy Bypass and no hidden window: a hidden PowerShell that bypasses the
    # policy is what endpoint security looks for in malware. The task runs minimized, in view,
    # under the policy as it stands, which therefore has to allow local scripts.
    $policy = 'Restricted'   # Windows' default when no scope sets one
    foreach ($scope in 'MachinePolicy', 'UserPolicy', 'CurrentUser', 'LocalMachine') {
        $p = [string](Get-ExecutionPolicy -Scope $scope)
        if ($p -ne 'Undefined') { $policy = $p; break }
    }
    if ($policy -notin @('RemoteSigned', 'Unrestricted', 'Bypass')) {
        throw "The PowerShell execution policy here is $policy, which would stop the task. Allowing local scripts for your account (Set-ExecutionPolicy -Scope CurrentUser RemoteSigned) is a decision for you or whoever manages this PC."
    }
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $powershell -WorkingDirectory $RepoRoot `
        -Argument "-NoProfile -NonInteractive -WindowStyle Minimized -File `"$PSCommandPath`""
    $time = [datetime]::ParseExact($At.PadLeft(5, '0'), 'HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Day -At $time
    # StartWhenAvailable: a run missed while the PC was off happens at the next chance.
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    # Interactive: as the signed-in user, whose git credentials push the release.
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force `
        -Description '每週檢查 yt-dlp 新版；通過簽章、實測與測試後發布新的 YtDlpTool（build\update-ytdlp.ps1）。' | Out-Null
    $next = (Get-ScheduledTask -TaskName $TaskName | Get-ScheduledTaskInfo).NextRunTime
    Write-Host "Registered '$TaskName': every $Day at $At, next run $next."
}

# ── entry ──────────────────────────────────────────────────────────────────────────

if ($PSCmdlet.ParameterSetName -eq 'Sandbox') { exit (Invoke-SandboxJob $SandboxJob) }
if ($PSCmdlet.ParameterSetName -eq 'Register') { Register-WeeklyTask; return }
if ($PSCmdlet.ParameterSetName -eq 'Unregister') {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed '$TaskName'."
    return
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$runId = $script:RunId
$script:LogFile = Join-Path $LogDir "update-ytdlp-$runId.log"
Get-ChildItem $LogDir -Filter 'update-ytdlp-*.log' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 40 |
    Remove-Item -Force -ErrorAction SilentlyContinue

$mutex = New-Object System.Threading.Mutex($false, 'Local\YtDlpTool-update-ytdlp')
$owned = $false
try { $owned = $mutex.WaitOne(0) }
catch {
    # Windows PowerShell wraps it: a run that died holding the mutex left it to us.
    if ($_.Exception -is [System.Threading.AbandonedMutexException] -or
        $_.Exception.InnerException -is [System.Threading.AbandonedMutexException]) { $owned = $true }
    else { throw }
}
if (-not $owned) { Write-Log 'another run is in progress'; exit 0 }

$exitCode = 0
# Not %TEMP%: that is an 8.3 short path here, and a build in it is asking for trouble.
$script:Work = Join-Path $StateDir "work-$runId"
New-Item -ItemType Directory -Force -Path $script:Work | Out-Null
try {
    Write-Log ("update-ytdlp $(if ($DryRun) { '(dry run) ' })$(if ($CheckVersion) { "(check of $CheckVersion only) " })" +
        "from $RepoRoot, branch $Branch, vetting $VettingHours h")
    Invoke-WeeklyUpdate
}
catch {
    $exitCode = 1
    $reason = $_.Exception.Message
    Write-Log "FAILED: $reason"
    Write-Log "$($_.InvocationInfo.PositionMessage)"
    if ($script:Pushed) {
        Save-State @{ outcome = 'release-failed'; tag = $script:Tag; detail = $reason }
        Show-Notification "YtDlpTool $($script:Tag) 已推送，但發布沒有完成" "$reason 紀錄：$($script:LogFile)"
    }
    else {
        if ($script:LocalTag) {
            Invoke-Tool (Get-Command git.exe).Source @('tag', '-d', $script:LocalTag) -AllowFailure | Out-Null
        }
        Save-State @{ outcome = 'failed'; detail = $reason }
        Show-Notification 'yt-dlp 每週更新沒有發布' "$reason 紀錄：$($script:LogFile)"
    }
}
finally {
    if ($script:Worktree) {
        Invoke-Tool (Get-Command git.exe).Source @('worktree', 'remove', '--force', $script:Worktree) -AllowFailure -TimeoutSec 300 | Out-Null
    }
    Remove-Item -Recurse -Force -Path $script:Work -ErrorAction SilentlyContinue
    if ($script:Worktree) { Invoke-Tool (Get-Command git.exe).Source @('worktree', 'prune') -AllowFailure | Out-Null }
    Write-Log "done (exit $exitCode)"
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
