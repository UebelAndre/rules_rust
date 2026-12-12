"""A repository of the standard library's crates, for Miri to compile."""

load("//rust/platform:triple.bzl", "triple")
load(
    "//rust/platform:triple_mappings.bzl",
    "system_to_binary_ext",
    "system_to_dylib_ext",
    "system_to_staticlib_ext",
    "triple_to_constraint_set",
)
load(":toml.bzl", "toml_decode")

# Where the `rust-src` component keeps `library/` in the repository holding it.
_LIBRARY = "lib/rustlib/src/library"

# The crate whose dependencies are the standard library: it exists upstream
# "to ensure that all required crates appear in the sysroot".
_SYSROOT_MANIFEST = "sysroot/Cargo.toml"

# What `cargo miri setup` compiles the standard library with, beside what
# `miri` adds itself.
_MIRI_STDLIB_FLAGS = [
    "-Cdebug-assertions=off",
    "-Coverflow-checks=on",
]

# What every crate of the standard library is compiled with: its crates are
# unstable to everything but the standard library, and their lints are not
# the concern of whoever interprets a program against them.
_CRATE_FLAGS = [
    "-Zforce-unstable-if-unmarked",
    "--cap-lints=allow",
]

# `target_arch` by the prefix of a triple's first part, where it is not that
# part itself.
_ARCH_PREFIX_TO_TARGET_ARCH = [
    ("i386", "x86"),
    ("i586", "x86"),
    ("i686", "x86"),
    ("arm64e", "aarch64"),
    ("arm64ec", "arm64ec"),
    ("arm", "arm"),
    ("thumb", "arm"),
    ("riscv32", "riscv32"),
    ("riscv64", "riscv64"),
    ("powerpc64", "powerpc64"),
    ("mips64", "mips64"),
    ("mips", "mips"),
    ("wasm32", "wasm32"),
    ("bpf", "bpf"),
]

# `target_os` by the system of a triple, where it is not the system itself.
_SYSTEM_TO_TARGET_OS = {
    "darwin": "macos",
    "eabi": "none",
    "eabihf": "none",
    "wasip1": "wasi",
    "wasip2": "wasi",
}

_UNIX_TARGET_OS = [
    "aix",
    "android",
    "cygwin",
    "dragonfly",
    "emscripten",
    "freebsd",
    "fuchsia",
    "haiku",
    "hurd",
    "illumos",
    "ios",
    "linux",
    "macos",
    "netbsd",
    "nto",
    "openbsd",
    "redox",
    "solaris",
    "tvos",
    "visionos",
    "vxworks",
    "watchos",
]

# The values of `target_env` a triple's last part can start with.
_TARGET_ENVS = ["gnu", "msvc", "musl", "ohos", "sgx", "uclibc"]

_COMPILING_STDLIB = "@rules_rust//rust/private/miri:compiling_stdlib"

_BUILD_HEADER = """\
\"\"\"The standard library of {version}, compiled by Miri for {target_triple}. Generated.\"\"\"

load("@rules_rust//cargo:defs.bzl", "cargo_build_script")
load("@rules_rust//rust:defs.bzl", "rust_library")
load("@rules_rust//rust:miri_toolchain.bzl", "miri_stdlib")
load("@rules_rust//rust:toolchain.bzl", "rust_toolchain")

package(default_visibility = ["//visibility:private"])

# The crates of `library/` read each other's files (`core` includes `stdarch`
# and `portable-simd`, `std` includes `backtrace`), so every crate is given
# the whole tree.
filegroup(
    name = "sources",
    srcs = glob(["library/**/*.rs"]),
)

filegroup(
    name = "files",
    srcs = glob(["library/**"]),
)

# `miri` is rustc when `MIRI_BE_RUSTC` is set, but for the flags it adds
# (`--cfg=miri`, `-Zalways-encode-mir`, ...) and for generating no code.
rust_toolchain(
    name = "miri_as_rustc",
    binary_ext = {binary_ext},
    dylib_ext = {dylib_ext},
    env = {{"MIRI_BE_RUSTC": "target"}},
    exec_triple = {exec_triple},
    extra_rustc_flags = {stdlib_flags},
    rustc = {miri},
    rustc_lib = {rustc_lib},
    staticlib_ext = {staticlib_ext},
    stdlib_linkflags = [],
    target_triple = {target_triple},
)

platform(
    name = "platform",
    constraint_values = {platform_constraints},
)

toolchain(
    name = "toolchain",
    target_compatible_with = [{compiling_stdlib}],
    toolchain = ":miri_as_rustc",
    toolchain_type = "@rules_rust//rust:toolchain_type",
)
"""

