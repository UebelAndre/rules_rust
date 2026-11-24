//! Utility module for interacting with the cargo-bazel lockfile.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs;
use std::path::Path;
use std::process::Command;

use anyhow::{bail, Context as AnyhowContext, Result};
use hex::ToHex;
use serde::{Deserialize, Serialize};
use sha2::{Digest as Sha2Digest, Sha256};

use crate::context::Context;
use crate::metadata::Cargo;
use crate::splicing::{LockfileProjection, SplicingManifest, SplicingMetadata};
use crate::utils::target_triple::TargetTriple;

/// What produced a lockfile: the inputs to resolution which are neither in the
/// Cargo workspace nor in the splicing manifest. Recorded in the lockfile so a
/// difference between two of them can be explained, and hashed into the digest
/// so a change in any of them requires a repin.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Provenance {
    /// The version of `cargo-bazel`.
    pub(crate) cargo_bazel_version: String,

    /// The platforms resolved for.
    pub(crate) supported_platform_triples: BTreeSet<TargetTriple>,

    /// The output of `cargo --version`.
    pub(crate) cargo_version: String,

    /// The output of `rustc --version`.
    pub(crate) rustc_version: String,
}

impl Provenance {
    /// The provenance of a resolution performed now, with the given inputs.
    pub(crate) fn current(
        supported_platform_triples: &BTreeSet<TargetTriple>,
        cargo_bin: &Cargo,
        rustc_bin: &Path,
    ) -> Result<Self> {
        Ok(Self {
            cargo_bazel_version: env!("CARGO_PKG_VERSION").to_owned(),
            supported_platform_triples: supported_platform_triples.clone(),
            cargo_version: cargo_bin.full_version()?,
            rustc_version: Digest::bin_version(rustc_bin)?,
        })
    }
}

pub(crate) fn lock_context(
    mut context: Context,
    supported_platform_triples: &BTreeSet<TargetTriple>,
    splicing_manifest: &SplicingManifest,
    cargo_bin: &Cargo,
    rustc_bin: &Path,
    cargo_lockfile: Option<&cargo_lock::Lockfile>,
) -> Result<Context> {
    // Ensure there is no existing checksum or provenance which could impact the lockfile results
    context.checksum = None;
    context.provenance = None;

    let provenance = Provenance::current(supported_platform_triples, cargo_bin, rustc_bin)?;
    let checksum = Digest::new(&context, &provenance, splicing_manifest, cargo_lockfile)
        .context("Failed to generate context digest")?;

    Ok(Context {
        checksum: Some(checksum),
        provenance: Some(provenance),
        ..context
    })
}

/// Write a [crate::context::Context] to disk
pub(crate) fn write_lockfile(mut lockfile: Context, path: &Path, dry_run: bool) -> Result<()> {
    lockfile.strip_derived();
    let mut value = serde_json::to_value(&lockfile)?;
    strip_crate_ids(&mut value);
    compact_lockfile_value(&mut value);
    let content = format_lockfile(&value);

    if dry_run {
        println!("{content:#?}");
    } else {
        // Ensure the parent directory exists
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(path, content + "\n")
            .context(format!("Failed to write file to disk: {}", path.display()))?;
    }

    Ok(())
}

/// The fields of a crate which its key in `crates` already spells out.
const CRATE_ID_FIELDS: [&str; 2] = ["name", "version"];

/// Drops the `name` and `version` of every crate: the key of its entry,
/// `<name> <version>`, says both.
fn strip_crate_ids(lockfile: &mut serde_json::Value) {
    let Some(crates) = lockfile.get_mut("crates").and_then(|c| c.as_object_mut()) else {
        return;
    };
    for krate in crates.values_mut().filter_map(|k| k.as_object_mut()) {
        for field in CRATE_ID_FIELDS {
            krate.remove(field);
        }
    }
}

