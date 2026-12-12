"""Analysis tests for `miri_toolchain` and `rust_miri_test`."""

load("@bazel_skylib//rules:common_settings.bzl", "bool_flag")
load("@rules_rust//rust:defs.bzl", "rust_miri_test")
load("@rules_rust//rust:miri_toolchain.bzl", "miri_toolchain")

# The aspect `rust_miri_test` applies to `crate`, for the tests of what it
# does to a crate.
# buildifier: disable=bzl-visibility
load("@rules_rust//rust/private:miri.bzl", "rust_miri_aspect")
load("@rules_testing//lib:analysis_test.bzl", "analysis_test", "test_suite")
load("@rules_testing//lib:truth.bzl", "matching")
load("@rules_testing//lib:util.bzl", "util")

# Targets which fail analysis are incompatible with every platform unless this
# is set, which the tests expecting the failure do, so that `//...` skips them.
_NEGATIVE_TESTS_FLAG = Label("//:negative_miri_tests")

def _negative_target(rule, name, **kwargs):
    util.helper_target(
        rule,
        name = name,
        target_compatible_with = select({
            ":negative_miri_tests_enabled": [],
            "//conditions:default": ["@platforms//:incompatible"],
        }),
        **kwargs
    )

def _action(target, mnemonic, output_suffix = ""):
    """The action of `target`, or of an aspect on it, with a mnemonic and an output."""
    found = [
        action
        for action in target.actions
        if action.mnemonic == mnemonic and [
            output
            for output in action.outputs.to_list()
            if output.path.endswith(output_suffix)
        ]
    ]
    if len(found) != 1:
        fail("{}: expected one {} action writing `*{}`, found {} among {}".format(
            target.label,
            mnemonic,
            output_suffix,
            len(found),
            [action.mnemonic for action in target.actions],
        ))
    return found[0]

_PANIC_STRATEGY = str(Label("@rules_rust//rust/settings:panic_strategy"))

_MIRI_TOOLCHAIN = "@nightly_tools//:miri_toolchain"
_MIRI_STDLIB = "@nightly_miri_stdlib//:miri_stdlib"

def _toolchain_test_impl(env, target):
    toolchain = target[platform_common.ToolchainInfo]
    variables = target[platform_common.TemplateVariableInfo].variables

    # The release is the `rust_toolchain`'s.
    env.expect.that_collection(toolchain.extra_miri_flags).contains_exactly([])
    env.expect.that_str(toolchain.channel).equals("nightly")
    env.expect.that_str(toolchain.iso_date).equals("2026-08-14")

    # `miri` sits in a sysroot of the toolchain's own.
    env.expect.that_str(toolchain.miri.path).equals(toolchain.sysroot + "/bin/miri")
    env.expect.that_str(variables["MIRI"]).equals(toolchain.miri.path)
    env.expect.that_str(variables["MIRI_SYSROOT"]).equals(toolchain.sysroot)
    env.expect.that_str(toolchain.sysroot_anchor.dirname).equals(toolchain.sysroot)

    # The standard library there is the one Miri compiled, alone: the
    # distribution's has a dylib and one rlib per crate under other names.
    target_lib = toolchain.sysroot + "/lib/rustlib/x86_64-unknown-linux-gnu/lib/"
    files = toolchain.all_files.to_list()
    std = [
        file.basename
        for file in files
        if file.path.startswith(target_lib) and file.basename.startswith("libstd-")
    ]
    env.expect.that_collection(std).has_size(1)
    env.expect.that_collection(std).contains_predicate(matching.str_endswith(".rlib"))

    # The compiler's own libraries are the `rust_toolchain`'s.
    driver = [
        file.basename
        for file in files
        if file.path.startswith(toolchain.sysroot + "/lib/librustc_driver-")
    ]
    env.expect.that_collection(driver).has_size(1)

def _toolchain_test(name):
    analysis_test(
        name = name,
        impl = _toolchain_test_impl,
        target = _MIRI_TOOLCHAIN,
    )

