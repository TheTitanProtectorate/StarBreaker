#!/usr/bin/env bash
# Regenerate or verify vendor/ for the trusted, offline CLI build.
#
#   trusted-build/vendor.sh generate   # rewrite vendor/ from crates.io (needs network)
#   trusted-build/vendor.sh verify     # rebuild it in a temp dir and compare with vendor/
#
# vendor/ holds one directory per package in Cargo.lock, in two kinds:
#
#   real   every crate the `starbreaker` CLI compiles on Linux (normal and
#          build dependencies). Byte-identical to the crates.io release whose
#          SHA-256 is recorded in Cargo.lock; cargo checks that hash on download.
#   stub   every other package in Cargo.lock (GUI app, MCP server,
#          dev-dependencies, other platforms). Cargo has to read their
#          manifests to resolve the locked workspace but never compiles them
#          for this build. A stub keeps the crate's own Cargo.toml and swaps
#          all source for an empty lib (plus an empty build script when the
#          manifest declares one), so a build that unexpectedly needs a stub
#          fails loudly instead of using unreviewed code.
#
# trusted-build/real-crates.txt lists the real crates with their checksums.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE="starbreaker"
TARGETS=(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu)

# Value of `key = "..."` inside one TOML table of a crates.io-normalised manifest.
toml_value() { # <file> <table> <key>
    awk -v table="[$2]" -v key="$3" '
        /^\[/ { in_table = ($0 == table) }
        in_table && $1 == key && $2 == "=" {
            v = $0; sub(/^[^=]*=[ \t]*/, "", v); gsub(/"/, "", v); print v; exit
        }' "$1"
}

# "<kind> <name>" for each [[bin]], [[example]], [[test]] or [[bench]] table
# that names a target without giving its path.
implicit_targets() { # <file>
    awk '
        function flush() { if (kind != "" && name != "" && !has_path) print kind, name }
        /^\[/ {
            flush(); kind = ""; name = ""; has_path = 0
            if ($0 ~ /^\[\[(bin|example|test|bench)\]\]$/) { kind = $0; gsub(/[\[\]]/, "", kind) }
            next
        }
        kind != "" && $1 == "name" && $2 == "=" { name = $3; gsub(/"/, "", name) }
        kind != "" && $1 == "path" && $2 == "=" { has_path = 1 }
        END { flush() }' "$1"
}

build_tree() { # <output vendor dir> <output real-crates list>
    local out="$1" list="$2" work full keep name
    work="$(mktemp -d)"
    full="$work/full"
    keep="$work/keep.txt"

    # Run cargo from outside the repository so .cargo/config.toml (which points
    # cargo at vendor/) does not apply: these two commands must see crates.io.
    (
        cd "$work"
        cargo vendor --quiet --manifest-path "$ROOT/Cargo.toml" --locked --versioned-dirs "$full" >/dev/null
        for target in "${TARGETS[@]}"; do
            cargo tree --manifest-path "$ROOT/Cargo.toml" --locked -p "$PACKAGE" \
                -e normal,build --target "$target" --prefix none
        done | awk '$3 !~ /^\(\// { sub(/^v/, "", $2); print $1 "-" $2 }' | sort -u >"$keep"
    )

    rm -rf "$out"
    mkdir -p "$out"
    : >"$list"
    for dir in "$full"/*/; do
        name="$(basename "$dir")"
        if grep -qxF "$name" "$keep"; then
            cp -R "$dir" "$out/$name"
            printf '%s %s\n' "$name" \
                "$(sed -n 's/.*"package":"\([0-9a-f]*\)".*/\1/p' "$dir/.cargo-checksum.json")" >>"$list"
        else
            write_stub "$dir" "$out/$name"
        fi
    done

    # Every crate the CLI needs must have been vendored as a real crate.
    local missing
    missing="$(comm -23 "$keep" <(cut -d' ' -f1 "$list" | sort))"
    if [ -n "$missing" ]; then
        echo "error: crates needed by $PACKAGE but not vendored:" >&2
        echo "$missing" >&2
        exit 1
    fi
    rm -rf "$work"
}

write_stub() { # <source crate dir> <stub dir>
    local src="$1" dst="$2" lib build package kind name target
    mkdir -p "$dst"
    cp "$src/Cargo.toml" "$dst/Cargo.toml"

    lib="$(toml_value "$src/Cargo.toml" lib path)"
    lib="${lib:-src/lib.rs}"
    mkdir -p "$dst/$(dirname "$lib")"
    : >"$dst/$lib"

    build="$(toml_value "$src/Cargo.toml" package build)"
    if [ -z "$build" ] && [ -f "$src/build.rs" ]; then
        build="build.rs"
    fi
    if [ -n "$build" ] && [ "$build" != "false" ]; then
        mkdir -p "$dst/$(dirname "$build")"
        echo 'fn main() {}' >"$dst/$build"
    fi

    # Cargo refuses a manifest whose [[bin]]/[[example]]/[[test]]/[[bench]]
    # has no `path` unless the file exists at the default location.
    implicit_targets "$src/Cargo.toml" | while read -r kind name; do
        case "$kind" in
        bin) target="src/bin/$name.rs" ;;
        example) target="examples/$name.rs" ;;
        test) target="tests/$name.rs" ;;
        bench) target="benches/$name.rs" ;;
        esac
        mkdir -p "$dst/$(dirname "$target")"
        : >"$dst/$target"
    done

    package="$(sed -n 's/.*"package":"\([0-9a-f]*\)".*/\1/p' "$src/.cargo-checksum.json")"
    printf '{"files":{},"package":"%s"}' "$package" >"$dst/.cargo-checksum.json"
}

case "${1:-}" in
generate)
    build_tree "$ROOT/vendor" "$ROOT/trusted-build/real-crates.txt"
    echo "vendor/ rewritten: $(wc -l <"$ROOT/trusted-build/real-crates.txt") real crates," \
        "$(($(find "$ROOT/vendor" -mindepth 1 -maxdepth 1 -type d | wc -l) - $(wc -l <"$ROOT/trusted-build/real-crates.txt"))) stubs"
    ;;
verify)
    tmp="$(mktemp -d)"
    build_tree "$tmp/vendor" "$tmp/real-crates.txt"
    diff -r "$ROOT/vendor" "$tmp/vendor"
    diff "$ROOT/trusted-build/real-crates.txt" "$tmp/real-crates.txt"
    rm -rf "$tmp"
    echo "vendor/ matches crates.io for every real crate, and every stub is as generated"
    ;;
*)
    echo "usage: $0 generate|verify" >&2
    exit 2
    ;;
esac
