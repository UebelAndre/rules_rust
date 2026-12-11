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
    "rust_release",
)
load("//rust/private:rustc.bzl", "BuildInfo")
load(
    "//rust/private:sysroot.bzl",
    "companion_rust_toolchain",
    "companion_rust_toolchain_attrs",
    "derive_sysroot",
    "symlink_sysroot_bin",
)
load("//rust/private:utils.bzl", "dedent", "rlocationpath")

def _output_groups(ctx, info, rust_generated_srcs):
    # The sysroot of the configuration the crate is compiled in. Only a
    # crate of another Rust release than the host's has one of its own.
    toolchains = _forwarded(ctx, "rust_analyzer_toolchain")
    toolchain = ctx.toolchains[rust_common.rust_analyzer_toolchain_type]
    if toolchain:
        toolchains.append(depset([toolchain.sysroot_info], transitive = [toolchain.all_files]))

    # The crate spec can point rust-analyzer at the crate's own generated sources, or
    # at the bazel-out copies rules_rust makes of its other sources when it mixes the
    # two (see `transform_sources`), so build those too.
    own_generated_srcs = [src for src in info.crate.srcs.to_list() if not src.is_source]
    return OutputGroupInfo(
        rust_analyzer_proc_macro_dylib = info.proc_macro_dylibs,
        rust_analyzer_src = info.build_info_out_dirs,
        rust_generated_srcs = depset(own_generated_srcs, transitive = rust_generated_srcs),
        rust_analyzer_toolchain = depset(transitive = toolchains),
    )

def _forwarded(ctx, group):
    """The output group `group` of the targets this target's attributes name.

    The aspect collects them from every attribute, so a rule which builds a
    crate in another configuration only has to attach the aspect to the
    attribute naming the crate for the artifacts of that crate to be built
    through it. It forwards nothing itself.
    """
    groups = []
    for name in dir(ctx.rule.attr):
        value = getattr(ctx.rule.attr, name)
        for dep in value if type(value) == "list" else [value]:
            if type(dep) == "Target" and OutputGroupInfo in dep and hasattr(dep[OutputGroupInfo], group):
                groups.append(getattr(dep[OutputGroupInfo], group))
    return groups

def _rust_analyzer_aspect_impl(target, ctx):
    rust_generated_srcs = _forwarded(ctx, "rust_generated_srcs")

    # The rules of `rules_rust` describe their crates themselves; the aspect
    # only exposes the artifacts rust-analyzer loads as output groups, so
    # that a build of the targets of interest with the aspect produces them.
    if RustAnalyzerInfo in target:
        return [_output_groups(ctx, target[RustAnalyzerInfo], rust_generated_srcs)]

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
        # Not a crate: what the aspect produced below this target is built
        # through it.
        return [OutputGroupInfo(
            rust_analyzer_proc_macro_dylib = depset(transitive = _forwarded(ctx, "rust_analyzer_proc_macro_dylib")),
            rust_analyzer_src = depset(transitive = _forwarded(ctx, "rust_analyzer_src")),
            rust_generated_srcs = depset(transitive = rust_generated_srcs),
            rust_analyzer_toolchain = depset(transitive = _forwarded(ctx, "rust_analyzer_toolchain")),
        )]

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
    return [info, _output_groups(ctx, info, rust_generated_srcs)]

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
        config_common.toolchain_type(rust_common.rust_analyzer_toolchain_type, mandatory = False),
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

