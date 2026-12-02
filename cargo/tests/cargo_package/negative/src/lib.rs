//! A fixture crate whose packages disagree with the dependency tree.

/// The semver crate is the only dependency.
pub fn parse(version: &str) -> Option<semver::Version> {
    semver::Version::parse(version).ok()
}
