#!/usr/bin/env bash
# Installs the chart on a throwaway kind cluster and checks what only a cluster can show. It creates and deletes namespaces
# and cluster-scoped objects, so it refuses any context that is not kind's.
#
#   kind create cluster --name krama-chart && tests/install.sh
#
# Needs kubectl, helm, git, curl and openssl. SERVER_TAG names a published build of ghcr.io/kramahq/server.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=chart-0.1.2
SERVER_TAG=${SERVER_TAG:-sha-1336b2bd56d481dacd760efb8ae6f6b6fcb4501b}
context=$(kubectl config current-context)
[[ $context == kind-* ]] || { echo "refusing to run against '$context': only a kind cluster" >&2; exit 1; }

work=$(mktemp -d)
forward=
cleanup() {
  code=$?
  [[ -z $forward ]] || kill "$forward" 2>/dev/null || true
  if [[ $code != 0 ]]; then
    kubectl get pods,pvc,events -A || true
    kubectl logs -n krama-test -l app.kubernetes.io/name=krama --tail=60 --all-containers || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

step() { printf '\n=== %s\n' "$*"; }
die() { echo "FAIL: $*" >&2; exit 1; }
pod() { kubectl -n krama-test get pod -l app.kubernetes.io/name=krama -o "jsonpath={.items[0].$1}"; }
server() { kubectl -n krama-test exec deploy/krama -c krama -- "$@"; }
# Waits until exactly this many server pods are left: a pod being deleted still answers `kubectl get`.
settle() {
  for _ in $(seq 60); do
    [[ $(kubectl -n krama-test get pod -l app.kubernetes.io/name=krama -o name | wc -l) == "$1" ]] && return
    sleep 2
  done
  die "there are not $1 server pods"
}
get() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
port_forward() {
  [[ -z $forward ]] || { kill "$forward"; wait "$forward" 2>/dev/null || true; }
  kubectl -n krama-test port-forward svc/krama 14747:4747 >/dev/null &
  forward=$!
  for _ in $(seq 30); do [[ $(get http://127.0.0.1:14747/healthz) == 200 ]] && return; sleep 1; done
  die 'the server cannot be reached through its Service'
}

kubectl create namespace krama-test
common=(-n krama-test --set "image.tag=$SERVER_TAG" --set provisioner.enabled=false)

step "install $BASE, then upgrade with the same values"
git archive "$BASE" charts | tar -x -C "$work"
helm install krama "$work/charts/krama" "${common[@]}" --wait --timeout 5m
uid=$(pod metadata.uid)
token=$(server cat /data/token)
helm upgrade krama charts/krama "${common[@]}" --wait --timeout 5m
settle 1
[[ $(pod metadata.uid) == "$uid" ]] || die 'the upgrade replaced the pod although no value changed'
[[ $(kubectl -n krama-test get pvc krama-data -o 'jsonpath={.metadata.annotations.helm\.sh/resource-policy}') == keep ]] || die 'the claim is not kept'

step 'configuration files, a private CA, metrics and a network policy'
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=chart-test -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
kubectl -n krama-test create configmap corporate-ca --from-file="ca.crt=$work/ca.crt"
kubectl -n krama-test create secret generic krama-metrics --from-literal=token=metrics-token-of-the-test
features=("${common[@]}" --set customCA.existingConfigMap=corporate-ca --set networkPolicy.enabled=true
  --set metrics.enabled=true --set metrics.tokenSecret.existingSecret=krama-metrics
  --set 'config.identity.inline.session.idleMinutes=60' --set 'config.policy.inline.platformAdmins={admin@example.com}')
helm upgrade krama charts/krama "${features[@]}" --wait --timeout 5m
settle 1
kubectl -n krama-test logs deploy/krama -c krama | grep -q 'Policy: .*/etc/krama/policy/policy.json' || die 'the server did not read the policy file'
[[ $(server cat /data/token) == "$token" ]] || die 'the data volume is not the same'
system=$(server grep -c BEGIN /etc/ssl/certs/ca-certificates.crt)
[[ $(server sh -c 'grep -c BEGIN "$GIT_SSL_CAINFO"') == $((system + 1)) ]] || die 'the CA bundle for git is not the system one and ours'
server node -e '
  const own = new (require("crypto").X509Certificate)(require("fs").readFileSync(process.env.NODE_EXTRA_CA_CERTS)).fingerprint256;
  const all = require("tls").getCACertificates("extra").map((c) => new (require("crypto").X509Certificate)(c).fingerprint256);
  if (!all.includes(own)) process.exit(1)' || die 'Node.js does not trust the private CA'
port_forward
[[ $(get http://127.0.0.1:14747/metrics) == 401 ]] || die '/metrics answers without the token'
[[ $(get -H 'Authorization: Bearer metrics-token-of-the-test' http://127.0.0.1:14747/metrics) == 200 ]] || die '/metrics refuses the token'

step 'the inline policy restarts the pod'
uid=$(pod metadata.uid)
helm upgrade krama charts/krama "${features[@]}" --set 'config.policy.inline.defaultMaxLoops=3' --wait --timeout 5m
settle 1
[[ $(pod metadata.uid) != "$uid" ]] || die 'the pod still runs with the old policy'

step 'uninstall keeps the data, and the same release takes it back'
helm uninstall krama -n krama-test --wait
settle 0
kubectl -n krama-test get pvc krama-data
helm install krama charts/krama "${common[@]}" --wait --timeout 5m
[[ $(server cat /data/token) == "$token" ]] || die 'the reinstalled release has other data'
helm uninstall krama -n krama-test --wait
settle 0

step 'two replicas with Postgres and one claim (kind has one node, so ReadWriteOnce can be shared)'
kubectl -n krama-test create deployment postgres --image=postgres:17-alpine
kubectl -n krama-test set env deployment/postgres POSTGRES_PASSWORD=only-for-this-test
kubectl -n krama-test expose deployment postgres --port=5432
kubectl -n krama-test rollout status deployment/postgres --timeout=3m
kubectl -n krama-test create secret generic krama-postgres --from-literal=url=postgres://postgres:only-for-this-test@postgres:5432/postgres
kubectl -n krama-test create secret generic krama-identity-key --from-literal="key=$(openssl rand -base64 32)"
kubectl -n krama-test create secret generic krama-token --from-literal="token=$(openssl rand -hex 24)"
helm install krama charts/krama "${common[@]}" --set replicaCount=2 --set persistence.existingClaim=krama-data \
  --set databaseUrl.existingSecret=krama-postgres --set identityKey.existingSecret=krama-identity-key \
  --set accessToken.existingSecret=krama-token --set networkPolicy.enabled=true --wait --timeout 6m
settle 2
port_forward
access=$(kubectl -n krama-test get secret krama-token -o 'jsonpath={.data.token}' | base64 -d)
[[ $(get -H "Authorization: Bearer $access" http://127.0.0.1:14747/api/v1/packs) == 200 ]] || die 'the access token from the Secret is refused'
[[ $(get http://127.0.0.1:14747/api/v1/packs) == 401 ]] || die 'the API answers without a token'
kubectl -n krama-test get poddisruptionbudget krama

step 'two releases of one name on one cluster'
# No runner image or gVisor here: the objects are what is tested, so the pods are not waited for.
sandboxes=(--set "image.tag=$SERVER_TAG" --set provisioner.runnerImage=example.invalid/runner:0)
kubectl create namespace two
helm install krama charts/krama -n one --create-namespace "${sandboxes[@]}"
if helm install krama charts/krama -n two "${sandboxes[@]}" 2>"$work/err"; then
  die 'a second release took over the first one'
fi
grep -q 'invalid ownership metadata' "$work/err" || { cat "$work/err"; die 'refused for another reason'; }
helm uninstall krama -n two --ignore-not-found
second=("${sandboxes[@]}" --set clusterScope.uniqueNames=true --set provisioner.namespacePrefix=second)
helm install krama charts/krama -n two "${second[@]}"
helm upgrade krama charts/krama -n two "${second[@]}" # a second time: the guard below must not stop it
if helm upgrade krama charts/krama -n one "${second[@]}" 2>"$work/err"; then die 'an installed release was renamed'; fi
grep -q 'cannot be turned on for a release that is already installed' "$work/err" || { cat "$work/err"; die 'refused for another reason'; }
kubectl get clusterrole,priorityclass,validatingadmissionpolicy -l app.kubernetes.io/name=krama

step 'the admission policy of the second release'
as=system:serviceaccount:two:krama
# The API server takes a few seconds to enforce a new policy. A dry run is judged by it and makes nothing.
for _ in $(seq 30); do
  kubectl create namespace krama-system-2 --as="$as" --dry-run=server >/dev/null 2>&1 || break
  sleep 1
done
kubectl create namespace krama-system-2 --as="$as" 2>"$work/err" && die 'the server may make any namespace'
grep -q 'may create only namespaces named second-' "$work/err" || { cat "$work/err"; die 'refused for another reason'; }
kubectl create --as="$as" -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata: { name: second-org, labels: { krama.dev/managed: 'true' } }
EOF
if kubectl -n second-org create rolebinding x --clusterrole=krama-sandbox-manager --serviceaccount=two:krama --as="$as" 2>/dev/null; then
  die 'the server may bind the role of the other release'
fi
kubectl -n second-org create rolebinding x --clusterrole=two.krama-sandbox-manager --serviceaccount=two:krama --as="$as"

echo
echo 'All install checks passed.'
