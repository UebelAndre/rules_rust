//! The two halves of a `rust_miri_test`.
//!
//! Miri interprets the crate in a build action, with the command line a
//! `Rustc` action for the crate would run and `miri` in the place of `rustc`.
//! Given arguments, this is the executable of that action: it runs the
//! command which follows `--` and records what it printed and how it exited,
//! exiting successfully itself so that a failure is the test's to report.
//!
//! Given none, it is the executable of the test: it prints what the action
//! recorded and exits as Miri did.

use std::env;
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::PathBuf;
use std::process::{Command, ExitCode};

use runfiles::Runfiles;

/// The file of what Miri printed, as an rlocation path.
const OUTPUT_ENV: &str = "MIRI_TEST_OUTPUT";
/// The file of Miri's exit code, as an rlocation path.
const EXIT_CODE_ENV: &str = "MIRI_TEST_EXIT_CODE";

/// What the action is asked to do.
#[derive(Debug, PartialEq)]
struct Action {
    /// Where the output of the command goes, its standard error included.
    output: PathBuf,
    /// Where the exit code of the command goes.
    exit_code: PathBuf,
    /// The command.
    command: Vec<String>,
}

fn parse_action(args: impl IntoIterator<Item = String>) -> Result<Action, String> {
    let mut args = args.into_iter();
    let mut output = None;
    let mut exit_code = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--output" => output = args.next(),
            "--exit-code" => exit_code = args.next(),
            "--" => break,
            other => return Err(format!("unexpected argument `{other}`")),
        }
    }
    let command: Vec<String> = args.collect();
    if command.is_empty() {
        return Err("no command follows `--`".to_owned());
    }
    Ok(Action {
        output: output.ok_or("`--output` is not set")?.into(),
        exit_code: exit_code.ok_or("`--exit-code` is not set")?.into(),
        command,
    })
}

/// The exit code a test can repeat: a process killed by a signal has none.
fn exit_code(code: Option<i32>) -> u8 {
    code.map_or(1, |code| if code == 0 { 0 } else { code.clamp(1, 255) as u8 })
}

fn run_action(action: &Action) -> io::Result<()> {
    let output = File::create(&action.output)?;
    let status = Command::new(&action.command[0])
        .args(&action.command[1..])
        .stdout(output.try_clone()?)
        .stderr(output)
        .status()?;
    fs::write(&action.exit_code, format!("{}\n", exit_code(status.code())))
}

fn report() -> Result<u8, String> {
    let runfiles = Runfiles::create().map_err(|err| format!("failed to find the runfiles: {err}"))?;
    let read = |env_var: &str| -> Result<Vec<u8>, String> {
        let path = env::var(env_var).map_err(|_| format!("{env_var} is not set"))?;
        let file = runfiles
            .rlocation(&path)
            .ok_or_else(|| format!("{path} is not among the runfiles"))?;
        fs::read(&file).map_err(|err| format!("failed to read {}: {err}", file.display()))
    };

    let output = read(OUTPUT_ENV)?;
    io::stdout()
        .write_all(&output)
        .map_err(|err| format!("failed to print Miri's output: {err}"))?;

    let code = String::from_utf8_lossy(&read(EXIT_CODE_ENV)?).trim().to_owned();
    code.parse().map_err(|_| format!("`{code}` is not an exit code"))
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() {
        return match report() {
            Ok(code) => ExitCode::from(code),
            Err(err) => {
                eprintln!("{err}");
                ExitCode::FAILURE
            }
        };
    }

    let result = parse_action(args).and_then(|action| {
        run_action(&action).map_err(|err| format!("failed to run {}: {err}", action.command[0]))
    });
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("{err}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(args: &[&str]) -> Vec<String> {
        args.iter().map(|arg| (*arg).to_owned()).collect()
    }

    #[test]
    fn the_command_follows_the_separator() {
        assert_eq!(
            parse_action(args(&[
                "--output",
                "out.txt",
                "--exit-code",
                "code.txt",
                "--",
                "process_wrapper",
                "--",
                "miri",
                "--output",
            ])),
            Ok(Action {
                output: "out.txt".into(),
                exit_code: "code.txt".into(),
                command: args(&["process_wrapper", "--", "miri", "--output"]),
            })
        );
    }

    #[test]
    fn a_command_and_both_files_are_required() {
        assert!(parse_action(args(&["--output", "out.txt", "--exit-code", "code.txt", "--"])).is_err());
        assert!(parse_action(args(&["--output", "out.txt", "--", "miri"])).is_err());
        assert!(parse_action(args(&["--exit-code", "code.txt", "--", "miri"])).is_err());
        assert!(parse_action(args(&["miri"])).is_err());
    }

    #[test]
    fn a_failure_is_never_reported_as_success() {
        assert_eq!(exit_code(Some(0)), 0);
        assert_eq!(exit_code(Some(1)), 1);
        assert_eq!(exit_code(Some(101)), 101);
        assert_eq!(exit_code(Some(-1)), 1);
        assert_eq!(exit_code(Some(256)), 255);
        assert_eq!(exit_code(None), 1);
    }

    #[test]
    fn the_action_records_output_and_exit_code() {
        let scratch = PathBuf::from(env::var("TEST_TMPDIR").unwrap());
        let action = Action {
            output: scratch.join("output"),
            exit_code: scratch.join("exit_code"),
            // The test binary itself, asked for a test which does not exist.
            command: vec![
                env::current_exe().unwrap().to_str().unwrap().to_owned(),
                "--list".to_owned(),
            ],
        };
        run_action(&action).unwrap();
        assert_eq!(fs::read_to_string(&action.exit_code).unwrap(), "0\n");
        assert!(fs::read_to_string(&action.output)
            .unwrap()
            .contains("the_action_records_output_and_exit_code: test"));
    }
}
