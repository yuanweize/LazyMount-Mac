# Contributing to LazyMount

[Report a bug or propose a feature](https://github.com/yuanweize/LazyMount-Mac/issues/new/choose) · [Review a translation](#review-a-translation) · [Report a security issue privately](SECURITY.md)

Documentation corrections and examples are welcome. Link the affected section and check both [English](README.md) and [Chinese](README_CN.md) instructions for shared steps. For a storage behavior change, include a minimal fictional topology and the exact point at which you expect the operation to stop.

## Develop a change

Start with the [native guide](native/README.md) and [runtime decisions](docs/engineering/native-runtime.md). Swift is the supported application and runtime. Python and Bash are limited to packaging, maintenance, migration and tests.

1. Reproduce the issue with synthetic paths, accounts and a disposable backend. State the expected operation and what must remain unchanged.
2. Keep storage policy in LazyMountCore, macOS adapters in LazyMountMac, protocol changes in LazyMountIPC and presentation in LazyMountMenu. Keep blocking I/O in workers. Preserve revision, identity, scope lock and journal checks.
3. Add a regression test including failure or interruption. Run Swift, Python and disposable IPC tests. For UI changes check light and dark appearances, keyboard access, reduced motion and transparency, and all shipped locales.
4. Include the tested OS, CPU, commands, results, skips and remaining risks in the pull request. Never publish raw diagnostics or real mount screenshots. Report vulnerabilities [privately](SECURITY.md).

## Review a translation

Check [Localizable.xcstrings](native/Resources/Localizable.xcstrings) against the visible action in the menu and Storage Manager. Keep format arguments intact. In particular, distinguish a successful read, an unknown queue and a completed upload. Include the language, the screen and a fictional example. Run the [catalog and bundle checks](native/README.md#additional-checks).

## Dependencies and releases

For dependency changes update the lockfile, pinned source references, license bundle and source packaging together. Keep release archives and personal signing material outside Git. CI exercises hosted builds and disposable tests. Production interruptions require a planned maintenance window.
