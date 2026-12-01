#!/bin/bash
# ==============================================================================
# ha/web_was_ha_apply.sh
# WEB(nginx) <-> WAS(tomcat) 연동 및 VM1~VM3 HA 구성 적용
# ==============================================================================
# 사전 조건 (init.sh apply 가 이 순서로 실행함):
#   계정/그룹 -> OS 파라미터 -> 스토리지 -> 디렉터리 권한 -> SW 설치
#   (nginx, tomcat, JDK 1.8.0_212, vue 가 설치되어 있어야 함)
#
# 이 스크립트가 하는 일 (현재 서버가 VM 몇 번인지 자동 판별 후):
#   1. 톰캣 컨테이너 5개 생성 (CATALINA_BASE = ${WAS_INSTANCE_DIR}/c1~c5)
#      - server.xml: HTTP/SHUTDOWN 포트, 세션 복제 클러스터(VM1~3 같은 번호끼리)
#      - setenv.sh : JAVA_HOME(JDK 1.8.0_212), 힙 옵션
#      - 샘플 앱   : /<서비스명>/ (동작 확인용, 실제 앱이 이미 있으면 건드리지 않음)
#   2. systemd 등록: tomcat-ha@c1 ~ c5, nginx-ha
#   3. nginx 설정: 서비스별 upstream(VM1~3 같은 번호 컨테이너) + Vue 확인 화면
#   4. keepalived(VIP) 설정 - WEB_VIP 를 지정한 경우만
#   5. firewalld 가 켜져 있으면 필요한 포트 오픈
#
# 변경한 것은 모두 tmp/<hostname>/ha_*.txt 에 기록하고,
# web_was_ha_rollback.sh 는 이 기록만 근거로 되돌린다 (linux 와 같은 원칙).
#
# 사용법:  sudo ./ha/web_was_ha_apply.sh [-y]
#          (IP 를 환경변수로 넘길 때) sudo -E ./ha/web_was_ha_apply.sh -y
# ==============================================================================
set -u

source "$(cd "$(dirname "$0")" && pwd)/ha_common.sh"

parse_common_args "$@"
require_root
load_ha_env
detect_node || exit 1

log_info "=== WEB/WAS HA 구성 적용 시작: VM${NODE_ID} (${HOSTNAME_SHORT}) ==="

# ------------------------------------------------------------------------------
# 0. 사전 점검
# ------------------------------------------------------------------------------
PRE_FAIL=0
[ -x "${NGINX_HOME}/sbin/nginx" ] || { log_error "nginx 가 없습니다: ${NGINX_HOME}/sbin/nginx (sw_mapping 에 nginx_* 확인)"; PRE_FAIL=1; }
[ -f "${TOMCAT_HOME}/lib/catalina.jar" ] || { log_error "tomcat 이 없습니다: ${TOMCAT_HOME} (sw_mapping 에 tomcat_* 확인)"; PRE_FAIL=1; }
id "$WEB_USER" >/dev/null 2>&1 || { log_error "WEB 계정이 없습니다: ${WEB_USER}"; PRE_FAIL=1; }
id "$WAS_USER" >/dev/null 2>&1 || { log_error "WAS 계정이 없습니다: ${WAS_USER}"; PRE_FAIL=1; }
if resolve_java_home; then
    log_info "WAS JAVA_HOME = ${WAS_JAVA_HOME}"
else
    log_error "JDK ${WAS_JAVA_VERSION} 을(를) 찾지 못했습니다. WAS_JAVA_HOME 을 지정하거나 JDK 설치를 확인하세요."
    PRE_FAIL=1
fi
[ "$PRE_FAIL" -eq 0 ] || exit 1

confirm_or_exit "VM${NODE_ID} 에 WEB/WAS HA 구성을 적용합니다. 계속할까요?"

MDIR="$(manifest_dir)"
BACKUP_STORE="${MDIR}/ha_backup"
mkdir -p "$BACKUP_STORE"

