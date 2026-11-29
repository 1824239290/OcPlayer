import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


class ReleasePolicyTests(unittest.TestCase):
    def test_apple_packaging_uses_the_tested_commit(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("commit: ${{ steps.release-source.outputs.commit }}", workflow)
        self.assertEqual(workflow.count("ref: ${{ needs.tests.outputs.commit }}"), 3)
        self.assertNotIn('git checkout "$RELEASE_TAG"', workflow)
        self.assertIn('--target "${{ needs.tests.outputs.commit }}" --verify-tag', workflow)
        self.assertNotIn('--target "$GITHUB_SHA"', workflow)
        self.assertIn("uses: ./.github/workflows/windows-build.yml", workflow)
        self.assertIn("needs: [tests, macos, windows-build]", workflow)
        self.assertIn("SHA256SUMS-windows.txt", workflow)

    def test_release_prefers_annotated_tag_notes_with_generated_fallback(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn('git cat-file -t "refs/tags/$RELEASE_TAG"', workflow)
        self.assertIn("git for-each-ref --format='%(contents)' \"refs/tags/$RELEASE_TAG\"", workflow)
        self.assertIn("--notes-file", workflow)
        self.assertIn("--generate-notes", workflow)

    def test_apple_release_gate_exercises_rust_core_and_preserves_erika_cache(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("group: release-${{ github.event_name == 'workflow_dispatch' && inputs.tag || github.ref_name }}", workflow)
        self.assertIn("../../scripts/test-apple-app.sh macos", workflow)
        self.assertIn("../../scripts/test-apple-app.sh ios-simulator", workflow)
        self.assertIn("./scripts/verify-macos-core.sh", workflow)
        self.assertIn("targets: aarch64-apple-ios-sim,x86_64-apple-ios", workflow)
        self.assertIn("targets: aarch64-apple-darwin", workflow)
        self.assertIn("targets: aarch64-apple-ios", workflow)
        self.assertNotIn("rm -f Vendor/downloads/*.zip", workflow)

    def test_apple_release_tests_supply_the_real_core_fixture(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("dtolnay/rust-toolchain@39008827e6b4319a349e9a42dfc90579dd25f1ca # stable", workflow)
        self.assertIn("targets: aarch64-apple-ios-sim,x86_64-apple-ios", workflow)
        self.assertIn("../../scripts/test-apple-app.sh macos", workflow)
        self.assertIn("../../scripts/test-apple-app.sh ios-simulator", workflow)

    def test_windows_releases_keep_apple_latest_unchanged(self):
        workflow = (ROOT / ".github/workflows/windows-release.yml").read_text(encoding="utf-8")
        commands = re.findall(r'^\s*gh release (?:create|edit) .+$', workflow, re.MULTILINE)
        self.assertEqual(len(commands), 2)
        for command in commands:
            self.assertIn("--latest=false", command)


if __name__ == "__main__":
    unittest.main()
