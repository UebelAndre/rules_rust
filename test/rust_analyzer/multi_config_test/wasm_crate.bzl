"""A rule building a crate for wasm32 behind a transition, as `rust_wasm_bindgen` does."""

load("@rules_rust//rust:defs.bzl", "rust_analyzer_aspect", "rust_common")

# buildifier: disable=bzl-visibility
load("@rules_rust//rust/private:providers.bzl", "RustAnalyzerGroupInfo", "RustAnalyzerInfo")

def _wasm_transition_impl(_settings, _attr):
    return {"//command_line_option:platforms": str(Label("@rules_rust//rust/platform:wasm32"))}

_wasm_transition = transition(
    implementation = _wasm_transition_impl,
    inputs = [],
    outputs = ["//command_line_option:platforms"],
)

def _wasm_crate_impl(ctx):
    crate = ctx.attr.crate[0]
    providers = [DefaultInfo(files = crate[DefaultInfo].files)]

    # Forward what the rust-analyzer aspect produced for the wasm32 crate, as
    # `rust_wasm_bindgen` does, so a discovery build of this target yields it.
    for provider in (RustAnalyzerInfo, RustAnalyzerGroupInfo):
        if provider in crate:
            providers.append(crate[provider])
    if OutputGroupInfo in crate:
        output_info = crate[OutputGroupInfo]
        output_groups = {}
        for group in ["rust_analyzer_crate_spec", "rust_analyzer_proc_macro_dylib", "rust_analyzer_src", "rust_generated_srcs"]:
            if hasattr(output_info, group):
                output_groups[group] = getattr(output_info, group)
        providers.append(OutputGroupInfo(**output_groups))

    return providers

wasm_crate = rule(
    implementation = _wasm_crate_impl,
    doc = "Builds `crate` for `wasm32-unknown-unknown` and forwards its rust-analyzer providers.",
    attrs = {
        "crate": attr.label(
            doc = "The crate to build for wasm32.",
            aspects = [rust_analyzer_aspect],
            cfg = _wasm_transition,
            mandatory = True,
            providers = [rust_common.crate_info],
        ),
        "_allowlist_function_transition": attr.label(
            default = Label("@bazel_tools//tools/allowlists/function_transition_allowlist"),
        ),
    },
)
