#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# export_resources.sh
#   원본(SDS) OpenShift 네임스페이스의 리소스를 클러스터 종속 필드를 제거한
#   YAML로 추출한다. 대상(DS) 클러스터에 재배포하기 위한 기초 매니페스트 생성용.
#
# 사용법:
#   ./export_resources.sh <namespace> [output_dir]
#   (사전에 oc login 및 원본 클러스터 컨텍스트 선택 필요)
#
# 출력:
#   <output_dir>/<kind>/<name>.yaml
#   Secret은 <output_dir>/_secret/ 에 별도 저장 (Git 커밋 금지)
#
# 요구: oc, jq
# ------------------------------------------------------------------------------
set -euo pipefail

NS="${1:-}"
OUT="${2:-./manifests/${NS}}"

if [[ -z "$NS" ]]; then
  echo "Usage: $0 <namespace> [output_dir]" >&2
  exit 1
fi

for bin in oc jq; do
  command -v "$bin" >/dev/null 2>&1 || { echo "[ERROR] '$bin' 명령이 필요합니다." >&2; exit 1; }
done

log() { echo "[$(date '+%F %T')] $*"; }

log "클러스터: $(oc whoami --show-server)  사용자: $(oc whoami)  네임스페이스: $NS"
oc get ns "$NS" >/dev/null

# 추출 대상 리소스 종류
KINDS=(
  serviceaccount
  role
  rolebinding
  configmap
  secret
  persistentvolumeclaim
  deployment
  deploymentconfig
  statefulset
  daemonset
  cronjob
  job
  service
  route
  horizontalpodautoscaler
  poddisruptionbudget
  networkpolicy
  imagestream
)

# 클러스터 종속/자동 생성 필드 제거 필터
JQ_CLEAN='
  (if .kind == "Route" and (.metadata.annotations["openshift.io/host.generated"] // "") == "true" then
     del(.spec.host)
   else . end)
  | del(
    .metadata.uid,
    .metadata.resourceVersion,
    .metadata.generation,
    .metadata.creationTimestamp,
    .metadata.managedFields,
    .metadata.selfLink,
    .metadata.ownerReferences,
    .metadata.namespace,
    .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"],
    .metadata.annotations["deployment.kubernetes.io/revision"],
    .metadata.annotations["openshift.io/generated-by"],
    .metadata.annotations["pv.kubernetes.io/bind-completed"],
    .metadata.annotations["pv.kubernetes.io/bound-by-controller"],
    .metadata.annotations["volume.beta.kubernetes.io/storage-provisioner"],
    .metadata.annotations["volume.kubernetes.io/storage-provisioner"],
    .metadata.annotations["openshift.io/host.generated"],
    .status
  )
  | if .kind == "Service" then
      del(.spec.clusterIP, .spec.clusterIPs)
      | if .spec.ports then .spec.ports |= map(del(.nodePort)) else . end
    else . end
  | if .kind == "PersistentVolumeClaim" then
      del(.spec.volumeName)
    else . end
  | if (.spec.template.metadata.annotations // null) != null then
      del(.spec.template.metadata.annotations["kubectl.kubernetes.io/restartedAt"])
    else . end
  | if .metadata.annotations == {} then del(.metadata.annotations) else . end
'

# 자동 생성되어 이관 불필요한 리소스 판별
skip_item() {
  local kind="$1" name="$2" type="$3"
  case "$kind" in
    serviceaccount)
      [[ "$name" =~ ^(default|builder|deployer|pipeline)$ ]] && return 0 ;;
    configmap)
      [[ "$name" =~ ^(kube-root-ca\.crt|openshift-service-ca\.crt|config-service-cabundle|config-trusted-cabundle)$ ]] && return 0 ;;
    secret)
      [[ "$type" == "kubernetes.io/service-account-token" ]] && return 0
      [[ "$type" == "kubernetes.io/dockercfg" && "$name" =~ ^(default|builder|deployer|pipeline)-dockercfg- ]] && return 0
      [[ "$name" =~ -token-[a-z0-9]{5}$ ]] && return 0 ;;
    rolebinding)
      [[ "$name" =~ ^(system:|admin$|edit$|view$) ]] && return 0 ;;
    job)
      # CronJob이 생성한 Job은 제외
      return 1 ;;
  esac
  return 1
}

mkdir -p "$OUT"
TOTAL=0

for kind in "${KINDS[@]}"; do
  if ! json=$(oc get "$kind" -n "$NS" -o json 2>/dev/null); then
    log "  - $kind : 조회 불가(미지원 API 또는 권한 없음), 건너뜀"
    continue
  fi
  count=$(jq '.items | length' <<<"$json")
  [[ "$count" -eq 0 ]] && continue

  if [[ "$kind" == "secret" ]]; then
    dir="$OUT/_secret"
  else
    dir="$OUT/$kind"
  fi

  saved=0
  for i in $(seq 0 $((count - 1))); do
    item=$(jq ".items[$i]" <<<"$json")
    name=$(jq -r '.metadata.name' <<<"$item")
    type=$(jq -r '.type // ""' <<<"$item")

    if skip_item "$kind" "$name" "$type"; then
      continue
    fi
    # CronJob 소유 Job 제외
    if [[ "$kind" == "job" ]] && jq -e '.metadata.ownerReferences[]? | select(.kind=="CronJob")' <<<"$item" >/dev/null; then
      continue
    fi
    # ServiceAccount의 자동 생성 시크릿 참조 제거
    if [[ "$kind" == "serviceaccount" ]]; then
      item=$(jq 'del(.secrets, .imagePullSecrets)' <<<"$item")
    fi

    mkdir -p "$dir"
    jq "$JQ_CLEAN" <<<"$item" | oc create --dry-run=client -o yaml -f - > "$dir/$name.yaml" 2>/dev/null \
      || jq "$JQ_CLEAN" <<<"$item" > "$dir/$name.json"
    saved=$((saved + 1))
  done
  [[ "$saved" -gt 0 ]] && log "  - $kind : ${saved}건"
  TOTAL=$((TOTAL + saved))
done

# Secret 디렉토리 Git 제외 처리
if [[ -d "$OUT/_secret" ]]; then
  chmod 700 "$OUT/_secret"
  echo "*" > "$OUT/_secret/.gitignore"
  log "[주의] Secret은 $OUT/_secret 에 저장됨 (Git 커밋 제외 처리)"
fi

# 이미지 목록 (digest 기준)
oc get pods -n "$NS" -o json \
  | jq -r '.items[].status.containerStatuses[]?.imageID' \
  | sed 's#^docker-pullable://##' | sort -u > "$OUT/images.txt"
log "  - 사용 이미지(digest): $(wc -l < "$OUT/images.txt")건 → $OUT/images.txt"

log "완료: 총 ${TOTAL}건 추출 → $OUT"
log "다음 단계: 03-이관-절차서.md STEP 4 (이미지 경로/Route host/StorageClass 치환)"
