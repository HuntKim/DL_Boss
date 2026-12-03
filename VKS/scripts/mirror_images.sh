#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# mirror_images.sh
#   원본(SDS OpenShift) 레지스트리의 이미지를 대상(DS VKS) Harbor로 복제한다.
#   digest를 보존하기 위해 skopeo copy --all 을 사용한다.
#
# 사용법:
#   온라인(두 레지스트리 동시 접근 가능):
#     ./mirror_images.sh online <images.txt> <dst_registry/namespace>
#   오프라인(망 분리) - 원본 측:
#     ./mirror_images.sh export <images.txt> <archive_dir>
#   오프라인(망 분리) - 대상 측:
#     ./mirror_images.sh import <archive_dir> <dst_registry/namespace>
#
# images.txt : 한 줄에 하나, "registry/ns/name@sha256:..." 또는 "registry/ns/name:tag"
#
# 인증: 사전에 skopeo login 수행
#   skopeo login -u $(oc whoami) -p $(oc whoami -t) <registry>
#
# 요구: skopeo
# ------------------------------------------------------------------------------
set -euo pipefail

MODE="${1:-}"; ARG1="${2:-}"; ARG2="${3:-}"
SKOPEO_OPTS=(--all --retry-times 3)
# 사설 인증서 레지스트리 사용 시: export SKOPEO_TLS_VERIFY=false (검증된 내부망에서만)
if [[ "${SKOPEO_TLS_VERIFY:-true}" == "false" ]]; then
  SKOPEO_OPTS+=(--src-tls-verify=false --dest-tls-verify=false)
fi

log() { echo "[$(date '+%F %T')] $*"; }
usage() { sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

command -v skopeo >/dev/null 2>&1 || { echo "[ERROR] skopeo가 필요합니다." >&2; exit 1; }
[[ -z "$MODE" || -z "$ARG1" || -z "$ARG2" ]] && usage

# "reg/ns/name@sha256:abc" → name, "reg/ns/name:tag" → name
image_name() { local r="${1%@*}"; r="${r##*/}"; echo "${r%%:*}"; }
# digest 또는 tag 부분
image_ref()  { if [[ "$1" == *@* ]]; then echo "@${1#*@}"; else echo ":${1##*:}"; fi; }

FAIL=0
case "$MODE" in
  online)
    DST="$ARG2"
    while read -r img; do
      [[ -z "$img" || "$img" == \#* ]] && continue
      name=$(image_name "$img"); ref=$(image_ref "$img")
      # 대상에는 digest를 태그로 보존 (sha256-<앞 12자리>)
      tag="${ref#:}"; [[ "$ref" == @* ]] && tag="sha256-${ref#@sha256:}" && tag="${tag:0:19}"
      log "COPY $img → $DST/$name:$tag"
      skopeo copy "${SKOPEO_OPTS[@]}" "docker://$img" "docker://$DST/$name:$tag" || { log "[FAIL] $img"; FAIL=$((FAIL+1)); }
    done < "$ARG1"
    ;;
  export)
    OUTDIR="$ARG2"; mkdir -p "$OUTDIR"
    : > "$OUTDIR/index.txt"
    while read -r img; do
      [[ -z "$img" || "$img" == \#* ]] && continue
      name=$(image_name "$img"); ref=$(image_ref "$img")
      tag="${ref#:}"; [[ "$ref" == @* ]] && tag="sha256-${ref#@sha256:}" && tag="${tag:0:19}"
      dir="$OUTDIR/${name}_${tag}"
      log "EXPORT $img → $dir"
      if skopeo copy "${SKOPEO_OPTS[@]}" "docker://$img" "dir:$dir"; then
        echo -e "${name}\t${tag}\t${img}" >> "$OUTDIR/index.txt"
      else
        log "[FAIL] $img"; FAIL=$((FAIL+1))
      fi
    done < "$ARG1"
    log "반입용 압축: tar -czf image-archive.tgz -C $(dirname "$OUTDIR") $(basename "$OUTDIR")"
    ;;
  import)
    INDIR="$ARG1"; DST="$ARG2"
    [[ -f "$INDIR/index.txt" ]] || { echo "[ERROR] $INDIR/index.txt 없음" >&2; exit 1; }
    while IFS=$'\t' read -r name tag src; do
      dir="$INDIR/${name}_${tag}"
      log "IMPORT $dir → $DST/$name:$tag  (원본: $src)"
      skopeo copy "${SKOPEO_OPTS[@]}" "dir:$dir" "docker://$DST/$name:$tag" || { log "[FAIL] $name:$tag"; FAIL=$((FAIL+1)); }
    done < "$INDIR/index.txt"
    ;;
  *) usage ;;
esac

if [[ "$FAIL" -gt 0 ]]; then
  log "완료 (실패 ${FAIL}건) - 로그 확인 필요"; exit 1
fi
log "완료 - 대상에서 digest 확인: skopeo inspect docker://<dst>/<name>:<tag> | grep Digest"
