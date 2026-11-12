# libghostty-vt vendoring

The terminal engine is libghostty-vt (ADR 0001). It is a C library that we link
as a static archive through the C target `CGhosttyVT`. This page says where the
files come from and how to update them.

## What is where

| Path | Contents | In git? |
| --- | --- | --- |
| `Scripts/fetch-ghostty-vt.sh` | Pinned version and SHA-256 values; fetches and builds everything below | yes |
| `Sources/CGhosttyVT/include/ghostty/` | Upstream C headers, unmodified | yes |
| `Sources/CGhosttyVT/include/CGhosttyVT.h`, `module.modulemap`, `CGhosttyVT.c` | Our module `CGhosttyVT` (umbrella over `<ghostty/vt.h>`) | yes |
| `Vendor/ghostty-vt/LICENSES/` | License of libghostty-vt and of each project compiled into it | yes |
| `Vendor/ghostty-vt/ios-arm64/libghostty-vt.a` | Official iOS arm64 archive (about 13 MB) | no |
| `Vendor/ghostty-vt/linux-x86_64/libghostty-vt.a` | Linux archive built with Zig (about 22 MB, with debug info) | no |
| `Vendor/ghostty-vt/.cache/` | Downloads and unpacked sources | no |

Decision: headers and licenses are committed, archives are not. The headers are
small, and having them in git makes the Swift wrapper reviewable and lets a
header change show up in a diff when the version is bumped. The archives are
35 MB of binaries that the script reproduces from pinned, checksummed inputs,
so they stay out of git (`Vendor/.gitignore`).

A fresh clone therefore needs one step before `swift build`:

```sh
Scripts/fetch-ghostty-vt.sh              # both archives
Scripts/fetch-ghostty-vt.sh --linux-only # only what `swift test` on Linux needs
Scripts/fetch-ghostty-vt.sh --ios-only   # only what `xtool dev` needs; no Zig
```

Without the archive, `swift build` fails at link time with
`unable to find library -lghostty-vt`.

## How the script works

- The version and the SHA-256 of the three release files are constants at the
  top of the script. Every download is checked against them. If `minisign` is
  installed, the signature is checked as well, against the Ghostty release key.
- iOS: downloads `ghostty-vt-<version>.xcframework.zip`, copies the `ios-arm64`
  archive (upstream name `libghostty-vt-fat.a`) to
  `Vendor/ghostty-vt/ios-arm64/libghostty-vt.a`, and installs the headers.
  SwiftPM on Linux cannot resolve binary XCFrameworks, which is why we unpack
  it ourselves. The simulator and macOS slices are not used.
- Linux: downloads the source and dependency tarballs and builds as upstream's
  `PACKAGING-LIBGHOSTTY.md` describes, offline, for `x86_64-linux-gnu.2.28`
  with `-Doptimize=ReleaseFast -Dcpu=baseline`. The Zig cache is a new empty
  directory each time (Zig 0.17 can crash otherwise). The build takes about
  four minutes.
- Both steps install the same headers; the script fails if the two sets differ.
- Each output directory has a `.stamp` file naming the inputs it was made
  from. A step is skipped when its stamp matches and its outputs exist, so
  running the script again is free. `--force` redoes the work.

## Package.swift

```swift
// Absolute, so that linking also works when this package is a path dependency
// of the wrapper package xtool generates in xtool/.xtool-tmp.
let ghosttyVT = "\(Context.packageDirectory)/Vendor/ghostty-vt"

.target(
    name: "CGhosttyVT",
    linkerSettings: [
        .unsafeFlags(["-L\(ghosttyVT)/linux-x86_64"], .when(platforms: [.linux])),
        .unsafeFlags(["-L\(ghosttyVT)/ios-arm64"], .when(platforms: [.iOS])),
        .linkedLibrary("ghostty-vt", .when(platforms: [.linux, .iOS])),
    ]
),
```

Swift code imports the module with `import CGhosttyVT`. Function-like macros
such as `GHOSTTY_MODE_BRACKETED_PASTE` and `GHOSTTY_INIT_SIZED` are not visible
from Swift; use `ghostty_mode_new(2004, false)` and `ghostty_sized_init()`.

