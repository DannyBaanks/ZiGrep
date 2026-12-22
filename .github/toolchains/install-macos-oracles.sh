#!/usr/bin/env bash
# Keep the oracle independent of the runner's BSD grep and Homebrew bottles.
set -euo pipefail
case "$(uname -m)" in
    arm64)
        arch=aarch64
        rg_sha=378e973289176ca0c6054054ee7f631a065874a352bf43f0fa60ef079b6ba715 ;;
    x86_64)
        arch=x86_64
        rg_sha=64811cb24e77cac3057d6c40b63ac9becf9082eedd54ca411b475b755d334882 ;;
    *) exit 1 ;;
esac
work=$(mktemp -d "${RUNNER_TEMP:?}/zigrep-tools.XXXXXXXX")
cd "$work"
mkdir bin
download() {
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 90 "$1" -o "$2"
    printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -
}

rg="ripgrep-15.1.0-$arch-apple-darwin"
download "https://github.com/BurntSushi/ripgrep/releases/download/15.1.0/$rg.tar.gz" "$rg.tar.gz" "$rg_sha"
tar -xzf "$rg.tar.gz" "$rg/rg"
cp "$rg/rg" bin/rg

# Use a preinstalled GNU grep when present. Otherwise build only GNU grep,
# without optional PCRE2 support (the oracle uses BRE, ERE and fixed strings).
if command -v ggrep >/dev/null && ggrep --version | grep -Fq 'GNU grep'; then
    ln -s "$(command -v ggrep)" bin/grep
else
    grep_sha=2649b27c0e90e632eadcd757be06c6e9a4f48d941de51e7c0f83ff76408a07b9
    download https://ftp.gnu.org/gnu/grep/grep-3.12.tar.xz grep.tar.xz "$grep_sha" ||
        download https://mirrors.kernel.org/gnu/grep/grep-3.12.tar.xz grep.tar.xz "$grep_sha"
    tar -xf grep.tar.xz
    (
        cd grep-3.12
        ./configure --quiet --disable-nls --disable-perl-regexp
        make -s -j3
        cp src/grep "$work/bin/grep"
    )
fi
"$work/bin/grep" --version
"$work/bin/rg" --version
echo "$work/bin" >> "$GITHUB_PATH"
