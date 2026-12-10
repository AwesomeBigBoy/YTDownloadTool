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

      1. the newest stable yt-dlp release that is at least -MinAgeHours old (a hotfix for a
         broken release usually follows within a day or two) and newer than the pinned one;
      2. its SHA2-256SUMS is signed by yt-dlp's release key (build/yt-dlp-signing-key.asc,
         fingerprint pinned below) and its yt-dlp_win.zip line equals GitHub's own digest;
      3. build/fetch-external-deps.ps1 runs as release.yml runs it (download, SHA-256,
         `yt-dlp --version` equal to the pin);
      4. a smoke test runs that yt-dlp the way the app does (its arguments, a PATH without a
         JavaScript runtime): two videos parse with video and audio formats, one of them up to
         1080p or more, and a short video downloads and merges into an mp4 with both streams;
      5. dotnet test -c Release passes.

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
    powershell -NoProfile -File build\update-ytdlp.ps1 -RegisterTask
    Runs this script every Monday at 12:00 as the current user (Task Scheduler).
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'Run')]
    [switch] $DryRun,

    # A younger release may still get a quick hotfix; a later run takes it.
    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(0, 720)]
    [int] $MinAgeHours = 24,

    [Parameter(ParameterSetName = 'Run')]
    [string] $Branch = 'feat/initial-implementation',

    [Parameter(ParameterSetName = 'Register', Mandatory = $true)]
    [switch] $RegisterTask,

    [Parameter(ParameterSetName = 'Register')]
    [System.DayOfWeek] $Day = [System.DayOfWeek]::Monday,

    [Parameter(ParameterSetName = 'Register')]
    [ValidatePattern('^\d{1,2}:\d{2}$')]
    [string] $At = '12:00',

    [Parameter(ParameterSetName = 'Unregister', Mandatory = $true)]
    [switch] $UnregisterTask
)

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
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            Start-Process -FilePath 'taskkill.exe' -ArgumentList '/T', '/F', '/PID', $p.Id -NoNewWindow -Wait
            throw "$name did not finish within $TimeoutSec s ($($psi.Arguments))"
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
        -Environment $Sandbox -TimeoutSec 300 -AllowFailure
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
    }
    $common = @('--ignore-config', '--no-plugin-dirs', '--force-ipv4')

    $reported = (Invoke-Tool $ytDlp @('--version') -Environment $sandbox -TimeoutSec 300).StdOut.Trim()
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
    $d = Invoke-Tool $ytDlp $download -Environment $sandbox -TimeoutSec 600 -AllowFailure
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
    $newest = $stable[0]
    $candidate = $stable | Where-Object { (Get-AgeHours $_.published_at) -ge $MinAgeHours } | Select-Object -First 1
    if (-not $candidate -or [version]$candidate.tag_name -le [version]$pinned.version) {
        $detail = "yt-dlp $($pinned.version) is current"
        if ([version]$newest.tag_name -gt [version]$pinned.version) {
            $detail += "; $($newest.tag_name) is only $([int](Get-AgeHours $newest.published_at)) h old and is left for a later run"
        }
        Write-Log $detail
        Save-State @{ outcome = 'up-to-date'; ytdlp = $pinned.version; detail = $detail }
        return
    }
    $new = $candidate.tag_name
    $published = ([DateTimeOffset]$candidate.published_at).ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Log "yt-dlp $new (published $published, $([int](Get-AgeHours $candidate.published_at)) h ago) replaces $($pinned.version)"

    # This job ships a new yt-dlp and nothing else. Anything else changed on the branch since
    # the last release (app code, tests, workflows, other build files) is released by hand,
    # after the maintainer decides it is ready; only the files below never reach users.
    $notShipped = '^(\.local-docs/|docs/|README\.md$|build/update-ytdlp\.ps1$|build/ytdlp-update-notes\.zh-TW\.txt$|build/yt-dlp-signing-key\.asc$)'
    $changed = @(((Invoke-Tool $git @('diff', '--name-only', $lastTag, "origin/$Branch")).StdOut -split "`r?`n") | Where-Object { $_ })
    $pending = @($changed | Where-Object { $_ -notmatch $notShipped })
    if ($pending.Count -gt 0) {
        throw "the branch has changes not released since ${lastTag} ($($pending -join ', ')): release them by hand first; this job only ships a new yt-dlp"
    }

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

    # 3. Exactly what release.yml runs.
    Write-Log "fetch-external-deps.ps1"
    $deps = Join-Path $script:Work 'deps'
    & (Join-Path $wt 'build\fetch-external-deps.ps1') -OutputDir $deps -ManifestPath $depsPath *>&1 |
        ForEach-Object { Write-Log "  $_" }

    # 4. The new yt-dlp as the app runs it.
    Write-Log "smoke test"
    $smoke = Invoke-SmokeTest (Join-Path $deps 'bin') $new
    Write-Log "  $smoke"
    foreach ($w in $script:Warnings) { Write-Log "  yt-dlp $w" }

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
        '- fetch-external-deps.ps1: download, SHA-256 and yt-dlp --version.',
        "- Smoke test with the app's arguments and no JavaScript runtime:",
        "  $smoke.",
        "- dotnet test -c Release: $passed passed.",
        '',
        'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>'
    ) -join "`n"
    $template = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ytdlp-update-notes.zh-TW.txt'), $Utf8)
    $notes = $template.Replace('{APP_VERSION}', $appVersion).Replace('{NEW_YTDLP}', $new).Replace('{OLD_YTDLP}', [string]$pinned.version)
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

if ($PSCmdlet.ParameterSetName -eq 'Register') { Register-WeeklyTask; return }
if ($PSCmdlet.ParameterSetName -eq 'Unregister') {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed '$TaskName'."
    return
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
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
    Write-Log "update-ytdlp $(if ($DryRun) { '(dry run) ' })from $RepoRoot, branch $Branch, min age $MinAgeHours h"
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
