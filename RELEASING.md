# Releasing MarsDawnKit and the `marsdawn` CLI

The app ships through the Mac App Store. This repository ships the Swift package and the free
`marsdawn` command-line tool, and the tool reaches people through the Homebrew tap
[`redtear1115/homebrew-tap`](https://github.com/redtear1115/homebrew-tap):

```sh
brew tap redtear1115/tap
brew install marsdawn
```

There is no cask. The app ships only through the Mac App Store and has no direct download, so there
is nothing a cask could install.

## 1. Bump the version in the source

`marsdawn --version` prints `MarsDawnCLI.version` from
[`Sources/marsdawn/Version.swift`](Sources/marsdawn/Version.swift), and the formula's `test do`
block asserts it equals the formula's own `version`. They have to match, so the bump is part of
the release, not an afterthought.

SwiftPM gives a target no way to read the package's tag, and Homebrew builds from a source
tarball that carries no git metadata, so the number cannot be derived at build time. It is a
constant, and a release bumps it by hand.

```sh
# edit Sources/marsdawn/Version.swift so version == the tag you are about to cut
swift test --no-parallel
swift test -c release --no-parallel
```

## 2. Tag

The tag is the bare version, with no `v`, because the formula's `url` interpolates it and Homebrew
compares it against `version`.

```sh
VERSION=$(sed -nE 's/^[[:space:]]*static let version = "([0-9]+\.[0-9]+\.[0-9]+)"[[:space:]]*(\/\/.*)?$/\1/p' Sources/marsdawn/Version.swift)
if [ -n "$VERSION" ] && [ "$(printf '%s\n' "$VERSION" | wc -l)" -eq 1 ] \
   && printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "Tagging $VERSION" && git tag "$VERSION" && git push origin "$VERSION"
else
  echo "Version.swift must have exactly one 'static let version = \"X.Y.Z\"' line; got: '$VERSION'. Nothing tagged." >&2
  unset VERSION
  false
fi
```

The check refuses an empty value, more than one matching line, and anything that isn't `X.Y.Z`. If
`git tag` fails, `git push` doesn't run. A failure prints the reason and leaves your shell open.

Tags are immutable. A mistake gets a new patch tag, never a moved one.

Pushing the tag runs CI against the tagged tree, including a job that builds the CLI and fails if
`marsdawn --version` doesn't print the tag's own name. Confirm that run passes before publishing:
everything after this point -- the checksum, the formula, the bottle -- is built on the assumption
that the tag is right, and 0.4.0 reached users reporting `0.3.0` because step 1 was skipped and
nothing between here and `brew install` compared the two.

Pushing the tag normally starts the **tap bump** workflow, which takes the archive checksum,
updates the formula, and opens a draft tap PR (steps 3, 4, and opening the PR in step 6). The draft
PR can appear while tag CI is still running. Confirm that the kit's tag CI passes in step 2, run
the checks in step 5, and follow step 6 for tap checks, independent verification, and publishing.

If automation fails, use the manual steps below or rerun the workflow with the same tag:

```sh
gh workflow run tap-bump.yml -R redtear1115/mars-dawn-kit -f tag=<tag>
```

If the tap branch already exists, the run fails. Use that branch's PR. If it has none (an earlier
run pushed the branch and then failed), open a draft PR for it by hand.

## 3. Take the archive's checksum

Download exactly the archive the formula will download — GitHub generates it from the tag, and
re-downloading it later must give the same bytes.

```sh
: "${VERSION:?run step 2 in this same shell first}"
curl -fL -o "marsdawn-$VERSION.tar.gz" \
  "https://github.com/redtear1115/mars-dawn-kit/archive/refs/tags/$VERSION.tar.gz"
shasum -a 256 "marsdawn-$VERSION.tar.gz"
```

Use this archive URL and checksum for the formula's source in step 4. Tap CI builds the bottle
separately, and publishing adds its checksum in step 6b.

## 4. Update the formula

In a branch of the tap, edit `Formula/marsdawn.rb`:

- `url`: the tag archive from step 3. Homebrew takes the formula's version from this URL, which is
  what `test do` compares `marsdawn --version` against.
- `sha256`: the checksum from step 3.

