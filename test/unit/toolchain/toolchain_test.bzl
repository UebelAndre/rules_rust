"""Unit tests for rust toolchains."""

load("@bazel_skylib//rules:common_settings.bzl", "bool_flag")
load("@bazel_skylib//rules:write_file.bzl", "write_file")
load("@rules_rust_toolchain_test_target_json//:defs.bzl", "TARGET_JSON")
load("@rules_testing//lib:analysis_test.bzl", "analysis_test", "test_suite")
load("@rules_testing//lib:truth.bzl", "matching")
load("@rules_testing//lib:util.bzl", "util")
load("//rust:defs.bzl", "rust_library", "rust_lto_flag")
load("//rust:rust_common.bzl", "RustToolchainInfo")
load("//rust:toolchain.bzl", "rust_stdlib_filegroup", "rust_toolchain")
load("//rust/platform:triple.bzl", "triple")

# buildifier: disable=bzl-visibility
load("//rust/private:providers.bzl", "PROCESS_WRAPPER", "RUST_TOOLCHAIN_SETTINGS", "rust_toolchain_info_fields")

def _toolchain_specifies_target_triple_test_impl(env, target):
    toolchain_info = target[platform_common.ToolchainInfo]

    env.expect.where(
        detail = "target_json should be None",
    ).that_bool(toolchain_info.target_json == None).equals(True)
    env.expect.that_str(toolchain_info.target_flag_value).equals("toolchain-test-triple")
    env.expect.where(
        detail = "target_triple should equal triple('toolchain-test-triple')",
    ).that_bool(toolchain_info.target_triple == triple("toolchain-test-triple")).equals(True)
    env.expect.that_str(toolchain_info.target_arch).equals("toolchain")

def _toolchain_specifies_target_json_test_impl(env, target):
    toolchain_info = target[platform_common.ToolchainInfo]

    env.expect.where(
        detail = "target_triple should be None",
    ).that_bool(toolchain_info.target_triple == None).equals(True)
    env.expect.that_str(toolchain_info.target_arch).equals("x86_64")

    # The specific name here is not as valuable as identifying that `target_json` is a json file
    expected_basename = "{}.target.json".format(target.label.name)
    env.expect.that_str(toolchain_info.target_json.basename).equals(expected_basename)

    # The value is expected to be to a generated file in bazel-out.
    env.expect.that_str(type(toolchain_info.target_flag_value)).equals("File")
    target_path = toolchain_info.target_flag_value.path
    env.expect.where(
        detail = "target_flag_value.path ({}) should start with 'bazel-out/'".format(target_path),
    ).that_bool(target_path.startswith("bazel-out/")).equals(True)
    expected_suffix = "/bin/{}/{}".format(env.ctx.label.package, expected_basename)
    env.expect.where(
        detail = "target_flag_value.path ({}) should end with '{}'".format(target_path, expected_suffix),
    ).that_bool(target_path.endswith(expected_suffix)).equals(True)

def _toolchain_location_expands_linkflags_impl(env, target):
    toolchain_info = target[platform_common.ToolchainInfo]
    user_link_flags = toolchain_info.stdlib_linkflags.linking_context.linker_inputs.to_list()[0].user_link_flags

    env.expect.that_str(user_link_flags[0]).equals("test:test/unit/toolchain/config.txt")
    env.expect.that_str(user_link_flags[1]).equals("test:sysroot=" + toolchain_info.sysroot)

def _toolchain_location_expands_extra_rustc_flags_impl(env, target):
    toolchain_info = target[platform_common.ToolchainInfo]

    env.expect.that_str(toolchain_info.extra_rustc_flags[0]).equals(
        "extra_rustc_flags:test/unit/toolchain/config.txt",
    )
    env.expect.that_str(toolchain_info.extra_rustc_flags[1]).equals(
        "extra_rustc_flags:sysroot=" + toolchain_info.sysroot,
    )

def _toolchain_uses_custom_lto_flag_test_impl(env, target):
    toolchain_info = target[platform_common.ToolchainInfo]

    env.expect.that_str(toolchain_info.lto.mode).equals("fat")

def _std_libs_support_srcs_outside_package_test_impl(env, target):
    symlinks = [a for a in target.actions if a.mnemonic == "Symlink"]
    env.expect.that_collection(symlinks).has_size(2)

    rlib_symlink = symlinks[0].outputs.to_list()[0]
    env.expect.that_file(rlib_symlink).short_path_equals(target.label.package + "/core.rlib")

    a_symlink = symlinks[1].outputs.to_list()[0]
    env.expect.that_file(a_symlink).short_path_equals(target.label.package + "/libcore.a")

