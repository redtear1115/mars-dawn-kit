---
name: verify
description: "Verify a MarsDawnKit pull request or change end to end: SwiftPM tests, the three-shard macos-26 test planner, PDF goldens, reverse checks and CI. Use when verifying a change you did not write. Verdict format follows the pr-verify skill."
---

# Verify a MarsDawnKit change

Run commands from the repository root. [CONTRIBUTING.md](../../../CONTRIBUTING.md) explains the build and CI. If the change touches a security boundary, also read the checklist in [SECURITY.md](../../../SECURITY.md).

## 0. Before you start

- Don't verify your own pull request.
- Record the full head SHA (`gh pr view <n> --json headRefOid`) and work on that SHA in your own throwaway worktree. Results don't carry over to a new head.
- Wait for CI. The `changes` job in [ci.yml](../../../.github/workflows/ci.yml) skips the macOS jobs only when every changed file is Markdown outside `README.md`, `Sources/`, `Tests/` and `skill/`. A skipped job is not test evidence.

## 1. Checks that need no Swift build

```sh
python3 .github/scripts/test-shards-test.py   # the shard planner's own tests
ruby .github/scripts/tap-bump-test.rb         # the Homebrew formula editor's tests
.github/scripts/swiftlint-strict.sh           # needs SwiftLint 0.65.1; without it, read the lint check
```

## 2. SwiftPM tests

Needs Xcode 26+ on macOS 26 or later. A build takes several GB in `.build/`: check free space first and remove `.build/` when you are done.

```sh
swift test --no-parallel
swift test --no-parallel --filter 'MarsDawnKitTests\.ScopedFileReaderTests/'    # one suite
swift test -c release --no-parallel --filter 'MarsDawnKitTests\.TableBudgetTests/'
```

- A filter that matches no test can still succeed. Read `Test run with N tests in M suites` and require N above 0.
- Pull requests run only the suites in `RELEASE_SUITES` (ci.yml) in release. Stack depth and timing limits depend on the configuration.
- For a CLI change, also export a document with the built tool:

```sh
swift build --product marsdawn
"$(swift build --show-bin-path)/marsdawn" export examples/sample.md -o /tmp/sample.pdf --json
```

`marsdawn open` needs the MarsDawn app, so this repository's CI does not cover it end to end.

## 3. The three debug shards (macos-26)

CI splits the debug pass with [test-shards.py](../../../.github/scripts/test-shards.py). To check that the shards cover every test exactly once:

```sh
swift build --build-tests
swift test --skip-build --list-tests > /tmp/all-tests.txt
python3 .github/scripts/test-shards.py check --list /tmp/all-tests.txt --shards 3 \
  --weights .github/test-shards/weights.txt --own-process '^MarsDawnExportTests\.PDFCorpus'
```

In a CI run, check the logs as well as the green tick:

```sh
gh run view <run-id> --log | grep -E 'union == list|as planned'
```

Each shard prints `union == list, no overlap: verified` and `ran X tests in Y suites, as planned` for each process it ran. The three main processes plus the PDF corpus process (on one shard) must add up to the list totals. The planner accepts only flat swift-testing suites (`Module.Suite/test()`): XCTest, nested suites and file-level `@Test` functions fail the plan step.

## 4. PDF goldens

```sh
MARSDAWN_PDF_GOLDENS=1 swift test --no-parallel --filter PDFCorpus/golden
```

- Without `MARSDAWN_PDF_GOLDENS=1` the golden test is skipped, so a green run says nothing about goldens.
- CI compares the macOS 26 goldens only, in the `ios` job. macOS 27 goldens are compared by hand on a Mac running 27.
- Never set `MARSDAWN_UPDATE_GOLDENS` while verifying: it re-records what you are meant to check.

## 5. Reverse check

Show that the test can fail:

1. Run it green on the target SHA.
2. In your throwaway worktree, undo the fix and keep the tests. Rerun: the expected assertion must turn red. For goldens, change one text line in a `Tests/MarsDawnExportTests/Goldens/macos-<major>/*.txt` file.
3. Restore, rerun green, commit nothing.

A test that stays green with the fix removed did not test it. For a documentation change, break one link or path in a scratch copy and confirm your check reports it.

## 6. Checks on GitHub

`gh pr checks <n>`. The ruleset on `main` requires `test (macos-26)` and `ios`; `lint` and the other checks should be green too. `test (macos-26)` passes when all three shards and the release pass do, or when a documentation-only change skipped them. A cancelled or abandoned job is not evidence: rerun it.

## 7. Verdict

Follow the `pr-verify` skill for the verdict, problem levels and comment format (a user-level skill, not part of this repository). Without it:

| Verdict | When |
|---|---|
| CONFIRMED | Every acceptance item has evidence, CI is green, the reverse check went red |
| REFUTED | An acceptance item fails, or the change has a real defect |
| INCONCLUSIVE | Something needed could not run; say what and who can run it |
