# krama-helm

Helm chart for the [Krama](https://github.com/kramahq/krama) server.

This repository is the home of the chart. Krama is alpha software: expect the chart and its values to change.

Guides: [Run on Kubernetes](https://docs.krama.allsrc.dev/docs/install/kubernetes) in the Krama docs.

## Contents

- [What the chart installs](#what-the-chart-installs)
- [Install](#install)
- [Prerequisites](#prerequisites)
- [Secrets the chart expects](#secrets-the-chart-expects)
- [Configuration files](#configuration-files)
- [Expose the server](#expose-the-server)
- [Object storage](#object-storage)
- [Several replicas](#several-replicas)
- [Run it on a managed platform](#run-it-on-a-managed-platform)
- [Two ways to run: standalone and sandboxed](#two-ways-to-run-standalone-and-sandboxed)
- [Sandboxed runners and the RBAC they need](#sandboxed-runners-and-the-rbac-they-need)
- [Back up and restore](#back-up-and-restore)
- [Upgrade and roll back](#upgrade-and-roll-back)
- [Values reference](#values-reference)
- [Checks](#checks)
- [What has not been tested](#what-has-not-been-tested)
- [Versions](#versions)

## What the chart installs

One chart, `charts/krama`. It installs the Krama server: the control plane and the web app. The server listens on port
4747 and keeps its data under `/data`.

Always:

| Object | Notes |
| --- | --- |
| Deployment | One container, `krama`. Runs as user 10001, non-root, read-only root file system, all capabilities dropped. Volumes: `/data` (the data volume), `/home/krama` and `/tmp` (both `emptyDir`). Probes: `/healthz` (started, alive) and `/readyz` (ready). |
| Service | Port 4747 by default. Type `ClusterIP`, `NodePort` (with a fixed node port if you like) or `LoadBalancer`. |
| ServiceAccount | Created unless `serviceAccount.create` is false. The pod mounts its token, because the server needs it to talk to the Kubernetes API. |
| PersistentVolumeClaim `<name>-data` | When `persistence.enabled` is true and no `persistence.existingClaim` is set. Kept when the release is uninstalled, unless `persistence.keepOnUninstall` is false. |

Only in some configurations:

| Object | Rendered when |
| --- | --- |
| PodDisruptionBudget | `replicaCount` is above 1 and `podDisruptionBudget.enabled` is true. |
| ClusterRole `<name>-provisioner`, ClusterRole `<name>-sandbox-manager`, ClusterRoleBinding `<name>-provisioner` | `provisioner.enabled` and `rbac.create` are true. |
| ClusterRoleBinding `<name>-sandbox-manager` | The above, and `rbac.scope` is `cluster`. |
| ValidatingAdmissionPolicy and binding `<name>-provisioner-scope` | The above, `rbac.scope` is `perNamespace` and `admissionPolicy.enabled` is true. |
| Two PriorityClasses (cluster-scoped) | `provisioner.enabled` and `provisioner.priorityClasses.create` are true. |
| RuntimeClass (cluster-scoped) | `runtimeClass.create` is true. |
| Secret `<name>-identity`, ConfigMap `<name>-policy` | `config.identity.inline`, `config.policy.inline` are set. |
| Ingress, HTTPRoute | `ingress.enabled`, `httpRoute.enabled` are true. |
| NetworkPolicy | `networkPolicy.enabled` is true. |
| ServiceMonitor | `metrics.enabled` and `metrics.serviceMonitor.enabled` are true. |

`<name>` is the release name, or `fullnameOverride` when set. A release name that does not contain `krama` gets
`-krama` added.

The chart does not install a database, an object store, an ingress controller or Gateway, the agent-sandbox controller or any
node. Bring those yourself.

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
- For several replicas: a Postgres database, one identity key shared by every replica, and either a volume every pod can
  write or, with a server version that supports it, object storage.

The full cluster preparation (gVisor, loading the runner image, agent-sandbox, node pools, first run) is in
[`deploy/kubernetes/RUNBOOK.md`](https://github.com/kramahq/krama/blob/main/deploy/kubernetes/RUNBOOK.md) in the Krama repository.

## Secrets the chart expects

Every secret is a Secret that exists in the release's namespace before the pod starts, and the chart refers to it by name.
The values below are names only. The one Secret the chart can make holds `identity.json`, when you give that file inline; the
file names its credentials and does not contain them.

| Value | Secret key | Becomes | Needed when |
| --- | --- | --- | --- |
| `databaseUrl.existingSecret` | `databaseUrl.key` (default `url`) | `KRAMA_DATABASE_URL` | Several replicas. Absent: the server uses an embedded database in `/data`. |
| `identityKey.existingSecret` | `identityKey.key` (default `key`) | `KRAMA_IDENTITY_KEY` | Several replicas. Absent: the server writes a key file in `/data`. The key is 32 bytes, base64. |
| `accessToken.existingSecret` | `accessToken.key` (default `token`) | `KRAMA_TOKEN` | Object storage without a data volume. Absent: the server writes a token to `/data/token`. At least 16 characters. |
| `objectStore.s3.credentials.existingSecret` | `accessKeyIdKey`, `secretAccessKeyKey` (default: the names of the variables) | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | S3 without workload identity. |
| `objectStore.azure.connectionString.existingSecret` | `key` (default `connectionString`) | `KRAMA_AZURE_CONNECTION_STRING` | Azure Blob Storage without workload identity. |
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

## Configuration files

The server reads two JSON files at start. Give each inline, or name a Secret or ConfigMap of yours.

```yaml
config:
  identity: # sign-in with identity providers
    inline:
      connections:
        - id: idp_main
          orgId: org_local
          name: Example
          issuer: https://id.example.com
          clientId: krama
          clientAuth: client_secret_basic
          clientSecretEnv: OIDC_CLIENT_SECRET # the name of a variable, not the secret
          allowedDomains: [example.com]
  policy: # what the operator allows
    existingConfigMap: krama-policy # key: policy.json
envFromSecrets: [krama-oidc] # a Secret with the key OIDC_CLIENT_SECRET
```

- Inline `identity` becomes a Secret and inline `policy` a ConfigMap. The pod restarts when they change. After a change to an
  object of your own, run `kubectl rollout restart deployment/<name>`.
- A file you already have works too: `--set-file config.policy.inline=policy.json`.
- A file given here is used in place of `/data/identity.json` or `/data/policy.json`.
- Inline values are also stored in the Helm release, and in Git if your values are. Put credentials in Secrets of your own.
- For `private_key_jwt`, mount the key with `extraVolumes` and `extraVolumeMounts`, and name its path in `privateKeyFile`.

**A private certificate authority.** `customCA.existingConfigMap` (or `existingSecret`) names an object with a PEM file under
`customCA.key`, `ca.crt` by default. Node.js adds it to the authorities it trusts (`NODE_EXTRA_CA_CERTS`). git reads one
bundle in place of the system's, so an init container joins the image's bundle with yours and `GIT_SSL_CAINFO` names the
result; `customCA.git: false` leaves git alone. The server image must have
`/etc/ssl/certs/ca-certificates.crt`: the first published builds did not, and had no git either. The sandboxes are not covered: put the authority in the runner image.

**Anything else.** `extraEnv`, `extraEnvFrom`, `extraVolumes`, `extraVolumeMounts` and `initContainers` take what Kubernetes
takes and are added as they are.

## Expose the server

Set `publicUrl` to the https address people use, whichever way you expose the server.

```yaml
publicUrl: https://krama.example.com
ingress:
  enabled: true
  className: nginx
  annotations:
    nginx.ingress.kubernetes.io/proxy-read-timeout: '3600'
    nginx.ingress.kubernetes.io/proxy-send-timeout: '3600'
    nginx.ingress.kubernetes.io/proxy-body-size: 110m
    nginx.ingress.kubernetes.io/proxy-buffering: 'off'
  hosts: [{ host: krama.example.com }]
  tls: [{ secretName: krama-tls, hosts: [krama.example.com] }]
```

With the Gateway API, TLS ends at the Gateway's listener:

```yaml
publicUrl: https://krama.example.com
httpRoute:
  enabled: true
  parentRefs: [{ name: shared-gateway, namespace: gateways, sectionName: https }]
  hostnames: [krama.example.com]
  timeouts: { request: 0s, backendRequest: 0s } # none, if your controller supports the field
```

Runners hold a WebSocket open for as long as they are connected, and the app reads server-sent events the same way. What a
proxy in front must allow:

| Setting | Needed | Why |
| --- | --- | --- |
| WebSocket upgrade on `/api/v1/runners/connect` | yes | Runners and sandboxes connect there. |
| Idle timeout | above 60 seconds; 3600 is a good value | The server pings a WebSocket every 20 seconds and writes to an event stream every 15. |
| Longest time for one request or connection | none, or hours | Some load balancers end a connection after a fixed time however busy it is (30 seconds by default in some). Runners reconnect, but work in flight has to be reconciled each time. |
| Response buffering | off | Events reach the page late, or not at all, when they are collected first. |
| Largest request body | above 100 MB | The default upload limit, `KRAMA_MAX_UPLOAD_MB`. |

Annotation names differ per controller; the ones above are those of ingress-nginx. `/metrics`, when on, is reachable through
the same address and asks for its token.

For a load balancer without an ingress, set `service.type: LoadBalancer` with `service.annotations`,
`service.loadBalancerClass` and `service.loadBalancerSourceRanges`. The server speaks plain HTTP, so TLS must end in front of
it.

## Object storage

> **Needs a server version that supports object storage. None is released yet.** An older server ignores these settings without
> a word and writes to `/data`. With `persistence.enabled: false` that means its files are lost with the pod. Check the release
> notes of the version you run before you turn this on.

`objectStore` keeps the server's files in S3 or Azure Blob Storage in place of `/data`. The settings reach the server as
`KRAMA_OBJECT_STORE`, `KRAMA_OBJECT_STORE_PREFIX`, `KRAMA_S3_*` and `KRAMA_AZURE_*`. Credentials come from a Secret of yours,
or from workload identity when you name none. They are never in a ConfigMap or a plain value.

```yaml
# AWS S3 with a role for the service account
objectStore:
  type: s3
  s3: { bucket: my-krama, region: eu-central-1 }
serviceAccount:
  annotations: { eks.amazonaws.com/role-arn: 'arn:aws:iam::111122223333:role/krama' }
```

```yaml
# Cloudflare R2, with a key
objectStore:
  type: s3
  s3:
    bucket: my-krama
    region: auto
    endpoint: https://<account id>.r2.cloudflarestorage.com
    credentials: { existingSecret: krama-r2 } # keys AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY
```

```yaml
# Azure Blob Storage with workload identity
objectStore:
  type: azure
  azure: { accountUrl: 'https://myaccount.blob.core.windows.net', container: krama }
serviceAccount:
  annotations: { azure.workload.identity/client-id: <client id> }
podLabels: { azure.workload.identity/use: 'true' }
```

With `persistence.enabled: false`, `/data` is an `emptyDir` in each pod, or a volume made with the pod and deleted with it
(`persistence.perPod.enabled`). The chart then requires `databaseUrl`, `identityKey` and `accessToken` from Secrets, because
each of those otherwise lives in `/data`. Moving an existing install does not copy its files: see the server's documentation.

### SeaweedFS inside the cluster

[SeaweedFS](https://github.com/seaweedfs/seaweedfs) (Apache 2.0) speaks S3 and has a Helm chart of its own. Install it next to
Krama, as a release of its own, with the values in [`examples/`](examples), written for its chart 4.59.0:

```sh
NS=krama-system
ID=$(openssl rand -hex 10); KEY=$(openssl rand -hex 24)

# The key for Krama, and SeaweedFS's list of who may do what: this key, in this bucket.
kubectl -n $NS create secret generic krama-s3 \
  --from-literal=AWS_ACCESS_KEY_ID=$ID --from-literal=AWS_SECRET_ACCESS_KEY=$KEY
kubectl -n $NS create secret generic seaweedfs-s3 --from-literal=seaweedfs_s3_config='{"identities":[{"name":"krama",
  "credentials":[{"accessKey":"'$ID'","secretKey":"'$KEY'"}],
  "actions":["Read:krama","Write:krama","List:krama","Tagging:krama"]}]}'

helm install seaweedfs seaweedfs --repo https://seaweedfs.github.io/seaweedfs/helm --version 4.59.0 \
  -n $NS -f examples/seaweedfs-values.yaml
helm install krama charts/krama -n $NS -f examples/krama-seaweedfs.yaml
```

This runs one SeaweedFS pod on one volume, with no replication and plain HTTP inside the cluster. For data that matters, run
its components apart with replication, or use a managed store.

It is not a dependency of this chart, for these reasons. A dependency, even one switched off, has to be downloaded before the
chart renders from a checkout, and that would break installs that work today. SeaweedFS makes its buckets after the install, so
in one release Krama would start before its bucket exists. And the store holds your data: it should be upgraded and removed
when you decide, not when Krama is.

## Several replicas

What replicas share must be shared for real: the database, the identity key and the files.

```yaml
replicaCount: 3
databaseUrl: { existingSecret: krama-postgres }
identityKey: { existingSecret: krama-identity-key }
accessToken: { existingSecret: krama-token } # one token for all, whichever pod starts first
# Files, either on a volume every pod can write:
persistence: { accessMode: ReadWriteMany, storageClass: <one that can> }
# or in object storage, with a server version that supports it: persistence.enabled false, and objectStore as above.
topologySpreadConstraints: # a constraint without a labelSelector gets this release's
  - { maxSkew: 1, topologyKey: topology.kubernetes.io/zone, whenUnsatisfiable: ScheduleAnyway }
```

```sh
kubectl -n krama-system create secret generic krama-identity-key --from-literal=key="$(openssl rand -base64 32)"
kubectl -n krama-system create secret generic krama-token --from-literal=token="$(openssl rand -hex 24)"
```

A run is driven by one replica at a time, and a runner may connect to any of them. A replica that dies is replaced for its
runs after about `replicas.leaseSeconds`. The chart adds a PodDisruptionBudget, spreads the pods over nodes and rolls updates
with none unavailable. With server 0.1.0 an operation a client polls belongs to the replica that took it: set
`service.sessionAffinity: ClientIP` if you do that. Later versions answer for it from any replica, and with several replicas
they do not start a new installation without `accessToken`. More in [Several replicas](https://docs.krama.allsrc.dev/docs/admin/replicas).

To go from one replica to several, move to Postgres first. Krama does not move data out of the embedded database, so decide
before you have data you want to keep. If the first server wrote an identity key to `/data/identity.key`, put that same key in
the Secret, as base64: a new one is refused by the database.

## Run it on a managed platform

**Network policy.** `networkPolicy.enabled: true` limits the server's own pods. It needs a CNI that enforces NetworkPolicy.

| Direction | Allowed | Value |
| --- | --- | --- |
| In | port 4747, from anyone, or from the peers you name plus this server's sandboxes | `ingress.from` |
| Out | DNS in `kube-system` | `egress.dns` |
| Out | Postgres, port 5432, with `databaseUrl` | `egress.postgres` |
| Out | the Kubernetes API, ports 443 and 6443, with `provisioner.enabled` | `egress.kubernetesApi` |
| Out | object storage that is not on public https, at the port of its address | `egress.objectStore` |
| Out | public addresses on port 443: models, git, identity providers, S3 | `egress.internet` |
| Out | what you add | `egress.extra` |

```yaml
networkPolicy:
  enabled: true
  ingress:
    from: # everything that connects: the proxy, and the metrics scraper
      - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: ingress } }
  egress:
    postgres: { to: [{ ipBlock: { cidr: 10.20.0.0/24 } }] }
    kubernetesApi: { to: [{ ipBlock: { cidr: 10.0.0.1/32 } }], ports: [443] }
    extra:
      - to: [{ ipBlock: { cidr: 10.30.0.5/32 } }] # a git host inside the network
        ports: [{ port: 443, protocol: TCP }]
```

The Kubernetes API's address differs per cluster, so by default its rule allows ports 443 and 6443 to any address, private ones
included. Name the address to close that. Some workload identity comes from a link-local address on port 80 (EKS Pod Identity:
`169.254.170.23/32`), which needs an `extra` rule. The server connects to nothing else: sandboxes and runners dial in, and
replicas reach each other through Postgres. In a standalone install the agents run in this pod, so the policy is theirs too.

**OpenShift.** The platform picks the user and the group of a pod, so leave them out:

```yaml
podSecurityContext: { runAsUser: null, runAsGroup: null, fsGroup: null }
networkPolicy: # only if you use it
  egress: { dns: { to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: openshift-dns } } }], ports: [5353] } }
```

The rest of `podSecurityContext` and `securityContext` stays as it is: what you set is merged into the defaults.

**Prometheus.** The server has metrics at `/metrics`, behind a bearer token, because they name organisations. With the
Prometheus Operator:

```yaml
metrics:
  enabled: true
  tokenSecret: { existingSecret: krama-metrics }
  serviceMonitor: { enabled: true, labels: { release: kube-prometheus-stack } }
```

**Two releases on one cluster.** ClusterRoles, the admission policy and the PriorityClasses belong to the whole cluster. By
default they are named after the release alone, and the PriorityClasses have fixed names, so Helm refuses a second release with
`invalid ownership metadata`. In the new release, and only there:

```yaml
clusterScope: { uniqueNames: true } # <namespace>.<name>-provisioner, krama-sandbox-active.<namespace>.<name>, ...
provisioner:
  namespacePrefix: team-b # no other release's prefix, nor the start of one
```

The prefix matters as much as the names: the namespace of an organisation is named from the prefix and the organisation alone,
so two servers with one prefix would share it. The chart refuses the default prefix here, and refuses to rename the objects of
a release that is already installed. (Under a tool that renders without the cluster, such as Argo CD, it cannot see that, so
take care.) Create a RuntimeClass from one release only.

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

## Back up and restore

What to keep, by where it lives:

| What | Where | Without it |
| --- | --- | --- |
| The identity key | Secret `identityKey.existingSecret`, or `/data/identity.key` | **Sealed values in the database cannot be read again**: provider credentials, organisations' secrets, signing keys. The server refuses to start with another key. Keep a copy outside the cluster, apart from the database backup. |
| The database | Postgres, or `/data/db` | Everything the server knows. |
| Files | the object store, or `/data/orgs` | Artifacts, transcripts, installed packs, Studio repositories. |
| The access token | Secret `accessToken.existingSecret`, or `/data/token` | You can set a new one. |
| Your other Secrets and values | your secret manager and Git | You have to make them again. |

**Embedded database.** Everything is on the volume. Stop the server, then copy it or take a snapshot:

```sh
kubectl -n krama-system scale deployment/krama --replicas=0
kubectl -n krama-system wait --for=delete pod -l app.kubernetes.io/instance=krama --timeout=2m
# a VolumeSnapshot of krama-data, or your backup tool
kubectl -n krama-system scale deployment/krama --replicas=1
```

**Postgres.** Back up the database with its own tools (`pg_dump`, or the provider's point-in-time recovery), then the files.
In that order the files hold at least what the database names.

**Restore.** Make the namespace and the Secrets first, the identity key among them. Restore the database. Restore the volume to
a claim and name it in `persistence.existingClaim`. Install the chart with the image version the backup was made with, check
it, and upgrade after that.

**Uninstall.** The data claim stays (`persistence.keepOnUninstall`). Installing the same release name in the same namespace
takes it back. To delete the data: `kubectl -n krama-system delete pvc krama-data`. Argo CD keeps it too when the application
is deleted; to keep it from being pruned as well, add `persistence.annotations: { argocd.argoproj.io/sync-options: Prune=false }`.
The organisation namespaces the server made are not part of the release:
`kubectl get ns -l krama.dev/managed=true` lists them.

## Upgrade and roll back

1. Read the release notes of the server, and the notes for the chart version below.
2. Back up, with the identity key.
3. `helm upgrade krama charts/krama -n krama-system -f my-values.yaml`

Give your values again, or use `--reset-then-reuse-values`. `--reuse-values` keeps the old chart's defaults, so a value that
is new in this chart is missing and rendering fails.

- **One replica restarts with downtime.** The strategy is `Recreate`: the old pod stops before the new one starts, because
  the data volume is ReadWriteOnce. The startup probe allows up to 300 seconds, because starting includes the migrations.
- **Several replicas roll without downtime.** One new pod is started first, and none is taken down early.
- **Rolling back.** `helm rollback krama` puts back the objects and the image. It does not undo a database migration, and no
  migration in reverse exists, so an older server may not work with the newer database. To go back across a migration, stop the
  server, restore the backup and install the older version.
- **Changing `rbac.scope`** swaps the RoleBinding model. Namespaces the server already made keep their RoleBinding. How an
  existing install is moved between scopes is not recorded here.
- **Do not change `provisioner.namespacePrefix` or turn on `clusterScope.uniqueNames` on a live install.** The admission policy,
  the existing namespaces and the RoleBindings in them would no longer agree.
- **Identity key.** Never replace it by editing the Secret alone. Use the rotation steps in `docs/identity-key.md` in the
  Krama repository.

### Chart 0.2.0

With the values of 0.1.2 it renders the same objects under the same names, and the server's pod is not replaced. What changes:

- The data claim gets the annotation `helm.sh/resource-policy: keep`, so uninstalling no longer deletes it. Set
  `persistence.keepOnUninstall: false` for the old behaviour. To stop using the claim (`persistence.enabled: false`), upgrade
  with your old values first, so the claim has the annotation by then.
- The label `helm.sh/chart` names the new version.
- Values the chart does not know, and values of a wrong type, are now refused where they were ignored.

### Older charts

- **0.1.1 (`enableServiceLinks: false`).** The pod template changed, so the pod is replaced on the upgrade.
- **0.1.2 (`homeVolume`).** The default is the old behaviour (64 Mi, in memory). Changing `homeVolume` replaces the pod.

## Values reference

Defaults are from `charts/krama/values.yaml`. "Env" is the environment variable the template sets on the pod, where there
is one. Rendering fails (on purpose) in the cases listed under "Chart refuses".

### Server and Service

| Value | Default | What it does |
| --- | --- | --- |
| `replicaCount` | `1` | Control-plane replicas. Above 1 needs `databaseUrl`, `identityKey`, and a shared data volume or `objectStore`. |
| `image.repository` | `ghcr.io/kramahq/server` | Server image repository. |
| `image.tag` | `''` | Image tag. Empty means the chart's `appVersion` (`0.1.0`). Pin a version or a digest. |
| `image.pullPolicy` | `IfNotPresent` | Pull policy. |
| `imagePullSecrets` | `[]` | Pull secrets for the server image. |
| `fullnameOverride` | `''` | Fixes the name of every object. |
| `clusterScope.uniqueNames` | `false` | Put the namespace in cluster-scoped names, for a second release on one cluster. New releases only. |
| `publicUrl` | `''` | Address people and sandboxes use from outside (https, no trailing slash). Used in links the server hands out. Env: `KRAMA_PUBLIC_URL`. Empty on a test cluster reached by port-forward or node address. |
| `service.type` | `ClusterIP` | `ClusterIP`, `NodePort` or `LoadBalancer`. |
| `service.labels`, `service.annotations` | `{}` | Added to the Service. |
| `service.loadBalancerClass`, `service.loadBalancerSourceRanges` | empty | For type `LoadBalancer`. |
| `service.externalTrafficPolicy` | `''` | `Local` keeps the client's address. For `LoadBalancer` and `NodePort`. |
| `service.ipFamilyPolicy`, `service.ipFamilies` | empty | Dual stack. |
| `service.port` | `4747` | Service port. The container port is fixed at 4747. |
| `service.sessionAffinity` | `None` | `ClientIP` keeps a runner's reconnects on one replica. An optimisation, not needed for correctness. |
| `service.nodePort` | `null` | Node port (30000 to 32767) when the type is `NodePort`. |
| `env` | `{}` | Extra plain environment variables, name to value. |
| `envFromSecrets` | `[]` | Secrets whose keys all become environment variables. |
| `extraEnv`, `extraEnvFrom` | `[]` | EnvVar and EnvFromSource entries, as Kubernetes writes them. |
| `extraVolumes`, `extraVolumeMounts` | `[]` | Added to the pod and the server's container. |
| `initContainers` | `[]` | Run before the server, after the chart's own. |
| `serviceAccount.create` | `true` | Create the ServiceAccount. |
| `serviceAccount.name` | `''` | Name to use. Empty means the full name. |
| `serviceAccount.labels`, `serviceAccount.annotations` | `{}` | On the ServiceAccount the chart makes. For workload identity. |
| `podAnnotations`, `podLabels` | `{}` | On the pod. The two labels the chart selects by cannot be set. |
| `podSecurityContext` | user, group and fsGroup 10001, non-root, `RuntimeDefault` seccomp | Merged with what you set. `null` leaves a field out. |
| `securityContext` | no privilege escalation, read-only root, no capabilities | The same, for the container. |
| `priorityClassName` | `''` | An existing PriorityClass for the server's pod. |
| `resources` | requests 250m CPU, 512Mi memory; limit 2Gi memory | Container resources. Raise them for a standalone instance that runs agents in the pod. |
| `nodeSelector` | `{}` | Node selector for the server pod. |
| `tolerations` | `[]` | Tolerations for the server pod. |
| `affinity` | `{}` | Affinity for the server pod. When empty and there are several replicas, a soft anti-affinity spreads them over nodes. |
| `topologySpreadConstraints` | `[]` | A constraint without a `labelSelector` gets this release's. |

### Configuration files and certificates

| Value | Default | What it does |
| --- | --- | --- |
| `config.identity.inline` | `{}` | `identity.json`, as a map or JSON text. Goes into a Secret. Env: `KRAMA_IDENTITY_FILE`. |
| `config.policy.inline` | `{}` | `policy.json`, the same. Goes into a ConfigMap. Env: `KRAMA_POLICY`. |
| `config.<file>.existingSecret`, `.existingConfigMap` | `''` | An object of yours instead. Set one of the three. |
| `config.<file>.key` | `identity.json`, `policy.json` | The key in your object. |
| `customCA.existingSecret`, `customCA.existingConfigMap` | `''` | PEM certificates to trust as well. Env: `NODE_EXTRA_CA_CERTS`. |
| `customCA.key` | `ca.crt` | The key in it. |
| `customCA.git` | `true` | Make git trust them too. Env: `GIT_SSL_CAINFO`. |

### Exposure and network

| Value | Default | What it does |
| --- | --- | --- |
| `ingress.enabled` | `false` | Render an Ingress. |
| `ingress.className`, `.labels`, `.annotations`, `.tls` | empty | As in Kubernetes. |
| `ingress.hosts` | `[]` | `{ host, paths }`. Without `paths`: `/`, `Prefix`. |
| `httpRoute.enabled` | `false` | Render an HTTPRoute (needs the Gateway API's CRDs). |
| `httpRoute.parentRefs`, `.hostnames`, `.timeouts`, `.filters`, `.labels`, `.annotations` | empty | As in the Gateway API. `parentRefs` is required. |
| `networkPolicy.enabled` | `false` | Render a NetworkPolicy for the server. |
| `networkPolicy.ingress.from` | `[]` | Who may connect. Empty: anyone. |
| `networkPolicy.egress.enabled` | `true` | Limit outgoing traffic too. |
| `networkPolicy.egress.dns` | `kube-system`, port 53 | Where DNS runs. |
| `networkPolicy.egress.postgres`, `.kubernetesApi`, `.objectStore` | ports 5432; 443 and 6443; from the address | `to` (empty: any address) and `ports`. |
| `networkPolicy.egress.internet.ports` | `[443]` | Ports open to public addresses. |
| `networkPolicy.egress.extra` | `[]` | More egress rules. |

### Storage and data

| Value | Default | What it does |
| --- | --- | --- |
| `persistence.enabled` | `true` | Use a PersistentVolumeClaim for `/data`. Off means an `emptyDir`, and data is lost with the pod. |
| `persistence.size` | `5Gi` | Requested size. Hibernated-run snapshots also live here. |
| `persistence.storageClass` | `''` | StorageClass name. Empty means the cluster default. |
| `persistence.existingClaim` | `''` | Use this claim instead of creating one. |
| `persistence.accessMode` | `ReadWriteOnce` | Needs `ReadWriteMany` for several replicas, unless `existingClaim` is set or files are in object storage. |
| `persistence.keepOnUninstall` | `true` | Leave the claim when the release goes or stops using it. |
| `persistence.annotations` | `{}` | On the claim. |
| `persistence.emptyDir` | `{}` | The `emptyDir` used when `enabled` is false, for example with a `sizeLimit`. |
| `persistence.perPod.enabled` | `false` | With `enabled` false: a volume per pod, deleted with it, in place of the `emptyDir`. |
| `persistence.perPod.size`, `.storageClass` | `10Gi`, `''` | Of that volume. |
| `objectStore.type` | `''` | `s3` or `azure`. Empty: files on disk. Needs a server version that supports it. Env: `KRAMA_OBJECT_STORE`. |
| `objectStore.prefix` | `''` | A folder in the bucket or container. Env: `KRAMA_OBJECT_STORE_PREFIX`. |
| `objectStore.s3.bucket`, `.region`, `.endpoint` | `''` | Env: `KRAMA_S3_BUCKET`, `KRAMA_S3_REGION`, `KRAMA_S3_ENDPOINT`. |
| `objectStore.s3.forcePathStyle` | `false` | The bucket in the path. Env: `KRAMA_S3_FORCE_PATH_STYLE=1`. |
| `objectStore.s3.credentials` | empty | `existingSecret`, `accessKeyIdKey`, `secretAccessKeyKey`. Empty: workload identity. |
| `objectStore.azure.accountUrl`, `.container` | `''` | Env: `KRAMA_AZURE_ACCOUNT_URL`, `KRAMA_AZURE_CONTAINER`. |
| `objectStore.azure.connectionString` | empty | `existingSecret`, `key`. Empty: workload identity. |
| `accessToken.existingSecret`, `accessToken.key` | `''`, `token` | The administrator's access token. Env: `KRAMA_TOKEN`. Absent: a file in `/data`. |
| `databaseUrl.existingSecret` | `''` | Secret with the Postgres URL. Env: `KRAMA_DATABASE_URL`. Absent: an embedded database in `/data`. |
| `databaseUrl.key` | `url` | Key inside that Secret. |
| `identityKey.existingSecret` | `''` | Secret with the identity key. Env: `KRAMA_IDENTITY_KEY`. Absent: a key file in `/data`. |
| `identityKey.key` | `key` | Key inside that Secret. |
| `homeVolume.medium` | `Memory` | `emptyDir` medium for `/home/krama`. Use `null` for disk. |
| `homeVolume.sizeLimit` | `64Mi` | Size limit of that `emptyDir`. Standalone instances keep agent session files and caches here: give them disk and a larger limit. |

### Replica settings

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
persistence off and no `objectStore`, or with a ReadWriteOnce volume that is not an `existingClaim`. Also `objectStore` with
persistence off and any of `databaseUrl`, `identityKey` and `accessToken` missing.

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
| `metrics.serviceMonitor.enabled` | `false` | Render a ServiceMonitor that sends the token. Needs the Prometheus Operator's CRDs. |
| `metrics.serviceMonitor.labels`, `.interval`, `.scrapeTimeout`, `.relabelings`, `.metricRelabelings` | `30s`, others empty | Its settings. |

`rbac.scope: perNamespace` also sets `KRAMA_K8S_BIND_CLUSTER_ROLE` and `KRAMA_K8S_SERVICE_ACCOUNT` on the pod. The chart
sets `KRAMA_K8S_OWNER` to `<namespace>-<release>`, the label that keeps two servers on one cluster apart.

Chart refuses: `provisioner.enabled` without `provisioner.runnerImage`; `metrics.enabled` without a token Secret.

## Checks

```sh
pip install pyyaml
python tests/test_chart.py                                   # lint, render, refuse, compare with chart 0.1.2: no cluster
kind create cluster --name krama-chart && bash tests/install.sh   # install, upgrade, uninstall: a throwaway cluster only
helm template krama charts/krama -f my-values.yaml           # what your values make
```

Pull requests run both, with Helm 3 and 4 for the first, and validate what is rendered against the Kubernetes schemas. To add a
case, put a values file in `tests/values` (must render) or `tests/refused` (must not).

`values.schema.json` makes Helm refuse a misspelt value or a wrong type. Top-level keys that start with `x-` are free, for YAML
anchors.

## What has not been tested

- Object storage with a released server, since none supports it yet. Krama's own CI installs the chart with an unreleased one
  (`tests/object-storage.sh`): two replicas on Postgres and SeaweedFS without a volume. Azure and other S3 stores are not tested
  with the chart.
- Any cloud: load balancers, workload identity, ReadWriteMany storage. OpenShift.
- The Ingress and the HTTPRoute with a real controller. They are only checked against their schemas, and so is the
  ServiceMonitor.
- Hosted runs: the install test makes the RBAC and the admission policy, and starts no sandbox.
- That the network policy blocks what it should. The install test runs the server with it, with and without Postgres.
- The release workflow, which has never run.
- Backup and restore as written above, and a rollback across a database migration.

## Versions

The chart's `version` is in `charts/krama/Chart.yaml`. `appVersion` is the Krama release the chart was written for.
Released chart versions are tagged `chart-<version>` in this repository. License: Apache 2.0.

From 0.2.0 on, a tag also publishes the chart to `oci://ghcr.io/kramahq/charts/krama`, signed with cosign by the release
workflow. Nothing is published there before the first such tag. To check a signature:

```sh
cosign verify ghcr.io/kramahq/charts/krama:<version> \
  --certificate-identity 'https://github.com/kramahq/krama-helm/.github/workflows/release.yaml@refs/tags/chart-<version>' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```
