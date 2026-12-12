//! A proc-macro: it runs on the host, compiled by rustc, also under Miri.

use proc_macro::TokenStream;

/// Expands to `42`.
#[proc_macro]
pub fn answer(_input: TokenStream) -> TokenStream {
    "42".parse().unwrap()
}
