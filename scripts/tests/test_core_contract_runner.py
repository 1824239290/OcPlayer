import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "core/Scripts/run-contracts.py"


class CoreContractRunnerTests(unittest.TestCase):
    def test_contracts_overlap_and_all_results_survive_a_failure(self):
        with tempfile.TemporaryDirectory(prefix="Core contracts 中文路径 ") as temporary:
            root = Path(temporary)
            scripts = []
            for index in range(3):
                script = root / f"fixture_{index}.py"
                script.write_text(
                    "from pathlib import Path\nimport sys, time\n"
                    "root = Path(__file__).parent\n"
                    "(root / (Path(__file__).stem + '.started')).touch()\n"
                    "deadline = time.monotonic() + 5\n"
                    "while len(list(root.glob('*.started'))) < 2:\n"
                    "    assert time.monotonic() < deadline, 'contracts were serialized'\n"
                    "    time.sleep(0.01)\n"
                    "print(Path(__file__).stem, flush=True)\n"
                    f"sys.exit({7 if index == 1 else 0})\n",
                    encoding="utf-8",
                )
                scripts.append(script)
            output = root / "raw logs"
            result = subprocess.run(
                [sys.executable, str(RUNNER), "--workers", "2", "--output-directory", str(output),
                 *map(str, scripts)], capture_output=True, encoding="utf-8", timeout=15,
                env={**os.environ, "PYTHONIOENCODING": "cp1252"},
            )
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            results = json.loads((output / "contract-results.json").read_text(encoding="utf-8"))
            self.assertEqual([row["exitCode"] for row in results], [0, 7, 0])
            self.assertEqual(len(list(root.glob("*.started"))), 3)
            for row in results:
                self.assertIn(Path(row["script"]).stem, Path(row["log"]).read_text(encoding="utf-8"))
            self.assertIn("[FAIL]", result.stdout)
            self.assertEqual(result.stdout.count("[PASS]"), 2)

    def test_all_success_returns_success(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            script = root / "passing.py"
            script.write_text("print('complete raw evidence')\n", encoding="utf-8")
            result = subprocess.run(
                [sys.executable, str(RUNNER), "--output-directory", str(root / "logs"), str(script)],
                capture_output=True, encoding="utf-8", timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("complete raw evidence", (root / "logs/passing-tests.log").read_text())

    def test_each_parity_phase_runs_in_an_independent_required_job(self):
        workflow = (ROOT / ".github/workflows/test.yml").read_text(encoding="utf-8")
        checks = workflow.split("  checks:\n", 1)[1]
        for job, phase in [("macos-apptests", "app"), ("spm-packages", "packages"), ("apple-core", "contracts")]:
            body = workflow.split(f"  {job}:\n", 1)[1].split("\n  #", 1)[0].split("\n  rust-core:", 1)[0]
            with self.subTest(job=job):
                self.assertIn("needs: changes\n", body)
                self.assertIn(f"./scripts/verify-macos-core.sh artifacts/verification/apple-core/{phase} {phase}", body)
                self.assertIn(job, checks)
                self.assertNotIn("continue-on-error", body)
        self.assertIn("assert results[job]['result'] == 'success'", checks)

    def test_package_matrix_preserves_native_and_enabled_coverage(self):
        workflow = (ROOT / ".github/workflows/test.yml").read_text(encoding="utf-8")
        body = workflow.split("  spm-packages:\n", 1)[1].split("\n  rust-core:", 1)[0]
        native = re.findall(r"^            packages: (.+)$", body, re.MULTILINE)
        enabled = re.findall(r"^            core-packages: (.+)$", body, re.MULTILINE)
        expected_native = {"OcPlayerCore", *(path.parent.name for path in (ROOT / "apps/apple/Packages").glob("*/Package.swift"))}
        expected_enabled = {"OcPlayerCore", "JellyfinKit", "MetadataKit", "MoviePilotKit", "BangumiKit", "PlaybackKit", "DanmakuKit", "DiagnosticsKit"}
        for rows, expected in [(native, expected_native), (enabled, expected_enabled)]:
            packages = [package for row in rows for package in row.split()]
            self.assertEqual(set(packages), expected)
            self.assertEqual(len(packages), len(expected), "A package runs in multiple shards")
        self.assertEqual(len(native), 3)
        self.assertIn("fail-fast: false", body)
        self.assertIn("OCP_CORE_TEST_PACKAGES: ${{ matrix.core-packages }}", body)
        self.assertIn("path: ${{ matrix.cache-paths }}", body)
        self.assertIn("name: apple-core-parity-packages-${{ matrix.group }}", body)

    @unittest.skipIf(os.name == "nt", "macOS verifier requires a POSIX shell")
    def test_package_selection_executes_only_selected_packages_and_rejects_typos(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            apple = root / "apple"
            (apple / "OcPlayer.xcodeproj").mkdir(parents=True)
            (apple / "OcPlayer.xcodeproj/project.pbxproj").touch()
            library = root / "libocp_ffi.dylib"
            library.touch()
            tools = root / "tools"
            tools.mkdir()
            for name in ["cc", "swift"]:
                tool = tools / name
                tool.write_text('#!/bin/sh\nprintf "%s\\n" "$OCP_CORE_ENABLED $*"\n', encoding="utf-8")
                tool.chmod(0o755)
            environment = {**os.environ, "PATH": f"{tools}:{os.environ['PATH']}", "OCP_CORE_LIBRARY_PATH": str(library)}
            script = ROOT / "core/Scripts/verify-macos.sh"
            for selection in ["OcPlayerCore MoviePilotKit", ""]:
                output = root / ("selected" if selection else "complete")
                result = subprocess.run(["bash", str(script), str(apple), str(output), "packages"],
                                        env={**environment, "OCP_CORE_TEST_PACKAGES": selection},
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("1 test --package-path bindings/apple/OcPlayerCore", (output / "apple-binding-tests.log").read_text())
                self.assertTrue((output / "MoviePilotKit-tests.log").is_file())
                if selection:
                    self.assertFalse((output / "JellyfinKit-tests.log").exists())
                    self.assertEqual(len(list(output.glob("*-tests.log"))), 2)
                else:
                    self.assertEqual(len(list(output.glob("*-tests.log"))), 8)
            for selection, phase in [("JellyfinKti", "packages"), ("MoviePilotKit", "all")]:
                result = subprocess.run(["bash", str(script), str(apple), str(root / "invalid"), phase],
                                        env={**environment, "OCP_CORE_TEST_PACKAGES": selection},
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
