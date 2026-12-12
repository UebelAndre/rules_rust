"""The `miri_toolchain` rule and helpers for rules which run Miri."""

load("//rust/private:common.bzl", "rust_common")
load("//rust/private:sysroot.bzl", "companion_rust_toolchain", "companion_rust_toolchain_attrs", "derive_sysroot", "expand_toolchain_flags")
load("//rust/private:utils.bzl", "rlocationpath")

_PANIC_STRATEGY = str(Label("//rust/settings:panic_strategy"))

def _target_lib_directory(rust_toolchain):
    """The directory of a sysroot rustc reads a target's libraries from, relative to it.

    Args:
        rust_toolchain (RustToolchainInfo): The toolchain whose target it is.

    Returns:
        str: `lib/rustlib/<target>/lib`, a target spec file being named by its stem.
    """
    if rust_toolchain.target_triple:
        target = rust_toolchain.target_triple.str
    else:
        target = rust_toolchain.target_json.basename.removesuffix(".json")
    return "lib/rustlib/{}/lib".format(target)

def check_miri_flags(label, attr_name, flags):
    """Fails unless every flag is one of Miri's own.

    The flags reach `miri` when it interprets a crate and never when it
    compiles the libraries that crate depends on, so a flag for rustc would
    hold for the one and not for the others. Those go where rustc's go:
    `rustc_flags`, the `rust_toolchain` or a build setting.

    Args:
        label (Label): The target the flags are an attribute of.
        attr_name (str): The attribute.
        flags (list[str]): The flags.
    """
    for flag in flags:
        if not flag.startswith("-Zmiri-"):
            fail((
                "{}: `{}` in `{}` is not a flag of Miri (`-Zmiri-...`). Flags for rustc are not given to the " +
                "libraries Miri compiles for a crate's dependencies from here: set them in `rustc_flags`, on " +
                "the `rust_toolchain` or with a build setting."
            ).format(label, flag, attr_name))

def _miri_stdlib_transition_impl(settings, attr):
    return {
        "//command_line_option:extra_toolchains": [str(attr.toolchain)] + settings["//command_line_option:extra_toolchains"],
        "//command_line_option:platforms": [str(attr.platform)],
        _PANIC_STRATEGY: "",
    }

# The crates of the standard library are compiled by a toolchain with no
# standard library of its own whose `rustc` is `miri`. It must win resolution
# for those crates and for nothing else, so it is never registered:
# `--extra_toolchains` puts it ahead of every registered toolchain for this
# subgraph, and it requires a constraint only the platform named here has.
#
# The standard library carries both panic runtimes whatever strategy the
# crates interpreted against it are compiled with, so the setting is reset.
_miri_stdlib_transition = transition(
    implementation = _miri_stdlib_transition_impl,
    inputs = ["//command_line_option:extra_toolchains"],
    outputs = [
        "//command_line_option:extra_toolchains",
        "//command_line_option:platforms",
        _PANIC_STRATEGY,
    ],
)

def _miri_stdlib_impl(ctx):
    return [DefaultInfo(files = depset([
        crate[rust_common.crate_info].output
        for crate in ctx.attr.crates
    ]))]

miri_stdlib = rule(
    doc = """The standard library Miri interprets programs against, for a `miri_toolchain`'s `rust_std`.

Miri compiles it itself, from the sources of its release. `crates` are the
crates of `library/` as `rust_library` targets, and the rule builds them with
`toolchain`: a `rust_toolchain` with no `rust_std` whose `rustc` is `miri` and
whose `env` sets `MIRI_BE_RUSTC=target`, which makes `miri` rustc but for
recording the MIR of every function and generating no code. Each crate is an
ordinary `Rustc` action.

`toolchain` is never registered. The rule builds `crates` for `platform`, the
target's platform with `@rules_rust//rust/private/miri:compiling_stdlib`
added, and puts `toolchain`, which requires that constraint, ahead of the
registered ones for those crates alone. Their build scripts, built for the
execution platform, keep the registered toolchain.

A nightly toolchain of the `rust` module extension has a repository which
declares all of this from the `rust-src` component of the release.
""",
    implementation = _miri_stdlib_impl,
    attrs = {
        "crates": attr.label_list(
            doc = "The crates of the standard library: every library which belongs in `lib/rustlib/<triple>/lib`.",
            cfg = _miri_stdlib_transition,
            mandatory = True,
            providers = [rust_common.crate_info],
        ),
        "platform": attr.label(
            doc = "The platform to compile `crates` for, which carries `@rules_rust//rust/private/miri:compiling_stdlib`.",
            mandatory = True,
        ),
        "toolchain": attr.label(
            doc = (
                "The `toolchain` of the `rust_toolchain` whose `rustc` is `miri`, with " +
                "`@rules_rust//rust/private/miri:compiling_stdlib` in `target_compatible_with`."
            ),
            mandatory = True,
        ),
        "_allowlist_function_transition": attr.label(
            default = Label("@bazel_tools//tools/allowlists/function_transition_allowlist"),
        ),
    },
)

