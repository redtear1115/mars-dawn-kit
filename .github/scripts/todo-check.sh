#!/bin/sh

if [ "$#" -gt 0 ] && [ "$1" = "--" ]; then
    shift
fi
if [ "$#" -eq 0 ]; then
    set -- '*.swift' ':(exclude).build/**' ':(exclude)Tests/**/Goldens/**' ':(exclude,glob)**/Resources/**'
fi

matches=$(git grep --untracked -n -I -E 'TODO|FIXME' -- "$@") || {
    result=$?
    [ "$result" -ne 1 ] || exit 0
    exit "$result"
}

printf '%s\n' "$matches" | LC_ALL=C awk '
    match($0, /[.]swift:[0-9]+:/) {
        end = RSTART + RLENGTH
        location = substr($0, 1, end - 1)
        source = substr($0, end)
        remaining = source
        # Preserve the word boundaries at both ends of each cited form.
        gsub(/(TODO|FIXME)\(#[0-9]+\)/, "x)", remaining)
        if (remaining ~ /(^|[^[:alnum:]_])(TODO|FIXME)([^[:alnum:]_]|$)/) {
            print location " error: TODO/FIXME without an issue number; write TODO(#123). | " source
            failed = 1
        }
    }
    END { exit failed }
'
