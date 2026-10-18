//! The cli entrypoint for the `query` subcommand

use std::fs;
use std::path::PathBuf;

use anyhow::{bail, Result};
use clap::Parser;

use crate::config::Config;
use crate::context::Context;
use crate::lockfile::{parse_lockfile, Digest, Provenance};
use crate::metadata::rustc_cfgs::RustcCfgSource;
use crate::splicing::SplicingManifest;

/// Command line options for the `query` subcommand
#[derive(Parser, Debug)]
#[clap(about = "Command line options for the `query` subcommand", version)]
pub struct QueryOptions {
    /// The lockfile path for reproducible Cargo->Bazel renderings
    #[clap(long)]
    pub lockfile: PathBuf,

    /// The config file with information about the Bazel and Cargo workspace
    #[clap(long)]
    pub config: PathBuf,

    /// A generated manifest of splicing inputs
    #[clap(long)]
    pub splicing_manifest: PathBuf,

    /// Only check that this version of `cargo-bazel` can read the lockfile;
    /// its digest is not compared.
    #[clap(long)]
    pub load_only: bool,

    /// A rustc to ask for the `rustc --print=cfg` values of the platforms, in
    /// place of the `rustc-cfgs` tables. Checking a digest reads them.
    #[clap(long, env = "RUSTC")]
    pub rustc: Option<PathBuf>,

    /// The Rust release whose `rustc --print=cfg` tables `cfg(...)` dependencies
    /// are evaluated against, as `rustc --version` reports it; the lockfile
    /// records it and the digest of the values. Required unless
    /// `--rustc` is given.
    #[clap(long)]
    pub rustc_version: Option<String>,
}

/// Determine if the current lockfile needs to be re-pinned
pub fn query(opt: QueryOptions) -> Result<()> {
    // Read the lockfile
    let content = match fs::read_to_string(&opt.lockfile) {
        Ok(c) => c,
        Err(e) => bail!(
            "Unable to read lockfile `{}`\n{:?}",
            opt.lockfile.display(),
            e
        ),
    };

    // Deserialize it so we can easily compare it with
    let lockfile: Context = match parse_lockfile(&content) {
        Ok(ctx) => ctx,
        Err(e) => bail!(
            "Could not load lockfile `{}`: {}",
            opt.lockfile.display(),
            e
        ),
    };

    if opt.load_only {
        return Ok(());
    }

    // Check to see if a digest has been set
    let digest = match &lockfile.checksum {
        Some(d) => d.clone(),
        None => bail!("No digest provided in lockfile"),
    };

    // Load the config file. `config.label_injection_mapping` is populated
    // but unused for the digest check — `Digest::new` sanitizes it out
    // before hashing so this comparison stays stable across consumer-side
    // overrides (e.g., `single_version_override` on an injected dep);
    // otherwise every override would force a producer-side repin.
    let config = Config::try_from_path(&opt.config)?;

    let splicing_manifest = SplicingManifest::try_from_path(&opt.splicing_manifest)?;

    // Generate a new digest so we can compare it with the one in the lockfile
    let rustc_cfgs = RustcCfgSource::new(opt.rustc.clone(), opt.rustc_version.as_deref())?
        .ok_or_else(|| {
            anyhow::anyhow!("Checking a lockfile needs `--rustc-version` or `--rustc`")
        })?;
    let provenance = Provenance::current(
        &config.supported_platform_triples,
        rustc_cfgs.describe()?,
        &rustc_cfgs.texts_for(&config.supported_platform_triples)?,
    );
    let expected = Digest::new(&lockfile, &provenance, &splicing_manifest, None)?;

    if digest != expected {
        bail!("Digests do not match: Current {digest:?} != Expected {expected:?}");
    }

    // There is no need to repin
    Ok(())
}
