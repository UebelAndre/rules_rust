"""Rules which describe Bazel-built crates as Cargo packages and render the
`Cargo.toml` files that publish them.

`cargo_package` declares one Cargo package: a `rust_library` (or
`rust_proc_macro`) plus any `rust_binary` targets which ship with it and the
`[package]` metadata Bazel has no other home for. `cargo_workspace` collects
packages and writes every manifest, resolving each dependency edge to either a
crate rendered by `crate_universe` (a registry dependency) or another package
in the same workspace (a path dependency). Anything else is an error, so the
answer to "is this dependency published?" is always a build failure instead of
a guess.

A manifest describes every configuration a crate builds in, while analysis
only ever sees one. `cargo_workspace.platforms` analyzes each package once per
platform and merges the results into `[target.'cfg(...)'.dependencies]`
tables. Because analysis cannot tell that a `select()` was resolved, the
`cargo_package` macro records which attributes of its crates are configurable
and `cargo_workspace` refuses to render such a package from a single
configuration.
"""

load("@package_metadata//providers:package_metadata_info.bzl", "PackageMetadataInfo")
load("//rust:defs.bzl", "rust_common")

# buildifier: disable=bzl-visibility
load("//rust/private:semver.bzl", "semver", "semver_matches")
load(":target_cfg.bzl", "infer_cfg", "target_cfg_facts")

_CRATE_NAME_TAG = "crate-name="

# Attributes of a crate whose `select()` would change its manifest.
_MANIFEST_ATTRS = [
    "aliases",
    "compile_data",
    "crate_features",
    "crate_root",
    "deps",
    "edition",
    "proc_macro_deps",
    "srcs",
]

CargoCrateInfo = provider(
    doc = "How a Bazel target appears as a dependency in a `Cargo.toml`. Attached by `cargo_crate_aspect`.",
    fields = {
        "crate_info": "CrateInfo: The target's crate info, or `None` when `kind` is `unsupported`.",
        "deps": "List[struct(info, alias, proc_macro)]: The target's direct Rust dependencies.",
        "features": "List[str]: The crate features enabled on the target.",
        "kind": (
            "str: `registry` for crates rendered by `crate_universe`, `crate` for any other " +
            "Rust crate, and `unsupported` for targets with no `CrateInfo`."
        ),
        "label": "Label: The target this info describes.",
        "metadata_files": (
            "List[File]: The metadata files of the target's `package_metadata` targets. " +
            "`crate_universe` declares every crate's identity there as a purl."
        ),
        "package": "str: The Cargo package name. Only known for `registry` crates.",
        "version": "str: The resolved version. Only known for `registry` crates.",
    },
)

CargoPackageInfo = provider(
    doc = "A Bazel crate declared as a Cargo package by `cargo_package`.",
    fields = {
        "bins": "List[dict]: One `[[bin]]` table per `rust_binary` in the package.",
        "configurable": "List[str]: Crates of the package whose attributes use `select()`, with the attributes.",
        "crates": "List[Label]: The Rust targets which belong to the package.",
        "dependencies": "dict[str, str]: Version requirements to write for dependencies, by their name in `[dependencies]`.",
        "deps": "List[struct(info, alias)]: The direct dependencies of every crate in the package, outside the package itself.",
        "features": "dict[str, List[str]]: The `[features]` table.",
        "include": "List[str]: The package-relative paths of every file the package ships.",
        "label": "Label: The `cargo_package` target.",
        "lib": "dict: The `[lib]` table.",
        "package": "dict: The `[package]` table, without `include`.",
        "package_dir": "str: The workspace-relative directory the package's `Cargo.toml` lives in.",
        "triple": "str: The target triple of the configuration the package was analyzed in, or `None`.",
    },
)

CargoWorkspaceInfo = provider(
    doc = "The manifests rendered by a `cargo_workspace`.",
    fields = {
        "manifests": "List[struct(dest, file)]: Each rendered `Cargo.toml` and its workspace-relative destination.",
    },
)

# -- TOML rendering ----------------------------------------------------------

def _toml_key(key):
    for char in key.elems():
        if not (char.isalnum() or char in "-_"):
            return json.encode(key)
    return key

