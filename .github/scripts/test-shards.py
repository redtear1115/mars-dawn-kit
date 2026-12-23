#!/usr/bin/env python3
r"""Plan SwiftPM test shards and verify their run counts.

A unit is a flat swift-testing suite. Test IDs must look like Module.Suite/test().
XCTest, nested suites and file-level @Test functions are rejected because
verify-run counts suites and tests from swift-testing's summary line,
"Test run with N tests in M suites", and each filter is anchored on Module.Suite/.
Units matching --own-process run separately so PDFCorpus cannot raise the
process-wide peak measured by TableBudgetTests.

Weights guide balance only. Every listed unit runs, using the default weight
when no measurement is available. If shards drift apart by more than a couple
of minutes, refresh from CI log lines like "✔ Suite X passed after N seconds",
using the unit ID from the test list.

To verify that the shard union equals the full list with no overlap:
    swift test --skip-build --list-tests > all-tests.txt; python3 .github/scripts/test-shards.py check --list all-tests.txt --shards 3 --weights .github/test-shards/weights.txt --own-process '^MarsDawnExportTests\.PDFCorpus'

Run the planner's own tests with python3 .github/scripts/test-shards-test.py.
"""

import argparse
import re
import sys
from collections import Counter
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation
from pathlib import Path


ESCAPE_REGEX = re.compile(r"[\\^$.|?*+()\[\]{}]")
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
RUN_COUNTS = re.compile(r"\bTest run with (\d+) tests? in (\d+) suites? (?:passed|failed)\b")


@dataclass
class Shard:
    main: list[str] = field(default_factory=list)
    own: list[str] = field(default_factory=list)
    weight: Decimal = Decimal(0)


def warn(message):
    print(f"warning: {message}", file=sys.stderr)


def read_tests(path):
    counts = Counter()
    invalid = {}
    with path.open(encoding="utf-8") as lines:
        for number, raw in enumerate(lines, 1):
            line = raw.rstrip("\n")
            if not line.strip():
                continue
            parts = line.split("/")
            if re.search(r"\s", line) or not all(parts):
                kind = "not a test ID"
            elif len(parts) > 2:
                kind = "nested suite"
            elif len(parts) == 1:
                kind = "file-level @Test function"
            elif not parts[1].endswith(")"):
                kind = "XCTest"
            else:
                counts[parts[0]] += 1
                continue
            invalid.setdefault(kind, []).append((number, line))
    if invalid:
        message = [f"{path}: sharding supports only flat swift-testing suites shaped Module.Suite/test()."]
        for kind, heading in (
            ("XCTest", "XCTest tests (the name after the slash has no parameter list):"),
            ("nested suite", "nested suites (more than one slash):"),
            ("file-level @Test function", "file-level @Test functions (no suite, so no slash):"),
            ("not a test ID", "lines that are not test IDs:"),
        ):
            entries = invalid.get(kind)
            if not entries:
                continue
            message.append(heading)
            message.extend(f"  line {number}: {line!r}" for number, line in entries[:5])
            if len(entries) > 5:
                message.append(f"  ... and {len(entries) - 5} more")
        message.append("Move the tests into a flat swift-testing @Suite, or extend "
                       ".github/scripts/test-shards.py to support them.")
        raise ValueError("\n".join(message))
    return counts


def parse_weight(value, location):
    try:
        weight = Decimal(value)
    except InvalidOperation:
        raise ValueError(f"{location}: invalid weight {value!r}") from None
    if not weight.is_finite() or "_" in value:
        raise ValueError(f"{location}: invalid weight {value!r}")
    return weight


def read_weights(path):
    weights = {}
    if path is None:
        return weights
    with path.open(encoding="utf-8") as lines:
        for number, line in enumerate(lines, 1):
            fields = line.split()
            if not fields or fields[0].startswith("#"):
                continue
            location = f"{path}:{number}"
            if len(fields) != 2 or "/" in fields[0]:
                raise ValueError(f"{location}: expected <unit> <weight>, got {line.strip()!r}")
            unit, value = fields
            if unit in weights:
                raise ValueError(f"{location}: duplicate weight for {unit}")
            weights[unit] = parse_weight(value, location)
    return weights