def _rust_src_library(files):
    """The `library` directory of the `rust-src` component.

    `rust-src` installs the sources of the standard library at
    `lib/rustlib/src/rust/library` in a sysroot, and rust-analyzer reads
    them from `sysroot_src`. The directory is found through `core`'s crate
    root, so the files may come from any layout: a repository the `rust`
    module extension generated, a sysroot checked into the workspace, or a
    generated one.

    Args:
        files (list[File]): The files of the `rust-src` component.

    Returns:
        struct: `path`, the directory's path in the execution root, and
            `template`, the same directory for `rust-project.json`,
            starting with the placeholder of the root it is under. `None`
            when `core` is not among `files`.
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
            template = OUTPUT_BASE_TEMPLATE + library
        elif file.is_source:
            template = WORKSPACE_TEMPLATE + library
        else:
            template = EXEC_ROOT_TEMPLATE + library
        return struct(path = library, template = template)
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

    rust_src = _rust_src_library(ctx.files.rust_src)
    if ctx.attr.rust_src and not rust_src:
        fail("{}: `rust_src` ({}) holds no `library/core/src/lib.rs`. It should list the files of the `rust-src` component.".format(
            ctx.label,
            ctx.attr.rust_src.label,
        ))

    # The description the generator reads for the crates of a configuration
    # other than the one discovery runs in, where a query cannot resolve
    # this toolchain: `rust_analyzer_aspect` builds it with those crates.
    sysroot_info = ctx.actions.declare_file(ctx.label.name + ".sysroot.json")
    ctx.actions.write(sysroot_info, json.encode({
        "rust_release": rust_release(rust_toolchain),
        "sysroot": EXEC_ROOT_TEMPLATE + sysroot.path,
        "sysroot_src": rust_src.template if rust_src else "",
        "version": rust_toolchain.version,
    }))

    make_variables = {
        "RUST_ANALYZER": rust_analyzer.path,
        "RUST_ANALYZER_RLOCATIONPATH": rlocationpath(rust_analyzer, ctx.workspace_name),
        "RUST_ANALYZER_SYSROOT": sysroot.path,
    }
    if proc_macro_srv:
        make_variables.update({
            "RUST_ANALYZER_PROC_MACRO_SRV": proc_macro_srv.path,
            "RUST_ANALYZER_PROC_MACRO_SRV_RLOCATIONPATH": rlocationpath(proc_macro_srv, ctx.workspace_name),
        })
    if rust_src:
        make_variables.update({
            "RUST_ANALYZER_SYSROOT_SRC": rust_src.path,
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
        # The `library` directory of the standard library sources, as
        # rust-analyzer reads it from `sysroot_src` in `rust-project.json`
        # and as a path in the execution root, or `None` without `rust_src`.
        sysroot_src = rust_src.template if rust_src else None,
        sysroot_src_path = rust_src.path if rust_src else None,
        rust_src = depset(ctx.files.rust_src),
        all_files = depset(transitive = files),
        sysroot_info = sysroot_info,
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
in `rust-project.json`. When the `rust` module extension registers your
toolchains there is nothing to declare: it declares one
`rust_analyzer_toolchain` beside every `rust_toolchain` and registers the two
together.

Declare one yourself beside a hand-written `rust_toolchain`, and register
both:

```starlark
rust_analyzer_toolchain(
    name = "rust_analyzer_toolchain_impl",
    rust_analyzer = "@rust_dist//:rust-analyzer",
    proc_macro_srv = "@rust_dist//:rust-analyzer-proc-macro-srv",
    rust_src = "@rust_dist//:rust-src",
    rust_toolchain = ":rust_toolchain_impl",
)
```

The three come from the Rust release of the `rust_toolchain`: `rust_analyzer`
is the binary of its `rust-analyzer-preview` component, `proc_macro_srv` the
`libexec/rust-analyzer-proc-macro-srv` of its `rustc` component and
`rust_src` the files of its `rust-src` component. The toolchain derives the
sysroot rust-analyzer works from out of the `rust_toolchain`'s, the same
`rustc`, libraries and standard library plus `bin/rust-analyzer` and
`libexec/rust-analyzer-proc-macro-srv`. rust-analyzer asks that `rustc` for
the cfgs of each target, finds the proc-macro server beside it, and the
server loads the libraries of the `rustc` which compiled the proc-macro
crates, which is why the release has to be one.

A `rust_analyzer_toolchain` which leaves `rust_toolchain` unset derives from
the `rust_toolchain` resolved for `@rules_rust//rust:toolchain_type` instead
and states its release through `version`, `iso_date` and `channel`, which the
resolved toolchain must agree with; the two ways exclude each other. Either
way the toolchain advertises the `version`, `iso_date` and `channel` of the
`rust_toolchain` it derives from.

Targets which list `@rules_rust//rust/toolchain:current_rust_analyzer_toolchain`,
a `rust_analyzer_toolchain_alias`, in `toolchains` can expand
`$(RUST_ANALYZER)`, `$(RUST_ANALYZER_RLOCATIONPATH)` and
`$(RUST_ANALYZER_SYSROOT)`, and `$(RUST_ANALYZER_PROC_MACRO_SRV)`,
`$(RUST_ANALYZER_PROC_MACRO_SRV_RLOCATIONPATH)` and
`$(RUST_ANALYZER_SYSROOT_SRC)` when `proc_macro_srv` and `rust_src` are set.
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
                "standard library, with `library/core/src/lib.rs` among them. Without them rust-analyzer " +
                "cannot resolve anything from `std`, so `@rules_rust//tools/rust_analyzer` requires them."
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