def _toml_scalar(value):
    if type(value) == "string":
        return json.encode(value)
    if type(value) == "bool":
        return "true" if value else "false"
    fail("Cannot render `{}` as a TOML scalar".format(value))

def _toml_array(values):
    return "[" + ", ".join([_toml_scalar(v) for v in values]) + "]"

def _toml_value(value):
    """Renders a scalar, an array of scalars, or an inline table of either.

    Starlark forbids recursion, so nesting stops there; manifests need no more.
    """
    if type(value) == "list":
        return _toml_array(value)
    if type(value) == "dict":
        items = []
        for k, v in value.items():
            if v == None:
                continue
            items.append("{} = {}".format(_toml_key(k), _toml_array(v) if type(v) == "list" else _toml_scalar(v)))
        return "{ " + ", ".join(items) + " }"
    return _toml_scalar(value)

def _toml_table(name, table):
    lines = ["[{}]".format(name)]
    for key, value in table.items():
        if value == None:
            continue
        lines.append("{} = {}".format(_toml_key(key), _toml_value(value)))
    return "\n".join(lines) + "\n"

# -- Paths -------------------------------------------------------------------

def _relative_dir(parent, child):
    """The path of `child` under `parent`, or `None` when it is not under it."""
    if parent == "":
        return child
    if child == parent:
        return ""
    if child.startswith(parent + "/"):
        return child[len(parent) + 1:]
    return None

def _relative_path(from_dir, to_dir):
    """A relative path from one directory to another, both workspace-relative."""
    from_parts = [p for p in from_dir.split("/") if p]
    to_parts = [p for p in to_dir.split("/") if p]
    common = 0
    for a, b in zip(from_parts, to_parts):
        if a != b:
            break
        common += 1
    parts = [".."] * (len(from_parts) - common) + to_parts[common:]
    return "/".join(parts) or "."

def _package_file(package_dir, file, what):
    rel = _relative_dir(package_dir, file.short_path)
    if rel == None or rel.startswith(".."):
        fail("{} `{}` is outside the package directory `{}`. Cargo cannot package files outside the manifest's directory.".format(
            what,
            file.short_path,
            package_dir,
        ))
    return rel

# -- Aspect ------------------------------------------------------------------

def _cargo_crate_aspect_impl(target, ctx):
    if rust_common.crate_info not in target:
        return [CargoCrateInfo(
            label = target.label,
            kind = "unsupported",
            crate_info = None,
            package = None,
            metadata_files = [],
            version = None,
            features = [],
            deps = [],
        )]

    crate_info = target[rust_common.crate_info]
    attr = ctx.rule.attr
    tags = getattr(attr, "tags", [])

    package = None
    for tag in tags:
        if tag.startswith(_CRATE_NAME_TAG):
            package = tag[len(_CRATE_NAME_TAG):]

    # `crate_universe` renders every crate with the `cargo-bazel` tag, its
    # package name in a `crate-name=` tag, and the resolved `version`.
    #
    # It also declares the crate's identity as a purl on a `package_metadata`
    # target which every target of the crate's package carries. Bazel does not
    # propagate aspects along `package_metadata`, and `PackageMetadataInfo`
    # only exposes the JSON file it writes, so the purl cannot be read here
    # yet. The files are recorded for tooling which can.
    is_registry = "cargo-bazel" in tags and package != None
    package_metadata = [
        pm[PackageMetadataInfo].metadata
        for pm in getattr(attr, "package_metadata", [])
        if PackageMetadataInfo in pm
    ]

    aliases = {}
    for dep, alias in getattr(attr, "aliases", {}).items():
        aliases[dep.label] = alias

    deps = []
    for proc_macro, attr_name in ((False, "deps"), (True, "proc_macro_deps")):
        for dep in getattr(attr, attr_name, []):
            if CargoCrateInfo not in dep:
                continue
            deps.append(struct(
                info = dep[CargoCrateInfo],
                alias = aliases.get(dep.label),
                proc_macro = proc_macro,
            ))

    return [CargoCrateInfo(
        label = target.label,
        kind = "registry" if is_registry else "crate",
        crate_info = crate_info,
        package = package if is_registry else None,
        metadata_files = package_metadata,
        version = getattr(attr, "version", None) if is_registry else None,
        features = list(getattr(attr, "crate_features", [])),
        deps = deps,
    )]