def _stdlib_is_compiled_by_miri_test_impl(env, target):
    files = target[DefaultInfo].files.to_list()

    # The crates of the release's `library/` and the ones it vendors, each a
    # library of its own.
    for crate in ("core", "compiler_builtins", "alloc", "libc", "hashbrown", "std", "test", "proc_macro", "panic_abort", "panic_unwind"):
        env.expect.that_collection([file.basename for file in files]).contains_predicate(
            matching.str_matches("lib{}-*.rlib".format(crate)),
        )

    # Compiled for the platform only the toolchain whose `rustc` is `miri`
    # is compatible with, and so apart from everything rustc compiles.
    for file in files:
        env.expect.that_str(file.root.path).not_equals(env.ctx.bin_dir.path)
        env.expect.that_str(file.extension).equals("rlib")

def _stdlib_is_compiled_by_miri_test(name):
    analysis_test(
        name = name,
        impl = _stdlib_is_compiled_by_miri_test_impl,
        target = _MIRI_STDLIB,
    )

def _toolchain_flags_precede_the_tests_test_impl(env, target):
    argv = _action(target, "Miri").argv
    env.expect.that_collection(argv[-2:]).contains_exactly([
        "-Zmiri-strict-provenance",
        "-Zmiri-permissive-provenance",
    ]).in_order()

def _toolchain_flags_precede_the_tests_test(name):
    # Where `//:strict_provenance` is set the toolchain is `//:strict_miri`,
    # declared by hand with `extra_miri_flags`.
    analysis_test(
        name = name,
        impl = _toolchain_flags_precede_the_tests_test_impl,
        target = ":int_to_ptr_miri_test",
        config_settings = {str(Label("//:strict_provenance")): True},
    )

def _library_is_compiled_by_miri_test_impl(env, target):
    toolchain = env.ctx.attr.miri_toolchain[platform_common.ToolchainInfo]
    action = _action(target, "MiriRustc")

    # `miri` as rustc, from the toolchain's sysroot and against it.
    env.expect.that_dict(action.env).contains_at_least({
        "MIRI_BE_RUSTC": "target",
        "RUSTC_BOOTSTRAP": "1",
    })
    env.expect.that_collection(action.argv).contains(toolchain.miri.path)
    env.expect.that_collection(action.argv).contains("--sysroot=" + toolchain.sysroot)
    env.expect.that_collection(action.argv).contains("--crate-name=arena")
    env.expect.that_collection(action.argv).contains("--emit=link")

    # The library lands beside the one rustc compiles, under `miri/`.
    outputs = action.outputs.to_list()
    env.expect.that_collection(outputs).has_size(1)
    env.expect.that_collection([outputs[0].dirname]).contains_predicate(matching.str_endswith("/miri"))
    env.expect.that_collection([outputs[0].basename]).contains_predicate(matching.str_matches("libarena-*.rlib"))

    # rustc still compiles its own.
    env.expect.that_collection([a.mnemonic for a in target.actions]).contains("Rustc")

def _library_is_compiled_by_miri_test(name):
    analysis_test(
        name = name,
        impl = _library_is_compiled_by_miri_test_impl,
        target = ":arena",
        extra_target_under_test_aspects = [rust_miri_aspect],
        attrs = {"miri_toolchain": attr.label()},
        attr_values = {"miri_toolchain": _MIRI_TOOLCHAIN},
    )

def _dependencies_are_the_ones_miri_compiled_test_impl(env, target):
    action = _action(target, "MiriRustc")

    externs = {}
    for arg in action.argv:
        if arg.startswith("--extern="):
            name, _, path = arg.removeprefix("--extern=").partition("=")
            externs[name] = path
    env.expect.that_collection(externs.keys()).contains_exactly(["answer_macro", "arena"])

    # A library is the one Miri compiled.
    env.expect.that_collection([externs["arena"]]).contains_predicate(matching.str_matches("*/miri/libarena-*.rlib"))

    # A proc-macro is a host program, compiled by rustc.
    env.expect.that_bool("/miri/" in externs["answer_macro"]).equals(False)

    inputs = [file.path for file in action.inputs.to_list() if "libarena-" in file.basename]
    env.expect.that_collection(inputs).contains_exactly([externs["arena"]])

    # What the crate's own rule set is kept.
    env.expect.that_dict(action.env).contains_at_least({"LIST_NAME": "a list"})

def _dependencies_are_the_ones_miri_compiled_test(name):
    analysis_test(
        name = name,
        impl = _dependencies_are_the_ones_miri_compiled_test_impl,
        target = ":list",
        extra_target_under_test_aspects = [rust_miri_aspect],
    )