_BUILD_SCRIPT = """\
cargo_build_script(
    name = {name},
    srcs = [":sources"],
    crate_features = {features},
    crate_name = "build_script_build",
    crate_root = {root},
    data = [":files"],
    edition = {edition},
    pkg_name = {pkg_name},
    tags = ["manual"],
    version = {version},
    deps = {deps},
)
"""

_LIBRARY_TARGET = """\
rust_library(
    name = {name},
    srcs = [":sources"],
    aliases = {aliases},
    compile_data = [":files"],
    crate_features = {features},
    crate_name = {crate_name},
    crate_root = {root},
    edition = {edition},
    rustc_env = {{"RUSTC_BOOTSTRAP": "1"}},
    rustc_flags = {flags},
    tags = ["manual"],
    version = {version},
    deps = {deps},
)
"""

_STDLIB = """\
miri_stdlib(
    name = "miri_stdlib",
    crates = {crates},
    platform = ":platform",
    toolchain = ":toolchain",
    visibility = ["//visibility:public"],
)
"""

def _repository_root(ctx, anchor):
    """The root directory of the repository a label points into. Resolving it fetches that repository."""
    root = ctx.path(anchor)
    for _ in [segment for segment in anchor.package.split("/") + anchor.name.split("/") if segment]:
        root = root.dirname
    return root

def _label(anchor, target):
    """The label of `target` in the repository of `anchor`, for a generated BUILD file."""
    return "@@{}//:{}".format(anchor.repo_name, target)  # buildifier: disable=canonical-repository

def cfgs_of_triple(target_triple):
    """What `cfg()` of a dependency table can ask of a target, as far as its triple tells.

    Args:
        target_triple (struct): The triple, from `triple()`.

    Returns:
        struct: `names` (the bare cfgs, as a set) and `values` (the values of each keyed cfg).
    """
    arch = target_triple.arch
    system = target_triple.system
    abi = target_triple.abi or ""

    target_arch = arch
    for prefix, name in _ARCH_PREFIX_TO_TARGET_ARCH:
        if arch.startswith(prefix):
            target_arch = name
            break

    target_os = _SYSTEM_TO_TARGET_OS.get(system, system)

    target_env = ""
    for prefix in _TARGET_ENVS:
        if abi.startswith(prefix):
            target_env = prefix
    if system in ("wasip1", "wasip2"):
        target_env = system[len("wasi"):]
    if system == "fuchsia" or (system == "nto" and not abi):
        target_env = ""

    families = []
    if target_os == "windows":
        families.append("windows")
    elif target_os in _UNIX_TARGET_OS:
        families.append("unix")
    if target_arch in ("wasm32", "wasm64"):
        families.append("wasm")

    return struct(
        names = {family: True for family in families if family in ("unix", "windows")},
        values = {
            "target_arch": [target_arch],
            "target_env": [target_env],
            "target_family": families,
            "target_os": [target_os],
            # `triple()` repeats the system of a two-part triple as its vendor.
            "target_vendor": ["unknown" if target_triple.vendor in (None, system) else target_triple.vendor],
        },
    )

