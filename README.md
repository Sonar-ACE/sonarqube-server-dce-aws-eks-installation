# SonarQube DCE and agentic services on Amazon EKS

Fresh Kubernetes deployment; it does not modify or reuse the ECS or EC2 deployment's
Terraform state. All application, search and agent workloads run on EKS, not on
standalone Docker hosts. No infrastructure has been applied by creating these files.

## Repository contents

Commit the Terraform source, templates, scripts, tests, README, provider lock file
(`.terraform.lock.hcl`) and `terraform.tfvars.json.example`. Keep deployment-specific
`terraform.tfvars.json`, other variable-value files, Terraform state and backups,
saved plans, `.terraform/`, credentials and kubeconfigs local; `.gitignore`
excludes these. State and saved plans can contain generated database passwords
and signing secrets. Do not force-add ignored deployment files.

## Architecture

```text
Users / scanners -- HTTPS:443 --> AWS ALB (public or internal)
                                  |
                                  +-- HTTP:9000 --> DCE application pods (3)
                                                       |
                     +---------------------------------+-----------------+
                     |                                 |                 |
                 RDS PostgreSQL                Search StatefulSet    Agent Orchestrator
                 Multi-AZ, TLS                   3 AZs / 3 gp3 PVCs      |
                     ^                                 :9001/:9002      +-- Hunter runtimes
                     |                                                  +-- Remediation runtimes
                 Orchestrator                                           |
                                                                        +-- Squid HA --> LLM / S3
                     App pods <--> Vortex (3-20) <--> S3
```

- One VPC, three public ALB/NAT subnets, three shared private worker subnets and
  three isolated database subnets. No separate agent VPC or agent subnet.
- EKS private worker nodes have no public IPs, SSH keys or inbound SSH/RDP rules.
  The private API endpoint serves workers; public API access is restricted to the
  administrator/CI CIDRs you supply.
- Core nodes: `m7i.2xlarge`, 150 GiB encrypted gp3, desired 4 (min 3 / max 10).
  They run apps, controllers, MCP, orchestrator, Vortex and proxy.
- Search: **three separate single-AZ managed node groups**, each with one
  `m7i.2xlarge` (min 1 / max 2), 100 GiB root plus a distinct 100 GiB gp3
  data PVC per search pod. Hard hostname and zone anti-affinity preserves quorum.
  Node bootstrap sets sysctls and systemd/container limits, without privileged pods.
- Runtime nodes: `m7i.4xlarge`, 250 GiB encrypted gp3 (3000 IOPS / 250 MiB/s),
  desired 2 (min 2 / max 15). gVisor 20260706 is checksum-verified on the host.
  Labels and taints isolate runtime placement; the chart creates `RuntimeClass/gvisor`.
- PostgreSQL 17 (18 is configurable), fixed-performance `db.m7g.xlarge`, Multi-AZ,
  isolated subnets, forced TLS, KMS encryption, backups and storage autoscaling.
- Versioned, KMS-encrypted S3 artifacts. Three distinct IRSA roles for apps,
  orchestrator and Vortex; runtimes and proxy have **no IRSA role or AWS keys**.
  Runtimes access artifacts only through presigned URLs via the proxy.
- HPA: orchestrator 2-5 (Metrics Server installed). KEDA 2.20: Vortex 3-20,
  Hunter 2-25 and Remediation 2-25. Cluster Autoscaler controls all five ASGs.

**Cost:** the initial configuration creates nine EC2 workers, three NAT gateways,
a Multi-AZ database, EKS and an ALB. It is not a minimal-cost demonstration.

## Prerequisites and inputs

Use Terraform >=1.9, AWS CLI >=2.32 for `aws login`, kubectl compatible with the selected cluster
minor, Helm 3, Bash and jq. The AWS caller needs permissions for EKS, VPC, EC2,
IAM/IRSA, KMS, RDS, S3, Secrets Manager, ACM and Route53. The cluster
creator is granted cluster-admin; add stable administration roles with
`eks_admin_principal_arns` rather than relying solely on a short-lived creator role.
`eks_admin_role_name` also creates `<cluster_name>-<eks_admin_role_name>` with an
EKS cluster-admin access entry. Its trust delegates to the deploying AWS account;
callers must still have explicit IAM permission to assume it. Its ARN is available
as `eks_admin_role_arn`.

