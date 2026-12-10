# Build and release

## Local build (development)

Prerequisites:
- .NET 8 SDK (pinned via `global.json`, currently `8.0.x`)
- Windows. The app is Windows-only because WPF is Windows-only.

```pwsh
dotnet restore
dotnet build YtDlpTool.sln -c Release
dotnet test  -c Release
```

Run the app locally:

```pwsh
dotnet run --project src/YtDlpTool -c Release
```

This does NOT bundle yt-dlp / ffmpeg. For a local run, let the release script
fetch exactly what CI ships (yt-dlp onedir + ffmpeg + ffprobe, SHA-256 verified)
into the build output — it creates `bin\` underneath the folder you give it:

```pwsh
./build/fetch-external-deps.ps1 -OutputDir src/YtDlpTool/bin/Release/net8.0-windows10.0.19041.0/win-x64
```

## Single-file portable publish (manual, what users get)

```pwsh
dotnet publish src/YtDlpTool/YtDlpTool.csproj -c Release -r win-x64
```

Settings come from `YtDlpTool.csproj`:
- `<PublishSingleFile>true</PublishSingleFile>`
- `<SelfContained>true</SelfContained>`
- `<RuntimeIdentifier>win-x64</RuntimeIdentifier>`
- `<EnableCompressionInSingleFile>true</EnableCompressionInSingleFile>`
- `<PublishTrimmed>false</PublishTrimmed>` — WPF can't be trimmed

Output: `src/YtDlpTool/bin/Release/net8.0/win-x64/publish/YtDlpTool.exe`
(~70 MB compressed).

## Release pipeline (the only path users see new versions)

Trigger: `git push origin v<X.Y.Z>` (an annotated tag matching `v*`).

The workflow `.github/workflows/release.yml` runs on `windows-2022`:

1. **Checkout + Setup .NET 8** (pinned via global.json)
2. **Compute version from tag** — strips the `v` prefix, exports as
   `steps.ver.outputs.version`. Reads `build/external-deps.json` for the
   pinned yt-dlp + ffmpeg versions.
3. **Patch csproj** — injects `<Version>X.Y.Z</Version>` into the WPF csproj
   so the assembly metadata matches the tag.
4. **Restore / Test / Publish** — standard. Test failure aborts the release.
5. **Fetch external deps** — `build/fetch-external-deps.ps1` downloads
   upstream's **official** `yt-dlp_win.zip` (onedir build) and ffmpeg from
   GyanD/codexffmpeg, each pinned by version + SHA-256. yt-dlp is expanded to
   `bin/yt-dlp/` and the untouched zip is also kept as `bin/yt-dlp-pkg.zip` (the
   updater asset). The script fails if `yt-dlp --version` differs from the pin.
   No Python or PyInstaller is involved any more — v1.3.0–v1.4.0 compiled a
   patched yt-dlp here, and endpoint security blocked it (design commitment #13).
6. **Assemble portable folder** — combines published .exe + bin/yt-dlp/
   + bin/ffmpeg.exe + bin/ffprobe.exe.
7. **Build manifest** — `build/build-manifest.ps1` writes `manifest.json`
   listing each file with its SHA-256.
8. **Install cosign**, **Sigstore-sign** the manifest and each of the three
   .exe files. Produces `.sigstore` bundle per file.
9. **Zip + GitHub Release** — idempotent: if a release for this tag exists
   (e.g., a partial previous attempt), `gh release upload --clobber`
   refreshes assets in place; otherwise creates the release first.

### Pinned external deps

`build/external-deps.json`:

```json
{
  "yt-dlp":  { "version": "2026.10.26", "url": ".../2026.10.26/yt-dlp_win.zip", "sha256": "..." },
  "ffmpeg":  { "version": "8.1.1-essentials_build", "url": "...", "sha256": "..." }
}
```

The SHA-256 is verified by `fetch-external-deps.ps1` after download. If the
upstream changes hashes (e.g., re-published a release), the workflow fails
loudly rather than silently shipping a different binary.

**Bumping yt-dlp** is a two-field edit: set `version`/`url` to the new tag and
copy the `yt-dlp_win.zip` line from that release's `SHA2-256SUMS` into `sha256`.
Nothing else changes — the zip is shipped as-is (design commitment #13). Since
v1.5.3 the weekly job below does this; do it by hand only when it cannot.

### Weekly yt-dlp update (automated, since v1.5.3)

YouTube changes often and yt-dlp follows: from 2024-12 to 2026-12 a stable
release came every 12 days (median), and a yt-dlp a few weeks old starts failing
to parse or download. Old ones are also a security risk: GitHub's advisory database
lists 12 yt-dlp advisories, 7 of them high-severity in 2026 alone (every version
before 2026.06.09 has three). Users only get a new yt-dlp through a YtDlpTool
release, so `build/update-ytdlp.ps1` cuts one. A Windows Task Scheduler task on the
maintainer's PC runs it **every Tuesday at 12:00 (Taipei)**, as the signed-in user
(their git credentials push; a run missed while the PC was off happens at the next
chance).

**Users only ever update from this repository, after the checks.** The app's one
update source is `api.github.com/repos/AwesomeBigBoy/YTDownloadTool` (AppHost), and
it takes a file only with a Sigstore signature from this repo's release.yml on a
`v*` tag (ExpectedSanRegex). yt-dlp never updates itself: the app never passes
`-U`, yt-dlp's default is `--no-update` ("Do not check for updates (default)"), and
`--ignore-config` keeps a config file from changing that. release.yml downloads
yt-dlp from yt-dlp's release page again, but only with the SHA-256 this job
approved, so users get the very bytes that were checked.

Why Tuesday 12:00, with 72 h vetting: yt-dlp publishes mostly 06:00–09:00 Taipei,
Tue–Thu or at the weekend. A release qualifies once it has been out 72 h without
yt-dlp replacing it (see step 1), so one pulled or hot-fixed in its first days,
broken or caught being malicious, never ships. Replayed over the 43 releases of
those two years, a Tuesday-noon run with that rule took 36 of them, a median 6.1
days after publication (at most 9.3), and by construction never one replaced
within 3 days. Monday took 34 (median 6.2, max 9.7); a plain 24 h minimum age
without the "not replaced" condition is faster (Monday: median 4.3 days) but falls
back to releases that were hot-fixed. A release goes out early in the week, while
the maintainer is around if something is off, and users get it at their next launch.

What one run does, stopping (and notifying) at the first failure:

1. Takes the newest stable yt-dlp release that has been out 72 h (`-VettingHours`)
   without a newer release appearing in that time, if it is newer than the pin;
   otherwise logs "up to date" and stops. If the shipped yt-dlp has a published
   vulnerability, the wait drops to 24 h, and the run fails loudly (notification)
   while no vetted fix exists.
2. Checks GitHub's advisory database (`/advisories?ecosystem=pip&affects=yt-dlp@<v>`)
   lists no vulnerability for it.
3. Checks `SHA2-256SUMS` is signed by yt-dlp's release key
   (`build/yt-dlp-signing-key.asc`, fingerprint pinned in the script; the same key
   at every tag 2024.12.06–2026.12.06) and that its `yt-dlp_win.zip` line equals
   GitHub's digest. A different signing key stops the update: check by hand.
4. Updates `external-deps.json` in a temporary git worktree of
   `origin/feat/initial-implementation` (never the working copy). This PC's
   endpoint security then sees the new yt-dlp without anything running it:
   `yt-dlp_win.zip` and its 143 files are written here (scanned on write) and must
   all still be there, unchanged, 15 s later.
5. Everything that runs the new yt-dlp happens in a disposable **Windows Sandbox**
   (`wsb.exe`; started headless, stopped and discarded after the run), never on
   the PC that holds the push credentials. The sandbox gets two folders: a
   read-only one with a copy of this script, `fetch-external-deps.ps1` and the new
   pin, and a writable one for its log and verdict; clipboard, printer, microphone,
   camera and GPU are not shared. Inside, as SYSTEM, the copy (run with
   `-ExecutionPolicy RemoteSigned`, which concerns only the sandbox's Windows) runs
   `fetch-external-deps.ps1` as release.yml does (download, SHA-256,
   `yt-dlp --version`), then smoke-tests the new yt-dlp as the app runs it
   (YtDlpRunner's arguments, PATH without a JS runtime): `jNQXAC9IVRw` and
   `aqz-KE-bpKQ` parse with video and audio, the latter up to ≥1080p;
   `jNQXAC9IVRw` downloads in 影片 mode and ffprobe sees video + audio, 15–25 s.
   While it runs, every 100 ms the script reads which addresses yt-dlp's TCP
   connections go to (iphlpapi, IPv4 and IPv6) and which programs it starts, and
   matches the addresses to names through Windows' DNS cache. It may reach only
   YouTube/Google names (`$AllowedHosts`: youtube.com, googlevideo.com, ytimg.com,
   ggpht.com, youtu.be, youtube-nocookie.com, youtubei/jnn-pa.googleapis.com,
   www.google.com; an address whose name was not seen passes only inside Google's
   own service ranges, goog.json minus cloud.json) and start only ffmpeg/ffprobe
   (and conhost). No shell is reachable in the test: Python inside yt-dlp asks
   Windows for its version with `cmd.exe /c "ver"` through ComSpec (caught
   2026-12-10 with 2026.12.06), harmless but indistinguishable from malice at a
   glance, so ComSpec points nowhere, that lookup quietly fails (yt-dlp works the
   same), and any cmd.exe still started is refused. Afterwards every file of the
   fetched build must still be there, unchanged: a file endpoint security
   quarantined, or one yt-dlp rewrote, stops it. First run, 2026.12.06: only
   youtube.com and googlevideo.com, ffmpeg and conhost, 146 files intact. The checks
   were also fed bad behaviour (example.com, cmd.exe starting ping, a changed and a
   removed file, yt-dlp 2023.07.05's 10 advisories) and refused each, on this PC
   and again inside a sandbox. The verdict comes from where the candidate ran, so
   the host takes it as data: only `ok: true` with every domain inside
   `$AllowedHosts` passes; anything else, or no verdict, stops the update (a
   failing sandbox run was seen to stop it). Setup quirks, all handled in the
   script: the Sandbox app cannot share folders under AppData ("file not found"),
   so the shared folders are `%USERPROFILE%\YtDlpToolSandbox\run-*`, deleted after
   the run; where the sandbox's own DNS proxy does not answer, it is pointed at
   this PC's resolvers (read at run time, never stored); its Windows lacks the
   archive module's en-US strings, which fails the module under `Stop`, so the
   script loads it before setting `Stop`. Defender inside the sandbox mirrors this
   PC's and may be off, hence the endpoint-security look in step 4. A whole run,
   sandbox included, takes about 3 minutes; it also ran as the scheduled task
   (unelevated) on 2026-12-10.
6. Runs `dotnet test -c Release` (it does not involve the candidate).
7. Commits only `build/external-deps.json`, tags the next patch version with
   `build/ytdlp-update-notes.zh-TW.txt` (the users' notes list the checks passed),
   pushes branch and tag `--atomic`, waits for release.yml and checks 11 assets,
   the manifest's versions, and that the tag is GitHub's latest release.

What these checks cannot see: code in a release that waits (for a date, a later
run, a particular video) before doing harm, or that exfiltrates through an allowed
Google host. The 72 h vetting, the advisory database and yt-dlp's own signing key
are what stand against that. The sandbox contains such code (it never runs where
the push credentials are), but the monitoring runs in the same sandbox as the
candidate, so code aimed at this very script could forge the verdict: the sandbox
is the containment, the verdict a best effort.

Logs: `%LOCALAPPDATA%\YtDlpToolMaintenance\logs` (one per run, plus the test
output), outcome in `last-run.json` there; a Windows notification on a release or
a failure, none when there was nothing to do. A run also refuses to go on while
the previous tag has no release (a failed release.yml must be sorted out first).

**Security rules** (the job publishes to every install without a person in the loop):

- **It ships the yt-dlp pin and nothing else.** If anything else changed on the
  branch since the last tag (app code, tests, workflows, other build files), it
  stops and notifies: app changes go out in a release the maintainer cuts by hand.
  Only `.local-docs/`, `docs/`, `README.md` and the job's own three files may ride
  along. Without this, a half-finished change pushed on a Thursday would reach every
  user on Monday.
- **Upstream is trusted only as far as it is verified:** yt-dlp's signing key
  (pinned) over the checksums, GitHub's digest, the advisory database, 72 h of
  vetting, then a watched run of the binary (steps 1–5). API data is taken only in
  yt-dlp's tag shape (`2026.12.06`, or `2026.12.06.1` for a hotfix) and with download
  addresses exactly `https://github.com/yt-dlp/yt-dlp/releases/download/<tag>/<file>`.