def _cfg_tokens(expression):
    """The tokens of a `cfg()` expression: names, strings (as `(value,)`), and `(`, `)`, `,`, `=`."""
    tokens = []
    n = len(expression)
    i = 0
    for _ in range(n + 1):
        if i >= n:
            break
        c = expression[i]
        if c in " \t":
            i += 1
        elif c in "(),=":
            tokens.append(c)
            i += 1
        elif c == "\"":
            end = expression.find("\"", i + 1)
            if end == -1:
                fail("Unterminated string in `{}`".format(expression))
            tokens.append((expression[i + 1:end],))
            i = end + 1
        else:
            end = i
            for end in range(i, n + 1):
                if end == n or expression[end] in " \t(),=\"":
                    break
            tokens.append(expression[i:end])
            i = end
    return tokens

def cfg_matches(expression, cfgs):
    """Whether a target matches a `cfg(...)` expression of a manifest.

    Args:
        expression (str): The expression, `cfg(` and `)` included.
        cfgs (struct): The target's cfgs, from `cfgs_of_triple`.

    Returns:
        bool: Whether it does.
    """
    tokens = _cfg_tokens(expression)

    # Starlark has no recursion: each `all(`, `any(` and `not(` opens a frame
    # which collects the results of its operands.
    frames = [("cfg", [])]
    if tokens[:2] != ["cfg", "("] or tokens[-1] != ")":
        fail("Expected `cfg(...)`, got `{}`".format(expression))
    tokens = tokens[2:]
    i = 0
    for _ in range(len(tokens) + 1):
        if i >= len(tokens):
            break
        token = tokens[i]
        following = tokens[i + 1] if i + 1 < len(tokens) else None
        if token == ",":
            i += 1
        elif token == ")":
            operator, operands = frames.pop()
            if operator == "all":
                result = all(operands)
            elif operator == "any":
                result = any(operands)
            elif len(operands) != 1:
                fail("`{}` takes one operand in `{}`".format(operator, expression))
            else:
                result = operands[0] if operator == "cfg" else not operands[0]
            if not frames:
                if i + 1 != len(tokens):
                    fail("Unbalanced `{}`".format(expression))
                return result
            frames[-1][1].append(result)
            i += 1
        elif type(token) != "string" or token in "(=":
            fail("Unexpected `{}` in `{}`".format(token, expression))
        elif following == "(":
            if token not in ("all", "any", "not"):
                fail("Unknown operator `{}` in `{}`".format(token, expression))
            frames.append((token, []))
            i += 2
        elif following == "=":
            if token not in cfgs.values:
                fail("`{}` of `{}` cannot be told from a target triple".format(token, expression))
            frames[-1][1].append(tokens[i + 2][0] in cfgs.values[token])
            i += 3
        else:
            if token not in ("unix", "windows"):
                fail("`{}` of `{}` cannot be told from a target triple".format(token, expression))
            frames[-1][1].append(token in cfgs.names)
            i += 1
    fail("Unbalanced `{}`".format(expression))

def _join(directory, path):
    """`path` relative to `directory`, with its `..` and `.` resolved."""
    segments = directory.split("/") if directory else []
    for segment in path.replace("\\", "/").split("/"):
        if segment == "..":
            if not segments:
                fail("{} leaves the `library` directory from `{}`".format(path, directory))
            segments.pop()
        elif segment and segment != ".":
            segments.append(segment)
    return "/".join(segments)

def _workspace_value(value, key, workspace):
    """A `package` field, which may be inherited from the workspace."""
    if type(value) == "dict" and value.get("workspace"):
        return workspace.get("package", {})[key]
    return value

def _dependency_tables(manifest, kind):
    """The tables of a manifest declaring dependencies of a kind, each with the target it is for (`None` for all)."""
    tables = []
    if kind in manifest:
        tables.append((None, manifest[kind]))
    for target, table in manifest.get("target", {}).items():
        if kind in table:
            tables.append((target, table[kind]))
    return tables

