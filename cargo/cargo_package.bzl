"""# cargo_package.bzl"""

load(
    "//cargo/private:cargo_package.bzl",
    _CargoPackageInfo = "CargoPackageInfo",
    _cargo_package = "cargo_package",
    _cargo_workspace = "cargo_workspace",
)

CargoPackageInfo = _CargoPackageInfo
cargo_package = _cargo_package
cargo_workspace = _cargo_workspace