1. Copy `terraform.tfvars.json.example` to `terraform.tfvars.json`.
2. Set `domain_name` to an **existing public Route53 hosted zone** and `host_name`
   to the SonarQube DNS label. For example, `domain_name = "example.com"` plus
   `host_name = "sonarqube"` gives `https://sonarqube.example.com`.
   The zone must be in the deploying AWS account and publicly delegated.
3. Leave `eks_public_access_cidrs = []` to automatically allow the current
   Terraform runner's public IPv4 address as a single `/32`, discovered through
   `https://checkip.amazonaws.com`. Alternatively supply approved fixed VPN/CI
   CIDRs. Discovery failures stop planning; there is no world-open fallback.
   This controls **Terraform/kubectl access to the EKS API**, not browser/scanner
   access to SonarQube through its public HTTPS hostname.
4. If changing `aws_region`, also change all three availability zones.
5. Review instance sizes, service quotas, CIDR overlap, backups and IAM constraints
   before planning. The VPC must not overlap networks you need to connect.

### EKS management access

The example includes `"eks_public_access_cidrs": []` for automatic `/32`
discovery. To allow multiple administrators or a fixed VPN range, replace it
with explicit CIDRs in `terraform.tfvars.json`, for example:

```json
{
  "eks_public_access_cidrs": [
    "203.0.113.10/32",
    "198.51.100.0/24"
  ]
}
```

Replace these documentation-only addresses with your approved public/VPN IPs.
These are network allowlists; IAM/EKS authorization is still required.
SonarQube's public HTTPS domain is independent of this management allowlist.

Automatic discovery tracks the runner's address at each plan. Prefer explicit
stable CIDRs for shared production/CI administration. If your IP changes after
deployment, Kubernetes resource refresh can be blocked by the old allowlist:
an already-approved administrator must update EKS endpoint access through AWS
before Terraform can manage Kubernetes resources from the new address.

The AWS provider is pinned to 6.72.x, matching the working DCE EC2 installation's
native `aws login` support. No separate credential-process profile or credentials
in tfvars are needed. EKS module 21.30.2 supplies the compatible AWS 6.x resources;
the existing private node groups, host bootstrap and gVisor requirements are
preserved. After updating from the earlier AWS 5.x configuration, reinitialize
dependencies with `terraform init -upgrade` before planning.

Terraform discovers the hosted zone, requests an ACM HTTPS certificate in
`aws_region`, creates its DNS-validation CNAME and waits for issuance before
installing the SonarQube ingress. It then creates the hostname's ALB alias.
You do not supply a certificate ARN, hosted-zone ID, or autoscaler image tag.

The customer example follows the Enterprise EKS input names, with DCE sizing:

- `private_subnets` / `public_subnets`: three CIDRs each, ordered like the AZs.
  Leave empty to preserve the original derived worker/ALB subnet ranges. Database
  subnets remain isolated at `cidrsubnet(vpc_cidr, 8, 200..202)`. All subnet ranges
  must be inside the VPC and nonoverlapping, including those database subnets.
- `node_instance_types`: core/application nodes; `search_instance_types`:
  three dedicated search groups. The example deliberately keeps `m7i.2xlarge`,
  not the Enterprise example's undersized search-tier equivalent.
- `agent_node_instance_types` / `agent_node_desired_size`: sandbox worker types
  and initial count. DCE defaults remain `m7i.4xlarge` and two nodes. The count
  must fit the advanced `runtime_scaling` min/max (default 2-15); when omitted,
  `runtime_scaling.desired` is used. Do not copy a one-node evaluation size without
  explicitly reviewing the scaling bounds and workload capacity.
- `role_path`, `policy_path`, `iam_permissions_boundary`: IAM role paths, managed
  policy paths, and an optional boundary on cluster, worker, admin and IRSA roles.
  Inline policies have no separate IAM path. Empty paths mean `/`.
