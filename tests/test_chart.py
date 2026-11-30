import base64
import json
import os
from itertools import product
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]


class ChartContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        cls.directory = Path(cls.temp.name)
        subprocess.run(
            [
                "helm", "pull", "sonarqube-dce",
                "--repo", "https://SonarSource.github.io/helm-chart-sonarqube",
                "--version", os.environ.get("SONARQUBE_CHART_VERSION") or "2026.5.1004",
                "--untar", "--untardir", cls.temp.name,
            ],
            check=True,
        )
        cls.manifests = {}
        for mesh in (False, True):
            inputs = {
                "region": "us-east-1",
                "namespace": "sonarqube-dce",
                "domain": "sq.example.test",
                "certificate": "arn:aws:acm:us-east-1:123456789012:certificate/test",
                "alb_scheme": "internet-facing",
                "database_host": "database.example.test",
                "database_name": "sonarqube",
                "database_username": "sonarqube",
                "bucket": "test-agentic-artifacts",
                "app_role": "arn:aws:iam::123456789012:role/app",
                "orchestrator_role": "arn:aws:iam::123456789012:role/orchestrator",
                "vortex_role": "arn:aws:iam::123456789012:role/vortex",
                "app_service_account": "sonarqube-sonarqube-dce",
                "application_replicas": 3,
                "enable_istio": mesh,
                "enable_mcp": True,
                "enable_orchestrator": True,
                "enable_vortex": True,
                "enable_hunter": True,
                "enable_remediation": True,
                "allowed_domains": [
                    "api.anthropic.com",
                    "test-agentic-artifacts.s3.us-east-1.amazonaws.com",
                ],
            }
            cls.manifests[mesh] = cls.render(inputs, mesh)
        cls.inputs = inputs

    @classmethod
    def render(cls, inputs, mesh=False, kube_version="1.31.0", chart_path=None, search_replicas=None):
        template = ROOT / "templates/sonarqube-dce-values.yaml.tftpl"
        expression = f"base64encode(templatefile({json.dumps(str(template))}, {json.dumps(inputs)}))"
        result = subprocess.check_output(
            ["terraform", "console"], input=expression, text=True, cwd=cls.temp.name
        )
        values = base64.b64decode(json.loads(result))
        values_path = cls.directory / f"values-{mesh}.yaml"
        values_path.write_bytes(values)
        command = [
            "helm", "template", "sonarqube", str(chart_path or cls.directory / "sonarqube-dce"),
            "--namespace", "sonarqube-dce", "--kube-version", kube_version,
            "--api-versions", "keda.sh/v1alpha1",
            "--api-versions", "security.istio.io/v1",
            "--set", "agentKeda.assumeInstalled=true",
            "--values", str(values_path),
        ]
        if mesh:
            # Offline equivalent of the live-cluster Service lookup performed by Helm.
            command += ["--set", "istio.istiodClusterIP=10.100.0.10"]
        if search_replicas is not None:
            command += ["--set", f"searchNodes.replicaCount={search_replicas}"]
        rendered = subprocess.check_output(command, text=True)
        return [obj for obj in yaml.safe_load_all(rendered) if obj is not None]

    def test_feature_combinations_keep_enabled_runtimes_sandboxed(self):
        for vortex, hunter, remediation in product((False, True), repeat=3):
            with self.subTest(vortex=vortex, hunter=hunter, remediation=remediation):
                docs = self.render(dict(
                    self.inputs,
                    enable_istio=False,
                    enable_orchestrator=hunter or remediation,
                    enable_vortex=vortex or remediation,
                    enable_hunter=hunter,
                    enable_remediation=remediation,
                ))
                deployments = [obj for obj in docs if obj["kind"] == "Deployment"]
                property_lines = [
                    line
                    for obj in docs if obj["kind"] == "ConfigMap"
                    for value in obj.get("data", {}).values()
                    for line in value.splitlines()
                ]
                self.assertTrue(
                    f"sonar.vortex.enabled={str(vortex or remediation).lower()}" in property_lines,
                    "The effective Vortex switch must enable or disable its server-side API.",
                )
                components = {
                    obj["metadata"].get("labels", {}).get("app.kubernetes.io/component")
                    for obj in deployments
                }
                for component, enabled in (
                    ("agent-orchestrator", hunter or remediation),
                    ("vortex", vortex or remediation),
                    ("agent-runtime-hunter", hunter),
                    ("agent-runtime-remediation", remediation),
                ):
                    self.assertEqual(component in components, enabled)
                for obj in deployments:
                    pod = obj["spec"]["template"]
                    if pod["metadata"].get("labels", {}).get("sonarqube.agent/component") == "runtime":
                        self.assertEqual(pod["spec"]["runtimeClassName"], "gvisor")
                runtime_classes = [obj for obj in docs if obj["kind"] == "RuntimeClass"]
                self.assertEqual(len(runtime_classes), int(hunter or remediation))
                for runtime_class in runtime_classes:
                    self.assertEqual(runtime_class["handler"], "runsc")
                self.assertFalse(any(obj["kind"] == "DaemonSet" for obj in docs))

    def test_custom_database_reaches_app_and_orchestrator(self):
        docs = self.render(dict(
            self.inputs, enable_istio=False,
            database_name="sq_custom", database_username="sq_admin",
        ))
        expected_url = "jdbc:postgresql://database.example.test:5432/sq_custom?sslmode=require"
        app = next(
            obj for obj in docs if obj["kind"] == "Deployment"
            and obj["spec"]["template"]["metadata"].get("labels", {}).get("sonarqube.datacenter/type") == "app"
        )
        config_map_name = app["spec"]["template"]["spec"]["containers"][0]["envFrom"][0]["configMapRef"]["name"]
        jdbc = next(
            obj["data"] for obj in docs
            if obj["kind"] == "ConfigMap" and obj["metadata"]["name"] == config_map_name
        )
        self.assertEqual(jdbc["SONAR_JDBC_URL"], expected_url)
        self.assertEqual(jdbc["SONAR_JDBC_USERNAME"], "sq_admin")
        orchestrator = next(
            obj for obj in docs if obj["kind"] == "Deployment"
            and obj["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "agent-orchestrator"
        )
        env = {e["name"]: e for e in orchestrator["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertEqual(env["CORE_DB_JDBC_URL"]["value"], expected_url)
        self.assertEqual(env["CORE_DB_USERNAME"]["value"], "sq_admin")

    def test_mcp_service_connects_application_nodes_and_persistent_storage(self):
        for mesh, kube_version in product((False, True), ("1.31.0", "1.36.0")):
            with self.subTest(mesh=mesh, kube_version=kube_version):
                docs = self.render(dict(self.inputs, enable_istio=mesh), mesh, kube_version)
                deployments = [
                    obj for obj in docs if obj["kind"] == "Deployment"
                    and obj["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "mcp"
                ]
                self.assertEqual(len(deployments), 1)
                mcp = deployments[0]["spec"]["template"]
                self.assertEqual(mcp["spec"]["nodeSelector"]["sonar-role"], "core")
                service = next(
                    obj for obj in docs if obj["kind"] == "Service"
                    and obj["metadata"]["name"] == deployments[0]["metadata"]["name"]
                )
                self.assertEqual(service["spec"]["type"], "ClusterIP")
                for key, value in service["spec"]["selector"].items():
                    self.assertEqual(mcp["metadata"]["labels"][key], value)
                expected_url = f'http://{service["metadata"]["name"]}:{service["spec"]["ports"][0]["port"]}'
                app = next(
                    obj["spec"]["template"] for obj in docs if obj["kind"] == "Deployment"
                    and obj["spec"]["template"]["metadata"].get("labels", {}).get("sonarqube.datacenter/type") == "app"
                )
                env = {e["name"]: e for e in app["spec"]["containers"][0]["env"]}
                self.assertEqual(env["SONAR_MCP_ENABLED"]["value"], "true")
                self.assertEqual(env["SONAR_MCP_SERVERURL"]["value"], expected_url)
                volume = next(v for v in mcp["spec"]["volumes"] if v["name"] == "mcp-data")
                claim = next(
                    obj for obj in docs if obj["kind"] == "PersistentVolumeClaim"
                    and obj["metadata"]["name"] == volume["persistentVolumeClaim"]["claimName"]
                )
                self.assertEqual(claim["spec"]["storageClassName"], "gp3")
                mcp_env = {e["name"]: e for e in mcp["spec"]["containers"][0]["env"]}
                self.assertEqual(mcp_env["SONARQUBE_URL"]["value"], "http://sonarqube-sonarqube-dce:9000")

    def test_disabling_mcp_removes_its_workloads_and_connection_settings(self):
        docs = self.render(dict(self.inputs, enable_istio=False, enable_mcp=False))
        self.assertFalse(any(
            obj["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "mcp"
            for obj in docs
        ))
        app = next(
            obj for obj in docs if obj["kind"] == "Deployment"
            and obj["spec"]["template"]["metadata"].get("labels", {}).get("sonarqube.datacenter/type") == "app"
        )
        env = {e["name"] for e in app["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertNotIn("SONAR_MCP_ENABLED", env)
        self.assertNotIn("SONAR_MCP_SERVERURL", env)

    def workloads(self, mesh=False):
        for obj in self.manifests[mesh]:
            if obj["kind"] in ("Deployment", "StatefulSet", "Job", "DaemonSet"):
                yield obj, obj["spec"]["template"]
            elif obj["kind"] == "Pod":
                yield obj, obj

    def test_sandbox_has_no_credentials_and_only_proxy_egress(self):
        for mesh in (False, True):
            with self.subTest(mesh=mesh):
                docs = self.manifests[mesh]
                runtimes = [
                    (obj, pod) for obj, pod in self.workloads(mesh)
                    if pod["metadata"].get("labels", {}).get("sonarqube.agent/component") == "runtime"
                ]
                self.assertEqual(len(runtimes), 2)
                roles = {obj["metadata"]["name"]: obj for obj in docs if obj["kind"] == "ServiceAccount"}
                policies = {
                    obj["metadata"]["name"]: obj
                    for obj in docs
                    if obj["kind"] == "NetworkPolicy"
                }
                for obj, pod in runtimes:
                    spec = pod["spec"]
                    self.assertEqual(spec["runtimeClassName"], "gvisor")
                    self.assertEqual(spec["nodeSelector"]["sonar-role"], "agent-runtime")
                    self.assertEqual(pod["metadata"]["annotations"]["cluster-autoscaler.kubernetes.io/safe-to-evict"], "false")
                    self.assertFalse(spec["automountServiceAccountToken"])
                    sa = roles[spec["serviceAccountName"]]
                    self.assertNotIn("eks.amazonaws.com/role-arn", sa["metadata"].get("annotations", {}))
                    rules = policies[obj["metadata"]["name"]]["spec"]["egress"]
                    self.assertTrue(rules)
                    for rule in rules:
                        for destination in rule["to"]:
                            self.assertNotIn("ipBlock", destination)
                        self.assertTrue(all(port["port"] != 53 for port in rule.get("ports", [])))
                    allowed_apps = {
                        d.get("podSelector", {}).get("matchLabels", {}).get("app")
                        for rule in rules for d in rule["to"]
                    }
                    self.assertIn("sonarqube-dce-agent-egress-proxy", allowed_apps)
                    self.assertNotIn("sonarqube-dce-agent-orchestrator", allowed_apps)
                    if mesh:
                        self.assertIn("istiod", allowed_apps)
                    else:
                        self.assertEqual(allowed_apps, {"sonarqube-dce-agent-egress-proxy"})

    def test_restricted_pod_security(self):
        for mesh in (False, True):
            for obj, pod in self.workloads(mesh):
                with self.subTest(mesh=mesh, workload=obj["metadata"]["name"]):
                    spec = pod["spec"]
                    pod_security = spec.get("securityContext", {})
                    for key in ("hostNetwork", "hostPID", "hostIPC"):
                        self.assertFalse(spec.get(key, False))
                    self.assertFalse(any("hostPath" in v for v in spec.get("volumes", [])))
                    for container in spec.get("initContainers", []) + spec.get("containers", []):
                        sec = container.get("securityContext", {})
                        self.assertFalse(sec.get("privileged", False))
                        self.assertFalse(sec.get("allowPrivilegeEscalation", True))
                        self.assertTrue(sec.get("runAsNonRoot", pod_security.get("runAsNonRoot", False)))
                        self.assertIn("ALL", sec.get("capabilities", {}).get("drop", []))
                        self.assertIn(sec.get("seccompProfile", pod_security.get("seccompProfile", {})).get("type"), ("RuntimeDefault", "Localhost"))

    def test_persistent_search_and_app_cluster_wiring(self):
        workloads = list(self.workloads())
        search = next(obj for obj, pod in workloads if obj["kind"] == "StatefulSet")
        self.assertEqual(search["spec"]["replicas"], 3)
        pvc = search["spec"]["volumeClaimTemplates"][0]["spec"]
        self.assertEqual(pvc["storageClassName"], "gp3")
        self.assertEqual(pvc["resources"]["requests"]["storage"], "100Gi")
        affinity = search["spec"]["template"]["spec"]["affinity"]["podAntiAffinity"]
        rules = affinity["requiredDuringSchedulingIgnoredDuringExecution"]
        self.assertEqual({rule["topologyKey"] for rule in rules}, {"kubernetes.io/hostname", "topology.kubernetes.io/zone"})
        app = next(pod for obj, pod in workloads if pod["metadata"].get("labels", {}).get("sonarqube.datacenter/type") == "app")
        env = {e["name"]: e for e in app["spec"]["containers"][0]["env"]}
        self.assertEqual(env["SONAR_AUTH_JWTBASE64HS256SECRET"]["valueFrom"]["secretKeyRef"]["name"], "sonarqube-jwt-secret")
        self.assertEqual(env["SONAR_JDBC_PASSWORD"]["valueFrom"]["secretKeyRef"]["name"], "sonarqube-db-secret")

    def test_search_maintenance_preserves_images_and_persistent_claims(self):
        old_directory = self.directory / "old-chart"
        subprocess.run(
            [
                "helm", "pull", "sonarqube-dce",
                "--repo", "https://SonarSource.github.io/helm-chart-sonarqube",
                "--version", "2026.2.1",
                "--untar", "--untardir", str(old_directory),
            ],
            check=True,
        )
        for chart_path in (old_directory / "sonarqube-dce", self.directory / "sonarqube-dce"):
            with self.subTest(chart=chart_path):
                inputs = dict(
                    self.inputs, enable_istio=False, enable_mcp=False,
                    enable_orchestrator=False, enable_vortex=False,
                    enable_hunter=False, enable_remediation=False,
                )
                normal = self.render(inputs, chart_path=chart_path)
                paused = self.render(inputs, chart_path=chart_path, search_replicas=0)
                normal_search = next(obj for obj in normal if obj["kind"] == "StatefulSet")
                paused_search = next(obj for obj in paused if obj["kind"] == "StatefulSet")
                self.assertEqual(normal_search["spec"]["replicas"], 3)
                search_containers = [
                    container for container in normal_search["spec"]["template"]["spec"]["containers"]
                    if container["name"] == "sonarqube-dce-search"
                ]
                self.assertEqual(len(search_containers), 1)
                self.assertEqual(paused_search["spec"]["replicas"], 0)
                self.assertEqual(
                    paused_search["spec"]["volumeClaimTemplates"],
                    normal_search["spec"]["volumeClaimTemplates"],
                )
                self.assertEqual(
                    [c["image"] for c in paused_search["spec"]["template"]["spec"]["containers"]],
                    [c["image"] for c in normal_search["spec"]["template"]["spec"]["containers"]],
                )
                retention = paused_search["spec"].get("persistentVolumeClaimRetentionPolicy", {})
                self.assertEqual(retention.get("whenScaled", "Retain"), "Retain")

    def test_scaling_and_three_irsa_accounts(self):
        docs = self.manifests[False]
        irsa = [
            obj for obj in docs if obj["kind"] == "ServiceAccount"
            and "eks.amazonaws.com/role-arn" in obj["metadata"].get("annotations", {})
        ]
        self.assertEqual(len(irsa), 3)
        self.assertEqual(len({obj["metadata"]["annotations"]["eks.amazonaws.com/role-arn"] for obj in irsa}), 3)
        hpa = next(obj for obj in docs if obj["kind"] == "HorizontalPodAutoscaler")
        self.assertEqual((hpa["spec"]["minReplicas"], hpa["spec"]["maxReplicas"]), (2, 5))
        scaled = [obj for obj in docs if obj["kind"] == "ScaledObject"]
        self.assertEqual(len(scaled), 3)
        vortex = next(obj for obj in scaled if "vortex" in obj["metadata"]["name"])
        self.assertEqual((vortex["spec"]["minReplicaCount"], vortex["spec"]["maxReplicaCount"]), (3, 20))
        self.assertEqual(vortex["spec"]["triggers"][0]["metadata"]["aggregationType"], "sum")
        self.assertEqual(vortex["spec"]["triggers"][0]["metadata"]["aggregateFromKubeServiceEndpoints"], "true")
        self.assertFalse(any(obj["kind"] == "DaemonSet" for obj in docs))


class HelmOrdering(unittest.TestCase):
    def test_alb_cleanup_retains_nat_routes_and_platform_policy(self):
        graph = subprocess.check_output(
            ["terraform", "graph", "-type=plan"], cwd=ROOT, text=True
        )
        edges = {}
        for source, target in re.findall(r'"\[root\] ([^"]+)" -> "\[root\] ([^"]+)"', graph):
            edges.setdefault(source, set()).add(target)
        network_prerequisites = (
            "kubernetes_network_policy_v1.system (expand)",
            "module.vpc.aws_nat_gateway.this (expand)",
            "module.vpc.aws_route.private_nat_gateway (expand)",
            "module.vpc.aws_route.public_internet_gateway (expand)",
            "module.vpc.aws_route_table_association.private (expand)",
            "module.vpc.aws_route_table_association.public (expand)",
        )
        for consumer in ("helm_release.alb", "kubernetes_namespace_v1.sonarqube"):
            pending = [f"{consumer} (expand)"]
            reachable = set()
            while pending:
                node = pending.pop()
                if node not in reachable:
                    reachable.add(node)
                    pending.extend(edges.get(node, ()))
            prerequisites = network_prerequisites
            if consumer == "kubernetes_namespace_v1.sonarqube":
                prerequisites += ("helm_release.alb (expand)",)
            for prerequisite in prerequisites:
                with self.subTest(consumer=consumer, prerequisite=prerequisite):
                    self.assertTrue(
                        prerequisite in reachable,
                        f"{consumer} cleanup can lose its required dependency: {prerequisite}",
                    )

    def test_search_preparation_precedes_target_upgrade_after_platform_readiness(self):
        graph = subprocess.check_output(
            ["terraform", "graph", "-type=plan"], cwd=ROOT, text=True
        )
        edges = {}
        for source, target in re.findall(r'"\[root\] ([^"]+)" -> "\[root\] ([^"]+)"', graph):
            edges.setdefault(source, set()).add(target)
        for consumer, prerequisites in (
            ("helm_release.sonarqube (expand)", ("terraform_data.search_upgrade (expand)",)),
            ("terraform_data.search_upgrade (expand)", (
                "helm_release.alb (expand)", "helm_release.keda (expand)",
                "kubernetes_secret_v1.sonarqube (expand)",
            )),
        ):
            pending = [consumer]
            reachable = set()
            while pending:
                node = pending.pop()
                if node not in reachable:
                    reachable.add(node)
                    pending.extend(edges.get(node, ()))
            for prerequisite in prerequisites:
                with self.subTest(consumer=consumer, prerequisite=prerequisite):
                    self.assertIn(prerequisite, reachable)

    def test_service_charts_wait_for_load_balancer_webhook(self):
        graph = subprocess.check_output(
            ["terraform", "graph", "-type=plan"], cwd=ROOT, text=True
        )
        edges = {}
        for source, target in re.findall(
            r'"\[root\] (helm_release\.[a-z_]+) \(expand\)" -> '
            r'"\[root\] (helm_release\.[a-z_]+) \(expand\)"',
            graph,
        ):
            edges.setdefault(source, set()).add(target)
        for release in ("keda", "autoscaler", "istio_base"):
            with self.subTest(release=release):
                pending = [f"helm_release.{release}"]
                visited = set()
                while pending:
                    node = pending.pop()
                    if node == "helm_release.alb":
                        break
                    if node not in visited:
                        visited.add(node)
                        pending.extend(edges.get(node, ()))
                else:
                    self.fail(f"{release} can install Services before the ALB webhook is ready")


if __name__ == "__main__":
    unittest.main()
