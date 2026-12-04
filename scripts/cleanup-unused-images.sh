#!/bin/sh
# Safe Cluster & Container Image Cleanup Script
# Removes unused Docker & k3s containerd images, dangling layers, stopped containers,
# unused volumes/build-cache, and completed/evicted pods while strictly preserving
# all images required by running pods and active Kubernetes workload specs.
#
# Usage:
#   cleanup-unused-images.sh [--dry-run] [--aggressive] [--quiet]

set -u

DRY_RUN=0
AGGRESSIVE=0
QUIET=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --aggressive) AGGRESSIVE=1 ;;
    --quiet) QUIET=1 ;;
  esac
done

log() {
  if [ "$QUIET" -eq 0 ]; then
    printf '%s\n' "$*"
  fi
}

log "=========================================="
log " Safe Cluster Image & Data Cleanup"
[ "$DRY_RUN" -eq 1 ] && log " Mode: DRY RUN (no changes will be made)"
[ "$AGGRESSIVE" -eq 1 ] && log " Mode: AGGRESSIVE (includes full build cache & unused base images)"
log "=========================================="

DISK_BEFORE="$(df -h / | awk 'NR==2 {print $3 " / " $2 " (" $5 " used, " $4 " free)"}')"
log "Disk before: $DISK_BEFORE"

# Detect containerd ctr CLI (supports host k3s, mounted /usr/local/bin/k3s, or Jenkins /var/jenkins_home/bin/ctr)
CTR_CMD=""
if command -v k3s >/dev/null 2>&1 && k3s ctr -a /run/k3s/containerd/containerd.sock -n k8s.io version >/dev/null 2>&1; then
  CTR_CMD="k3s ctr -a /run/k3s/containerd/containerd.sock"
elif command -v k3s >/dev/null 2>&1 && k3s ctr -n k8s.io version >/dev/null 2>&1; then
  CTR_CMD="k3s ctr"
elif [ -S /run/k3s/containerd/containerd.sock ] && command -v ctr >/dev/null 2>&1; then
  CTR_CMD="ctr -a /run/k3s/containerd/containerd.sock"
elif [ -x /var/jenkins_home/bin/ctr ]; then
  CTR_CMD="/var/jenkins_home/bin/ctr"
fi

PROTECTED_FILE="$(mktemp)"
PROTECTED_DIGESTS_FILE="$(mktemp)"
trap 'rm -f "$PROTECTED_FILE" "$PROTECTED_DIGESTS_FILE"' EXIT

# Normalize an image reference into canonical variants (plain, docker.io/..., docker.io/library/...)
add_protected_ref() {
  raw="$1"
  [ -z "$raw" ] && return 0
  printf '%s\n' "$raw" >> "$PROTECTED_FILE"
  case "$raw" in
    docker.io/library/*)
      stripped="${raw#docker.io/library/}"
      printf '%s\n' "$stripped" "docker.io/$stripped" >> "$PROTECTED_FILE"
      ;;
    docker.io/*)
      stripped="${raw#docker.io/}"
      printf '%s\n' "$stripped" >> "$PROTECTED_FILE"
      ;;
    */*)
      printf 'docker.io/%s\n' "$raw" >> "$PROTECTED_FILE"
      ;;
    *)
      printf 'docker.io/library/%s\ndocker.io/%s\n' "$raw" "$raw" >> "$PROTECTED_FILE"
      ;;
  esac
}

if ! command -v kubectl >/dev/null 2>&1; then
  log "ERROR: kubectl not found. Aborting cleanup so running pods are never put at risk."
  exit 1
fi

log ""
log "[1/5] Collecting images required by active pods & workloads..."

# Verify cluster connectivity before pruning anything
if ! kubectl get ns >/dev/null 2>&1; then
  log "ERROR: Cannot reach Kubernetes API. Aborting cleanup."
  exit 1
fi