def _toolchain_info_is_carried_by_toolchain_info_test_impl(env, target):
    """`rust_toolchain` returns a `RustToolchainInfo`, and its `ToolchainInfo` carries the same data.

    Rules outside `rules_rust` read the fields off
    `ctx.toolchains["@rules_rust//rust:toolchain_type"]`, so every field of the
    provider is on the `ToolchainInfo` too, with the provider itself as
    `rust_toolchain_info`.
    """
    info = target[RustToolchainInfo]
    toolchain = target[platform_common.ToolchainInfo]
    env.expect.where(
        detail = "`ToolchainInfo.rust_toolchain_info` should be the `RustToolchainInfo`",
    ).that_bool(info == toolchain.rust_toolchain_info).equals(True)
    for field, value in rust_toolchain_info_fields(info).items():
        env.expect.where(
            detail = "`ToolchainInfo` lacks `{}`".format(field),
        ).that_bool(hasattr(toolchain, field)).equals(True)
        env.expect.where(
            detail = "`ToolchainInfo.{}` should equal the provider's".format(field),
        ).that_bool(value == getattr(toolchain, field, None)).equals(True)

def _toolchain_info_rejects_another_setting_test_impl(env, target):
    env.expect.that_target(target).failures().contains_predicate(
        matching.str_matches("only a rule whose `_codegen_units` is `"),
    )

def _toolchain_info_rejects_a_missing_setting_test_impl(env, target):
    env.expect.that_target(target).failures().contains_predicate(
        matching.str_matches("only a rule with the attribute `_no_std` (defaulting to `"),
    )

def _toolchain_info_rejects_the_wrong_process_wrapper_test_impl(env, target):
    env.expect.that_target(target).failures().contains_predicate(
        matching.str_matches("only a rule with no `_process_wrapper` can construct a bootstrapping `RustToolchainInfo`"),
    )

# The targets these tests analyze fail in every configuration, so outside the
# tests they are incompatible rather than broken: `manual` keeps them out of
# wildcard builds, but `cquery` and `aquery` analyze them all the same. The
# tests flip this flag through their transition.
_NEGATIVE_TESTS_FLAG = Label("//test/unit/toolchain:negative_toolchain_tests")

def _construct_toolchain_info_impl(ctx):
    """A rule which is not `rust_toolchain` constructing a `RustToolchainInfo`."""
    return [RustToolchainInfo(ctx = ctx)]

def _construct_bootstrapping_toolchain_info_impl(ctx):
    """A rule claiming to build the process wrapper while carrying it."""
    return [RustToolchainInfo(ctx = ctx, _bootstrapping = True)]

_PROCESS_WRAPPER_ATTRS = {
    "_process_wrapper": attr.label(
        default = PROCESS_WRAPPER,
        executable = True,
        cfg = "exec",
    ),
}

_toolchain_reading_another_setting = rule(
    implementation = _construct_toolchain_info_impl,
    attrs = {
        name: attr.label(default = setting)
        for name, setting in RUST_TOOLCHAIN_SETTINGS.items()
    } | _PROCESS_WRAPPER_ATTRS | {
        "_codegen_units": attr.label(default = Label("//rust/settings:pipelined_compilation")),
    },
)

_toolchain_bootstrapping_with_the_process_wrapper = rule(
    implementation = _construct_bootstrapping_toolchain_info_impl,
    attrs = {
        name: attr.label(default = setting)
        for name, setting in RUST_TOOLCHAIN_SETTINGS.items()
    } | _PROCESS_WRAPPER_ATTRS,
)

_toolchain_missing_a_setting = rule(
    implementation = _construct_toolchain_info_impl,
    attrs = {
        name: attr.label(default = setting)
        for name, setting in RUST_TOOLCHAIN_SETTINGS.items()
        if name != "_no_std"
    } | _PROCESS_WRAPPER_ATTRS,
)

def _toolchain_without_std_test_impl(env, target):
    """A toolchain with no `rust_std` has no standard library to search, link or instrument."""
    toolchain_info = target[platform_common.ToolchainInfo]

    env.expect.that_collection(toolchain_info.rust_std.to_list()).contains_exactly([])
    env.expect.that_collection(toolchain_info.rust_std_paths.to_list()).contains_exactly([])
    env.expect.where(
        detail = "rust_std_dylib should be None",
    ).that_bool(toolchain_info.rust_std_dylib == None).equals(True)
    env.expect.that_bool(toolchain_info.coverage_supported).equals(False)
    env.expect.where(
        detail = "libstd_and_allocator_ccinfo should be None",
    ).that_bool(toolchain_info.libstd_and_allocator_ccinfo == None).equals(True)
    env.expect.where(
        detail = "the sysroot is still generated, for the tools in it",
    ).that_bool(toolchain_info.sysroot_anchor != None).equals(True)

