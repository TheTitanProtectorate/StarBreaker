# Trusted offline build of the `starbreaker` CLI

This branch is upstream StarBreaker at release v0.3.2 (commit
`450fa284d4b1cbed6832675297dfb02579c0abd3`) with nothing changed and four
things added:

| Path | What it is |
| --- | --- |
| `docs/security-review-v0.3.2.md` | The security review of that commit. |
| `vendor/` | Every crates.io dependency in `Cargo.lock`, so a build needs no registry. |
| `.cargo/config.toml` | Points cargo at `vendor/` and turns its network access off. |
| `trusted-build/` | This file, the script that makes and checks `vendor/`, and the cargo-deny config. |

`.gitattributes` is also new: it stops git from rewriting line endings inside
`vendor/`.

`git diff 450fa284d4b1cbed6832675297dfb02579c0abd3 HEAD --stat -- . ':!vendor'`
lists every non-vendored change and should show only the files above.

## Build

```bash
cargo build --release --locked --offline -p starbreaker
```

The build needs a Rust toolchain (1.88 or newer) and a C compiler (the bundled
zstd library is C). It does not need network access. In a container, run it
with networking disabled so third-party build scripts cannot reach anything:

```dockerfile
RUN --network=none cargo build --release --locked --offline -p starbreaker
```

Only the CLI package builds from this branch. The GUI app, the MCP server,
tests, benches and non-Linux targets need crates that are vendored as stubs
(see below) and fail to compile by design.

## What is in `vendor/`

One directory per package in `Cargo.lock` (732), in two kinds:

- **Real crates (164).** Everything the CLI compiles on Linux, normal and build
  dependencies. Each is byte-identical to the crates.io release whose SHA-256
  is in `Cargo.lock`. `trusted-build/real-crates.txt` lists them with those
  checksums.
- **Stubs (568).** Every other package in `Cargo.lock`: dependencies of the
  GUI app and MCP server, dev-dependencies, and crates for other platforms.
  Cargo must read their manifests to resolve the locked workspace, but never
  compiles them for the CLI on Linux. A stub is the crate's own `Cargo.toml`
  plus empty placeholder source files. If a build ever needed one, it would
  fail to compile instead of pulling in unreviewed code.

## Regenerate or verify

```bash
trusted-build/vendor.sh generate   # rewrite vendor/ from crates.io
trusted-build/vendor.sh verify     # rebuild in a temp dir and diff against vendor/
```

Both need network access to crates.io and print nothing but a summary when all
is well. `verify` on a machine with an empty cargo cache is an independent
check that nothing in `vendor/` differs from what crates.io serves for the
locked checksums.

## Re-run the dependency audit

```bash
cargo deny --manifest-path cli/Cargo.toml --config trusted-build/deny.toml \
    check advisories sources bans
```

Run it from outside this checkout's cargo config (or with network allowed) so
cargo-deny can fetch the advisory database. New advisories are published all
the time; the review records the state on its date.

## Moving to a newer upstream release

Start a new branch from the new upstream commit, review the diff since the
last reviewed commit, run `trusted-build/vendor.sh generate`, repeat the audit,
and write a new review. Do not merge this branch into `main`: `vendor/` and
`.cargo/config.toml` only match this commit's `Cargo.lock`.
