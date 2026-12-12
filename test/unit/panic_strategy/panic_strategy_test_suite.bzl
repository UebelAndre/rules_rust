"""Starlark tests for `//rust/settings:panic_strategy`"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest")
load("@bazel_skylib//rules:write_file.bzl", "write_file")
load("//rust:defs.bzl", "rust_binary", "rust_library", "rust_proc_macro")
load(
    "//test/unit:common.bzl",
    "assert_action_mnemonic",
    "assert_argv_contains",
    "assert_argv_contains_prefix_not",
)

_PANIC_STRATEGY = str(Label("//rust/settings:panic_strategy"))

def _rustc_action(env):
    target = analysistest.target_under_test(env)
    action = target.actions[0]
    assert_action_mnemonic(env, action, "Rustc")
    return action

def _panic_abort_test_impl(ctx):
    env = analysistest.begin(ctx)
    assert_argv_contains(env, _rustc_action(env), "-Cpanic=abort")
    return analysistest.end(env)

_panic_abort_test = analysistest.make(
    _panic_abort_test_impl,
    config_settings = {_PANIC_STRATEGY: "abort"},
)

def _no_panic_flag_test_impl(ctx):
    env = analysistest.begin(ctx)
    assert_argv_contains_prefix_not(env, _rustc_action(env), "-Cpanic")
    return analysistest.end(env)

# A procedural macro, and anything built for the exec configuration, is not
# given the strategy.
_panic_abort_ignored_test = analysistest.make(
    _no_panic_flag_test_impl,
    config_settings = {_PANIC_STRATEGY: "abort"},
)

_panic_unset_test = analysistest.make(
    _no_panic_flag_test_impl,
)

def _rustc_flags_follow_test_impl(ctx):
    env = analysistest.begin(ctx)
    argv = _rustc_action(env).argv
    positions = [argv.index("-Cpanic=abort"), argv.index("-Cpanic=unwind")]
    if positions[0] > positions[1]:
        analysistest.fail(env, "Expected the target's `-Cpanic=unwind` after the setting's `-Cpanic=abort`")
    return analysistest.end(env)

_rustc_flags_follow_test = analysistest.make(
    _rustc_flags_follow_test_impl,
    config_settings = {_PANIC_STRATEGY: "abort"},
)

def panic_strategy_test_suite(name):
    """Entry-point macro called from the BUILD file.

    Args:
        name (str): The name of the test suite.
    """
    write_file(
        name = "crate_lib",
        out = "lib.rs",
        content = [
            "#[allow(dead_code)]",
            "fn add() {}",
            "",
        ],
    )

    rust_library(
        name = "lib",
        srcs = [":lib.rs"],
        edition = "2021",
    )

    rust_library(
        name = "unwinding_lib",
        srcs = [":lib.rs"],
        edition = "2021",
        rustc_flags = ["-Cpanic=unwind"],
    )

    write_file(
        name = "crate_bin",
        out = "bin.rs",
        content = [
            "fn main() {}",
            "",
        ],
    )

    rust_binary(
        name = "bin",
        srcs = [":bin.rs"],
        edition = "2021",
    )

    write_file(
        name = "crate_proc_macro",
        out = "proc_macro.rs",
        content = [
            "extern crate proc_macro;",
            "",
        ],
    )

    rust_proc_macro(
        name = "proc_macro",
        srcs = [":proc_macro.rs"],
        edition = "2021",
    )

    _panic_abort_test(
        name = "panic_abort_lib_test",
        target_under_test = ":lib",
    )

    _panic_abort_test(
        name = "panic_abort_bin_test",
        target_under_test = ":bin",
    )

    _panic_abort_ignored_test(
        name = "panic_abort_proc_macro_test",
        target_under_test = ":proc_macro",
    )

    _panic_unset_test(
        name = "panic_unset_lib_test",
        target_under_test = ":lib",
    )

    _rustc_flags_follow_test(
        name = "panic_rustc_flags_follow_test",
        target_under_test = ":unwinding_lib",
    )

    native.test_suite(
        name = name,
        tests = [
            ":panic_abort_lib_test",
            ":panic_abort_bin_test",
            ":panic_abort_proc_macro_test",
            ":panic_unset_lib_test",
            ":panic_rustc_flags_follow_test",
        ],
    )
