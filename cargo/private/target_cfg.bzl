"""The `cfg()` facts of a target triple, and inference of a `cfg()` expression
from a set of platforms.

The facts come from the triple's components rather than from
`rustc --print=cfg`. That is enough to name, in a manifest, the platforms a
dependency belongs to; it is not a substitute for the compiler's view when
building.
"""

load("//rust/platform:triple.bzl", "triple")

_SYSTEM_TO_OS = {
    "androideabi": "android",
    "darwin": "macos",
    "nixos": "linux",
    "wasi": "wasi",
    "wasip1": "wasi",
    "wasip2": "wasi",
}

_UNIX = [
    "android",
    "dragonfly",
    "emscripten",
    "espidf",
    "freebsd",
    "fuchsia",
    "haiku",
    "illumos",
    "ios",
    "l4re",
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

_ARCH_PREFIXES = [
    ("x86_64", "x86_64"),
    ("i686", "x86"),
    ("i586", "x86"),
    ("i386", "x86"),
    ("aarch64", "aarch64"),
    ("arm64_32", "aarch64"),
    ("arm64ec", "arm64ec"),
    ("thumb", "arm"),
    ("arm", "arm"),
    ("riscv32", "riscv32"),
    ("riscv64", "riscv64"),
    ("powerpc64", "powerpc64"),
    ("powerpc", "powerpc"),
    ("mips64", "mips64"),
    ("mipsisa64", "mips64"),
    ("mips", "mips"),
    ("sparcv9", "sparc64"),
    ("bpf", "bpf"),
]

_ABI_TO_ENV = {
    "eabi": "",
    "eabihf": "",
    "elf": "",
    "gnu_ilp32": "gnu",
    "gnuabi64": "gnu",
    "gnueabi": "gnu",
    "gnueabihf": "gnu",
    "gnullvm": "gnu",
    "gnuspe": "gnu",
    "gnux32": "gnu",
    "muslabi64": "musl",
    "musleabi": "musl",
    "musleabihf": "musl",
    "muslspe": "musl",
    "softfloat": "",
    "uclibceabi": "uclibc",
    "uclibceabihf": "uclibc",
}

def target_cfg_facts(target_triple):
    """The `cfg()` facts of a target triple.

    Args:
        target_triple (str): A target triple, e.g. `x86_64-unknown-linux-gnu`.

    Returns:
        struct: `os`, `arch`, `env`, `vendor` (the `target_*` cfg values, `""`
        when unset), `family` (the `target_family` values), and `triple`.
    """
    parsed = triple(target_triple)
    os = _SYSTEM_TO_OS.get(parsed.system, parsed.system)

    arch = parsed.arch
    for prefix, value in _ARCH_PREFIXES:
        if parsed.arch.startswith(prefix):
            arch = value
            break

    abi = parsed.abi or ""
    env = "" if parsed.system == "android" else _ABI_TO_ENV.get(abi, abi)

    family = []
    if os == "windows":
        family.append("windows")
    if os in _UNIX:
        family.append("unix")
    if arch in ("wasm32", "wasm64"):
        family.append("wasm")

    return struct(
        os = os,
        arch = arch,
        env = env,
        vendor = parsed.vendor or "unknown",
        family = family,
        triple = target_triple,
    )

# -- Inference ---------------------------------------------------------------
#
# An expression is `any()` of conjunctions of atoms, or `not()` of one atom.
# Starlark has no recursion, so that is as deep as it goes; manifests rarely
# need more.

def _atom(key, value):
    return struct(key = key, value = value)

def _any(terms):
    return struct(kind = "any", terms = terms)

def _not(atom):
    return struct(kind = "not", terms = [[atom]])

def _atom_matches(atom, facts):
    if atom.key == "family":
        return atom.value in facts.family
    return getattr(facts, atom.key) == atom.value

def _matches(expr, facts):
    if expr.kind == "not":
        return not _atom_matches(expr.terms[0][0], facts)
    for conjunction in expr.terms:
        matched = True
        for atom in conjunction:
            if not _atom_matches(atom, facts):
                matched = False
                break
        if matched:
            return True
    return False

def _render_atom(atom):
    if atom.key == "family" and atom.value in ("unix", "windows"):
        return atom.value
    return 'target_{} = "{}"'.format(atom.key, atom.value)

def _render(expr):
    if expr.kind == "not":
        return "not({})".format(_render_atom(expr.terms[0][0]))
    conjunctions = []
    for conjunction in expr.terms:
        atoms = [_render_atom(atom) for atom in conjunction]
        conjunctions.append("all({})".format(", ".join(atoms)) if len(atoms) > 1 else atoms[0])
    return "any({})".format(", ".join(conjunctions)) if len(conjunctions) > 1 else conjunctions[0]

def _distinct(values):
    seen = {}
    for value in values:
        if value != "":
            seen[value] = None
    return seen.keys()

_KEYS = ["os", "arch", "env", "vendor"]

def infer_cfg(present, all_facts):
    """A `cfg()` expression true on exactly `present` among `all_facts`.

    Candidates are tried from the most natural to the most literal: a target
    family, a single `target_os`/`target_arch`/`target_env`/`target_vendor`
    value, the negation of one, a conjunction of two, a disjunction over the
    values of one key, and finally a disjunction naming each platform. The
    first candidate matching exactly the present platforms wins.

    Args:
        present (list): The `target_cfg_facts` of the platforms needing the dependency.
        all_facts (list): The `target_cfg_facts` of every platform analyzed.

    Returns:
        str: The expression, e.g. `cfg(target_os = "wasi")`.
    """
    present_triples = [f.triple for f in present]
    absent = [f for f in all_facts if f.triple not in present_triples]

    candidates = []
    for family in ("windows", "unix", "wasm"):
        candidates.append(_any([[_atom("family", family)]]))

    singles = []
    for key in _KEYS:
        values = _distinct([getattr(f, key) for f in present])
        if len(values) == 1:
            singles.append(_atom(key, values[0]))
            candidates.append(_any([[_atom(key, values[0])]]))

    for family in ("windows", "unix", "wasm"):
        candidates.append(_not(_atom("family", family)))
    for key in _KEYS:
        values = _distinct([getattr(f, key) for f in absent])
        if len(values) == 1:
            candidates.append(_not(_atom(key, values[0])))

    for i in range(len(singles)):
        for j in range(i + 1, len(singles)):
            candidates.append(_any([[singles[i], singles[j]]]))

    for key in _KEYS:
        values = _distinct([getattr(f, key) for f in present])
        if len(values) > 1:
            candidates.append(_any([[_atom(key, value)] for value in values]))

    candidates.append(_any([
        [_atom(key, getattr(f, key)) for key in _KEYS if getattr(f, key) != ""]
        for f in present
    ]))

    for candidate in candidates:
        exact = True
        for facts in all_facts:
            if _matches(candidate, facts) != (facts.triple in present_triples):
                exact = False
                break
        if exact:
            return "cfg({})".format(_render(candidate))

    fail("No `cfg()` expression distinguishes {} from {}. Platforms which share `target_os`, `target_arch`, `target_env` and `target_vendor` cannot be told apart in a manifest.".format(
        ", ".join(present_triples),
        ", ".join([f.triple for f in absent]),
    ))