- **No secrets of its own.** git pushes with the signed-in user's credential
  manager, set never to prompt; the script reads, stores and logs no token. Logs
  stay in the user's profile. The public commit and tag text is a template plus
  versions and check results, scanned once against the sanitize rules.
- **Runs in plain sight:** an unelevated, minimized PowerShell under the existing
  execution policy. `-RegisterTask` refuses where that policy would block local
  scripts instead of adding `-ExecutionPolicy Bypass`, and never hides the window:
  a hidden PowerShell that bypasses the policy is what endpoint security hunts for.
- **yt-dlp itself fetches no code at run time** ("By default, no remote components
  are allowed", 2026.12.06 `--help`), and the app ships no JavaScript runtime that
  could run such code. Revisit both if a runtime is ever bundled.
- **Known limits:** automated commits bypass the branch's pull-request and
  signed-commit rules exactly like manual ones (same account). The actions in
  release.yml and pr-check.yml are pinned to full commit SHAs, the version in a
  comment (since 2026-12-10; before, to `@v4`/`@v3` tags, which whoever controls an
  action's repository can move), so the code that runs with `id-token: write` (our
  Sigstore identity) and `contents: write` changes only through a commit here.
  The first pins are what the tags pointed to that day: checkout v4.4.0,
  setup-dotnet v4.3.1, cosign-installer v3.9.1 (its `v3` tag had stayed there
  although v3.10.1 is out; it installs cosign v2.5.2). Nothing bumps them,
  security fixes included: `.github/dependabot.yml` is not in the repository (see
  CI / PR checks) and the weekly job moves only yt-dlp. To bump one by hand:
  1. Pick the release on the action's own repository (`actions/checkout`,
     `actions/setup-dotnet`, `sigstore/cosign-installer`; never a fork, or a SHA
     found anywhere else) and read the change:
     `https://github.com/<repo>/compare/<old SHA>...<tag>`. Stay within the major
     unless upgrading on purpose: a new cosign-installer major installs a new
     cosign, whose bundles the app must still verify.
  2. Resolve the tag to its commit; an annotated tag (cosign-installer uses them)
     takes a second hop:
     ```powershell
     $repo = 'sigstore/cosign-installer'; $tag = 'v3.9.1'
     $o = (Invoke-RestMethod "https://api.github.com/repos/$repo/git/ref/tags/$tag").object
     if ($o.type -eq 'tag') { $o = (Invoke-RestMethod "https://api.github.com/repos/$repo/git/tags/$($o.sha)").object }
     $o.sha
     ```
     Cross-check over git: `git ls-remote https://github.com/$repo "refs/tags/$tag*"`.
     For an annotated tag the commit is the `^{}` line, which git leaves out
     without the `*`.
  3. Write `uses: <repo>@<SHA> # <tag>` on every line that uses that action, in
     both workflows.
  4. A workflow change is released by hand: until then the weekly job stops
     ("changes not released since …"), and that release is the first run of the
     new pin.