- `db_name` / `db_username`: used consistently by RDS, DCE and the orchestrator.
- `deletion_protection`: `true` protects RDS against deletion (the default and
  customer example); `false` permits deletion. Apply a change to this setting
  before running destroy. It does not disable final snapshots or S3 retention.
- `enable_mcp_server`: deploys the chart's hosted MCP server on core nodes with
  a gp3 data PVC and an internal ClusterIP Service. The chart configures every
  application node with `SONAR_MCP_ENABLED=true` and the shared Service URL, not
  localhost. MCP calls back to SonarQube through its internal Service; it needs
  no separate public ingress. The earlier configuration omitted this workload
  because the chart defaults `mcp.enabled` to false, even though SonarQube could
  report MCP enabled. After applying this addition, wait for the MCP pod to start
  and check its `/health` endpoint and SonarQube's MCP health status.
- `enable_vortex_analysis`, `enable_hunter_agent`, `enable_remediation_agent`:
  workload switches. Either runtime enables the orchestrator; Remediation also
  enables Vortex. With both runtimes disabled the sandbox node group is omitted.
  The effective Vortex switch also sets `sonar.vortex.enabled` on application
  nodes; configuring its URL alone leaves the Vortex API disabled and can cause
  Vortex connectivity checks to return 404 even while SonarQube is `UP`.
  Shared S3 storage, IRSA roles and bootstrap secrets are retained even when all
  features are off, preserving data and signing identity for later re-enablement.
- `agentic_bucket_name`: optional name of the bucket Terraform creates, not an
  existing bucket to adopt. Empty preserves the generated cluster/account name.
  `agent_egress_allowed_domains` controls proxy destinations; the bucket hostname
  is always added automatically.

The earlier input names `core_instance_types`, `runtime_instance_types` and
`llm_allowed_domains` are now `node_instance_types`, `agent_node_instance_types`
and `agent_egress_allowed_domains`. The local tfvars have been migrated without
changing their region, hostname, Kubernetes version or subnet CIDRs.
Advanced sizing and optional Istio inputs remain available in `variables.tf`.

Unlike the evaluation-oriented Enterprise example, this production deployment
does **not** expose `gvisor_installer_enabled`: nodes install runsc during host
bootstrap, the chart's privileged installer stays off, and every enabled runtime
uses `RuntimeClass/gvisor`. There is no unsandboxed fallback.

### Kubernetes and SonarQube versions

New clusters default to **Kubernetes 1.36**, also shown in the example. AWS lists
its standard-support end as **August 2027**; confirm current support dates in
your region before deployment. Existing local tfvars explicitly set to **1.31**
are unchanged by this default. EKS 1.31 reaches the end of extended support on
**November 25, 2026**.

Do **not** copy the new example's Kubernetes version over an existing 1.31
cluster. EKS requires sequential control-plane upgrades:
**1.31 -> 1.32 -> 1.33 -> 1.34 -> 1.35 -> 1.36**. Keep the MCP addition separate
from upgrades. Before each step, review EKS upgrade insights, supported version
skew, add-on versions and worker AMIs; plan and apply only one minor upgrade at a
time, then verify the control plane, nodes and workloads before proceeding.
Versions 1.32 and 1.33 remain in extended support, and 1.34's standard support
ends in December 2026, so these are intermediate steps rather than the target.
Matching Cluster Autoscaler images are selected from a verified, pinned map for
1.31-1.37, so customers cannot accidentally mismatch the two versions.

Set the SonarQube release using `"sonarqube_chart_version": "2026.5.1004"` in
`terraform.tfvars.json`. This **Helm chart version** selects **SonarQube Server
DCE 2026.5.4**, MCP **2026.5.1**, and the chart's compatible agent images together.
It is not a Kubernetes version or a raw SonarQube image tag. The example and
local configuration now show the existing pin explicitly; this does not change
the running SonarQube release.

