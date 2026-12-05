# Security review: `starbreaker` CLI v0.3.2

| | |
| --- | --- |
| Reviewed commit | `450fa284d4b1cbed6832675297dfb02579c0abd3` (upstream tag `v0.3.2`, signed by the upstream author, shown as verified by GitHub) |
| Reviewed on | 2026-12-05 |
| Reviewer | An AI agent (Claude), for the fork owner. No human has checked this review. |
| Scope | The `starbreaker` CLI package and the eleven workspace crates it links, as built for Linux. The GUI app (`app/`), MCP server (`mcp/`), Blender add-on and website are out of scope and are not built. |
| Focus | The commands the fork owner runs: `p4k extract -o <dir> --filter <glob>`, `dcb extract --dcb <file> --format json -o <dir>` and `--version`. |

## Verdict

I found no malicious code and nothing that tries to reach the network, start
other programs, read credentials or touch files outside its inputs and its
output directory on purpose. I consider this commit safe to run for the three
commands above **inside the locked-down container it was reviewed for** (no
network, read-only root, read-only game install, one writable data directory,
no capabilities, non-root).

It is not hardened against hostile input files. One real bug (path traversal
while extracting, finding 1) means I would not point it at a `.p4k` or `.dcb`
from an untrusted source outside a sandbox.

Read "What this review does not prove" before relying on the verdict.

## What was checked

**Provenance.** The fork holds the same commit object as upstream's `v0.3.2`
tag (git hashes are content hashes, so the tree is identical). The pin is the
commit hash, never the tag name.

**First-party code (about 63,000 lines of Rust in `cli/src` and
`crates/*/src`).**

- Read in full, the code on the three commands' paths: `cli/src/main.rs`,
  `p4k.rs`, `dcb.rs`, `common.rs`; `starbreaker-p4k` (`archive.rs`, `owned.rs`,
  `discover.rs`, `crypto.rs`, `posread.rs`); `starbreaker-common`
  (`reader.rs`, `discover.rs`, `progress.rs`); `starbreaker-datacore`
  (`database.rs`, `walker.rs`, `export/mod.rs`, `export/json.rs`).
- Searched, not read line by line, everything else (the 3D, `.blend`, audio,
  texture and character crates) for: process spawning, sockets and HTTP,
  `unsafe`, FFI and raw pointers, file writes and deletes, environment
  variables, home-directory, registry or credential access, URLs and IP
  addresses, embedded binaries, and `include!`-style macros.

Results:

- **Network:** none. No use of `std::net` or any HTTP crate. `reqwest` appears
  only as a dev-dependency of one example program and is not compiled.
- **Process spawning:** one function in `cli/src/entity.rs` runs `blender`,
  but it is dead code and is not in the binary (finding 4).
- **`unsafe`:** two places. A memory-counting wrapper around the system
  allocator (`cli/src/main.rs`) and a parent pointer in the progress reporter
  (`starbreaker-common/src/progress.rs`, finding 3). No FFI, no `transmute`.
- **File access:** game files are opened read-only. Writes go to the directory
  given with `-o`, subject to finding 1. Nothing deletes or modifies inputs.
- **Build-time code:** no `build.rs` and no proc macro in any crate the CLI
  uses. The only first-party build script belongs to the GUI app.
- **Checked-in binaries:** one, `crates/starbreaker-blend/src/dna1_blender501.bin`,
  a Blender struct-layout table that is copied into `.blend` output as data.

**The compiled binary.** I built the CLI from this branch with an empty cargo
cache and no network interface, natively and in a `rust:1-bookworm` container. Its dynamic imports contain no `socket`,
`connect`, `send`, `recv`, `getaddrinfo`, `fork`, `exec*`, `posix_spawn`,
`system` or `dlopen`. The only URLs in the binary are clap's issue-tracker
link and XML and XMP namespace constants. (It does import the generic `syscall`
function, as Rust's standard library always does, so this is strong evidence,
not proof.)

**Dependencies.**

- `Cargo.lock` has 746 packages: 14 workspace members and 732 from crates.io,
  each with a SHA-256 checksum. No git dependencies, no alternative
  registries, no `[patch]` section. `cargo deny check sources` passes.
