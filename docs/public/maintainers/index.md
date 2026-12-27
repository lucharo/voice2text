# Maintainers

Use an Apple silicon Mac with Xcode 26. The app build uses only the Python standard library. Contributor checks and research scripts also use uv.

| Task | Command |
|---|---|
| Set up | `uv sync --frozen` |
| Lint | `just lint` |
| Check the scripts and native app | `just check` |
| Test the Swift engine | `swift test --package-path engine` |
| Build the Mac app | `just app` or `python3 scripts/build_app.py app build/Voice2Text.app` |
| Build the docs | `uv run --frozen --only-group docs zensical build --clean --strict` |
| Run the speech benchmark in `utils/asr_grid/bench.py` | `just bench` |

## The Swift engine

[`engine/`](https://github.com/lucharo/voice2text/blob/main/engine/README.md) builds `Voice2Text.app/Contents/MacOS/v2t`, the program the app and Terminal both run. CI tests its shared parts on Linux and Core ML on a Mac. See [Speech engines and hardware](../engines.md) for the models.

The root `pyproject.toml` holds the app version and the dependencies for tests and research, not a package to publish. Scripts in `utils/` that import the old Python engine use `voice2text==0.9.1` from PyPI.

## Release

### Do releases run through CI?

Yes. Mac version tags publish the Mac release. Eligible iOS changes on `main` upload to TestFlight. An `ios-v*` tag submits a selected build for App Store review.

1. Update the app version in `pyproject.toml` and the `voice2text-scripts` entry in `uv.lock`. Keep the research dependency on `voice2text==0.9.1`. Update `CHANGELOG.md`.
2. Run the checks and review the release commit.
3. Push a matching `v<version>` tag from the merged commit. The [release workflow](https://github.com/lucharo/voice2text/blob/main/.github/workflows/release.yml) runs `scripts/release-macos.sh` to sign and notarise the app, publish its ZIP and disk image on GitHub and update the cask. CI commits the cask before publishing the engine wheel to PyPI. PyPI must come last: up to 0.9.1, v2t checks PyPI before fetching the app.
4. Verify the downloaded app, disk image, cask and PyPI wheel. A green build alone does not verify publication.

### iPhone app

Eligible iOS changes on `main` run the [TestFlight workflow](https://github.com/lucharo/voice2text/blob/main/.github/workflows/testflight.yml): correctness tests, archive, upload and processing check. Its path filters exclude iOS Markdown and designated test directories; manual dispatch also uploads `main`. The keyboard logging microbenchmark runs separately as an informational shared-runner measurement. It is not a phone model benchmark.

#### How do I promote a TestFlight build to the App Store?

To promote a tested build, push an annotated `ios-v<version>-<build>` tag with the release notes as its message, for example `ios-v1.0.1-123`. Omitting the build selects the newest processed build of that version. The listing's description comes from `ios/AppStore/description.en-GB.txt`, so change it there first. The [App Store workflow](https://github.com/lucharo/voice2text/blob/main/.github/workflows/appstore.yml) submits it for Apple's review and enables release after approval. Manual dispatch is a read-only dry run.

After a version reaches the App Store, raise `MARKETING_VERSION` in `ios/project.yml` before uploading another build. App Store review and external TestFlight beta review have independent states.

#### How do I invite friends or get a shareable TestFlight link?

Add a processed build and the testers to an external group in App Store Connect. Submit the build for Beta App Review and enable automatic notification. Once the build is available, Apple sends the email invitations. To share a link instead, enable **Public Link** on that group and copy it. Keep the link disabled when inviting only named testers.

These operations can be automated through the [App Store Connect API](https://developer.apple.com/documentation/appstoreconnectapi). External testing needs an Account Holder, Admin or App Manager role. Read back group membership, beta-review status and invitation status separately; adding a tester does not establish that they installed the build. See [Apple's external testing instructions](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/).

<!-- FAQ dates: Created 2026-11-11; Updated 2026-11-11; Verified 2026-11-11. Sources: linked workflows, ios/tools/asc.py and Apple instructions. -->

## Benchmarks and docs

[Mac benchmark commands](https://github.com/lucharo/voice2text/blob/main/benchmarks/README.md), the [speech-model grid](https://github.com/lucharo/voice2text/tree/main/utils/asr_grid) and the [phone harness](https://github.com/lucharo/voice2text/tree/main/utils/phone_bench) own their run instructions. The public [benchmark page](../benchmarks.md) explains the recorded results.

Current user docs live in `docs/public/`; the documentation index and dictionary are in `docs/`. Historical records live in `internal/` and are not built into the site. Docs changes must pass the strict build and a reader check; `main` deploys through the [docs workflow](https://github.com/lucharo/voice2text/blob/main/.github/workflows/docs.yml).

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code._
