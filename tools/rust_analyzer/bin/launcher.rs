//! Exec-redirect shim that bridges a stable workspace-relative path
//! in the committed settings file (`${workspaceFolder}/.rules_rust_analyzer/<name>.exe`)
//! to the user-specific Bazel-cache path of the real toolchain binary.
//! `setup vscode` copies this binary into the launcher dir once per
//! logical name and writes the sidecar JSON it dispatches against.
//!
//! `.exe` everywhere is required by Node's `child_process.spawn` on
//! Windows (no `shell: true`, no PATHEXT lookup) and harmless on POSIX
//! (kernel ignores file extensions for `execve`). See
//! [`gen_rust_project_lib::DISCOVER_BINARY_FILENAME`] for the same
//! decision on the discover/flycheck side.
//!
//! The real binaries live in the external repositories of the user's
//! output base, which `bazel clean --expunge` removes. When the target is
//! gone the shim reruns the `setup` invocation recorded beside the paths,
//! which fetches the toolchain again and rewrites them, and then execs.

use std::{
    collections::HashMap,
    env, fs,
    path::{Path, PathBuf},
    process,
};

const PATHS_FILENAME: &str = "launcher_paths.json";

fn main() {
    let exe = env::current_exe().unwrap_or_else(|e| die(format!("locating current_exe: {e}")));
    let logical = logical_name(&exe)
        .unwrap_or_else(|| die(format!("current_exe has no file stem: {}", exe.display())));
    let paths_path = exe
        .parent()
        .unwrap_or_else(|| die(format!("current_exe has no parent: {}", exe.display())))
        .join(PATHS_FILENAME);
    let mut target = resolve_target(&paths_path, &logical)
        .unwrap_or_else(|e| die(format!("resolving {logical}: {e}")));
    if !target.exists() {
        repair(&paths_path, &target);
        target = resolve_target(&paths_path, &logical)
            .unwrap_or_else(|e| die(format!("resolving {logical} after repair: {e}")));
        if !target.exists() {
            die(format!(
                "{} is still missing after rerunning setup; run `bazel run \
                 @rules_rust//tools/rust_analyzer:setup` by hand",
                target.display()
            ));
        }
    }
    exec_replace(&target);
}

/// Rerun the `setup` invocation recorded under `repair` in the paths file,
/// in its workspace, with its stdout kept off ours: the shim's stdout is
/// the LSP channel.
fn repair(paths_path: &Path, missing: &Path) {
    let raw = fs::read_to_string(paths_path)
        .unwrap_or_else(|e| die(format!("reading {}: {e}", paths_path.display())));
    let map: serde_json::Value = serde_json::from_str(&raw)
        .unwrap_or_else(|e| die(format!("parsing {}: {e}", paths_path.display())));
    let Some(repair) = map.get("repair") else {
        die(format!(
            "{} does not exist (after a `bazel clean --expunge`?); run `bazel run \
             @rules_rust//tools/rust_analyzer:setup` again",
            missing.display()
        ));
    };
    let workspace = repair
        .get("workspace")
        .and_then(|w| w.as_str())
        .unwrap_or_else(|| die(format!("no repair workspace in {}", paths_path.display())));
    let command: Vec<&str> = repair
        .get("command")
        .and_then(|c| c.as_array())
        .map(|c| c.iter().filter_map(|a| a.as_str()).collect())
        .unwrap_or_default();
    let Some((program, args)) = command.split_first() else {
        die(format!("no repair command in {}", paths_path.display()));
    };
    eprintln!(
        "rules_rust launcher: {} does not exist (after a `bazel clean --expunge`?); rerunning \
         `{}` to restore it",
        missing.display(),
        command.join(" ")
    );
    let status = process::Command::new(program)
        .args(args)
        .current_dir(workspace)
        .stdout(process::Stdio::null())
        .status()
        .unwrap_or_else(|e| die(format!("running {}: {e}", command.join(" "))));
    if !status.success() {
        die(format!("`{}` exited with {status}", command.join(" ")));
    }
}

fn logical_name(exe: &Path) -> Option<String> {
    exe.file_stem().map(|s| s.to_string_lossy().into_owned())
}