cargo_crate_aspect = aspect(
    doc = "Records how each Rust target would appear as a Cargo dependency.",
    implementation = _cargo_crate_aspect_impl,
    attr_aspects = ["deps", "proc_macro_deps"],
)

# -- cargo_package -----------------------------------------------------------

def _cargo_package_impl(ctx):
    package_dir = ctx.label.package
    crate = ctx.attr.crate
    crate_info = crate[rust_common.crate_info]
    name = ctx.attr.package or crate_info.name

    lib = {
        "name": crate_info.name if crate_info.name != name.replace("-", "_") else None,
        "path": _package_file(package_dir, crate_info.root, "The crate root"),
        "proc-macro": True if crate_info.type == "proc-macro" else None,
    }

    bins = []
    for bin in ctx.attr.bins:
        bin_info = bin[rust_common.crate_info]
        bins.append({
            "name": bin.label.name,
            "path": _package_file(package_dir, bin_info.root, "The binary root"),
        })

    # Every file Cargo must ship. Listing them keeps `cargo package` from
    # picking up BUILD files and whatever else lives next to the crate.
    include = {}
    for file in ctx.files.readme + ctx.files.license_file:
        include[_package_file(package_dir, file, "The file")] = None
    for target in [crate] + ctx.attr.bins:
        info = target[rust_common.crate_info]
        for file in info.srcs.to_list() + info.compile_data.to_list():
            include[_package_file(package_dir, file, "The source file")] = None

    package = {
        "name": name,
        "version": ctx.attr.version,
        "edition": crate_info.edition,
        "rust-version": ctx.attr.rust_version or None,
        "description": ctx.attr.description or None,
        "license": ctx.attr.license or None,
        "license-file": _package_file(package_dir, ctx.file.license_file, "The license file") if ctx.file.license_file else None,
        "readme": _package_file(package_dir, ctx.file.readme, "The readme") if ctx.file.readme else None,
        "repository": ctx.attr.repository or None,
        "homepage": ctx.attr.homepage or None,
        "documentation": ctx.attr.documentation or None,
        "keywords": ctx.attr.keywords or None,
        "categories": ctx.attr.categories or None,
        "publish": False if not ctx.attr.publish else None,
    }

    # Dependencies of the library and the binaries, minus edges inside the
    # package. Binaries use the library through the package itself.
    members = [crate.label] + [bin.label for bin in ctx.attr.bins]
    deps = {}
    for target in [crate] + ctx.attr.bins:
        for dep in target[CargoCrateInfo].deps:
            if dep.info.label in members:
                continue
            deps[dep.info.label] = struct(info = dep.info, alias = dep.alias)

    toolchain = ctx.toolchains[rust_common.toolchain_type]
    info = CargoPackageInfo(
        label = ctx.label,
        package_dir = package_dir,
        package = package,
        lib = lib,
        bins = bins,
        features = {k: ctx.attr.cargo_features[k] for k in sorted(ctx.attr.cargo_features.keys())},
        include = sorted(include.keys()),
        crates = members,
        deps = deps.values(),
        dependencies = ctx.attr.dependencies,
        configurable = ctx.attr.configurable,
        triple = toolchain.target_triple.str if toolchain.target_triple else None,
    )

    # A readable record of the declaration. The manifest itself is rendered
    # by `cargo_workspace`, which can resolve dependencies on other packages.
    spec = ctx.actions.declare_file(ctx.label.name + ".json")
    ctx.actions.write(spec, json.encode_indent(struct(
        package = package,
        lib = lib,
        bins = bins,
        features = info.features,
        include = info.include,
        triple = info.triple,
        configurable = info.configurable,
        deps = [struct(
            label = str(dep.info.label),
            kind = dep.info.kind,
            alias = dep.alias,
            package = dep.info.package,
            version = dep.info.version,
            features = dep.info.features,
        ) for dep in info.deps],
    ), indent = "    "))

    return [DefaultInfo(files = depset([spec])), info]

