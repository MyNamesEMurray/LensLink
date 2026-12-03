# Development

Contributor and maintainer notes. End-user documentation is in the
[README](../README.md).

## Components

| Component | Path | What it does |
|-----------|------|--------------|
| **OBS plugin** (`LensLink Camera` source) | [`obs-plugin/`](../obs-plugin/) | Connects to the phone (LAN IP or USB via usbmuxd), decodes the incoming H.264/HEVC stream with FFmpeg (GPU when available), and renders it as a normal OBS video source. |
| **iOS app** (`LensLink`) | [`ios-app/`](../ios-app/) | Captures the camera with AVFoundation, hardware-encodes with VideoToolbox, and serves the stream to the plugin over TCP (port 9979 on the device). |
| **Stream Deck plugin** | [`streamdeck/`](../streamdeck/) | TypeScript plugin on Elgato's SDK; a client of the web panel's HTTP API (`/api/sources`, `/api/state`, `POST /api/control`) with no protocol of its own. |

```
┌────────────── iPhone ───────────────┐         ┌─────────── Computer ────────────┐
│ AVCaptureSession → VideoToolbox     │   TCP   │ plugin dials the phone (LAN IP  │
│ H.264/HEVC → Annex B → NWListener   │ ◀────── │ or USB via usbmuxd) → decode →  │
│ (port 9979 on the device)           │ ──────▶ │ obs_source_output_video()       │
└─────────────────────────────────────┘  video  └─────────────────────────────────┘
```

## Repository layout

```
obs-plugin/            C plugin for OBS Studio (CMake)
  src/protocol.h       wire-protocol constants + header parsing
  src/ios-camera-source.c   the OBS source: dial loop, latency, lip sync
  src/handshake.c      HELLO / VIDEO_CONFIG parsing (on src/json-reader.c)
  src/h264-decoder.c   libavcodec H.264/HEVC → obs_source_frame (GPU-capable)
  src/usbmux.c         usbmuxd client (USB transport)
  src/web-control.c    browser control panel (http://localhost:9980)
  src/diagnostics.c    the pasteable diagnostics report (Tools menu, /api/diagnostics)
  src/lipsync.c        audio cross-correlation for lip-sync calibration
  tests/               opt-in unit tests for pure logic (-DLENSLINK_BUILD_TESTS=ON)
  data/locale/         en-US.ini (source) + one .ini per language
ios-app/               SwiftUI companion app (XcodeGen project)
  Sources/VideoEncoder.swift    VideoToolbox encode + AVCC→Annex B
  Sources/StreamClient.swift    Network.framework listener + framing
  Sources/AudioReference.swift  mic capture for lip-sync reference
  Sources/StreamingView.swift   full-screen streaming UI + camera controls
  Sources/Localization.swift    L() lookup, shared with the broadcast extension
  Sources/Localization/         <lang>.lproj string tables (en is the source)
installer/windows/     Inno Setup script for the Windows plugin installer
streamdeck/            Stream Deck plugin (TypeScript, @elgato/streamdeck)
site/                  lenslink.cam — static site generator (stdlib only)
  build.py             renders pages/ into dist/; DOC_ORDER drives the docs nav
  pages/               one HTML fragment per page, with front matter
  static/              css, js, Cloudflare _headers and _redirects
  i18n/                shell strings per language (en.json is the source)
  translations/        translated pages, mirroring pages/ per language
tools/check-l10n.py    checks every localized surface (runs in CI)
tools/l10n_*.py        the per-surface checkers check-l10n.py runs (ios, plugin, site, streamdeck)
tools/fake-phone.py    stands in for the phone on 127.0.0.1 (see Testing)
docs/PROTOCOL.md       wire protocol specification
docs/UI_DESIGN.md      app + web-panel design system
docs/LOCALIZATION.md   languages, how each surface is translated, glossary
site/README.md         how the site is built and deployed (Cloudflare Pages)
```

## Building