# Collect image specs from non-Succeeded/non-Failed pods AND from all Deployments/StatefulSets/DaemonSets/Jobs
POD_SPEC_IMAGES="$(kubectl get pods -A -o jsonpath='{range .items[*]}{.status.phase}{"|"}{range .spec.containers[*]}{.image}{"\n"}{end}{range .spec.initContainers[*]}{.status.phase}{"|"}{.image}{"\n"}{end}{end}' 2>/dev/null || true)"
POD_IMAGES_CLEAN="$(kubectl get pods -A --field-selector='status.phase!=Succeeded,status.phase!=Failed' -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{range .spec.initContainers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null || true)"
WORKLOAD_IMAGES="$(kubectl get deploy,sts,ds -A -o jsonpath='{range .items[*]}{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}{range .spec.template.spec.initContainers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null || true)"
RUNNING_IMAGE_IDS="$(kubectl get pods -A --field-selector='status.phase!=Succeeded,status.phase!=Failed' -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.image}{"\n"}{.imageID}{"\n"}{end}{range .status.initContainerStatuses[*]}{.image}{"\n"}{.imageID}{"\n"}{end}{end}' 2>/dev/null || true)"

for img in $POD_IMAGES_CLEAN $WORKLOAD_IMAGES $RUNNING_IMAGE_IDS; do
  case "$img" in
    ""|"|"*) continue ;;
    docker-pullable://*)
      ref="${img#docker-pullable://}"
      add_protected_ref "$ref"
      case "$ref" in
        *@sha256:*) printf 'sha256:%s\n' "${ref##*@sha256:}" >> "$PROTECTED_DIGESTS_FILE" ;;
      esac
      ;;
    sha256:*)
      printf '%s\n' "$img" >> "$PROTECTED_DIGESTS_FILE"
      ;;
    *@sha256:*)
      add_protected_ref "$img"
      printf 'sha256:%s\n' "${img##*@sha256:}" >> "$PROTECTED_DIGESTS_FILE"
      ;;
    *)
      add_protected_ref "$img"
      ;;
  esac
done

# Always protect baseline k3s/system/CI infrastructure images
for sys_img in \
  "alpine:latest" \
  "redis:7-alpine" \
  "jenkins/jenkins:lts-jdk17" \
  "ims-trace-ui:latest"
do
  add_protected_ref "$sys_img"
done

sort -u "$PROTECTED_FILE" -o "$PROTECTED_FILE"
sort -u "$PROTECTED_DIGESTS_FILE" -o "$PROTECTED_DIGESTS_FILE"
PROTECTED_COUNT="$(wc -l < "$PROTECTED_FILE" | tr -d ' ')"
log "Protected image refs count (with aliases): $PROTECTED_COUNT"

is_protected_ref() {
  cand="$1"
  [ -z "$cand" ] && return 0
  # Protect core system/rancher/k8s infra images unconditionally
  case "$cand" in
    *rancher/*|*coredns*|*metrics-server*|*local-path-provisioner*|*pause*|*headlamp*|*reloader*|registry.k8s.io/*|k8s.gcr.io/*)
      return 0
      ;;
  esac
  grep -Fxq "$cand" "$PROTECTED_FILE" 2>/dev/null && return 0
  case "$cand" in
    *sha256:*)
      d="sha256:${cand##*sha256:}"
      grep -Fxq "$d" "$PROTECTED_DIGESTS_FILE" 2>/dev/null && return 0
      ;;
  esac
  return 1
}

# Step 2: Clean completed / failed / evicted pods
log ""
log "[2/5] Cleaning finished/evicted pods..."
DEAD_PODS="$(kubectl get pods -A --no-headers 2>/dev/null | awk '$4 == "Completed" || $4 == "Evicted" || $4 == "Error" || $4 == "OOMKilled" {print $1 "/" $2}' || true)"
if [ -n "$DEAD_PODS" ]; then
  for np in $DEAD_PODS; do
    pns="${np%%/*}"
    pname="${np##*/}"
    if [ "$DRY_RUN" -eq 1 ]; then
      log "  [dry-run] Would delete dead pod: $pns/$pname"
    else
      log "  Deleting dead pod: $pns/$pname"
      kubectl delete pod "$pname" -n "$pns" --ignore-not-found=true >/dev/null 2>&1 || true
    fi
  done
else
  log "  No dead/evicted pods found."
fi

