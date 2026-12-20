import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
BASH = shutil.which("bash")
if not BASH and os.name == "nt":
    candidate = Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Git/bin/bash.exe"
    if candidate.is_file():
        BASH = str(candidate)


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

    @unittest.skipUnless(BASH, "Requires Bash for release source validation")
    def test_unified_tags_match_the_checked_out_marketing_version(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        source_step = workflow.split("        id: release-source\n", 1)[1]
        source_script = textwrap.dedent(source_step.split("        run: |\n", 1)[1].split("\n      - uses:", 1)[0])
        mock_git = 'git() { if [[ "$1" == "rev-parse" ]]; then printf "%s\\n" fixture-commit; fi; }\n'
        with tempfile.TemporaryDirectory(prefix="OcPlayer release validation ") as temporary:
            directory = Path(temporary)
            config = directory / "apps/apple/Config/App.xcconfig"
            config.parent.mkdir(parents=True)
            config.write_text("MARKETING_VERSION = 0.5.0\n", encoding="utf-8")
            output = directory / "github-output.txt"
            for tag in ["v0.5.0", "v0.5.0-preview.1", "v0.5.0-preview.10", "v0.5.0+build.1",
                        "v0.5.1-preview.1", "v0.5.0.1", "0.5.0-preview.1", "windows/v0.5.0-preview.1"]:
                with self.subTest(tag=tag):
                    result = subprocess.run(
                        [BASH, "--noprofile", "--norc", "-c", mock_git + source_script],
                        cwd=directory, env={**os.environ, "RELEASE_TAG": tag, "GITHUB_OUTPUT": output.as_posix()},
                        capture_output=True, text=True, encoding="utf-8",
                    )
                    if tag in ["v0.5.0", "v0.5.0-preview.1", "v0.5.0-preview.10", "v0.5.0+build.1"]:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn("windows_version=0.5.0", output.read_text(encoding="utf-8"))
                    else:
                        self.assertEqual(result.returncode, 2, result.stderr)
                    if output.exists():
                        output.unlink()

    def test_preview_publishing_keeps_prerelease_metadata_on_retries(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn('gh release edit "$RELEASE_TAG" --prerelease --latest=false', workflow)
        self.assertIn("flags+=(--prerelease --latest=false)", workflow)

    def test_packaging_preserves_the_complete_release_tag(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        windows_build = (ROOT / ".github/workflows/windows-build.yml").read_text(encoding="utf-8")
        windows_release = (ROOT / ".github/workflows/windows-release.yml").read_text(encoding="utf-8")
        self.assertIn("release-tag: ${{ needs.tests.outputs.tag }}", workflow)
        self.assertIn("release-tag: ${{ needs.source.outputs.tag }}", windows_release)
        self.assertIn("RELEASE_TAG: ${{ inputs.release-tag }}", windows_build)
        self.assertIn("$package.ReleaseTag = $env:RELEASE_TAG", windows_build)
        for platform in ["macos", "ios"]:
            script = (ROOT / f"apps/apple/Scripts/package-{platform}.sh").read_text(encoding="utf-8")
            self.assertIn('RELEASE_TAG="$RELEASE_TAG"', script)
        windows_package = (ROOT / "apps/windows/Scripts/package-windows.ps1").read_text(encoding="utf-8-sig")
        self.assertIn('"-p:ReleaseTag=$ReleaseTag"', windows_package)
        self.assertIn("ReleaseTag = $ReleaseTag", windows_package)
        project = (ROOT / "apps/windows/src/OcPlayer.Windows/OcPlayer.Windows.csproj").read_text(encoding="utf-8")
        self.assertIn('<AssemblyMetadata Include="ReleaseTag" Value="$(ReleaseTag)" />', project)
        info = (ROOT / "apps/apple/Config/Info.plist").read_text(encoding="utf-8")
        self.assertIn("<key>ReleaseTag</key>\n\t<string>$(RELEASE_TAG)</string>", info)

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