- Plugin: [`obs-plugin/BUILDING.md`](../obs-plugin/BUILDING.md)
- App: [`ios-app/BUILDING.md`](../ios-app/BUILDING.md)

## Testing

The plugin's pure logic (code with no libobs or FFmpeg dependency) has
standalone unit tests in `obs-plugin/tests/`. They are off by default,
so plugin and release builds are unchanged:

```bash
cd obs-plugin
cmake -B build-tests -DLENSLINK_BUILD_TESTS=ON -DCMAKE_C_FLAGS="-Wall -Wextra -Werror"
cmake --build build-tests
ctest --test-dir build-tests --output-on-failure
```

Each test is one `test-<name>.c` built against the `src/` files it
needs (`lenslink_test()` in `tests/CMakeLists.txt`), using the
`CHECK` macros in `tests/test.h`. The parsers of phone input also have
fuzz harnesses in `tests/fuzz/`: ctest runs each under a deterministic
mutation driver (`LENSLINK_FUZZ_ITERATIONS`, default 200000), and
`-DLENSLINK_FUZZ_LIBFUZZER=ON` with clang builds real libFuzzer binaries
instead. CI runs all of them under AddressSanitizer and UBSan.

The app has no Xcode test target, but its Foundation-only pieces
(`Sources/ReframeCell.swift`, `Sources/Locked.swift`) are compiled and
run by `ios-app/syntax-check.sh --test` with the same Linux Swift
toolchain; the tests live in `ios-app/Tests/main.swift`. CI does not run
them yet, so run that command after editing those files.

Without a phone, `tools/fake-phone.py` (standard library only) speaks
the phone side of the protocol: it listens on `127.0.0.1:9979`, sends
HELLO, STATE, VIDEO_CONFIG and a looping H.264 test pattern
(`tools/testdata/pattern.h264`), answers TIMESYNC and prints every
CONTROL command. Set a LensLink Camera source's Connection to Wi-Fi
and its Phone to `127.0.0.1`, then run it; `--standby` and `--unarmed`
exercise remote start, `--screen` announces a screen mirror (use a
LensLink Screen source for that one).

## Backgrounding and multitasking camera access

iOS stops camera capture for any app that isn't on screen. LensLink
accepts that: `Streamer.sceneDidEnterBackground` stops the stream
cleanly so OBS shows a blank source rather than a frozen frame, and
locking the phone does the same. The app declares **no**
`UIBackgroundModes` at all. Remote start (standby HELLO +
`start_stream`) exists because of this rule, and the ReplayKit screen
broadcast is unaffected — it runs in its own extension process.

The one sanctioned way to keep capturing beside another app is
`AVCaptureSession.isMultitaskingCameraAccessEnabled` (set in
`CameraManager.configure`), which iOS grants when either holds:

1. the device is an iPad that supports Stage Manager with an extended
   display — Split View / Slide Over / Stage Manager keep streaming with
   nothing else required;
2. the app holds the `com.apple.developer.avfoundation.multitasking-camera-access`
   entitlement, which is requested from Apple (`docs/APP_STORE.md`
   records the request).

Route 1 works today. When Apple grants the entitlement, add it to the
app target's entitlements in `ios-app/project.yml`; the capture side
already asks for multitasking access whenever the session reports it is
available, so nothing else in the app changes.

## Protocol

A small length-prefixed packet protocol over one TCP connection (video is
H.264/HEVC Annex B access units; timestamps in nanoseconds). Full spec in
[`docs/PROTOCOL.md`](PROTOCOL.md).

## Continuous integration

Pull requests run [`.github/workflows/build.yml`](../.github/workflows/build.yml),
which builds only the areas the PR touches:

- **OBS plugin**: built on Ubuntu, Windows and macOS exactly as a release
  builds it (static FFmpeg, installers included), plus a Linux build
  against the distro's FFmpeg with `-Wall -Wextra -Werror` (macOS uses
  the same flags).
