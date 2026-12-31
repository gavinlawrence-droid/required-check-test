#!/bin/bash
# Does a release wait for an image that is not there yet? Case "late": it arrives after 5 min. Case "fail": it misses the time limit.
set -euo pipefail
CASE=$1; ARGO=$2
say(){ echo "[$(date -u +%T)] $*"; }
docker run -d --restart=always -p 127.0.0.1:5001:5000 --name reg registry:2 >/dev/null
cat <<C | kind create cluster --config=- --quiet
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry]
    config_path = "/etc/containerd/certs.d"
C
docker network connect kind reg
N=$(kind get nodes); docker exec $N mkdir -p /etc/containerd/certs.d/localhost:5001
echo '[host."http://reg:5000"]' | docker exec -i $N cp /dev/stdin /etc/containerd/certs.d/localhost:5001/hosts.toml
push(){ printf 'FROM busybox\nLABEL v=%s\n' $1 | docker build -q -t localhost:5001/app:$1 - >/dev/null; docker push -q localhost:5001/app:$1 >/dev/null; say "PUSHED image $1"; }
state(){ say "$1 | web image=$(kubectl get deploy web -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://') ready=$(kubectl get deploy web -o jsonpath='{.status.readyReplicas}') | migrate=$(kubectl get pods -l job-name=migrate -o jsonpath='{.items[*].status.containerStatuses[*].state.waiting.reason}{.items[*].status.phase}') | argo op=$(kubectl -n argocd get app t -o jsonpath='{.status.operationState.phase}') sync=$(kubectl -n argocd get app t -o jsonpath='{.status.sync.status}')"; }
waitimg(){ for i in $(seq 1 $2); do [ "$(kubectl get deploy web -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)" = "localhost:5001/app:$1" ] && kubectl rollout status deploy/web --timeout=90s >/dev/null && return 0; sleep 3; done; return 1; }
release(){ kubectl -n argocd patch app t --type merge -p "{\"spec\":{\"source\":{\"targetRevision\":\"$1\"}}}" >/dev/null; say "MERGED $1"; }
push v1
kubectl create ns argocd >/dev/null
kubectl apply --server-side -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/$ARGO/manifests/install.yaml >/dev/null
kubectl -n argocd wait --for=condition=Available deploy --all --timeout=240s >/dev/null; say "Argo CD $ARGO ready"
kubectl apply -f - >/dev/null <<A
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: t, namespace: argocd}
spec:
  project: default
  destination: {server: https://kubernetes.default.svc, namespace: default}
  source: {repoURL: "https://github.com/$GITHUB_REPOSITORY.git", targetRevision: rel-1, path: manifests}
  syncPolicy: {automated: {prune: true, selfHeal: true}}
A
waitimg v1 60; state "v1 running"
if [ $CASE = late ]; then
  release rel-2; for i in 1 2 3 4 5; do sleep 60; state "minute $i, no v2 image"; done
  push v2; T=$SECONDS; waitimg v2 130 && say "RESULT: v2 live $((SECONDS-T))s after the image arrived" || say "RESULT: v2 never went live"; state end
else
  release rel-3; for i in 1 2 3; do sleep 50; state "after $((i*50))s, limit 60s"; done
  push v3; waitimg v3 40 && say "RESULT: recovered by itself" || say "RESULT: did not recover by itself within 2 min"; state "before manual sync"
  kubectl -n argocd patch app t --type merge -p '{"operation":{"sync":{"revision":"rel-3"}}}' >/dev/null; say "MANUAL sync"
  waitimg v3 60 && say "RESULT: manual sync recovered it" || say "RESULT: manual sync did not recover it"; state end
fi