- The CLI compiles 164 of those on Linux (about 1.7 million lines of Rust,
  plus the bundled zstd C library, about 80,000 lines). They are listed in
  `trusted-build/real-crates.txt`. All are established crates; nothing looks
  like a typosquat.
- All 23 build scripts among them were checked: the short ones read in full,
  the long ones searched for file, network and process use. They probe the
  compiler version, emit `cfg` flags, write into cargo's `OUT_DIR`, and in one
  case (`zstd-sys`) compile the bundled C library. None touches the network.
- All 13 proc-macro crates were searched the same way. None reads files,
  spawns processes or uses the network.
- A search of all 164 crates found process spawning only in build tooling
  (`cc`, `pkg-config`, `autocfg` and similar) and no socket use in any crate
  that ends up in the binary.
- `cargo audit` and `cargo deny check advisories` were run against the RustSec
  database as of the review date. See "Known advisories".

## Findings

| # | Severity | Finding | Affects the three commands? |
| --- | --- | --- | --- |
| 1 | Medium in general, low in the container | Path traversal when extracting ("zip slip") | Yes |
| 2 | Low | Malformed input can exhaust memory or crash the process | Yes |
| 3 | Low | Progress reporter keeps an unchecked parent pointer | No |
| 4 | Informational | Dead code that would run `blender` from `PATH` | No |
| 5 | Informational | More dependencies than the CLI needs | No |

**1. Path traversal when extracting.** `p4k extract` writes each entry to
`output.join(entry.name)` (`cli/src/p4k.rs`, lines 211, 273, 280, 397, 420 and
430), and `dcb extract` does the same with file names from the DataCore string
table (`cli/src/dcb.rs`, line 137). Names are not checked for `..` or absolute
paths. I confirmed it for `p4k extract` with a crafted archive: an entry named
`../escaped.txt` was written outside the output directory, and one with an
absolute name was written to that absolute path. The same pattern in
`dcb extract` was read, not exercised. Exploiting it needs a malicious archive;
the real `Data.p4k` and `Game2.dcb` come from the game's publisher. In the
container the process can only write to the data directory and a tmpfs, so the
worst case is overwriting files in that data directory. I checked this by
running the crafted archive in a container with those settings: writes aimed
at `/etc`, the game-install mount and the binary itself failed with "Read-only
file system", and a `../..` entry landed elsewhere inside the data directory.
A fix is to reject any entry whose path has a `..`, root or drive-prefix
component.

**2. Resource exhaustion and panics on malformed input.** The parsers size
buffers from fields in the file (`archive.rs` lines 204, 459, 603 and the
decompression helpers), index arrays with unchecked values from the file
(`database.rs`, `walker.rs`), and recurse without a depth limit when following
pointers. A corrupt or hostile file can make the process allocate without
bound, panic, or overflow its stack. This is all safe Rust, so the result is a
crash, not memory corruption. Related advisory: RUSTSEC-2026-0344 in `ruzstd`.
A container memory limit, or the CLI's own `--mem-cap` flag, bounds it.

**3. Unchecked parent pointer in `Progress::sub`.** The sub-progress object
stores a raw pointer to its parent with no lifetime tying them together; the
comment says a wrapper type enforces this, but no such type exists. Misuse
inside the codebase could dereference a dangling pointer. It is not reachable
from the three commands (they pass no progress object) and not controllable
by input files.

**4. Dead code that spawns Blender.** `assemble_master_blend_from_scene_json`
(`cli/src/entity.rs`, line 750) writes an embedded Python script to a
predictable temp-file name and runs `blender` from `PATH`. It is marked
`#[allow(dead_code)]`, is never called, and is absent from the binary. If it
were revived it should use an unpredictable temp file.

**5. Larger dependency surface than needed.** `starbreaker-dds` enables all of
the `image` crate's default formats, which pulls in an AV1 encoder and several
other codecs the CLI never uses; `memmap2` is declared by `starbreaker-datacore`
and never used; the `.blend` writer links the C zstd library while the archive
reader uses a pure-Rust one. None of this is on the three commands' paths, but
it is code in the binary.