- **iOS app**: the Xcode project is generated with XcodeGen and built as
  an unsigned device IPA twice: with the runner image's default Xcode
  (the oldest one we support) and with Xcode 27, which ships to
  TestFlight. PRs that change the app icon also get rendered previews.
- **Website**: `site/build.py` plus `site/check-links.py`.
- **OBS plugin unit tests**: `obs-plugin/tests/` built with
  `-DLENSLINK_BUILD_TESTS=ON` and `-Werror` on Ubuntu, run with `ctest`
  under AddressSanitizer and UBSan.
- **Localization**: `tools/check-l10n.py` checks the app, plugin, web
  panel, Stream Deck plugin and website strings against their English sources (see
  [`LOCALIZATION.md`](LOCALIZATION.md)).
- **Stream Deck plugin**: build, `streamdeck validate` and the smoke test
  (`npm test`) in `streamdeck/`, via the `streamdeck` composite action.
- **Workflow files lint**: `actionlint` over the workflows whenever a
  workflow, composite action, `.github/scripts/` or `tools/*.py` changes;
  the same job byte-compiles those Python scripts and runs
  `.github/scripts/test-next-version.sh`, the table-driven test of the
  release-version logic.

The build steps themselves live in composite actions under
[`.github/actions/`](../.github/actions/) (`plugin-linux`,
`plugin-windows`, `plugin-macos`, `unsigned-ipa`, `streamdeck`, plus `libobs`,
`static-ffmpeg` and `xcode-project` beneath them), shared by `build.yml`
and `release.yml`: a PR builds what a release ships, and a build change
is made once. The libobs and static FFmpeg builds are cached, but only
runs on `main` (the releases) save the cache; pull requests restore it.
That keeps per-PR copies from filling the repository's cache quota and
evicting the ones every PR needs. The downloaded FFmpeg source and OBS
dependency bundles are checked against pinned checksums, so a new FFmpeg
version or `deps-tag` needs its checksums added next to the pin.

[`.github/workflows/screenshots.yml`](../.github/workflows/screenshots.yml)
(**Store screenshots**) is separate and not a required check: run from
the Actions tab, it builds the app for the Simulator and captures the
App Store screenshots in its Debug-only screenshot mode
([`tools/store-screenshots/README.md`](../tools/store-screenshots/README.md)).
It also runs on a pull request that changes the screenshot mode, the
capture script, the scene photo or the workflow itself.

A maintainer enables auto-merge on a PR; it then merges once the
required Build checks pass (branch protection on `main`).

Every job sets `timeout-minutes` (15 for lint and small jobs, 45 for
Linux and Windows builds, 90 for macOS and Xcode jobs), so a hung runner
fails instead of burning the six-hour default.

## Releases

Merging to `main` never releases. A release is cut by hand from the
Actions tab: **Cut release**
([`.github/workflows/auto-release.yml`](../.github/workflows/auto-release.yml))
→ **Run workflow** on `main`. It tags the next version and publishes a
GitHub Release with ready-to-install builds (Windows and macOS plugin
installers and zips, Linux plugin tarball, unsigned IPA, Stream Deck
plugin), then uploads the app to TestFlight if asked.

| Input        | Effect                                                         |
|--------------|----------------------------------------------------------------|
| `bump`       | `patch` v0.3.0 → v0.3.1, `minor` → v0.4.0, `major` → v1.0.0    |
| `beta`       | pre-release: v0.3.0 → v0.3.1-beta.1                            |
| `testflight` | also upload the iOS app (turn off for plugin-only releases)    |

### Beta releases

`beta` ships everything a normal release does — same builds, same assets,
same TestFlight upload (TestFlight is the beta channel either way) — but
publishes the GitHub release flagged **Pre-release**. A pre-release never
becomes "Latest", so the README's version badge and anyone downloading the
latest release stay on the last stable build until you cut one.

The tag gains a `-beta.N` suffix inside the version it is a beta *of*, and
`N` counts up as you iterate:

