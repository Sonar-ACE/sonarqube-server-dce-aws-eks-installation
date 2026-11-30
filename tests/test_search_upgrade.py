import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


FAKE_CLI = r'''
import json
import os
from pathlib import Path
import sys

directory = Path(os.environ["FAKE_UPGRADE_DIRECTORY"])
state_path = directory / "state.json"
state = json.loads(state_path.read_text())
tool = Path(sys.argv[0]).name
args = sys.argv[1:]
with (directory / "calls.jsonl").open("a") as log:
    log.write(json.dumps([tool, *args]) + "\n")
if state.get("failure") == tool or (tool == "helm" and state.get("failure") == args[0]):
    sys.exit("simulated CLI failure")
if tool == "helm":
    if args[0] == "list":
        print(json.dumps(state["releases"]))
    elif args[0] == "upgrade":
        state["search"]["spec"]["replicas"] = 0
        if state.get("change_image"):
            state["search"]["spec"]["template"]["spec"]["containers"][0]["image"] = "unexpected"
elif tool == "kubectl":
    if "statefulset" in args:
        print(json.dumps(state["search"]))
    elif "get" in args and "pods" in args:
        print(json.dumps({"items": [{}] * state["pods"]}))
    elif "wait" in args:
        if state.get("failure") == "wait":
            sys.exit("simulated search deletion timeout")
        if not state.get("keep_pods"):
            state["pods"] = 0
state_path.write_text(json.dumps(state))
'''