_cargo_package = rule(
    doc = "Declares a Bazel crate as a Cargo package. Use the `cargo_package` macro.",
    implementation = _cargo_package_impl,
    attrs = {
        "bins": attr.label_list(
            providers = [rust_common.crate_info],
            aspects = [cargo_crate_aspect],
        ),
        "cargo_features": attr.string_list_dict(),
        "categories": attr.string_list(),
        "configurable": attr.string_list(
            doc = "Crates whose manifest-relevant attributes use `select()`, recorded by the macro.",
        ),
        "crate": attr.label(
            providers = [rust_common.crate_info],
            aspects = [cargo_crate_aspect],
            mandatory = True,
        ),
        "dependencies": attr.string_dict(),
        "description": attr.string(),
        "documentation": attr.string(),
        "homepage": attr.string(),
        "keywords": attr.string_list(),
        "license": attr.string(),
        "license_file": attr.label(allow_single_file = True),
        "package": attr.string(),
        "publish": attr.bool(default = True),
        "readme": attr.label(allow_single_file = True),
        "repository": attr.string(),
        "rust_version": attr.string(),
        "version": attr.string(mandatory = True),
    },
    toolchains = [config_common.toolchain_type(rust_common.toolchain_type, mandatory = True)],
)

def _configurable_attributes(target):
    """The manifest-relevant attributes of a crate in this package which use `select()`."""
    label = native.package_relative_label(target)
    if label.package != native.package_name():
        fail("`{}` is in package `{}`; `cargo_package` only packages crates of its own package `{}`.".format(
            target,
            label.package,
            native.package_name(),
        ))
    rule = native.existing_rule(label.name)
    if rule == None:
        fail("`{}` must be defined in this package before `cargo_package` so its attributes can be inspected.".format(target))
    return [attr for attr in _MANIFEST_ATTRS if type(rule.get(attr)) == "select"]

def cargo_package(
        name,
        crate,
        version,
        bins = [],
        package = None,
        description = None,
        license = None,
        license_file = None,
        readme = None,
        repository = None,
        homepage = None,
        documentation = None,
        keywords = [],
        categories = [],
        rust_version = None,
        cargo_features = {},
        dependencies = {},
        publish = True,
        **kwargs):
    """Declares a Bazel crate as a Cargo package.

    The package records the `[package]` metadata a published crate needs and
    which Rust targets make up the package. It writes nothing but a JSON
    summary on its own; add it to a [cargo_workspace](#cargo_workspace) to
    render `Cargo.toml`.

    The crate and its binaries must be defined earlier in the same package.
    The macro inspects them for `select()` on attributes that shape the
    manifest (`deps`, `proc_macro_deps`, `aliases`, `crate_features`, `srcs`,
    `compile_data`, `crate_root`, `edition`); a workspace renders such a
    package only when it analyzes every platform through `platforms`.

    Args:
        name (str): The name of the target.
        crate (Label): The `rust_library` or `rust_proc_macro` the package publishes.
        version (str): The package version.
        bins (list): `rust_binary` targets which ship with the package, one `[[bin]]` each.
        package (str): The Cargo package name. Defaults to the crate name of `crate`.
        description (str): The package description.
        license (str): The SPDX license expression.
        license_file (Label): A license file to ship instead of, or in addition to, `license`.
        readme (Label): The readme file.
        repository (str): The source repository URL.
        homepage (str): The homepage URL.
        documentation (str): The documentation URL.
        keywords (list): The package's crates.io keywords.
        categories (list): The package's crates.io categories.
        rust_version (str): The minimum supported Rust version (`rust-version`).
        cargo_features (dict): The `[features]` table.
        dependencies (dict): Version requirements to write instead of the resolved
            version, keyed by the dependency's name in `[dependencies]` (its alias
            when renamed). The dependency tree stays the source of truth: a name
            that is not a dependency of the package is an error, and so is a
            requirement the resolved version does not satisfy. Without an entry a
            dependency is written at its exact resolved version.
        publish (bool): Whether the package may be published. `False` writes `publish = false`.
        **kwargs (dict): Common attributes for the target.
    """
    configurable = []
    for target in [crate] + list(bins):
        attrs = _configurable_attributes(target)
        if attrs:
            configurable.append("{} ({})".format(target, ", ".join(attrs)))

    _cargo_package(
        name = name,
        crate = crate,
        version = version,
        bins = bins,
        package = package,
        description = description,
        license = license,
        license_file = license_file,
        readme = readme,
        repository = repository,
        homepage = homepage,
        documentation = documentation,
        keywords = keywords,
        categories = categories,
        rust_version = rust_version,
        cargo_features = cargo_features,
        dependencies = dependencies,
        publish = publish,
        configurable = configurable,
        **kwargs
    )