def _miri_toolchain_impl(ctx):
    # `miri` is a rustc driver: it loads `librustc_driver` from `../lib`
    # relative to itself. The toolchain derives a sysroot of its own from the
    # one of its `rust_toolchain`, mirroring it, adding `bin/miri` and putting
    # the standard library Miri compiled where that toolchain's own was: Miri
    # interprets MIR, which a standard library compiled by rustc carries only
    # for generic and inlined functions. See `//rust/private:sysroot.bzl`.
    rust_toolchain = companion_rust_toolchain(ctx, "miri")
    if not ctx.files.rust_std:
        fail("{}: `rust_std` ({}) holds no files. It should list a standard library compiled by Miri.".format(
            ctx.label,
            ctx.attr.rust_std.label,
        ))
    sysroot = derive_sysroot(
        ctx = ctx,
        name = ctx.label.name,
        base_path = rust_toolchain.sysroot,
        base_files = rust_toolchain.sysroot_files,
        bins = [ctx.file.miri],
        replace_directories = {_target_lib_directory(rust_toolchain): ctx.files.rust_std},
    )
    miri = sysroot.bins[ctx.file.miri.basename]

    make_variables = {
        "MIRI": miri.path,
        "MIRI_RLOCATIONPATH": rlocationpath(miri, ctx.workspace_name),
        "MIRI_SYSROOT": sysroot.path,
    }
    make_variable_info = platform_common.TemplateVariableInfo(make_variables)

    extra_miri_flags = expand_toolchain_flags(ctx = ctx, attr_name = "extra_miri_flags", rust_toolchain = rust_toolchain, make_variables = make_variables)
    check_miri_flags(ctx.label, "extra_miri_flags", extra_miri_flags)

    toolchain = platform_common.ToolchainInfo(
        miri = miri,
        extra_miri_flags = extra_miri_flags,
        sysroot = sysroot.path,
        sysroot_anchor = sysroot.anchor,
        sysroot_short_path = sysroot.short_path,
        # The sysroot this one was derived from, so consumers can check that
        # the `rust_toolchain` they resolved is the same one.
        rust_sysroot_anchor = rust_toolchain.sysroot_anchor,
        # A `miri` built in the workspace carries what it loads, the
        # compiler's libraries laid out beside it, as runfiles; one unpacked
        # from a distribution has them beside it already and carries none.
        all_files = depset(transitive = [
            sysroot.files,
            ctx.attr.miri[DefaultInfo].default_runfiles.files,
        ]),
        make_variables = make_variable_info,
        version = rust_toolchain.version,
        iso_date = rust_toolchain.iso_date,
        channel = rust_toolchain.channel,
    )

    return [
        toolchain,
        make_variable_info,
    ]