def process_counts(units, counts):
    return len(units), sum(counts[unit] for unit in units)


def verify_plan(shards, counts, own_pattern):
    assigned = Counter(unit for shard in shards for unit in shard.main + shard.own)
    missing = sorted(counts.keys() - assigned.keys())
    extra = sorted(assigned.keys() - counts.keys())
    repeated = sorted(unit for unit, count in assigned.items() if count > 1)
    if missing or extra or repeated:
        raise ValueError(f"invalid unit assignment: missing={missing}, extra={extra}, repeated={repeated}")

    suites, tests = 0, 0
    for number, shard in enumerate(shards, 1):
        for units, own in ((shard.main, False), (shard.own, True)):
            for unit in units:
                if bool(own_pattern and own_pattern.search(unit)) != own:
                    raise ValueError(f"shard {number}: {unit} is in the wrong process")
            process_suites, process_tests = process_counts(units, counts)
            suites += process_suites
            tests += process_tests
        if not shard.main and not shard.own:
            warn(f"shard {number} has zero units")
    if (suites, tests) != (len(counts), sum(counts.values())):
        raise ValueError(f"invalid totals: planned {suites} suites and {tests} tests, "
                         f"expected {len(counts)} suites and {sum(counts.values())} tests")


def make_plan(args):
    if args.shards < 1:
        raise ValueError("--shards must be at least 1")
    if args.command == "plan" and not 1 <= args.shard <= args.shards:
        raise ValueError(f"--shard must be between 1 and {args.shards}, got {args.shard}")
    counts = read_tests(args.list)
    if not counts:
        # An empty list means the listing failed. Planning from it would hand every shard zero tests.
        raise ValueError(f"{args.list}: no tests listed")
    own_pattern = re.compile(args.own_process) if args.own_process is not None else None
    if own_pattern is not None and not any(own_pattern.search(unit) for unit in counts):
        raise ValueError(f"--own-process {args.own_process!r} matches no listed suite; "
                         "a renamed suite would silently run in a main process instead of its own")
    measured = read_weights(args.weights)
    for unit in sorted(measured.keys() - counts.keys()):
        warn(f"weight for {unit} matches no listed unit")
    default = parse_weight(args.default_weight, "--default-weight")
    weights = {unit: measured.get(unit, default) for unit in counts}

    shards = [Shard() for _ in range(args.shards)]
    for unit in sorted(weights, key=lambda unit: (weights[unit].copy_negate(), unit)):
        shard = min(shards, key=lambda shard: shard.weight)
        units = shard.own if own_pattern and own_pattern.search(unit) else shard.main
        units.append(unit)
        shard.weight += weights[unit]
    verify_plan(shards, counts, own_pattern)
    return shards, counts, weights


def summarize(shards, counts, weights, current):
    heading = f"Test shard {current} of {len(shards)}" if current else "Test shard plan"
    lines = [
        f"## {heading}",
        "",
        "| Shard | Main suites | Main tests | Own-process suites | Own-process tests | "
        "Total suites | Total tests | Planned weight | Current |",
        "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |",
    ]
    all_suites, all_tests = 0, 0
    for number, shard in enumerate(shards, 1):
        main_suites, main_tests = process_counts(shard.main, counts)
        own_suites, own_tests = process_counts(shard.own, counts)
        suites, tests = main_suites + own_suites, main_tests + own_tests
        all_suites += suites
        all_tests += tests
        marker = "← current" if number == current else ""
        lines.append(f"| {number} | {main_suites} | {main_tests} | {own_suites} | {own_tests} | "
                     f"{suites} | {tests} | {shard.weight:.2f} | {marker} |")
    lines.extend([
        "",
        f"all shards: {all_suites} suites, {all_tests} tests; "
        f"list: {len(counts)} suites, {sum(counts.values())} tests; union == list, no overlap: verified",
    ])
    if current:
        shard = shards[current - 1]
        main_suites, main_tests = process_counts(shard.main, counts)
        own_suites, own_tests = process_counts(shard.own, counts)
        heaviest = sorted(shard.main + shard.own,
                          key=lambda unit: (weights[unit].copy_negate(), unit))[:10]
        lines.extend(["", f"Current shard has {main_suites} main suites ({main_tests} tests) "
                      f"and {own_suites} own-process suites ({own_tests} tests)."])
        if heaviest:
            lines.extend(["", "Heaviest units", ""])
            lines.extend(f"- {unit} ({weights[unit]})" for unit in heaviest)
    return "\n".join(lines) + "\n"