def _rust_std_owns_target_lib_test_impl(env, target):
    """A `rust_std` built in the workspace lands in `lib/rustlib/<triple>/lib`, and `rustc_lib`'s copy of the distribution's standard library stays out of it."""
    toolchain_info = target[platform_common.ToolchainInfo]

    sysroot = toolchain_info.sysroot
    relative = [
        file.path[len(sysroot) + 1:]
        for file in toolchain_info.sysroot_files.to_list()
        if file.path.startswith(sysroot + "/")
    ]
    env.expect.that_collection(relative).contains_exactly([
        "bin/mock_rustc.exe",
        "lib/librustc_driver-mock.so",
        "lib/rustlib/toolchain-test-triple/lib/libcore-built.rlib",
        "rust.sysroot",
    ])

def _crate_built_without_std_test_impl(env, target):
    """A crate built with such a toolchain gets `core` from `deps` and no standard library search path."""
    actions = [action for action in target.actions if action.mnemonic == "Rustc"]
    env.expect.that_collection(actions).has_size(1)
    argv = actions[0].argv
    env.expect.where(
        detail = "unexpected library search path in {}".format(argv),
    ).that_bool("-L" in argv).equals(False)
    env.expect.where(
        detail = "`core` comes from `deps`: {}".format(argv),
    ).that_bool(any([arg.startswith("--extern=core=") for arg in argv])).equals(True)
    env.expect.where(
        detail = "the sysroot is still passed, for the tools in it: {}".format(argv),
    ).that_bool(any([arg.startswith("--sysroot=") for arg in argv])).equals(True)

def _assembled_from_host_toolchain_test_impl(env, target):
    """A toolchain assembled from the registered toolchain's files lays them out as a distribution would."""
    toolchain_info = target[platform_common.ToolchainInfo]

    sysroot = toolchain_info.sysroot
    relative = [
        file.path[len(sysroot) + 1:]
        for file in toolchain_info.sysroot_files.to_list()
        if file.path.startswith(sysroot + "/")
    ]
    env.expect.where(
        detail = "the host's compiler libraries are in the tree: {}".format(relative),
    ).that_bool(len(relative) > 2).equals(True)
    for path in relative:
        env.expect.where(
            detail = "{} is not laid out as a distribution's file".format(path),
        ).that_bool(path == "rust.sysroot" or path.startswith(("bin/", "lib/"))).equals(True)
    env.expect.that_collection(relative).contains("bin/" + toolchain_info.rustc.basename)

def _define_shared_targets():
    util.helper_target(
        bool_flag,
        name = _NEGATIVE_TESTS_FLAG.name,
        build_setting_default = False,
    )
    util.helper_target(
        native.config_setting,
        name = "negative_toolchain_tests_enabled",
        flag_values = {str(_NEGATIVE_TESTS_FLAG): "True"},
    )
    util.helper_target(
        native.filegroup,
        name = "stdlib_srcs",
        srcs = ["config.txt"],
    )
    util.helper_target(
        rust_stdlib_filegroup,
        name = "std_libs",
        srcs = [":stdlib_srcs"],
    )
    util.helper_target(
        write_file,
        name = "mock_rustc",
        out = "mock_rustc.exe",
        content = [],
        is_executable = True,
    )
    util.helper_target(
        write_file,
        name = "mock_rust_lld",
        out = "mock_rust_lld.exe",
        content = [],
        is_executable = True,
    )
    util.helper_target(
        write_file,
        name = "mock_rustdoc",
        out = "mock_rustdoc.exe",
        content = [],
        is_executable = True,
    )

    # A toolchain without a standard library, which `crate_built_without_std_test`
    # puts ahead of the registered ones.
    util.helper_target(
        rust_toolchain,
        name = "rust_no_std_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_doc = ":mock_rustdoc",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_triple = "toolchain-test-triple",
    )
    util.helper_target(
        native.toolchain,
        name = "no_std_toolchain",
        toolchain = ":rust_no_std_toolchain",
        toolchain_type = "//rust:toolchain_type",
    )

def _toolchain_without_std_test(name):
    analysis_test(
        name = name,
        impl = _toolchain_without_std_test_impl,
        target = ":rust_no_std_toolchain",
    )

