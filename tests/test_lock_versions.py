import json
from pathlib import Path
import runpy
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
LOCKER = runpy.run_path(str(ROOT / "lock_versions"))
BUNDLE = LOCKER["read_bundle"](ROOT / "VERSIONS.json")
VALUES = """api:
  image:
    tag: old-api
loopRuntime:
  image:
    tag: old-loop
  sandboxServiceChart: "old-chart"
  sandbox:
    image: "old-guest"
other:
  sandbox:
    image: "keep"
"""


class LockVersionsTest(unittest.TestCase):
    def test_versioned_tags_lock_artifacts_for_the_matching_release(self):
        for version in ("v2.27.0", "2.27.0", "v2.27.0-rc.1"):
            with self.subTest(version=version):
                bundle = {**BUNDLE, "services_version": "v" + version.removeprefix("v")}
                result = LOCKER["lock_versions"](VALUES, version, bundle, update_image_tags=True)
                self.assertEqual(result.count(f"tag: {version}"), 2)
                self.assertIn(f'sandboxServiceChart: "{bundle["worker_chart_url"]}"', result)
                self.assertIn(f'sandboxServiceImage: "{bundle["worker_image"]}"', result)
                self.assertIn(f'image: "{bundle["guest_image"]}"', result)
                self.assertIn('image: "keep"', result)

    def test_opaque_tags_keep_the_locked_worker_bundle(self):
        for tag in ("latest", "custom-build", "1234567", "abc1234", "a" * 40):
            with self.subTest(tag=tag):
                result = LOCKER["lock_versions"](VALUES, tag, BUNDLE, update_image_tags=True)
                self.assertEqual(result.count(f"tag: {tag}"), 2)
                self.assertIn(BUNDLE["worker_chart_url"], result)
                self.assertIn(BUNDLE["guest_image"], result)

    def test_missing_release_fails_instead_of_using_a_stale_bundle(self):
        with self.assertRaisesRegex(ValueError, "Update VERSIONS.json"):
            LOCKER["lock_versions"](VALUES, "v2.0.0", BUNDLE, update_image_tags=True)

    def test_worker_archive_url_must_match_the_locked_checksum(self):
        with tempfile.TemporaryDirectory() as directory:
            lock = Path(directory) / "VERSIONS.json"
            lock.write_text(json.dumps({**BUNDLE, "worker_chart_sha256": "0" * 64}))
            with self.assertRaisesRegex(ValueError, "invalid Sandbox Service artifacts"):
                LOCKER["read_bundle"](lock)

    def test_annotation_tracks_the_runtime_tag_and_recovery_capability(self):
        values = VALUES.replace('    image: "old-guest"', '    kubernetesAuth: ""\n    image: "old-guest"')
        chart = LOCKER["lock_chart"]("apiVersion: v2\n", values, BUNDLE)
        annotation = chart.split("braintrust.dev/sandbox-release: ", 1)[1]
        data = json.loads(json.loads(annotation))
        self.assertEqual(data, {**BUNDLE, "runtime_tag": "old-loop", "worker_node_recovery": True})
        self.assertEqual(chart, LOCKER["lock_chart"](chart, values, BUNDLE))