# 파일을 쓰기 전에 원본을 한 번만 백업하고 기록 (stdin 내용을 대상 파일에 기록)
write_managed_file() {
    local target="$1" mode="${2:-644}" owner="${3:-root:root}"
    if ! grep -qxF -e "NEW|${target}" -e "BACKUP|${target}" "${MDIR}/ha_files.txt" 2>/dev/null; then
        if [ -e "$target" ]; then
            local saved="${BACKUP_STORE}/$(echo "$target" | sed 's#/#__#g')"
            cp -a "$target" "$saved"
            manifest_record "ha_files.txt" "BACKUP|${target}"
        else
            manifest_record "ha_files.txt" "NEW|${target}"
        fi
    fi
    mkdir -p "$(dirname "$target")"
    cat > "$target"
    chmod "$mode" "$target"
    chown "$owner" "$target"
}

make_managed_dir() {
    local d="$1" owner="$2" mode="${3:-750}"
    if [ ! -d "$d" ]; then
        mkdir -p "$d"
        manifest_record "ha_created_dirs.txt" "$d"
    fi
    chown "$owner" "$d"
    chmod "$mode" "$d"
}

# ------------------------------------------------------------------------------
# 1. 톰캣 컨테이너 5개
# ------------------------------------------------------------------------------
INTERNAL_PROXIES="127\\.0\\.0\\.1"
for ip in "${ALL_IPS[@]}"; do INTERNAL_PROXIES="${INTERNAL_PROXIES}|$(echo "$ip" | sed 's/\./\\./g')"; done
[ -n "$WEB_VIP" ] && INTERNAL_PROXIES="${INTERNAL_PROXIES}|$(echo "$WEB_VIP" | sed 's/\./\\./g')"

make_managed_dir "$WAS_INSTANCE_DIR" "$WAS_OWNER" 750

