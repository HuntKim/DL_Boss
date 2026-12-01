#!/bin/bash
# ==============================================================================
# ha/web_was_ha_rollback.sh
# web_was_ha_apply.sh 가 기록한 manifest(tmp/<hostname>/ha_*.txt)만 근거로
# HA 구성을 되돌린다. env 정의를 직접 순회해 지우지 않는다 (linux 와 같은 원칙).
#   - 등록한 서비스 중지/비활성 (tomcat-ha@cN, nginx-ha, keepalived)
#   - 새로 만든 파일 삭제, 원래 있던 파일은 백업본으로 복원
#   - 새로 만든 디렉터리(컨테이너, 샘플 앱 등) 삭제
#   - 추가한 방화벽 규칙 제거
# 설치된 SW 바이너리(nginx, tomcat, keepalived 패키지 등)는 지우지 않는다.
# ==============================================================================
set -u

source "$(cd "$(dirname "$0")" && pwd)/ha_common.sh"

parse_common_args "$@"
require_root

MDIR="$(manifest_dir)"
BACKUP_STORE="${MDIR}/ha_backup"

if [ ! -s "${MDIR}/ha_files.txt" ] && [ ! -s "${MDIR}/ha_units.txt" ] && [ ! -s "${MDIR}/ha_created_dirs.txt" ]; then
    log_warn "HA 적용 기록이 없습니다 (${MDIR}/ha_*.txt). 되돌릴 것이 없습니다."
    exit 0
fi

confirm_or_exit "${HOSTNAME_SHORT} 의 WEB/WAS HA 구성을 롤백합니다. 계속할까요?"

# 1. 서비스 중지/비활성 (역순)
if [ -s "${MDIR}/ha_units.txt" ]; then
    tac "${MDIR}/ha_units.txt" | while read -r unit; do
        [ -z "$unit" ] && continue
        systemctl stop "$unit" 2>/dev/null
        systemctl disable "$unit" >/dev/null 2>&1
        log_info "서비스 중지/비활성: ${unit}"
    done
fi

# 2. 파일 복원/삭제 (역순)
if [ -s "${MDIR}/ha_files.txt" ]; then
    tac "${MDIR}/ha_files.txt" | while IFS='|' read -r kind path; do
        [ -z "$path" ] && continue
        if [ "$kind" = "NEW" ]; then
            rm -f "$path" && log_info "삭제: ${path}"
        else
            saved="${BACKUP_STORE}/$(echo "$path" | sed 's#/#__#g')"
            if [ -e "$saved" ]; then
                cp -a "$saved" "$path" && log_info "원본 복원: ${path}"
            else
                log_error "백업본이 없어 복원하지 못했습니다: ${path}"
            fi
        fi
    done
fi

# 3. 새로 만든 디렉터리 삭제 (깊은 경로부터)
if [ -s "${MDIR}/ha_created_dirs.txt" ]; then
    awk '{print length, $0}' "${MDIR}/ha_created_dirs.txt" | sort -rn | cut -d' ' -f2- | while read -r d; do
        [ -z "$d" ] && continue
        case "$d" in /|/app|/usr|/etc|/var|/home|/opt) log_warn "보호 경로라 삭제하지 않음: $d"; continue ;; esac
        [ -d "$d" ] && rm -rf "$d" && log_info "디렉터리 삭제: ${d}"
    done
fi

# 4. 방화벽 규칙 제거
if [ -s "${MDIR}/ha_firewall.txt" ] && firewalld_active; then
    while IFS='|' read -r kind value; do
        [ -z "$value" ] && continue
        if [ "$kind" = "port" ]; then
            firewall-cmd --permanent --remove-port="$value" >/dev/null 2>&1
        else
            firewall-cmd --permanent --remove-rich-rule="$value" >/dev/null 2>&1
        fi
        log_info "방화벽 규칙 제거: ${value}"
    done < "${MDIR}/ha_firewall.txt"
    firewall-cmd --reload >/dev/null
fi

systemctl daemon-reload

# 5. 다음 apply 가 다시 처음부터 기록하도록 manifest 를 보관 폴더로 이동
ARCHIVE="${MDIR}/ha_rolled_back_$(date +%Y%m%d%H%M%S)"
mkdir -p "$ARCHIVE"
for f in "${MDIR}"/ha_*.txt; do [ -e "$f" ] && mv "$f" "$ARCHIVE/"; done
[ -d "$BACKUP_STORE" ] && mv "$BACKUP_STORE" "$ARCHIVE/"
log_info "적용 기록 보관: ${ARCHIVE}"

log_success "WEB/WAS HA 롤백 완료 (설치된 SW 바이너리는 그대로 남아 있음)"