```
v1.8.1                    <- last stable
v1.8.2-beta.1             Cut release, beta on
v1.8.2-beta.2             Cut release, beta on
v1.8.2                    Cut release, beta off — the beta becomes the release
```

Combine it with a bump to beta a bigger version: `minor` + beta →
`v1.9.0-beta.1`. The highest version any pre-release is a beta of is a
floor: a computed version below it is replaced by it, so cutting the
stable release of a `minor` beta line needs no second `minor`, and testers
never watch the version go backwards.

A `-beta.` tag publishes as a pre-release however it was created. A
hand-pushed tag does not upload to TestFlight: releases published with
`GITHUB_TOKEN` don't trigger other workflows, which is why Cut release
*calls* TestFlight directly. Dispatch `testflight.yml` with the tag if you
need that.

The next version is computed from **stable tags only** (git's version sort
puts `v1.9.0-beta.2` above `v1.9.0`, and `0-beta.2` breaks the arithmetic);
pre-releases count only as the floor above. The TestFlight "What to Test"
notes are looked up **by tag**, because `/releases/latest` skips
pre-releases. The computation lives in
[`.github/scripts/next-version.sh`](../.github/scripts/next-version.sh),
which `.github/scripts/test-next-version.sh` exercises in CI. If the
release build fails before publishing, the workflow deletes the tag it
pushed so the next release reuses the number.

Manual releases also work — push any `v*` tag:

```bash
git tag v0.4.0 && git push origin v0.4.0
```

All three plugin builds link a minimal static FFmpeg — H.264/HEVC
decode plus the platform's GPU decode API (VAAPI / D3D11VA+DXVA2 /
VideoToolbox), nothing else — built and cached by
[`.github/actions/static-ffmpeg`](../.github/actions/static-ffmpeg/action.yml).
FFmpeg's library names change with its major version
(`libavcodec.so.60`, `avcodec-61.dll`, `libavcodec.61.dylib`), so a
plugin linked against a shared FFmpeg stops loading the moment its host
stops shipping that exact major: on Linux that was issue #65 (rolling
distros moved on), on Windows issues #91/#93 (an OBS point release
updated its bundled FFmpeg and `lenslink.dll` failed with `LoadLibrary
… error 126`). With the decoder built in, a plugin release keeps
loading across OBS updates — what stays dynamically linked (libobs,
Qt6) keeps stable library names and ABI across OBS releases. Every job
verifies the built module has no `avcodec`/`avutil` runtime dependency
before packaging (`readelf` / `dumpbin /dependents` / `otool -L`).
Local/source builds are unaffected — they link the system FFmpeg via
pkg-config, which always matches the machine they run on. The
`obs-ref`/`deps-tag` pins in
[`.github/actions/libobs`](../.github/actions/libobs/action.yml) now only choose the libobs
and Qt6 the plugin builds against; they no longer have to track the
FFmpeg inside whatever OBS release users run.

### Release notes

Every release page follows a fixed template: a **What's in this
release** table first — one row per component (OBS plugin, iPhone/iPad
app, Stream Deck plugin) saying whether this release changed it, and if not, which release
did ("Unchanged since v1.13.0-beta.3 — nothing to reinstall"); the
publish job computes it by diffing tag to tag, over published releases only, across `obs-plugin/` +
`installer/`, `ios-app/` and `streamdeck/`, so a release cut for an app change never
reads as "download the plugin again" — then a compact **Install** table
(direct asset links, with manual/sideload/USB detail collapsed
underneath), then GitHub's generated **What's Changed** changelog, shaped
by [`.github/release.yml`](../.github/release.yml). Label a PR
`enhancement` or `bug` to sort it into the New/Fixes section; unlabeled
PRs land under "Changes", and Dependabot bumps are excluded. Two
invariants:
the install table stays *above* the changelog (the API prepends the
body), and the "What's Changed" heading must survive verbatim —
`testflight_whats_to_test.py` splits the body on it to fill TestFlight's
"What to Test".
