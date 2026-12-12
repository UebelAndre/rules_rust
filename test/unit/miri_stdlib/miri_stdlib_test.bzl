"""Unit tests for the crate graph `rust_miri_stdlib_repository` reads from the manifests of `library/`."""

load("@rules_testing//lib:analysis_test.bzl", "test_suite")
load("@rules_testing//lib:unit_test.bzl", "unit_test")
load("//rust/platform:triple.bzl", "triple")

# buildifier: disable=bzl-visibility
load(
    "//rust/private:miri_stdlib_repository.bzl",
    "BUILD_for_miri_stdlib",
    "cfg_matches",
    "cfgs_of_triple",
    "stdlib_crates",
)

# A cut of what `rust-src` ships as `library/`: a crate under another name, a
# build script, an optional dependency only a weak feature names, dependencies
# of some targets only, a registry package the workspace replaces with one of
# its own, and a development dependency.
_FILES = {
    "Cargo.lock": """\
version = 4

[[package]]
name = "core"
version = "0.0.0"

[[package]]
name = "foldhash"
version = "0.2.0"
source = "registry+https://github.com/rust-lang/crates.io-index"

[[package]]
name = "hashbrown"
version = "0.17.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
dependencies = [
 "foldhash",
 "rustc-std-workspace-core",
]

[[package]]
name = "libc"
version = "0.2.189"
source = "registry+https://github.com/rust-lang/crates.io-index"
dependencies = [
 "rustc-std-workspace-core",
]

[[package]]
name = "panic_abort"
version = "0.0.0"
dependencies = [
 "rustc-std-workspace-core",
]

[[package]]
name = "rand"
version = "0.9.5"
source = "registry+https://github.com/rust-lang/crates.io-index"

[[package]]
name = "rustc-std-workspace-core"
version = "1.99.0"
dependencies = [
 "core",
]

[[package]]
name = "std"
version = "0.0.0"
dependencies = [
 "core",
 "hashbrown",
 "libc",
 "panic_abort",
 "rand",
 "windows-link",
]

[[package]]
name = "sysroot"
version = "0.0.0"
dependencies = [
 "std",
]

[[package]]
name = "windows-link"
version = "0.0.0"
""",
    "Cargo.toml": """\
[workspace]
resolver = "1"
members = ["std", "sysroot"]

[profile.release.package.panic_abort]
rustflags = ["-Cpanic=abort"]

[patch.crates-io]
rustc-std-workspace-core = { path = 'rustc-std-workspace-core' }
""",
    "core/Cargo.toml": """\
[package]
name = "core"
version = "0.0.0"
edition = "2024"
""",
    "panic_abort/Cargo.toml": """\
[package]
name = "panic_abort"
version = "0.0.0"
edition = "2024"

[dependencies]
core = { path = "../rustc-std-workspace-core", package = "rustc-std-workspace-core" }
""",
    "rustc-std-workspace-core/Cargo.toml": """\
[package]
name = "rustc-std-workspace-core"
version = "1.99.0"
edition = "2024"

[lib]
path = "lib.rs"

[dependencies]
core = { path = "../core" }
""",
    "std/Cargo.toml": """\
[package]
name = "std"
version = "0.0.0"
edition = "2024"

[dependencies]
core = { path = "../core", public = true }
panic_abort = { path = "../panic_abort" }
hashbrown = { version = "0.17.1", default-features = false, features = [
    'rustc-dep-of-std',
] }

[target.'cfg(not(all(windows, target_env = "msvc")))'.dependencies]
libc = { version = "0.2.189", default-features = false, features = ['rustc-dep-of-std'] }

[target.'cfg(any(windows, target_os = "cygwin"))'.dependencies.windows-link]
path = "../windows_link"

[dev-dependencies]
rand = "0.9.0"

[features]
panic-unwind = []
""",
    "std/build.rs": "",
    "sysroot/Cargo.toml": """\
[package]
name = "sysroot"
version = "0.0.0"
edition = "2024"

[dependencies]
std = { path = "../std", public = true }

[features]
default = ["panic-unwind"]
panic-unwind = ["std/panic-unwind"]
""",
    "vendor/hashbrown-0.17.1/Cargo.toml": """\
[package]
edition = "2021"
name = "hashbrown"
version = "0.17.1"
build = false

[features]
default = ["default-hasher"]
default-hasher = ["dep:foldhash"]
nightly = [
    "foldhash?/nightly",
    "bumpalo/allocator_api",
]
rustc-dep-of-std = [
    "nightly",
    "core",
]

[lib]
name = "hashbrown"
path = "src/lib.rs"

[dependencies.core]
version = "1.0.0"
optional = true
package = "rustc-std-workspace-core"

[dependencies.foldhash]
version = "0.2.0"
optional = true
default-features = false

[dev-dependencies.bumpalo]
version = "3.13.0"
""",
    "vendor/libc-0.2.189/Cargo.toml": """\
[package]
edition = "2021"
name = "libc"
version = "0.2.189"
build = "build.rs"

[features]
align = []
default = ["std"]
rustc-dep-of-std = [
    "align",
    "rustc-std-workspace-core",
]
std = []

[dependencies.rustc-std-workspace-core]
version = "1.0.0"
optional = true
""",
    "windows_link/Cargo.toml": """\
[package]
name = "windows-link"
version = "0.0.0"
edition = "2021"
""",
}