Delete the whole `bottle do ... end` block and any `revision` line. Never write a bottle block by
hand. The publish run in step 6b writes the new block.

Leave the install layout alone unless you mean to change it. The binary and its resource bundles
(`*.bundle`: preview page, KaTeX, Mermaid) go into `libexec`, and `bin` gets a `write_exec_script`
wrapper, not a symlink. SwiftPM looks for the bundles beside the path the binary was started from,
and some Swift versions (6.3.3, on the GitHub runner) don't follow a symlink to the real binary,
so a symlinked install crashes on start. Completions are generated from `libexec/"marsdawn"`,
because the wrapper only becomes executable once the install finishes:

```ruby
libexec.install ".build/release/marsdawn", *Dir[".build/release/*.bundle"]
bin.write_exec_script libexec/"marsdawn"
generate_completions_from_executable(libexec/"marsdawn", "--generate-completion-script")
```

## 5. Build, test, audit, and export for real

```sh
brew install --build-from-source redtear1115/tap/marsdawn
brew test marsdawn
brew audit --strict --online redtear1115/tap/marsdawn
```

**`brew test` does not export a PDF.** Its sandbox denies the Mach lookups WebKit needs to start
its helper processes, so the formula's test covers only `--version` and the JSON error contract
(exits 2, 3 and 4). See [homebrew-tap#2](https://github.com/redtear1115/homebrew-tap/issues/2).
Export has to be checked outside the sandbox, with the app out of the picture:

```sh
MARSDAWN_APP_PATH=/nonexistent marsdawn export doc.md -o out.pdf --json   # exit 0, "ok": true
MARSDAWN_APP_PATH=/nonexistent marsdawn open doc.md                       # exit 3
```

Use a document with math, a Mermaid diagram, code and a web image, and look at the PDF. The tap's
CI does the same on a macOS runner for every pull request (step 6).

## 6. Open the tap pull request

If **tap bump** already opened a draft PR, use that PR. Otherwise, push the branch and open a
draft PR against the tap. Its CI (`install-check.yml`) installs the
formula from source on a macOS runner, runs `brew test` and `brew audit`, and exports a real PDF.
Before the PR is published it needs two things: all its checks green (step 6b, item 2), and a
verifier's confirmation of its head commit (step 6b, item 3). The verifier is someone other than
the author of the PR: a person, or a bot that did not write it. Publishing is the owner's call, as
is cutting the tag in step 2. Publish only as described in step 6b. Keep the PR in draft until
`brew pr-pull` closes it. Never mark it ready for review, press **Merge**, run `gh pr merge`, or
enable auto-merge.

CI on the PR shows these checks: `install` (workflow `install-check.yml`), and `test-bot`,
`pour-check (macos-15)`, `pour-check (macos-26)` and `refuses-without-xcode-26` (workflow
`tests.yml`, named "brew test-bot"), plus `bottle-version` (workflow "Bottle version", added in
[homebrew-tap#42](https://github.com/redtear1115/homebrew-tap/pull/42)).

On a PR, `bottle-version` fails if a bottle block's `root_url` doesn't match the version from
`url` and any formula `revision`. An otherwise valid formula without a bottle block passes on a
PR. On `main`, the check also fails if the block is missing. It runs on pushes to `main`, daily
on a schedule, and when manually dispatched on `main`. The publish run pushes with
`GITHUB_TOKEN`, which triggers no workflows, so the daily run covers that push.

## 6b. Publish the bottle

Dispatch the tap's `publish.yml` workflow to publish the draft PR. There is no `pr-pull` label
that publishes. The workflow downloads the bottle from the PR's CI run, uploads it to a release on
the tap, writes the `bottle do` block into the formula, and pushes the commits to `main`.
Merging skips those steps. The tap's "protect main" ruleset blocks branch deletion and
force-pushes, and `bottle-version` is not a required status check. It cannot stop the **Merge**
button.

In this step, `<version>` is the tag from step 2.

1. Check that the draft bump PR updates `url` and `sha256` in `Formula/marsdawn.rb` and removes
   the whole `bottle do ... end` block and any `revision` line.
2. Wait until all six checks are green: `test-bot`, `pour-check (macos-15)`,
   `pour-check (macos-26)`, `install`, `refuses-without-xcode-26`, and `bottle-version`.
   `pour-check` is skipped when a PR changes no formula. If either pour check is skipped on a
   version bump, find out why. Fix any red check before publishing.
3. Read the PR's head SHA, and get the verifier to confirm that commit. Do not press merge. Only
   the commit the verifier confirmed may be published. Set `PR` to the tap PR's number, digits
   only (the number at the end of the PR's URL):

   ```sh
   PR=<the tap PR number>
   HEAD_SHA=$(gh pr view "$PR" -R redtear1115/homebrew-tap --json headRefOid -q .headRefOid)
   echo "$HEAD_SHA"   # must be 40 characters; if it is empty or shorter, stop
   ```

   Give the verifier this SHA. If the PR gets a new commit after the verifier looked, the verifier
   must confirm the new head, and you read `HEAD_SHA` again.
4. Start the publish run with the SHA from item 3. Only someone with write access to the tap can
   start it:

   ```sh
   gh workflow run publish.yml -R redtear1115/homebrew-tap -f pull_request="$PR" -f head_sha="$HEAD_SHA"
   ```

   Always pass `head_sha`. The workflow treats it as optional: when `head_sha` is empty,
   `publish.yml` (the check `if [[ -n "$HEAD_SHA" ]]`) skips the commit check and runs
   `brew pr-pull` without `--head-sha`, so a commit pushed to the PR after verification could be
   published without anyone having looked at it. With it, the run is told which commit to expect
   (`brew pr-pull --head-sha`), which is what `publish.yml`'s header comment says it is for.

   Then watch the run. The workflow is named "brew pr-pull" and its single job is `pr-pull`.
   `gh run list` can still show the previous run for a few seconds after `gh workflow run`, so use
   the run whose start time is just now. `<run id>` is that run's ID:

   ```sh
   gh run list -R redtear1115/homebrew-tap --workflow publish.yml --limit 1
   gh run watch <run id> -R redtear1115/homebrew-tap --exit-status
   ```

   Expected: the run finishes green and `gh run watch` exits 0.
5. Check what the run did. Use the same terminal as item 3, so `PR` is still set:

   ```sh
   VERSION=<the tag from step 2>
   gh release view "marsdawn-$VERSION" -R redtear1115/homebrew-tap
   gh pr view "$PR" -R redtear1115/homebrew-tap --json state,mergedAt
   gh api repos/redtear1115/homebrew-tap/contents/Formula/marsdawn.rb -H 'Accept: application/vnd.github.raw'
   ```

   The release `marsdawn-<version>` should exist and list the arm64 Sequoia bottle. For a normal
   release, the file is `marsdawn-<version>.arm64_sequoia.bottle.tar.gz`. The PR should be `CLOSED`
   with `mergedAt` null because `pr-pull` closes it. The formula on `main` should have a `bottle do`
   block whose `root_url` ends in `/releases/download/marsdawn-<version>` and whose
   `arm64_sequoia` sha256 matches the published bottle. A normal release has no `rebuild` line.

   ```ruby
   bottle do
     root_url "https://github.com/redtear1115/homebrew-tap/releases/download/marsdawn-<version>"
     sha256 cellar: :any_skip_relocation, arm64_sequoia: "<64 hex characters>"
   end
   ```

   In a normal release, `main` still has the previous version when CI builds the bottle. If you
   see a `rebuild 1` line or a file named `marsdawn-<version>.arm64_sequoia.bottle.1.tar.gz` in a
   normal release, tell the owner. Both are expected when recovering from a stale bottle block
   as described below.

6. Check that a user gets the bottle. Run the tap's release pour check, which installs from the
   published tap on macos-15 and macos-26 and asserts that it poured. As in item 4, `gh run list`
   can still show the previous run for a few seconds: use the run whose start time is just now.

   ```sh
   gh workflow run release-pour-check.yml -R redtear1115/homebrew-tap
   gh run list -R redtear1115/homebrew-tap --workflow release-pour-check.yml --limit 1
   gh run watch <run id> -R redtear1115/homebrew-tap --exit-status
   ```

   Expected: both jobs (macos-15 and macos-26) finish green. A red job means the published bottle
   does not pour: stop, and tell the owner with the run link.

   Then, on a Mac with Apple silicon:

   ```sh
   brew update && brew reinstall redtear1115/tap/marsdawn
   marsdawn --version
   ```

   Expect a line starting `==> Pouring` followed by the published bottle filename. For a normal
   release, the line is `==> Pouring marsdawn-<version>.arm64_sequoia.bottle.tar.gz`.
   The `marsdawn --version` command should print `<version>`. If you don't see
   "Pouring" (for example it runs `swift build`, or says 404), something is wrong: don't tell
   anyone the release is out, and tell the owner what `brew` printed.
   If the bump PR was merged by mistake, use the recovery below. The bottle
   is `arm64_sequoia` only, so an Intel Mac gets no bottle (the formula requires macOS Sequoia or
   newer, and Xcode 26 to build).

**If the PR was already merged by mistake.** Check the formula on `main` to choose the recovery.

**(a) The stale bottle block is still present.** The new `url` and `sha256` are on `main`, but
the block points at the previous version's release. `brew install` gets a 404 for the new
version's bottle file. Bump PRs have been merged with the button three times, each time with a
stale bottle block: 0.6.3 ([homebrew-tap#25](https://github.com/redtear1115/homebrew-tap/pull/25)),
0.7.7 ([homebrew-tap#36](https://github.com/redtear1115/homebrew-tap/pull/36), recovered by
[homebrew-tap#37](https://github.com/redtear1115/homebrew-tap/pull/37)) and 0.7.10
([homebrew-tap#40](https://github.com/redtear1115/homebrew-tap/pull/40)).

Open a draft recovery PR that deletes the whole stale `bottle do ... end` block and any
`revision` line from `Formula/marsdawn.rb`. Expect `rebuild 1`, the release file
`marsdawn-<version>.arm64_sequoia.bottle.1.tar.gz`, and a
`==> Pouring marsdawn-<version>.arm64_sequoia.bottle.1.tar.gz` line.

**(b) The bump PR already removed the bottle block.** There is no bottle download to return a
404. Users build from source with Xcode 26, and `bottle-version` fails on `main`. Open a draft
recovery PR with a harmless change to `Formula/marsdawn.rb`, such as adding a comment line, so CI
builds a bottle. This recovery path has not been exercised yet.

For either recovery PR:

1. Wait for all six checks in item 2 above to pass. This run builds the new version's bottle.
2. Do items 3 and 4 above again for the new PR, with `PR` set to the new PR's number. Read
   `HEAD_SHA` again: it may still hold the old PR's commit (same terminal) or be empty (a new
   terminal, or item 3 was never run before the merge), and an empty value makes `publish.yml` skip
   the commit check. Check it with `echo`, get the new head confirmed by the verifier, start the
   run, and watch it until it exits 0.
3. Do items 5 and 6 above. Use the published bottle filename when checking the pouring output.

## 7. Check the weekly install run

`install-check.yml` also runs weekly, so a runner-image change can't break installs unnoticed. But
GitHub turns off scheduled workflows in a public repository after 60 days without activity, and a
tap that only changes at release time can easily go that long. A release is when someone is
looking, so check it now:

```sh
gh workflow list --all --repo redtear1115/homebrew-tap               # "disabled_inactivity" means it stopped
gh workflow enable install-check.yml --repo redtear1115/homebrew-tap  # turns it back on
gh workflow run install-check.yml --repo redtear1115/homebrew-tap     # runs it now against main
```

The same applies to the daily `bottle-version` run (`bottle-version.yml`, added in
[homebrew-tap#42](https://github.com/redtear1115/homebrew-tap/pull/42)): if the list shows it as
disabled, enable it the same way.

## 8. Afterwards

- Update the website's `/cli/` install section and `llms.txt`, in en and zh-Hant, if anything
  about installing changed.
- If the release changes what the tool does, update the tap README's description of the commands.

## Release checklist

1. Check the js-yaml advisories, bump the CLI version, run both test suites, and get the owner's
   authorization to tag. Push the tag and confirm that tagged CI passes.
2. Find the draft tap PR opened by **tap bump**. If needed, take the archive checksum, update
   the formula, and open the draft PR manually using steps 3, 4, and 6. Run the local formula
   and export checks in step 5.
3. Wait for all six tap checks to pass and have an independent verifier confirm the PR head SHA.
4. Get the owner's authorization to publish. Dispatch `publish.yml` with the PR number and
   verified head SHA, then check the run, release, closed PR, and formula on `main`.
5. Run the release pour check and confirm a local reinstall pours. Check the weekly install
   workflow and make any documentation updates from step 8.
6. On a Mac, run `brew update && brew info marsdawn` and compare the printed stable version with
   the released tag. This confirms the version only. Use the pour checks in step 6b to verify the
   bottle pours.

## Setting up the tap bump token

1. [Create a fine-grained personal access token](https://github.com/settings/personal-access-tokens/new).
   Set **Resource owner** to `redtear1115`. Under **Repository access**, choose
   **Only select repositories** and select `redtear1115/homebrew-tap`. Under
   **Repository permissions**, grant **Contents** and **Pull requests** both **Read and write**.
   Leave all other permissions at their defaults. Choose an expiration and record the date,
   then generate the token.
2. Save the token as the Actions secret `TAP_BUMP_TOKEN` in
   [the kit repository's Actions secrets](https://github.com/redtear1115/mars-dawn-kit/settings/secrets/actions/new).
   You can also run the command below and paste the token at the prompt. Never pass the token
   value on the command line.

   ```sh
   gh secret set TAP_BUMP_TOKEN -R redtear1115/mars-dawn-kit
   ```

3. After the next release tag, confirm that **tap bump** opens a draft PR in the tap and that
   the tap checks start automatically.
4. If the token is missing or expired, **tap bump** fails. Follow the manual release steps,
   then create a new token and update the secret.

For a tag push, the tagged commit must contain `.github/workflows/tap-bump.yml`. Manual dispatch
requires the workflow file on `main`.

## Bumping swift-cmark

The node-budget pre-scan (`CMarkDepthScan` in `Sources/MarsDawnKit/MarkdownParsing.swift`) reads
one cmark-gfm internal, `cmark_parser.root`, and stops a document early on a lower bound whose
proof was made by reading swift-cmark 0.8.0's `blocks.c` and `extensions/table.c` (kit #150) and
re-verified for 0.9.0 (kit #179; `0.8.0...0.9.0` changes only `src/html.c` +2/-2 and leaves
`src/blocks.c` and `extensions/table.c` byte-identical). A
different swift-cmark is a different proof: `CMarkVersionPinTests` fails when `Package.resolved`
moves off 0.9.0, and at run time `CMarkInternals.isAudited` turns the early stop off for a
cmark-gfm whose version string, `cmark_parser` layout or probe counts differ. Bumping the pin
(Dependabot opens such PRs) means redoing that audit against the new sources, then updating the
pin test and `CMarkInternals.Fingerprint.audited` in the same change.

## Checking js-yaml advisories before each release

The JSON and YAML tree page (`data.html`, kit #128) runs a vendored js-yaml
(`Sources/MarsDawnKit/Resources/Preview/vendor/js-yaml.umd.min.js`; the version, tarball
integrity and digests are recorded in `LICENSE-js-yaml.txt`). Before every kit release, look the
vendored version up again in both advisory sources, and record the date and result in the
release PR:

```sh
VERSION=5.5.0   # the version in LICENSE-js-yaml.txt
curl -fsS -X POST -H 'Content-Type: application/json' \
  https://registry.npmjs.org/-/npm/v1/security/advisories/bulk -d "{\"js-yaml\":[\"$VERSION\"]}"
curl -fsS "https://api.github.com/advisories?ecosystem=npm&affects=js-yaml@$VERSION&per_page=100"
```

Both must come back empty (`{}` and `[]`). An advisory for the vendored version stops the release
until the owner decides. A newer js-yaml is a new vendoring: download the tarball, check it against
the registry's `dist.integrity`, redo the record, and re-run the direct probes
(`DataDocumentJSYAMLProbeTests`) and `VendoredJSYAMLTests`.
