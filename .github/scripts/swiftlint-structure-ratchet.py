#!/usr/bin/env python3
# AGENTS.md forbids lengthening files or functions already over their limits.
# Counting violations across the repo would miss growth within a single file.

import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import urlopen


RULES = (
    "file_length",
    "type_body_length",
    "function_body_length",
    "cyclomatic_complexity",
    "nesting",
)
METRIC = re.compile(r"currently (?:contains|spans|complexity is|nested) (\d+)")
BASELINE = ".swiftlint.baseline.json"


def relative_path(path, root):
    while path.startswith("./"):
        path = path[2:]
    return path.removeprefix(root + "/")


def read_metrics(entries, root):
    metrics = defaultdict(list)
    if not isinstance(entries, list):
        raise ValueError("Expected a JSON array of SwiftLint violations.")
    for entry in entries:
        if "violation" in entry:
            violation = entry["violation"]
            rule = violation["ruleIdentifier"]
            if rule not in RULES:
                continue
            file = violation["location"]["file"]
        else:
            violation = entry
            rule = violation["rule_id"]
            if rule not in RULES:
                continue
            file = violation["file"]

        path = relative_path(file, root)
        reason = violation["reason"]
        match = METRIC.search(reason)
        if match is None:
            raise ValueError(f"{path} ({rule}): cannot parse metric from {reason!r}")
        metrics[rule, path].append(int(match[1]))

    return {key: sorted(values, reverse=True) for key, values in metrics.items()}


def snapshot_errors(snapshot, current):
    for rule, path in sorted(snapshot.keys() | current.keys()):
        expected = snapshot.get((rule, path), [])
        actual = current.get((rule, path), [])
        if actual != expected:
            yield (
                f"{path} ({rule}): baseline metrics {expected}, current metrics {actual}. "
                "A shrink is allowed once the baseline entry matches."
            )


def increase_errors(base, current, renames):
    for (rule, path), actual in sorted(current.items()):
        old_path = renames.get(path, path)
        expected = base.get((rule, old_path), [])
        if len(actual) > len(expected) or any(
            new > old for new, old in zip(actual, expected)
        ):
            yield f"{path} ({rule}): base metrics {expected}, current metrics {actual}."


def rename_map(status):
    renames = {}
    for line in status.split("\n"):
        if line.startswith("R"):
            old, new = line.split("\t")[-2:]
            renames[new] = old
    return renames


def current_metrics(root):
    command = ["swiftlint", "lint"]
    for rule in RULES:
        command.extend(("--only-rule", rule))
    command.extend(("--reporter", "json"))
    result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, text=True)
    entries = json.loads(result.stdout)
    if result.returncode and not entries:
        raise ValueError(f"SwiftLint exited with status {result.returncode} without violations.")
    return read_metrics(entries, root)


def download_base(repository, ref):
    url = f"https://raw.githubusercontent.com/{repository}/{quote(ref)}/{BASELINE}"
    try:
        with urlopen(url, timeout=30) as response:
            if response.status != 200:
                raise ValueError(f"Base baseline download returned HTTP {response.status}.")
            return json.load(response)
    except HTTPError as error:
        if error.code != 404:
            raise ValueError(f"Base baseline download returned HTTP {error.code}.") from error
        print("Base branch has no SwiftLint baseline yet.")
        return None


def check():
    root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
    with (Path(root) / BASELINE).open(encoding="utf-8") as baseline:
        snapshot = read_metrics(json.load(baseline), root)
    current = current_metrics(root)
    errors = list(snapshot_errors(snapshot, current))
    for error in errors:
        print(error, file=sys.stderr)

    ref = os.environ.get("BASE_REF")
    if ref:
        base = download_base(os.environ["REPOSITORY"], ref)
        if base is not None:
            sha = os.environ["BASE_SHA"]
            subprocess.run(["git", "fetch", "--depth=1", "origin", sha], cwd=root, check=True)
            status = subprocess.check_output(
                ["git", "diff", "--name-status", "--find-renames", sha, "HEAD"],
                cwd=root,
                text=True,
            )
            increases = list(increase_errors(read_metrics(base, root), current, rename_map(status)))
            for error in increases:
                print(error, file=sys.stderr)
            errors.extend(increases)
    return int(bool(errors))


def self_test():
    rule = "file_length"
    path = "Sources/File.swift"
    key = (rule, path)
    renamed = (rule, "Sources/Renamed.swift")
    renames = rename_map(f"R100\t{path}\t{renamed[1]}\n")
    assert not list(increase_errors({key: [905]}, {key: [904]}, {}))
    assert list(increase_errors({key: [904]}, {key: [905]}, {}))
    assert not list(increase_errors({key: [905]}, {}, {}))
    assert list(increase_errors({}, {key: [905]}, {}))
    assert not list(increase_errors({key: [905]}, {renamed: [905]}, renames))
    assert list(increase_errors({key: [905]}, {renamed: [906]}, renames))
    assert list(increase_errors({key: [100, 40]}, {key: [90, 50]}, {}))
    assert not list(increase_errors({key: [100, 40]}, {key: [90]}, {}))
    assert path in "\n".join(snapshot_errors({key: [905]}, {key: [904]}))

    root = "/repo"
    reason = "File should contain 600 lines or less: currently contains 905"
    reporter = {"rule_id": rule, "file": f"{root}/{path}", "reason": reason}
    baseline = {"violation": {
        "ruleIdentifier": rule, "location": {"file": f"./{path}"}, "reason": reason,
    }}
    assert read_metrics([reporter], root) == read_metrics([baseline], root) == {key: [905]}
    try:
        read_metrics([dict(reporter, reason="unparsable reason")], root)
    except ValueError as error:
        assert "unparsable reason" in str(error)
    else:
        raise AssertionError("An unparsable reason must fail.")
    print("self-test ok")


def main():
    parser = argparse.ArgumentParser(description="Check SwiftLint structural metrics.")
    parser.add_argument("--self-test", action="store_true")
    if parser.parse_args().self_test:
        self_test()
        return 0
    try:
        return check()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
