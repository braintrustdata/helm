import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch


lock_versions = runpy.run_path(str(Path(__file__).resolve().parents[1] / "lock_versions"))["lock_versions"]

CHART = "https://braintrust-cf-us-east-1.s3.amazonaws.com/sandbox-service/" + "a" * 64 + "/sandbox-service-0.1.0.tgz"
WORKER = "public.ecr.aws/braintrust/sandbox-service:worker-commit"
GUEST = "public.ecr.aws/braintrust/codex-runtime@sha256:" + "b" * 64
VALUES = """api:
  image:
    tag: old-api
loopRuntime:
  image:
    tag: old-loop
  sandboxServiceChart: "old-chart"
  sandboxServiceImage: "old-worker"
  sandbox:
    image: "old-guest"
other:
  sandbox:
    image: "keep"
"""


def release_outputs():
    return {
        "SandboxServiceChartUrl": {"Value": CHART},
        "SandboxServiceHelmValues": {
            "Value": {"Fn::Sub": [json.dumps({"image": WORKER, "prewarmTemplates": [{"image": GUEST, "vcpu_count": "token"}]}).replace('"token"', "$"+"{LoopRuntimeSandboxVcpuCount}"), {}]}
        },
    }


class LockVersionsTest(unittest.TestCase):
    def test_published_version_locks_the_bundle_with_the_service_tags(self):
        for version in ("v2.26.0", "2.26.0", "v2.26.0-rc.1"):
            with self.subTest(version=version):
                with patch.dict(lock_versions.__globals__, {"read_sandbox_release": lambda tag: release_outputs()}):
                    result = lock_versions(VALUES, version, update_image_tags=True)
                self.assertEqual(result.count(f"tag: {version}"), 2)
                self.assertIn(f'sandboxServiceChart: "{CHART}"', result)
                self.assertIn(f'sandboxServiceImage: "{WORKER}"', result)
                self.assertIn(f'image: "{GUEST}"', result)
                self.assertIn('image: "keep"', result)

    def test_refreshing_existing_chart_keeps_service_tags_and_adds_missing_worker_reference(self):
        source = VALUES.replace('  sandboxServiceImage: "old-worker"\n', "")
        with patch.dict(lock_versions.__globals__, {"read_sandbox_release": lambda tag: release_outputs()}):
            result = lock_versions(source, "v2.26.0", update_image_tags=False)
        self.assertIn("tag: old-api", result)
        self.assertIn("tag: old-loop", result)
        self.assertIn(f'sandboxServiceImage: "{WORKER}"', result)

    def test_custom_tags_keep_the_published_worker_bundle(self):
        for tag in ("latest", "custom-build", "1234567", "a" * 40):
            with self.subTest(tag=tag):
                result = lock_versions(VALUES, tag, update_image_tags=True)
                self.assertEqual(result.count(f"tag: {tag}"), 2)
                self.assertIn('sandboxServiceChart: "old-chart"', result)
                self.assertIn('image: "old-guest"', result)

    def test_a_partial_manifest_fails_instead_of_mixing_versions(self):
        outputs = release_outputs()
        del outputs["SandboxServiceHelmValues"]
        with patch.dict(lock_versions.__globals__, {"read_sandbox_release": lambda tag: outputs}):
            with self.assertRaisesRegex(ValueError, "missing Sandbox Service artifacts"):
                lock_versions(VALUES, "v2.26.0", update_image_tags=True)

    def test_a_release_without_workers_cannot_keep_a_stale_bundle(self):
        with patch.dict(lock_versions.__globals__, {"read_sandbox_release": lambda tag: {}}):
            with self.assertRaisesRegex(ValueError, "missing Sandbox Service artifacts"):
                lock_versions(VALUES, "v2.0.0", update_image_tags=True)
