"""Starlark unit tests for the bootstrap process wrapper"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

def _rustc_actions(target):
    return [action for action in target.actions if action.mnemonic in ("Rustc", "RustcMetadata")]

def _executable(action):
    """The basename of the executable an action runs, the first element of its command line."""
    return action.argv[0].split("/")[-1]

def _rustc_action(target):
    return [action for action in target.actions if action.mnemonic == "Rustc"][0]

def _bootstrap_runs_rustc_directly_test_impl(ctx):
    env = analysistest.begin(ctx)
    action = _rustc_action(analysistest.target_under_test(env))

    executable = action.argv[0]
    asserts.true(
        env,
        executable.endswith(("/rustc", "/rustc.exe")),
        "Expected rustc to be run directly, got {}".format(executable),
    )

    # Nothing expands placeholders when rustc runs directly.
    for value in action.argv + action.env.values():
        asserts.false(env, "${" in value, "Unexpected placeholder in {}".format(value))

    asserts.true(env, "--cfg=bootstrap" in action.argv)

    return analysistest.end(env)

_bootstrap_runs_rustc_directly_test = analysistest.make(_bootstrap_runs_rustc_directly_test_impl)

def _bootstrap_ignores_cc_common_link_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)

    # A separate C++ link needs the Rust allocator libraries, and building
    # those needs the bootstrap process wrapper.
    mnemonics = [action.mnemonic for action in target.actions]
    asserts.true(env, "Rustc" in mnemonics, "Expected a Rustc action in {}".format(mnemonics))
    asserts.false(env, "CppLink" in mnemonics, "Unexpected C++ link in {}".format(mnemonics))

    return analysistest.end(env)

_bootstrap_ignores_cc_common_link_test = analysistest.make(
    _bootstrap_ignores_cc_common_link_test_impl,
    config_settings = {
        str(Label("//rust/settings:experimental_use_cc_common_link")): True,
    },
)

def _process_wrapper_uses_bootstrap_test_impl(ctx):
    env = analysistest.begin(ctx)
    action = _rustc_action(analysistest.target_under_test(env))

    executable = action.argv[0]
    asserts.true(
        env,
        executable.endswith(("/bootstrap_process_wrapper", "/bootstrap_process_wrapper.exe")),
        "Expected the bootstrap process wrapper to wrap rustc, got {}".format(executable),
    )

    return analysistest.end(env)

_process_wrapper_uses_bootstrap_test = analysistest.make(_process_wrapper_uses_bootstrap_test_impl)

def _rust_binary_uses_process_wrapper_test_impl(ctx):
    """Every other crate is compiled through the Rust process wrapper the toolchain carries."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)

    actions = _rustc_actions(target)
    asserts.true(env, len(actions) >= 1, "at least one rustc action")
    for action in actions:
        executable = _executable(action)
        asserts.true(
            env,
            executable in ("process_wrapper", "process_wrapper.exe"),
            "Expected {} to run through the process wrapper, got {}".format(action.mnemonic, executable),
        )

    return analysistest.end(env)

_rust_binary_uses_process_wrapper_test = analysistest.make(_rust_binary_uses_process_wrapper_test_impl)

def process_wrapper_bootstrap_test_suite(name, **kwargs):
    """Entry-point macro called from the BUILD file.

    Args:
        name (str): Name of the macro.
        **kwargs (dict): Additional keyword arguments.
    """

    _bootstrap_runs_rustc_directly_test(
        name = "bootstrap_runs_rustc_directly_test",
        target_under_test = Label("//util/process_wrapper:bootstrap_process_wrapper"),
    )

    _bootstrap_ignores_cc_common_link_test(
        name = "bootstrap_ignores_cc_common_link_test",
        target_under_test = Label("//util/process_wrapper:bootstrap_process_wrapper"),
    )

    _process_wrapper_uses_bootstrap_test(
        name = "process_wrapper_uses_bootstrap_test",
        target_under_test = Label("//util/process_wrapper:process_wrapper"),
    )

    _rust_binary_uses_process_wrapper_test(
        name = "rust_binary_uses_process_wrapper_test",
        target_under_test = ":with_process_wrapper",
    )

    native.test_suite(
        name = name,
        tests = [
            ":bootstrap_ignores_cc_common_link_test",
            ":bootstrap_runs_rustc_directly_test",
            ":process_wrapper_uses_bootstrap_test",
            ":rust_binary_uses_process_wrapper_test",
        ],
        **kwargs
    )
