//! A fixture crate with a registry dependency and a path dependency.

#![doc = include_str!("notes.md")]

/// The version of the beta crate, parsed by semver.
pub fn beta_version() -> semver_crate::Version {
    semver_crate::Version::parse(beta::VERSION).expect("a valid version")
}
