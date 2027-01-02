# TinyASR source

The manifest and Rust sources come from [dkaraush/tinyasr at c2e03f2](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84), API 10. The upstream Apache 2.0 license applies to these files. The Rust package builds from this source snapshot. Model weights are a separate download.

The vendored copy of `src/lid/gemm.rs` omits a trailing blank line.

`src/kernels.rs` adds the column offset before subtracting the first column in the two-panel arm64 path of `block`. The result is the same address. Upstream goes below zero in between, which stops debug builds on arm64 Linux.
