//! A fixture crate with a platform-specific dependency.

/// Parses a version on every platform.
pub fn parse(version: &str) -> Option<semver::Version> {
    semver::Version::parse(version).ok()
}

/// Relativizes a path, but only where WASI gives us paths to relativize.
#[cfg(target_os = "wasi")]
pub fn relative(path: &str, base: &str) -> Option<std::path::PathBuf> {
    pathdiff::diff_paths(path, base)
}
