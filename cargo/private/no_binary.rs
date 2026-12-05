//! A cross platform implementation of `/bin/false`

fn main() {
    let program_name = std::env::args()
        .next()
        .unwrap_or_else(|| "unknown".to_string());

    eprintln!("No binary provided for {}", program_name);
    eprintln!(
        "This build script runs without a C/C++ toolchain. Set `use_cc_toolchain = 1` on its \
         `cargo_build_script`, or annotate the crate with `build_script_use_cc_toolchain`, to \
         run it with the resolved `cc_toolchain`."
    );
    std::process::exit(1);
}