/// Puts back what [strip_crate_ids] dropped, from the key of each entry. An
/// entry which still has the fields, as lockfiles written before did, keeps
/// them.
fn restore_crate_ids(lockfile: &mut serde_json::Value) -> Result<()> {
    let Some(crates) = lockfile.get_mut("crates").and_then(|c| c.as_object_mut()) else {
        return Ok(());
    };
    for (id, krate) in crates.iter_mut() {
        let Some(krate) = krate.as_object_mut() else {
            continue;
        };
        let (name, version) = id
            .rsplit_once(' ')
            .with_context(|| format!("The crate key `{id}` is not `<name> <version>`"))?;
        krate.entry("name").or_insert_with(|| name.into());
        krate.entry("version").or_insert_with(|| version.into());
    }
    Ok(())
}

/// Parses a lockfile as [write_lockfile] writes it. What a lockfile leaves out
/// because it follows from the rest is put back.
pub(crate) fn parse_lockfile(content: &str) -> Result<Context> {
    let mut value: serde_json::Value = serde_json::from_str(content)?;
    restore_crate_ids(&mut value)?;
    let mut context: Context = serde_json::from_value(value)?;
    context.restore_derived();
    Ok(context)
}

/// Width up to which an array or object of scalars is written on one line.
const INLINE_WIDTH: usize = 100;

/// Formats a lockfile one entry per line, with short arrays and objects of
/// scalars on one line. Diffs stay per crate and per field, and the file is
/// under half the size of `serde_json`'s pretty output.
pub(crate) fn format_lockfile(value: &serde_json::Value) -> String {
    let mut out = String::new();
    write_json(&mut out, value, 0);
    out
}

fn is_scalar(value: &serde_json::Value) -> bool {
    !matches!(
        value,
        serde_json::Value::Array(_) | serde_json::Value::Object(_)
    )
}

/// The one-line form of `value` if it is a scalar or a short container of scalars.
fn inline_json(value: &serde_json::Value) -> Option<String> {
    let text = match value {
        serde_json::Value::Array(items) if items.iter().all(is_scalar) => {
            let items: Vec<String> = items.iter().map(|item| item.to_string()).collect();
            format!("[{}]", items.join(", "))
        }
        serde_json::Value::Object(map) if map.values().all(is_scalar) => {
            let entries: Vec<String> = map
                .iter()
                .map(|(key, value)| format!("{}: {}", serde_json::Value::from(key.as_str()), value))
                .collect();
            format!("{{{}}}", entries.join(", "))
        }
        value if is_scalar(value) => value.to_string(),
        _ => return None,
    };
    (text.len() <= INLINE_WIDTH || is_scalar(value)).then_some(text)
}

fn write_json(out: &mut String, value: &serde_json::Value, depth: usize) {
    if let Some(text) = inline_json(value) {
        out.push_str(&text);
        return;
    }
    let indent = |out: &mut String, depth: usize| out.push_str(&"  ".repeat(depth));
    match value {
        serde_json::Value::Array(items) => {
            out.push_str("[\n");
            for (i, item) in items.iter().enumerate() {
                indent(out, depth + 1);
                write_json(out, item, depth + 1);
                out.push_str(if i + 1 < items.len() { ",\n" } else { "\n" });
            }
            indent(out, depth);
            out.push(']');
        }
        serde_json::Value::Object(map) => {
            out.push_str("{\n");
            for (i, (key, value)) in map.iter().enumerate() {
                indent(out, depth + 1);
                out.push_str(&serde_json::Value::from(key.as_str()).to_string());
                out.push_str(": ");
                write_json(out, value, depth + 1);
                out.push_str(if i + 1 < map.len() { ",\n" } else { "\n" });
            }
            indent(out, depth);
            out.push('}');
        }
        scalar => out.push_str(&scalar.to_string()),
    }
}