```powershell
# Everything but commit/tag/push:
powershell -NoProfile -File build\update-ytdlp.ps1 -DryRun
# Every check on one yt-dlp version, whatever is pinned; never commits:
powershell -NoProfile -File build\update-ytdlp.ps1 -CheckVersion 2026.12.06
# Now, outside the schedule, without the 72 h wait (all other checks still run):
powershell -NoProfile -File build\update-ytdlp.ps1 -VettingHours 0
# (Re)register / remove the task:
powershell -NoProfile -File build\update-ytdlp.ps1 -RegisterTask [-Day Tuesday -At 12:00]
powershell -NoProfile -File build\update-ytdlp.ps1 -UnregisterTask
```

After an automated release the local branch is behind origin: `git pull` before
committing. The task runs the script from the working copy, so moving the repo
means registering it again. Every release also re-ships YtDlpTool.exe (the tag is
its version), so users download ~78 MB + ~24 MB per update.

## Release artifacts (what ends up on GitHub)

For each tag `vX.Y.Z` the release page contains exactly 11 files:

```
YtDlpTool-vX.Y.Z-win-x64.zip       ← what users download (bin/yt-dlp/ already expanded)
YtDlpTool.exe                       \
YtDlpTool.exe.sigstore               |
yt-dlp-pkg.zip                       |  individually fetched by
yt-dlp-pkg.zip.sigstore              |  the in-app updater
ffmpeg.exe                           >  (NOT the zip). yt-dlp-pkg.zip is
ffmpeg.exe.sigstore                  |  upstream's yt-dlp_win.zip, unmodified;
ffprobe.exe                          |  the app expands it on next launch.
ffprobe.exe.sigstore                 |
manifest.json                        |
manifest.json.sigstore              /
```

