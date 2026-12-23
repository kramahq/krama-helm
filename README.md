# krama-helm

Helm chart for the [Krama](https://github.com/kramahq/krama) server.

This repository is the home of the chart. Krama is alpha software: expect the chart and its values to change.

Guides: [Run on Kubernetes](https://docs.krama.allsrc.dev/docs/install/kubernetes) in the Krama docs.

## Contents

- [What the chart installs](#what-the-chart-installs)
- [Install](#install)
- [Prerequisites](#prerequisites)
- [Secrets the chart expects](#secrets-the-chart-expects)
- [Two ways to run: standalone and sandboxed](#two-ways-to-run-standalone-and-sandboxed)
- [Sandboxed runners and the RBAC they need](#sandboxed-runners-and-the-rbac-they-need)
- [Values reference](#values-reference)
- [Checks you can run without a cluster](#checks-you-can-run-without-a-cluster)
- [Upgrade notes](#upgrade-notes)
- [Versions](#versions)

## What the chart installs

One chart, `charts/krama`. It installs the Krama server: the control plane and the web app. The server listens on port
4747 and keeps its data under `/data`.

Always:

| Object | Notes |
| --- | --- |
| Deployment | One container, `krama`. Runs as user 10001, non-root, read-only root file system, all capabilities dropped. Volumes: `/data` (the data volume), `/home/krama` and `/tmp` (both `emptyDir`). Probes: `/healthz` (started, alive) and `/readyz` (ready). |
| Service | Port 4747 by default. Type `ClusterIP`, or `NodePort` with a fixed node port. |
| ServiceAccount | Created unless `serviceAccount.create` is false. The pod mounts its token, because the server needs it to talk to the Kubernetes API. |
| PersistentVolumeClaim `<name>-data` | When `persistence.enabled` is true and no `persistence.existingClaim` is set. |

Only in some configurations:

| Object | Rendered when |
| --- | --- |
| PodDisruptionBudget | `replicaCount` is above 1 and `podDisruptionBudget.enabled` is true. |
| ClusterRole `<name>-provisioner`, ClusterRole `<name>-sandbox-manager`, ClusterRoleBinding `<name>-provisioner` | `provisioner.enabled` and `rbac.create` are true. |
| ClusterRoleBinding `<name>-sandbox-manager` | The above, and `rbac.scope` is `cluster`. |
| ValidatingAdmissionPolicy and binding `<name>-provisioner-scope` | The above, `rbac.scope` is `perNamespace` and `admissionPolicy.enabled` is true. |
| Two PriorityClasses (cluster-scoped) | `provisioner.enabled` and `provisioner.priorityClasses.create` are true. |
| RuntimeClass (cluster-scoped) | `runtimeClass.create` is true. |

`<name>` is the release name, or `fullnameOverride` when set. A release name that does not contain `krama` gets
`-krama` added.

The chart does not install an Ingress, a database, the agent-sandbox controller or any node. Bring those yourself.

## Install

The chart is installed from a checkout. No chart registry is published yet.

No versioned server image is published yet either, so set `image.tag` to a published build. The builds of
`ghcr.io/kramahq/server` are tagged by the Krama commit they came from.

A single server with agents running inside it (standalone), for trying Krama:

```sh
git clone https://github.com/kramahq/krama-helm
helm install krama krama-helm/charts/krama -n krama-system --create-namespace \
  --set provisioner.enabled=false \
  --set image.tag=standalone-sha-a208a774a3d7189cd9b1e9101c88c3eb628b64f4
```

For one sandbox per run, leave `provisioner.enabled` on and set `provisioner.runnerImage`. The runner image is not
published for anonymous pulls yet: build it from
[`deploy/images/runner`](https://github.com/kramahq/krama/tree/main/deploy/images/runner) in the Krama repository and push
it to a registry your nodes can pull from.

## Prerequisites

- Kubernetes 1.30 or later. The chart sets `kubeVersion: '>=1.30.0-0'`. The `ValidatingAdmissionPolicy` needs it.
- Helm 3.
- A StorageClass that can provision the data volume, or an existing claim. A cluster with no default StorageClass must
  name one in `persistence.storageClass`.
- For sandboxed runs only (`provisioner.enabled: true`):
  - a runner image that the nodes can pull, named in `provisioner.runnerImage`;
  - a RuntimeClass for gVisor (`gvisor`, handler `runsc`) or Kata, already present on the cluster or created by this chart
    with `runtimeClass.create`, and the runtime installed in containerd on the nodes that run sandboxes;
  - a CNI that enforces NetworkPolicy. If it does not, the sandbox network policies are silently ignored;
  - for `provisioner.mode: agent-sandbox`, the agent-sandbox controller and its CRDs. The runbook pins a version
    and says how to install it.
- For several replicas: a Postgres database, one identity key shared by every replica, and a volume every pod can write.

The full cluster preparation (gVisor, loading the runner image, agent-sandbox, node pools, first run) is in
[`deploy/kubernetes/RUNBOOK.md`](https://github.com/kramahq/krama/blob/main/deploy/kubernetes/RUNBOOK.md) in the Krama repository.

## Secrets the chart expects

The chart never creates a Secret and never holds a secret value. Every secret is a Secret that exists in the release's
namespace before the pod starts, and the chart refers to it by name. The values below are names only.

| Value | Secret key | Becomes | Needed when |
| --- | --- | --- | --- |
| `databaseUrl.existingSecret` | `databaseUrl.key` (default `url`) | `KRAMA_DATABASE_URL` | Several replicas. Absent: the server uses an embedded database in `/data`. |
| `identityKey.existingSecret` | `identityKey.key` (default `key`) | `KRAMA_IDENTITY_KEY` | Several replicas. Absent: the server writes a key file in `/data`. The key is 32 bytes, base64. |
| `metrics.tokenSecret.existingSecret` | `metrics.tokenSecret.key` (default `token`) | `KRAMA_METRICS_TOKEN` | `metrics.enabled` is true. The chart refuses to render without it. |
| `envFromSecrets` (a list of Secret names) | every key of each Secret | one environment variable per key | Optional. Use it for provider API keys: a key named `KRAMA_SECRET_<NAME>` becomes a secret the server holds for hosted agents. |
| `imagePullSecrets` | type `kubernetes.io/dockerconfigjson` | the pod's image pull secrets | The server image is in a private registry. |
| `provisioner.runnerImagePullSecrets` | names | `KRAMA_K8S_PULL_SECRETS` | The runner image is in a private registry. |

Notes:

- With one replica and no `databaseUrl` or `identityKey`, the database and the identity key both live on the data volume.
  Losing the volume loses both. The chart does not back them up.
- Keep the identity key outside the cluster as well. Without it, sealed values in the database cannot be read. To rotate it,
  follow `docs/identity-key.md` in the Krama repository (`KRAMA_IDENTITY_KEY` and `KRAMA_IDENTITY_KEY_PREVIOUS`).
- Provider keys for a standalone instance can also be added in the app, under Credentials.
- The one-time join token for a sandbox is made by the server at run time and held in a Secret in the sandbox's own
  namespace. You do not create it.
- `provisioner.runnerImagePullSecrets` names Secrets. The chart does not create them in the organisation namespaces the
  server makes.

## Two ways to run: standalone and sandboxed

**Standalone.** `provisioner.enabled: false`. The server runs agents as child processes inside its own container. The
image is the standalone image, which carries every agent backend. There is no isolation between agents and the server.
Suits a test instance or a small team. No runner image, no cluster RBAC, no admission policy. Give the pod room for the
agents (memory in `resources`, disk in `homeVolume`).

**Sandboxed.** `provisioner.enabled: true` (the chart default). The server uses the slim server image and starts one
sandbox per hosted run, from the runner image, in a namespace it creates per organisation. `provisioner.runnerImage` is
required: the chart refuses to render without it.

## Sandboxed runners and the RBAC they need

What the server does when a hosted run starts: it creates the organisation's namespace on first use (named
`<namespacePrefix>-<org>-<hash>`, labelled `krama.dev/managed=true`), sets up a ResourceQuota, a LimitRange and network
policies there, and creates the sandbox pod and a Secret with its one-time join token. The runner in the sandbox dials
back to the server. When the run ends, the pod and the Secret are removed.

The sandbox pod has no service-account token, runs non-root with a read-only root, and uses the RuntimeClass named in
`provisioner.runtimeClassName`. The namespace enforces the `restricted` Pod Security level.

The RBAC the chart creates, when `rbac.create` and `provisioner.enabled` are true:

**`rbac.scope: perNamespace` (the default)**

| Object | Rights |
| --- | --- |
| ClusterRole `<name>-provisioner`, bound cluster-wide to the server's ServiceAccount | `get`, `list`, `create` on namespaces (never update or delete). `get`, `list`, `create`, `update` on RoleBindings. `bind` on exactly one ClusterRole, `<name>-sandbox-manager`. |
| ClusterRole `<name>-sandbox-manager`, bound by a RoleBinding that the server makes in each organisation namespace | In that namespace only: pods (`get`, `list`, `create`, `update`, `delete`), secrets (`get`, `list`, `create`, `update`, `delete`), resourcequotas and limitranges (`get`, `list`, `create`, `update`), networkpolicies (`get`, `list`, `create`, `update`), poddisruptionbudgets (when `provisioner.autoscaling.protectClaimed`). With `mode: agent-sandbox` also `pods/exec` (`create`), Sandboxes (`get`, `list`, `create`, `delete`), SandboxTemplates and SandboxWarmPools (`get`, `list`, `create`, `update`) and SandboxClaims (`get`, `list`, `create`, `delete`). |
| ValidatingAdmissionPolicy `<name>-provisioner-scope` (`admissionPolicy.enabled`, on by default) | Denies the server any namespace not named `<prefix>-*` with the label `krama.dev/managed=true`. Denies any RoleBinding except one in such a namespace, to the sandbox role, for the server's own ServiceAccount. Without it, the right to create RoleBindings cluster-wide would let a compromised server bind itself into `kube-system`. |

**`rbac.scope: cluster`.** One extra ClusterRoleBinding gives the sandbox rights above in every namespace. That includes
reading every Secret in the cluster. The values file calls this suitable for a throwaway cluster only. The admission
policy is not rendered in this mode.

If your GitOps tool restricts which cluster-scoped kinds it may create, it must allow the kinds in the
table of what the chart installs: ClusterRole, ClusterRoleBinding, ValidatingAdmissionPolicy and its binding, PriorityClass
and, if used, RuntimeClass.

Sandboxes go on the nodes that can run them. Label and taint those nodes, then set `provisioner.nodeSelector` and
`provisioner.tolerations`, and set `runtimeClass.scheduling` so the cluster itself refuses to place a gVisor pod anywhere
else. Krama owns no nodes: a cluster autoscaler or Karpenter adds and removes them.

## Values reference

Defaults are from `charts/krama/values.yaml`. "Env" is the environment variable the template sets on the pod, where there
is one. Rendering fails (on purpose) in the cases listed under "Chart refuses".

### Server and Service

| Value | Default | What it does |
| --- | --- | --- |
| `replicaCount` | `1` | Control-plane replicas. Above 1 needs `databaseUrl`, `identityKey`, and a shared data volume. |
| `image.repository` | `ghcr.io/kramahq/server` | Server image repository. |
| `image.tag` | `''` | Image tag. Empty means the chart's `appVersion` (`0.1.0`). Pin a version or a digest. |
| `image.pullPolicy` | `IfNotPresent` | Pull policy. |
| `imagePullSecrets` | `[]` | Pull secrets for the server image. |
| `fullnameOverride` | `''` | Fixes the name of every object. |
| `publicUrl` | `''` | Address people and sandboxes use from outside (https, no trailing slash). Used in links the server hands out. Env: `KRAMA_PUBLIC_URL`. Empty on a test cluster reached by port-forward or node address. |
| `service.type` | `ClusterIP` | Service type. |
| `service.port` | `4747` | Service port. The container port is fixed at 4747. |
| `service.sessionAffinity` | `None` | `ClientIP` keeps a runner's reconnects on one replica. An optimisation, not needed for correctness. |
| `service.nodePort` | `null` | Node port (30000 to 32767) when the type is `NodePort`. |
| `env` | `{}` | Extra plain environment variables, name to value. |
| `envFromSecrets` | `[]` | Secrets whose keys all become environment variables. |
| `serviceAccount.create` | `true` | Create the ServiceAccount. |
| `serviceAccount.name` | `''` | Name to use. Empty means the full name. |
| `podAnnotations` | `{}` | Annotations on the pod. |
| `resources` | requests 250m CPU, 512Mi memory; limit 2Gi memory | Container resources. Raise them for a standalone instance that runs agents in the pod. |
| `nodeSelector` | `{}` | Node selector for the server pod. |
| `tolerations` | `[]` | Tolerations for the server pod. |
| `affinity` | `{}` | Affinity for the server pod. When empty and there are several replicas, a soft anti-affinity spreads them over nodes. |

### Storage and data

| Value | Default | What it does |
| --- | --- | --- |
| `persistence.enabled` | `true` | Use a PersistentVolumeClaim for `/data`. Off means an `emptyDir`, and data is lost with the pod. |
| `persistence.size` | `5Gi` | Requested size. Hibernated-run snapshots also live here. |
| `persistence.storageClass` | `''` | StorageClass name. Empty means the cluster default. |
| `persistence.existingClaim` | `''` | Use this claim instead of creating one. |
| `persistence.accessMode` | `ReadWriteOnce` | Needs `ReadWriteMany` for several replicas, unless `existingClaim` is set. |
| `databaseUrl.existingSecret` | `''` | Secret with the Postgres URL. Env: `KRAMA_DATABASE_URL`. Absent: an embedded database in `/data`. |
| `databaseUrl.key` | `url` | Key inside that Secret. |
| `identityKey.existingSecret` | `''` | Secret with the identity key. Env: `KRAMA_IDENTITY_KEY`. Absent: a key file in `/data`. |
| `identityKey.key` | `key` | Key inside that Secret. |
| `homeVolume.medium` | `Memory` | `emptyDir` medium for `/home/krama`. Use `null` for disk. |
| `homeVolume.sizeLimit` | `64Mi` | Size limit of that `emptyDir`. Standalone instances keep agent session files and caches here: give them disk and a larger limit. |

### Several replicas

| Value | Default | What it does |
| --- | --- | --- |
| `replicas.leaseSeconds` | `30` | How long a run's lease lasts without renewal. A dead replica's runs move after about this long. Env: `KRAMA_REPLICA_LEASE_SECONDS`. |
| `replicas.heartbeatSeconds` | `5` | How often a replica says it is alive. Env: `KRAMA_REPLICA_HEARTBEAT_SECONDS`. |
| `replicas.terminationGracePeriodSeconds` | `60` | Time a pod gets to hand over its runs on shutdown. |
| `podDisruptionBudget.enabled` | `true` | Render a PodDisruptionBudget. Only with more than one replica. |
| `podDisruptionBudget.minAvailable` | `1` | Replicas kept up during drains. |
| `spreadReplicas` | `true` | Soft anti-affinity across nodes. Only used with more than one replica and no `affinity`. |

With more than one replica the Deployment rolls (surge 1, none unavailable). With one, it uses `Recreate`, because the
data volume is ReadWriteOnce.

Chart refuses: `replicaCount` above 1 without `databaseUrl.existingSecret`, without `identityKey.existingSecret`, with
persistence off, or with a ReadWriteOnce volume that is not an `existingClaim`.

### Sandboxes (`provisioner`)

| Value | Default | What it does |
| --- | --- | --- |
| `provisioner.enabled` | `true` | Turn sandboxed runs on. False is the standalone setup. Env: `KRAMA_PROVISIONER=kubernetes`. |
| `provisioner.mode` | `pod` | `pod` (one Pod per run) or `agent-sandbox` (a Sandbox or a claim on a warm pool; needs the controller). Env: `KRAMA_K8S_MODE`. |
| `provisioner.runnerImage` | `''` | Runner image. Required when enabled. Pin a version or digest. Env: `KRAMA_RUNNER_IMAGE`. |
| `provisioner.runnerImagePullPolicy` | `IfNotPresent` | Pull policy of the runner image. Env: `KRAMA_K8S_IMAGE_PULL_POLICY`. |
| `provisioner.runnerImagePullSecrets` | `[]` | Pull secret names for the runner image. Env: `KRAMA_K8S_PULL_SECRETS`. |
| `provisioner.runtimeClassName` | `gvisor` | `gvisor`, `kata`, or `none`. `none` has no kernel isolation: for a throwaway test only. Env: `KRAMA_K8S_RUNTIME_CLASS`. |
| `provisioner.controlUrl` | `''` | Where sandboxes dial the server. Empty means this release's Service, `ws://<name>.<namespace>.svc:<port>/api/v1/runners/connect`. Env: `KRAMA_RUNNER_CONTROL_URL`. |
| `provisioner.hostedPacks` | `'*'` | `*` or a comma list of pack ids whose runs are hosted. Env: `KRAMA_HOSTED_PACKS`. |
| `provisioner.namespacePrefix` | `krama` | Organisation namespaces are `<prefix>-<org>-<hash>`. Also used by the admission policy. Env: `KRAMA_K8S_NAMESPACE_PREFIX`. |
| `provisioner.defaultConcurrentRuns` | `10` | Sandboxes an organisation may hold when its quota sets none. Env: `KRAMA_K8S_DEFAULT_CONCURRENT_RUNS`. |
| `provisioner.warmPoolSize` | `0` | Warm sandboxes kept per organisation (agent-sandbox mode). Env: `KRAMA_K8S_WARM_POOL`. |
| `provisioner.nodeSelector` | `{}` | Labels of the sandbox nodes. Env: `KRAMA_K8S_NODE_SELECTOR` (as `a=b,c=d`). |
| `provisioner.tolerations` | `''` | Taints the sandbox nodes carry, as `key=value:Effect,key:Effect`. Env: `KRAMA_K8S_TOLERATIONS`. |
| `provisioner.priorityClasses.create` | `true` | Create the two PriorityClasses. |
| `provisioner.priorityClasses.active` | name `krama-sandbox-active`, value `1000` | Class for a pod that holds a run. |
| `provisioner.priorityClasses.warm` | name `krama-sandbox-warm`, value `-5` | Class for warm-pool pods. They never preempt anything. Keep the value above the autoscaler's expendable-pods cutoff (default -10), or warm pods will not make nodes grow ahead of demand. |
| `provisioner.classes` | `''` | Named resource sets, `name:cpus:memoryMb[:workspaceMb]`, comma separated. Env: `KRAMA_K8S_CLASSES`. |
| `provisioner.defaultClass` | `''` | Class for organisations that have none. Env: `KRAMA_K8S_DEFAULT_CLASS`. |
| `provisioner.sandbox.cpus` | `''` | Default CPUs per sandbox. Env: `KRAMA_SANDBOX_CPUS`. Empty keeps the server's own default. |
| `provisioner.sandbox.memoryMb` | `''` | Default memory (MiB). Env: `KRAMA_SANDBOX_MEMORY_MB`. |
| `provisioner.sandbox.pids` | `''` | Default process limit. Env: `KRAMA_SANDBOX_PIDS`. |
| `provisioner.sandbox.lifetimeSec` | `''` | Default maximum lifetime (seconds). Env: `KRAMA_SANDBOX_LIFETIME_SEC`. |

### Warm pool autoscaling (`provisioner.autoscaling`)

| Value | Default | What it does |
| --- | --- | --- |
| `enabled` | `true` | Size warm pools from demand. Only has an effect in `agent-sandbox` mode; in `pod` mode it only reports. Env: `KRAMA_POOL_AUTOSCALE`. |
| `windowMinutes` | `10` | Window of runs it looks at. |
| `leadMinutes` | `3` | Minutes of demand kept ready. |
| `cap` | `10` | Upper bound per pool. |
| `scaleDownMinutes` | `5` | Low demand must last this long before a pool shrinks. |
| `intervalSeconds` | `15` | How often the controller runs. One replica does it at a time. |
| `protectClaimed` | `true` | Make a PodDisruptionBudget in each organisation namespace so a pod claimed from a warm pool is not preempted or drained. A node drain then waits for its runs. Env: `KRAMA_K8S_PROTECT_CLAIMED`. |

### Dense tier (`provisioner.dense`)

Off by default. One long-lived sandbox per organisation hosts many of its runs as separate processes. It trades isolation
between that organisation's own runs for start-up time and cost.

| Value | Default | What it does |
| --- | --- | --- |
| `enabled` | `false` | Turn the tier on. Env: `KRAMA_K8S_DENSE`. |
| `runsPerPod` | `8` | Runs in each dense pod. |
| `pods` | `1` | Pods per organisation. At most 8. Chart refuses a larger value. |
| `orgs` | `'*'` | `*` or a comma list of organisation ids that may choose it. |
| `cpus` | `''` | CPUs of a dense pod. Empty: half of the sandbox default times `runsPerPod`. |
| `memoryMb` | `''` | Memory of a dense pod. Empty: sandbox default times `runsPerPod`. |

### What a sandbox may reach (`provisioner.egress`)

Everything not listed is denied, except DNS and this server. The cloud metadata address is never allowed.

| Value | Default | What it does |
| --- | --- | --- |
| `internetPorts` | `'443'` | Ports open to the public internet (never private ranges). Empty: none. Env: `KRAMA_K8S_EGRESS_INTERNET_PORTS`. |
| `cidrs` | `''` | Allowed addresses, `203.0.113.0/24@443+22`, comma separated. Env: `KRAMA_K8S_EGRESS`. |
| `hosts` | `''` | Allowed hosts, `api.example.com@443`, comma separated. Resolved to addresses when a namespace is set up and every ten minutes. Env: `KRAMA_K8S_EGRESS_HOSTS`. |
| `dnsCidrs` | `''` | Cluster DNS addresses, when DNS is not CoreDNS in `kube-system`. Env: `KRAMA_K8S_DNS_CIDRS`. |

The chart also sets `KRAMA_K8S_CONTROL_NAMESPACE` and `KRAMA_K8S_CONTROL_LABELS` so the policy allows exactly this
release's pods.

### RBAC, policy, RuntimeClass, metrics

| Value | Default | What it does |
| --- | --- | --- |
| `rbac.create` | `true` | Create the ClusterRoles and bindings. Only when `provisioner.enabled`. |
| `rbac.scope` | `perNamespace` | `perNamespace` or `cluster`. See above. |
| `admissionPolicy.enabled` | `true` | Render the ValidatingAdmissionPolicy. Only with `perNamespace`. |
| `runtimeClass.create` | `false` | Create the RuntimeClass. Leave off when the cluster already has one. |
| `runtimeClass.name` | `gvisor` | Name of the RuntimeClass to create. |
| `runtimeClass.handler` | `runsc` | Its containerd handler. |
| `runtimeClass.scheduling` | `{}` | `nodeSelector` and `tolerations` the cluster adds to every pod that names the class. |
| `metrics.enabled` | `false` | Serve Prometheus metrics at `/metrics`. Env: `KRAMA_METRICS`. The figures name organisations, so the scraper needs a token. |
| `metrics.tokenSecret.existingSecret` | `''` | Secret with the bearer token. Required when metrics are on. |
| `metrics.tokenSecret.key` | `token` | Key inside that Secret. |

`rbac.scope: perNamespace` also sets `KRAMA_K8S_BIND_CLUSTER_ROLE` and `KRAMA_K8S_SERVICE_ACCOUNT` on the pod. The chart
sets `KRAMA_K8S_OWNER` to `<namespace>-<release>`, the label that keeps two servers on one cluster apart.

Chart refuses: `provisioner.enabled` without `provisioner.runnerImage`; `metrics.enabled` without a token Secret.

## Checks you can run without a cluster

These render or lint locally and touch no cluster:

```sh
helm lint charts/krama --set provisioner.enabled=false
helm lint charts/krama --set provisioner.runnerImage=ghcr.io/kramahq/runner:example
helm template krama charts/krama --set provisioner.enabled=false
helm template krama charts/krama -f path/to/an-environment-values.yaml
```

`helm lint` prints one informational line, `icon is recommended`. It is not a failure. No automated check runs on pull
requests in this repository yet.

## Upgrade notes

- **One replica restarts with downtime.** The strategy is `Recreate`: the old pod stops before the new one starts, because
  the data volume is ReadWriteOnce. Expect a short outage. The startup probe allows up to 300 seconds (60 tries, 5 seconds
  apart) because starting includes the database migrations.
- **Several replicas roll without downtime.** One new pod is started first, and none is taken down early.
- **Migrations run at start.** The server runs its database migrations when it starts. Whether a migration can be undone
  by going back to the older image, and whether a backup is taken first, is not recorded in this repository.
- **Chart 0.1.1 (`enableServiceLinks: false`).** The pod template changed, so the pod is replaced on the upgrade.
- **Chart 0.1.2 (`homeVolume`).** The default is the old behaviour (64 Mi, in memory). Nothing changes unless you set it.
  Changing `homeVolume` replaces the pod.
- **Changing `rbac.scope`** swaps the RoleBinding model. Namespaces the server already made keep their RoleBinding. How an
  existing install is moved between scopes is not recorded here.
- **Do not change `provisioner.namespacePrefix` on a live install.** The admission policy and the existing namespaces
  would no longer agree.
- **Identity key.** Never replace it by editing the Secret alone. Use the rotation steps in `docs/identity-key.md` in the
  Krama repository.
- **Image tags.** Change `image.tag` to move to another build.

## Versions

The chart's `version` is in `charts/krama/Chart.yaml`. `appVersion` is the Krama release the chart was written for.
Released chart versions are tagged `chart-<version>` in this repository. License: Apache 2.0.