def _grouped_dependencies_are_the_ones_miri_compiled_test_impl(env, target):
    # `:grouped_sum` reaches `:list` through two `rust_library_group`s.
    externs = [flag for flag in _action(target, "Miri").argv if flag.startswith("--extern=list=")]
    env.expect.that_collection(externs).has_size(1)
    env.expect.that_collection(externs).contains_predicate(matching.str_matches("*/miri/liblist-*.rlib"))

def _grouped_dependencies_are_the_ones_miri_compiled_test(name):
    analysis_test(
        name = name,
        impl = _grouped_dependencies_are_the_ones_miri_compiled_test_impl,
        target = ":grouped_sum_miri_test",
    )

def _panic_strategy_reaches_miri_test_impl(env, target):
    action = _action(target, "MiriRustc")
    env.expect.that_collection(action.argv).contains("-Cpanic=abort")

def _panic_strategy_reaches_miri_test(name):
    analysis_test(
        name = name,
        impl = _panic_strategy_reaches_miri_test_impl,
        target = ":arena",
        extra_target_under_test_aspects = [rust_miri_aspect],
        config_settings = {_PANIC_STRATEGY: "abort"},
    )

def _binary_is_not_compiled_test_impl(env, target):
    # Nothing depends on a binary or a test, so the aspect compiles neither:
    # Miri reads their sources in the action of the `rust_miri_test`.
    mnemonics = [action.mnemonic for action in target.actions]
    env.expect.that_collection(mnemonics).not_contains("MiriRustc")
    env.expect.that_collection(mnemonics).not_contains("Miri")

def _binary_is_not_compiled_test(name):
    analysis_test(
        name = name + "_binary",
        impl = _binary_is_not_compiled_test_impl,
        target = ":sum",
        extra_target_under_test_aspects = [rust_miri_aspect],
    )
    analysis_test(
        name = name + "_test",
        impl = _binary_is_not_compiled_test_impl,
        target = ":list_integration_test",
        extra_target_under_test_aspects = [rust_miri_aspect],
    )
    native.test_suite(
        name = name,
        tests = [
            ":" + name + "_binary",
            ":" + name + "_test",
        ],
    )

def _miri_runs_in_an_action_test_impl(env, target):
    toolchain = env.ctx.attr.miri_toolchain[platform_common.ToolchainInfo]
    action = _action(target, "Miri")
    argv = action.argv

    # The runner records what the command after `--` prints and how it exits:
    # the process wrapper, then `miri` with the arguments of the crate's
    # `Rustc` action, as they are, and the flags for Miri itself last.
    env.expect.that_collection(argv[1:6:2]).contains_exactly(["--output", "--exit-code", "--"]).in_order()
    env.expect.that_collection([argv[2]]).contains_predicate(matching.str_endswith("/reads_data_miri_test.miri.output"))
    env.expect.that_collection([argv[4]]).contains_predicate(matching.str_endswith("/reads_data_miri_test.miri.exit_code"))
    env.expect.that_collection([argv[6]]).contains_predicate(matching.str_matches("*process_wrapper*"))
    env.expect.that_collection(argv).contains_at_least([
        toolchain.miri.path,
        "src/reads_data.rs",
        "--crate-name=reads_data",
        "--sysroot=" + toolchain.sysroot,
    ]).in_order()
    env.expect.that_str(argv[-1]).equals("-Zmiri-disable-isolation")

    # The test's own variable, expanded against `data`, beside the crate's.
    env.expect.that_dict(action.env).contains_at_least({
        "CARGO_CRATE_NAME": "reads_data",
        "DATA_FILE": "src/data.txt",
    })
    env.expect.that_dict(action.env).keys().not_contains("MIRI_BE_RUSTC")

    # Miri, its sysroot, the sources and `data` are inputs of the action.
    inputs = [file.path for file in action.inputs.to_list()]
    env.expect.that_collection(inputs).contains_at_least([
        "src/data.txt",
        "src/reads_data.rs",
        toolchain.miri.path,
        toolchain.sysroot_anchor.path,
    ])

    # The test only reports: its runfiles are what the action recorded.
    environment = target[RunEnvironmentInfo].environment
    env.expect.that_dict(environment).contains_exactly({
        "MIRI_TEST_EXIT_CODE": "_main/reads_data_miri_test.miri.exit_code",
        "MIRI_TEST_OUTPUT": "_main/reads_data_miri_test.miri.output",
    })
    runfiles = [file.short_path for file in target[DefaultInfo].default_runfiles.files.to_list()]
    env.expect.that_collection(runfiles).contains_at_least([
        "reads_data_miri_test.miri.exit_code",
        "reads_data_miri_test.miri.output",
    ])
    env.expect.that_collection(runfiles).not_contains(toolchain.miri.short_path)
    env.expect.that_collection(runfiles).not_contains("src/reads_data.rs")