The **zip** is a one-time download for new users; the in-app updater
**never** uses the zip — it fetches individual files per `manifest.json`
so we can roll a yt-dlp-only or ffmpeg-only update without re-shipping
the app.

## Cutting a release: the actual steps

```pwsh
# 1. Make sure main / feat/initial-implementation is clean and tests pass
git status
dotnet test -c Release

# 2. Decide a version. We use semantic-ish v1.1.X for the v1 line.
$TAG = "v1.1.20"

# 3. Tag with annotated message (the message becomes part of the GH release notes
#    visible on the release page — write it for users, not for internal context)
git tag -a $TAG <SHA> -m "v1.1.20

What changed — written for users, not for engineers.
Multiple paragraphs OK. No emoji."

# 4. Push the tag (this triggers release.yml)
git push origin $TAG

# 5. Watch:
#    https://github.com/AwesomeBigBoy/YTDownloadTool/actions/workflows/release.yml
#    ~8-12 minutes start to finish.
```

If the workflow fails partway and you fix-then-retry, **delete both the broken
GH release AND the remote tag first** — leaving a half-failed release with
some assets uploaded confuses the idempotent path. Tag name reuse on GitHub
can also be sticky due to immutable-release residual state; if `gh release upload`
422s on a fresh tag, bump the patch number rather than fighting it.

