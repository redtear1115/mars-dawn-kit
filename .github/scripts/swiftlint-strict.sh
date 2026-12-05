#!/bin/sh

baseline=.swiftlint.baseline.json
if [ "$#" -gt 0 ] && [ "$1" != "--" ]; then
    baseline=$1
    shift
fi

exec swiftlint lint --strict --baseline "$baseline" --config .swiftlint.yml --config .swiftlint-strict.yml "$@"
