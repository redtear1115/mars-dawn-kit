#!/usr/bin/env python3
"""Tests for test-shards.py and for the debug matrix in ci.yml.

Run from the repository root: python3 .github/scripts/test-shards-test.py
The lint workflow runs them on ubuntu. They use stdlib only and synthetic test lists, so
they need no Swift toolchain.
"""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest


SCRIPT = Path(__file__).resolve().parent / "test-shards.py"
CI = SCRIPT.parent.parent / "workflows" / "ci.yml"
PDF_PATTERN = r"^MarsDawnExportTests\.PDFCorpus"
SCALAR_TEST = "MarsDawnKitTests.ScalarRendererTests/rendersAscii()"
PDF_TEST = "MarsDawnExportTests.PDFCorpus/goldenText()"
XCTEST = "MarsDawnThemesTests.ZZXCProbeTests/testOne"
NESTED = "MarsDawnThemesTests.ZZOuterTests/ZZInnerTests/inner()"
FILE_LEVEL = "MarsDawnThemesTests.zzFreeFunction()"
XCTEST_HEADING = "XCTest tests (the name after the slash has no parameter list):"
NESTED_HEADING = "nested suites (more than one slash):"
FILE_LEVEL_HEADING = "file-level @Test functions (no suite, so no slash):"
NON_ID_HEADING = "lines that are not test IDs:"


class PlannerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.list_file = self.root / "tests.txt"

    def run_planner(self, command, *args, shards=1):
        return subprocess.run(
            [sys.executable, str(SCRIPT), command, "--list", str(self.list_file),
             "--shards", str(shards), *args],
            capture_output=True, text=True,
        )

    def test_plan_output_is_stable(self):
        listing = """MarsDawnKitTests.ScalarRendererTests/rendersAscii()
MarsDawnKitTests.ScalarRendererTests/eachScalar(_:)
MarsDawnKitTests.MarkdownRendererTests/rendersHeading()
MarsDawnKitTests.MarkdownRendererTests/rendersList()
MarsDawnKitTests.MermaidTests/rendersFlowchart()
MarsDawnKitTests.FrontMatterTests/keepsTitle()
MarsDawnExportTests.PDFCorpus/goldenText()
MarsDawnExportTests.PDFCorpus/goldenTables()
MarsDawnExportTests.TableBudgetTests/measuresPeak()
MarsDawnExportTests.PageLayoutTests/fitsLetter()
MarsDawnExportTests.ImageExportTests/includesImage()
MarsDawnThemesTests.ThemeValidationTests/rejectsInvalid()
MarsDawnThemesTests.ThemeValidationTests/acceptsComplete()
MarsDawnThemesTests.ThemeCSSTests/emitsVariables()
MarsDawnThemesTests.ThemeGalleryTests/loadsBuiltIns()
MarsDawnThemesTests.PaletteTests/resolvesAccent()
"""
        weights = self.root / "weights.txt"
        weights.write_text("""MarsDawnExportTests.PDFCorpus 8.5
MarsDawnExportTests.TableBudgetTests 3
MarsDawnKitTests.ScalarRendererTests 3
MarsDawnThemesTests.ThemeValidationTests 1.5
""", encoding="utf-8")

        # Captured from the HEAD planner with these same inputs.
        expected = {
            1: {
                "main.filter": "",
                "main.expect": "suites=0\ntests=0\n",
                "own.filter": "^(MarsDawnExportTests\\.PDFCorpus/)\n",
                "own.expect": "suites=1\ntests=2\n",
            },
            2: {
                "main.filter": (
                    "^(MarsDawnExportTests\\.TableBudgetTests/|MarsDawnKitTests\\.FrontMatterTests/"
                    "|MarsDawnKitTests\\.MermaidTests/|MarsDawnThemesTests\\.ThemeCSSTests/"
                    "|MarsDawnThemesTests\\.ThemeValidationTests/)\n"
                ),
                "main.expect": "suites=5\ntests=6\n",
                "own.filter": "",
                "own.expect": "suites=0\ntests=0\n",
            },
            3: {
                "main.filter": (
                    "^(MarsDawnExportTests\\.ImageExportTests/|MarsDawnExportTests\\.PageLayoutTests/"
                    "|MarsDawnKitTests\\.MarkdownRendererTests/|MarsDawnKitTests\\.ScalarRendererTests/"
                    "|MarsDawnThemesTests\\.PaletteTests/|MarsDawnThemesTests\\.ThemeGalleryTests/)\n"
                ),
                "main.expect": "suites=6\ntests=8\n",
                "own.filter": "",
                "own.expect": "suites=0\ntests=0\n",
            },
        }
        options = ("--weights", str(weights), "--own-process", PDF_PATTERN)
        reversed_listing = "\n".join(reversed(listing.splitlines())) + "\n"
        for order, contents in (("original", listing), ("reversed", reversed_listing)):
            self.list_file.write_text(contents, encoding="utf-8")
            for shard, files in expected.items():
                with self.subTest(order=order, shard=shard):
                    out = self.root / f"{order}-{shard}"
                    result = self.run_planner(
                        "plan", *options, "--shard", str(shard), "--out-dir", str(out), shards=3,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for name, contents_expected in files.items():
                        self.assertEqual((out / name).read_bytes(), contents_expected.encode(), name)
            with self.subTest(order=order, command="check"):
                result = self.run_planner("check", *options, shards=3)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(
                    "all shards: 12 suites, 16 tests; list: 12 suites, 16 tests; "
                    "union == list, no overlap: verified",
                    result.stdout.splitlines(),
                )

    def test_non_ascii_suite_names(self):
        units = (
            "MarsDawnThemesTests.ZZAsciiTests",
            "MarsDawnThemesTests.ZZCaféTests",
            "MarsDawnThemesTests.ZZ日本語Tests",
        )
        self.list_file.write_text("".join(f"{unit}/probe()\n" for unit in units), encoding="utf-8")
        result = self.run_planner("check")
        self.assertEqual(result.returncode, 0, result.stderr)

        out = self.root / "plan"
        result = self.run_planner("plan", "--shard", "1", "--out-dir", str(out))
        self.assertEqual(result.returncode, 0, result.stderr)
        filter_text = (out / "main.filter").read_text(encoding="utf-8")
        self.assertEqual(
            filter_text,
            r"^(MarsDawnThemesTests\.ZZAsciiTests/|MarsDawnThemesTests\.ZZCaféTests/"
            r"|MarsDawnThemesTests\.ZZ日本語Tests/)" "\n",
        )
        self.assertIsNone(re.search(r"\\[^\x00-\x7f]", filter_text))
        pattern = re.compile(filter_text.rstrip("\n"))
        for unit in units:
            with self.subTest(unit=unit):
                self.assertIsNotNone(pattern.search(unit + "/probe()"))
                self.assertIsNone(pattern.search(unit + "X/probe()"))

    def assert_rejected(self, test_id, heading):
        self.list_file.write_text(f"{SCALAR_TEST}\n{test_id}\n{PDF_TEST}\n", encoding="utf-8")
        out = self.root / "plan"
        for command, options in (("check", ()), ("plan", ("--shard", "1", "--out-dir", str(out)))):
            with self.subTest(command=command):
                result = self.run_planner(command, *options)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(result.stdout, "")
                self.assertTrue(result.stderr.startswith("error:"), result.stderr)
                self.assertIn(heading, result.stderr.splitlines())
                self.assertIn(f"line 2: {test_id!r}", result.stderr)
                self.assertIn("flat swift-testing @Suite", result.stderr)
                if command == "plan":
                    self.assertEqual(list(out.glob("*.filter")), [])

    def test_xctest_is_rejected(self):
        self.assert_rejected(XCTEST, XCTEST_HEADING)

    def test_nested_suite_is_rejected(self):
        self.assert_rejected(NESTED, NESTED_HEADING)

    def test_file_level_function_is_rejected(self):
        self.assert_rejected(FILE_LEVEL, FILE_LEVEL_HEADING)

    def test_unsupported_kinds_are_reported_together(self):
        xctests = [XCTEST] + [f"{XCTEST}{number}" for number in range(2, 8)]
        lines = [SCALAR_TEST, "not a test", FILE_LEVEL, NESTED, *xctests, PDF_TEST]
        self.list_file.write_text("\n".join(lines) + "\n", encoding="utf-8")
        result = self.run_planner("check")
        self.assertEqual(result.returncode, 1, result.stderr)
        headings = [XCTEST_HEADING, NESTED_HEADING, FILE_LEVEL_HEADING, NON_ID_HEADING]
        report = result.stderr.splitlines()
        self.assertEqual([line for line in report if line in headings], headings)
        start = report.index(XCTEST_HEADING) + 1
        end = report.index(NESTED_HEADING)
        self.assertEqual(
            report[start:end],
            [f"  line {number}: {test_id!r}" for number, test_id in enumerate(xctests[:5], 5)]
            + ["  ... and 2 more"],
        )
        for number in (2, 3, 4):
            self.assertIn(f"  line {number}: {lines[number - 1]!r}", report)

    def test_own_process_matching_nothing_fails(self):
        self.list_file.write_text(f"{SCALAR_TEST}\n{PDF_TEST}\n", encoding="utf-8")
        result = self.run_planner("check", "--own-process", "^NoSuchSuite")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("--own-process '^NoSuchSuite'", result.stderr)

        result = self.run_planner("check", "--own-process", PDF_PATTERN)
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.root / "plan"
        result = self.run_planner(
            "plan", "--own-process", PDF_PATTERN, "--shard", "1", "--out-dir", str(out),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PDFCorpus", (out / "own.filter").read_text(encoding="utf-8"))
        self.assertNotIn("PDFCorpus", (out / "main.filter").read_text(encoding="utf-8"))

        self.list_file.write_text("", encoding="utf-8")
        result = self.run_planner("check", "--own-process", "^NoSuchSuite")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("no tests listed", result.stderr)

    def test_blank_lines_are_ignored(self):
        self.list_file.write_text(f"{SCALAR_TEST}\n\n \t\n{PDF_TEST}\n", encoding="utf-8")
        result = self.run_planner("check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "all shards: 2 suites, 2 tests; list: 2 suites, 2 tests; "
            "union == list, no overlap: verified",
            result.stdout.splitlines(),
        )

    def test_unit_does_not_require_a_module_prefix(self):
        self.list_file.write_text("ScalarRendererTests/rendersAscii()\n", encoding="utf-8")
        out = self.root / "plan"
        result = self.run_planner("plan", "--shard", "1", "--out-dir", str(out))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            (out / "main.filter").read_text(encoding="utf-8"), "^(ScalarRendererTests/)\n",
        )


class MatrixTests(unittest.TestCase):
    def setUp(self):
        workflow = CI.read_text(encoding="utf-8")
        debug = re.search(r"^  debug:[ \t]*\n(.*?)(?=^  \S|\Z)", workflow, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(debug, f"Missing debug job in {CI}")
        self.debug_job = debug[1]

    def test_matrix_lists_each_shard_once(self):
        matrix = re.search(r"^[ \t]+shard:[ \t]*\[([^\n\]]*)\]", self.debug_job, re.MULTILINE)
        count = re.search(r"^[ \t]+SHARDS:[ \t]*(\d+)[ \t]*(?:#.*)?$", self.debug_job, re.MULTILINE)
        self.assertIsNotNone(matrix, "Set debug strategy.matrix.shard to an inline list in ci.yml")
        self.assertIsNotNone(count, "Set debug env.SHARDS to the number of matrix entries in ci.yml")
        shards = [int(entry) for entry in matrix[1].split(",") if entry.strip()]
        self.assertEqual(
            shards, list(range(1, int(count[1]) + 1)),
            "Update debug strategy.matrix.shard in ci.yml to list 1 through SHARDS in order, each once.",
        )

    def matrix_script(self):
        step_name = "Check that the matrix lists each shard once"
        step = re.search(
            rf"^( +)- name: {step_name}[ \t]*$\n(.*?)(?=^\1- |\Z)",
            self.debug_job, re.MULTILINE | re.DOTALL,
        )
        self.assertIsNotNone(step, f"Missing debug step '{step_name}' in ci.yml")
        run = re.search(r"^( +)run: \|[ \t]*$\n((?:^\1 +\S[^\n]*\n?|^[ \t]*\n)+)",
                        step[2], re.MULTILINE)
        self.assertIsNotNone(run, f"Missing run: | block in debug step '{step_name}' in ci.yml")
        script = textwrap.dedent(run[2])
        self.assertTrue(script.strip(), f"Empty run: | block in debug step '{step_name}' in ci.yml")
        return script

    def matrix_results(self, shards_list, shards_env):
        script = self.matrix_script()
        return [
            subprocess.run(
                ["bash", "-c", script],
                env={
                    "PATH": os.environ.get("PATH", os.defpath),
                    "JOB_TOTAL": str(len(shards_list)),
                    "JOB_INDEX": str(index),
                    "SHARD": str(shard),
                    "SHARDS": str(shards_env),
                },
                capture_output=True, text=True,
            )
            for index, shard in enumerate(shards_list)
        ]

    def matrix_passes(self, shards_list, shards_env):
        return all(result.returncode == 0 for result in self.matrix_results(shards_list, shards_env))

    def test_matrix_check_rejects_invalid_matrices(self):
        self.assertTrue(self.matrix_passes([1, 2, 3], 3))
        for shards, count in (
            ([1, 2, 2], 3),
            ([1, 3, 2], 3),
            ([2, 3, 4], 3),
            ([1, 2], 3),
            ([1, 2, 3, 4], 3),
            ([1, 2, 3], 4),
        ):
            with self.subTest(shards=shards, count=count):
                self.assertFalse(self.matrix_passes(shards, count))

        failing_job = self.matrix_results([1, 2, 2], 3)[2]
        self.assertNotEqual(failing_job.returncode, 0)
        self.assertIn("::error::", failing_job.stdout)
        self.assertIn("expected 3", failing_job.stdout)


if __name__ == "__main__":
    unittest.main()