class AutomaticSearchUpgrade(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        for tool in ("aws", "helm", "kubectl"):
            executable = self.directory / tool
            executable.write_text(f"#!{sys.executable}\n{FAKE_CLI}")
            executable.chmod(0o700)
        self.state = {
            "releases": [{
                "name": "sonarqube", "chart": "sonarqube-dce-2026.2.1",
                "status": "deployed", "app_version": "2026.2.1",
            }],
            "search": {
                "spec": {
                    "replicas": 3,
                    "selector": {"matchLabels": {"app": "sonarqube-dce-search", "release": "sonarqube"}},
                    "template": {"spec": {"containers": [{
                        "name": "sonarqube-dce-search",
                        "image": "sonarqube:2026.2.1-datacenter-search",
                    }]}},
                },
            },
            "pods": 3,
        }

    def run_preparation(self, target="2026.5.5"):
        (self.directory / "state.json").write_text(json.dumps(self.state))
        result = subprocess.run(
            ["bash", str(ROOT / "scripts/prepare-search-upgrade.sh")],
            env={
                **os.environ,
                "PATH": f"{self.directory}{os.pathsep}{os.environ['PATH']}",
                "FAKE_UPGRADE_DIRECTORY": str(self.directory),
                "SEARCH_CLUSTER": "test",
                "SEARCH_REGION": "us-east-1",
                "SEARCH_NAMESPACE": "sonarqube-dce",
                "SEARCH_RELEASE": "sonarqube",
                "SEARCH_FULLNAME": "sonarqube-sonarqube-dce",
                "SEARCH_TARGET_APP_VERSION": target,
            },
            capture_output=True, text=True,
        )
        log = self.directory / "calls.jsonl"
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return result, calls

    def test_major_upgrade_stops_current_chart_before_waiting(self):
        result, calls = self.run_preparation()
        self.assertEqual(result.returncode, 0, result.stderr)
        upgrade_index = next(i for i, call in enumerate(calls) if call[:2] == ["helm", "upgrade"])
        upgrade = calls[upgrade_index]
        self.assertEqual(upgrade[upgrade.index("--version") + 1], "2026.2.1")
        self.assertIn("--reuse-values", upgrade)
        self.assertEqual(upgrade[upgrade.index("--set") + 1], "searchNodes.replicaCount=0")
        self.assertIn("--wait=false", upgrade)
        wait_index = next(i for i, call in enumerate(calls) if call[0] == "kubectl" and "wait" in call)
        self.assertLess(upgrade_index, wait_index)
        self.assertIn("app=sonarqube-dce-search,release=sonarqube", calls[wait_index])
        final_state = json.loads((self.directory / "state.json").read_text())
        self.assertEqual(final_state["pods"], 0)
        self.assertEqual(final_state["search"]["spec"]["replicas"], 0)
        self.assertEqual(final_state["search"]["spec"]["template"], self.state["search"]["spec"]["template"])
        self.assertFalse(any("delete" in call or "scale" in call for call in calls))

    def test_fresh_install_and_same_major_do_not_stop_search(self):
        for image, target in (
            (None, "2026.5.5"),
            ("sonarqube:2026.2.1-datacenter-search", "2026.3.0"),
            ("sonarqube:2026.4.1-datacenter-search", "2026.5.5"),
            ("sonarqube:2026.5.5-datacenter-search", "2027.1.0"),
        ):
            with self.subTest(image=image, target=target):
                self.state["releases"] = [] if image is None else [{
                    "name": "sonarqube", "chart": "sonarqube-dce-2026.2.1",
                    "status": "deployed", "app_version": "2026.2.1",
                }]
                if image:
                    self.state["search"]["spec"]["template"]["spec"]["containers"][0]["image"] = image
                result, calls = self.run_preparation(target)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(any(call[:2] == ["helm", "upgrade"] for call in calls))

    def test_search_container_lookup_ignores_sidecars(self):
        self.state["search"]["spec"]["template"]["spec"]["containers"].insert(
            0, {"name": "metrics", "image": "example.test/metrics:1.0"}
        )
        result, calls = self.run_preparation()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any(call[:2] == ["helm", "upgrade"] for call in calls))

    def test_interrupted_scale_down_resumes_wait_without_another_upgrade(self):
        self.state["search"]["spec"]["replicas"] = 0
        self.state["releases"][0]["status"] = "failed"
        result, calls = self.run_preparation()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(call[:2] == ["helm", "upgrade"] for call in calls))
        self.assertTrue(any(call[0] == "kubectl" and "wait" in call for call in calls))

    def test_unknown_images_pending_operations_and_pvc_deletion_fail_before_mutation(self):
        for invalid in ("image", "pending", "retention", "downgrade", "partial_upgrade"):
            with self.subTest(invalid=invalid):
                self.setUp()
                if invalid == "image":
                    self.state["search"]["spec"]["template"]["spec"]["containers"][0]["image"] = "sonarqube:custom"
                elif invalid == "pending":
                    self.state["releases"][0]["status"] = "pending-upgrade"
                elif invalid == "retention":
                    self.state["search"]["spec"]["persistentVolumeClaimRetentionPolicy"] = {"whenScaled": "Delete"}
                elif invalid == "downgrade":
                    self.state["search"]["spec"]["template"]["spec"]["containers"][0]["image"] = "sonarqube:2026.5.5-datacenter-search"
                else:
                    self.state["releases"][0]["app_version"] = "2026.5.5"
                result, calls = self.run_preparation("2026.3.0" if invalid == "downgrade" else "2026.5.5")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Search upgrade preparation failed", result.stderr)
                self.assertFalse(any(call[:2] == ["helm", "upgrade"] for call in calls))

    def test_cli_failures_block_preparation(self):
        for failure in ("aws", "list", "kubectl", "upgrade", "wait"):
            with self.subTest(failure=failure):
                self.setUp()
                self.state["failure"] = failure
                result, calls = self.run_preparation()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("simulated", result.stderr)
                self.assertNotIn("Terraform can now upgrade", result.stdout)
                if failure in ("aws", "list", "kubectl"):
                    self.assertFalse(any(call[:2] == ["helm", "upgrade"] for call in calls))

    def test_changed_image_or_remaining_pods_blocks_target_upgrade(self):
        for fault in ("change_image", "keep_pods"):
            with self.subTest(fault=fault):
                self.setUp()
                self.state[fault] = True
                result, _ = self.run_preparation()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Search upgrade preparation failed", result.stderr)
                self.assertNotIn("Terraform can now upgrade", result.stdout)
