#!/bin/bash
# Parity oracle for the `yeet` CLI: runs each line of a cases file through one binary and records its output.
#
# Usage: cli-oracle.sh LABEL BINARY CASES_FILE OUT_DIR
#
# Every case runs in order against one fresh config directory (YEET_CONFIG_DIR), from one fixed workspace, so
# stateful cases (`theme set`, then `theme get`) see the same history for both binaries. Each case writes
# OUT_DIR/LABEL/NNN.txt with stdout, stderr and the exit status. Diff two labels with `diff -ru OUT_DIR/rust OUT_DIR/swift`.
set -u

label=$1
binary=$2
cases=$3
out=$4

root="${YEET_PARITY_ROOT:-${TMPDIR:-/tmp}/yeet-parity}"
config="$root/config"
workspace="$root/workspace"

rm -rf "$root/$label"
mkdir -p "$out/$label" "$workspace"
rm -rf "$config"
mkdir -p "$config"

index=0
while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] && continue
    index=$((index + 1))
    file=$(printf '%s/%s/%03d.txt' "$out" "$label" "$index")
    {
        echo "\$ yeet $line"
        (cd "$workspace" && YEET_CONFIG_DIR="$config" "$binary" $line 2>&1)
        echo "[exit $?]"
    } > "$file"
done < "$cases"
