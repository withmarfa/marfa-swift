---
name: move-the-core-pin
description: Move marfa-swift's core.pin to a marfa release by hand, or repair an automatic pin bump that failed or whose checks are red. Regenerates the glue, wire types, client and icons, and releases the package. Use when the package must move to a new marfa release, when a "chore(package)" bump pull request is stuck, or when the issue "Nightly failed: Bump the core pin" is open.
---

# Move the core pin

`pin-bump.yml` does this without you. It runs daily, and when marfa's release automation starts it. It moves the pin to marfa's newest published release on the branch `automation/core-pin`, regenerates, builds, and opens a pull request that merges itself once its checks pass. `pin-bump-release.yml` then releases the package.

To start it yourself, run `gh workflow run pin-bump.yml --ref main -f dry_run=false`. Without that input it is a dry run that pushes nothing.

## Before you move it by hand

Look for an open pull request that changes `core.pin`. An open one stops the next automatic bump, so fix that one or close it; never open a second.

## When a bump is stuck

- **The pull request is open and its checks fail.** Fix it on `automation/core-pin`, so that merging it still starts the release.
- **No pull request, and the issue `Nightly failed: Bump the core pin` is open or has a new comment.** The run's log says which step failed. If the package did not build against the new core, move the pin by hand and fix the package in the same change. If `scripts/icons.mjs` says that the table names icons the release does not have, move the pin by hand and correct `Sources/MarfaIcons/LucideSymbols.swift` in the same change.

## Move it by hand

1. Write the full commit SHA that the release's tag points at to `core.pin`. For an annotated tag that is the peeled `^{}` line:

   ```sh
   git ls-remote https://github.com/withmarfa/marfa 'refs/tags/v<version>' 'refs/tags/v<version>^{}'
   ```

2. Run `scripts/core.sh`, and commit everything it regenerates.
3. If the release changed marfa's icon lists or the icon releases they name, run `scripts/icons.mjs` and commit what it writes. `MarfaIconTests` and `MarfaBrandIconTests` fail until you do.
4. Run `swift build --disable-keychain` and `swift test --disable-keychain`. A new core call stops the build until `InMemoryCore` implements it, and a new `MarfaError` case until `fixedText` names it.
5. Open the pull request as `chore(package): move to marfa v<version>`. It waits for `Full CI`.
6. If it merged from any branch but `automation/core-pin`, start the release yourself: `gh workflow run release.yml --ref main -f dry_run=false`.

## If you change the workflows

- The job that builds runs code this repository does not control. It holds no secret, saves nothing to the Actions cache, and hands its change on as a patch.
- The job that opens the pull request refuses a patch that touches anything but the pin and the generated sources, which `scripts/pin-bump.sh check` lists. It uses the WithMarfa Bot app's token, because the checks on a pull request that the GitHub token opens wait for approval.