def _declared_dependencies(manifest):
    """The dependencies a manifest declares, development dependencies aside.

    Args:
        manifest (dict): The decoded `Cargo.toml`.

    Returns:
        list[struct]: One per declaration, so more than one for a dependency
            declared for several targets: `key` (the name the package knows it
            by), `package`, `build` (whether a build script's), `target`,
            `optional`, `features`, `default_features` and `path`.
    """
    dependencies = []
    for kind in ("dependencies", "build-dependencies"):
        for target, table in _dependency_tables(manifest, kind):
            for key, spec in table.items():
                if type(spec) == "string":
                    spec = {"version": spec}
                if spec.get("workspace"):
                    fail("`{}` is inherited from the workspace, which is not supported".format(key))
                dependencies.append(struct(
                    key = key,
                    package = spec.get("package", key),
                    build = kind == "build-dependencies",
                    target = target,
                    optional = spec.get("optional", False),
                    features = spec.get("features", []),
                    default_features = spec.get("default-features", spec.get("default_features", True)),
                    path = spec.get("path"),
                ))
    return dependencies

def _lockfile_packages(lockfile):
    """The packages of a `Cargo.lock`, by `name version`, and the versions of each name."""
    packages = {}
    versions = {}
    for package in lockfile.get("package", []):
        packages["{} {}".format(package["name"], package["version"])] = package
        versions.setdefault(package["name"], []).append(package["version"])
    return packages, versions

def _locked_dependency(locked, versions, name):
    """The `name version` a locked package resolved its dependency on `name` to, or `None` if it has none."""
    for entry in locked.get("dependencies", []):
        parts = entry.split(" ")
        if parts[0] != name:
            continue
        if len(parts) > 1:
            return "{} {}".format(name, parts[1])

        # Cargo leaves the version out when the lockfile has one of the name.
        return "{} {}".format(name, versions[name][0])
    return None

def _package(read, exists, workspace, directory):
    """Reads the package in a directory of `library/`."""
    manifest = toml_decode(read(_join(directory, "Cargo.toml")))
    package = manifest["package"]
    lib = manifest.get("lib", {})

    build_script = package.get("build")
    if build_script == None and exists(_join(directory, "build.rs")):
        build_script = "build.rs"

    features = manifest.get("features", {})
    dependencies = _declared_dependencies(manifest)

    # An optional dependency is a feature of its name unless a feature names
    # it with `dep:`.
    named = {
        item[len("dep:"):]: True
        for items in features.values()
        for item in items
        if item.startswith("dep:")
    }
    implicit = {
        dependency.key: True
        for dependency in dependencies
        if dependency.optional and dependency.key not in named and dependency.key not in features
    }

    return struct(
        name = package["name"],
        version = _workspace_value(package["version"], "version", workspace),
        directory = directory,
        crate_name = lib.get("name", package["name"]).replace("-", "_"),
        root = _join(directory, lib.get("path", "src/lib.rs")),
        build_script = _join(directory, build_script) if build_script else None,
        edition = _workspace_value(package.get("edition", "2015"), "edition", workspace),
        features = features,
        implicit_features = implicit,
        dependencies = dependencies,
    )

