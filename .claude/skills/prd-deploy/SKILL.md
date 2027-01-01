---
name: prd-deploy
description: Use when deploying bookq production (prd) — the prd server and/or the prd iOS app to a paired physical iPhone 17 (Ken's 17). Triggers: "prd deploy", "サーバ、iPhone 17にデプロイ", "main最新から prd app deploy", "コード最新にしてデプロイ", "prd デプロイ", "本番デプロイ", "iPhone 17にprd", "もう一回". Covers latest origin/main, server via prd.sh, and device app via ios-device-deploy.sh --prd. Not for dev environments (./dev.sh), iOS Simulator, or Android.
---

# PRD Deploy (server + iPhone 17)

Deploy latest `origin/main` to the prd server and/or the prd `Bookq.app` on the physical
iPhone 17. The server build is commit-based (`git archive`, dirty tree excluded); the
iOS prd build must come from a clean `origin/main` tree.

## Quick Reference

| Task | Command | Where |
|---|---|---|
| Latest ref | `git fetch origin && git log -1 --oneline origin/main` | main checkout |
| Deploy server (prd) | `./prd.sh up --ref origin/main` | **main checkout root** (not a linked worktree) |
| Deploy prd app to iPhone 17 | `./scripts/ios-device-deploy.sh --prd --udid <iPhone 17 UDID>` | temp worktree at `origin/main` |
| List devices | `xcrun devicectl list devices` | any |
| Retry launch only | `xcrun devicectl device process launch --device <UDID> dev.bookq.reader` | any |
| Check prd profile expiry | see below | any |

Target device: the physical **iPhone 17** (`Ken's 17` on this Mac). Other physical devices
(e.g. iPhone 13 mini, Apple Watch) are often connected too, and auto-detection fails when
more than one physical device is available — always resolve the iPhone 17's UDID from
`xcrun devicectl list devices` and pass `--udid <UDID>` (or set `DEVICE_UDID`).

## Preflight (read-only)

```bash
cd ~/Documents/GitHub/bookq && git fetch origin && git log -1 --oneline origin/main
xcrun devicectl list devices | grep -v simulated
~/.local/bin/disk-guard --check
```

- **The main checkout may be dirty / on another branch — never switch, reset, or merge
  it.** `prd.sh` builds from `origin/main` via `git archive` (dirty files excluded), and
  the iOS script requires `HEAD == origin/main` + no tracked changes, so use a temporary
  worktree for iOS.
- Device must show `available (paired)`. If `unavailable`/absent, ask the user to connect
  USB + unlock the screen (Wi-Fi alone goes offline when asleep).
- Profile expiry check:
  ```bash
  for f in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.mobileprovision; do
    n=$(security cms -D -i "$f" 2>/dev/null | plutil -extract Name raw - 2>/dev/null)
    case "$n" in *dev.bookq.reader)
      echo "$n -> $(security cms -D -i "$f" 2>/dev/null | plutil -extract ExpirationDate raw -)";;
    esac
  done
  ```
- Disk: internal SSD free should be ≥ 25GiB. iOS DerivedData is external
  (`/Volumes/Sabrent2T/XcodeData/DerivedData`) so the iOS build barely uses internal;
  Docker server builds do. If low, run `./scripts/test-preflight.sh --clean` and clear
  caches with `find <dir> -mindepth 1 -delete` (`rm -rf *` is denied by opencode.json).
  Deleting Android SDK/AVD (~17G) needs explicit user approval.

## 1. Deploy server (prd)

```bash
cd ~/Documents/GitHub/bookq
./prd.sh up --ref origin/main
```

- Must run from the **main checkout root**; `prd.sh` rejects linked worktrees. It uses
  `git archive` for the sha, so the dirty working tree never leaks into the build.
- Builds `bookq-prd-viewer-rs:<sha12>` / `bookq-prd-tailscale:<sha12>`, recreates prd
  containers, waits for healthcheck, verifies `BASE_URL/api/v1/health` returns 200 and the
  image sha matches.
- Docker Rust build can take minutes — run in background and wait for completion.
- Requires `TS_AUTHKEY` (or `.env`) and `CLOUDFLARE_TUNNEL_TOKEN` for the public profile.
- Success lines: `✅ healthy です`, `✅ <BASE_URL> は正常に応答しています`,
  `✅ viewer-rs image の sha が一致しています`.

## 2. Deploy prd app to iPhone 17

```bash
cd ~/Documents/GitHub/bookq
git worktree add --detach .worktrees/_prd-deploy origin/main 2>/dev/null \
  || git -C .worktrees/_prd-deploy reset --hard origin/main
cd .worktrees/_prd-deploy
./scripts/ios-device-deploy.sh --prd --udid <iPhone 17 UDID>
cd ../.. && git worktree remove .worktrees/_prd-deploy
```

- Script enforces `HEAD == origin/main` and clean tracked files; Debug config, bundle
  `dev.bookq.reader`, `-allowProvisioningUpdates`, install via `devicectl`, launch via
  `device process launch`.
- Server deploy (background) and iOS deploy (foreground) can run in parallel.
- Keep the temp worktree while retrying blocked signing/launch; remove it after success.
- Success: `✅ deploy 完了 (Debug → <UDID>)` and
  `Launched application with dev.bookq.reader bundle identifier.`

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `error: No Accounts: Add a new account in Accounts settings.` + `No profiles for 'dev.bookq.reader' were found` | Xcode 27 Apple ID sign-in lapsed. Settings may still display the cached account/teams — do not trust it. There is **no CLI refresh**; the user must: Xcode → Settings → Apple Accounts → **Sign In...** (or `Sign Out...` then re-add) and complete Apple ID password + 2FA. Quit/reopen Xcode if needed. |
| Verify signing without the device | In `ios/`: `xcodebuild -project Bookq.xcodeproj -scheme Bookq -destination 'generic/platform=iOS' -configuration Debug -allowProvisioningUpdates build` → `BUILD SUCCEEDED` means signing works; `No Accounts` means still lapsed. |
| Sign-in update evidence | In `~/Library/Keychains/<UUID>/keychain-2.db` the `genp` rows with `agrp='59GAB85EFG.com.apple.dt.Xcode'` update on a fresh sign-in. `security find-generic-password -s "Xcode-Token"` searches the file keychain and can falsely report missing (Xcode 27 uses the data-protection keychain) — don't rely on it. |
| Launch fails `FBSOpenApplicationErrorDomain error 3` / "profile has not been explicitly trusted" | Install succeeded; user must trust the developer: 設定 → 一般 → VPNとデバイス管理 → デベロッパAPP → `Apple Development: kentoku.matsunami@gmail.com` → 信頼. Then retry launch only (`devicectl device process launch ... dev.bookq.reader`). |
| Launch fails `error 10002` / `Locked` | Unlock the phone and retry launch only. |
| `Unable to find a destination matching ... { id: <UDID> }` | Phone is offline/unavailable in Xcode — reconnect USB + unlock. |
| Phone locks while working | On this device Guided Access is unavailable. Auto-Lock max is 5 min; opening the Camera app keeps the display awake (preview disables the idle timer). Better: prebuild with `-destination 'generic/platform=iOS'` while locked, then unlock only for the few seconds of install + launch. |
| `--prd は origin/main と一致するツリーからのみ deploy できます` | Temp worktree is stale or dirty; `git fetch origin && git -C .worktrees/_prd-deploy reset --hard origin/main`, rerun. |
| `prd.sh` rejects: `ここは git worktree です` | Run server deploy from the main checkout root, not from `.worktrees/...`. |

## Provisioning expiry

- Personal Team profiles expire **7 days after issue** (auto-renewed on deploy while the
  Xcode sign-in token is valid). The prd profile is
  `iOS Team Provisioning Profile: dev.bookq.reader`. Once expired, the installed prd app
  stops launching until redeployed.
- The Xcode sign-in token has no fixed published expiry; it can lapse earlier (observed
  ~10 days). If it has lapsed, re-auth as in the table above before redeploying.
- After a successful deploy, report the profile's new `ExpirationDate` converted to JST.

## Final report

- `origin/main` short sha + subject (same for server and app).
- Server: new image tag (`bookq-prd-viewer-rs:<sha12>`), containers healthy, health URL 200.
- iPhone 17: `Launched application`, profile expiry (JST).
- Temp worktree removed; main checkout untouched.