Not findings, noted so nobody is surprised: the AES key in
`starbreaker-p4k/src/crypto.rs` is the publisher's well-known archive key, used
only to decrypt game data. With no `--p4k` and no `SC_DATA_P4K`, the CLI looks
for the newest `Data.p4k` under the default install folders.

## Known advisories

RustSec advisories that match crates the CLI compiles on Linux, as reported by
`cargo audit` 0.23.0 and `cargo deny` 0.22.3 on the review date. Reachability
is my reading of how this codebase calls each crate, judged from the advisory
titles.

| Crate | Advisories | Used by | Reachable from the three commands? |
| --- | --- | --- | --- |
| `ruzstd` 0.8.3 | RUSTSEC-2026-0344 (decompression bomb, out of memory) | Archive reader | Yes, by `p4k extract`. Crash only. See finding 2. |
| `quick-xml` 0.37.5 | RUSTSEC-2026-0194, -0195 (slow parsing, memory growth) | XML reading in the socpak and audio code; XML writing in the DataCore exporter | No. `--format json` does not use it, and the namespace reader named in -0195 is not used at all. |
| `zstd` 0.13.3, `zstd-safe` 7.2.4, `zstd-sys` 2.0.16 | RUSTSEC-2026-0391, -0398, -0403, -0410, and ten unsoundness notices on `zstd-safe` | `.blend` reading and writing only | No. The calls used are plain stream encode and decode; the dictionary, seekable, context-cloning and WebAssembly APIs named in the notices are not called. |
| `crossbeam-epoch` 0.9.18 | RUSTSEC-2026-0204 (pointer formatting) | Internals of the `rayon` thread pool | No. The affected formatting API is not called. |
| `memmap2` 0.9.10 | RUSTSEC-2026-0186 (unsound) | Declared, never used | No. |
| `anyhow` 1.0.102 | RUSTSEC-2026-0190 (unsound `downcast_mut`) | AV1 encoder dependencies | No. |
| `paste` 1.0.15, `number_prefix` 0.4.0 | Unmaintained notices | Macros, progress bar | Not a vulnerability. |

The full lock file (GUI app and MCP server included) has 28 advisories. The
20 not listed here are in crates the CLI does not compile.

## What this review does not prove

- **Third-party crates are not certified.** Nobody, human or AI, read 1.7
  million lines of dependency code for this review. The dependencies are
  pinned by checksum, come only from crates.io, are widely used, were searched
  for network and process use, and had their build-time code checked. A
  well-hidden backdoor in one of them could still be missed.
- **Most first-party code was searched, not read.** Code for commands the fork
  owner does not run (entity, skin, socpak, `.blend`, audio and texture
  export) got pattern searches only. Using those commands deserves a deeper
  look first, especially anything that writes many files from game data.
- **An AI review can be wrong.** It can miss logic bugs and subtle or
  obfuscated behaviour. Treat this as a careful first pass, not an audit.
- **The toolchain and base images are trusted as they are.** The Rust
  compiler, the C compiler and the container base images were not reviewed.
- **Advisories change.** The audit reflects the RustSec database on the review
  date.

These limits are the reason the build and run steps below matter as much as
the review itself.

## Building and running it safely

1. **Build from this branch at a pinned commit hash**, with
   `cargo build --release --locked --offline -p starbreaker`. Every dependency
   comes from `vendor/` in this branch; see `trusted-build/README.md` for what
   is in it and how to verify it against crates.io.
2. **Disable networking for the build step** (`RUN --network=none` in a
   Dockerfile). Third-party build scripts and proc macros run during the build;
   without a network they cannot fetch or send anything.
3. **Run it in the sandbox**: no network, read-only root filesystem, the game
   install mounted read-only, one writable output directory, all capabilities
   dropped, a non-root user. This is what turns findings 1 and 2, and any
   missed problem in a dependency, into "can write junk into its own output
   folder" at worst.
4. Optional: add a memory limit to the container.

## Recommendations

- Report finding 1 upstream. It is a small fix and worth having there.
- When moving to a newer upstream release, review the diff since this commit,
  regenerate `vendor/`, and re-run the audit. Upstream's `main` is several
  hundred commits ahead of this tag and has not been reviewed.