/// Borrows strings out of `raw` to skip per-entry heap allocations on
/// the LSP-startup hot path. Entries other than paths (`repair`) are
/// skipped.
fn resolve_target(paths_path: &Path, logical: &str) -> Result<PathBuf, String> {
    let raw = fs::read_to_string(paths_path)
        .map_err(|e| format!("reading {}: {e}", paths_path.display()))?;
    let map: HashMap<&str, serde_json::Value> =
        serde_json::from_str(&raw).map_err(|e| format!("parsing {}: {e}", paths_path.display()))?;
    map.get(logical)
        .and_then(|value| value.as_str())
        .map(PathBuf::from)
        .ok_or_else(|| format!("no entry for `{logical}` in {}", paths_path.display()))
}

#[cfg(unix)]
fn exec_replace(target: &Path) -> ! {
    use std::os::unix::process::CommandExt;
    let err = process::Command::new(target)
        .args(env::args_os().skip(1))
        .exec();
    die(format!("exec {}: {err}", target.display()))
}

#[cfg(not(unix))]
fn exec_replace(target: &Path) -> ! {
    let mut cmd = process::Command::new(target);

    // On Windows, ensure the respective bin/ folder is on PATH.
    // This is necessary for rust_analyzer_proc_macro_srv, as it's in libexec/
    // and otherwise would be missing .dlls
    #[cfg(windows)]
    if let Some(sys_root) = target.parent().and_then(Path::parent) {
        let bin_dir = sys_root.join("bin");
        let mut path = std::env::var_os("PATH").unwrap_or("".into());
        path.push(";");
        path.push(bin_dir);
        cmd.env("PATH", path);
    }

    let status = cmd
        .args(env::args_os().skip(1))
        .status()
        .unwrap_or_else(|e| die(format!("spawn {}: {e}", target.display())));
    process::exit(status.code().unwrap_or(1));
}

fn die(msg: String) -> ! {
    eprintln!("rules_rust launcher: {msg}");
    process::exit(127);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn logical_name_strips_exe_suffix() {
        assert_eq!(
            logical_name(Path::new("/x/rust_analyzer.exe")).as_deref(),
            Some("rust_analyzer")
        );
    }

    #[test]
    fn logical_name_passes_through_when_no_suffix() {
        assert_eq!(
            logical_name(Path::new("/x/rustfmt")).as_deref(),
            Some("rustfmt")
        );
    }

    #[test]
    fn resolve_target_returns_mapped_path() {
        let tmp = std::env::temp_dir().join(format!("launcher_resolve_ok_{}", process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let paths = tmp.join(PATHS_FILENAME);
        fs::write(
            &paths,
            r#"{"rust_analyzer": "/abs/rust-analyzer", "rustfmt": "/abs/rustfmt"}"#,
        )
        .unwrap();
        let out = resolve_target(&paths, "rust_analyzer").unwrap();
        assert_eq!(out, PathBuf::from("/abs/rust-analyzer"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn resolve_target_skips_the_repair_entry() {
        let tmp = std::env::temp_dir().join(format!("launcher_resolve_repair_{}", process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let paths = tmp.join(PATHS_FILENAME);
        fs::write(
            &paths,
            r#"{"rustfmt": "/abs/rustfmt", "repair": {"workspace": "/ws", "command": ["bazel", "run", "//:setup"]}}"#,
        )
        .unwrap();
        assert_eq!(
            resolve_target(&paths, "rustfmt").unwrap(),
            PathBuf::from("/abs/rustfmt")
        );
        let err = resolve_target(&paths, "repair").unwrap_err();
        assert!(err.contains("repair"), "{err}");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn resolve_target_errors_on_missing_key_with_path_context() {
        let tmp = std::env::temp_dir().join(format!("launcher_resolve_miss_{}", process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let paths = tmp.join(PATHS_FILENAME);
        fs::write(&paths, r#"{"rust_analyzer": "/abs/rust-analyzer"}"#).unwrap();
        let err = resolve_target(&paths, "rustfmt").unwrap_err();
        assert!(err.contains("rustfmt"), "{err}");
        assert!(err.contains(PATHS_FILENAME), "{err}");
        let _ = fs::remove_dir_all(&tmp);
    }
}