Chart revisions can change Kubernetes templates, configuration or deployment
fixes without changing the SonarQube application version. Multiple charts can
therefore share one `appVersion`; an application version alone does not uniquely
select a deployment. Pin the exact chart and consult its `Chart.yaml` for the
corresponding application version rather than overriding app/search image tags
independently.

The MCP/agentic safeguard reads the selected chart's `appVersion` from the public
SonarQube chart index. **SonarQube 2026.5 and newer** may enable MCP, Vortex, Hunter
or Remediation; a plan for 2026.2 or 2026.4 fails if any feature is enabled. It
does not silently disable features or infer compatibility from the chart revision.
Missing chart metadata or an unavailable index also fails closed.
`sonarqube_app_version` exposes the resolved server version as a Terraform output.

To deliberately plan an older release, explicitly set all four switches to false:

```json
{
  "enable_mcp_server": false,
  "enable_vortex_analysis": false,
  "enable_hunter_agent": false,
  "enable_remediation_agent": false
}
```

Passing this version guard does not replace the chart-contract compatibility
checks for the rest of the deployment.
Chart **2026.2.1** has no MCP, orchestrator, Vortex or gVisor values and cannot
deploy this stack; older charts may silently ignore unknown feature settings.
Do not downgrade SonarQube against a database already migrated by a newer release.
Use a compatible chart and review application/database upgrade requirements.

`sonarqube_chart_version` and `alb_controller_chart_version` allow explicit chart
overrides. Unlike the reference's "latest" behavior, blank values use the tested
defaults: DCE **2026.5.1004** and ALB controller **1.14.0**. This prevents a blank
input from silently upgrading production. An explicit ALB chart override resolves
its application version from the AWS chart index and downloads that controller's
matching IAM policy. Re-run the chart-contract tests against any DCE chart override
using `SONARQUBE_CHART_VERSION=<version> python -m unittest discover -s tests -p test_chart.py`,
and review its values and compatibility before deploying.
The pinned SonarQube chart selects its own compatible 2026.5 images
(DCE 2026.5.4 with this chart version). Do not independently substitute Enterprise
images or copy the EC2 compose generator into Kubernetes.

### Elasticsearch-major upgrades

SonarQube 2026.3 and earlier use Elasticsearch 8; 2026.4 and later use
Elasticsearch 9. The chart intentionally rejects a rolling upgrade across that
boundary. Follow the chart's [major-upgrade procedure](https://github.com/SonarSource/helm-chart-sonarqube/tree/master/charts/sonarqube-dce#elasticsearch-8-to-9-upgrading-from-20263-or-earlier-to-20264-or-later):
plan downtime, back up the database, and check free PVC capacity before proceeding.
Do not destroy the deployment, delete search PVCs, or bypass
`searchNodes.skipEsMajorUpgradeCheck`.

The two search stages are **automatic during `terraform apply`**. Select the
target chart and desired features in `terraform.tfvars.json`; no temporary old
chart, disabled-feature flags or maintenance setting is needed.

Before Terraform updates the SonarQube Helm release,
`terraform_data.search_upgrade` runs [prepare-search-upgrade.sh](scripts/prepare-search-upgrade.sh):

1. Read the existing Helm release and the `sonarqube-dce-search` container's
   live search image (not a sidecar or the release name). Fresh installs and
   same-Elasticsearch-major upgrades do not stop search.
2. For an Elasticsearch 8 -> 9 transition, upgrade the **current** chart with
   its existing values and only `searchNodes.replicaCount=0`. Preserve its images,
   Helm history and search PVCs.
3. Wait up to ten minutes for all matching search pods to disappear. Only then
   let the Terraform-managed Helm release install the target chart, restore
   three search replicas, and perform normal readiness waiting.

This is an apply-time provisioner because the chart validates the live cluster
while rendering, before any Helm pre-upgrade hook could stop search. A plan
never runs this script or scales search down. The preparation runs when the
target chart, Helm values, cluster or script changes, not on every no-op apply.
The runner needs `aws`, `helm`, `kubectl`, `jq` and EKS management access. It uses
a temporary kubeconfig, leaving the runner's normal configuration unchanged.

