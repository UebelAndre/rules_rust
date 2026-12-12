"""Rules for interpreting crates with [Miri](https://github.com/rust-lang/miri)."""

load("@bazel_skylib//lib:structs.bzl", "structs")
load("@rules_cc//cc:find_cc_toolchain.bzl", "use_cc_toolchain")
load("//rust/private:common.bzl", "rust_common")
load("//rust/private:miri_toolchain.bzl", "check_miri_flags", "find_miri")
load(
    "//rust/private:rustc.bzl",
    "collect_deps",
    "collect_inputs",
    "construct_arguments",
)
load(
    "//rust/private:utils.bzl",
    "determine_output_hash",
    "find_cc_toolchain",
    "find_toolchain",
    "is_exec_configuration",
    "rlocationpath",
)

MiriInfo = provider(
    doc = "A crate as Miri sees it, from `rust_miri_aspect`.",
    fields = {
        "dep_variants": (
            "list[struct]: The `variant` of each direct dependency, those of a `rust_library_group` among " +
            "`deps` included. A `rust_test` with a `crate` compiles that crate's sources with that crate's " +
            "dependencies, so it takes these over, as does whatever depends on a `rust_library_group`."
        ),
        "run": (
            "struct: What `rust_miri_test` needs to interpret the crate: `args` and `env`, the arguments " +
            "(list[Args]) and environment (dict) of a `Rustc` action for the crate with `miri` in the place of " +
            "`rustc`, and `inputs`, the files those name. `None` for a `rust_library_group`."
        ),
        "variant": (
            "struct: For a library, `original`, the `File` rustc compiles it to, with `crate_info` and " +
            "`dep_info`, the providers of the same crate compiled by Miri. `None` for a crate nothing depends on."
        ),
    },
)

# Miri's own options are all unstable ones (`-Zmiri-...`), and as rustc it
# adds `-Zalways-encode-mir` and the like, so a Miri built from the sources of
# a stable or beta release needs what such a compiler demands for them. On
# nightly the variable changes nothing.
_MIRI_ENV = {"RUSTC_BOOTSTRAP": "1"}

def _crate_info(target):
    if rust_common.crate_info in target:
        return target[rust_common.crate_info]
    if rust_common.test_crate_info in target:
        return target[rust_common.test_crate_info].crate
    return None

def _dep_variants(ctx):
    """The Miri variants of the crates a target may depend on, by the path of the file rustc compiles each to."""
    variants = {}
    for dep in getattr(ctx.rule.attr, "deps", []):
        if MiriInfo not in dep:
            continue
        if dep[MiriInfo].variant:
            variant = dep[MiriInfo].variant
            variants[variant.original.path] = variant
        if rust_common.crate_group_info in dep:
            # A `rust_library_group` is its crates to whatever depends on it.
            for variant in dep[MiriInfo].dep_variants:
                variants[variant.original.path] = variant
    crate = getattr(ctx.rule.attr, "crate", None)
    if crate and MiriInfo in crate:
        for variant in crate[MiriInfo].dep_variants:
            variants[variant.original.path] = variant
    return variants

def _miri_deps(ctx, crate_info, variants):
    """The dependencies of a crate with every library replaced by the one Miri compiled.

    Args:
        ctx (ctx): The aspect's context object.
        crate_info (CrateInfo): The crate.
        variants (dict): See `_dep_variants`.

    Returns:
        list[DepVariantInfo]: The dependencies.
    """
    flattened = []
    for dep in crate_info.deps.to_list():
        if dep.crate_group_info:
            flattened.extend(dep.crate_group_info.dep_variant_infos.to_list())
        else:
            flattened.append(dep)

    deps = []
    for dep in flattened:
        dep_crate = dep.crate_info
        if not dep_crate or dep_crate.type == "proc-macro":
            # Build scripts and C libraries are not Rust for the target, and a
            # proc-macro is a host program: Miri loads it as rustc does.
            deps.append(dep)
            continue
        variant = variants.get(dep_crate.output.path)
        if not variant:
            fail((
                "{}: Miri has not compiled the dependency `{}` ({}). Miri interprets a crate with " +
                "the libraries it compiled itself, which `rust_miri_test` has done for the crates in `deps`."
            ).format(ctx.label, dep_crate.name, dep_crate.owner))
        deps.append(rust_common.dep_variant_info(
            crate_info = variant.crate_info,
            dep_info = variant.dep_info,
            build_info = dep.build_info,
            cc_info = dep.cc_info,
            crate_group_info = None,
        ))
    return deps

