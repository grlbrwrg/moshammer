# Releasing a build

How a build gets to TestFlight and the App Store. The reasons are in
[ADR 0028](decisions/0028-store-build-on-macos-ci.md).

The app on the maintainer's phone is built on Linux with `xtool dev`. A build for the
store is made on GitHub's macOS runner, with Xcode, by the **TestFlight** workflow
(`.github/workflows/testflight.yml`). It is started by hand and does nothing on a push.

## Build only

```sh
gh workflow run testflight.yml
```

Builds an unsigned archive from any branch and keeps it as an artifact for three days.
It needs no secret. Use it to see that the app still builds with Xcode.

## Build, sign and upload

```sh
gh workflow run testflight.yml -f upload=true
```

Only from `main`. After the build, a second job signs the archive for distribution and
uploads it to App Store Connect. A few minutes after the run, the build appears there
under TestFlight.

- **Build number:** the workflow's run number; every upload gets a higher one.
- **Version:** `CFBundleShortVersionString` in `Support/Info.plist`. Raise it there for a
  new version; App Store Connect refuses an upload for a version that is already on sale.
- **Export compliance:** `Support/Info.plist` sets `ITSAppUsesNonExemptEncryption` to
  `false` (the maintainer's declaration; `docs/security-audit.md`, section 7), so App
  Store Connect does not ask the encryption questions for an uploaded build.
- **Testers:** an internal TestFlight group with automatic distribution gets every build
  once it is processed. A tester has to be invited once; a build shows in the TestFlight
  app only after that.

## What must exist first

In App Store Connect and the developer account (once):

1. The bundle ID `com.grlbrwrg.moshammer` under Identifiers.
2. An app record with that bundle ID.
3. An App Store Connect API key (a team key) with the **Admin** role. A key with a lower
   role can upload but not sign: Apple refuses it the cloud-managed distribution
   certificate ("Cloud signing permission error"). Use it for CI only; xtool on a
   development machine gets by with an App Manager key of its own.

In the repository's `app-store` environment (Settings › Environments), which accepts
only protected branches:

| Secret | Value |
|---|---|
| `APPLE_TEAM_ID` | the developer team's ID |
| `ASC_KEY_ID` | the API key's ID |
| `ASC_ISSUER_ID` | the issuer ID shown above the list of keys |
| `ASC_KEY_P8` | the contents of the key's `.p8` file |

```sh
gh secret set ASC_KEY_P8 --env app-store < AuthKey_XXXXXXXXXX.p8
```

No certificate and no provisioning profile is stored anywhere: Xcode asks App Store
Connect for them with the key when it signs.

## On a Mac

The workflow only calls `Scripts/store-build.sh`; with Xcode and xtool installed the same
two steps run locally:

```sh
Scripts/store-build.sh archive 42      # 42: the build number
APPLE_TEAM_ID=… ASC_KEY_ID=… ASC_ISSUER_ID=… ASC_KEY_PATH=/absolute/path/AuthKey.p8 \
  Scripts/store-build.sh upload
```

## Updating xtool

The workflow pins xtool's version and the SHA-256 of its macOS download
(`XTOOL_VERSION`, `XTOOL_SHA256`). Keep the version the same as the one used on Linux.
