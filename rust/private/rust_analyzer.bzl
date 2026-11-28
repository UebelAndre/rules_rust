# Copyright 2020 Google
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""
Rust Analyzer Bazel rules.

`@rules_rust//tools/rust_analyzer` generates a `rust-project.json` for
rust-analyzer from the `RustAnalyzerInfo` every crate rule provides (see
`rust_analyzer_info.bzl`), the `rust_analyzer_toolchain` resolved for the
host and the artifacts `rust_analyzer_aspect` collects.
"""

load("//rust/platform:triple_mappings.bzl", "system_to_dylib_ext")
load("//rust/private:common.bzl", "rust_common")
load("//rust/private:providers.bzl", "RustAnalyzerGroupInfo", "RustAnalyzerInfo", "RustAnalyzerToolchainInfo")
load(
    "//rust/private:rust_analyzer_info.bzl",
    "EXEC_ROOT_TEMPLATE",
    "OUTPUT_BASE_TEMPLATE",
    "WORKSPACE_TEMPLATE",
    "crate_target",
    "rust_analyzer_group_info",
    "rust_analyzer_info",
)
load("//rust/private:rustc.bzl", "BuildInfo")
load(
    "//rust/private:sysroot.bzl",
    "companion_rust_toolchain",
    "companion_rust_toolchain_attrs",
    "derive_sysroot",
    "symlink_sysroot_bin",
)
load("//rust/private:utils.bzl", "dedent")

def _output_groups(info, rust_generated_srcs):
    return OutputGroupInfo(
        rust_analyzer_proc_macro_dylib = info.proc_macro_dylibs,
        rust_analyzer_src = info.build_info_out_dirs,
        rust_generated_srcs = depset(transitive = rust_generated_srcs),
    )

def _rust_analyzer_aspect_impl(target, ctx):
    rust_generated_srcs = []
    for attr in ["srcs", "deps", "proc_macro_deps"]:
        for dep in getattr(ctx.rule.attr, attr, []):
            if OutputGroupInfo in dep and hasattr(dep[OutputGroupInfo], "rust_generated_srcs"):
                rust_generated_srcs.append(dep[OutputGroupInfo].rust_generated_srcs)

    # The rules of `rules_rust` describe their crates themselves; the aspect
    # only exposes the artifacts rust-analyzer loads as output groups, so
    # that a build of the targets of interest with the aspect produces them.
    if RustAnalyzerInfo in target:
        return [_output_groups(target[RustAnalyzerInfo], rust_generated_srcs)]

    if RustAnalyzerGroupInfo in target:
        group = target[RustAnalyzerGroupInfo]
        return [OutputGroupInfo(
            rust_analyzer_proc_macro_dylib = depset(transitive = [dep.proc_macro_dylibs for dep in group.deps]),
            rust_analyzer_src = depset(transitive = [dep.build_info_out_dirs for dep in group.deps]),
            rust_generated_srcs = depset(transitive = rust_generated_srcs),
        )]

    # A rule of another ruleset which provides `CrateInfo` without a
    # `RustAnalyzerInfo`: describe its crate from its attributes.
    if rust_common.crate_group_info in target:
        info = rust_analyzer_group_info(getattr(ctx.rule.attr, "deps", []))
        return [info, OutputGroupInfo(
            rust_analyzer_proc_macro_dylib = depset(transitive = [dep.proc_macro_dylibs for dep in info.deps]),
            rust_analyzer_src = depset(transitive = [dep.build_info_out_dirs for dep in info.deps]),
            rust_generated_srcs = depset(transitive = rust_generated_srcs),
        )]

    if rust_common.crate_info in target:
        crate_info = target[rust_common.crate_info]
    elif rust_common.test_crate_info in target:
        crate_info = target[rust_common.test_crate_info].crate
    else:
        return []

    # The aspect is applied to every target a `//...` build reaches,
    # including targets of platforms with no Rust toolchain. A crate reached
    # in a configuration without a toolchain cannot be described.
    toolchain = ctx.toolchains[rust_common.toolchain_type]
    if not toolchain:
        return []

    build_info = None
    for dep in getattr(ctx.rule.attr, "deps", []):
        # Save BuildInfo if we find any (for build script output)
        if BuildInfo in dep:
            build_info = dep[BuildInfo]

    info = rust_analyzer_info(
        ctx = ctx,
        attr = ctx.rule.attr,
        toolchain = toolchain,
        crate_info = crate_info,
        build_info = build_info,
        proc_macro_dylib = find_proc_macro_dylib(toolchain, target),
        srcs = getattr(ctx.rule.files, "srcs", []),
    )
    return [info, _output_groups(info, rust_generated_srcs)]

def find_proc_macro_dylib(toolchain, target):
    """Find the proc_macro_dylib of target. Returns None if target crate is not type proc-macro.

    Args:
        toolchain: The current rust toolchain.
        target: The current target.
    Returns:
        (File): The path to the proc macro dylib, or None if this crate is not a proc-macro.
    """
    if rust_common.crate_info in target:
        crate_info = target[rust_common.crate_info]
    elif rust_common.test_crate_info in target:
        crate_info = target[rust_common.test_crate_info].crate
    else:
        return None

    if crate_info.type != "proc-macro":
        return None

    # Use the exec ext: rust-analyzer (host) is what loads the dylib.
    dylib_ext = system_to_dylib_ext(toolchain.exec_triple.system)
    for action in target.actions:
        for output in action.outputs.to_list():
            if output.extension == dylib_ext[1:]:
                return output

    return None

rust_analyzer_aspect = aspect(
    attr_aspects = ["srcs", "deps", "proc_macro_deps", "crate", "actual", "proto"],
    implementation = _rust_analyzer_aspect_impl,
    # Optional so that the aspect propagates through, and is skipped on, the
    # targets of a platform without a Rust toolchain rather than failing
    # their analysis. `required_providers` would stop it at wrapper rules
    # which forward `CrateInfo` without advertising it.
    toolchains = [
        config_common.toolchain_type(rust_common.toolchain_type, mandatory = False),
    ],
    doc = dedent("""\
        Collects the artifacts rust-analyzer loads for the crates a target depends on.

        `rust_analyzer_proc_macro_dylib` holds the proc-macro dylibs,
        `rust_analyzer_src` the build script output directories and
        `rust_generated_srcs` the generated sources of the transitive crates.
        `@rules_rust//tools/rust_analyzer` builds these groups for the
        targets of a project after reading the crate graph from the
        `RustAnalyzerInfo` of each crate. The aspect also describes the
        crates of rules outside `rules_rust` which provide `CrateInfo` without
        a `RustAnalyzerInfo` of their own.
    """),
)

def _rlocationpath(file, workspace_name):
    if file.short_path.startswith("../"):
        return file.short_path[len("../"):]

    return "{}/{}".format(workspace_name, file.short_path)

def _rust_src_library(files):
    """The `library` directory of the `rust-src` component, as a path for `rust-project.json`.

    `rust-src` installs the sources of the standard library at
    `lib/rustlib/src/rust/library` in a sysroot, and rust-analyzer reads
    them from `sysroot_src`. The directory is found through `core`'s crate
    root, so the files may come from any layout: a repository the `rust`
    module extension generated, a sysroot checked into the workspace, or a
    generated one.

    Args:
        files (list[File]): The files of the `rust-src` component.

    Returns:
        str: The directory, starting with the placeholder of the root it is
            under, or `None` when `core` is not among `files`.
    """
    marker = "library/core/src/lib.rs"
    for file in files:
        if file.short_path != marker and not file.short_path.endswith("/" + marker):
            continue
        library = file.path[:-len("/core/src/lib.rs")]
        if library.startswith("external/"):
            # Sources of an external repository, at their place under the
            # output base rather than through the execution root's
            # ephemeral `external/` symlinks.
            return OUTPUT_BASE_TEMPLATE + library
        if file.is_source:
            return WORKSPACE_TEMPLATE + library
        return EXEC_ROOT_TEMPLATE + library
    return None

def _rust_analyzer_toolchain_impl(ctx):
    # rust-analyzer runs `bin/rustc` of its sysroot for the cfgs of each
    # target and looks for the proc-macro server in `libexec/`, and the
    # server loads the libraries of the `rustc` which built the proc-macro
    # crates. The toolchain therefore derives a sysroot of its own from the
    # one of its `rust_toolchain`, mirroring it and adding `bin/rust-analyzer`
    # and `libexec/rust-analyzer-proc-macro-srv`. See `//rust/private:sysroot.bzl`.
    rust_toolchain = companion_rust_toolchain(ctx, "rust-analyzer")
    sysroot = derive_sysroot(
        ctx = ctx,
        name = ctx.label.name,
        base_path = rust_toolchain.sysroot,
        base_files = rust_toolchain.sysroot_files,
        bins = [ctx.file.rust_analyzer],
    )
    files = [sysroot.files]
    rust_analyzer = sysroot.bins[ctx.file.rust_analyzer.basename]
    rustc = sysroot.mirrored["bin/" + rust_toolchain.rustc.basename]

    proc_macro_srv = None
    if ctx.file.proc_macro_srv:
        proc_macro_srv = symlink_sysroot_bin(
            ctx = ctx,
            name = ctx.label.name,
            directory = "libexec",
            target = ctx.file.proc_macro_srv,
        )
        files.append(depset([proc_macro_srv]))

    sysroot_src = _rust_src_library(ctx.files.rust_src)
    if ctx.attr.rust_src and not sysroot_src:
        fail("{}: `rust_src` ({}) holds no `library/core/src/lib.rs`. It should list the files of the `rust-src` component.".format(
            ctx.label,
            ctx.attr.rust_src.label,
        ))

    make_variables = {
        "RUST_ANALYZER": rust_analyzer.path,
        "RUST_ANALYZER_RLOCATIONPATH": _rlocationpath(rust_analyzer, ctx.workspace_name),
    }
    if proc_macro_srv:
        make_variables.update({
            "RUST_ANALYZER_PROC_MACRO_SRV": proc_macro_srv.path,
            "RUST_ANALYZER_PROC_MACRO_SRV_RLOCATIONPATH": _rlocationpath(proc_macro_srv, ctx.workspace_name),
        })
    make_variable_info = platform_common.TemplateVariableInfo(make_variables)

    toolchain = platform_common.ToolchainInfo(
        rust_analyzer = rust_analyzer,
        proc_macro_srv = proc_macro_srv,
        # The `rustc` of this sysroot, which rust-analyzer runs from it.
        rustc = rustc,
        sysroot = sysroot.path,
        sysroot_anchor = sysroot.anchor,
        sysroot_short_path = sysroot.short_path,
        # The sysroot this one was derived from, so consumers can check that
        # the `rust_toolchain` they resolved is the same one.
        rust_sysroot_anchor = rust_toolchain.sysroot_anchor,
        # The sources of the standard library, where rust-analyzer reads
        # them (`sysroot_src` in `rust-project.json`), or `None`.
        sysroot_src = sysroot_src,
        rust_src = depset(ctx.files.rust_src),
        all_files = depset(transitive = files),
        make_variables = make_variable_info,
        version = rust_toolchain.version,
        iso_date = rust_toolchain.iso_date,
        channel = rust_toolchain.channel,
    )

    return [
        toolchain,
        make_variable_info,
    ]

rust_analyzer_toolchain = rule(
    implementation = _rust_analyzer_toolchain_impl,
    doc = """\
