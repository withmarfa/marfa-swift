---
name: land-a-pull-request
description: Merge your own marfa-swift pull request, from draft to merged. Covers the required checks, the five admin merges that go ahead without waiting for Full CI (including a fix to a red main), pull requests Dependabot opened, and the worktree clean-up afterward. Use when a pull request here is finished and needs to reach main, or when main is red.
---

# Land a pull request

## Merge

1. Get the review the change's risk calls for, and state that depth in **Notes for reviewers**.
2. Mark it ready: `gh pr ready <number>`. This starts the full run, and the roll-up now reports as `Full CI`.
3. Set it to merge: `gh pr merge <number> --squash --auto --delete-branch`. It merges once `Full CI` and `Pull request description` pass.
4. Watch it with `gh pr checks <number> --watch --interval 120`. A shorter interval can use up the account's API limit.

A branch does not need to be up to date with `main`. Update it only for a conflict or for something on `main` it needs.

## Merge without waiting for Full CI

In these five cases, merge with `gh pr merge <number> --squash --admin --delete-branch`, and say on the pull request which case applies:

- **Jobs the change cannot affect.**
- **Check bookkeeping** on a head that passed its full checks.
- **A fix for a red `main` that changes only tests,** once its local quick checks pass.
- **A pull request that failed only because `main` was red.** Once `main` is fixed, it merges when the only failed jobs are the ones `main` broke and its local quick checks pass. Do not rebase it and run everything again.
- **A clean update from `main` of a head that passed `Full CI`.** Cancel the run the update starts, and check that `git diff origin/main...HEAD` shows the same change as before the update.

GitHub merges no draft, so mark a draft ready and cancel the run that starts (`gh run cancel <run>`) first. Afterward, watch the merged commit's runs on `main`, and fix `main` forward if one fails.

**A change to data, access, the core pin, a migration or a release waits for `Full CI` to pass,** except for a clean update from `main` of a head that already passed it.

## A pull request Dependabot opened

CI holds every run Dependabot starts: its jobs are skipped, `Full CI` stays expected, and nothing merges untested.

- To check it, run `gh pr ready --undo <number> && gh pr ready <number>`, or push a commit to its branch. A rerun of a held run stays held.
- Do not close and reopen it: closing makes Dependabot drop the update.

## Afterward

1. Remove the worktree with `git worktree remove .claude/worktrees/<name>`, then its branch with `git branch -D <branch>`, because git sees a squash-merged branch as unmerged. If git refuses a removal, report it rather than forcing it.
2. Run `git pull --ff-only` on `main`.