def stdlib_crates(*, read, exists, target_triple):
    """The crates of the standard library, from the manifests of `library/`.

    This is the part of Cargo's work the standard library needs: the
    versions are those `library/Cargo.lock` locked, registry packages are the
    ones vendored in `library/vendor`, features are unified from the `sysroot`
    crate down and the dependencies of other targets are left out. Nothing
    runs Cargo.

    Features are unified as the workspace's `resolver = "1"` does, across all
    targets, so a release whose `library/Cargo.toml` asks for another resolver
    is refused.

    Args:
        read (callable): Returns the contents of a file, by its path under `library/`.
        exists (callable): Whether a file exists, by its path under `library/`.
        target_triple (struct): The triple the crates are for, from `triple()`.

    Returns:
        list[struct]: Each crate the `sysroot` crate depends on, in dependency
            order: `name` (the target's), `package` and `version`, `crate_name`,
            `root` and `build_script` (paths relative to `library/`, the latter
            `None` without one), `edition`, `features`, `rustc_flags` (the
            release profile's, for this package), `deps` (target names),
            `build_deps` and `aliases` (extern name by target name, where it
            differs from the dependency's crate name).
    """
    workspace_manifest = toml_decode(read("Cargo.toml"))
    workspace = workspace_manifest.get("workspace", {})
    if workspace.get("resolver", "1") != "1":
        fail("`library/Cargo.toml` asks for resolver {}, where features are unified as resolver 1 does".format(
            workspace["resolver"],
        ))
    locked, versions = _lockfile_packages(toml_decode(read("Cargo.lock")))
    cfgs = cfgs_of_triple(target_triple)

    # Registry packages the workspace replaces with one of its directories.
    patched = {
        name: spec["path"]
        for patches in workspace_manifest.get("patch", {}).values()
        for name, spec in patches.items()
        if type(spec) == "dict" and "path" in spec
    }

    # Packages by `name version`, read as the graph reaches them.
    packages = {}

    # (package, dependency key) to the dependency's `name version`.
    resolved = {}

    def read_package(package_id, directory):
        if package_id not in packages:
            package = _package(read, exists, workspace, directory)
            if "{} {}".format(package.name, package.version) != package_id:
                fail("`library/{}` holds {} {}, where `Cargo.lock` has {}".format(
                    directory,
                    package.name,
                    package.version,
                    package_id,
                ))
            packages[package_id] = package

    def resolve(package_id, dependency):
        """The `name version` of a package's dependency, read if it was not."""
        key = (package_id, dependency.key, dependency.target)
        if key in resolved:
            return resolved[key]
        dependency_id = _locked_dependency(locked[package_id], versions, dependency.package)
        if not dependency_id:
            fail("`Cargo.lock` has no `{}` for {}".format(dependency.package, package_id))
        name, _, version = dependency_id.partition(" ")
        if "source" in locked[dependency_id]:
            directory = "vendor/{}-{}".format(name, version)
        elif dependency.path:
            directory = _join(packages[package_id].directory, dependency.path)
        elif name in patched:
            directory = _join("", patched[name])
        else:
            fail("{} is not from a registry and {} gives no path for it".format(dependency_id, package_id))
        read_package(dependency_id, directory)
        resolved[key] = dependency_id
        return dependency_id

    root_directory = _SYSROOT_MANIFEST.rpartition("/")[0]
    root = _package(read, exists, workspace, root_directory)
    root_id = "{} {}".format(root.name, root.version)
    if root_id not in locked:
        fail("`Cargo.lock` has no {}".format(root_id))
    packages[root_id] = root

    # Feature unification. `features` is what each package has enabled,
    # `active` the dependencies each has, by key, and `weak` the features a
    # `dependency?/feature` holds for a dependency which is not active yet.
    visited = {}
    features = {}
    active = {}
    weak = {}
    queue = [("package", root_id, None), ("feature", root_id, "default")]
    for _ in range(1000000):
        if not queue:
            break
        task, package_id, value = queue.pop()
        package = packages[package_id]
        if task == "package":
            if package_id in visited:
                continue
            visited[package_id] = True
            queue.extend([
                ("dependency", package_id, dependency.key)
                for dependency in package.dependencies
                if not dependency.optional
            ])
        elif task == "dependency":
            if value in active.setdefault(package_id, {}):
                continue
            active[package_id][value] = True
            if value in package.implicit_features:
                queue.append(("feature", package_id, value))
            for dependency in package.dependencies:
                if dependency.key != value:
                    continue
                dependency_id = resolve(package_id, dependency)
                queue.append(("package", dependency_id, None))
                queue.extend([("feature", dependency_id, feature) for feature in dependency.features])
                queue.extend([("feature", dependency_id, feature) for feature in weak.get((package_id, value), [])])
                if dependency.default_features:
                    queue.append(("feature", dependency_id, "default"))
        elif value in features.setdefault(package_id, {}):
            continue
        elif value in package.features:
            features[package_id][value] = True
            keys = {dependency.key: True for dependency in package.dependencies}
            for item in package.features[value]:
                if item.startswith("dep:"):
                    queue.append(("dependency", package_id, item[len("dep:"):]))
                elif "/" in item:
                    key, _, feature = item.partition("/")
                    is_weak = key.endswith("?")
                    key = key.removesuffix("?")

                    # A feature may name a development dependency.
                    if key not in keys:
                        continue
                    if is_weak and key not in active.get(package_id, {}):
                        weak.setdefault((package_id, key), []).append(feature)
                        continue
                    for dependency in package.dependencies:
                        if dependency.key == key:
                            queue.append(("feature", resolve(package_id, dependency), feature))
                    queue.append(("dependency", package_id, key))
                else:
                    queue.append(("feature", package_id, item))
        elif value in package.implicit_features:
            features[package_id][value] = True
            queue.append(("dependency", package_id, value))
        elif value != "default":
            fail("{} has no feature `{}`".format(package_id, value))

    def is_built(package_id, dependency):
        if dependency.key not in active.get(package_id, {}):
            return False
        if not dependency.target:
            return True
        if dependency.target.startswith("cfg("):
            return cfg_matches(dependency.target, cfgs)
        return dependency.target == target_triple.str

    def target_name(package_id):
        return package_id.replace(" ", "-")

    profile = workspace_manifest.get("profile", {}).get("release", {}).get("package", {})
    crates = {}

    # An iterative post-order walk: Starlark has no recursion.
    stack = [(root_id, False)]
    for _ in range(len(locked) * 8 + 1):
        if not stack:
            break
        package_id, expanded = stack.pop()
        if package_id in crates:
            continue
        package = packages[package_id]

        # A dependency declared for several targets is one edge.
        dependencies = {}
        build_dependencies = {}
        for dependency in package.dependencies:
            if is_built(package_id, dependency):
                edges = build_dependencies if dependency.build else dependencies
                edges[resolve(package_id, dependency)] = dependency.key
        if not expanded:
            stack.append((package_id, True))
            stack.extend([(dependency_id, False) for dependency_id in sorted(dependencies.keys() + build_dependencies.keys(), reverse = True)])
            continue

        crates[package_id] = struct(
            name = target_name(package_id),
            package = package.name,
            version = package.version,
            crate_name = package.crate_name,
            root = package.root,
            build_script = package.build_script,
            edition = package.edition,
            features = sorted(features.get(package_id, {}).keys()),
            rustc_flags = profile.get(package.name, {}).get("rustflags", []),
            deps = sorted([target_name(dependency_id) for dependency_id in dependencies]),
            build_deps = sorted([target_name(dependency_id) for dependency_id in build_dependencies]),
            aliases = {
                target_name(dependency_id): key.replace("-", "_")
                for dependency_id, key in dependencies.items()
                if key.replace("-", "_") != packages[dependency_id].crate_name
            },
        )

    # The root is a crate with nothing in it.
    return [crate for package_id, crate in crates.items() if package_id != root_id]

