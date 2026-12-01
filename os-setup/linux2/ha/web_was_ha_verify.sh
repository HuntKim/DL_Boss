#!/bin/bash
# ==============================================================================
# ha/web_was_ha_verify.sh
# WEB/WAS HA 구성이 정상 동작하는지 검증한다 (읽기 전용 - 설정을 바꾸지 않음).
# 3대 모두 apply 한 뒤 아무 노드에서나 실행하면 된다.
#
# 검증 항목
#   1. 톰캣 컨테이너 5개: 서비스 기동 / 포트 / 샘플 API 응답
#   2. 클러스터: 같은 번호 컨테이너의 다른 노드 클러스터 포트 연결, 멤버 인식 로그
#   3. nginx: 설정 문법 / 기동 / Vue 확인 화면 / 서비스별 WAS 연동
#   4. 분산: nginx 를 통해 서비스별 9회 호출 -> VM1~3 모두 응답했는지
#   5. 세션 복제: 같은 세션으로 9회 호출 -> 응답 노드가 바뀌어도 카운터 1~9 연속
#   6. VIP (WEB_VIP 지정 시): keepalived 기동, VIP 응답, 현재 VIP 보유 노드
# ==============================================================================
set -u

source "$(cd "$(dirname "$0")" && pwd)/ha_common.sh"

load_ha_env
detect_node || exit 1

log_info "=== WEB/WAS HA 검증 시작: VM${NODE_ID} (${HOSTNAME_SHORT}) ==="

PASS_COUNT=0; FAIL_COUNT=0; WARN_COUNT=0
check() {
    if [ "$2" = "true" ]; then log_success "[PASS] $1"; PASS_COUNT=$((PASS_COUNT + 1))
    else log_error "[FAIL] $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); fi
}
warn() { log_warn "[WARN] $1"; WARN_COUNT=$((WARN_COUNT + 1)); }

port_listening() { ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }
tcp_open() { timeout 3 bash -c "</dev/tcp/$1/$2" 2>/dev/null; }
json_field() { sed -n "s/.*\"$2\":\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" <<< "$1"; }

WEB_URL="http://127.0.0.1:${WEB_LISTEN_PORT}"
TMP_DIR="$(mktemp -d)"; trap 'rm -rf "$TMP_DIR"' EXIT

# ------------------------------------------------------------------------------
# 1~2. 톰캣 컨테이너 / 클러스터
# ------------------------------------------------------------------------------
for entry in "${WAS_INSTANCES[@]}"; do
    parse_instance "$entry"
    unit="tomcat-ha@${INST_NAME}"
    log_info "--- ${INST_NAME} (/${INST_SVC}) ---"

    systemctl is-active --quiet "$unit" && check "${unit} 기동 중" true || check "${unit} 기동 중" false
    port_listening "$INST_HTTP"    && check "${INST_NAME} HTTP ${INST_HTTP} LISTEN" true || check "${INST_NAME} HTTP ${INST_HTTP} LISTEN" false
    port_listening "$INST_CLUSTER" && check "${INST_NAME} 클러스터 ${INST_CLUSTER} LISTEN" true || check "${INST_NAME} 클러스터 ${INST_CLUSTER} LISTEN" false

    body=$(curl -fs --max-time 5 "http://${NODE_IP}:${INST_HTTP}/${INST_SVC}/api/health.jsp" 2>/dev/null)
    if [[ "$body" == OK* ]]; then
        check "${INST_NAME} 앱 응답 (직접 호출 :${INST_HTTP}/${INST_SVC}/)" true
    elif [ -f "${INST_BASE}/webapps/${INST_SVC}/.os-setup-sample" ]; then
        check "${INST_NAME} 샘플 앱 응답 (직접 호출 :${INST_HTTP}/${INST_SVC}/)" false
    else
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${NODE_IP}:${INST_HTTP}/${INST_SVC}/")
        [ "$code" != "000" ] && check "${INST_NAME} 실제 앱 HTTP 응답 (${code})" true || check "${INST_NAME} HTTP 응답" false
    fi

    for idx in "${!PEER_IPS[@]}"; do
        peer="${PEER_IPS[$idx]}"
        if tcp_open "$peer" "$INST_CLUSTER"; then
            check "${INST_NAME} 피어 VM${PEER_IDS[$idx]}(${peer}:${INST_CLUSTER}) 클러스터 포트 연결" true
        else
            check "${INST_NAME} 피어 VM${PEER_IDS[$idx]}(${peer}:${INST_CLUSTER}) 클러스터 포트 연결 (피어 미기동/방화벽 확인)" false
        fi
    done

    # 멤버 인식: catalina.out 에 "Replication member added" 가 피어 수만큼 있는지
    log="${INST_BASE}/logs/catalina.out"
    if [ -f "$log" ]; then
        added=$(grep -c "Replication member added" "$log" 2>/dev/null)
        disappeared=$(grep -c "Received member disappeared" "$log" 2>/dev/null)
        if [ "${added:-0}" -ge "${#PEER_IPS[@]}" ]; then
            check "${INST_NAME} 클러스터 멤버 인식 (added ${added}, disappeared ${disappeared})" true
        else
            warn "${INST_NAME} 클러스터 멤버 인식 로그 부족 (added ${added:-0}) - 피어가 나중에 기동됐으면 정상일 수 있음"
        fi
    fi
