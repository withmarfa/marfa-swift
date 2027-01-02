# marfa-swift

The Swift SDK for Marfa: Swift types, `async` calls, change streams and typed errors over `MarfaCore`, the Rust engine from `withmarfa/marfa` that every native client embeds. The core does the networking, storage and syncing.

- **The package exposes every operation an app may be granted,** owner tasks included, because no app may hold a power that another app lacks.
- **Marfa sends nothing about itself until its owner sets where.** Shipped code here carries no vendor token, name or dependency, and no reporting code. `scripts/check-vendor.sh` fails on a vendor's name. An exception is an exact path in `scripts/vendor-allowlist.txt`, with its reason.

## Where things are

- `Sources/Marfa/`: the main product, which holds the connection, the working copy, the queue of writes, sign-in and folders.
- `Sources/MarfaAPI/`: calls the server directly, only for what the core cannot do, such as registering a type.
- `Sources/MarfaTesting/`: the in-memory copy that apps and this package test against.
- `Sources/MarfaInstall/`: installs and runs Marfa and the connector host on a Mac.
- `Sources/MarfaIcons/` and `Sources/MarfaBrandIcons/`: the artwork for type icons, and for brand icons.
- `Sources/MarfaCore/`, `Sources/MarfaTypes/` and `Sources/MarfaAPI/Generated/`: generated from the pinned marfa commit.
- `generator/`: makes the wire types and the API client from marfa's `openapi.json`.
- `Examples/MarfaSample/`: the sample app. Run `xcodegen generate` in that folder to make its project, which Git ignores.
- `.agents/skills/`: the procedures, which are `land-a-pull-request`, `move-the-core-pin` and `test-against-a-live-server`.

## Commands

Build the core first. It needs the Rust toolchain and Node.js 26 or later.

```sh
scripts/core.sh                               # the core at core.pin, and every generated source
swift build --disable-keychain
swift test --disable-keychain                 # add --filter <suite or test> to run some
scripts/lint.sh                               # before every push
```

- Without `--disable-keychain`, SwiftPM reads github.com credentials from the login keychain and can raise a dialog.
- `scripts/core.sh` fetches the pinned commit into `.build/marfa`. That folder is a build input: never edit, branch or commit there. To build from a clean marfa checkout that is already at the pin, set `MARFA_MONOREPO=<checkout>`.
- **To build against unreleased marfa work,** run `MARFA_CORE_LOCAL=<marfa checkout> scripts/core.sh`, on any branch and with uncommitted changes. Never commit what that run regenerates. Run `scripts/core.sh` without the variable to put the sources back.
- Tests that need a server are skipped by name without one. To run them, use the `test-against-a-live-server` skill.
- No pull request builds the package in Release, so a fault that only Release shows stops a release. To check first, run `swift build --disable-keychain -c release --product Marfa`.

## Generated sources and the pin

- **Never edit generated sources by hand:** the three folders above, and the icon lists and catalogs in `MarfaIcons` and `MarfaBrandIcons`. CI fails when any of them differs from what the pin generates.
- **`core.pin` names the commit of a published marfa release,** never a commit between releases. It stays a full commit SHA, because the scripts and workflows read it as one.
- A workflow moves the pin after each marfa release, and releases the package when that merges. To move it by hand, or when a bump fails, use the `move-the-core-pin` skill.
- **A list of words in the generated types is open:** a word that the server adds decodes as `.other`. Two kinds stay closed, and `generator/lists.mjs` says why: a refusal's `error.code`, and a one-word list that tells the members of a union apart.
- After a change to `LucideSymbols.swift`, run `scripts/icons.mjs`.

## Rules for the products

- **Swift 6 language mode everywhere but `MarfaCore`,** because the generated glue is not Swift 6 clean.
- **`MarfaError.fixedText` never includes a value that the error carries,** because an app may send it to its own reporting tool, and a value can hold a person's words. Give a new case a fixed type and sentence. A server code passes only through `FixedErrorText.isCode`.
- **Install a plugin with `Server.install(pluginBundle:)`,** never the generated `installPlugin`, which encodes the bundle again and so changes the SHA-256 that the server records as the plugin's `fingerprint`.
- **`PluginRelease` reads a release the way `marfa plugins install` does.** Hold a change to the statements `cli/plugins-install-*` and `cli/plugins-address-*` in marfa's `conformance/spec/cli.md`.
- **`ProofDownload` is the only code that downloads a release's proof,** for `PluginRelease` and `MarfaInstall` alike, so both try again after the same failures and within the same limits.
- **`MarfaIcons` never depends on `MarfaBrandIcons`,** so an app that leaves the brand artwork out ships none. An app hands it over with `MarfaBrandIcons.register()`.

### `MarfaInstall`