def BUILD_for_miri_stdlib(*, crates, version, exec_triple, target_triple, miri, rustc_lib):
    """Emits the BUILD file of a `rust_miri_stdlib_repository`.

    Args:
        crates (list[struct]): The crates, from `stdlib_crates`.
        version (str): The release, for the file's docstring.
        exec_triple (struct): The triple `miri` runs on.
        target_triple (struct): The triple the standard library is for.
        miri (str): The label of the `miri` binary.
        rustc_lib (str): The label of the compiler's libraries.

    Returns:
        str: The contents of the BUILD file.
    """
    content = [_BUILD_HEADER.format(
        version = version,
        binary_ext = repr(system_to_binary_ext(target_triple.system)),
        dylib_ext = repr(system_to_dylib_ext(target_triple.system)),
        staticlib_ext = repr(system_to_staticlib_ext(target_triple.system, target_triple.abi)),
        exec_triple = repr(exec_triple.str),
        target_triple = repr(target_triple.str),
        stdlib_flags = repr(_MIRI_STDLIB_FLAGS),
        miri = repr(miri),
        rustc_lib = repr(rustc_lib),
        platform_constraints = repr(triple_to_constraint_set(target_triple.str) + [_COMPILING_STDLIB]),
        compiling_stdlib = repr(_COMPILING_STDLIB),
    )]

    for crate in crates:
        deps = [":" + dep for dep in crate.deps]
        if crate.build_script:
            content.append(_BUILD_SCRIPT.format(
                name = repr(crate.name + ".build_script"),
                features = repr(crate.features),
                root = repr("library/" + crate.build_script),
                edition = repr(crate.edition),
                pkg_name = repr(crate.package),
                version = repr(crate.version),
                deps = repr([":" + dep for dep in crate.build_deps]),
            ))
            deps.append(":" + crate.name + ".build_script")
        content.append(_LIBRARY_TARGET.format(
            name = repr(crate.name),
            aliases = repr({":" + dep: alias for dep, alias in crate.aliases.items()}),
            features = repr(crate.features),
            crate_name = repr(crate.crate_name),
            root = repr("library/" + crate.root),
            edition = repr(crate.edition),
            flags = repr(_CRATE_FLAGS + crate.rustc_flags),
            version = repr(crate.version),
            deps = repr(deps),
        ))

    content.append(_STDLIB.format(
        crates = repr([":" + crate.name for crate in crates]),
    ))
    return "\n".join(content)

