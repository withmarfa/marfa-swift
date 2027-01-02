# Marfa Swift SDK

[![Latest release](https://img.shields.io/github/v/release/withmarfa/marfa-swift)](https://github.com/withmarfa/marfa-swift/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/withmarfa/marfa-swift/ci.yml?branch=main&event=push&label=CI)](https://github.com/withmarfa/marfa-swift/actions/workflows/ci.yml?query=branch%3Amain)
[![License](https://img.shields.io/github/license/withmarfa/marfa-swift)](./LICENSE)

> **Early project.** Marfa is at version 0.0.x. Things will change without notice, and nothing is stable yet.

The Swift SDK for [Marfa](https://github.com/withmarfa/marfa), a home for your personal data that you run yourself. It lets an iOS or macOS app work with a Marfa instance.

An app built on it keeps a working copy of its data on the device. The app reads from the copy with or without a connection, queues its writes until it can send them, and follows changes from the instance. The SDK gives Swift types, `async` calls and typed errors over Marfa's Rust core, which does the networking, storage and syncing.

## Where the SDK stops

- **Marfa decides what things mean**: an item's name and preview, what a link points to, whether an edge is allowed and what a filter matches. The SDK passes on the core's answers, so every app agrees.
- **The SDK does what every Swift app needs**: keeping the copy in step, retrying with back-off, sorting errors into kinds, replacing a refused copy, keeping keys, reading dates and drawing icons.
- **Your app decides the rest**: its screens, its words, and choices such as what to call an item with no name.

## Add it to an app

The SDK supports iOS 27 and macOS 27, and builds with Xcode 27 on a Mac with Apple silicon.

In Xcode, choose **File** > **Add Package Dependencies**, enter `https://github.com/withmarfa/marfa-swift`, set **Dependency Rule** to **Exact Version**, and enter the [latest release](https://github.com/withmarfa/marfa-swift/releases/latest). In a `Package.swift`:

```swift
.package(url: "https://github.com/withmarfa/marfa-swift", exact: "<latest release>"),
// in your target's dependencies:
.product(name: "Marfa", package: "marfa-swift"),
```

Replace `<latest release>` with the version of the latest release. Each release is built against one Marfa release and carries its core already built, so your app needs no Rust toolchain. Move to a new SDK version, and the server release it pairs with, on purpose. Read the [release notes](https://github.com/withmarfa/marfa-swift/releases) before you update: any release can change a call.

A Mac app that sets up Marfa on its own Mac also adds the `MarfaInstall` product, which runs Marfa's install script and command line. It builds only for macOS, so in a multiplatform target add it with a platform condition:

```swift
.product(name: "MarfaInstall", package: "marfa-swift", condition: .when(platforms: [.macOS])),
```

### Use the Marfa that's already on the Mac

Call `LocalMarfa.status()` before you offer to install. It finds a Marfa that someone set up in Terminal, in a folder of their own or with Homebrew, and gives a `FoundMarfa` that says where it is, its release, the program that runs it and whether Homebrew owns that program.

A Mac can have several, such as a server someone uses and one they're trying. Pass the `FoundMarfa` you show to each call that acts on it, such as `stop(_:)` or `remove(_:)`, and to `status(showing:)` when you look again. When it isn't what's there anymore, the call changes nothing and throws `InstallFailure.Kind.marfaChanged`: call `status()`, and show the person what it gives.

- `install()` changes nothing when a Marfa is there, and throws `InstallFailure.Kind.alreadyInstalled` with what it found.
- A LaunchAgent whose folder is gone throws `installMissing`. The folder can be on a disk that isn't connected, so offer both ways on: connect the disk and look again, or set up a new Marfa with `install(passingOver:)`, which takes each missing one that you showed the person.
- To move it to a newer release, call `installPrograms(for:)` and then `upgrade(_:)`.
- When Homebrew owns the programs, `installPrograms(for:)`, `upgrade(_:)` and `remove(_:)` change nothing. They throw `ownedByHomebrew` with the command for the person to run.

`remove(_:)` keeps the data, and its report's `keptFolder` says where. Keep that folder, and set `InstallConfiguration.serverFolder` to it to install again with the same Marfa. With the default folder, `install()` starts a new, empty Marfa when the first one was in another folder.

The kept Marfa also keeps its name, and a name belongs to one service. While a Marfa in another folder has that name, each call on the kept one changes nothing and throws `nameInUse` with the other folder. `install()` in the kept folder refuses too, with `nameInUse` or, in the default folder, `alreadyInstalled`. To have both, give the new Marfa its own `InstallConfiguration.name` when you install it.

In a test or a Debug build, set `InstallConfiguration.serverFolder` to a folder of your own. `LocalMarfa` then looks in that folder alone.

### What MarfaInstall checks before it runs a script

`MarfaInstall` runs the install script that each release publishes as one of its files: `marfa-<version>-install.sh` for Marfa and `install-host.sh` for the connector host. It runs nothing until it has checked what it downloaded.

- **Checked:** the release's Sigstore proof of origin, which must show that the repository's release workflow made the release from its `v<version>` tag. The package checks it with the device core, so the Mac needs neither the GitHub CLI nor `cosign`. It then checks the release's checksum file against the proof, and the install script against the checksum file (Marfa) or the proof (connector host). The script checks the archive against the same checksum file.
- **Trusted:** Sigstore's public-good trust root, as built into the core; GitHub Actions as the identity provider; the repositories' protected `v*` tags; each repository's release workflow at the tag; GitHub's answer to which release is the newest, when your app doesn't set one; and the package and your app. GitHub's download servers and the network aren't trusted.

A proof that doesn't hold always stops the install with `InstallFailure.Kind.proofFailed`, whatever `InstallConfiguration.requireReleaseProof` says. So does a release with no proof to check: GitHub answers 404 or another 4xx, other than 408 and 429, for the proof file, or serves an empty file, one over its size cap, or one that isn't a single Sigstore bundle. Every release the package can install is published with its proof, so a release without one isn't what its workflow made. The package refuses a connector host release before 0.0.43, the first published with both its install script and its proof, before it downloads anything.

A proof that names a key or a format this version of the package doesn't know stops the install with `proofOutdated`, and a plugins release with `PluginReleaseError.proofOutdated`. Whether the release's workflow made it isn't known then: Sigstore may have added a key, and a forged proof can name an unknown one too. There's no way past it, so ask the person to update your app.

The package tries to fetch the proof up to three times, within 90 seconds, when there's no connection, the request times out, or GitHub answers with a rate limit or a server error. A proof that still can't be fetched stops the install with `proofUnavailable`. For the connector host there's no way past that, so your app checks again later.

For Marfa's own install, `requireReleaseProof` decides, and it's on by default. Your app can ask the person whether to go on, and run the install again with it off. That install runs a script nothing proves, as GitHub's download servers served it: the package checks the script only against the release's own checksum file, from the same servers, and reports a `LocalMarfa.Progress.warning` that says so. The script's own check with the GitHub CLI or `cosign` adds nothing, because the unchecked script runs it.

Checking the connector host is a step of its own. Call `LocalConnectorHost.checkRelease()` first, then make the one-time link, and then call `install(_:link:)` with the release it returned, so a release that fails its check never uses up a link. The release holds the script that was checked, and the install downloads neither the script nor the proof again.

`LocalConnectorHost.installBridge()` and `removeBridge()` have the connector host install, update and remove the Apple bridge, and `status()` reports it. The host downloads and checks the bridge itself. A host older than 0.0.72 throws `hostTooOld`: call `update()`, then try again. There's one bridge for each account on a Mac, so these calls change the person's own bridge even with a test home folder set.

The SDK's enums are exhaustive. Switch over them without `@unknown default`, so a case a later release adds stops the build at each switch that must handle it. A word that a server newer than your build adds to a list in `MarfaTypes` arrives as the list's `.other` case, which holds the word.

The core is built for Apple silicon only. Set **Excluded Architectures** to `x86_64` in your app target, for **Any iOS Simulator SDK** in an iOS target and for every SDK in a Mac or multiplatform target, as the sample app does, or some builds fail to link.

## Documentation

- [Swift SDK](https://docs.marfa.so/reference/swift-sdk): the reference, with the products, the working copy, items, files, the queue, views, folders, sign-in, errors and testing.
- [Build an app with Swift](https://docs.marfa.so/build/swift-app): a tutorial that builds a SwiftUI app for iPhone and Mac.
- [Working copies](https://docs.marfa.so/build/working-copies): how an app keeps a working copy and sends its changes.

The server, the core and the contract are in [withmarfa/marfa](https://github.com/withmarfa/marfa).

## Work on the SDK

Build the pinned core first. It needs the Rust toolchain and Node.js 26 or later.

```sh
scripts/core.sh
swift build
swift test
```

- `MARFA_CORE_LOCAL=<marfa checkout> scripts/core.sh` builds the core and the generated sources from your own marfa checkout, on any branch and with uncommitted changes, instead of the pin. Don't commit what it regenerates: run `scripts/core.sh` without the variable to restore it.
- `scripts/lint.sh` runs the format check.
- `Examples/MarfaSample` is a SwiftUI sample app. Run `xcodegen generate` in that folder to make its project.
- [`AGENTS.md`](./AGENTS.md) holds the rules for working in this repository.

### Icons

`Sources/MarfaIcons/LucideSymbols.swift` maps each Lucide icon to an SF Symbol, checked by hand. `scripts/icons.mjs` regenerates the icon lists and the artwork from the icon sets the pinned Marfa release names. Run it after `scripts/core.sh` whenever the table or the pin changes. The icon licenses are in [THIRD-PARTY-NOTICES.md](./THIRD-PARTY-NOTICES.md).

## License

[Apache License 2.0](./LICENSE)
