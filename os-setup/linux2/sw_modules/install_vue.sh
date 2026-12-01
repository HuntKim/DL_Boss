#!/bin/bash
# ==========================================================
# Vue.js 2 설치 모듈 (install_vue.sh)
# ==========================================================
# 호출 규약: install_vue.sh <SW_VER>     (setup_sw.sh 가 호출)
#   매핑 예) vue_2.7.16  ->  SW_VER = 2.7.16
#   파일서버: ${FILE_URL}/vue_<SW_VER>/vue.min.js  (vue.js 도 허용)
#
# Vue.js 는 브라우저에서 실행되는 라이브러리라 서버에는 "정적 파일"로 배치한다.
#   1) vue.min.js 를 nginx 문서 경로(VUE_DIR = ${WEB_DOC_ROOT}/static/vue)에 둔다
#      -> HA 확인 화면(/)과 서비스 화면이 /static/vue/vue.min.js 로 사용
#   2) (선택) VUE_CLI_INSTALL=Y 이고 Node.js(npm)가 있으면 Vue 2 용
#      @vue/cli 를 전역 설치 (서버에서 직접 빌드가 필요한 경우만)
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
if [ -z "${VUE_DIR:-}" ] || [ -z "${WEB_OWNER:-}" ]; then
    [ -f "$CONFIG_DIR/ha/web_was_ha.local.env" ] && source "$CONFIG_DIR/ha/web_was_ha.local.env"
    source "$CONFIG_DIR/ha/web_was_ha.env"
fi

SW_VER="$1"
if [ -z "$SW_VER" ]; then
    log_error "설치할 Vue.js 버전 파라미터가 없습니다. (예: 2.7.16)"
    exit 1
fi
REAL_VER=$(echo "$SW_VER" | cut -d'_' -f1)
case "$REAL_VER" in
    2.*) ;;
    *) log_error "이 모듈은 Vue.js 2.x 전용입니다. (요청: $REAL_VER)"; exit 1 ;;
esac

DIR_NAME="vue_${SW_VER}"
TARGET_FILE="${VUE_DIR%/}/vue.min.js"
log_info "[Vue.js 설치 시작] 버전: $REAL_VER | 배치 경로: $TARGET_FILE | 소유자: $WEB_OWNER"

# 이미 같은 버전이면 건너뜀 (파일 머리 주석에 "Vue.js v2.x.y" 가 들어 있음)
if [ -f "$TARGET_FILE" ] && head -c 300 "$TARGET_FILE" | grep -q "v${REAL_VER}"; then
    log_success "Vue.js($REAL_VER)이(가) 이미 배치되어 있습니다. (건너뜀)"
else
    DOWNLOAD_URL_DIR="${FILE_URL%/}/${DIR_NAME}/"
    mkdir -p "$TEMP_DIR"
    LISTING=$(curl -s -k -L "$DOWNLOAD_URL_DIR")
    JS_FILE=""
    for cand in vue.min.js vue.js; do
        if echo "$LISTING" | grep -q "$cand"; then JS_FILE="$cand"; break; fi
    done
    if [ -z "$JS_FILE" ]; then
        log_error "원격 경로에서 vue.min.js / vue.js 를 찾을 수 없습니다: $DOWNLOAD_URL_DIR"
        exit 1
    fi

    SOURCE_FILE="$TEMP_DIR/vue_${REAL_VER}_${JS_FILE}"
    if ! curl -f -s -k -L --retry 3 --retry-delay 3 "${DOWNLOAD_URL_DIR}${JS_FILE}" -o "$SOURCE_FILE"; then
        log_error "다운로드 실패: ${DOWNLOAD_URL_DIR}${JS_FILE}"
        exit 1
    fi
    if ! head -c 300 "$SOURCE_FILE" | grep -q "Vue.js v${REAL_VER}"; then
        log_warn "파일 머리말에서 'Vue.js v${REAL_VER}' 를 찾지 못했습니다. 버전을 확인하세요: $SOURCE_FILE"
    fi

    mkdir -p "$VUE_DIR"
    install -m 644 "$SOURCE_FILE" "$TARGET_FILE"
    chown -R "$WEB_OWNER" "${WEB_DOC_ROOT%/}/static"
    rm -f "$SOURCE_FILE"
    log_success "Vue.js($REAL_VER) 배치 완료: $TARGET_FILE"
fi

# ----------------------------------------------------------
# (선택) Vue CLI - 서버에서 Vue 2 프로젝트를 빌드해야 할 때만
# ----------------------------------------------------------
if [ "${VUE_CLI_INSTALL:-N}" = "Y" ]; then
    VUE_CLI_VERSION="${VUE_CLI_VERSION:-4.5.19}"   # Vue 2 프로젝트 기본 생성 버전
    if command -v npm >/dev/null 2>&1; then
        log_info "@vue/cli@${VUE_CLI_VERSION} 전역 설치 (Node.js 필요)"
        if npm install -g "@vue/cli@${VUE_CLI_VERSION}" >/dev/null 2>&1; then
            log_success "Vue CLI 설치 완료: $(vue --version 2>/dev/null)"
        else
            log_error "Vue CLI 설치 실패 (npm 레지스트리/프록시 확인)"
            exit 1
        fi
    else
        log_warn "VUE_CLI_INSTALL=Y 이지만 npm 이 없습니다. sw_mapping 에 nodejs 를 먼저 넣으세요. (Vue CLI 건너뜀)"
    fi
fi

exit 0
