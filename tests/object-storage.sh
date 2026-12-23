#!/usr/bin/env bash
# Runs Krama from examples/krama-seaweedfs.yaml on a throwaway kind cluster: two servers, Postgres, SeaweedFS and no volume
# for Krama. What one server saves the other must have, and new pods with empty disks must find everything.
#
#   kind load docker-image "$SERVER_IMAGE" --name <cluster> && SERVER_IMAGE=<repository>:<tag> tests/object-storage.sh
#
# SERVER_IMAGE is a server build that supports object storage. Krama's own CI runs this with the commit it tests.
# Needs kubectl, helm, openssl, curl and jq.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SERVER_IMAGE:?set SERVER_IMAGE to a server image that is loaded into the cluster}"

context=$(kubectl config current-context)
[[ $context == kind-* ]] || { echo "refusing to run against '$context': only a kind cluster" >&2; exit 1; }

ns=krama-system
forwards=()
stop_forwards() {
  for p in "${forwards[@]}"; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  forwards=()
}
cleanup() {
  code=$?
  stop_forwards
  if [[ $code != 0 ]]; then
    kubectl -n $ns get pods,events || true
    kubectl -n $ns logs -l app.kubernetes.io/instance=krama --tail=80 --all-containers --prefix || true
  fi
}
trap cleanup EXIT
step() { printf '\n=== %s\n' "$*"; }
die() { echo "FAIL: $*" >&2; exit 1; }

step 'SeaweedFS and Postgres'
kubectl create namespace $ns
id=$(openssl rand -hex 10)
secret=$(openssl rand -hex 24)
kubectl -n $ns create secret generic krama-s3 \
  --from-literal=AWS_ACCESS_KEY_ID="$id" --from-literal=AWS_SECRET_ACCESS_KEY="$secret"
kubectl -n $ns create secret generic seaweedfs-s3 --from-literal=seaweedfs_s3_config="{\"identities\":[{\"name\":\"krama\",
  \"credentials\":[{\"accessKey\":\"$id\",\"secretKey\":\"$secret\"}],
  \"actions\":[\"Read:krama\",\"Write:krama\",\"List:krama\",\"Tagging:krama\"]}]}"
helm install seaweedfs seaweedfs --repo https://seaweedfs.github.io/seaweedfs/helm --version 4.59.0 \
  -n $ns -f examples/seaweedfs-values.yaml --set allInOne.data.size=1Gi --wait --timeout 6m
kubectl -n $ns create deployment postgres --image=postgres:17-alpine
kubectl -n $ns set env deployment/postgres POSTGRES_PASSWORD=only-for-this-test
kubectl -n $ns expose deployment postgres --port=5432
kubectl -n $ns rollout status deployment/postgres --timeout=3m

token=$(openssl rand -hex 24)
kubectl -n $ns create secret generic krama-postgres \
  --from-literal=url=postgres://postgres:only-for-this-test@postgres:5432/postgres
kubectl -n $ns create secret generic krama-identity-key --from-literal="key=$(openssl rand -base64 32)"
kubectl -n $ns create secret generic krama-token --from-literal="token=$token"

step 'two servers without a volume'
helm install krama charts/krama -n $ns -f examples/krama-seaweedfs.yaml --set provisioner.enabled=false \
  --set "image.repository=${SERVER_IMAGE%:*}" --set "image.tag=${SERVER_IMAGE##*:}" --set image.pullPolicy=Never \
  --set networkPolicy.enabled=true --wait --timeout 6m
[[ -z $(kubectl -n $ns get pvc -l app.kubernetes.io/instance=krama -o name) ]] || die 'there is a volume claim'
kubectl -n $ns logs deploy/krama -c krama | grep 'Files: s3://.*/krama/' || die 'the server does not say that it uses the bucket'

# One address for each pod, so a request goes to the server the test means.
connect() {
  stop_forwards
  mapfile -t pods < <(kubectl -n $ns get pod -l app.kubernetes.io/instance=krama --field-selector=status.phase=Running -o name)
  [[ ${#pods[@]} == 2 ]] || die "there are ${#pods[@]} servers, not 2"
  local i
  for i in 0 1; do
    kubectl -n $ns port-forward "${pods[$i]}" "$((14750 + i)):4747" >/dev/null &
    forwards+=($!)
    for _ in $(seq 30); do curl -sf -o /dev/null "http://127.0.0.1:$((14750 + i))/healthz" && continue 2; sleep 1; done
    die "${pods[$i]} cannot be reached"
  done
}
# call <server 0|1> <method> <path> [json]
call() {
  curl -sS --fail-with-body -X "$2" -H "Authorization: Bearer $token" ${4:+-H 'Content-Type: application/json' -d "$4"} \
    "http://127.0.0.1:$((14750 + $1))/api/v1$3"
}
agent() {
  jq -nc --arg id "$1" '{changes: [{op: "addAgent", id: $id, calledBy: [{agent: "lead"}],
    agent: {kind: "new", role: $id, description: "Checks."}}]}'
}
has() { call "$1" GET /studio/packs/news/document | jq -r .text | grep -q "^  $2:" || die "server $1 does not have $2"; }

step 'what one server saves, the other has'
connect
call 0 POST /studio/packs '{"name":"news","description":"Writes."}' >/dev/null
call 0 POST /studio/packs/news/changes "$(agent checker)" >/dev/null
has 1 checker
call 1 POST /studio/packs/news/changes "$(agent editor)" >/dev/null
has 0 editor

step 'new pods with empty disks have everything'
before=$(kubectl -n $ns get pod -l app.kubernetes.io/instance=krama -o name | sort)
kubectl -n $ns delete pod -l app.kubernetes.io/instance=krama --grace-period=0 --force
kubectl -n $ns rollout status deployment/krama --timeout=5m
after=$(kubectl -n $ns get pod -l app.kubernetes.io/instance=krama -o name | sort)
[[ -z $(comm -12 <(echo "$before") <(echo "$after")) ]] || die 'an old pod is still there'
connect
for s in 0 1; do has $s checker; has $s editor; done
call 1 POST /studio/packs/news/changes "$(agent proof)" >/dev/null
has 0 proof

echo
echo 'Krama works on object storage without a volume.'
