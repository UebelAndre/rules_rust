"""# rust_miri_test.bzl"""

load(
    "//rust/private:miri.bzl",
    _rust_miri_test = "rust_miri_test",
)

rust_miri_test = _rust_miri_test