The script fails on credential/API errors, pending Helm operations, unknown
custom search tags, PVC deletion-on-scale policies, remaining search pods or
Elasticsearch-major downgrades. It does not bypass the chart's upgrade check,
delete PVCs, destroy the release, or suppress failures. If preparation fails,
Terraform does not upgrade the target chart. If it already stopped search,
the application remains down until a successful retry; there is no unsafe
automatic rollback. A retry after an interrupted scale-down waits for any
remaining pods without repeating the scale-down upgrade.

For **2026.2.1 -> 2026.5.1007**, keep the target chart and desired agentic flags in
your JSON, back up the database, schedule downtime, and review/apply the plan.
A previous failed apply may already have changed AWS resources; review those
changes too. No backup or live deployment is performed merely by adding this code.

When new search pods are Ready, open `https://<your-host>/setup` and complete any
required SonarQube database upgrade. Helm may remain waiting for applications
and agents until SonarQube reports `UP`; complete setup from another browser
while the apply runs. Validate application, search and agent health, and
reanalyze projects. Indexes are rebuilt under `es9`; in-place rollback is
unsupported. Database setup and backups are still operator responsibilities.

### Initial planning

```bash
aws sts get-caller-identity
terraform init
terraform fmt -check -recursive
terraform validate
terraform plan -out=dce.tfplan
```

Only the owner should apply the reviewed saved plan when ready. Creating this
project does not run an apply, migrate data, register licenses or modify DNS in
another deployment.

Dependencies establish cluster/node groups and VPC CNI first, then strict-mode
network policies, other managed add-ons/controllers, and finally DCE and agents
after database, IAM and secrets are available. Providers use fresh
`aws eks get-token` exec authentication rather than a cached static token.
The runner must retain EKS API connectivity and AWS credentials throughout.

The AWS Load Balancer Controller Helm release waits for readiness before KEDA,
Cluster Autoscaler and optional Istio install their Services. Without this ordering,
the controller can register its admission webhooks before its pods are ready,
causing Service creation to fail with `no endpoints available`.
If KEDA was atomically uninstalled by this startup race, review a fresh plan and
retry the deployment; do not destroy the cluster or database to recover.

### Teardown ordering

The ALB controller depends on the **whole VPC module**, including NAT gateways,
default routes and subnet route-table associations, and on the platform network
policy. A reference to only the VPC/subnet IDs does not preserve those outbound
network dependencies during destruction. The DCE namespace also depends on the
ALB controller. DCE and its namespace are removed before the controller, and the
controller is removed before its networking, so remaining Ingress and
TargetGroupBinding finalizers can finish deleting AWS resources.

If Helm uninstall hangs with `ingress.k8s.aws/resources` and controller logs show
STS connection timeouts, inspect NAT gateways, default routes and route-table
associations. Increasing the Helm timeout does not restore network access.
If an older destroy already deleted that networking, this dependency fix cannot
repair the running operation: the owner must either restore controller access
for normal cleanup or explicitly clean up the AWS resources before removing
their Kubernetes finalizers. Do not blindly strip finalizers; that can orphan
load balancers, target groups and security groups. Search PVCs may remain after
StatefulSet removal; preserve them unless their data should be permanently lost.
For one-time orphan cleanup, remove a verified deleted target group's binding
while the controller exists; clearing a live binding's finalizer alone lets the
controller add it back. Do not force-finalize the namespace.

### RDS deletion protection and intentional destruction

The customer example explicitly includes `"deletion_protection": true`. Keep it
true for normal deployments. To permit intentional database deletion:

1. Change it to `"deletion_protection": false` in `terraform.tfvars.json`.
2. Run `terraform plan -out=disable-protection.tfplan`, review the plan, and apply
   it with `terraform apply disable-protection.tfplan`. Verify that RDS reports
   deletion protection disabled before proceeding.
3. Review `terraform plan -destroy`, then run `terraform destroy` when ready.

**Changing tfvars and immediately running destroy is not sufficient.** Terraform
destroy deletes using the live AWS protection setting; it does not first apply
configuration updates. No separate AWS CLI modification is needed in the normal
workflow, but the apply step is required by RDS.