SERVICES_JSON="["
for entry in "${WAS_INSTANCES[@]}"; do
    parse_instance "$entry"
    log_info "--- 컨테이너 ${INST_NAME}: /${INST_SVC} (HTTP ${INST_HTTP}, SHUTDOWN ${INST_SHUT}, CLUSTER ${INST_CLUSTER})"
    SERVICES_JSON="${SERVICES_JSON}{\"name\":\"${INST_SVC}\",\"instance\":\"${INST_NAME} (:${INST_HTTP})\"},"

    make_managed_dir "$INST_BASE" "$WAS_OWNER" 750
    for sub in bin conf logs temp webapps work lib; do
        make_managed_dir "${INST_BASE}/${sub}" "$WAS_OWNER" 750
    done
    # 기본 conf(web.xml, context.xml, logging.properties 등)는 CATALINA_HOME 것을 복사
    for f in "${TOMCAT_HOME}"/conf/*; do
        bn="$(basename "$f")"
        [ "$bn" = "server.xml" ] && continue
        [ -e "${INST_BASE}/conf/${bn}" ] || cp -a "$f" "${INST_BASE}/conf/${bn}"
    done

    # 클러스터 멤버: 같은 번호 컨테이너의 다른 2개 노드
    MEMBERS=""
    for idx in "${!PEER_IPS[@]}"; do
        MEMBERS="${MEMBERS}
            <Member className=\"org.apache.catalina.tribes.membership.StaticMember\"
                    host=\"${PEER_IPS[$idx]}\" port=\"${INST_CLUSTER}\"
                    uniqueId=\"{0,0,0,0,0,0,0,0,0,0,0,0,0,0,${INST_NO},${PEER_IDS[$idx]}}\"/>"
    done
    SHUTDOWN_WORD="SHUTDOWN_$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"

    write_managed_file "${INST_BASE}/conf/server.xml" 640 "$WAS_OWNER" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!--
  os-setup/linux2 HA 생성 파일 - VM${NODE_ID} 컨테이너 ${INST_NAME} (/${INST_SVC})
  직접 고치지 말고 config/ha/web_was_ha.env 를 바꾼 뒤 web_was_ha_apply.sh 재실행
-->
<Server port="${INST_SHUT}" shutdown="${SHUTDOWN_WORD}">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener" />
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener" />
  <Listener className="org.apache.catalina.mbeans.GlobalResourcesLifecycleListener" />
  <Listener className="org.apache.catalina.core.ThreadLocalLeakPreventionListener" />

  <GlobalNamingResources>
    <Resource name="UserDatabase" auth="Container" type="org.apache.catalina.UserDatabase"
              factory="org.apache.catalina.users.MemoryUserDatabaseFactory" pathname="conf/tomcat-users.xml" />
  </GlobalNamingResources>

  <Service name="Catalina">
    <!-- nginx 가 이 포트로 프록시한다 (AJP 미사용) -->
    <Connector port="${INST_HTTP}" protocol="HTTP/1.1" connectionTimeout="20000"
               maxThreads="200" URIEncoding="UTF-8" server="WAS" />

    <Engine name="Catalina" defaultHost="localhost">

      <!-- 세션 복제: VM1/VM2/VM3 의 ${INST_NAME} 끼리만 하나의 클러스터 (정적 멤버, 멀티캐스트 미사용) -->
      <Cluster className="org.apache.catalina.ha.tcp.SimpleTcpCluster" channelSendOptions="${WAS_CLUSTER_SEND_OPTIONS}">
        <Manager className="org.apache.catalina.ha.session.DeltaManager"
                 expireSessionsOnShutdown="false" notifyListenersOnReplication="true" />
        <Channel className="org.apache.catalina.tribes.group.GroupChannel">
          <Membership className="org.apache.catalina.tribes.membership.StaticMembershipService">
            <LocalMember className="org.apache.catalina.tribes.membership.StaticMember"
                         uniqueId="{0,0,0,0,0,0,0,0,0,0,0,0,0,0,${INST_NO},${NODE_ID}}"/>${MEMBERS}
          </Membership>
          <Receiver className="org.apache.catalina.tribes.transport.nio.NioReceiver"
                    address="${NODE_IP}" port="${INST_CLUSTER}" autoBind="0" selectorTimeout="5000" maxThreads="6" />
          <Sender className="org.apache.catalina.tribes.transport.ReplicationTransmitter">
            <Transport className="org.apache.catalina.tribes.transport.nio.PooledParallelSender" />
          </Sender>
          <Interceptor className="org.apache.catalina.tribes.group.interceptors.TcpPingInterceptor" staticOnly="true" />
          <Interceptor className="org.apache.catalina.tribes.group.interceptors.TcpFailureDetector" />
          <Interceptor className="org.apache.catalina.tribes.group.interceptors.MessageDispatchInterceptor" />
        </Channel>
        <Valve className="org.apache.catalina.ha.tcp.ReplicationValve"
               filter=".*\.gif|.*\.js|.*\.jpeg|.*\.jpg|.*\.png|.*\.htm|.*\.html|.*\.css|.*\.txt" />
        <ClusterListener className="org.apache.catalina.ha.session.ClusterSessionListener" />
      </Cluster>

      <Realm className="org.apache.catalina.realm.LockOutRealm">
        <Realm className="org.apache.catalina.realm.UserDatabaseRealm" resourceName="UserDatabase" />
      </Realm>

      <Host name="localhost" appBase="webapps" unpackWARs="true" autoDeploy="false" deployOnStartup="true">
        <!-- nginx 가 넘긴 X-Forwarded-For 로 실제 클라이언트 IP 를 로그/앱에 전달 -->
        <Valve className="org.apache.catalina.valves.RemoteIpValve"
               internalProxies="${INTERNAL_PROXIES}" remoteIpHeader="X-Forwarded-For" protocolHeader="X-Forwarded-Proto" />
        <Valve className="org.apache.catalina.valves.AccessLogValve" directory="logs"
               prefix="${INST_SVC}_access" suffix=".log" pattern="%a %t &quot;%r&quot; %s %b %Dms" />
        <Valve className="org.apache.catalina.valves.ErrorReportValve" showReport="false" showServerInfo="false" />
      </Host>
    </Engine>
  </Service>
</Server>
EOF

    write_managed_file "${INST_BASE}/bin/setenv.sh" 750 "$WAS_OWNER" <<EOF
#!/bin/bash
# os-setup/linux2 HA 생성 파일 - ${INST_NAME} (/${INST_SVC})
export JAVA_HOME="${WAS_JAVA_HOME}"
export CATALINA_PID="${INST_BASE}/temp/tomcat.pid"
CATALINA_OPTS="\${CATALINA_OPTS:-} ${WAS_HEAP_OPTS}"
CATALINA_OPTS="\${CATALINA_OPTS} -Djava.net.preferIPv4Stack=true -Djava.security.egd=file:/dev/./urandom"
CATALINA_OPTS="\${CATALINA_OPTS} -Dfile.encoding=UTF-8 -Dos.setup.instance=${INST_NAME} -Dos.setup.service=${INST_SVC}"
export CATALINA_OPTS
EOF

    # 샘플 앱: 해당 서비스 디렉터리가 비어 있거나 우리가 이전에 넣은 샘플일 때만 배포
    APP_DIR="${INST_BASE}/webapps/${INST_SVC}"
    if [ "$WAS_SAMPLE_DEPLOY" = "Y" ]; then
        if [ ! -e "$APP_DIR" ] || [ -f "${APP_DIR}/.os-setup-sample" ]; then
            [ -e "$APP_DIR" ] || manifest_record "ha_created_dirs.txt" "$APP_DIR"
            rm -rf "$APP_DIR"
            cp -a "${HA_TEMPLATE_DIR}/sample-app" "$APP_DIR"
            find "$APP_DIR" -type f \( -name '*.jsp' -o -name '*.xml' \) -exec sed -i \
                -e "s#@@SERVICE@@#${INST_SVC}#g" -e "s#@@INSTANCE@@#${INST_NAME}#g" \
                -e "s#@@NODE_ID@@#${NODE_ID}#g" -e "s#@@NODE_IP@@#${NODE_IP}#g" {} +
            touch "${APP_DIR}/.os-setup-sample"
            log_info "샘플 앱 배포: ${APP_DIR}"
        else
            log_info "실제 앱이 이미 있어 샘플 배포를 건너뜁니다: ${APP_DIR}"
        fi
    fi
    chown -R "$WAS_OWNER" "$INST_BASE"
done
SERVICES_JSON="${SERVICES_JSON%,}]"

# ------------------------------------------------------------------------------
# 2. systemd 등록 (톰캣 컨테이너 템플릿 유닛)
# ------------------------------------------------------------------------------
write_managed_file "/etc/systemd/system/tomcat-ha@.service" 644 <<EOF
# os-setup/linux2 HA 생성 파일 - 톰캣 컨테이너(%i = c1 ~ c5)
[Unit]
Description=Tomcat HA container %i (os-setup linux2)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=${WAS_USER}
Group=${WAS_GROUP}
Environment=CATALINA_HOME=${TOMCAT_HOME}
Environment=CATALINA_BASE=${WAS_INSTANCE_DIR%/}/%i
Environment=CATALINA_PID=${WAS_INSTANCE_DIR%/}/%i/temp/tomcat.pid
PIDFile=${WAS_INSTANCE_DIR%/}/%i/temp/tomcat.pid
ExecStart=${TOMCAT_HOME}/bin/startup.sh
ExecStop=${TOMCAT_HOME}/bin/shutdown.sh 20 -force
SuccessExitStatus=143
LimitNOFILE=65536
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# ------------------------------------------------------------------------------
# 3. nginx (WEB) - upstream 은 VM1~3 의 같은 번호 컨테이너
# ------------------------------------------------------------------------------
make_managed_dir "$WEB_DOC_ROOT" "$WEB_OWNER" 755
make_managed_dir "${WEB_DOC_ROOT%/}/static" "$WEB_OWNER" 755
make_managed_dir "${NGINX_HOME}/conf/conf.d" "root:root" 755

sed "s#@@SERVICES_JSON@@#${SERVICES_JSON}#" "${HA_TEMPLATE_DIR}/web/index.html" \
    | write_managed_file "${WEB_DOC_ROOT%/}/index.html" 644 "$WEB_OWNER"

write_managed_file "${NGINX_HOME}/conf/nginx.conf" 644 <<EOF
# os-setup/linux2 HA 생성 파일 - WEB VM${NODE_ID}
# master 는 root(80 포트), worker 는 ${WEB_USER} 계정으로 동작
user  ${WEB_USER} ${WEB_GROUP};
worker_processes  auto;
worker_rlimit_nofile 65535;
error_log  logs/error.log warn;
pid        logs/nginx.pid;

events {
    worker_connections  4096;
    multi_accept on;
}

http {
    include       mime.types;
    default_type  application/octet-stream;
    server_tokens off;

    log_format  main  '\$remote_addr - \$remote_user [\$time_local] "\$request" \$status \$body_bytes_sent '
                      '"\$http_referer" "\$http_user_agent" upstream=\$upstream_addr '
                      'rt=\$request_time urt=\$upstream_response_time';
    access_log  logs/access.log  main;

    sendfile        on;
    tcp_nopush      on;
    keepalive_timeout  65;
    client_max_body_size 50m;

    gzip on;
    gzip_types text/css application/javascript application/json text/plain;

    include conf.d/*.conf;
}
EOF

{
    echo "# os-setup/linux2 HA 생성 파일 - WEB VM${NODE_ID}"
    echo "# 서비스(톰캣 컨테이너)별 upstream: VM1/VM2/VM3 의 같은 번호 컨테이너로 분산"
    echo "# 1대가 응답하지 않으면 ${LB_MAX_FAILS}회 실패 후 ${LB_FAIL_TIMEOUT} 동안 제외하고 나머지로 재시도한다."
    for entry in "${WAS_INSTANCES[@]}"; do
        parse_instance "$entry"
        echo ""
        echo "upstream was_${INST_SVC} {"
        echo "    zone was_${INST_SVC} 64k;"
        for ip in "${ALL_IPS[@]}"; do
            echo "    server ${ip}:${INST_HTTP} max_fails=${LB_MAX_FAILS} fail_timeout=${LB_FAIL_TIMEOUT};"
        done
        echo "    keepalive 32;"
        echo "}"
    done
    cat <<EOF

server {
    listen       ${WEB_LISTEN_PORT} default_server;
    server_name  _;
    root         ${WEB_DOC_ROOT};
    index        index.html;

    # 공통 프록시 설정 (WAS 연동)
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host              \$host;
    proxy_set_header X-Real-IP         \$remote_addr;
    proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_connect_timeout ${LB_CONNECT_TIMEOUT};
    proxy_read_timeout    ${LB_READ_TIMEOUT};
    proxy_next_upstream error timeout http_502 http_503 http_504;
    proxy_next_upstream_tries 3;

    # 어느 WEB 노드가 응답했는지 (HA 확인 화면에서 사용)
    location = /ha-web-node {
        default_type application/json;
        add_header Cache-Control no-store always;
        return 200 '{"host":"\$hostname","addr":"\$server_addr","node":"VM${NODE_ID}"}';
    }

    # Vue.js 정적 파일
    location /static/ {
        expires 7d;
        access_log off;
    }

    # Vue 화면 (history 모드 라우팅 대비)
    location / {
        try_files \$uri \$uri/ /index.html;
    }
EOF
    for entry in "${WAS_INSTANCES[@]}"; do
        parse_instance "$entry"
        cat <<EOF

    # ${INST_NAME} - /${INST_SVC}/  ->  VM1~3:${INST_HTTP}
    location = /${INST_SVC} { return 301 /${INST_SVC}/; }
    location /${INST_SVC}/ {
        proxy_pass http://was_${INST_SVC};
        add_header X-Served-By-Web \$hostname always;
        add_header X-Upstream-Addr \$upstream_addr always;
    }
EOF
    done
    echo "}"
} | write_managed_file "${NGINX_HOME}/conf/conf.d/web_was_ha.conf" 644

if ! "${NGINX_HOME}/sbin/nginx" -t -q -c "${NGINX_HOME}/conf/nginx.conf"; then
    log_error "nginx 설정 문법 오류 - 위 메시지를 확인하세요. (롤백: ha/web_was_ha_rollback.sh)"
    exit 1
fi
log_success "nginx 설정 문법 검사 통과"

write_managed_file "/etc/systemd/system/nginx-ha.service" 644 <<EOF
# os-setup/linux2 HA 생성 파일 - WEB(nginx)
[Unit]
Description=nginx WEB (os-setup linux2 HA)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=${NGINX_HOME}/logs/nginx.pid
ExecStartPre=${NGINX_HOME}/sbin/nginx -t -q
ExecStart=${NGINX_HOME}/sbin/nginx
ExecReload=${NGINX_HOME}/sbin/nginx -s reload
ExecStop=${NGINX_HOME}/sbin/nginx -s quit
LimitNOFILE=65536
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# ------------------------------------------------------------------------------
# 4. keepalived (WEB VIP) - WEB_VIP 가 있을 때만
# ------------------------------------------------------------------------------
if [ -n "$WEB_VIP" ]; then
    if ! command -v keepalived >/dev/null 2>&1; then
        log_info "keepalived 설치 (dnf)"
        if dnf install -y keepalived >/dev/null 2>&1; then
            manifest_record "ha_packages.txt" "keepalived"
        else
            log_error "keepalived 설치 실패 - dnf 저장소를 확인하세요."
            exit 1
        fi
    fi
    IFACE="${WEB_VIP_INTERFACE:-$(detect_interface)}"
    if [ -z "$IFACE" ]; then
        log_error "VIP 를 올릴 NIC 를 찾지 못했습니다. WEB_VIP_INTERFACE 를 지정하세요."
        exit 1
    fi
    PRIORITY=$(( 160 - NODE_ID * 20 ))          # VM1 140, VM2 120, VM3 100
    STATE=$([ "$NODE_ID" = "1" ] && echo MASTER || echo BACKUP)
    AUTH_BLOCK=""
    if [ -n "$WEB_VRRP_PASS" ]; then
        AUTH_BLOCK="    authentication {
        auth_type PASS
        auth_pass ${WEB_VRRP_PASS:0:8}
    }"
    fi
    PEER_LINES=""
    for ip in "${PEER_IPS[@]}"; do PEER_LINES="${PEER_LINES}        ${ip}
"; done

    write_managed_file "/etc/keepalived/check_nginx.sh" 700 <<EOF
#!/bin/bash
# os-setup/linux2 HA 생성 파일 - 이 노드 nginx 가 응답하지 않으면 VIP 를 넘긴다
curl -fs -o /dev/null --max-time 2 http://127.0.0.1:${WEB_LISTEN_PORT}/ha-web-node
EOF

    write_managed_file "/etc/keepalived/keepalived.conf" 644 <<EOF
# os-setup/linux2 HA 생성 파일 - WEB VIP (VM${NODE_ID})
global_defs {
    router_id WEB_VM${NODE_ID}
    enable_script_security
    script_user root
}

vrrp_script chk_nginx {
    script "/etc/keepalived/check_nginx.sh"
    interval 2
    fall 2
    rise 2
    weight -60          # nginx 장애 시 우선순위를 낮춰 다른 노드로 VIP 이동
}

vrrp_instance WEB_VIP {
    state ${STATE}
    interface ${IFACE}
    virtual_router_id ${WEB_VRID}
    priority ${PRIORITY}
    advert_int 1
    # 클라우드는 멀티캐스트가 막힌 경우가 많아 unicast 로 VRRP 를 주고받는다
    unicast_src_ip ${NODE_IP}
    unicast_peer {
${PEER_LINES}    }
${AUTH_BLOCK}
    virtual_ipaddress {
        ${WEB_VIP}/${WEB_VIP_PREFIX} dev ${IFACE}
    }
    track_script {
        chk_nginx
    }
}
EOF
    log_info "keepalived 설정: VIP ${WEB_VIP} / ${IFACE} / ${STATE} / priority ${PRIORITY}"
fi

# ------------------------------------------------------------------------------
# 5. 방화벽 (firewalld 가 켜져 있을 때만)
# ------------------------------------------------------------------------------
open_fw() {
    local kind="$1" value="$2"
    if [ "$kind" = "port" ]; then
        firewall-cmd --permanent --query-port="$value" >/dev/null 2>&1 && return 0
        firewall-cmd --permanent --add-port="$value" >/dev/null && manifest_record "ha_firewall.txt" "port|${value}"
    else
        firewall-cmd --permanent --query-rich-rule="$value" >/dev/null 2>&1 && return 0
        firewall-cmd --permanent --add-rich-rule="$value" >/dev/null && manifest_record "ha_firewall.txt" "rich|${value}"
    fi
}
if [ "$HA_OPEN_FIREWALL" = "Y" ] && firewalld_active; then
    open_fw port "${WEB_LISTEN_PORT}/tcp"
    for entry in "${WAS_INSTANCES[@]}"; do
        parse_instance "$entry"
        open_fw port "${INST_HTTP}/tcp"
        open_fw port "${INST_CLUSTER}/tcp"
    done
    [ -n "$WEB_VIP" ] && open_fw rich 'rule protocol value="vrrp" accept'
    firewall-cmd --reload >/dev/null
    log_info "firewalld 포트 오픈 완료"
else
    log_info "firewalld 비활성 또는 HA_OPEN_FIREWALL=N - 방화벽 설정 건너뜀"
fi

# ------------------------------------------------------------------------------
# 6. 기동
# ------------------------------------------------------------------------------
systemctl daemon-reload

# install_nginx.sh 의 설치 검증용 임시 기동이 남아 있으면 정리
if [ -f "${NGINX_HOME}/logs/nginx.pid" ] && ! systemctl is-active --quiet nginx-ha; then
    "${NGINX_HOME}/sbin/nginx" -s quit 2>/dev/null; sleep 2
fi

START_FAIL=0
for entry in "${WAS_INSTANCES[@]}"; do
    parse_instance "$entry"
    unit="tomcat-ha@${INST_NAME}"
    grep -qxF "$unit" "${MDIR}/ha_units.txt" 2>/dev/null || manifest_record "ha_units.txt" "$unit"
    systemctl enable "$unit" >/dev/null 2>&1
    if systemctl restart "$unit"; then
        log_success "기동: ${unit} (/${INST_SVC} :${INST_HTTP})"
    else
        log_error "기동 실패: ${unit} - ${INST_BASE}/logs/catalina.out 확인"
        START_FAIL=1
    fi
done

grep -qxF "nginx-ha" "${MDIR}/ha_units.txt" 2>/dev/null || manifest_record "ha_units.txt" "nginx-ha"
systemctl enable nginx-ha >/dev/null 2>&1
if systemctl restart nginx-ha; then
    log_success "기동: nginx-ha (:${WEB_LISTEN_PORT})"
else
    log_error "기동 실패: nginx-ha - ${NGINX_HOME}/logs/error.log 확인"
    START_FAIL=1
fi

if [ -n "$WEB_VIP" ]; then
    grep -qxF "keepalived" "${MDIR}/ha_units.txt" 2>/dev/null || manifest_record "ha_units.txt" "keepalived"
    systemctl enable keepalived >/dev/null 2>&1
    systemctl restart keepalived && log_success "기동: keepalived (VIP ${WEB_VIP})" || { log_error "기동 실패: keepalived"; START_FAIL=1; }
fi

log_info "=================================================="
log_info " VM${NODE_ID} 구성 완료"
log_info "  WEB  : http://${NODE_IP}:${WEB_LISTEN_PORT}/  (HA 확인 화면)"
[ -n "$WEB_VIP" ] && log_info "  VIP  : http://${WEB_VIP}:${WEB_LISTEN_PORT}/"
log_info "  WAS  : 컨테이너 ${#WAS_INSTANCES[@]}개 - 3대 모두 적용 후 ha/web_was_ha_verify.sh 로 확인"
log_info "=================================================="

[ "$START_FAIL" -eq 0 ]