# -- cargo_workspace ---------------------------------------------------------

def _version_string(version):
    return "{}.{}.{}{}".format(
        version.major,
        version.minor,
        version.patch,
        "-" + version.pre if version.pre else "",
    )

def _dependency(workspace_label, member, member_dir, dep, packages):
    """One dependency edge: its `[dependencies]` key, resolved version, spec without features, and features."""
    info = dep.info
    if info.kind == "registry":
        name = dep.alias or info.package
        return struct(
            name = name,
            label = info.label,
            resolved = semver(info.version),
            spec = {
                "version": None,
                "package": info.package if name != info.package else None,
                "default-features": False if "default" not in info.features else None,
            },
            features = sorted([f for f in info.features if f != "default"]),
        )

    if info.kind == "crate":
        if info.label not in packages:
            fail("{} depends on {}, which is not a package of {}. Declare it with `cargo_package` and add it to the workspace, or it cannot be published.".format(
                member.label,
                info.label,
                workspace_label,
            ))
        other, other_dir = packages[info.label]
        name = dep.alias or other.package["name"]
        return struct(
            name = name,
            label = info.label,
            resolved = semver(other.package["version"]),
            spec = {
                "version": None,
                "path": _relative_path(member_dir, other_dir),
                "package": other.package["name"] if name != other.package["name"] else None,
            },
            features = [],
        )

    fail("{} depends on {}, which is not a Rust crate and has no Cargo equivalent.".format(
        member.label,
        info.label,
    ))

def _member_dependencies(ctx, member, member_dir, packages):
    """The dependencies of one analysis of a package, by `[dependencies]` key."""
    deps = {}
    for dep in member.deps:
        entry = _dependency(ctx.label, member, member_dir, dep, packages)
        if entry.name in deps:
            fail("{} has two dependencies named `{}`: {} and {}".format(
                member.label,
                entry.name,
                deps[entry.name].label,
                entry.label,
            ))
        deps[entry.name] = entry
    return deps

def _same(values, what, member):
    first = values[0]
    for value in values[1:]:
        if value != first:
            fail("{} differs between platforms: {} vs {}. {} must be the same in every configuration.".format(
                member.label,
                first,
                value,
                what,
            ))
    return first

def _merge_dependencies(member, deps_by_platform, platforms, facts):
    """Merges per-platform dependency sets into `[dependencies]` and `[target.'cfg(...)'.dependencies]` tables.

    Returns:
        dict: Table header (`dependencies` or `target.'cfg(...)'.dependencies`) to
        list of `name = spec` lines.
    """
    names = {}
    for deps in deps_by_platform.values():
        for name in deps:
            names[name] = None

    # `dependencies` only loosens the version written for a dependency, and
    # must agree with the tree.
    requirements = dict(member.dependencies)
    for name in requirements:
        if name not in names:
            fail("{} lists `{}` in `dependencies`, but it is not a dependency of the package. Only dependencies of {} can be given a version requirement.".format(
                member.label,
                name,
                ", ".join([str(c) for c in member.crates]),
            ))

    tables = {}
    for name in sorted(names.keys()):
        present = [p for p in platforms if name in deps_by_platform[p]]
        entries = [deps_by_platform[p][name] for p in present]

        resolved = _same([e.resolved.str for e in entries], "A dependency's resolved version", member)
        spec = dict(_same([e.spec for e in entries], "A dependency's source", member))
        if name in requirements:
            if not semver_matches(requirements[name], entries[0].resolved):
                fail("{} requires `{}` version `{}`, but the dependency tree resolves it to {} ({}).".format(
                    member.label,
                    name,
                    requirements[name],
                    resolved,
                    entries[0].label,
                ))
            spec["version"] = requirements[name]
        else:
            spec["version"] = _version_string(entries[0].resolved)

        # Features every platform enables go with the dependency; the rest are
        # repeated per platform group, which Cargo unions.
        base = [f for f in entries[0].features if all([f in e.features for e in entries])]
        groups = {tuple(present): base}
        extras = {}
        for p, e in zip(present, entries):
            extra = tuple([f for f in e.features if f not in base])
            if extra:
                extras.setdefault(extra, []).append(p)
        for extra, group in extras.items():
            groups[tuple(group)] = list(extra)

        for group, features in groups.items():
            entry = dict(spec)
            entry["features"] = features or None
            if list(group) == platforms:
                header = "dependencies"
            else:
                cfg = infer_cfg([facts[p] for p in group], [facts[p] for p in platforms])
                header = "target.'{}'.dependencies".format(cfg)
            tables.setdefault(header, []).append("{} = {}".format(_toml_key(name), _toml_value(entry)))

    return tables