def _crate_built_without_std_test(name):
    # A crate built with the toolchain without a standard library, which
    # brings its own `core`.
    util.helper_target(
        write_file,
        name = name + "_core_src",
        out = name + "_core.rs",
        content = ["#![no_std]"],
    )
    util.helper_target(
        rust_library,
        name = name + "_core",
        srcs = [":" + name + "_core_src"],
        crate_name = "core",
        edition = "2021",
    )
    util.helper_target(
        write_file,
        name = name + "_crate_src",
        out = name + "_crate.rs",
        content = ["#![no_std]"],
    )
    util.helper_target(
        rust_library,
        name = name + "_crate",
        srcs = [":" + name + "_crate_src"],
        edition = "2021",
        deps = [":" + name + "_core"],
    )
    analysis_test(
        name = name,
        impl = _crate_built_without_std_test_impl,
        target = ":" + name + "_crate",
        config_settings = {
            "//command_line_option:extra_toolchains": [str(Label("//test/unit/toolchain:no_std_toolchain"))],
        },
    )

def _rust_std_owns_target_lib_test(name):
    # A standard library built in the workspace, for a toolchain whose
    # compiler libraries carry the distribution's own, as a host compiler's do.
    util.helper_target(
        write_file,
        name = name + "_built_core",
        out = "libcore-built.rlib",
        content = [],
    )
    util.helper_target(
        rust_stdlib_filegroup,
        name = name + "_built_std_libs",
        srcs = [":" + name + "_built_core"],
    )
    util.helper_target(
        write_file,
        name = name + "_distribution_rustc_driver",
        out = "lib/librustc_driver-mock.so",
        content = [],
    )
    util.helper_target(
        write_file,
        name = name + "_distribution_std_rmeta",
        out = "lib/rustlib/toolchain-test-triple/lib/libstd-distribution.rmeta",
        content = [],
    )
    util.helper_target(
        native.filegroup,
        name = name + "_distribution_rustc_lib",
        srcs = [
            ":" + name + "_distribution_rustc_driver",
            ":" + name + "_distribution_std_rmeta",
        ],
    )
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_std = ":" + name + "_built_std_libs",
        rustc = ":mock_rustc",
        rustc_lib = ":" + name + "_distribution_rustc_lib",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_triple = "toolchain-test-triple",
    )
    analysis_test(
        name = name,
        impl = _rust_std_owns_target_lib_test_impl,
        target = ":" + name + "_toolchain",
    )

def _toolchain_specifies_target_triple_test(name):
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_doc = ":mock_rustdoc",
        rust_std = ":std_libs",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_triple = "toolchain-test-triple",
    )
    analysis_test(
        name = name,
        impl = _toolchain_specifies_target_triple_test_impl,
        target = ":" + name + "_toolchain",
    )

def _toolchain_specifies_target_json_test(name):
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_doc = ":mock_rustdoc",
        rust_std = ":std_libs",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_json = json.encode(TARGET_JSON),
    )
    analysis_test(
        name = name,
        impl = _toolchain_specifies_target_json_test_impl,
        target = ":" + name + "_toolchain",
    )

def _toolchain_specifies_inline_target_json_test(name):
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_doc = ":mock_rustdoc",
        rust_std = ":std_libs",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_json = json.encode(
            {
                "arch": "x86_64",
                "env": "gnu",
                "llvm-target": "x86_64-unknown-linux-gnu",
                "target-family": ["unix"],
                "target-pointer-width": "64",
            },
        ),
    )
    analysis_test(
        name = name,
        impl = _toolchain_specifies_target_json_test_impl,
        target = ":" + name + "_toolchain",
    )

def _define_location_expand_toolchain(name):
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_doc = ":mock_rustdoc",
        rust_std = ":std_libs",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = ["test:$(location :stdlib_srcs)", "test:sysroot=$(RUST_SYSROOT)"],  # buildifier: disable=make-location
        extra_rustc_flags = [
            "extra_rustc_flags:$(location :stdlib_srcs)",  # buildifier: disable=make-location
            "extra_rustc_flags:sysroot=$(RUST_SYSROOT)",
        ],
        target_json = json.encode(TARGET_JSON),
    )

def _toolchain_location_expands_linkflags_test(name):
    _define_location_expand_toolchain(name)
    analysis_test(
        name = name,
        impl = _toolchain_location_expands_linkflags_impl,
        target = ":" + name + "_toolchain",
    )

def _toolchain_location_expands_extra_rustc_flags_test(name):
    _define_location_expand_toolchain(name)
    analysis_test(
        name = name,
        impl = _toolchain_location_expands_extra_rustc_flags_impl,
        target = ":" + name + "_toolchain",
    )

