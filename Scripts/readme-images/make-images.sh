#!/bin/bash
set -euo pipefail

usage() {
    echo "Usage: $0 [--out DIR] [--check]" >&2
    exit 64
}

out=
check=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || usage
            out=$2
            shift 2
            ;;
        --check)
            check=true
            shift
            ;;
        *) usage ;;
    esac
done

caller_dir=$PWD
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
reference="$root/docs/images"
out=${out:-$reference}
[[ "$out" == /* ]] || out="$caller_dir/$out"
marsdawn=${MARSDAWN-marsdawn}
if [[ "$marsdawn" == */* && "$marsdawn" != /* ]]; then
    marsdawn="$caller_dir/$marsdawn"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'macOS %s\n' "$(sw_vers -productVersion)"
"$marsdawn" --version
swift_version=$(swiftc --version)
printf '%s\n' "$swift_version" | head -1
swiftc -O -module-cache-path "$tmp/modules" Scripts/readme-images/compose.swift -o "$tmp/compose"
language=$("$tmp/compose" language)
printf 'First preferred language: %s\n' "$language"

export_sample() (
    restore_language() {
        if [[ "$had_language" == true ]]; then
            "$tmp/compose" restore-language "$tmp/language.plist"
        else
            defaults delete marsdawn AppleLanguages || return
            if [[ "$had_domain" == false ]]; then
                "$tmp/compose" remove-empty-domain
            fi
        fi
    }

    case "$language" in
        en|en-*|en_*) ;;
        *)
            had_domain=false
            had_language=false
            if defaults read marsdawn >/dev/null 2>&1 ||
                [[ -e "$HOME/Library/Preferences/marsdawn.plist" ]]; then
                had_domain=true
            fi
            if defaults read marsdawn AppleLanguages >/dev/null 2>&1; then
                "$tmp/compose" save-language "$tmp/language.plist" || exit
                had_language=true
            fi
            trap 'status=$?; restore_language || status=1; exit "$status"' EXIT
            defaults write marsdawn AppleLanguages -array en-US || exit
            ;;
    esac

    "$marsdawn" export examples/sample.md --format png --width 600 --theme dawn \
        --appearance light --json -o "$tmp/sample-rendered.png" \
        >"$tmp/export.stdout" 2>"$tmp/export.stderr"
)

if ! export_sample ||
    ! "$tmp/compose" check-export examples/sample.md "$tmp/export.stdout" "$tmp/sample-rendered.png"; then
    for stream in stdout stderr; do
        printf 'marsdawn %s:\n' "$stream" >&2
        if [[ -f "$tmp/export.$stream" ]]; then
            cat "$tmp/export.$stream" >&2
        fi
    done
    exit 1
fi

"$tmp/compose" render examples/sample.md "$tmp"
files=(readme-comparison.png sample-rendered.png social-preview.png)

if [[ "$check" == true ]]; then
    status=0
    for file in "${files[@]}"; do
        "$tmp/compose" compare "$reference/$file" "$tmp/$file" || status=1
    done
    exit "$status"
fi

for file in "${files[@]}"; do
    "$tmp/compose" report "$tmp/$file" "$out/$file"
done >"$tmp/report"

mkdir -p "$out" "$tmp/previous"
for file in "${files[@]}"; do
    if [[ -L "$out/$file" || -f "$out/$file" ]]; then
        cp -pP "$out/$file" "$tmp/previous/$file"
    elif [[ -e "$out/$file" ]]; then
        printf 'Cannot replace %s with a PNG\n' "$out/$file" >&2
        exit 1
    fi
done

published=()
finish_publication() {
    local status=$? file
    for file in ${published[@]+"${published[@]}"}; do
        if [[ -e "$tmp/previous/$file" || -L "$tmp/previous/$file" ]]; then
            mv -fh "$tmp/previous/$file" "$out/$file" || status=1
        else
            rm -f "$out/$file" || status=1
        fi
    done
    rm -rf "$tmp"
    exit "$status"
}
trap finish_publication EXIT
for file in "${files[@]}"; do
    published+=("$file")
    mv -fh "$tmp/$file" "$out/$file"
done
published=()
cat "$tmp/report"