def _miri_runs_in_an_action_test(name):
    analysis_test(
        name = name,
        impl = _miri_runs_in_an_action_test_impl,
        target = ":reads_data_miri_test",
        attrs = {"miri_toolchain": attr.label()},
        attr_values = {"miri_toolchain": _MIRI_TOOLCHAIN},
    )

def _proc_macro_is_rejected_test_impl(env, target):
    env.expect.that_target(target).failures().contains_predicate(
        matching.str_matches("is not a crate Miri can interpret: a proc-macro runs on the host"),
    )

def _proc_macro_is_rejected_test(name):
    _negative_target(
        rust_miri_test,
        name = name + "_miri_test",
        crate = ":answer_macro",
    )
    analysis_test(
        name = name,
        impl = _proc_macro_is_rejected_test_impl,
        target = ":" + name + "_miri_test",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )

def _rustc_flag_is_rejected_test_impl(env, target):
    env.expect.that_target(target).failures().contains_predicate(
        matching.str_matches("`--cfg=fast` in `*` is not a flag of Miri"),
    )

def _rustc_flag_is_rejected_test(name):
    # A flag for rustc would reach the crate and not the libraries Miri
    # compiled for it, from a test as from a toolchain.
    _negative_target(
        rust_miri_test,
        name = name + "_miri_test",
        crate = ":sum",
        miri_flags = ["--cfg=fast"],
    )
    analysis_test(
        name = name + "_test",
        impl = _rustc_flag_is_rejected_test_impl,
        target = ":" + name + "_miri_test",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )
    _negative_target(
        miri_toolchain,
        name = name + "_miri_toolchain",
        channel = "nightly",
        extra_miri_flags = ["--cfg=fast"],
        iso_date = "2026-08-14",
        miri = "@nightly_miri//:miri_bin",
        rust_std = _MIRI_STDLIB,
        version = "1.99.0",
    )
    analysis_test(
        name = name + "_toolchain",
        impl = _rustc_flag_is_rejected_test_impl,
        target = ":" + name + "_miri_toolchain",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )
    native.test_suite(
        name = name,
        tests = [
            ":" + name + "_test",
            ":" + name + "_toolchain",
        ],
    )

def _another_release_is_rejected_test_impl(env, target):
    env.expect.that_target(target).failures().contains_predicate(
        matching.str_matches("come from different Rust releases"),
    )

def _another_release_is_rejected_test(name):
    # A `miri` only reads what the `rustc` of its own release wrote, so a
    # toolchain states its release and the `rust_toolchain` must agree.
    _negative_target(
        miri_toolchain,
        name = name + "_toolchain",
        channel = "nightly",
        iso_date = "2020-01-01",
        miri = "@nightly_miri//:miri_bin",
        rust_std = _MIRI_STDLIB,
        version = "1.99.0",
    )
    analysis_test(
        name = name,
        impl = _another_release_is_rejected_test_impl,
        target = ":" + name + "_toolchain",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )

def miri_analysis_test_suite(name):
    """Entry-point macro called from the BUILD file.

    Args:
        name (str): The name of the test suite.
    """
    bool_flag(
        name = "negative_miri_tests",
        build_setting_default = False,
    )

    native.config_setting(
        name = "negative_miri_tests_enabled",
        flag_values = {":negative_miri_tests": "True"},
    )

    test_suite(
        name = name,
        tests = [
            _toolchain_test,
            _stdlib_is_compiled_by_miri_test,
            _toolchain_flags_precede_the_tests_test,
            _library_is_compiled_by_miri_test,
            _dependencies_are_the_ones_miri_compiled_test,
            _grouped_dependencies_are_the_ones_miri_compiled_test,
            _panic_strategy_reaches_miri_test,
            _binary_is_not_compiled_test,
            _miri_runs_in_an_action_test,
            _proc_macro_is_rejected_test,
            _rustc_flag_is_rejected_test,
            _another_release_is_rejected_test,
        ],
    )
