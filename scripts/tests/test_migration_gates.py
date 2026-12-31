import json
import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


class MigrationGateTests(unittest.TestCase):
    def test_public_inventory_still_blocks_apple_success(self):
        script = (ROOT / "core/Scripts/verify-macos.sh").read_text(encoding="utf-8")
        inventory = "python3 tests/public_command_contract.py"
        self.assertEqual(script.count(inventory), 1)
        self.assertLess(script.index("Scripts/embed-macos-core.sh"), script.index(inventory))
        self.assertLess(script.index(inventory), script.index('echo "macOS build and package checks passed'))
        self.assertIn("set -euo pipefail", script)
        self.assertNotRegex(script, r"public_command_contract\.py[^\n]*(?:\|\| true|; true)")

    def test_windows_core_runs_independently_and_remains_required(self):
        workflow = (ROOT / ".github/workflows/windows-build.yml").read_text(encoding="utf-8")
        app, core = workflow.split("\n  core:\n", 1)
        self.assertIn("Verify self-contained installer packaging", app)
        self.assertNotIn("./scripts/verify-core.ps1", app)
        self.assertNotRegex(core, r"\n    (?:needs|if):")
        self.assertIn("Verify Core ABI and C# SDK", core)
        self.assertIn("ref: ${{ inputs.ref }}", core)
        self.assertIn("name: ${{ inputs.artifact-name }}-core", core)
        self.assertNotIn("prepare-kernel", core)
        self.assertEqual(workflow.count("./scripts/verify-core.ps1 -Configuration release"), 1)
        self.assertNotIn("continue-on-error", workflow)
        release = (ROOT / ".github/workflows/windows-release.yml").read_text(encoding="utf-8")
        self.assertIn("needs: [source, build]", release)
        self.assertIn("uses: ./.github/workflows/windows-build.yml", release)

    def test_pinned_kernel_prebuilt_bundle_is_cached_and_verified(self):
        workflow = (ROOT / ".github/workflows/windows-build.yml").read_text(encoding="utf-8")
        cache = workflow.index("      - uses: actions/cache@0057852bfaa89a56745cba8c7296529d2fc39830")
        prepare = workflow.index("run: ./scripts/prepare-kernel.ps1\n")
        build = workflow.index("run: ./scripts/build-windows.ps1 -Configuration Release\n")
        self.assertLess(cache, prepare)
        self.assertLess(prepare, build)
        pin = json.loads((ROOT / "apps/windows/Config/Kernel.version.json").read_text(encoding="utf-8-sig"))
        self.assertIn(f"apps/windows/artifacts/liberika-{pin['tag']}/downloads", workflow)
        self.assertRegex(pin["windowsX64ReleaseSha256"], r"^[0-9a-f]{64}$")
        self.assertRegex(pin["windowsArm64ReleaseSha256"], r"^[0-9a-f]{64}$")
        prepare_script = (ROOT / "apps/windows/Scripts/prepare-kernel.ps1").read_text(encoding="utf-8")
        self.assertIn("SHA-256 mismatch", prepare_script)
        self.assertIn("(Read-ManifestField $manifest 'commit') -eq $pin.commit", prepare_script)
        build_script = (ROOT / "apps/windows/Scripts/build-windows.ps1").read_text(encoding="utf-8")
        self.assertIn("$kernelCommit -ne $pin.commit", build_script)
        self.assertIn("kernelPatches = @()", build_script)

    def test_apple_migration_packages_do_not_publish(self):
        workflow = (ROOT / ".github/workflows/test.yml").read_text(encoding="utf-8")
        packaging = workflow.split("  apple-packaging:\n", 1)[1].split("\n  windows:\n", 1)[0]
        self.assertIn("github.ref == 'refs/heads/main'", packaging)
        self.assertIn("github.ref == 'refs/heads/codex/monorepo-migration'", packaging)
        self.assertIn("platform: [macos, ios]", packaging)
        self.assertIn("aarch64-apple-darwin,aarch64-apple-ios", packaging)
        self.assertIn("./scripts/package-${PACKAGE_PLATFORM}.sh", packaging)
        self.assertIn("shasum -a 256 -c SHA256SUMS.txt", packaging)
        self.assertIn("shasum -a 256 -c SHA256SUMS-ios.txt", packaging)
        self.assertNotRegex(packaging, r"gh release|git (?:push|tag)|contents: write")

    def test_aggregate_requires_migration_packages(self):
        workflow = (ROOT / ".github/workflows/test.yml").read_text(encoding="utf-8")
        checks = workflow.split("  checks:\n", 1)[1]
        needs = re.search(r"needs: \[([^\]]+)\]", checks).group(1)
        self.assertIn("apple-packaging", needs)
        self.assertIn("assert results['apple-packaging']['result'] == 'success'", checks)
        self.assertIn("if: always()", checks)


if __name__ == "__main__":
    unittest.main()
