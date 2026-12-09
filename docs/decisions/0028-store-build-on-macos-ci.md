# 0028: The store build: Xcode on macOS CI, from the project xtool generates

## Context

The app is built on Linux with xtool (`xtool dev`). Such a build cannot go to TestFlight
or the App Store: the store wants a build made with Xcode, signed with a distribution
certificate, and with its icon in a compiled asset catalog, which only Xcode's `actool`
writes. There is no Mac in the normal loop; the macOS CI is started by hand.

Building with Xcode needs an Xcode project with an app target. The repository has none,
because xtool needs none: `xtool.yml` and `Package.swift` describe the app.

Considered:

- **A committed Xcode project.** Written by hand on Linux and never opened in Xcode; a
  second list of resources and settings next to `xtool.yml` that nothing keeps in step.
- **A project generator (XcodeGen, Tuist).** A new tool and a second description of the
  app for it.
- **No project: link, bundle and sign by script.** Redoes what Xcode does for an archive
  (Info.plist keys, symbols, the export), and every Xcode release may change what the
  store expects of it.
- **`xtool dev generate-xcode-project`.** xtool runs on macOS too and writes an Xcode
  project from the same `xtool.yml`: an app target that links the `MoshammerApp` package
  product and copies the listed resources.

## Decision

- **The store build uses the project xtool generates**, on the macOS runner, with the
  same pinned xtool version as on Linux (checked by SHA-256). No new tool, and `xtool.yml`
  stays the one description of the app.
- **`Scripts/store-build.sh` holds the steps**; the workflow
  (`.github/workflows/testflight.yml`) only calls it. What it adds to the generated
  project before building:
  - the icon: `Support/AppIcon.png` is put into an asset catalog and compiled with
    `actool`; the compiled files are added to the resources, the keys `actool` writes are
    merged into Info.plist and `CFBundleIconFile` is removed;
  - the build number (`CFBundleVersion`): the workflow's run number, so every upload has a
    higher one. The version (`CFBundleShortVersionString`) stays what `Support/Info.plist`
    says;
  - the display name: the generator names the app after the product; the script puts back
    the name from `Support/Info.plist`.
- **The archive is built unsigned; signing happens at upload.** `xcodebuild
  -exportArchive` signs with Xcode's automatic signing, authenticated by an App Store
  Connect API key, and uploads. No certificate or profile is kept in the repository or in
  CI secrets; the key is the only secret. The key needs the Admin role: Apple lets no
  lower role use the cloud-managed distribution certificate. The alternative, an own
  certificate and profile in the secrets with a lower-role key, was weighed and not
  taken (more to keep, and to renew every year); the maintainer chose the Admin key,
  used by CI only.
- **Two jobs.** `build` sees no secret and runs from any branch. `upload` runs only when
  asked, in the `app-store` environment, which holds the key and accepts only the
  protected branch.
- **Started by hand** (`workflow_dispatch`). A push never uploads.

## Consequences

- The store build's executable is called `MoshammerApp-App` (the generator's target name);
  an xtool build's is `MoshammerApp`. Crash logs show that name. Nothing in the app
  depends on it.
- The store build and the build on the maintainer's phone come from different build
  systems (Xcode and SwiftPM). A fault that only one of them has is possible; a TestFlight
  build is tried on a device before it goes further.
- An Xcode build copies the privacy manifests of the packages, an xtool build does not
  (`docs/security-audit.md`, section 5).
- A new xtool version may change the generated project. The script fails with a message
  when the project, its Info.plist or the archive is not what it expects, instead of
  uploading something else.
- The old manual macOS job in `ci.yml` (never run, and without the terminal library it
  could not have built) is replaced by the `build` job here.
