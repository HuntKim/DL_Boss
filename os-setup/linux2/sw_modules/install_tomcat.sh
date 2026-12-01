#!/bin/bash
# ==========================================================
# Apache Tomcat 자동 설치 모듈 (install_tomcat.sh)
# ==========================================================
# 호출 규약: install_tomcat.sh <SW_VER>     (setup_sw.sh 가 호출)
#   매핑 예) tomcat_9.0.98_64b  ->  SW_VER = 9.0.98_64b
#   파일서버: ${FILE_URL}/tomcat_<SW_VER>/apache-tomcat-<버전>.tar.gz
#
# 이 모듈은 톰캣 "바이너리(CATALINA_HOME)" 1벌만 설치한다.
# 컨테이너(인스턴스) 5개 생성, server.xml(클러스터/포트), systemd 등록,
# nginx 연동은 HA 단계(ha/web_was_ha_apply.sh)에서 한다.
# JDK 1.8 과 함께 쓰므로 Tomcat 9.0.x 를 사용한다 (Tomcat 10.1+ 은 Java 11 이상 필요).
# ==========================================================

CURRENT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_DIR="$(cd "$CURRENT_DIR/../config" && pwd)"
COMMON_ENV="$CONFIG_DIR/linux_common.env"

if [ -f "$COMMON_ENV" ]; then
    source "$COMMON_ENV"
else
    echo "[ERROR] $COMMON_ENV 파일이 없습니다. (로깅 불가)"
    exit 1
fi

TARGET_HOSTNAME=$(hostname -s)
HOST_ENV_FILE="$CONFIG_DIR/env/${TARGET_HOSTNAME}.env"
[ -f "$HOST_ENV_FILE" ] && source "$HOST_ENV_FILE"

# TOMCAT_HOME / WAS_OWNER 는 HA 구성 파일과 같은 값을 써야 하므로
# 호스트 env 에 없으면 config/ha/web_was_ha.env 에서 가져온다.
if [ -z "${TOMCAT_HOME:-}" ] || [ -z "${WAS_OWNER:-}" ]; then
    [ -f "$CONFIG_DIR/ha/web_was_ha.local.env" ] && source "$CONFIG_DIR/ha/web_was_ha.local.env"
    source "$CONFIG_DIR/ha/web_was_ha.env"
fi

START_TIME=$(date +%s)

SW_VER="$1"
if [ -z "$SW_VER" ]; then
    log_error "설치할 Tomcat 버전 파라미터가 없습니다. (예: 9.0.98_64b)"
    exit 1
fi

REAL_VER=$(echo "$SW_VER" | cut -d'_' -f1)
DIR_NAME="tomcat_${SW_VER}"
TARGET_DIR="${TOMCAT_HOME%/}"
USER_ONLY="${WAS_OWNER%%:*}"

case "$REAL_VER" in
    9.*) ;;
    *) log_warn "Tomcat ${REAL_VER} - JDK 1.8 환경이면 9.0.x 를 권장합니다 (10.1 이상은 Java 11 필요)." ;;
esac

if ! id "$USER_ONLY" >/dev/null 2>&1; then
    log_error "WAS 계정(${USER_ONLY})이 없습니다. 계정 단계(account_gen.sh)를 먼저 실행하세요."
    exit 1
fi

log_info "[Tomcat 설치 시작] 버전: $REAL_VER | CATALINA_HOME: $TARGET_DIR | 소유자: $WAS_OWNER"

# ----------------------------------------------------------
# 이미 같은 버전이 설치돼 있으면 건너뜀 (멱등성)
# ----------------------------------------------------------
installed_version() {
    unzip -p "$TARGET_DIR/lib/catalina.jar" org/apache/catalina/util/ServerInfo.properties 2>/dev/null \
        | grep '^server.number=' | cut -d'=' -f2 | cut -d'.' -f1-3
}
if [ -f "$TARGET_DIR/lib/catalina.jar" ] && [ "$(installed_version)" = "$REAL_VER" ]; then
    log_success "Tomcat($REAL_VER)이(가) 이미 설치되어 있습니다: $TARGET_DIR (건너뜀)"
    exit 0
