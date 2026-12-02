"""Semver"""

def semver(version):
    """Constructs a struct containing separated sections of a semantic version value.

    Parses per [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html):
    `MAJOR.MINOR.PATCH[-PRE-RELEASE][+BUILD-METADATA]`.

    Args:
        version (str): The semver value.

    Returns:
        struct:
            - major (int): The semver's major component. E.g. `1` from `1.2.3`.
            - minor (int): The semver's minor component. E.g. `2` from `1.2.3`.
            - patch (int): The semver's patch component. E.g. `3` from `1.2.3`.
            - pre (optional str): The semver's pre-release identifier. E.g. `rc4`
              from `1.2.3-rc4`, `beta.1` from `1.0.0-beta.1+exp.sha`. `None` when
              no `-` is present.
            - build (optional str): The semver's build metadata identifier. E.g.
              `exp.sha.5114f85` from `1.0.0-beta+exp.sha.5114f85`. `None` when no
              `+` is present.
            - str (str): The full string value of the semver.
    """

    # Build metadata is everything after the first `+`. Per the spec, `+` cannot
    # appear inside MAJOR.MINOR.PATCH or the pre-release identifier, so this is
    # always a clean split.
    core, plus, build = version.partition("+")
    if not plus:
        build = None

    # Pre-release is everything after the first `-` in the core. Multiple dashes
    # are allowed in the pre-release identifier itself (e.g. `1.2.3-alpha-test`),
    # so we only split on the first one.
    main, dash, pre = core.partition("-")
    if not dash:
        pre = None

    parts = main.split(".")
    if len(parts) != 3:
        fail("Unexpected number of parts for semver value: {}".format(version))

    return struct(
        major = int(parts[0]),
        minor = int(parts[1]),
        patch = int(parts[2]),
        pre = pre,
        build = build,
        str = version,
    )

_OPERATORS = [">=", "<=", ">", "<", "=", "^", "~"]

def _requirement_version(text, requirement):
    """Parses the `1`, `1.2`, or `1.2.3` (optionally `-pre`) of one comparator."""
    main, dash, pre = text.partition("-")
    if not dash:
        pre = None
    parts = main.split(".")
    if not main or len(parts) > 3:
        fail("Invalid version requirement `{}`".format(requirement))
    for part in parts:
        if not part.isdigit():
            fail("Invalid version requirement `{}`".format(requirement))
    nums = [int(part) for part in parts]
    return struct(
        major = nums[0],
        minor = nums[1] if len(nums) > 1 else None,
        patch = nums[2] if len(nums) > 2 else None,
        pre = pre,
    )

def _comparator(text, requirement):
    text = text.strip()
    op = ""
    for candidate in _OPERATORS:
        if text.startswith(candidate):
            op = candidate
            text = text[len(candidate):].strip()
            break

    # `*` matches everything. `1.*` and `1.2.*` cover the same ranges as
    # `~1` and `~1.2`.
    parts = text.split(".")
    if parts[-1] in ("*", "x", "X"):
        if op:
            fail("Invalid version requirement `{}`: wildcards take no operator".format(requirement))
        if len(parts) == 1:
            return struct(op = "*", version = None)
        text = ".".join(parts[:-1])
        op = "~"

    return struct(
        op = op or "^",
        version = _requirement_version(text, requirement),
    )

def _comparator_matches(comparator, version):
    if comparator.op == "*":
        return True

    req = comparator.version
    lower = (req.major, req.minor or 0, req.patch or 0)
    actual = (version.major, version.minor, version.patch)

    if comparator.op == "^":
        if req.major > 0:
            upper = (req.major + 1, 0, 0)
        elif req.minor == None:
            upper = (1, 0, 0)
        elif req.minor > 0:
            upper = (0, req.minor + 1, 0)
        elif req.patch == None:
            upper = (0, 1, 0)
        else:
            upper = (0, 0, req.patch + 1)
        return lower <= actual and actual < upper

    if comparator.op == "~":
        upper = (req.major + 1, 0, 0) if req.minor == None else (req.major, req.minor + 1, 0)
        return lower <= actual and actual < upper

    # A partial version under a comparison operator covers a range: `=1.2` is
    # `>=1.2.0, <1.3.0`, `>1.2` is `>=1.3.0`, and `<=1.2` is `<1.3.0`.
    if req.patch != None:
        after = None
    elif req.minor != None:
        after = (req.major, req.minor + 1, 0)
    else:
        after = (req.major + 1, 0, 0)

    if comparator.op == "=":
        return actual == lower if after == None else (lower <= actual and actual < after)
    if comparator.op == ">=":
        return actual >= lower
    if comparator.op == ">":
        return actual > lower if after == None else actual >= after
    if comparator.op == "<":
        return actual < lower
    if comparator.op == "<=":
        return actual <= lower if after == None else actual < after
    fail("Unknown operator `{}`".format(comparator.op))

def semver_matches(requirement, version):
    """Whether a version satisfies a Cargo version requirement.

    Implements the operators of Cargo's
    [specifying dependencies](https://doc.rust-lang.org/cargo/reference/specifying-dependencies.html)
    reference: caret (the default), tilde, wildcards, comparison operators, and
    comma-separated combinations. Build metadata is ignored. A pre-release
    version matches only when a comparator names a pre-release of the same
    `MAJOR.MINOR.PATCH`; pre-release identifiers are not otherwise ordered.

    Args:
        requirement (str): The requirement, e.g. `1.0`, `~1.2.3`, `>=1.2, <1.5`.
        version (struct): A version from `semver()`.

    Returns:
        bool: Whether `version` satisfies `requirement`.
    """
    requirement = requirement.strip()
    if not requirement:
        fail("Invalid version requirement: empty")
    comparators = [_comparator(text, requirement) for text in requirement.split(",")]
    for comparator in comparators:
        if not _comparator_matches(comparator, version):
            return False
    if version.pre != None:
        for comparator in comparators:
            req = comparator.version
            if req != None and req.pre != None and (req.major, req.minor, req.patch) == (version.major, version.minor, version.patch):
                return True
        return False
    return True