def _stdlib_crates(target_triple):
    return stdlib_crates(
        read = lambda path: _FILES[path],
        exists = lambda path: path in _FILES,
        target_triple = triple(target_triple),
    )

def _crates_test_impl(env):
    crates = {crate.name: crate for crate in _stdlib_crates("x86_64-unknown-linux-gnu")}

    # Everything `sysroot` depends on, without `sysroot` itself, the
    # development dependency, the dependency of another target, and the
    # optional dependency whose only mention among the enabled features is a
    # weak one.
    env.expect.that_collection(crates.keys()).contains_exactly([
        "core-0.0.0",
        "hashbrown-0.17.1",
        "libc-0.2.189",
        "panic_abort-0.0.0",
        "rustc-std-workspace-core-1.99.0",
        "std-0.0.0",
    ])

    # A crate is listed after the crates it depends on.
    order = [crate.name for crate in _stdlib_crates("x86_64-unknown-linux-gnu")]
    env.expect.that_bool(order.index("core-0.0.0") < order.index("rustc-std-workspace-core-1.99.0")).equals(True)
    env.expect.that_bool(order.index("hashbrown-0.17.1") < order.index("std-0.0.0")).equals(True)

    # The feature of `sysroot` reaches `std`.
    std = crates["std-0.0.0"]
    env.expect.that_str(std.root).equals("std/src/lib.rs")
    env.expect.that_str(std.build_script).equals("std/build.rs")
    env.expect.that_collection(std.features).contains_exactly(["panic-unwind"])
    env.expect.that_collection(std.deps).contains_exactly([
        "core-0.0.0",
        "hashbrown-0.17.1",
        "libc-0.2.189",
        "panic_abort-0.0.0",
    ])
    env.expect.that_dict(std.aliases).contains_exactly({})
    env.expect.that_collection(std.rustc_flags).contains_exactly([])

    # `rustc-std-workspace-core` is `core` to the crate which renames it, and
    # an optional dependency no feature names with `dep:` is a feature.
    hashbrown = crates["hashbrown-0.17.1"]
    env.expect.that_str(hashbrown.edition).equals("2021")
    env.expect.that_str(hashbrown.root).equals("vendor/hashbrown-0.17.1/src/lib.rs")
    env.expect.that_bool(hashbrown.build_script == None).equals(True)
    env.expect.that_collection(hashbrown.features).contains_exactly(["core", "nightly", "rustc-dep-of-std"])
    env.expect.that_collection(hashbrown.deps).contains_exactly(["rustc-std-workspace-core-1.99.0"])
    env.expect.that_dict(hashbrown.aliases).contains_exactly({"rustc-std-workspace-core-1.99.0": "core"})

    # Without its default features, and with the one asked for.
    libc = crates["libc-0.2.189"]
    env.expect.that_str(libc.build_script).equals("vendor/libc-0.2.189/build.rs")
    env.expect.that_collection(libc.features).contains_exactly(["align", "rustc-dep-of-std", "rustc-std-workspace-core"])
    env.expect.that_dict(libc.aliases).contains_exactly({})

    # The directory the workspace patches the registry package with.
    workspace_core = crates["rustc-std-workspace-core-1.99.0"]
    env.expect.that_str(workspace_core.crate_name).equals("rustc_std_workspace_core")
    env.expect.that_str(workspace_core.root).equals("rustc-std-workspace-core/lib.rs")

    # The flags of the package's release profile.
    env.expect.that_collection(crates["panic_abort-0.0.0"].rustc_flags).contains_exactly(["-Cpanic=abort"])

def _crates_test(name):
    unit_test(
        name = name,
        impl = _crates_test_impl,
    )

def _target_test_impl(env):
    crates = {crate.name: crate for crate in _stdlib_crates("x86_64-pc-windows-msvc")}

    # The dependencies are those of the target.
    env.expect.that_collection(crates["std-0.0.0"].deps).contains_exactly([
        "core-0.0.0",
        "hashbrown-0.17.1",
        "panic_abort-0.0.0",
        "windows-link-0.0.0",
    ])
    env.expect.that_str(crates["windows-link-0.0.0"].crate_name).equals("windows_link")
    env.expect.that_str(crates["windows-link-0.0.0"].root).equals("windows_link/src/lib.rs")
    env.expect.that_bool("libc-0.2.189" in crates).equals(False)

    gnu = {crate.name: crate for crate in _stdlib_crates("x86_64-pc-windows-gnu")}
    env.expect.that_collection(gnu["std-0.0.0"].deps).contains_exactly([
        "core-0.0.0",
        "hashbrown-0.17.1",
        "libc-0.2.189",
        "panic_abort-0.0.0",
        "windows-link-0.0.0",
    ])