fi

# ----------------------------------------------------------
# 파일서버에서 설치 파일 찾기
#   디렉터리 목록이 HTML(href)이 아니라 일반 텍스트로 내려오는 서버도
#   있어서(Oracle Client 설치 때 실제로 겪음) 두 형식 모두 처리한다.
# ----------------------------------------------------------
DOWNLOAD_URL_DIR="${FILE_URL%/}/${DIR_NAME}/"
mkdir -p "$TEMP_DIR"
log_info "원격 서버($DOWNLOAD_URL_DIR)에서 설치 파일 검색 중..."

LISTING=$(curl -s -k -L "$DOWNLOAD_URL_DIR")
TAR_FILE_NAME=$(echo "$LISTING" | grep -ioE 'href="[^"]*apache-tomcat-[^"]+\.tar\.gz"' | cut -d'"' -f2 | sed 's#.*/##' | head -n 1)
if [ -z "$TAR_FILE_NAME" ]; then
    TAR_FILE_NAME=$(echo "$LISTING" | grep -oE 'apache-tomcat-[0-9.]+\.tar\.gz' | head -n 1)
fi
if [ -z "$TAR_FILE_NAME" ]; then
    log_error "원격 경로에서 apache-tomcat-*.tar.gz 를 찾을 수 없습니다: $DOWNLOAD_URL_DIR"
    exit 1
fi

SOURCE_FILE="$TEMP_DIR/$TAR_FILE_NAME"
log_info "설치 파일 다운로드: ${DOWNLOAD_URL_DIR}${TAR_FILE_NAME}"
if ! curl -f -s -k -L --retry 3 --retry-delay 3 "${DOWNLOAD_URL_DIR}${TAR_FILE_NAME}" -o "$SOURCE_FILE"; then
    log_error "다운로드 실패 (3회 재시도 초과)"
    exit 1
fi
if ! tar -tzf "$SOURCE_FILE" >/dev/null 2>&1; then
    log_error "압축 파일이 손상되었습니다: $SOURCE_FILE"
    exit 1
fi

# ----------------------------------------------------------
# 설치 (기존 다른 버전이 있으면 백업 후 교체)
# ----------------------------------------------------------
if [ -d "$TARGET_DIR" ] && [ -n "$(ls -A "$TARGET_DIR" 2>/dev/null)" ]; then
    BACKUP="${TARGET_DIR}.bak_$(date +%Y%m%d%H%M%S)"
    log_warn "기존 Tomcat 디렉터리를 백업합니다: $BACKUP"
    mv "$TARGET_DIR" "$BACKUP"
fi
mkdir -p "$TARGET_DIR"
if ! tar -xzf "$SOURCE_FILE" -C "$TARGET_DIR" --strip-components=1 --no-same-owner; then
    log_error "압축 해제 실패: $SOURCE_FILE"
    exit 1
fi

# CATALINA_HOME 은 바이너리 전용 - 기본 webapps(manager, examples 등)는 보안상 제거
rm -rf "$TARGET_DIR"/webapps/{docs,examples,host-manager,manager}
chown -R "$WAS_OWNER" "$TARGET_DIR"
chmod 750 "$TARGET_DIR"
chmod 755 "$TARGET_DIR"/bin/*.sh

if [ "$(installed_version)" = "$REAL_VER" ]; then
    log_success "Tomcat($REAL_VER) 설치 완료: $TARGET_DIR"
else
    log_error "설치 후 버전 확인 실패 (기대: $REAL_VER, 실제: $(installed_version))"
    exit 1
fi

rm -f "$SOURCE_FILE"
log_success "Tomcat 설치 소요 시간: $(( $(date +%s) - START_TIME ))초"
exit 0