def _miri_arguments(ctx, rust_toolchain, miri_toolchain, crate_info, dep_info, build_info, emit):
    """The inputs, arguments and environment of a `Rustc` action for a crate, with `miri` in place of `rustc`.

    Args:
        ctx (ctx): The aspect's context object.
        rust_toolchain (RustToolchainInfo): The resolved `rust_toolchain`.
        miri_toolchain (ToolchainInfo): The resolved `miri_toolchain`.
        crate_info (CrateInfo): The crate, with the dependencies Miri compiled.
        dep_info (DepInfo): The dependencies of the crate.
        build_info (BuildInfo): The build script of the crate, if any.
        emit (list[str]): What `--emit` lists.

    Returns:
        tuple: The inputs (depset[File]), the arguments (struct) and the environment (dict).
    """
    cc_toolchain, feature_configuration = find_cc_toolchain(ctx)

    compile_inputs, out_dir, build_env_files, build_flags_files, linkstamp_outs, ambiguous_libs = collect_inputs(
        ctx,
        ctx.rule.file,
        ctx.rule.files,
        # Miri links nothing, therefore needs no linkstamps.
        depset([]),
        rust_toolchain,
        cc_toolchain,
        feature_configuration,
        crate_info,
        dep_info,
        build_info,
        [],
        sysroot_files = miri_toolchain.all_files,
        depend_on_metadata = False,
    )

    # A library is named after a hash of its crate root, as the one rustc
    # compiles is, except where `lib_name` names it.
    output_hash = None
    if not getattr(ctx.rule.attr, "lib_name", "") and crate_info.type in ("rlib", "lib"):
        output_hash = determine_output_hash(crate_info.root, ctx.label)

    args, env = construct_arguments(
        ctx = ctx,
        attr = ctx.rule.attr,
        file = ctx.rule.file,
        toolchain = rust_toolchain,
        tool_file = miri_toolchain.miri,
        sysroot_anchor = miri_toolchain.sysroot_anchor,
        cc_toolchain = cc_toolchain,
        feature_configuration = feature_configuration,
        crate_info = crate_info,
        dep_info = dep_info,
        linkstamp_outs = linkstamp_outs,
        ambiguous_libs = ambiguous_libs,
        output_hash = output_hash,
        rust_flags = [],
        out_dir = out_dir,
        build_env_files = build_env_files,
        build_flags_files = build_flags_files,
        emit = emit,
        depend_on_metadata = False,

        # `CrateInfo.rustc_env` was expanded by the crate's own rule.
        skip_expanding_rustc_env = True,
    )
    env.update(_MIRI_ENV)
    return compile_inputs, args, env

def _miri_aspect_impl(target, ctx):
    # A `rust_library_group` compiles nothing: it hands the crates Miri
    # compiled for it on to whatever depends on it.
    if rust_common.crate_group_info in target:
        if is_exec_configuration(ctx):
            return []
        return [MiriInfo(
            variant = None,
            dep_variants = _dep_variants(ctx).values(),
            run = None,
        )]

    crate_info = _crate_info(target)

    # A proc-macro and everything built for the execution platform runs on
    # the host, compiled by rustc.
    if not crate_info or crate_info.type == "proc-macro" or is_exec_configuration(ctx):
        return []

    rust_toolchain = find_toolchain(ctx)
    miri_toolchain = find_miri(ctx, rust_toolchain)

    variants = _dep_variants(ctx)
    deps = _miri_deps(ctx, crate_info, variants)
    dep_info, build_info, _ = collect_deps(
        deps = deps,
        proc_macro_deps = crate_info.proc_macro_deps.to_list(),
        aliases = crate_info.aliases,
        extra_named_deps = crate_info.extra_named_deps,
    )

    fields = structs.to_dict(crate_info)
    fields.update(
        deps = depset(deps),
        metadata = None,
        metadata_supports_pipelining = False,
        rustc_output = None,
        rustc_rmeta_output = None,
    )

    # A library is compiled by Miri, as rustc would: with `MIRI_BE_RUSTC` set
    # it is rustc but for the flags it adds, among them the one which records
    # the MIR of every function, and for skipping code generation. What comes
    # out is a library with metadata alone, for Miri to read.
    variant = None
    if crate_info.type in ("rlib", "lib") and not crate_info.is_test:
        output = ctx.actions.declare_file("miri/" + crate_info.output.basename, sibling = crate_info.output)
        fields["output"] = output
        library = rust_common.create_crate_info(**fields)
        inputs, args, env = _miri_arguments(ctx, rust_toolchain, miri_toolchain, library, dep_info, build_info, ["link"])
        env["MIRI_BE_RUSTC"] = "target"
        ctx.actions.run(
            executable = rust_toolchain.process_wrapper,
            inputs = inputs,
            outputs = [output],
            env = env,
            tools = [miri_toolchain.miri],
            arguments = args.all,
            mnemonic = "MiriRustc",
            progress_message = "Compiling Rust {} %{{label}} (Miri)".format(crate_info.type),
            toolchain = rust_toolchain.toolchain_type,
        )
        variant = struct(
            original = crate_info.output,
            crate_info = library,
            dep_info = dep_info,
        )

    # Any crate can be interpreted: a binary from its `main`, anything else
    # as its tests. Miri reads the sources itself then, with the command line
    # rustc would compile them with, and `rust_miri_test` runs it: the flags
    # for Miri itself are the test's.
    fields["output"] = crate_info.output
    runnable = rust_common.create_crate_info(**fields)
    inputs, args, env = _miri_arguments(ctx, rust_toolchain, miri_toolchain, runnable, dep_info, build_info, [])
    if crate_info.type != "bin" or crate_info.is_test:
        args.rustc_flags.add("--test")

    return [MiriInfo(
        variant = variant,
        dep_variants = variants.values(),
        run = struct(
            args = args.all,
            env = env,
            inputs = depset(transitive = [inputs, crate_info.data]),
        ),
    )]

