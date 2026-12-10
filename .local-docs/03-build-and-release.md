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
to parse or download. Users only get a new yt-dlp through a YtDlpTool release, so
`build/update-ytdlp.ps1` cuts one. A Windows Task Scheduler task on the
maintainer's PC runs it **every Monday at 12:00 (Taipei)**, as the signed-in user
(their git credentials push; a run missed while the PC was off happens at the next
chance).

Why Monday 12:00: yt-dlp publishes mostly 06:00–09:00 Taipei, Tue–Thu or at the
weekend, and is replaced within 3 days only ~10% of the time. Replayed over the
43 releases of those two years with the 24 h minimum age below, a Monday-noon run
took 37 of them, a median 4.3 days after publication, and never one that a hotfix
replaced within 3 days. A release goes out at the start of the week, while the
maintainer is around if something is off, and users get it at their next launch.

What one run does, stopping (and notifying) at the first failure:

1. Takes the newest stable yt-dlp release at least 24 h old (`-MinAgeHours`) that
   is newer than the pin; otherwise logs "up to date" and stops.
2. Checks `SHA2-256SUMS` is signed by yt-dlp's release key
   (`build/yt-dlp-signing-key.asc`, fingerprint pinned in the script; the same key
   at every tag 2024.12.06–2026.12.06) and that its `yt-dlp_win.zip` line equals
   GitHub's digest. A different signing key stops the update: check by hand.
3. Updates `external-deps.json` in a temporary git worktree of
   `origin/feat/initial-implementation` (never the working copy), and runs
   `fetch-external-deps.ps1` as release.yml does.
4. Smoke-tests the new yt-dlp as the app runs it (YtDlpRunner's arguments, PATH
   without a JS runtime): `jNQXAC9IVRw` and `aqz-KE-bpKQ` parse with video and
   audio, the latter up to ≥1080p; `jNQXAC9IVRw` downloads in 影片 mode and
   ffprobe sees video + audio, 15–25 s.
5. Runs `dotnet test -c Release`.
6. Commits only `build/external-deps.json`, tags the next patch version with
   `build/ytdlp-update-notes.zh-TW.txt`, pushes branch and tag `--atomic`, waits
   for release.yml and checks 11 assets, the manifest's versions, and that the tag
   is GitHub's latest release.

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
  (pinned) over the checksums, GitHub's digest, then a run of the binary. The 24 h
  minimum age also gives the community a day to notice a bad release. API data is
  taken only in yt-dlp's tag shape (`2026.12.06`, or `2026.12.06.1` for a hotfix) and with download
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
  signed-commit rules exactly like manual ones (same account); release.yml uses
  actions by tag (`@v4`, `@v3`), not by commit SHA, so a hijacked action tag would
  run with `id-token: write` (our Sigstore identity).

```powershell
# Everything but commit/tag/push:
powershell -NoProfile -File build\update-ytdlp.ps1 -DryRun
# Now, outside the schedule (e.g. YouTube broke mid-week and yt-dlp has a fix):
powershell -NoProfile -File build\update-ytdlp.ps1 -MinAgeHours 0
# (Re)register / remove the task:
powershell -NoProfile -File build\update-ytdlp.ps1 -RegisterTask [-Day Monday -At 12:00]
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
`.github/workflows/codeql.yml` runs CodeQL on push to main and weekly.
`.github/dependabot.yml` opens dep-update PRs weekly (Monday 09:00 Asia/Taipei).

## What can break in the workflow

| Symptom | Likely cause | Fix |
|---|---|---|
| 422 "Cannot upload assets to an immutable release" | Repo setting `Enable release immutability` is on | Settings → General → Releases section → toggle off |
| 422 "Release ... does not exist" then immediate fail | Ruleset blocks tag creation | Settings → Rules → Rulesets → disable Restrict creations, or scope rules to main only |
| Test fails on `Run_EnvironmentIsWhitelisted` | Test asserts old contract; the env-clear was removed in v1.1.18 | Update test to assert new contract (PATH override + ExtraEnv passthrough) |
| Sigstore signing step fails | OIDC token unavailable | Most likely a misconfigured `permissions: id-token: write` in release.yml — verify it's present at the workflow level |
| External-deps fetch SHA mismatch | Upstream re-published a release with same version number | Update SHA in `build/external-deps.json`, or bump the version pin |