- It is macOS only: every source sits inside `#if os(macOS)`, so the product builds to nothing for iOS.
- It runs the install scripts and the command lines that marfa and withmarfa/plugins publish, and never reimplements them.
- **Nothing runs before its release is checked.** The DocC on `InstallConfiguration.requireReleaseProof` states what is checked and what is trusted. Turning that setting off covers Marfa's own install only. The connector host has no way past a proof that cannot be fetched, because its script downloads the same proof itself and refuses without it.
- Every download goes through `FileFetcher`, which caps its size.
- Every path, the install name and the port come from `InstallConfiguration`, so that a test or a Debug build never touches a Marfa that the person runs. `LocalMarfa` looks for one in other folders only while `serverFolder` is the default.
- **No `LocalMarfa` call chooses the Marfa it acts on.** Each takes the `FoundMarfa` that the person was shown, checks with `target` that it is still what is there, and runs that Marfa's own programs.

### `MarfaTesting`

- **It is not a second engine.** A call or an input that the fake cannot match exactly and cheaply throws `FakeCopyError.unsupported`.
- Each source is one `#if DEBUG` block with no code outside it, because an app's Release build compiles the product.

## Tests

- Use Swift Testing, not XCTest: CI reads its verdict from Swift Testing's event stream.
- **An offline test of a supported public call** goes in `Tests/MarfaBehaviorTests` with `@Test(arguments: CopyKind.allCases)`, and passes on both the real copy and the fake. If the fake cannot match, narrow what it supports rather than weaken the test.
- **A test that needs a reopened store, a damaged file, hydration or a server** goes in `Tests/MarfaTests`.
- **No test reads or writes the login keychain or raises a dialog.** A test that keeps a key uses `inIsolatedKeychainAsync`, or `MemoryKeychain` from `MarfaTesting`. CI compares the login keychain only under the tests' own service, and nothing checks a local run.
- **Every file a test makes goes in `TestRun.folder`,** never straight in the temporary directory, because the next run sweeps the folder of a run that was killed. A test that needs a short path for a socket makes its own folder in `/private/tmp` and removes it.
- **Folder tests never touch the Mac's own folder registry.** They set `MARFA_FOLDER_REGISTRY` before any folder call reads it, as `FolderFixture` does.
- **`LiveLocalMarfaTests` installs for real.** It runs only when `MARFA_INSTALL_TEST_ROOT`, `MARFA_INSTALL_TEST_NAME` and `MARFA_INSTALL_TEST_PORT` are set. Never point them at `~/.local/bin` or `~/marfa-server`.

## Working here

- American English in code, comments, commits and prose.
- Removed means gone: no shims, aliases or compatibility paths.
- No personal details of any machine or person: no absolute paths, hostnames, account names or credentials.

## Getting work to `main`

- Make worktrees in `.claude/worktrees/`: `git worktree add .claude/worktrees/<name> -b <branch> origin/main`.
- Use scoped Conventional Commits, such as `feat(package):` or `fix(ci):`.
- Work reaches `main` only through a pull request from a feature branch. Never push `main`.
- Open a pull request as a draft, with the sections **Summary**, **Changes**, **Testing**, **Notes for reviewers** and **Checklist**. Fill in the first three and tick every box honestly, or the required check `Pull request description` fails.
- A draft runs only the quick Linux jobs. Marking it ready, and every push after, runs everything the change can affect. The required checks are `Full CI` and `Pull request description`.
- Getting finished work to `main` comes first. Update a branch only for a conflict or for something on `main` it needs.
- When `main` is red, fix it first, in one small pull request: a red `main` fails the checks of every open pull request.
- A session merges its own pull request once the review its risk calls for is done, with that depth stated on the pull request: squash, branch deleted. It waits for the required checks, except in the five admin-merge cases the `land-a-pull-request` skill lists. A change to data, access, the core pin, a migration or a release waits for `Full CI`, except for a clean update from `main` of a head that already passed it.
- **Never merge a change to `.github/workflows` while a release runs.** Look first with `gh run list --workflow release.yml --limit 3`; a pin bump that merges starts a release within a minute. GitHub refuses the release's tag when a workflow file on `main` no longer matches the release commit's, and it refuses only at the end, more than an hour in.

## CI

- `scripts/ci-changes.sh` decides whether a change runs `Build + test`, the only macOS job on a pull request. A path it does not name runs the job.
- **Keep the roll-up job's name `Draft CI` on a draft,** so that `Full CI` stays expected and blocks a merge. A skipped job counts as passed.
- A test that fails is run once more. One that then passes does not fail the run, and the job summary names it as flaky: fix it.
- `CodeQL` is not a required check, so auto-merge does not wait for it. Unless the change is documentation alone, wait until it is green before you merge.
- Never cache a Cargo build folder: it evicts the small entries that a run needs. `ci.yml` and `codeql-swift.yml` share the `core-output` cache, so change its paths or key in both.
- Workflows use standard GitHub-hosted runners only, and `xcode-27` is one. Never hold back a push or a check to ration runners. The one exception is the hold on runs that Dependabot starts.

## Versions

- A version is a tag on this repository, where SwiftPM reads it. Each is the previous plus 0.0.1, whatever the change. No one writes a version into a file.
- The session that finishes a logical set of merged work releases it, unless its brief says not to: `gh workflow run release.yml --ref main -f dry_run=false`. Without that input, the run builds and checks the release and publishes nothing.
- The tag points at a commit on top of `main`, on no branch, whose only change points the binary target at the release's archive. `main` keeps the local path.