rust_miri_aspect = aspect(
    implementation = _miri_aspect_impl,
    doc = """\
Compiles the libraries a crate depends on with Miri, and gathers what interpreting the crate takes.

Miri interprets the MIR of a program, and reads the MIR of a dependency from
a library it compiled itself, as `rustc` would have but for the flags which
record the MIR of every function. The aspect does that for each library in
`deps`, with the `miri` of the `miri_toolchain` and against the libraries it
produced for that library's own dependencies. Proc-macros, build scripts and
whatever else is built for the execution platform run on the host and are
left to `rustc`.

Only `rust_miri_test` applies the aspect: it has no outputs to ask for
otherwise, so it is not public.
""",
    attr_aspects = ["crate", "deps"],
    fragments = ["cpp"],
    attrs = {
        "_error_format": attr.label(
            doc = "The desired `--error-format` flags for rustc",
            default = Label("//rust/settings:error_format"),
        ),
        "_extra_rustc_flag": attr.label(
            default = Label("//rust/settings:extra_rustc_flag"),
        ),
        "_per_crate_rustc_flag": attr.label(
            default = Label("//rust/settings:per_crate_rustc_flag"),
        ),
    },
    required_providers = [
        [rust_common.crate_info],
        [rust_common.crate_group_info],
        [rust_common.test_crate_info],
    ],
    toolchains = [
        str(rust_common.toolchain_type),
        config_common.toolchain_type(rust_common.miri_toolchain_type, mandatory = False),
    ] + use_cc_toolchain(mandatory = False),
)

def _rust_miri_test_impl(ctx):
    if MiriInfo not in ctx.attr.crate:
        fail("{}: `crate` ({}) is not a crate Miri can interpret: a proc-macro runs on the host.".format(
            ctx.label,
            ctx.attr.crate.label,
        ))
    run = ctx.attr.crate[MiriInfo].run

    rust_toolchain = find_toolchain(ctx)
    miri_toolchain = find_miri(ctx, rust_toolchain)

    # Miri interprets the crate in an action, which is the `Rustc` action of
    # the crate but for `miri` in the place of `rustc` and its own flags after
    # rustc's. The action succeeds whatever Miri finds and records it, for
    # the test to report.
    output = ctx.actions.declare_file(ctx.label.name + ".miri.output")
    exit_code = ctx.actions.declare_file(ctx.label.name + ".miri.exit_code")

    runner_args = ctx.actions.args()
    runner_args.add("--output", output)
    runner_args.add("--exit-code", exit_code)
    runner_args.add("--")
    runner_args.add(rust_toolchain.process_wrapper)

    check_miri_flags(ctx.label, "miri_flags", ctx.attr.miri_flags)
    miri_flags = ctx.actions.args()
    miri_flags.add_all(miri_toolchain.extra_miri_flags)
    miri_flags.add_all([
        ctx.expand_location(flag, ctx.attr.data)
        for flag in ctx.attr.miri_flags
    ])

    env = dict(run.env)
    env.update({
        key: ctx.expand_location(value, ctx.attr.data)
        for key, value in ctx.attr.env.items()
    })

    data = [target[DefaultInfo].files for target in ctx.attr.data]
    data.extend([target[DefaultInfo].default_runfiles.files for target in ctx.attr.data])

    ctx.actions.run(
        executable = ctx.executable._runner,
        inputs = depset(transitive = [run.inputs, miri_toolchain.all_files] + data),
        outputs = [output, exit_code],
        env = env,
        tools = [rust_toolchain.process_wrapper, miri_toolchain.miri],
        arguments = [runner_args] + run.args + [miri_flags],
        mnemonic = "Miri",
        progress_message = "Interpreting %{label} (Miri)",
        toolchain = rust_common.miri_toolchain_type,
    )

    is_windows = ctx.executable._reporter.extension == "exe"
    reporter = ctx.actions.declare_file(ctx.label.name + (".exe" if is_windows else ""))
    ctx.actions.symlink(
        output = reporter,
        target_file = ctx.executable._reporter,
        is_executable = True,
    )

    runfiles = ctx.runfiles(files = [output, exit_code])
    runfiles = runfiles.merge(ctx.attr._reporter[DefaultInfo].default_runfiles)

    return [
        DefaultInfo(
            files = depset([reporter]),
            runfiles = runfiles,
            executable = reporter,
        ),
        RunEnvironmentInfo(
            environment = {
                "MIRI_TEST_EXIT_CODE": rlocationpath(exit_code, ctx.workspace_name),
                "MIRI_TEST_OUTPUT": rlocationpath(output, ctx.workspace_name),
            },
        ),
    ]

