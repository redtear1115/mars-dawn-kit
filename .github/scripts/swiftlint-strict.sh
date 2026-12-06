#!/bin/sh

if [ "$#" -gt 0 ] && [ "$1" = "--" ]; then
    shift
fi

result=0
swiftlint lint --strict --baseline .swiftlint.baseline.json \
    --only-rule force_try --only-rule force_cast --only-rule force_unwrapping -- "$@" || result=$?
.github/scripts/todo-check.sh -- "$@" || result=$?
exit "$result"