def _target_test(name):
    unit_test(
        name = name,
        impl = _target_test_impl,
    )

def _cfg_test_impl(env):
    linux = cfgs_of_triple(triple("x86_64-unknown-linux-gnu"))
    musl = cfgs_of_triple(triple("aarch64-unknown-linux-musl"))
    macos = cfgs_of_triple(triple("aarch64-apple-darwin"))
    msvc = cfgs_of_triple(triple("x86_64-pc-windows-msvc"))
    wasi = cfgs_of_triple(triple("wasm32-wasip1"))
    wasm = cfgs_of_triple(triple("wasm32-unknown-unknown"))

    for expression, cfgs, expected in [
        ("cfg(unix)", linux, True),
        ("cfg(unix)", macos, True),
        ("cfg(unix)", msvc, False),
        ("cfg(unix)", wasi, False),
        ("cfg(windows)", msvc, True),
        ("cfg(not(windows))", linux, True),
        ("cfg(any())", linux, False),
        ("cfg(all())", linux, True),
        ("cfg(target_os = \"linux\")", linux, True),
        ("cfg(target_os = \"macos\")", macos, True),
        ("cfg(target_os = \"wasi\")", wasi, True),
        ("cfg(target_os = \"unknown\")", wasm, True),
        ("cfg(target_env = \"gnu\")", linux, True),
        ("cfg(target_env = \"musl\")", musl, True),
        ("cfg(target_env = \"\")", macos, True),
        ("cfg(target_arch = \"aarch64\")", musl, True),
        ("cfg(target_vendor = \"apple\")", macos, True),
        ("cfg(target_family = \"wasm\")", wasi, True),
        ("cfg(all(target_os = \"wasi\", target_env = \"p1\"))", wasi, True),
        ("cfg(not(all(windows, target_env = \"msvc\")))", msvc, False),
        ("cfg(not(all(windows, target_env = \"msvc\")))", linux, True),
        ("cfg(not(all(windows, target_env = \"msvc\", not(target_vendor = \"uwp\"))))", msvc, False),
        ("cfg(all(not(target_os = \"aix\"), not(all(windows, target_env = \"msvc\", not(target_vendor = \"uwp\")))))", linux, True),
        ("cfg(any(all(target_family = \"wasm\", not(any(unix, target_os = \"wasi\"))), target_os = \"xous\"))", wasm, True),
        ("cfg(any(all(target_family = \"wasm\", not(any(unix, target_os = \"wasi\"))), target_os = \"xous\"))", wasi, False),
    ]:
        env.expect.that_bool(
            cfg_matches(expression, cfgs),
            "{} with {}".format(expression, cfgs.values),
        ).equals(expected)

def _cfg_test(name):
    unit_test(
        name = name,
        impl = _cfg_test_impl,
    )

def _build_file_test_impl(env):
    content = BUILD_for_miri_stdlib(
        crates = _stdlib_crates("x86_64-unknown-linux-gnu"),
        version = "nightly/2026-08-14",
        exec_triple = triple("x86_64-unknown-linux-gnu"),
        target_triple = triple("x86_64-unknown-linux-gnu"),
        miri = "@miri//:miri_bin",
        rustc_lib = "@rustc//:rustc_lib",
    )

    for expected in [
        # `miri` in the place of `rustc`, for a platform of the crates' own.
        'rustc = "@miri//:miri_bin",',
        'env = {"MIRI_BE_RUSTC": "target"},',
        'target_compatible_with = ["@rules_rust//rust/private/miri:compiling_stdlib"],',
        # A library and its build script.
        'crate_root = "library/std/src/lib.rs",',
        'crate_root = "library/std/build.rs",',
        'deps = [":core-0.0.0", ":hashbrown-0.17.1", ":libc-0.2.189", ":panic_abort-0.0.0", ":std-0.0.0.build_script"],',
        # The flag `library/Cargo.toml` gives `panic_abort`.
        'rustc_flags = ["-Zforce-unstable-if-unmarked", "--cap-lints=allow", "-Cpanic=abort"],',
        'aliases = {":rustc-std-workspace-core-1.99.0": "core"},',
        'crates = [":core-0.0.0", ":rustc-std-workspace-core-1.99.0", ":hashbrown-0.17.1", ":libc-0.2.189", ":panic_abort-0.0.0", ":std-0.0.0"],',
    ]:
        env.expect.that_str(content).contains(expected)

def _build_file_test(name):
    unit_test(
        name = name,
        impl = _build_file_test_impl,
    )

def miri_stdlib_test_suite(name):
    """Entry-point macro for the tests.

    Args:
        name: The name of the test suite.
    """
    test_suite(
        name = name,
        tests = [
            _cfg_test,
            _crates_test,
            _target_test,
            _build_file_test,
        ],
    )
