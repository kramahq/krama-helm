#!/usr/bin/env bash
# Installs SeaweedFS on a throwaway kind cluster the way README.md says, and writes, reads and lists with the key Krama gets.
# It does not test Krama against it: no released server supports object storage yet.
# Needs kubectl, helm, openssl and the AWS CLI.
set -euo pipefail
cd "$(dirname "$0")/.."

context=$(kubectl config current-context)
[[ $context == kind-* ]] || { echo "refusing to run against '$context': only a kind cluster" >&2; exit 1; }
trap 'code=$?; kill "${forward:-}" 2>/dev/null || true; [[ $code == 0 ]] || kubectl -n krama-system describe pods; exit $code' EXIT

kubectl create namespace krama-system
id=$(openssl rand -hex 10)
secret=$(openssl rand -hex 24)
kubectl -n krama-system create secret generic krama-s3 \
  --from-literal=AWS_ACCESS_KEY_ID="$id" --from-literal=AWS_SECRET_ACCESS_KEY="$secret"
kubectl -n krama-system create secret generic seaweedfs-s3 --from-literal=seaweedfs_s3_config="{\"identities\":[{\"name\":\"krama\",
  \"credentials\":[{\"accessKey\":\"$id\",\"secretKey\":\"$secret\"}],
  \"actions\":[\"Read:krama\",\"Write:krama\",\"List:krama\",\"Tagging:krama\"]}]}"
helm install seaweedfs seaweedfs --repo https://seaweedfs.github.io/seaweedfs/helm --version 4.59.0 \
  -n krama-system -f examples/seaweedfs-values.yaml --set allInOne.data.size=1Gi --wait --timeout 6m

kubectl -n krama-system port-forward svc/seaweedfs-all-in-one 18333:8333 >/dev/null &
forward=$!
export AWS_ACCESS_KEY_ID=$id AWS_SECRET_ACCESS_KEY=$secret AWS_DEFAULT_REGION=us-east-1
s3=(aws --endpoint-url http://127.0.0.1:18333 s3)
for _ in $(seq 30); do "${s3[@]}" ls s3://krama >/dev/null 2>&1 && break; sleep 2; done
echo hello | "${s3[@]}" cp - s3://krama/chart-test/a.txt
[[ $("${s3[@]}" cp s3://krama/chart-test/a.txt -) == hello ]]
"${s3[@]}" ls --recursive s3://krama | grep -q chart-test/a.txt
if "${s3[@]}" mb s3://other 2>/dev/null; then echo 'FAIL: the key is not limited to its bucket' >&2; exit 1; fi
if AWS_SECRET_ACCESS_KEY=wrong "${s3[@]}" ls s3://krama 2>/dev/null; then echo 'FAIL: a wrong key is accepted' >&2; exit 1; fi
echo 'SeaweedFS works with the values in examples/.'
