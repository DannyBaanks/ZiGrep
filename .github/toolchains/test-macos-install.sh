#!/usr/bin/env bash
# Run the real installer with a local stand-in for the GitHub download.
set -euo pipefail
export ARCHIVE="$PWD/$1"
export HOME="$RUNNER_TEMP/zigrep home"
mkdir -p "$HOME/mock" "$HOME/tree 高速/vendor"
cat > "$HOME/mock/curl" <<'MOCK'
#!/usr/bin/env bash
set -eu
test "$2" = "https://github.com/DannyBaanks/ZiGrep/releases/latest/download/${ARCHIVE##*/}"
test "$3" = -o
cp "$ARCHIVE" "$4"
MOCK
chmod +x "$HOME/mock/curl"
export PATH="$HOME/mock:$HOME/.local/bin:$PATH"
bash install.sh
bin="$HOME/.local/bin/zigrep"
cmp zig-out/bin/zigrep "$bin"
codesign --verify --strict "$bin"
test "$("$bin" --version)" = "$("$HOME/.local/bin/zgrep" --version)"
if [[ "$GITHUB_REF_TYPE" == tag ]]; then
    test "$("$bin" --version)" = "zgrep ${GITHUB_REF_NAME#v}"
fi
cd "$HOME/tree 高速"
printf 'Σ σ ς\n' > 'hello world.zig'
printf 'Σ\n' > vendor/skip.zig
printf 'Σ\n' > ignored.zig
printf 'ignored.zig\n' > .gitignore
test "$("$bin" -Fil -g '*.zig' -g '!vendor/' 'σ' .)" = 'hello world.zig'
test "$("$bin" --force-swarm -Fil -g '*.zig' -g '!vendor/' 'σ' .)" = 'hello world.zig'
test "$("$bin" -Fio 'σ' 'hello world.zig')" = "$(printf 'Σ\nσ\nς')"