## Writing

- Public prose (README, docs, issues, pull requests) follows the Google developer documentation style guide, with docs organized by Diátaxis: tutorials, how-to guides, reference and explanation kept apart.
- Words people read in an app follow the Writing section of Apple's Human Interface Guidelines, with the Apple Style Guide for terms.

## Comments

The code is the source of truth. Code that reads well matters more than explanation around it. A comment says only what the code cannot, and when in doubt, it goes.

A comment stays for these four reasons only, each in as few lines as it needs:

1. **A constraint from outside:** a platform, library or protocol behavior we cannot change. Check the claim for the version in use before you write it (the SDK's `.swiftinterface`, current docs or a quick test), and name the version or link the source. A claim that cannot be settled cheaply is not written, unless it guards working code. Then one line says what not to replace that code with, and the claim goes to an issue.
2. **A trap the code cannot carry:** an ordering, a lock, a retry, a wait or a workaround that a competent agent reading only the code would "fix" and break. Try a name, a type, an assertion or a test first. In tests, this includes why a wait, an isolation or a sentinel is needed, and the witness of a test that asserts absence.
3. **Public DocC:** the only documentation app developers get. Each doc is a one-line summary, then a refusal or a non-obvious condition a caller needs. A name that says everything gets no doc. This package owns the Swift copy of public API text: keep it true against the core at `core.pin`. `internal`, `package` and `private` items get no doc comment; a trap there is a plain `//` line.
4. **A comment a tool requires,** such as a lint suppression with its reason.

Everything else has a better home, and one fact lives in one place:

| What | Where |
| --- | --- |
| What the code does | The code: names, types and structure |
| What must stay true | A type, an assertion or a test |
| What Marfa promises | The contract, in withmarfa/marfa's `conformance/spec/` |
| Why it was built, and what is left to do | The issue |
| How a change was made, and a reviewer's question answered | The pull request and its commits |
| A convention or trap across the repository | This file |

So never: narration or restating, history ("previously", "no longer", "used to"), our issue numbers, people, `TODO` or `FIXME` (file an issue), a paragraph where one line does, or text repeated between a type and its members. Fix the text of a generated source where it is generated, in withmarfa/marfa.

`scripts/check-comments.sh` catches some of this in added lines, and a DocC paragraph of more than four lines. Review holds the rest.

## Code Review Rules

Report only a real problem: one that breaks the issue's acceptance criteria, a rule written in an instruction file (quote it) or correctness, and say how it fails: the input, state or step, and what goes wrong. If you cannot say how it fails, it is not a finding. Leave formatting, lint and anything CI catches to CI, and skip any convention that is not written down. Check the whole tree, not only the diff, and name each finding by the check it breaks.

- **Done.** The acceptance criteria are met, the change was run for real in the conditions it will meet and not only compiled, new behavior has a test that was seen failing first, and what the pull request claims is true. A test that asserts absence has a witness: the same path with the condition removed produces the thing.
- **True.** A comment, doc, instruction file or contract statement the change touches or leaves untrue is a finding, fixed in the same change. New prose follows the standard under Writing for its kind. A claim of completeness ("all callers updated") is checked by searching, not accepted.
- **Comments.** A comment that Comments bans is a finding, and so is an explanation added to answer a review: the answer belongs in the pull request. So is a cut comment that guarded a trap, an outside constraint or a condition a caller needs.
- **Nothing left behind.** Dead code, shims, old names and references to removed things.
- **Every path.** A permission, check or interpretation of a value holds at every operation, including one the change adds, and in every copy of the logic: the server and the working copy, a fallback, a retry. Nothing is exempted by a name or field someone else controls.
- **Check and write are one step.** A decision is made on the state the write commits, with no wait, retry or asynchronous boundary between. Intent kept for a retry is captured, unchangeable, when it is sent, and announcements follow the order the writes were admitted.
- **Report only what is known.** Success, absence, completeness and current authority are claimed only on evidence that proves them: a refusal does not prove a write never committed, an old receipt does not prove present access, a partial snapshot is not a full inventory. A failure is not cleared by an unrelated operation.
- **Keep what people made.** A refused, failed or uncertain write is kept where the person can get it back, never dropped or rolled over newer work. Clean-up acts only on what it proved gone, and an edit keeps every byte it did not mean to change.
- **Real conditions.** Real clocks and dates, number ranges across languages and SQLite, runtime limits, slow or absent peers, untidy input, other platforms and file systems. One bad item, slow peer or hiccup stays contained and never takes down the batch, the folder or the job.
- **Flaky tests.** An unexplained flaky test is a finding: reproduce it, or say exactly why it cannot recur.
- **Nothing leaves by default.** A change that makes anything leave the owner's machine with no destination set, or that adds a vendor name, token, setting or dependency to product code outside the vendor check's allowlist, is a defect.

Mark a finding blocking when it changes how Marfa behaves or breaks a criterion or rule, and a quick fix when it is a name, a stale reference or a wrong count. Keep a problem that was there before the change apart from findings against it, and list it only if it is clearly wrong and would keep coming up.
