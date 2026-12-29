# Dynamite Sampler app
App that connects to the dynamite sampler board. 
You can try out the `main` branch build at https://dynamite-app.k3engineering.com/

## Installation

Install the Android app from Google Play:

<a href="https://play.google.com/store/apps/details?id=com.k3engineering.dynamite_sampler_app">
  <img src="https://play.google.com/intl/en_us/badges/static/images/badges/en_badge_web_generic.png" alt="Get it on Google Play" width="200">
</a>

iOS app is still in review, message us for TestFlight.

Windows, Mac, and Linux - check [Releases](https://github.com/K3Engineering/dynamite_app/releases) 

## Getting Started

`flutter run -d chrome --profile`

## F-Droid build

Pass the version matching the release tag (for example `v1.1.0-b2`):

```sh
flutter build apk --release --flavor fdroid --build-name=1.1.0 --build-number=2
```

Omitting `--build-name` and `--build-number` produces the `0.0.0+1` development
build. The unsigned APK is written to
`build/app/outputs/flutter-apk/app-fdroid-release.apk`.

## Signed app store build:
```sh
flutter build apk --release --flavor store
flutter build appbundle --release --flavor store
```

Store builds read `android/key.properties`, we do not provide that file and its keystore.

## App versioning and releases

Local and untagged CI builds always use the `0.0.0+1` development version from
`pubspec.yaml`. They never inherit a version from a tag on an ancestor commit.
With a compatible signing key, Android development builds can update one
another without uninstalling; switching to or from an official build may still
require an uninstall.

Release tags have the exact form **`vX.Y.0-bN`**, for example `v2.1.0-b10`.
The patch component is always zero, and the build number is a positive integer.
Both lightweight and annotated tags are supported. Keep release checkouts clean,
push the tag to GitHub, and manually ensure that `N` increases for each release;
CI deliberately does not calculate or verify it against release history.

A tag-triggered build considers only tags pointing at its exact checkout. If
there are several, it selects the one with the numerically largest `N` and fails
if that largest number is tied. Only that selected tag's workflow publishes the
GitHub Release. Rerunning a workflow reuses the same version. CI shallow-fetches
release tag tips at depth 1 rather than downloading Git history.

The selected tag produces these values:

- Google Play and F-Droid: `versionName=X.Y.0`, `versionCode=N`.
- iOS and macOS: `CFBundleShortVersionString=X.Y.0`, `CFBundleVersion=N`.
- Microsoft Store packages, when packaging is configured: `Identity.Version=X.Y.N.0`.

An official F-Droid source-build recipe must pass the same `--build-name` and
`--build-number` values rather than relying on the development fallback.

## Note

flutter does not like dashes in the parent folder name


Copyright K3 Engineering
SPDX-License-Identifier: GPL-3.0-only