def write_plan(out_dir, shard, counts, summary):
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, units in (("main", shard.main), ("own", shard.own)):
        patterns = [ESCAPE_REGEX.sub(lambda match: "\\" + match[0], unit) + "/"
                    for unit in sorted(units)]
        regex = "^(" + "|".join(patterns) + ")\n" if patterns else ""
        suites, tests = process_counts(units, counts)
        (out_dir / f"{name}.filter").write_text(regex, encoding="utf-8")
        (out_dir / f"{name}.expect").write_text(f"suites={suites}\ntests={tests}\n", encoding="utf-8")
    (out_dir / "plan.md").write_text(summary, encoding="utf-8")


def verify_run(args):
    expected = {}
    for line in args.expect_file.read_text(encoding="utf-8").splitlines():
        match = re.fullmatch(r"(suites|tests)=(\d+)", line)
        if not match or match[1] in expected:
            raise ValueError(f"{args.expect_file}: invalid expectation {line!r}")
        expected[match[1]] = int(match[2])
    if expected.keys() != {"suites", "tests"}:
        raise ValueError(f"{args.expect_file}: expected suites= and tests= counts")

    label = args.label if args.label is not None else str(args.log)
    tests, suites = expected["tests"], expected["suites"]
    try:
        log = args.log.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        log = ""
    if tests == 0 and not log:
        return

    matches = [match for line in log.splitlines()
               if (match := RUN_COUNTS.search(ANSI.sub("", line)))]
    expectation = f"{label}: expected {tests} tests in {suites} suites"
    if tests == 0:
        raise ValueError(f"{expectation}, but the log is nonempty")
    # SwiftPM may print one summary per test bundle (Swift 6.4 does) or one for the whole run
    # (Xcode 26 does). A suite belongs to one bundle, so the summaries add up to the run's total.
    if not matches:
        raise ValueError(f"{expectation}, but the log has no test run summary")
    observed = ", ".join(f"{match[1]} tests in {match[2]} suites" for match in matches)
    actual_tests = sum(int(match[1]) for match in matches)
    actual_suites = sum(int(match[2]) for match in matches)
    if (tests, suites) != (actual_tests, actual_suites):
        raise ValueError(
            f"{expectation}, got {actual_tests} tests in {actual_suites} suites ({observed})")
    print(f"{label}: ran {actual_tests} tests in {actual_suites} suites "
          f"({len(matches)} run summar{'y' if len(matches) == 1 else 'ies'}), as planned")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    plan = commands.add_parser("plan")
    check = commands.add_parser("check")
    for command in (plan, check):
        command.add_argument("--list", type=Path, required=True)
        command.add_argument("--shards", type=int, required=True)
        command.add_argument("--weights", type=Path)
        command.add_argument("--own-process")
        command.add_argument("--default-weight", default="1.0")
    plan.add_argument("--shard", type=int, required=True)
    plan.add_argument("--out-dir", type=Path, required=True)
    plan.add_argument("--summary-file", type=Path)
    verify = commands.add_parser("verify-run")
    verify.add_argument("--log", type=Path, required=True)
    verify.add_argument("--expect-file", type=Path, required=True)
    verify.add_argument("--label")

    args = parser.parse_args()
    try:
        if args.command == "verify-run":
            verify_run(args)
        else:
            shards, counts, weights = make_plan(args)
            current = args.shard if args.command == "plan" else None
            summary = summarize(shards, counts, weights, current)
            if current is not None:
                write_plan(args.out_dir, shards[current - 1], counts, summary)
                if args.summary_file is not None:
                    with args.summary_file.open("a", encoding="utf-8") as step_summary:
                        step_summary.write(summary)
            print(summary, end="")
    except (ValueError, OSError, ArithmeticError, re.error) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
