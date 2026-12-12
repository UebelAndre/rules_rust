"""# miri_toolchain.bzl"""

load(
    "//rust/private:miri_toolchain.bzl",
    _find_miri = "find_miri",
    _miri_stdlib = "miri_stdlib",
    _miri_toolchain = "miri_toolchain",
)

find_miri = _find_miri
miri_stdlib = _miri_stdlib
miri_toolchain = _miri_toolchain
