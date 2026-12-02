"""Analysis tests for the errors `cargo_workspace` reports."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_ANALYSIS_TESTS = {
    str(Label("//cargo/tests/cargo_package/negative:analysis_tests")): True,
}

def _unknown_dependency_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "lists `serde` in `dependencies`, but it is not a dependency of the package")
    return analysistest.end(env)

unknown_dependency_test = analysistest.make(
    _unknown_dependency_test_impl,
    expect_failure = True,
    config_settings = _ANALYSIS_TESTS,
)

def _mismatched_requirement_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "requires `semver` version `2.0`, but the dependency tree resolves it to 1.0.25")
    return analysistest.end(env)

mismatched_requirement_test = analysistest.make(
    _mismatched_requirement_test_impl,
    expect_failure = True,
    config_settings = _ANALYSIS_TESTS,
)

def _select_without_platforms_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "uses `select()` on attributes which shape its manifest: :negative_select (deps)")
    return analysistest.end(env)

select_without_platforms_test = analysistest.make(
    _select_without_platforms_test_impl,
    expect_failure = True,
    config_settings = _ANALYSIS_TESTS,
)

def cargo_package_test_suite(name):
    """Defines the analysis tests.

    Args:
        name (str): The name of the test suite.
    """
    unknown_dependency_test(
        name = "unknown_dependency_test",
        target_under_test = ":unknown_dependency",
    )

    mismatched_requirement_test(
        name = "mismatched_requirement_test",
        target_under_test = ":mismatched_requirement",
    )

    select_without_platforms_test(
        name = "select_without_platforms_test",
        target_under_test = ":select_without_platforms",
    )

    native.test_suite(
        name = name,
        tests = [
            ":unknown_dependency_test",
            ":mismatched_requirement_test",
            ":select_without_platforms_test",
        ],
    )
