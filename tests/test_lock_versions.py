import json
from pathlib import Path
import runpy
import shutil
import subprocess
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
                self.assertEqual(result.count(f'tag: "{version}"'), 2)
                self.assertIn(f'sandboxServiceChart: "{bundle["worker_chart"]}"', result)
                self.assertIn(f'sandboxServiceImage: "{bundle["worker_image"]}"', result)
                self.assertIn(f'image: "{bundle["guest_image"]}"', result)
                self.assertIn('image: "keep"', result)

    def test_opaque_tags_keep_the_locked_worker_bundle(self):
        for tag in ("latest", "custom-build", "1234567", "abc1234", "a" * 40):
            with self.subTest(tag=tag):
                result = LOCKER["lock_versions"](VALUES, tag, BUNDLE, update_image_tags=True)
                self.assertEqual(result.count(f'tag: "{tag}"'), 2)
                self.assertIn(BUNDLE["worker_chart"], result)
                self.assertIn(BUNDLE["guest_image"], result)

    def test_numeric_image_tag_renders_without_conversion(self):
        with tempfile.TemporaryDirectory() as directory:
            chart = Path(directory) / "braintrust"
            shutil.copytree(ROOT / "braintrust", chart)
            values = chart / "values.yaml"
            values.write_text(LOCKER["lock_versions"](values.read_text(), "1234567", BUNDLE, update_image_tags=True))
            rendered = subprocess.check_output([
                "helm", "template", "test", str(chart), "--values", str(chart / "ci/values-google.yaml"),
                "--set", "loopRuntime.enabled=true,loopRuntime.serviceAccount.googleServiceAccount=runtime@example.test,"
                "loopRuntime.sandbox.dnsUrl=https://workers.example.test:9400,"
                "loopRuntime.sandbox.egressGateway.address=10.0.0.8,"
                "loopRuntime.sandbox.egressGateway.url=http://proxy.example.test:3128,"
                "loopRuntime.sandbox.egressGateway.sourceRanges[0]=10.0.0.0/24",
                "--show-only", "templates/loop-runtime-deployment.yaml",
            ], text=True)
            self.assertIn('image: "public.ecr.aws/braintrust/loop-runtime:1234567"', rendered)

    def test_missing_release_fails_instead_of_using_a_stale_bundle(self):
        with self.assertRaisesRegex(ValueError, "Update VERSIONS.json"):
            LOCKER["lock_versions"](VALUES, "v2.0.0", BUNDLE, update_image_tags=True)

    def test_worker_chart_must_be_the_digest_pinned_ecr_release(self):
        repository = "oci://public.ecr.aws/braintrust/helm/sandbox-service"
        digest = "sha256:" + "a" * 64
        with tempfile.TemporaryDirectory() as directory:
            lock = Path(directory) / "VERSIONS.json"
            for version, chart in (
                ("v2.27.0", f"{repository}:2.27.0"),
                ("v2.27.0", f"{repository}@{digest}"),
                ("v2.27.0", f"{repository}:v2.27.0@{digest}"),
                ("v2.27.0", f"{repository}:2.26.0@{digest}"),
                ("v2.27.0", f"oci://example.com/sandbox-service:2.27.0@{digest}"),
                ("v2.27.0", "https://charts.example/sandbox-service-2.27.0.tgz"),
            ):
                with self.subTest(chart=chart):
                    lock.write_text(json.dumps({**BUNDLE, "services_version": version, "worker_chart": chart}))
                    with self.assertRaisesRegex(ValueError, "invalid Sandbox Service artifacts"):
                        LOCKER["read_bundle"](lock)
            for version in ("2.27.0", "2.27.0-rc.1"):
                with self.subTest(version=version):
                    bundle = {**BUNDLE, "services_version": f"v{version}", "worker_chart": f"{repository}:{version}@{digest}"}
                    lock.write_text(json.dumps(bundle))
                    self.assertEqual(LOCKER["read_bundle"](lock), bundle)

    def test_annotation_tracks_the_runtime_tag_and_chart_capabilities(self):
        values = VALUES.replace('    image: "old-guest"', '    kubernetesAuth: ""\n    caKmsKey: ""\n    image: "old-guest"')
        chart = LOCKER["lock_chart"]("apiVersion: v2\n", values, BUNDLE)
        annotation = chart.split("braintrust.dev/sandbox-release: ", 1)[1]
        data = json.loads(json.loads(annotation))
        self.assertEqual(data, {**BUNDLE, "runtime_tag": "old-loop", "worker_node_recovery": True, "sandbox_ca_kms": True})
        self.assertEqual(chart, LOCKER["lock_chart"](chart, values, BUNDLE))
