# Miri

[Miri][miri] interprets a Rust program instead of running it, and reports the undefined
behavior it gets to: out-of-bounds and use-after-free accesses, reads of uninitialized
memory, violations of the aliasing rules, data races.

[miri]: https://github.com/rust-lang/miri#readme

## Setup

Miri ships with nightly releases alone, and reads only what the `rustc` of its own release
wrote. The `rust` module extension declares a [miri_toolchain](./miri_toolchain.md) for
every nightly toolchain it is given, and registers none of them: they live in a package of
their own in the hub, which a module registers itself.

```python
rust = use_extension("@rules_rust//rust:extensions.bzl", "rust")
rust.repository_set(
    name = "nightly_rust_x86_64",
    exec_triple = "x86_64-unknown-linux-gnu",
    target_triple = "x86_64-unknown-linux-gnu",
    versions = ["nightly/2026-08-14"],
)
use_repo(rust, "rust_toolchains")

register_toolchains(
    "@rust_toolchains//miri:all",
    "@rust_toolchains//:all",
)
```

Miri interprets a program against a standard library it compiled itself, which no archive
of a release holds. Each nightly toolchain has a repository for it, fetched the first time
a target runs Miri: the crates of the release's `rust-src` component as `rust_library`
targets, which [miri_stdlib](./miri_toolchain.md#miri_stdlib) compiles with `miri` in the
place of `rustc`. The crate graph is read from the manifests and the lockfile `rust-src`
ships when the repository is fetched, and its dependencies are the ones `rust-src` vendors,
so nothing beyond the release is downloaded and Cargo is never run.

Miri interprets a crate in a build action, the `Rustc` action of the crate with `miri` in
the place of `rustc`, and a `rust_miri_test` reports what that action recorded. Building
the test target is therefore what runs Miri, and the result is cached like any other
action's.

`--@rules_rust//rust/settings:panic_strategy=abort` compiles the crates Miri interprets with
`-Cpanic=abort`, as it does the ones `rustc` compiles. The standard library is the same
either way: it carries both panic runtimes.

A stable or beta release has no `miri` to download. `examples/bootstrap_rust` in the
`rules_rust` repository builds one from the sources of a stable release and declares the
`miri_toolchain` around it by hand.

## Rules

- [rust_miri_test](./rust_miri_test.md) — Test rule that interprets a `rust_binary`, or the
  tests of a `rust_test` or `rust_library`, with Miri.

## Toolchain

- [miri_toolchain](./miri_toolchain.md) — Declare a toolchain providing `miri` and the
  standard library it interprets programs against, and `miri_stdlib`, which compiles the
  crates of that standard library with `miri`.