## SDK pin

`global.json` pins `8.0.x`. Don't bump without updating:
- `actions/setup-dotnet` consumer in both `release.yml` and `pr-check.yml`
- `<TargetFramework>net8.0</TargetFramework>` in every csproj
- Any test snapshot that captures .NET version

## CI / PR checks

`.github/workflows/pr-check.yml` runs build + tests on every PR.
`.github/workflows/codeql.yml` and `.github/dependabot.yml` exist only in the
maintainer's working copy (never committed), so neither runs: no CodeQL scans, no
Dependabot PRs, and nothing bumps the actions' SHA pins (see Known limits above).

## What can break in the workflow

| Symptom | Likely cause | Fix |
|---|---|---|
| 422 "Cannot upload assets to an immutable release" | Repo setting `Enable release immutability` is on | Settings → General → Releases section → toggle off |
| 422 "Release ... does not exist" then immediate fail | Ruleset blocks tag creation | Settings → Rules → Rulesets → disable Restrict creations, or scope rules to main only |
| Test fails on `Run_EnvironmentIsWhitelisted` | Test asserts old contract; the env-clear was removed in v1.1.18 | Update test to assert new contract (PATH override + ExtraEnv passthrough) |
| Sigstore signing step fails | OIDC token unavailable | Most likely a misconfigured `permissions: id-token: write` in release.yml — verify it's present at the workflow level |
| External-deps fetch SHA mismatch | Upstream re-published a release with same version number | Update SHA in `build/external-deps.json`, or bump the version pin |
