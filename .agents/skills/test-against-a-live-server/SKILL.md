---
name: test-against-a-live-server
description: Run marfa-swift's live tests on this Mac against the marfa release that core.pin names. Fetches and verifies the release's marfa-server and marfa, boots a throwaway server, runs the tests and stops it. Use when a change touches syncing, sign-in, folders, MarfaAPI or anything else a test skipped for lack of a server covers.
---

# Test against a live server

Run these from the repository root, in one shell. `scripts/core.sh` must have run without `MARFA_MONOREPO` or `MARFA_CORE_LOCAL`, so that `.build/marfa` holds marfa at the pin.

1. Fetch the release at the pin. The script verifies it against the release's checksums.

   ```sh
   release="$(mktemp -d)"
   scripts/release-archive.sh "$release"
   export MARFA_SERVER_BIN="$release/marfa-server" MARFA_CLI="$release/marfa"
   export MARFA_MONOREPO="$PWD/.build/marfa"
   ```

2. Boot a server. Assign the output before you evaluate it, because `eval` of a failed boot's empty output succeeds. Name the env file first, so a boot that fails partway can still be stopped.

   ```sh
   export MARFA_SERVER_ENV="$release/server.env"
   server_env="$("$MARFA_MONOREPO/core/scripts/server-up.sh")" && eval "$server_env"
   export MARFA_API_URL="$MARFA_TEST_URL" MARFA_API_KEY="$MARFA_TEST_KEY"
   ```

3. Raise the limit on `/keys` requests. Every live test shares one key, and the whole suite passes the default limit.

   ```sh
   MARFA_NO_KEYCHAIN=1 "$MARFA_CLI" config set rate_limit_keys_requests 1000000
   ```

4. Run the tests. With `MARFA_LIVE_REQUIRED` set, a missing server or `MARFA_CLI` fails instead of skipping.

   ```sh
   MARFA_LIVE_REQUIRED=1 swift test --disable-keychain
   ```

5. Stop the server, whether or not the tests passed, then remove the folder in `$release`.

   ```sh
   "$MARFA_MONOREPO/core/scripts/server-down.sh" "$MARFA_SERVER_ENV"
   ```

## When you write a live test

- A test that needs a server of its own uses `OwnServer`, which boots one through marfa's `core/scripts/server-up.sh`.
- The claim test uses `UnclaimedServer`, because `server-up.sh` claims the owner. It drops every `OTEL_` and `MARFA_` variable of the shell, so keep that filter.
- The server is a release build with no test hooks, so no test moves its clock. To make it refuse an access token, revoke the token; to end a grant, revoke the refresh token.