def _header(ctx):
    return "# @generated by `cargo_workspace` //{}:{}\n\n".format(ctx.label.package, ctx.label.name)

def _render_manifest(ctx, analyses, member_dir, packages_by_platform, platforms, facts, workspace):
    """Renders one package's manifest from its analysis under every platform."""
    member = analyses[platforms[0]]
    package = dict(_same([analyses[p].package for p in platforms], "The `[package]` table", member))
    include = {}
    for p in platforms:
        for path in analyses[p].include:
            include[path] = None
    package["include"] = sorted(include.keys())

    tables = [_toml_table("package", package)]
    tables.append(_toml_table("lib", _same([analyses[p].lib for p in platforms], "The `[lib]` table", member)))
    for bin in _same([analyses[p].bins for p in platforms], "The `[[bin]]` tables", member):
        tables.append(_toml_table("[bin]", bin))
    features = _same([analyses[p].features for p in platforms], "The `[features]` table", member)
    if features:
        tables.append(_toml_table("features", features))

    deps_by_platform = {
        p: _member_dependencies(ctx, analyses[p], member_dir, packages_by_platform[p])
        for p in platforms
    }
    dependency_tables = _merge_dependencies(member, deps_by_platform, platforms, facts)
    if "dependencies" in dependency_tables:
        tables.append("\n".join(["[dependencies]"] + dependency_tables.pop("dependencies")) + "\n")
    for header in sorted(dependency_tables.keys()):
        tables.append("\n".join(["[{}]".format(header)] + dependency_tables[header]) + "\n")

    if workspace != None:
        tables.append(_toml_table("workspace", workspace))

    return _header(ctx) + "\n".join(tables)

def _platforms_transition_impl(settings, attr):
    if not attr.platforms:
        return {"current": {"//command_line_option:platforms": settings["//command_line_option:platforms"]}}
    return {
        str(platform): {"//command_line_option:platforms": [str(platform)]}
        for platform in attr.platforms
    }

_platforms_transition = transition(
    implementation = _platforms_transition_impl,
    inputs = ["//command_line_option:platforms"],
    outputs = ["//command_line_option:platforms"],
)