/// Recursively rewrite `{"common": X, "selects": {}}` patterns in a lockfile
/// JSON value to just `X`.
///
/// [`crate::select::Select`] always serializes to the verbose two-field shape
/// because the Tera-based rendering templates (see
/// `src/rendering/templates/`) index `deps_set.common` / `deps_set.selects`
/// directly on a `serde_json::Value` and would break if handed a bare array.
/// The on-disk lockfile has no such consumer — its readers all go through
/// `Select`'s own `Deserialize` impl, which accepts both shapes — so we
/// collapse the empty-`selects` case here for a substantial size win. The
/// verbose shape is preserved when `selects` is non-empty because that shape
/// is meaningful (multiple platform-specific values).
pub(crate) fn compact_lockfile_value(value: &mut serde_json::Value) {
    match value {
        serde_json::Value::Object(map) => {
            // Only collapse when the object is exactly `{"common": _, "selects": {}}`.
            // Extra keys (or a missing key) mean this isn't a `Select` and we
            // must leave it alone.
            let is_empty_select = map.len() == 2
                && map.contains_key("common")
                && map
                    .get("selects")
                    .and_then(|s| s.as_object())
                    .is_some_and(|s| s.is_empty());
            if is_empty_select {
                let mut common = map.remove("common").unwrap();
                compact_lockfile_value(&mut common);
                *value = common;
            } else {
                for v in map.values_mut() {
                    compact_lockfile_value(v);
                }
            }
        }
        serde_json::Value::Array(items) => {
            for item in items {
                compact_lockfile_value(item);
            }
        }
        _ => {}
    }
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord, Clone)]
pub(crate) struct Digest(String);

impl Digest {
    /// The digest of a resolution: its context without checksum and provenance,
    /// what produced it, and the splicing inputs. `cargo_lockfile` is the
    /// `Cargo.lock` about to be written back, when one is, since the digest must
    /// cover what the next check reads from disk.
    pub(crate) fn new(
        context: &Context,
        provenance: &Provenance,
        splicing_manifest: &SplicingManifest,
        cargo_lockfile: Option<&cargo_lock::Lockfile>,
    ) -> Result<Self> {
        let mut splicing_metadata = SplicingMetadata::try_from((*splicing_manifest).clone())?;
        if let Some(cargo_lockfile) = cargo_lockfile {
            splicing_metadata.cargo_lock = Some(LockfileProjection::from(cargo_lockfile));
        }
        // The digest covers the written form of the context, so a lockfile
        // checks the same however it was loaded.
        let mut context = Context {
            checksum: None,
            provenance: None,
            ..context.clone()
        };
        context.strip_derived();
        Ok(Self::compute(&context, provenance, &splicing_metadata))
    }

    /// A helper for generating a hash and logging it's contents.
    fn compute_single_hash(data: &str, id: &str) -> String {
        let mut hasher = Sha256::new();
        hasher.update(data.as_bytes());
        hasher.update(b"\0");
        let hash = hasher.finalize().encode_hex::<String>();
        tracing::debug!("{} digest: {}", id, hash);
        hash
    }

    fn compute(
        context: &Context,
        provenance: &Provenance,
        splicing_metadata: &SplicingMetadata,
    ) -> Self {
        // Since this method is private, it should be expected that context is
        // always None. This then allows us to have this method not return a
        // Result.
        debug_assert!(context.checksum.is_none());
        debug_assert!(context.provenance.is_none());

        let mut hasher = Sha256::new();

        // The lockfile context (typically `cargo-bazel-lock.json`).
        hasher.update(Digest::compute_single_hash(
            &serde_json::to_string(context).unwrap(),
            "lockfile context",
        ));
        hasher.update(b"\0");

        // The toolchain and platforms the context was produced with.
        hasher.update(Digest::compute_single_hash(
            &serde_json::to_string(provenance).unwrap(),
            "provenance",
        ));
        hasher.update(b"\0");

        // Data collected about Cargo manifests and configs that feed into dependency generation. This file
        // is also generated by Bazel behind the scenes based on user inputs.
        hasher.update(Digest::compute_single_hash(
            &serde_json::to_string(splicing_metadata).unwrap(),
            "splicing manifest",
        ));
        hasher.update(b"\0");

        let hash = hasher.finalize().encode_hex::<String>();
        tracing::debug!("Digest hash: {}", hash);

        Self(hash)
    }

