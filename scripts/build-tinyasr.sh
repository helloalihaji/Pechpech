#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT_DIR="${SCRIPT_DIR:h}"
TINYASR_DIR="$ROOT_DIR/build/tinyasr"
SRC_DIR="$TINYASR_DIR/src-repo"
LIB_OUT="$TINYASR_DIR/libtinyasr.a"
INC_OUT="$TINYASR_DIR/include"
PATCH_MARKER="$TINYASR_DIR/.patches-v2"
REPO_URL="https://github.com/dkaraush/tinyasr.git"

FORCE=false
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=true ;;
        -h|--help)
            echo "Usage: ./scripts/build-tinyasr.sh [--force]"
            exit 0
            ;;
    esac
done

if [[ "$FORCE" == false && -f "$LIB_OUT" && -f "$INC_OUT/tinyasr.h" && -f "$PATCH_MARKER" ]]; then
    echo "✓ TinyASR static library already built (patched): $LIB_OUT"
    exit 0
fi

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:$PATH"
if ! command -v cargo >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
        echo "Installing Rust toolchain via Homebrew..."
        brew install rust
    else
        echo "Error: cargo not found. Install Rust via Homebrew (brew install rust) or https://rustup.rs" >&2
        exit 1
    fi
fi

mkdir -p "$TINYASR_DIR" "$INC_OUT"

if [[ "$FORCE" == true ]]; then
    rm -rf "$SRC_DIR"
fi

if [[ ! -f "$SRC_DIR/Cargo.toml" || ! -d "$SRC_DIR/src" ]]; then
    echo "Fetching tinyasr Rust sources (sparse checkout, code only)..."
    rm -rf "$SRC_DIR"
    git clone --depth 1 --filter=blob:none --sparse "$REPO_URL" "$SRC_DIR"
    git -C "$SRC_DIR" sparse-checkout set src include
fi

echo "Applying PersianFlow community patches (#30 live first-word fix, #43 single-token context, Persian ZWNJ context)..."
/usr/bin/python3 - "$SRC_DIR" <<'PY'
import pathlib, sys

root = pathlib.Path(sys.argv[1])

# 1. Fix dkaraush/tinyasr#30: Live session drops first word of a new sentence after commit
session_path = root / "src" / "session.rs"
session_src = session_path.read_text(encoding="utf-8")
old_30 = "let mut open: Vec<W> = all.into_iter().filter(|w| w.t >= o0).collect();"
new_30 = (
    "let mut open: Vec<W> = all\n"
    "            .into_iter()\n"
    "            .filter(|w| w.t >= o0 || (w.t >= o0 - 0.25 && !self.last_frozen.iter().any(|(_, f)| *f == norm(&w.w))))\n"
    "            .collect();"
)
if new_30 not in session_src:
    assert old_30 in session_src, "Expected #30 target line in src/session.rs"
    session_src = session_src.replace(old_30, new_30, 1)
    session_path.write_text(session_src, encoding="utf-8")

# 2. Fix dkaraush/tinyasr#43 (PR #66) + Persian ZWNJ (U+200C) + Custom Dictionary & Acronym biasing
ctx_path = root / "src" / "context.rs"
ctx_src = ctx_path.read_text(encoding="utf-8")

old_43 = "if ids.len() >= 2 && ids.len() <= 12 && !seqs.contains(&ids) {"
new_43 = "if !ids.is_empty() && ids.len() <= 12 && !seqs.contains(&ids) {"
if new_43 not in ctx_src:
    assert old_43 in ctx_src, "Expected #43 target line in src/context.rs"
    ctx_src = ctx_src.replace(old_43, new_43, 1)

old_min_len = "if char_len < 3 || char_len > 32 || !is_pronounceable(cleaned) {"
new_min_len = "let min_len = if is_title { 2 } else { 3 };\n            if char_len < min_len || char_len > 32 || !is_pronounceable(cleaned) {"
if new_min_len not in ctx_src:
    assert old_min_len in ctx_src, "Expected char_len target line in src/context.rs"
    ctx_src = ctx_src.replace(old_min_len, new_min_len, 1)

old_keep = """            let keep = if n_pieces <= 1 {
                is_title && (is_camel || is_acronym) && char_len >= 3
            } else {
                n_pieces <= 8
            };"""
new_keep = """            let keep = if n_pieces <= 1 {
                is_title || (src_weight >= 1.2 && is_acronym && char_len >= 3)
            } else {
                n_pieces <= 8
            };"""
if new_keep not in ctx_src:
    assert old_keep in ctx_src, "Expected keep target block in src/context.rs"
    ctx_src = ctx_src.replace(old_keep, new_keep, 1)

old_zwnj_orig = "else if !matches!(c, '-' | '\\'' | '’') {"
old_zwnj_v1 = "else if !matches!(c, '-' | '\\'' | '’' | '\\u{200C}') {"
new_zwnj = "else if !matches!(c, '-' | '\\'' | '’' | '\\u{200C}' | '.' | '+') {"
if new_zwnj not in ctx_src:
    if old_zwnj_v1 in ctx_src:
        ctx_src = ctx_src.replace(old_zwnj_v1, new_zwnj, 1)
    else:
        assert old_zwnj_orig in ctx_src, "Expected is_pronounceable target line in src/context.rs"
        ctx_src = ctx_src.replace(old_zwnj_orig, new_zwnj, 1)

ctx_path.write_text(ctx_src, encoding="utf-8")
PY

echo "Building patched libtinyasr.a (release, c-api)..."
(
    cd "$SRC_DIR"
    cargo build --release --features c-api
)

cp "$SRC_DIR/target/release/libtinyasr.a" "$LIB_OUT"
cp "$SRC_DIR/include/tinyasr.h" "$INC_OUT/tinyasr.h"
if [[ -f "$SRC_DIR/include/tinylid.h" ]]; then
    cp "$SRC_DIR/include/tinylid.h" "$INC_OUT/tinylid.h"
fi
touch "$PATCH_MARKER"

echo "✓ Built patched TinyASR: $LIB_OUT ($(du -h "$LIB_OUT" | awk '{print $1}'))"