def _rust_miri_stdlib_repository_impl(ctx):
    exec_triple = triple(ctx.attr.exec_triple)
    target_triple = triple(ctx.attr.target_triple)

    library = _repository_root(ctx, ctx.attr.miri_anchor)
    for segment in _LIBRARY.split("/"):
        library = library.get_child(segment)
    if not library.get_child("vendor").exists:
        fail((
            "{}: the `rust-src` component of {} does not vendor the dependencies of the standard library " +
            "under `library/vendor`, so its crate graph cannot be read without fetching them."
        ).format(ctx.name, ctx.attr.version))

    def path(relative):
        file = library
        for segment in relative.split("/"):
            file = file.get_child(segment)
        return file

    # The crate graph of this release's `library/`: which crates, with which
    # features, depending on which. It is read here, when the repository is
    # fetched, from the manifests and the lockfile the release ships, and the
    # crates are then compiled like any others.
    crates = stdlib_crates(
        read = lambda relative: ctx.read(path(relative)),
        exists = lambda relative: path(relative).exists,
        target_triple = target_triple,
    )

    ctx.symlink(library, "library")
    ctx.file("WORKSPACE.bazel", """workspace(name = "{}")""".format(ctx.name))
    ctx.file("BUILD.bazel", BUILD_for_miri_stdlib(
        crates = crates,
        version = ctx.attr.version,
        exec_triple = exec_triple,
        target_triple = target_triple,
        miri = _label(ctx.attr.miri_anchor, "miri_bin"),
        rustc_lib = _label(ctx.attr.rustc_anchor, "rustc_lib"),
    ))

    if hasattr(ctx, "repo_metadata"):
        return ctx.repo_metadata(reproducible = True)
    return None

rust_miri_stdlib_repository = repository_rule(
    doc = (
        "The crates of a nightly's standard library as `rust_library` targets, and the `miri_stdlib` which " +
        "compiles them with that nightly's `miri` in the place of `rustc`.\n\n" +
        "The crate graph comes from the `rust-src` component: it is read when the repository is fetched, " +
        "from the manifests and the lockfile of `library/` and the dependencies vendored beside them. " +
        "Nothing runs Cargo. " +
        "The repository is fetched only once a `miri_toolchain` is analyzed."
    ),
    implementation = _rust_miri_stdlib_repository_impl,
    attrs = {
        "exec_triple": attr.string(
            doc = "The Rust-style triple `miri` runs on.",
            mandatory = True,
        ),
        "miri_anchor": attr.label(
            doc = "A label to any file in the repository holding the `miri` and `rust-src` components of the release.",
            mandatory = True,
        ),
        "rustc_anchor": attr.label(
            doc = "A label to any file in the repository holding the `rustc` component of the release.",
            mandatory = True,
        ),
        "target_triple": attr.string(
            doc = "The Rust-style triple the standard library is compiled for.",
            mandatory = True,
        ),
        "version": attr.string(
            doc = "The release, as passed to `rust_toolchain_tools_repository`.",
            mandatory = True,
        ),
    },
)
