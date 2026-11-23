import json
import os
from pathlib import Path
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


if __name__ == "__main__":
    unittest.main()
