import json
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import urllib.error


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

    def test_release_tag_must_match_the_lock(self):
        with self.assertRaisesRegex(ValueError, "Run ./lock_versions v2.0.0"):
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

    def test_worker_image_must_be_pinned_by_digest(self):
        repository = "public.ecr.aws/braintrust/sandbox-service"
        for image in (f"{repository}:latest", f"{repository}@sha256:short"):
            with self.subTest(image=image):
                with self.assertRaisesRegex(ValueError, "invalid Sandbox Service artifacts"):
                    LOCKER["validate_bundle"]({**BUNDLE, "worker_image": image})

    def test_annotation_tracks_the_runtime_tag_and_chart_capabilities(self):
        values = VALUES.replace('    image: "old-guest"', '    kubernetesAuth: ""\n    caKmsKey: ""\n    image: "old-guest"')
        chart = LOCKER["lock_chart"]("apiVersion: v2\n", values, BUNDLE)
        annotation = chart.split("braintrust.dev/sandbox-release: ", 1)[1]
        data = json.loads(json.loads(annotation))
        self.assertEqual(data, {**BUNDLE, "runtime_tag": "old-loop", "worker_node_recovery": True, "sandbox_ca_kms": True})
        self.assertEqual(chart, LOCKER["lock_chart"](chart, values, BUNDLE))


DIGESTS = {
    ("braintrust/helm/sandbox-service", "9.8.7"): "sha256:" + "a" * 64,
    ("braintrust/sandbox-service", "v9.8.7"): "sha256:" + "b" * 64,
    ("braintrust/codex-runtime", "v9.8.7"): "sha256:" + "c" * 64,
}


class LockReleaseTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.paths = {}
        for name in ("LOCK_PATH", "VALUES_PATH", "CHART_PATH"):
            self.paths[name] = root / LOCKER[name].name
            shutil.copy(ROOT / LOCKER[name], self.paths[name])

    def contents(self):
        return {name: path.read_text() for name, path in self.paths.items()}

    def run_locker(self, argument, digest):
        # runpy returns a copy of the module globals, so patch the ones main() uses.
        with (patch.dict(LOCKER["main"].__globals__, {**self.paths, "ecr_public_digest": digest}),
              patch("sys.argv", ["lock_versions", argument]), patch("sys.stderr")):
            LOCKER["main"]()

    def no_network(self, repository, tag):
        self.fail(f"Unexpected lookup of {repository}:{tag}")

    def test_release_tag_locks_published_artifacts_and_updates_the_chart(self):
        for tag in ("v9.8.7", "9.8.7"):
            with self.subTest(tag=tag):
                self.run_locker(tag, lambda *artifact: DIGESTS[artifact])
                bundle = json.loads(self.paths["LOCK_PATH"].read_text())
                self.assertEqual(bundle, {
                    "services_version": "v9.8.7",
                    "worker_chart": "oci://public.ecr.aws/braintrust/helm/sandbox-service:9.8.7@sha256:" + "a" * 64,
                    "worker_image": "public.ecr.aws/braintrust/sandbox-service@sha256:" + "b" * 64,
                    "guest_image": "public.ecr.aws/braintrust/codex-runtime@sha256:" + "c" * 64,
                })
                values = self.paths["VALUES_PATH"].read_text()
                self.assertIn(f'sandboxServiceChart: "{bundle["worker_chart"]}"', values)
                self.assertIn(f'tag: "{tag}"', values)
                self.run_locker("--check", self.no_network)

    def test_unpublished_artifact_changes_nothing(self):
        before = self.contents()
        for missing in DIGESTS:
            with self.subTest(missing=missing):
                def digest(*artifact):
                    if artifact == missing:
                        raise ValueError("not published")
                    return DIGESTS[artifact]
                with self.assertRaises(SystemExit):
                    self.run_locker("v9.8.7", digest)
                self.assertEqual(self.contents(), before)

    def test_retries_throttled_lookups_but_not_missing_artifacts(self):
        def error(code):
            return urllib.error.HTTPError("https://public.ecr.aws", code, "", {}, None)
        for errors, calls in (([error(429), error(503), "response"], 3), ([error(404)], 1), ([error(429)] * 5, 5)):
            with (self.subTest(errors=errors), patch("urllib.request.urlopen", side_effect=errors) as urlopen,
                  patch("time.sleep")):
                if errors[-1] == "response":
                    self.assertEqual(LOCKER["open_with_retry"]("https://public.ecr.aws"), "response")
                else:
                    with self.assertRaises(urllib.error.HTTPError):
                        LOCKER["open_with_retry"]("https://public.ecr.aws")
                self.assertEqual(urlopen.call_count, calls)

    def test_custom_tags_and_current_keep_the_lock_without_network_calls(self):
        lock = self.paths["LOCK_PATH"].read_text()
        for argument in ("--current", "latest", "1234567", "abc1234", "a" * 40):
            with self.subTest(argument=argument):
                self.run_locker(argument, self.no_network)
                self.assertEqual(self.paths["LOCK_PATH"].read_text(), lock)
                self.run_locker("--check", self.no_network)