    pub(crate) fn bin_version(binary: &Path) -> Result<String> {
        let safe_vars = [
            OsStr::new("HOME"),
            OsStr::new("HOMEDRIVE"),
            OsStr::new("PATHEXT"),
            OsStr::new("NIX_LD"),
            OsStr::new("NIX_LD_LIBRARY_PATH"),
        ];
        let env = std::env::vars_os().filter(|(var, _)| safe_vars.contains(&var.as_os_str()));

        let output = Command::new(binary)
            .arg("--version")
            .env_clear()
            .envs(env)
            .output()
            .with_context(|| format!("Failed to run {} to get its version", binary.display()))?;

        if !output.status.success() {
            eprintln!("{}", String::from_utf8_lossy(&output.stdout));
            eprintln!("{}", String::from_utf8_lossy(&output.stderr));
            bail!("Failed to query cargo version")
        }

        let version = String::from_utf8(output.stdout)?.trim().to_owned();

        // TODO: There is a bug in the linux binary for Cargo 1.60.0 where
        // the commit hash reported by the version is shorter than what's
        // reported on other platforms. This conditional here is a hack to
        // correct for this difference and ensure lockfile hashes can be
        // computed consistently. If a new binary is released then this
        // condition should be removed
        // https://github.com/rust-lang/cargo/issues/10547
        let corrections = BTreeMap::from([
            (
                "cargo 1.60.0 (d1fd9fe 2022-03-01)",
                "cargo 1.60.0 (d1fd9fe2c 2022-03-01)",
            ),
            (
                "cargo 1.61.0 (a028ae4 2022-04-29)",
                "cargo 1.61.0 (a028ae42f 2022-04-29)",
            ),
        ]);

        if corrections.contains_key(version.as_str()) {
            Ok(corrections[version.as_str()].to_string())
        } else {
            Ok(version)
        }
    }
}

impl PartialEq<str> for Digest {
    fn eq(&self, other: &str) -> bool {
        self.0 == other
    }
}

impl PartialEq<String> for Digest {
    fn eq(&self, other: &String) -> bool {
        &self.0 == other
    }
}

#[cfg(test)]
mod test {
    use crate::splicing::cargo_config::{AdditionalRegistry, CargoConfig, Registry};
    use crate::utils::target_triple::TargetTriple;

    use super::*;

    fn provenance() -> Provenance {
        Provenance {
            cargo_bazel_version: "0.1.0".to_owned(),
            supported_platform_triples: BTreeSet::from([
                TargetTriple::from_bazel("aarch64-apple-darwin".to_owned()),
                TargetTriple::from_bazel("x86_64-unknown-linux-gnu".to_owned()),
            ]),
            cargo_version: "cargo 1.57.0 (b2e52d7ca 2021-10-21)".to_owned(),
            rustc_version: "rustc 1.57.0 (f1edd0429 2021-11-29)".to_owned(),
        }
    }

    #[test]
    fn simple_digest() {
        let digest = Digest::compute(
            &Context::default(),
            &provenance(),
            &SplicingMetadata::default(),
        );

        assert_eq!(
            Digest("8a22835a6d23fd038a25fe5e18c40aaff079577ef5eb1e1d623590288d084d90".to_owned()),
            digest,
        );
    }

    /// Every field of the provenance is an input to resolution.
    #[test]
    fn digest_changes_with_provenance() {
        let base = Digest::compute(
            &Context::default(),
            &provenance(),
            &SplicingMetadata::default(),
        );
        for changed in [
            Provenance {
                cargo_bazel_version: "0.2.0".to_owned(),
                ..provenance()
            },
            Provenance {
                supported_platform_triples: BTreeSet::from([TargetTriple::from_bazel(
                    "aarch64-apple-darwin".to_owned(),
                )]),
                ..provenance()
            },
            Provenance {
                cargo_version: "cargo 1.58.0".to_owned(),
                ..provenance()
            },
            Provenance {
                rustc_version: "rustc 1.58.0".to_owned(),
                ..provenance()
            },
        ] {
            assert_ne!(
                base,
                Digest::compute(&Context::default(), &changed, &SplicingMetadata::default()),
                "{changed:?}"
            );
        }
    }