def _toolchain_uses_custom_lto_flag_test(name):
    util.helper_target(
        rust_lto_flag,
        name = name + "_fat_lto",
        build_setting_default = "fat",
    )
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        lto = ":" + name + "_fat_lto",
        rust_doc = ":mock_rustdoc",
        rust_std = ":std_libs",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_triple = "toolchain-test-triple",
    )
    analysis_test(
        name = name,
        impl = _toolchain_uses_custom_lto_flag_test_impl,
        target = ":" + name + "_toolchain",
    )

def _std_libs_support_srcs_outside_package_test(name):
    util.helper_target(
        rust_stdlib_filegroup,
        name = name + "_std_libs",
        srcs = ["//test/unit/toolchain/subpackage:std_libs_srcs"],
    )
    analysis_test(
        name = name,
        impl = _std_libs_support_srcs_outside_package_test_impl,
        target = ":" + name + "_std_libs",
    )

def _negative_toolchain_target(rule, name):
    util.helper_target(
        rule,
        name = name,
        target_compatible_with = select({
            ":negative_toolchain_tests_enabled": [],
            "//conditions:default": ["@platforms//:incompatible"],
        }),
    )

def _toolchain_info_is_carried_by_toolchain_info_test(name):
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rust_doc = ":mock_rustdoc",
        rust_std = ":std_libs",
        rustc = ":mock_rustc",
        linker = ":mock_rust_lld",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_triple = "toolchain-test-triple",
    )
    analysis_test(
        name = name,
        impl = _toolchain_info_is_carried_by_toolchain_info_test_impl,
        target = ":" + name + "_toolchain",
    )

def _toolchain_info_rejects_another_setting_test(name):
    _negative_toolchain_target(_toolchain_reading_another_setting, name + "_toolchain")
    analysis_test(
        name = name,
        impl = _toolchain_info_rejects_another_setting_test_impl,
        target = ":" + name + "_toolchain",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )

def _toolchain_info_rejects_a_missing_setting_test(name):
    _negative_toolchain_target(_toolchain_missing_a_setting, name + "_toolchain")
    analysis_test(
        name = name,
        impl = _toolchain_info_rejects_a_missing_setting_test_impl,
        target = ":" + name + "_toolchain",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )

def _toolchain_info_rejects_the_wrong_process_wrapper_test(name):
    _negative_toolchain_target(_toolchain_bootstrapping_with_the_process_wrapper, name + "_toolchain")
    analysis_test(
        name = name,
        impl = _toolchain_info_rejects_the_wrong_process_wrapper_test_impl,
        target = ":" + name + "_toolchain",
        expect_failure = True,
        config_settings = {str(_NEGATIVE_TESTS_FLAG): True},
    )

def _assembled_from_host_toolchain_test(name):
    # A toolchain assembled from the files of the toolchain registered for
    # the execution platform, as a toolchain for another target or with
    # another standard library is.
    util.helper_target(
        rust_toolchain,
        name = name + "_toolchain",
        binary_ext = "",
        dylib_ext = ".so",
        exec_triple = "x86_64-unknown-none",
        rustc = "//rust/toolchain:current_rustc_files",
        rustc_lib = "//rust/toolchain:current_rustc_lib_files",
        staticlib_ext = ".a",
        stdlib_linkflags = [],
        target_triple = "toolchain-test-triple",
    )
    analysis_test(
        name = name,
        impl = _assembled_from_host_toolchain_test_impl,
        target = ":" + name + "_toolchain",
    )

def toolchain_test_suite(name):
    """Entry-point macro called from the BUILD file.

    Args:
        name (str): The name of the test suite.
    """
    _define_shared_targets()

    test_suite(
        name = name,
        tests = [
            _toolchain_info_is_carried_by_toolchain_info_test,
            _toolchain_info_rejects_another_setting_test,
            _toolchain_info_rejects_a_missing_setting_test,
            _toolchain_info_rejects_the_wrong_process_wrapper_test,
            _toolchain_specifies_target_triple_test,
            _toolchain_specifies_target_json_test,
            _toolchain_specifies_inline_target_json_test,
            _toolchain_location_expands_linkflags_test,
            _toolchain_location_expands_extra_rustc_flags_test,
            _toolchain_uses_custom_lto_flag_test,
            _std_libs_support_srcs_outside_package_test,
            _toolchain_without_std_test,
            _crate_built_without_std_test,
            _rust_std_owns_target_lib_test,
            _assembled_from_host_toolchain_test,
        ],
    )