def _cargo_workspace_impl(ctx):
    workspace_dir = ctx.label.package

    # One analysis of every package per platform, or one under the current
    # configuration when no platforms are given.
    split = ctx.split_attr.packages
    platforms = sorted(split.keys())
    packages_by_platform = {}
    facts = {}
    for p in platforms:
        packages = {}
        for target in split[p]:
            member = target[CargoPackageInfo]
            member_dir = _relative_dir(workspace_dir, member.package_dir)
            if member_dir == None:
                fail("{} is not under the workspace directory `{}` of {}".format(member.label, workspace_dir, ctx.label))
            for crate in member.crates:
                packages[crate] = (member, member_dir)
        packages_by_platform[p] = packages
        if ctx.attr.platforms:
            triple = split[p][0][CargoPackageInfo].triple
            if triple == None:
                fail("The toolchain for platform {} has no target triple, so the platform cannot be named in a manifest.".format(p))
            facts[p] = target_cfg_facts(triple)

    # The packages, in attribute order, with their analysis under each platform.
    members = []
    for index in range(len(split[platforms[0]])):
        analyses = {p: split[p][index][CargoPackageInfo] for p in platforms}
        member = analyses[platforms[0]]
        if member.configurable and not ctx.attr.platforms:
            fail("{} uses `select()` on attributes which shape its manifest: {}. A single configuration cannot describe it; list the platforms the manifest should cover in the `platforms` of {}.".format(
                member.label,
                "; ".join(member.configurable),
                ctx.label,
            ))
        members.append((analyses, _relative_dir(workspace_dir, member.package_dir)))

    workspace = {
        "members": sorted([member_dir for _, member_dir in members if member_dir]) or None,
        "resolver": ctx.attr.resolver,
    }

    manifests = []
    output_groups = {}
    has_root = False
    for analyses, member_dir in members:
        member = analyses[platforms[0]]
        is_root = member_dir == ""
        has_root = has_root or is_root
        out = ctx.actions.declare_file("/".join([p for p in [ctx.label.name, member_dir, "Cargo.toml"] if p]))
        ctx.actions.write(out, _render_manifest(
            ctx,
            analyses,
            member_dir,
            packages_by_platform,
            platforms,
            facts,
            workspace if is_root else None,
        ))
        manifests.append(struct(dest = "/".join([p for p in [member.package_dir, "Cargo.toml"] if p]), file = out))
        output_groups[member.package["name"]] = depset([out])

    if not has_root:
        out = ctx.actions.declare_file(ctx.label.name + "/Cargo.toml")
        ctx.actions.write(out, _header(ctx) + _toml_table("workspace", workspace))
        manifests.append(struct(dest = "/".join([p for p in [workspace_dir, "Cargo.toml"] if p]), file = out))
        output_groups["workspace"] = depset([out])

    files = depset([m.file for m in manifests])
    return [
        DefaultInfo(files = files),
        OutputGroupInfo(**output_groups),
        CargoWorkspaceInfo(manifests = manifests),
    ]

cargo_workspace = rule(
    doc = """\
Renders the `Cargo.toml` of every [cargo_package](#cargo_package) it lists.

Each dependency of a package resolves to a crate rendered by `crate_universe`
(written as a registry dependency at its resolved version and features) or to
another package in the workspace (written as a path dependency). Any other
dependency fails the build. A package in the workspace's own directory becomes
the root package; otherwise a virtual root manifest lists the members.

A manifest has to describe every configuration a crate builds in, while
analysis only sees one. With `platforms`, every package is analyzed once per
platform and the results are merged: dependencies and features common to all
platforms are written plainly, and the rest go in
`[target.'cfg(...)'.dependencies]` tables whose expression is inferred from
the platforms that need them. Without `platforms` the manifest describes the
current configuration, and a package whose crates use `select()` is an error.

The manifests are build outputs. A repository which also builds with Cargo can
copy them into the source tree and guard them with a `diff_test`; a repository
that only builds with Bazel never needs them checked in. `CargoWorkspaceInfo`
names the destination of each manifest for tooling that does the copying.
""",
    implementation = _cargo_workspace_impl,
    attrs = {
        "packages": attr.label_list(
            doc = "The `cargo_package` targets in the workspace.",
            providers = [CargoPackageInfo],
            mandatory = True,
            cfg = _platforms_transition,
        ),
        "platforms": attr.label_list(
            doc = (
                "The platforms the manifests describe. Every package is analyzed under each, so a " +
                "Rust toolchain must be registered for every platform listed, and every package must " +
                "be compatible with all of them. The `cfg()` expressions in the manifests are " +
                "inferred from these platforms alone; a platform set that is too narrow produces " +
                "expressions that are too broad or too narrow for the triples left out."
            ),
            providers = [platform_common.PlatformInfo],
        ),
        "resolver": attr.string(
            doc = "The Cargo feature resolver version.",
            default = "2",
        ),
        "_allowlist_function_transition": attr.label(
            default = Label("@bazel_tools//tools/allowlists/function_transition_allowlist"),
        ),
    },
)