rust_miri_test = rule(
    implementation = _rust_miri_test_impl,
    doc = """\
Interprets a crate with [Miri](https://github.com/rust-lang/miri), which detects undefined behavior: \
out-of-bounds and use-after-free accesses, uninitialized reads, violations of the aliasing rules, data races.

`crate` is a `rust_binary`, which Miri runs from its `main`, or a `rust_test`
or `rust_library`, whose tests it runs:

```starlark
load("@rules_rust//rust:defs.bzl", "rust_library", "rust_miri_test", "rust_test")

rust_library(
    name = "buffer",
    srcs = ["buffer.rs"],
)

rust_test(
    name = "buffer_test",
    crate = ":buffer",
)

rust_miri_test(
    name = "buffer_miri_test",
    crate = ":buffer_test",
)
```

Miri interprets the crate in a build action: the `Rustc` action of the crate
with `miri` in the place of `rustc`, reading the same sources with the same
flags, against libraries Miri compiled itself: an aspect on `crate` compiles
each library it depends on with Miri, in a `MiriRustc` action beside the
`Rustc` one. The action records what Miri printed and how it exited,
and the test reports that, so a crate Miri rejects fails the test and not the
build. Nothing is translated for the test to run: it has no command line of
its own, so arguments and filters given to `bazel test` do not reach the
program, and building the test target is what runs Miri.

Code behind `cfg(miri)` is what Miri sees. Proc-macros and build scripts run on
the host as always. What Miri cannot interpret, a call into a C library above
all, fails the test when the program gets there.

The rule resolves a `miri_toolchain` for
`@rules_rust//rust/miri:toolchain_type`, which a module declares and
registers itself. See [`miri_toolchain`](#miri_toolchain).

Miri isolates the program from the host by default: it sees no environment
variable, file or clock of the machine. A program which reads `data` needs
`-Zmiri-disable-isolation` in `miri_flags`, and finds those files where an
action does, by their `$(execpath)`.
""",
    attrs = {
        "crate": attr.label(
            doc = "The crate to interpret: a `rust_binary`, `rust_test` or `rust_library`.",
            aspects = [rust_miri_aspect],
            mandatory = True,
            providers = [
                [rust_common.crate_info],
                [rust_common.test_crate_info],
            ],
        ),
        "data": attr.label_list(
            doc = "Files the interpreted program reads, which needs `-Zmiri-disable-isolation`. They are inputs of the action Miri runs in.",
            allow_files = True,
        ),
        "env": attr.string_dict(
            doc = (
                "Environment variables to set for the action Miri runs in. Miri hands the program none of " +
                "them unless `miri_flags` forwards them (`-Zmiri-env-forward=<name>`) or disables isolation. " +
                "Subject to `$(execpath)` expansion with respect to `data`."
            ),
        ),
        "miri_flags": attr.string_list(
            doc = (
                "Flags for Miri, such as `-Zmiri-disable-isolation`, `-Zmiri-tree-borrows` or " +
                "`-Zmiri-many-seeds`. Only Miri's own flags (`-Zmiri-...`) are accepted: they configure the " +
                "interpreter and are not given to the libraries Miri compiles, so flags for rustc belong in " +
                "`rustc_flags`. They follow the `extra_miri_flags` of the `miri_toolchain`. Subject to " +
                "`$(execpath)` expansion with respect to `data`."
            ),
        ),
        "_reporter": attr.label(
            doc = "The executable of the test, which reports what the action recorded.",
            cfg = "target",
            default = Label("//rust/private/miri:miri_test_runner"),
            executable = True,
        ),
        "_runner": attr.label(
            doc = "The executable of the action, which runs Miri and records its output and exit code.",
            cfg = "exec",
            default = Label("//rust/private/miri:miri_test_runner"),
            executable = True,
        ),
    },
    test = True,
    toolchains = [
        str(rust_common.toolchain_type),
        config_common.toolchain_type(rust_common.miri_toolchain_type, mandatory = False),
    ],
)
