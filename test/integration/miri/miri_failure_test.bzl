"""A test that a `rust_miri_test` fails, and of what it reports."""

def _quote(value):
    return "'" + value.replace("'", "'\\''") + "'"

def _miri_failure_test_impl(ctx):
    test = ctx.attr.test
    executable = test[DefaultInfo].files_to_run.executable

    # The `rust_miri_test` is run as its own test action would run it: from
    # the runfiles root, with the environment the rule states.
    script = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.write(
        output = script,
        content = "\n".join([
            "#!/usr/bin/env bash",
            "set -uo pipefail",
        ] + [
            "export {}={}".format(key, _quote(value))
            for key, value in test[RunEnvironmentInfo].environment.items()
        ] + [
            "output=\"$({} 2>&1)\"".format(_quote(executable.short_path)),
            "status=$?",
            "echo \"${output}\"",
            "if [[ ${status} -eq 0 ]]; then",
            "  echo 'Miri was expected to fail the test, and passed it.' >&2",
            "  exit 1",
            "fi",
            "if ! grep -qF -- {} <<<\"${{output}}\"; then".format(_quote(ctx.attr.expected)),
            "  echo {} >&2".format(_quote("Miri failed the test without reporting: " + ctx.attr.expected)),
            "  exit 1",
            "fi",
            "",
        ]),
        is_executable = True,
    )

    return [DefaultInfo(
        executable = script,
        runfiles = ctx.runfiles(files = [executable]).merge(test[DefaultInfo].default_runfiles),
    )]

miri_failure_test = rule(
    implementation = _miri_failure_test_impl,
    doc = "Runs a `rust_miri_test` and passes when Miri fails it with `expected` in its output.",
    attrs = {
        "expected": attr.string(
            doc = "Text Miri's output must contain.",
            mandatory = True,
        ),
        "test": attr.label(
            doc = "The `rust_miri_test`, which is `manual` since it fails.",
            mandatory = True,
            providers = [RunEnvironmentInfo],
        ),
    },
    test = True,
)
