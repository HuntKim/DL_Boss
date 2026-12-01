#!/bin/bash
# ==============================================================================
# os-setup/linux2/ha/ha_common.sh
# WEB/WAS HA 스크립트(apply/verify/rollback)가 공통으로 source 하는 파일.
#   - config/common.env 의 로그 함수 + manifest 헬퍼 재사용
#   - config/ha/web_was_ha.env 를 "환경변수 > local.env > 기본값" 순서로 로드
#   - 현재 서버가 VM1/VM2/VM3 중 몇 번인지 판별 (NODE_ID, NODE_IP, PEER_*)
# ==============================================================================

HA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LINUX2_DIR="$(cd "${HA_DIR}/.." && pwd)"
HA_CONFIG_DIR="${LINUX2_DIR}/config/ha"
HA_TEMPLATE_DIR="${HA_DIR}/templates"

# shellcheck source=../config/common.env
source "${LINUX2_DIR}/config/common.env"

HOSTNAME_SHORT="$(hostname -s)"
HA_MANIFEST_PREFIX="ha_"

# ------------------------------------------------------------------------------
# 설정 로드
#   web_was_ha.env 는 "${VAR:-기본값}" 형태라 이미 셸에 있는 값을 덮어쓰지
#   않는다. local.env 는 일반 대입이라 기본값보다 우선해야 하므로 먼저 읽되,
#   셸 환경변수가 local.env 에 덮이지 않도록 미리 값을 보관했다가 되돌린다.
# ------------------------------------------------------------------------------
HA_OVERRIDABLE_KEYS=(
    VM1_HOSTNAME VM2_HOSTNAME VM3_HOSTNAME VM1_IP VM2_IP VM3_IP
    WEB_VIP WEB_VIP_PREFIX WEB_VIP_INTERFACE WEB_VRID WEB_VRRP_PASS
    WEB_BASE WEB_OWNER WEB_LISTEN_PORT WEB_DOC_ROOT VUE_DIR
    WAS_BASE TOMCAT_HOME WAS_INSTANCE_DIR WAS_OWNER WAS_JAVA_HOME WAS_JAVA_VERSION
    WAS_HEAP_OPTS WAS_SAMPLE_DEPLOY WAS_CLUSTER_SEND_OPTIONS
    LB_MAX_FAILS LB_FAIL_TIMEOUT LB_CONNECT_TIMEOUT LB_READ_TIMEOUT HA_OPEN_FIREWALL
)

load_ha_env() {
    local key
    declare -A _shell_vals=()
    for key in "${HA_OVERRIDABLE_KEYS[@]}"; do
        if [ -n "${!key:-}" ]; then _shell_vals[$key]="${!key}"; fi
    done

    if [ -f "${HA_CONFIG_DIR}/web_was_ha.local.env" ]; then
        # shellcheck disable=SC1091
        source "${HA_CONFIG_DIR}/web_was_ha.local.env"
        log_info "사이트 설정 로드: config/ha/web_was_ha.local.env"
    fi
    for key in "${!_shell_vals[@]}"; do
        printf -v "$key" '%s' "${_shell_vals[$key]}"
    done

    # shellcheck source=../config/ha/web_was_ha.env
    source "${HA_CONFIG_DIR}/web_was_ha.env"

    WEB_USER="${WEB_OWNER%%:*}"; WEB_GROUP="${WEB_OWNER##*:}"
    WAS_USER="${WAS_OWNER%%:*}"; WAS_GROUP="${WAS_OWNER##*:}"
    NGINX_HOME="${WEB_BASE%/}/nginx"
}

# ------------------------------------------------------------------------------
# 현재 노드 판별
# ------------------------------------------------------------------------------
detect_node() {
    local i name ip local_ips
    local missing=0
    for i in 1 2 3; do
        ip="VM${i}_IP"
        if [ -z "${!ip}" ]; then
            log_error "${ip} 가 비어 있습니다. export ${ip}=<IP> 또는 config/ha/web_was_ha.local.env 에 지정하세요."
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || return 1

    NODE_ID=""
    for i in 1 2 3; do
        name="VM${i}_HOSTNAME"
        if [ "${!name}" = "$HOSTNAME_SHORT" ]; then NODE_ID="$i"; break; fi
    done
    if [ -z "$NODE_ID" ]; then
        local_ips=" $(hostname -I 2>/dev/null) "
        for i in 1 2 3; do
            ip="VM${i}_IP"
            if [[ "$local_ips" == *" ${!ip} "* ]]; then NODE_ID="$i"; break; fi
        done
    fi
    if [ -z "$NODE_ID" ]; then
        log_error "이 서버(${HOSTNAME_SHORT})가 VM1~VM3 어디에도 해당하지 않습니다. VMn_HOSTNAME 또는 VMn_IP 를 확인하세요."
        return 1
    fi

    local v="VM${NODE_ID}_IP"; NODE_IP="${!v}"
    PEER_IDS=(); PEER_IPS=()
    for i in 1 2 3; do
        [ "$i" = "$NODE_ID" ] && continue
        v="VM${i}_IP"; PEER_IDS+=("$i"); PEER_IPS+=("${!v}")
    done
    ALL_IPS=("$VM1_IP" "$VM2_IP" "$VM3_IP")
    log_info "현재 노드: VM${NODE_ID} (${HOSTNAME_SHORT} / ${NODE_IP}), 피어: ${PEER_IPS[*]}"
}

# "번호:서비스:HTTP:SHUTDOWN:CLUSTER" 한 줄을 변수로 분해
parse_instance() {
    IFS=':' read -r INST_NO INST_SVC INST_HTTP INST_SHUT INST_CLUSTER <<< "$1"
    INST_NAME="c${INST_NO}"
    INST_BASE="${WAS_INSTANCE_DIR%/}/${INST_NAME}"
    INST_ROUTE="vm${NODE_ID}${INST_NAME}"
}

# JDK 1.8.0_212 경로 자동 탐지 (WAS_JAVA_HOME 이 비어 있을 때)
resolve_java_home() {
    if [ -n "$WAS_JAVA_HOME" ] && [ -x "${WAS_JAVA_HOME}/bin/java" ]; then
        return 0
    fi
    local cand
    for cand in /usr/lib/jvm/*"${WAS_JAVA_VERSION}"* /usr/java/*"${WAS_JAVA_VERSION}"* /usr/java/jdk"${WAS_JAVA_VERSION}"* /usr/java/latest; do
        if [ -x "${cand}/bin/java" ] && "${cand}/bin/java" -version 2>&1 | grep -q "${WAS_JAVA_VERSION}"; then
            WAS_JAVA_HOME="$cand"; return 0
        fi
    done
    cand=$(find / -xdev -path '*/bin/java' -type f 2>/dev/null | while read -r j; do
        "$j" -version 2>&1 | grep -q "${WAS_JAVA_VERSION}" && dirname "$(dirname "$j")" && break
    done | head -n 1)
    if [ -n "$cand" ]; then
        # jre 디렉터리가 잡히면 상위 JDK 로 올림
        [ "$(basename "$cand")" = "jre" ] && cand="$(dirname "$cand")"
        WAS_JAVA_HOME="$cand"; return 0
    fi
    return 1
}

# 이 서버 NODE_IP 가 붙은 NIC 이름
detect_interface() {
    ip -o -4 addr show 2>/dev/null | awk -v ip="$NODE_IP" '{split($4,a,"/"); if (a[1]==ip) {print $2; exit}}'
}

firewalld_active() {
    command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld
}