miri_toolchain = rule(
    doc = """\
A toolchain providing [Miri](https://github.com/rust-lang/miri), an interpreter for Rust's \
mid-level intermediate representation which detects undefined behavior.

`rust_miri_test` resolves `@rules_rust//rust/miri:toolchain_type` and runs the
`miri` it provides. Nothing registers a `miri_toolchain` by default.

The toolchain derives its sysroot from the one of its `rust_toolchain`: the
same `rustc` and libraries, plus `bin/miri`, with `rust_std` in the place of
that toolchain's standard library. `miri` is a rustc driver which loads
`librustc_driver` from beside itself, so it must come from the same Rust
release as `rustc`: a `miri_toolchain` names the `rust_toolchain` it
accompanies through `rust_toolchain`, or leaves it unset to derive from the
one resolved for `@rules_rust//rust:toolchain_type` and states its release
through `version`, `iso_date` and `channel`, which the resolved toolchain
must agree with. A rule which runs Miri resolves both toolchain types and
`find_miri` checks that the `miri_toolchain` derives from the
`rust_toolchain` the rule resolved.

`rust_std` is a standard library compiled by Miri. Miri interprets MIR, and
a standard library compiled by `rustc` carries MIR only for its generic and
inlined functions, so the one a release ships cannot be interpreted. Miri
compiles one from the sources of its own release: the crates of `library/`
as `rust_library` targets, built by a `rust_toolchain` with no `rust_std`
whose `rustc` is `miri` and whose `env` sets `MIRI_BE_RUSTC=target`.
[`miri_stdlib`](#miri_stdlib) builds them that way.

The tools repository of every nightly toolchain declares a `miri_toolchain`,
and the hub of the `rust` module extension a `toolchain` for each in a package
of its own, so that registering them is one line a module adds:

```starlark
register_toolchains("@rust_toolchains//miri:all")
```

`$(MIRI)`, `$(MIRI_RLOCATIONPATH)` and `$(MIRI_SYSROOT)` are available as Make
variables to targets which list a `miri_toolchain` in `toolchains`.
""",
    implementation = _miri_toolchain_impl,
    attrs = dict({
        "extra_miri_flags": attr.string_list(
            doc = (
                "Extra flags to pass to `miri` when it interprets a crate, such as `-Zmiri-disable-isolation`. " +
                "Only Miri's own flags (`-Zmiri-...`) are accepted. They precede the flags of the target. Subject to Make variable expansion with respect to the " +
                "`rust_toolchain`'s variables (`RUST_SYSROOT`, `RUSTC`, ...) and `MIRI`."
            ),
        ),
        "miri": attr.label(
            doc = "The `miri` binary. Can be a direct source or a filegroup containing one item.",
            allow_single_file = True,
            cfg = "exec",
            mandatory = True,
        ),
        "rust_std": attr.label(
            doc = (
                "The standard library, compiled by `miri` with `MIRI_BE_RUSTC=target` for the target of the " +
                "`rust_toolchain`: the files which belong in `lib/rustlib/<triple>/lib`, as a " +
                "`miri_stdlib`, `rust_stdlib_filegroup` or `filegroup` lists them."
            ),
            allow_files = True,
            mandatory = True,
        ),
    }, **companion_rust_toolchain_attrs("miri")),
    toolchains = [
        config_common.toolchain_type(rust_common.toolchain_type, mandatory = False),
    ],
)

def find_miri(ctx, rust_toolchain):
    """The `miri_toolchain` a rule should run Miri from.

    Args:
        ctx (ctx): The rule context. The rule must list
            `config_common.toolchain_type(rust_common.miri_toolchain_type, mandatory = False)`
            in `toolchains`.
        rust_toolchain (RustToolchainInfo): The resolved `rust_toolchain`.

    Returns:
        ToolchainInfo: The `miri_toolchain`.
    """
    miri_toolchain = ctx.toolchains[rust_common.miri_toolchain_type]
    if not miri_toolchain:
        fail((
            "{}: no `miri_toolchain` is registered for the current platform. `rules_rust` registers none: " +
            "declare one and register it for `@rules_rust//rust/miri:toolchain_type`."
        ).format(ctx.label))

    # Compared by path: a `rust_toolchain` reached through the companion's
    # `rust_toolchain` attribute and through toolchain resolution are two
    # configured targets sharing one sysroot, and `File`s of each differ.
    if miri_toolchain.rust_sysroot_anchor.path != rust_toolchain.sysroot_anchor.path:
        fail((
            "{}: the registered `miri_toolchain` derives from the `rust_toolchain` sysroot {} but the " +
            "`rust_toolchain` resolved for this target is {}. `miri` reads the metadata of crates only " +
            "from its own release, so register a `miri_toolchain` whose `rust_toolchain` is the one in " +
            "use, alongside it and with the same constraints and target settings."
        ).format(ctx.label, miri_toolchain.rust_sysroot_anchor.dirname, rust_toolchain.sysroot))
    return miri_toolchain