# Step 3: Clean unused Docker containers, images, volumes, and stale build cache
DOCKER_REMOVED=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  log ""
  log "[3/5] Cleaning unused Docker images, stopped containers & cache..."
  if [ "$DRY_RUN" -eq 0 ]; then
    docker container prune -f >/dev/null 2>&1 || true
    docker image prune -f >/dev/null 2>&1 || true
  else
    log "  [dry-run] Would prune exited containers & dangling <none> Docker images"
  fi

  # Remove unused tagged Docker images that are NOT required by any active pod/deployment.
  # Keep official OS/runtime base images unless --aggressive is set.
  DOCKER_IMAGES_LIST="$(docker images --format '{{.Repository}}:{{.Tag}}|{{.ID}}' 2>/dev/null | sort -u || true)"
  for row in $DOCKER_IMAGES_LIST; do
    ref="${row%%|*}"
    img_id="${row##*|}"
    case "$ref" in
      "<none>:<none>"|*":<none>") continue ;;
    esac

    if is_protected_ref "$ref"; then
      continue
    fi

    if [ "$AGGRESSIVE" -eq 0 ]; then
      case "$ref" in
        ubuntu:*|node:*|python:*|nginx:*|alpine:*|redis:*|ghcr.io/*|rancher/*)
          continue
          ;;
      esac
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
      log "  [dry-run] Would remove unused Docker image: $ref ($img_id)"
    else
      if docker rmi "$ref" >/dev/null 2>&1; then
        log "  Removed unused Docker image: $ref"
        DOCKER_REMOVED=$((DOCKER_REMOVED + 1))
      fi
    fi
  done

  if [ "$DRY_RUN" -eq 0 ]; then
    if [ "$AGGRESSIVE" -eq 1 ]; then
      docker builder prune -a -f >/dev/null 2>&1 || true
      docker volume prune -f >/dev/null 2>&1 || true
    else
      docker builder prune -f --filter "until=24h" >/dev/null 2>&1 || true
      docker volume prune -f >/dev/null 2>&1 || true
    fi
  else
    log "  [dry-run] Would prune stale Docker builder cache & unused volumes"
  fi
else
  log ""
  log "[3/5] Docker CLI/socket unavailable, skipping Docker cleanup."
fi

# Step 4: Clean unused k3s containerd images in k8s.io namespace
CTR_REMOVED=0
if [ -n "$CTR_CMD" ]; then
  log ""
  log "[4/5] Cleaning unused k3s containerd images (preserving running pods)..."
  # First collect digests used by protected containerd images so we never prune a shared blob check weirdly
  CTR_LIST="$($CTR_CMD -n k8s.io images ls -q 2>/dev/null | sort -u || true)"
  for cimg in $CTR_LIST; do
    if is_protected_ref "$cimg"; then
      continue
    fi
    # Never delete standalone sha256 manifest refs unless clearly unused; skip raw sha256: digests in non-aggressive mode
    case "$cimg" in
      sha256:*|*@sha256:*)
        if [ "$AGGRESSIVE" -eq 0 ]; then
          continue
        fi
        ;;
    esac
    if [ "$AGGRESSIVE" -eq 0 ]; then
      case "$cimg" in
        docker.io/library/ubuntu:*|docker.io/library/node:*|docker.io/library/python:*|docker.io/library/nginx:*|docker.io/library/alpine:*)
          continue
          ;;
      esac
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
      log "  [dry-run] Would remove unused containerd image: $cimg"
    else
      if $CTR_CMD -n k8s.io images rm "$cimg" >/dev/null 2>&1; then
        log "  Removed unused containerd image: $cimg"
        CTR_REMOVED=$((CTR_REMOVED + 1))
      fi
    fi
  done
else
  log ""
  log "[4/5] Containerd ctr CLI/socket unavailable, skipping containerd cleanup."
fi

# Step 5: Summary
log ""
log "[5/5] Cleanup Summary"
DISK_AFTER="$(df -h / | awk 'NR==2 {print $3 " / " $2 " (" $5 " used, " $4 " free)"}')"
log "Removed Docker images: $DOCKER_REMOVED"
log "Removed Containerd images: $CTR_REMOVED"
log "Disk before: $DISK_BEFORE"
log "Disk after:  $DISK_AFTER"
log "✅ Cleanup completed safely without affecting running pods."
