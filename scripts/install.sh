#!/bin/sh
# Install Fola (fola, folac, folagem, and the runtimes folac compiles
# programs onto) into a prefix, or remove an installation.
#
#   scripts/install.sh                      # build if needed, install to ~/.local
#   scripts/install.sh --prefix /usr/local  # system-wide (may need sudo)
#   scripts/install.sh --from DIR           # install a prebuilt tree (a zig-out
#                                           # or an unpacked release archive)
#   scripts/install.sh --uninstall [--prefix DIR]
#
# The layout matches `zig build`'s, which is what folac expects:
#
#   PREFIX/bin/{fola,folac,folagem,fola-wasi.wasm,fola-web.wasm}
#   PREFIX/lib/fola/runtime/TRIPLE/fola-runtime[-debug]
#   PREFIX/include/fola_ext.h
#
# Environment: FOLA_PREFIX (default prefix), ZIG (the zig to build with),
# FOLA_RUNTIME_TARGETS (passed to -Druntime-targets when building; default
# native).
set -eu

prefix=${FOLA_PREFIX:-"$HOME/.local"}
from=
build=auto
uninstall=0

usage() {
    sed -n '2,/^set -eu/p' "$0" | sed -e '/^set -eu/d' -e 's/^# \{0,1\}//'
}

die() {
    echo "install.sh: $*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case $1 in
        --prefix) [ $# -ge 2 ] || die "--prefix needs a directory"; prefix=$2; shift ;;
        --prefix=*) prefix=${1#--prefix=} ;;
        --from) [ $# -ge 2 ] || die "--from needs a directory"; from=$2; build=no; shift ;;
        --from=*) from=${1#--from=}; build=no ;;
        --build) build=yes ;;
        --no-build) build=no ;;
        --uninstall) uninstall=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option '$1' (see --help)" ;;
    esac
    shift
done

manifest="$prefix/lib/fola/install-manifest"

if [ "$uninstall" = 1 ]; then
    [ -f "$manifest" ] || die "no Fola installation in $prefix (missing $manifest)"
    while IFS= read -r path; do
        rm -f "$prefix/$path"
    done < "$manifest"
    rm -f "$manifest"
    # Remove the directories the install created, if now empty.
    find "$prefix/lib/fola" -depth -type d -empty -exec rmdir {} \; 2>/dev/null || true
    echo "Removed Fola from $prefix"
    exit 0
fi

repo=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "$from" ]; then
    [ -f "$repo/build.zig" ] || die "not in a Fola checkout; pass --from DIR"
    from="$repo/zig-out"
    if [ "$build" = yes ] || { [ "$build" = auto ] && { [ ! -x "$from/bin/folac" ] || [ ! -d "$from/lib/fola/runtime" ]; }; }; then
        zig=${ZIG:-zig}
        command -v "$zig" >/dev/null 2>&1 || die "zig not found (set \$ZIG, or pass --from a prebuilt tree)"
        echo "Building Fola (ReleaseFast) and its runtimes..."
        (cd "$repo" && "$zig" build -Doptimize=ReleaseFast && "$zig" build runtimes -Druntime-targets="${FOLA_RUNTIME_TARGETS:-native}")
    fi
fi
[ -d "$from/bin" ] || die "'$from' has no bin directory"
[ -x "$from/bin/folac" ] || die "'$from' has no folac"

: > "${tmp_manifest:=$(mktemp)}"
trap 'rm -f "$tmp_manifest"' EXIT

# copy FILE DEST_RELATIVE MODE
copy() {
    mkdir -p "$(dirname "$prefix/$2")"
    # Replace rather than overwrite, so a running copy isn't disturbed.
    rm -f "$prefix/$2"
    cp "$1" "$prefix/$2"
    chmod "$3" "$prefix/$2"
    echo "$2" >> "$tmp_manifest"
}

for name in fola folac folagem; do
    [ -f "$from/bin/$name" ] && copy "$from/bin/$name" "bin/$name" 755
done
for name in fola-wasi.wasm fola-web.wasm fola_ext.zig; do
    [ -f "$from/bin/$name" ] && copy "$from/bin/$name" "bin/$name" 644
done
[ -f "$from/include/fola_ext.h" ] && copy "$from/include/fola_ext.h" "include/fola_ext.h" 644

runtimes=0
if [ -d "$from/lib/fola/runtime" ]; then
    for file in "$from"/lib/fola/runtime/*/fola-runtime*; do
        [ -f "$file" ] || continue
        triple=$(basename "$(dirname "$file")")
        copy "$file" "lib/fola/runtime/$triple/$(basename "$file")" 755
        runtimes=$((runtimes + 1))
    done
fi

mkdir -p "$(dirname "$manifest")"
# Keep entries of an earlier installation that this one didn't replace.
if [ -f "$manifest" ]; then
    cat "$manifest" >> "$tmp_manifest"
fi
sort -u "$tmp_manifest" > "$manifest"

echo "Installed Fola into $prefix ($runtimes native runtimes)."
case ":${PATH:-}:" in
    *":$prefix/bin:"*) ;;
    *) echo "Add $prefix/bin to your PATH, e.g.: export PATH=\"$prefix/bin:\$PATH\"" ;;
esac
if [ "$runtimes" = 0 ]; then
    echo "warning: no native runtimes were installed; folac can only build WebAssembly." >&2
fi
