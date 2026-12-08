#!/usr/bin/env bash
set -euo pipefail

toolchains_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
compiler=zig-x86_64-linux-0.16.0
archive="$compiler.tar.xz"
install_dir=$(mktemp -d "${RUNNER_TEMP:?}/zig-0.16.0.XXXXXXXX")
cd -- "$install_dir"

curl --fail --silent --show-error --location --retry 3 \
    --proto '=https' --proto-redir '=https' \
    --output "$archive" "https://ziglang.org/download/0.16.0/$archive"
sha256sum --check --strict "$toolchains_dir/zig-0.16.0.sha256"
tar --extract --xz --file "$archive" --no-same-owner
rm -- "$archive"
printf '%s\n' "$install_dir/$compiler" >> "${GITHUB_PATH:?}"
