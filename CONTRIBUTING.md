# Contributing to HeadlessKit

## Report a problem

Search [existing issues](https://github.com/aiarcheology-com/HeadlessKit/issues) first.
For a new report, include the HeadlessKit tag or commit for both the app and CLI, the
Xcode and OS versions, and the smallest steps that reproduce the problem. Describe what
you expected and what happened. If possible, use one of the [example apps](Examples)
to show the difference.

Remove private data from logs and scenarios. For security concerns, use the
[private reporting instructions](SECURITY.md).

## Test a change

Create a topic branch from the branch you plan to target. On a Mac with Xcode selected,
run these checks from the repository root.
The lint commands check the example scenarios without starting a Simulator.

```sh
scripts/test.sh
scripts/check-example.sh --lint
scripts/check-example.sh UIKitCounterApp --lint
scripts/check-example.sh ProbesApp --lint
scripts/check-ios-floor.sh
```

For changes to app integration or the launcher, install an iOS Simulator runtime and
exercise the affected examples. Each command uses a disposable Simulator on `main`.
Omitting `--session auto` lets the test erase an existing device with the configured name.

```sh
scripts/check-example.sh --session auto
scripts/check-example.sh UIKitCounterApp --session auto
scripts/check-example.sh ProbesApp --session auto
```

## Open a pull request

Changes to `main` and `develop` go through pull requests. The maintainer
(`@aiarcheology`) reviews contributions to both branches.

Explain the behavior change and list the checks you ran. Include a regression test for
a fix and update the [guide](README.md) or relevant reference for a public change.
Record user-visible changes under **Unreleased** in the [changelog](CHANGELOG.md).

Keep the package dependency-free and preserve [wire compatibility](docs/RELEASE.md#versioning).
Gate new production Swift files with `#if DEBUG || HeadlessHost`. If you change package
targets, compilation conditions or app wiring, run the
[Release footprint checks](docs/RELEASE.md#test) for the affected products.