If destruction has already partially completed, a normal apply may recreate
other deleted resources. Review the recovery plan before applying; do not
blindly rebuild the deployment just to change database protection.

Disabling protection does not skip the final database snapshot, purge S3 objects,
or disable other services' safeguards. Nonempty artifact buckets intentionally
require separate data-retention decisions. Re-enable protection for any deployment
you intend to retain.

This root deliberately uses typed Kubernetes resources and Helm, not
`kubernetes_manifest` resources requiring absent custom-resource schemas at the
first plan. Initial full planning/deployment still requires live AWS credentials;
mocked tests do not establish that AWS quotas, permissions or regional versions
are suitable. Some CI environments require infrastructure and Kubernetes stages
with separate state; do not bypass authentication errors with disabled validation
or broad credentials.

Helm does not wait for an Ingress address. The read-only `scripts/alb-address.sh`
waits up to ten minutes, using a temporary kubeconfig rather than overwriting
your current one, so outputs/DNS do not race ALB provisioning.

## Security and operations

The `sonarqube-dce` namespace enforces restricted Pod Security. Privileged
`initSysctl`, `initFs` and gVisor installer pods are disabled. The chart's legacy
Helm UI test Pod is also disabled because it does not meet that policy.
The key-derivation hook remains enabled, consuming `agentic-instance-secret`.

VPC CNI NetworkPolicy is enabled in **strict** mode. Runtime pods have only proxy
egress (and, with Istio, required control-plane traffic); they cannot use DNS,
EC2 IMDS, direct S3, direct orchestrator access or arbitrary Internet connections.
Squid allows the explicit LLM hostnames plus the regional virtual-hosted S3
bucket hostname. SCM access is performed by the orchestrator, not by opening
sandbox egress to SCM. Bedrock or other providers still require their own
SonarQube authentication/provider configuration; an allowlist is not a credential.

Trusted DCE workloads/controllers receive explicit connectivity policies to
operate under strict mode. These do **not** select the sandbox or proxy pods.
The database SG permits only port 5432 from the EKS worker SG. Runtime
NetworkPolicies provide the additional pod-level boundary within that SG.

AL2023 `nodeadm` can rewrite containerd configuration. Sandbox registration uses
a systemd `ExecStartPre` on containerd, handling TOML versions 2 and 3 on every
start. Kubelet is gated on successful gVisor installation, and unsupported
containerd configurations fail explicitly rather than silently running runc.
`nodeadm` starts containerd after cloud-init; bootstrap does not prematurely
restart it before the node configuration has been generated.

Bootstrap DB/JWT/monitoring/signing secrets are written to Secrets Manager and
Kubernetes by Terraform. **This is Terraform-managed synchronization, not a
continuous Secrets Manager rotation controller.** Preserve signing identity.
Do not rotate database or signing secrets out of band without coordinating
SonarQube, agent pods and RDS. Secret plaintext is present in Terraform state:
configure an encrypted, access-controlled remote backend before production use.
Never commit tfvars, state, saved plans or kubeconfigs.

Secrets Manager names use `${cluster_name}/${purpose}-` prefixes with
provider-generated suffixes. The name stays stable while its Terraform resource
exists; recreating a destroyed resource generates a new name, so an immediate
destroy/reapply does not collide with a previous secret's reserved name.
Kubernetes secret names and Terraform-managed secret values are unchanged.

Destroy schedules Secrets Manager deletion with a **30-day recovery window**;
it does not immediately erase the recoverable secret. Even forced deletion is
asynchronous, so fixed-name reuse is not a reliable destroy/reapply strategy.
Old secrets already scheduled for deletion can remain until their recovery
window expires without blocking the new deployment. Migrating an existing
fixed-name deployment creates replacement Secrets Manager resources using the
same Terraform-managed values; review that one-time replacement in the plan.

Search PVs use `Retain`, S3 is not force-deleted and RDS has deletion protection
plus a final snapshot. S3 versioning retains noncurrent objects; review retention
and cost independently of SonarQube's job housekeeping. Back up the database,
configuration and secrets and test restoration before accepting production data.