A toolchain providing [rust-analyzer](https://rust-analyzer.github.io/).

`@rules_rust//tools/rust_analyzer` resolves
`@rules_rust//rust/rust_analyzer:toolchain_type` for the `rust-analyzer`
binary, its proc-macro server and the sysroot it describes to rust-analyzer
in `rust-project.json`.

The toolchain derives its sysroot from the one of its `rust_toolchain`: the
same `rustc`, libraries and standard library, plus `bin/rust-analyzer` and
`libexec/rust-analyzer-proc-macro-srv`. rust-analyzer runs the `rustc` of the
sysroot it is given to learn the cfgs of each crate's target, finds the
proc-macro server in that sysroot's `libexec/`, and the server loads the
libraries of the `rustc` which compiled the proc-macro crates, so all three
have to come from one Rust release. `rust_src` names the sources of the
standard library, the `rust-src` component of the same release, which
rust-analyzer reads from `sysroot_src`.

The `rust` module extension declares one `rust_analyzer_toolchain` in the
repository of every `rust_toolchain` it registers, bound to it through
`rust_toolchain`, and registers the two together. A `rust_analyzer_toolchain`
which leaves `rust_toolchain` unset derives from the `rust_toolchain`
resolved for `@rules_rust//rust:toolchain_type` instead and states its
release through `version`, `iso_date` and `channel`, which the resolved
toolchain must agree with; the two ways exclude each other. Either way the
toolchain advertises the `version`, `iso_date` and `channel` of the
`rust_toolchain` it derives from.

`$(RUST_ANALYZER)`, `$(RUST_ANALYZER_RLOCATIONPATH)` and, when
`proc_macro_srv` is set, `$(RUST_ANALYZER_PROC_MACRO_SRV)` and
`$(RUST_ANALYZER_PROC_MACRO_SRV_RLOCATIONPATH)` are available as Make
variables to targets which list
`@rules_rust//rust/toolchain:current_rust_analyzer_toolchain`, a
`rust_analyzer_toolchain_alias`, in `toolchains`.
""",
    attrs = dict({
        "proc_macro_srv": attr.label(
            doc = (
                "The `rust-analyzer-proc-macro-srv` binary of the `rust_toolchain`'s release, found in the " +
                "`libexec/` directory of its `rustc` component. Can be a direct source or a filegroup " +
                "containing one item."
            ),
            allow_single_file = True,
            cfg = "exec",
        ),
        "rust_analyzer": attr.label(
            doc = "The `rust-analyzer` binary. Can be a direct source or a filegroup containing one item.",
            allow_single_file = True,
            cfg = "exec",
            mandatory = True,
        ),
        "rust_src": attr.label(
            doc = (
                "The files of the `rust-src` component of the `rust_toolchain`'s release: the sources of the " +
                "standard library, with `library/core/src/lib.rs` among them. Required for " +
                "`@rules_rust//tools/rust_analyzer` to describe the sysroot to rust-analyzer."
            ),
            allow_files = True,
        ),
    }, **companion_rust_toolchain_attrs("rust-analyzer")),
    toolchains = [
        config_common.toolchain_type(rust_common.toolchain_type, mandatory = False),
    ],
)

def _rust_analyzer_toolchain_alias_impl(ctx):
    toolchain = ctx.toolchains[rust_common.rust_analyzer_toolchain_type]
    if not toolchain:
        if ctx.attr.mandatory:
            fail("{}: no `rust_analyzer_toolchain` is registered for the current platform".format(ctx.label))
        return []

    return [
        toolchain,
        toolchain.make_variables,
        # A `genrule` sees only the `files` of its `tools`, and this rule is
        # not executable so its runfiles are never used. The whole sysroot has
        # to be in `files`.
        DefaultInfo(
            files = toolchain.all_files,
            runfiles = ctx.runfiles(transitive_files = toolchain.all_files),
        ),
    ]

rust_analyzer_toolchain_alias = rule(
    doc = """\
A target standing in for the `rust_analyzer_toolchain` resolved for the current platform.

The alias forwards the toolchain's providers, its Make variables
(`$(RUST_ANALYZER)`, `$(RUST_ANALYZER_PROC_MACRO_SRV)`, ...) and its files:
the sysroot `rust-analyzer` and the proc-macro server run from, so that they
run from a `genrule`'s `tools` on any executor.
`@rules_rust//rust/toolchain:current_rust_analyzer_toolchain` is the alias
`rules_rust` declares.

This follows `cc_toolchain_alias` from `rules_cc`.
""",
    implementation = _rust_analyzer_toolchain_alias_impl,
    attrs = {
        "mandatory": attr.bool(
            doc = "Whether to fail when no toolchain is registered. When `False`, the target provides nothing instead.",
            default = True,
        ),
    },
    toolchains = [
        config_common.toolchain_type(rust_common.rust_analyzer_toolchain_type, mandatory = False),
    ],
)

def _rust_analyzer_detect_sysroot_impl(ctx):
    toolchain = ctx.toolchains[rust_common.rust_analyzer_toolchain_type]
    rust_toolchain = ctx.toolchains[rust_common.toolchain_type]

    if not toolchain.sysroot_src:
        fail((
            "{}: the `rust_analyzer_toolchain` resolved for this platform sets no `rust_src`. " +
            "rust-analyzer needs the sources of the standard library, the `rust-src` component of the release."
        ).format(ctx.label))

    return [
        RustAnalyzerToolchainInfo(
            # The derived sysroot is an output tree: rust-analyzer runs its
            # `bin/rustc` and finds `libexec/rust-analyzer-proc-macro-srv` there.
            sysroot = EXEC_ROOT_TEMPLATE + toolchain.sysroot,
            sysroot_src = toolchain.sysroot_src,
            # The target of this, the host, configuration: the generator
            # lists its crates ahead of those of other targets.
            target = crate_target(rust_toolchain) if rust_toolchain else "",
            # The release of the `rust_toolchain`, for the generator to gate
            # the `rust-project.json` features rust-analyzer learned over time.
            # Empty when the toolchain does not state it; the generator then
            # assumes the oldest supported rust-analyzer.
            version = toolchain.version,
        ),
        DefaultInfo(files = toolchain.all_files),
        # The generator builds this group so that the sysroot exists in the
        # output base its queries run against, however many builds and
        # `bazel clean`s ago rust-analyzer was set up.
        OutputGroupInfo(
            rust_analyzer_toolchain = toolchain.all_files,
        ),
    ]

rust_analyzer_detect_sysroot = rule(
    implementation = _rust_analyzer_detect_sysroot_impl,
    toolchains = [
        rust_common.rust_analyzer_toolchain_type,
        config_common.toolchain_type(rust_common.toolchain_type, mandatory = False),
    ],
    doc = dedent("""\
        Describe the sysroot of the resolved `rust_analyzer_toolchain` to
        `@rules_rust//tools/rust_analyzer` through `RustAnalyzerToolchainInfo`,
        and lay the sysroot out in the `rust_analyzer_toolchain` output group.
    """),
)