done

# ------------------------------------------------------------------------------
# 3. nginx
# ------------------------------------------------------------------------------
log_info "--- WEB (nginx) ---"
"${NGINX_HOME}/sbin/nginx" -t -q -c "${NGINX_HOME}/conf/nginx.conf" 2>/dev/null && check "nginx 설정 문법" true || check "nginx 설정 문법" false
systemctl is-active --quiet nginx-ha && check "nginx-ha 기동 중" true || check "nginx-ha 기동 중" false
port_listening "$WEB_LISTEN_PORT" && check "nginx ${WEB_LISTEN_PORT} LISTEN" true || check "nginx ${WEB_LISTEN_PORT} LISTEN" false

page=$(curl -fs --max-time 5 "${WEB_URL}/")
[[ "$page" == *"OS-Setup WEB/WAS HA"* ]] && check "Vue 확인 화면 (/)" true || check "Vue 확인 화면 (/)" false
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${WEB_URL}/static/vue/vue.min.js")
[ "$code" = "200" ] && check "Vue.js 2 파일 (/static/vue/vue.min.js)" true || check "Vue.js 2 파일 (/static/vue/vue.min.js, HTTP ${code})" false

# ------------------------------------------------------------------------------
# 4~5. nginx 경유 분산 / 세션 복제
# ------------------------------------------------------------------------------
for entry in "${WAS_INSTANCES[@]}"; do
    parse_instance "$entry"
    jar="${TMP_DIR}/${INST_SVC}.jar"
    nodes=(); counts=()
    for n in 1 2 3 4 5 6 7 8 9; do
        r=$(curl -fs --max-time 5 -b "$jar" -c "$jar" "${WEB_URL}/${INST_SVC}/api/info.jsp" 2>/dev/null)
        [ -z "$r" ] && { nodes+=("ERR"); counts+=("x"); continue; }
        nodes+=("$(json_field "$r" node)"); counts+=("$(json_field "$r" count)")
    done
    uniq_nodes=$(printf '%s\n' "${nodes[@]}" | grep -v ERR | sort -u | tr '\n' ' ')
    n_uniq=$(printf '%s\n' "${nodes[@]}" | grep -v ERR | sort -u | wc -l)
    errs=$(printf '%s\n' "${nodes[@]}" | grep -c ERR)

    [ "$errs" -eq 0 ] && check "/${INST_SVC}/ nginx 경유 9회 호출 성공" true || check "/${INST_SVC}/ nginx 경유 호출 실패 ${errs}건" false
    if [ "$n_uniq" -eq 3 ]; then
        check "/${INST_SVC}/ 분산 - 응답 노드: ${uniq_nodes}" true
    else
        warn "/${INST_SVC}/ 분산 - 응답 노드 ${n_uniq}대 (${uniq_nodes}). 다른 VM 의 컨테이너 기동 여부 확인"
    fi
    [ "${counts[*]}" = "1 2 3 4 5 6 7 8 9" ] \
        && check "/${INST_SVC}/ 세션 복제 - 카운터 ${counts[*]} (노드가 바뀌어도 연속)" true \
        || check "/${INST_SVC}/ 세션 복제 - 카운터 ${counts[*]} (기대: 1~9 연속)" false
done

# ------------------------------------------------------------------------------
# 6. VIP
# ------------------------------------------------------------------------------
if [ -n "$WEB_VIP" ]; then
    log_info "--- WEB VIP (keepalived) ---"
    systemctl is-active --quiet keepalived && check "keepalived 기동 중" true || check "keepalived 기동 중" false
    if ip -o -4 addr show | grep -q " ${WEB_VIP}/"; then
        log_info "현재 이 노드(VM${NODE_ID})가 VIP ${WEB_VIP} 를 보유 중 (MASTER)"
    else
        log_info "이 노드(VM${NODE_ID})는 VIP 미보유 (BACKUP)"
    fi
    holder=$(curl -fs --max-time 5 "http://${WEB_VIP}:${WEB_LISTEN_PORT}/ha-web-node" 2>/dev/null)
    [ -n "$holder" ] && check "VIP ${WEB_VIP} 응답 - $(json_field "$holder" node) 가 응답" true || check "VIP ${WEB_VIP} 응답" false
fi

log_info "=================================================="
log_info " 검증 결과: PASS ${PASS_COUNT} / FAIL ${FAIL_COUNT} / WARN ${WARN_COUNT}"
log_info " 브라우저 확인: http://${WEB_VIP:-$NODE_IP}:${WEB_LISTEN_PORT}/"
log_info "=================================================="
[ "$FAIL_COUNT" -eq 0 ]