Runtime drain timeouts remain 44430 seconds for Hunter and 3630 for Remediation,
with `safe-to-evict=false`. This blocks normal Cluster Autoscaler eviction; it
**cannot guarantee** job survival during EC2 failures, manual deletions or EKS
managed node updates (whose drain limits differ). Schedule runtime upgrades in a
maintenance window after draining/completing jobs. Do not force updates past PDBs.

### Optional Istio

`enable_istio=true` installs Istio base, **Istio CNI**, and istiod 1.30.4 before
meshed workloads. CNI avoids privileged `istio-init` containers in the restricted
namespace. The chart's hand-authored runtime sidecars provide mTLS without sandbox
NET_ADMIN access. The KEDA operator is meshed so it can scrape strict-mTLS
orchestrator and Vortex endpoints; Kubernetes admission/metrics webhooks are not.
Application port 9000 is explicitly excluded from inbound interception because
the AWS ALB terminates HTTPS and forwards plaintext HTTP without a mesh identity.
Other chart-managed inter-pod mTLS policies are retained.

This is **sidecar-mode** Istio, not ambient mode. Revalidate the chosen Istio,
EKS AMI/kernel, VPC CNI and gVisor combination on a live cluster before production.
Offline Helm rendering cannot test injected pods, AWS networking or runtime isolation.

## Verification after the owner's deployment

```bash
aws eks update-kubeconfig --region us-east-1 --name sonarqube-dce
kubectl get nodes -L sonar-role,topology.kubernetes.io/zone,gvisor.enabled
kubectl get runtimeclass gvisor
kubectl -n sonarqube-dce get pods -o wide
kubectl -n sonarqube-dce get pvc
kubectl -n sonarqube-dce get ingress,hpa,scaledobjects,networkpolicies
kubectl -n sonarqube-dce describe scaledobjects
kubectl -n kube-system logs deployment/cluster-autoscaler --tail=100
terraform output verification_commands
```

Confirm three ready search pods in three different AZs with separate bound gp3
PVCs, ready application nodes, healthy ALB targets, healthy HPA/KEDA metrics,
and sandbox pods assigned to runtime nodes with `runtimeClassName: gvisor`.
Use Systems Manager/your approved node-management channel to check bootstrap logs
and `containerd` configuration; this project does not open SSH.

Open the HTTPS hostname, configure the DCE license and the respective agent
subscriptions/licenses, register the LLM provider key in the UI, and check
Administration/System for healthy agentic services and supported models. Submit
a real Hunter/Remediation/Vortex job and verify S3 results and completion before
declaring end-to-end success. Test that a sandbox cannot connect directly to an
unapproved destination and that approved traffic passes via Squid.

For failures, inspect events (`kubectl -n sonarqube-dce get events --sort-by=.lastTimestamp`),
pod logs, hook Jobs, controller logs and `kubectl describe` on pending pods/PVCs.
A failed Helm install is retained for diagnosis rather than automatically removed.

## Local checks (no deployment)

Use Terraform 1.15+ for the tests' plan-time mock overrides.

```bash
terraform validate
terraform test
python3 -m venv .venv
.venv/bin/pip install -r tests/requirements.txt
.venv/bin/python -m unittest discover -s tests -p 'test_*.py' -v
bash -n templates/search-bootstrap.sh templates/runtime-bootstrap.sh scripts/alb-address.sh
```

All Terraform test runs use `command = plan` with mocked cloud/Kubernetes/Helm
providers; they never create resources. Tests cover private tier placement,
disks, IRSA separation, optional Istio CNI and the real module dependency graph.
Python tests require Python >=3.11. Helm tests download the actual pinned DCE chart and render both mesh modes,
checking restricted security contexts, sandbox/proxy policies, secret references,
PVCs, scaling and role separation. Bootstrap tests check containerd v2/v3
registration, idempotency and fail-closed handling of an unsupported configuration.
Live node bootstrap, IAM and negative network
tests remain required after deployment; they are not replaced by these checks.