    #[test]
    fn digest_with_splicing_metadata() {
        let splicing_metadata = SplicingMetadata {
            direct_packages: BTreeMap::from([(
                "rustonomicon".to_owned(),
                cargo_toml::DependencyDetail {
                    version: Some("1.0.0".to_owned()),
                    ..cargo_toml::DependencyDetail::default()
                },
            )]),
            manifests: BTreeMap::new(),
            cargo_config: None,
            cargo_lock: None,
            resolver_version: cargo_toml::Resolver::V2,
        };

        let digest = Digest::compute(&Context::default(), &provenance(), &splicing_metadata);

        assert_eq!(
            Digest("5d6df71d3850b0d791784fc2835c667b4a592397a11068dd9bcc529b174b997f".to_owned()),
            digest,
        );

        // The package set of the `Cargo.lock` is an input too.
        let lockfile: cargo_lock::Lockfile = indoc::indoc! {r#"
            version = 3

            [[package]]
            name = "rustonomicon"
            version = "1.0.0"
            source = "registry+https://github.com/rust-lang/crates.io-index"
            checksum = "0000000000000000000000000000000000000000000000000000000000000000"
        "#}
        .parse()
        .unwrap();
        let with_lockfile = SplicingMetadata {
            cargo_lock: Some(LockfileProjection::from(&lockfile)),
            ..splicing_metadata
        };
        assert_ne!(
            digest,
            Digest::compute(&Context::default(), &provenance(), &with_lockfile)
        );
    }

    #[test]
    fn digest_with_cargo_config() {
        let cargo_config = CargoConfig {
            registries: BTreeMap::from([
                (
                    "art-crates-remote".to_owned(),
                    AdditionalRegistry {
                        index: "https://artprod.mycompany/artifactory/git/cargo-remote.git"
                            .to_owned(),
                        token: None,
                    },
                ),
                (
                    "crates-io".to_owned(),
                    AdditionalRegistry {
                        index: "https://github.com/rust-lang/crates.io-index".to_owned(),
                        token: None,
                    },
                ),
            ]),
            registry: Registry {
                default: "art-crates-remote".to_owned(),
                token: None,
            },
            source: BTreeMap::new(),
        };

        let splicing_metadata = SplicingMetadata {
            cargo_config: Some(cargo_config),
            resolver_version: cargo_toml::Resolver::V2,
            ..SplicingMetadata::default()
        };

        let digest = Digest::compute(&Context::default(), &provenance(), &splicing_metadata);

        assert_eq!(
            Digest("132ca640980590ac0822dd33a702f158d7309e0730b0b14ed214ea4c6b939be5".to_owned()),
            digest,
        );
    }

    /// The digest covers the context's resolution, not its checksum or provenance
    /// fields, so a lockfile read back from disk hashes to its own checksum.
    #[test]
    fn digest_ignores_stored_checksum_and_provenance() {
        let context = Context::default();
        let expected =
            Digest::new(&context, &provenance(), &SplicingManifest::default(), None).unwrap();

        let stored = Context {
            checksum: Some(expected.clone()),
            provenance: Some(provenance()),
            ..context
        };
        assert_eq!(
            expected,
            Digest::new(&stored, &provenance(), &SplicingManifest::default(), None).unwrap()
        );
    }

    #[test]
    fn lockfile_format_is_dense_and_round_trips() {
        let value = serde_json::json!({
            "crates": {
                "serde 1.0.0": {
                    "common_attrs": {
                        "crate_features": ["default", "std"],
                        "deps": [{"id": "serde_core 1.0.0", "target": "serde_core"}],
                    },
                    "name": "serde",
                    "targets": [{"Library": {"crate_name": "serde", "crate_root": "src/lib.rs"}}],
                }
            },
            "direct_deps": [],
            "long": (0..40).map(|i| format!("entry-number-{i}")).collect::<Vec<_>>(),
        });

        let text = format_lockfile(&value);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&text).unwrap(),
            value
        );
        assert!(text.contains(r#""crate_features": ["default", "std"]"#));
        assert!(text.contains(r#"{"id": "serde_core 1.0.0", "target": "serde_core"}"#));
        assert!(text.contains(r#""direct_deps": []"#));
        // Long arrays and nested containers still go one entry per line.
        assert!(text.contains("\"entry-number-0\",\n"));
        assert!(text.contains("\"targets\": [\n"));
        assert!(text.len() < serde_json::to_string_pretty(&value).unwrap().len());
    }
}