## Zig

The Linux build needs a released Zig 0.17.x (0.16 and 0.18 do not work). The
script looks at `$ZIG`, then `zig` on `PATH`, then `~/.local/zig-0.17.*/zig`,
and prints install steps if none is a 0.17 release. No root is needed:

```sh
curl -fLO https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
mkdir -p ~/.local/zig-0.17.1
tar -xJf zig-x86_64-linux-0.17.1.tar.xz -C ~/.local/zig-0.17.1 --strip-components=1
```

Zig is only a build tool here. Nothing in the app or its tests depends on it
once the archive exists.

## Updating the pinned version

1. Read the release notes and `PACKAGING-LIBGHOSTTY.md` of the new version; the
   required Zig version and the build flags can change.
2. In `Scripts/fetch-ghostty-vt.sh`, set `VERSION` and replace the three
   `SHA256_*` values with the ones from
   `https://release.files.ghostty.org/libghostty-vt/<version>/SHA256SUMS`.
   Update `ZIG_SERIES` if needed.
3. Run the script, then `swift test`. The `CGhosttyVT` version test compares
   the header version with the version the archive reports.
4. Review the diff of `Sources/CGhosttyVT/include/ghostty/` and of
   `Vendor/ghostty-vt/LICENSES/` (new third-party code needs a license check
   against the allowed list in `CLAUDE.md`), and commit them with the script.

A new major version breaks the C ABI; `CGhosttyVT.c` has a static assert on the
major version so that this cannot happen silently.

## CI

Cache `Vendor/ghostty-vt` with a key made from the script's hash, for example
`ghostty-vt-${{ runner.os }}-${{ hashFiles('Scripts/fetch-ghostty-vt.sh') }}`,
and run the script after restoring the cache. On a hit the script does nothing
and Zig is not needed; on a miss the Linux job needs Zig 0.17.x. Exclude
`Vendor/ghostty-vt/.cache` from the saved cache, or delete it first, since it
only matters during a build.

## Licenses

libghostty-vt is MIT. The code compiled into the archive is listed in
`Vendor/ghostty-vt/LICENSES/third-party.json` (entries with `"use": "linked"`):
Highway (Apache-2.0 OR BSD-3-Clause), simdutf (Apache-2.0 OR MIT), wuffs
(Apache-2.0 OR MIT), translate_c (MIT), and uucode (MIT AND Unicode-3.0).
Unicode-3.0 covers the Unicode data tables inside uucode. It is a permissive
license but is not on the allowed list in `CLAUDE.md`, so it needs the maintainer's
sign-off.

uucode's `LICENSE.md` points to two more files, `licenses/LICENSE_unicode` (the
Unicode License V3 text) and `licenses/LICENSE_Bjoern_Hoehrmann` (MIT, its UTF-8
decoder), which the dependency's release archive does not contain. The fetch
script takes them from the uucode repository at the pinned commit, checks their
SHA-256, and stores them as `uucode-licenses-*`. All files in `LICENSES/` end up
in the app's notices (`Scripts/make-notices.sh`, `Support/ThirdPartyNotices.txt`).

## Known unknowns

- Linking the iOS archive under xtool is untested (no Darwin SDK on the dev box
  yet). What is known from inspecting the archive: all 12 members are arm64
  Mach-O objects with `LC_BUILD_VERSION` platform iOS, minimum OS 13.0. It
  needs nothing but libSystem: no libc++, and compiler-rt is bundled in the
  archive.
- The archive references `__ulock_wait` and `__ulock_wake` (Zig's futex on
  Darwin), which are not public API. They resolve from libSystem, but App
  Store review of them is unverified. This does not affect sideloading with
  xtool.
- xtool builds the app through a generated wrapper package that depends on
  this package by path, so the linker settings of `CGhosttyVT` must use an
  absolute path (`Context.packageDirectory`) and SwiftPM must accept
  `unsafeFlags` in a path dependency. Both hold for `swift build` on Linux;
  the iOS cross-build is untested.
- Only Linux x86_64 is built. An aarch64 Linux CI runner would need a second
  target in the script and in `Package.swift`.
- The Linux archive is not bit-for-bit reproducible: its member names contain
  the build path.
