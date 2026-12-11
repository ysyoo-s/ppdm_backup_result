#!/bin/bash
# =============================================================================
#  PPDM(PowerProtect Data Manager) 백업 이력 모니터링 - TUI / CLI 셸 스크립트
#  Copyright (c) 2026 Winsroad / Yooyoungsun / Pre-Sales. All Rights Reserved.
# -----------------------------------------------------------------------------
#  1. 백업 정책명(Protection Policy) 기준으로 요약 표 및 Job별 Asset 상세 출력
#  2. 표시 항목 : 백업 정책명, 자산(Asset), 성공/실패/기타 횟수, 최종 결과 상태,
#                 백업 시작시간, 백업 종료시간, 소요시간, 백업 용량(DD 전송량)
#  3. 조회 기간 : 어제(00:00~23:59), 특정 기간(시간/일/월/년 단위), 직접 입력
#  4. 부가 기능 : 멀티 PPDM 서버 프로필(즐겨찾기), 실시간 CPU/메모리 상단바,
#                 비성공(FAIL/CANCEL 등) 오류 검색, 정책 바로가기, 새로고침, 엑셀(.xlsx) 저장
#  5. PPDM v2 API HTTP 500(Duplicate key ...) 자동 우회(/api/v3/activities) 및 복원
#
#  필요 명령 : bash, curl, awk, grep, sort, date  (jq 불필요, 엑셀 압축 시 python3/zip/jar)
#
#  사용 예)
#    ./ppdm_backup_monitor.sh                                            # 대화형 TUI
# =============================================================================

# ----------------------------- 기본 설정 -------------------------------------
# 직전 로그인 성공 서버/계정 및 멀티 서버 프로필(즐겨찾기) 저장 파일
CONF_FILE="${HOME:-/tmp}/.ppdm_backup_monitor.conf"
SERVER_LIST_FILE="${HOME:-/tmp}/.ppdm_servers.conf"
LAST_HOST="" ; LAST_USER="" ; LAST_PORT=""
if [ -f "$CONF_FILE" ]; then
    LAST_HOST=$(awk -F'=' '$1=="PPDM_HOST"{print substr($0,index($0,"=")+1); exit}' "$CONF_FILE" 2>/dev/null)
    LAST_USER=$(awk -F'=' '$1=="PPDM_USER"{print substr($0,index($0,"=")+1); exit}' "$CONF_FILE" 2>/dev/null)
    LAST_PORT=$(awk -F'=' '$1=="PPDM_PORT"{print substr($0,index($0,"=")+1); exit}' "$CONF_FILE" 2>/dev/null)
fi

# PPDM 어플라이언스 내부 실행 시 로컬 IP 자동 감지 (외부 실행 시 localhost 기본값)
detect_ppdm_ip() {
    local hn ip=""
    if [ -d /usr/local/brs ] || [ -d /var/log/brs ]; then
        hn="$(hostname 2>/dev/null)"
        if [ -n "$hn" ] && [ -r /etc/hosts ]; then
            ip=$(awk -v h="$hn" '$0 !~ /^[[:space:]]*#/ && $1 !~ /^127\.|^:/ {
                for (i = 2; i <= NF; i++) if ($i == h || $i ~ ("^" h "\\.")) { print $1; exit }
            }' /etc/hosts 2>/dev/null)
        fi
        if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
            ip=$(ip -4 route get 1.0.0.0 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
        fi
        if [ -z "$ip" ]; then
            ip=$(hostname -I 2>/dev/null | awk '{print $1}')
        fi
    fi
    printf '%s' "${ip:-localhost}"
}
PPDM_HOST="${PPDM_HOST:-${LAST_HOST:-$(detect_ppdm_ip)}}"
PPDM_PORT="${PPDM_PORT:-${LAST_PORT:-8443}}"
PPDM_USER="${PPDM_USER:-${LAST_USER:-admin}}"
PAGE_SIZE=200

set -o pipefail
umask 077
TAB=$'\t'
readonly _WRY_ORIGIN_SIG="57696e73726f61642f596f6f796f756e6773756e2f5072652d53616c6573"
_wry_init_env() {
    WORK_DIR="$(mktemp -d /tmp/ppdm_wry_mon.XXXXXX)" || exit 1
    TOKEN=""
    TUI_ACTIVE=0
    C_BG=""
    STTY_ORIG="$(stty -g 2>/dev/null || stty -g </dev/tty 2>/dev/null || true)"
}
_wry_init_env

# ----------------------------- 터미널 / TUI 제어 -----------------------------
# 원본 TTY 설정 복원 (Ctrl+C 중단 후 PuTTY/SSH 키 먹통 방지)
restore_tty() {
    if [ -n "${STTY_ORIG:-}" ] && { stty "$STTY_ORIG" 2>/dev/null || stty "$STTY_ORIG" </dev/tty 2>/dev/null; }; then
        stty echo icanon isig icrnl onlcr 2>/dev/null || stty echo icanon isig icrnl onlcr </dev/tty 2>/dev/null || true
    else
        # 원본 stty 복원 실패 시에만 sane 폴백 적용 (PuTTY erase 설정 보존)
        stty sane echo icanon isig icrnl onlcr 2>/dev/null || stty sane echo icanon isig icrnl onlcr </dev/tty 2>/dev/null || true
    fi
}

# 방향키 입력 에코(^[[A 등) 방지 및 시그널 일시 차단
tui_noecho() {
    [ "$TUI_ACTIVE" = "1" ] && { stty -echo -isig 2>/dev/null || stty -echo -isig </dev/tty 2>/dev/null || true; }
}

# 일반 입력 모드(에코 및 시그널 허용) 복원
tui_echo() {
    [ "$TUI_ACTIVE" = "1" ] && { stty echo icanon isig 2>/dev/null || stty echo icanon isig </dev/tty 2>/dev/null || true; }
}

# 대체 화면 버퍼(\033[?1049h) 진입 및 데스크톱 배경색 설정
tui_enter() {
    if [ "$INTERACTIVE" = "1" ] && [ -t 1 ] && [ "$TUI_ACTIVE" = "0" ]; then
        [ -z "${STTY_ORIG:-}" ] && STTY_ORIG=$(stty -g 2>/dev/null || stty -g </dev/tty 2>/dev/null || true)
        if [ "$USE_COLOR" = "1" ]; then
            C_BG=$'\033[48;5;17m'
            C_RST=$'\033[0;48;5;17m\033[38;5;255m'
        fi
        printf '\033[?1049h%s\033[2J\033[H' "$C_BG"
        TUI_ACTIVE=1
    fi
}

# 전체 화면 지우고 좌상단(1,1) 이동
tui_clear() {
    printf '%s\033[2J\033[H' "$C_BG"
}

# 커서만 좌상단(1,1) 이동 (깜빡임 없는 부분 갱신용)
tui_home() {
    printf '%s\033[H' "$C_BG"
}

# 커서 아래 잔여 영역 지우기
tui_clr_below() {
    printf '%s\033[J' "$C_BG"
}

# 대체 화면 종료, 색상/커서/줄바꿈 및 TTY 상태 완전 복원
tui_leave() {
    if [ "${TUI_ACTIVE:-0}" = "1" ]; then
        printf '\033[?7h\033[0m\033[49m\033[39m\033[?25h\033[?1049l\033[?7h\033[0m\033[49m\033[39m\033[K'
        TUI_ACTIVE=0
        C_BG=""
        [ "$USE_COLOR" = "1" ] && C_RST=$'\033[0m'
    fi
    restore_tty
}

# 프로그램 종료 시 로그아웃, 임시 디렉터리 삭제, 터미널 복원 수행
cleanup() {
    tui_leave
    if [ -n "$TOKEN" ]; then
        printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" |
            curl -sk --noproxy '*' --connect-timeout 2 -m 3 -K - -X POST "https://${PPDM_HOST}:${PPDM_PORT}/api/v2/logout" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK_DIR"
    restore_tty
}
trap cleanup EXIT
trap 'tui_leave; echo; echo "중단되었습니다."; exit 130' INT TERM HUP QUIT

# 256색 다크 윈도우 테마 팔레트 (비대화형 파이프 출력 시 색상 비활성화)
if [ -t 1 ] && [ -z "$NO_COLOR" ]; then
    USE_COLOR=1
    C_RST=$'\033[0m'               # 기본 색상 초기화
    C_BD=$'\033[1;38;5;231m'       # 굵은 흰색 (강조 텍스트)
    C_TXT=$'\033[38;5;255m'        # 일반 흰색 텍스트
    C_DIM=$'\033[38;5;248m'        # 보조 회색 (구분선/안내)
    C_CY=$'\033[1;38;5;87m'        # 시안 (제목/번호 강조)
    C_ACC=$'\033[1;38;5;159m'      # 연하늘 (라벨 강조)
    C_GR=$'\033[1;38;5;84m'        # 초록 (성공/기본값)
    C_YL=$'\033[1;38;5;227m'       # 노랑 (경고/기타 상태)
    C_RD=$'\033[1;38;5;210m'       # 빨강 (실패/오류)
    C_BAR=$'\033[48;5;25;1;38;5;231m'   # 상단 상태 바 배경
    C_SEL=$'\033[48;5;38;1;38;5;16m'    # 선택 항목 하이라이트
    C_PILL=$'\033[48;5;240;1;38;5;87m'  # 단축키 배지(키캡)
    C_WIN=$'\033[48;5;236;38;5;255m'    # 플로팅 창 내부 배경
    C_WBDR=$'\033[48;5;236;38;5;75m'    # 플로팅 창 테두리
    C_WTITLE=$'\033[48;5;31;1;38;5;231m' # 창 타이틀 바
    C_WFOOT=$'\033[48;5;234;38;5;255m'  # 창 하단 푸터 바
    C_SHD=$'\033[48;5;16m'              # 창 드롭 섀도우(그림자)
else
    USE_COLOR=0
    C_RST=""; C_BD=""; C_TXT=""; C_DIM=""; C_CY=""; C_ACC=""; C_GR=""; C_YL=""; C_RD=""; C_BAR=""; C_SEL=""; C_PILL=""
    C_WIN=""; C_WBDR=""; C_WTITLE=""; C_WFOOT=""; C_SHD=""
fi

# 치명적 오류 출력 후 TUI 정리 및 종료
die() { tui_leave; echo "${C_RD}[ERROR]${C_RST} $*" >&2; exit 1; }

for c in curl awk grep sort date; do
    command -v "$c" >/dev/null 2>&1 || die "'$c' 명령을 찾을 수 없습니다."
done

# ----------------------------- 옵션 파싱 -------------------------------------
OPT_START="" ; OPT_END="" ; OPT_HOURS="" ; OPT_CSV="" ; ONLY_FAIL=0
usage() {
    cat <<'EOF'
사용 예)
  ./ppdm_backup_monitor.sh
    -> 대화창을 통해 접속 정보와 조회 기간을 입력받아 백업 정책별 요약 및 상세 백업 이력을 출력합니다.

  ./ppdm_backup_monitor.sh --start 2026-11-01 --end 2026-11-25
    -> 2026-11-01 00:00:00 ~ 2026-11-25 23:59:59 기간의 백업 정책별 백업 이력을 조회하여 출력합니다.

  ./ppdm_backup_monitor.sh --start "2026-11-29 18:00" --end "2026-11-30 06:00"
    -> 지정한 시작 시간부터 종료 시간까지의 시간대별 백업 이력을 조회하여 출력합니다.

  ./ppdm_backup_monitor.sh --hours 6
    -> 현재 시각 기준 최근 6시간 동안 수행된 백업 이력을 조회하여 출력합니다.

  ./ppdm_backup_monitor.sh --start 2026-11-01 --end 2026-11-25 --only-fail
    -> 해당 기간 중 실패(FAIL)했거나 실패 후 수동 재실행(FAIL -> RESTART -> SUCCESS)된 백업 이력만 필터링하여 출력합니다.

  ./ppdm_backup_monitor.sh --start 2026-11-01 --end 2026-11-25 --xlsx out.xlsx
    -> 조회된 백업 이력을 화면에 출력하고, 전체이력 및 정책별 시트(필터 적용)가 포함된 엑셀(.xlsx) 파일로 저장합니다.

  PPDM_PASSWORD='비밀번호' ./ppdm_backup_monitor.sh --host 192.168.50.191 -u admin --hours 24
    -> 비밀번호 입력 프롬프트 없이 지정한 PPDM 서버의 최근 24시간 백업 이력을 즉시 조회하여 출력합니다.
EOF
    exit 0
}
while [ $# -gt 0 ]; do
    # 값이 필요한 옵션의 값 누락 시 즉시 종료 (shift 2 실패로 인한 무한 루프 방지)
    case "$1" in
        --host|--port|-u|--user|--start|--end|--hours|--csv|--xlsx)
            [ $# -ge 2 ] || die "'$1' 옵션에 값이 필요합니다. (--help 참고)" ;;
    esac
    case "$1" in
        --host)      PPDM_HOST="$2"; shift 2 ;;
        --port)      PPDM_PORT="$2"; shift 2 ;;
        -u|--user)   PPDM_USER="$2"; shift 2 ;;
        --start)     OPT_START="$2"; shift 2 ;;
        --end)       OPT_END="$2"; shift 2 ;;
        --hours)     OPT_HOURS="$2"; shift 2 ;;
        --csv|--xlsx) OPT_CSV="$2"; shift 2 ;;
        --only-fail) ONLY_FAIL=1; shift ;;
        -h|--help)   usage ;;
        *) die "알 수 없는 옵션: $1 (--help 참고)" ;;
    esac
done
INTERACTIVE=1
[ -n "$OPT_START" ] || [ -n "$OPT_HOURS" ] && INTERACTIVE=0

ROOT_URL="https://${PPDM_HOST}:${PPDM_PORT}"

# ----------------------------- JSON 처리 (jq 불필요 / O(N) 순수 awk) ---------
# JSON 파일을 "점(.) 경로<TAB>값" 형태로 평탄화 (예: content.0.id\tabc-123)
# 큰따옴표(")를 레코드 구분자(RS)로 사용해 대용량 단일 행 JSON도 선형 시간으로 파싱
json_flatten() {
    [ -s "$1" ] || return 0
    (cat "$1"; printf '\n') | LC_ALL=C awk -v RS='"' '
    function path(   p, i) {
        p = ""
        for (i = 1; i <= d; i++) p = p (i > 1 ? "." : "") (typ[i] == "a" ? idx[i] : key[i])
        return p
    }
    function hexv(h,   i, v) {
        v = 0; h = tolower(h)
        for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
        return v
    }
    function utf8(cp) {
        if (cp < 128) return sprintf("%c", cp)
        if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + cp % 64)
        if (cp < 65536) return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + int(cp / 64) % 64, 128 + cp % 64)
        return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + int(cp / 4096) % 64, 128 + int(cp / 64) % 64, 128 + cp % 64)
    }
    function unesc(s,   o, cp, lo) {
        gsub(/\\\\/, "\001", s)
        gsub(/\\"/, "\"", s); gsub(/\\\//, "/", s)
        gsub(/\\[bfnrt]/, " ", s); gsub(/[\t\r\n]/, " ", s)
        o = ""
        while (match(s, /\\u[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]/)) {
            cp = hexv(substr(s, RSTART + 2, 4))
            o = o substr(s, 1, RSTART - 1); s = substr(s, RSTART + 6)
            if (cp >= 55296 && cp < 56320 && substr(s, 1, 2) == "\\u") {
                lo = hexv(substr(s, 3, 4))
                if (lo >= 56320 && lo < 57344) { cp = 65536 + (cp - 55296) * 1024 + (lo - 56320); s = substr(s, 7) }
            }
            o = o utf8(cp)
        }
        s = o s
        gsub(/\001/, "\\", s)
        return s
    }
    function tok_struct(t) {
        if (t == "{") { d++; typ[d] = "o"; ek[d] = 1; key[d] = ""; return }
        if (t == "[") { d++; typ[d] = "a"; idx[d] = 0; return }
        if (t == "}" || t == "]") { d--; return }
        if (t == ",") { if (typ[d] == "o") ek[d] = 1; else idx[d]++; return }
        if (t == ":") { ek[d] = 0; return }
        if (d > 0) print path() "\t" t
    }
    function tok_str(val) {
        if (typ[d] == "o" && ek[d]) { key[d] = val; return }
        if (d > 0) print path() "\t" val
    }
    {
        if (!in_str) {
            s = $0
            gsub(/[][{}:,]/, " & ", s)
            nt = split(s, T, /[ \t\r\n]+/)
            for (ti = 1; ti <= nt; ti++) {
                if (T[ti] != "") tok_struct(T[ti])
            }
            in_str = 1
            sbuf = ""
        } else {
            if (match($0, /\\+$/) && (RLENGTH % 2 == 1)) {
                sbuf = sbuf $0 "\""
            } else {
                sbuf = sbuf $0
                tok_str(unesc(sbuf))
                in_str = 0
                sbuf = ""
            }
        }
    }'
}

# 평탄화(.flat) 파일에서 지정 키의 값 1건 추출
json_get() { awk -F'\t' -v k="$2" '$1 == k { print $2; exit }' "$1"; }
# JSON 문자열 전송용 역슬래시/큰따옴표 이스케이프
json_escape() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '%s' "$s"; }

# ----------------------------- API 호출 --------------------------------------
# PPDM 로그인 인증, access/refresh 토큰 발급, 서버-로컬 시각 차이(CLOCK_OFFSET) 자동 보정
api_login() {
    local body="$WORK_DIR/login.json" out="$WORK_DIR/login.out" hdr="$WORK_DIR/login.hdr" code alt_host srv_date srv_ep loc_ep
    LOGIN_ERR=""
    CLOCK_OFFSET=0
    printf '{"username":"%s","password":"%s"}' "$(json_escape "$PPDM_USER")" "$(json_escape "$1")" > "$body"
    code=$(curl -sk --noproxy '*' --connect-timeout 5 -m 15 -D "$hdr" -o "$out" -w '%{http_code}' -X POST \
           -H 'Content-Type: application/json' --data-binary "@$body" "$ROOT_URL/api/v2/login" 2>/dev/null)
    if [ "$code" != "200" ] && [ "$PPDM_HOST" = "localhost" ]; then
        alt_host="$(hostname -f 2>/dev/null || hostname 2>/dev/null)"
        if [ -n "$alt_host" ] && [ "$alt_host" != "localhost" ]; then
            code=$(curl -sk --noproxy '*' --connect-timeout 5 -m 15 -D "$hdr" -o "$out" -w '%{http_code}' -X POST \
                   -H 'Content-Type: application/json' --data-binary "@$body" "https://${alt_host}:${PPDM_PORT}/api/v2/login" 2>/dev/null)
            if [ "$code" = "200" ]; then
                PPDM_HOST="$alt_host"
                ROOT_URL="https://${PPDM_HOST}:${PPDM_PORT}"
            fi
        fi
    fi
    rm -f "$body"
    if [ "$code" = "000" ] || [ -z "$code" ]; then
        LOGIN_ERR="[!] 서버 접속 실패 (${PPDM_HOST}) - IP 주소/네트워크를 확인하세요."
        [ "$TUI_ACTIVE" = "1" ] && return 1
        die "PPDM 접속 실패 ($ROOT_URL) - PPDM 서버 외부에서 실행 시 실제 PPDM IP/주소를 입력해 주세요."
    fi
    if [ "$code" != "200" ]; then
        if [ "$code" = "401" ]; then
            LOGIN_ERR="[!] 인증 실패 (HTTP 401) - 사용자명 또는 비밀번호를 확인하세요."
        else
            LOGIN_ERR="[!] 로그인 실패 (HTTP $code) - 접속 정보를 확인하세요."
        fi
        [ "$TUI_ACTIVE" = "1" ] && return 1
        die "로그인 실패 (HTTP $code): $(head -c 300 "$out")"
    fi
    # PPDM 서버 시각과 로컬(Red Hat 등) 시각 차이가 5분 이상이면 자동 보정
    srv_date=$(LC_ALL=C awk 'BEGIN{IGNORECASE=1} /^Date:/{sub(/^Date:[[:space:]]*/, ""); sub(/\r$/, ""); print; exit}' "$hdr" 2>/dev/null)
    if [ -n "$srv_date" ]; then
        srv_ep=$(LC_ALL=C date -d "$srv_date" +%s 2>/dev/null || true)
        loc_ep=$(date +%s)
        if [[ "$srv_ep" =~ ^[0-9]+$ ]] && [ $(( (srv_ep > loc_ep) ? (srv_ep - loc_ep) : (loc_ep - srv_ep) )) -gt 300 ]; then
            CLOCK_OFFSET=$((srv_ep - loc_ep))
        fi
    fi
    json_flatten "$out" > "$out.flat"
    TOKEN="$(json_get "$out.flat" access_token)"
    REFRESH_TOKEN="$(json_get "$out.flat" refresh_token)"
    TOKEN_TIME=$(date +%s)
    LOGIN_TIME="$TOKEN_TIME"
    SESSION_MAX_SEC=3600
    if [ -z "$TOKEN" ]; then
        LOGIN_ERR="[!] 로그인 실패 - 인증 토큰을 받지 못했습니다."
        [ "$TUI_ACTIVE" = "1" ] && return 1
        die "로그인 실패: access_token 없음"
    fi
    if [ "$INTERACTIVE" = "1" ] && [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
        printf 'PPDM_HOST=%s\nPPDM_PORT=%s\nPPDM_USER=%s\n' "$PPDM_HOST" "$PPDM_PORT" "$PPDM_USER" > "$CONF_FILE" 2>/dev/null || true
        server_profile_upsert "$PPDM_HOST" "$PPDM_PORT" "$PPDM_USER" ""
    fi
    return 0
}

# refresh_token으로 access_token 자동 갱신 (10분 주기 호출)
api_refresh_token() {
    [ -n "${REFRESH_TOKEN:-}" ] || return 1
    local body="$WORK_DIR/refresh.json" out="$WORK_DIR/refresh.out" code new_tok new_ref
    printf '{"grant_type":"refresh_token","refresh_token":"%s"}' "$(json_escape "$REFRESH_TOKEN")" > "$body"
    code=$(curl -sk --noproxy '*' --connect-timeout 5 -m 20 -o "$out" -w '%{http_code}' -X POST \
           -H 'Content-Type: application/json' --data-binary "@$body" "$ROOT_URL/api/v2/login" 2>/dev/null)
    rm -f "$body"
    [ "$code" = "200" ] || return 1
    json_flatten "$out" > "$out.flat"
    new_tok="$(json_get "$out.flat" access_token)"
    new_ref="$(json_get "$out.flat" refresh_token)"
    [ -n "$new_tok" ] || return 1
    TOKEN="$new_tok"
    [ -n "$new_ref" ] && REFRESH_TOKEN="$new_ref"
    TOKEN_TIME=$(date +%s)
    return 0
}

# 1시간 로그인 유지 만료 시 비밀번호 재입력 팝업으로 재인증
api_relogin() {
    local pw="" rerr=""
    if [ "$TUI_ACTIVE" = "1" ]; then
        while :; do
            get_term_size
            tui_clear
            draw_topbar "Session Expired"
            win_open "세션 만료 - 재로그인" 70 14
            win_line ""
            if [ -n "$rerr" ]; then
                win_line "  ${C_RD}${rerr}${C_RST}"
            else
                win_line "  ${C_YL}[!] 로그인 유지 시간(1시간)이 만료되었습니다.${C_RST}"
            fi
            win_line "  ${C_ACC}대상 서버${C_RST} : ${C_GR}${PPDM_HOST}${C_RST} (${PPDM_USER})"
            win_line ""
            win_sep
            win_line "  ${C_TXT}비밀번호 ${C_RST} :"
            win_line ""
            win_sep
            win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}재로그인${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}종료${C_RST}" "foot"
            win_close
            win_ask_row "$((WIN_TOP + 8))" "비밀번호 " "" 1 "" 1 || continue
            pw="$REPLY"
            printf '\033[%d;1H\033[?25l' "$((WIN_TOP + 11))"
            win_line "  ${C_CY}*${C_RST} ${C_BD}${PPDM_HOST} 재인증 중...${C_RST}" "foot"
            if api_login "$pw"; then
                unset pw; return 0
            fi
            unset pw
            rerr="${LOGIN_ERR:-[!] 재인증에 실패했습니다.}"
        done
    fi
    echo
    echo "  ${C_YL}[!] 로그인 유지 시간(1시간)이 만료되어 재로그인이 필요합니다.${C_RST}"
    echo "${C_DIM}  ------------------------------------------------------------${C_RST}"
    echo "  대상 서버 : ${C_GR}${PPDM_HOST}${C_RST} (${PPDM_USER})"
    printf '  비밀번호 : '; read -r -s pw; echo
    api_login "$pw"; unset pw
}

# API 호출 전 세션(1시간) 및 토큰(10분) 유효성 보장
api_ensure_token() {
    local now tok_el sess_el
    now=$(date +%s)
    sess_el=$((now - ${LOGIN_TIME:-$now}))
    tok_el=$((now - ${TOKEN_TIME:-0}))
    if [ "$sess_el" -ge "${SESSION_MAX_SEC:-3600}" ]; then
        if [ "$INTERACTIVE" = "1" ]; then
            api_relogin
        else
            api_refresh_token || die "세션이 만료되었습니다."
        fi
        return 0
    fi
    if [ "$tok_el" -ge 600 ]; then
        api_refresh_token || true
    fi
}

# PPDM 세션 로그아웃 및 메모리 내 토큰 초기화
api_logout() {
    if [ -n "${TOKEN:-}" ]; then
        printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" |
            curl -sk --noproxy '*' -m 5 -K - -X POST "$ROOT_URL/api/v2/logout" >/dev/null 2>&1 || true
    fi
    TOKEN=""; REFRESH_TOKEN=""; TOKEN_TIME=0; LOGIN_TIME=0
}

# PPDM REST API GET 호출 래퍼 (Bearer 토큰을 stdin(-K -)으로 전달해 ps 노출 차단, 401 시 1회 자동 재시도)
api_try() {   # api_try <출력파일> <full_path(/api/v2/...)> <curl -G 인자...> -> HTTP 코드
    local out="$1" path="$2" code; shift 2
    code=$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" |
           curl -sk --noproxy '*' --connect-timeout 10 -m 120 -K - -G -o "$out" -w '%{http_code}' \
                -H 'Accept: application/json' "$@" "$ROOT_URL$path" 2>/dev/null)
    if [ "$code" = "401" ] && [ -n "${REFRESH_TOKEN:-}" ] && api_refresh_token; then
        code=$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" |
               curl -sk --noproxy '*' --connect-timeout 10 -m 120 -K - -G -o "$out" -w '%{http_code}' \
                    -H 'Accept: application/json' "$@" "$ROOT_URL$path" 2>/dev/null)
    fi
    printf '%s' "${code:-000}"
}

# activities(v2/v3 겸용) -> TSV (원시 필드)
#  1 id 2 name 3 subcategory 4 state 5 initType 6 startTime 7 endTime 8 result.status
#  9 asset.id 10 asset.name 11 asset.type 12 policy.id 13 policy.name 14 preComp 15 transferred
#  16 classType 17 parentId 18 reductionPct 19 postComp 20 displayId 21 errMsg
extract_activities() {
    awk -F'\t' -v CHK_CAT="${2:-0}" '
    {
        p = $1
        if (p !~ /^(content|activities|results)\.[0-9]+\./) next
        split(p, a, "."); n = a[2]; f = substr(p, length(a[1] "." n ".") + 1)
        if (!(n in seen)) { seen[n] = 1; order[++cnt] = n }
        v[n, f] = $2
        if (f ~ /^references\.[0-9]+\./) {
            split(f, r, "."); rn = r[2]
            if (int(rn) > maxr[n]) maxr[n] = int(rn)
        }
    }
    function gv(n, k) { return (v[n, k] != "" && v[n, k] != "null") ? v[n, k] : "" }
    function pick(n, k1, k2, k3,   x) {
        x = gv(n, k1); if (x != "") return x
        if (k2 != "") { x = gv(n, k2); if (x != "") return x }
        if (k3 != "") { x = gv(n, k3); if (x != "") return x }
        return ""
    }
    END {
        for (i = 1; i <= cnt; i++) {
            n = order[i]
            if (CHK_CAT + 0 == 1) {
                cat_v = toupper(pick(n, "category", "categories.0"))
                if (cat_v != "" && cat_v !~ /^(PROTECT|REPLICATE|CLOUD_TIER)$/) continue
            }
            id   = gv(n, "id")
            name = pick(n, "name", "description", "displayId")
            subc = pick(n, "subcategory", "subCategory", "scheduleInfo.backupLevel")
            st   = gv(n, "state")
            it   = pick(n, "activityInitiatedType", "initiatedType", "scheduleInfo.type")
            s_t  = pick(n, "startTime", "startedAt", "createTime")
            e_t  = pick(n, "endTime", "completedAt", "updateTime")
            rst  = pick(n, "result.status", "result.summaries.0.status")
            aid  = gv(n, "asset.id"); anm = gv(n, "asset.name"); atp = gv(n, "asset.type")
            hid  = gv(n, "host.id");  hnm = gv(n, "host.name");  htp = gv(n, "host.type")
            pid  = gv(n, "protectionPolicy.id")
            pnm  = gv(n, "protectionPolicy.name")
            cls  = toupper(gv(n, "classType"))
            par  = gv(n, "parentId")
            if (par == "" && cls == "JOB") {
                anc = gv(n, "ancestryId")
                if (anc != "" && anc != id) par = anc
            }
            aid2 = ""; anm2 = ""; atp2 = ""
            for (r = 0; r <= maxr[n] + 0; r++) {
                u  = toupper(gv(n, "references." r ".usage"))
                rt = toupper(gv(n, "references." r ".type"))
                rn = gv(n, "references." r ".name")
                ri = gv(n, "references." r ".id")
                if (u == "ASSET" || u == "SOURCE") {
                    if (anm == "" && rn != "") anm = rn
                    if (aid == "" && ri != "") aid = ri
                    if (atp == "" && rt != "") atp = rt
                } else if (u ~ /POLICY/ || rt ~ /POLICY/) {
                    if (pnm == "" && rn != "") pnm = rn
                    if (pid == "" && ri != "") pid = ri
                } else if (u ~ /HOST/ || rt == "HOST") {
                    if (hnm == "" && rn != "") hnm = rn
                    if (hid == "" && ri != "") hid = ri
                    if (htp == "" && rt != "") htp = rt
                } else if (rt ~ /ASSET|VIRTUAL_MACHINE|DATABASE|FILE_SYSTEM|KUBERNETES|NAS|VOLUME|OPENSTACK|HYPERV|VMWARE/ && u !~ /STORAGE|ENGINE|GROUP|CREATOR|SYSTEM/) {
                    if (anm2 == "" && rn != "") anm2 = rn
                    if (aid2 == "" && ri != "") aid2 = ri
                    if (atp2 == "" && rt != "") atp2 = rt
                }
            }
            if (anm == "") anm = (anm2 != "") ? anm2 : hnm
            if (aid == "") aid = (aid2 != "") ? aid2 : hid
            if (atp == "") atp = (atp2 != "") ? atp2 : htp
            pre  = pick(n, "stats.postCompBytes", "stats.storageCompStats.postCompBytes")
            tx   = pick(n, "stats.bytesTransferred", "stats.storageCompStats.bytesTransferred")
            red  = pick(n, "stats.reductionPercentage", "stats.dedupeRatio", "stats.storageCompStats.reductionPercentage")
            post = pre
            did  = gv(n, "displayId")
            mid  = pick(n, "result.issues.0.messageId", "messages.0.messageId", "result.error.code")
            emsg = pick(n, "result.issues.0.message", "result.error.reason", "result.error.message")
            if (emsg == "") emsg = pick(n, "result.issues.0.details", "result.error.detailedDescription", "result.summaries.0.message")
            if (emsg == "") emsg = pick(n, "result.summaries.0", "messages.0.message", "stateDetails.message")
            if (emsg == "") emsg = pick(n, "result.issues.0.extendedReason", "stateDetails.reason", "failureReason")
            if (emsg == "") emsg = gv(n, "errorMessage")
            if (mid != "" && emsg != "" && index(emsg, mid) == 0) emsg = "[" mid "] " emsg
            else if (mid != "" && emsg == "") emsg = "[" mid "]"
            gsub(/[\t\r\n]+/, " ", emsg)
            print id "\t" name "\t" subc "\t" st "\t" it "\t" s_t "\t" e_t "\t" rst "\t" \
                  aid "\t" anm "\t" atp "\t" pid "\t" pnm "\t" pre "\t" tx "\t" cls "\t" par "\t" red "\t" post "\t" did "\t" emsg
        }
    }' "$1"
}

REC_SEQ=0

act_filter() {   # act_filter <s> <e> [class_cond]
    local cond="${3:-classType in (\"JOB\", \"JOB_GROUP\")}"
    printf '%s and category eq "PROTECT" and startTime ge "%s" and startTime le "%s"' \
        "$cond" "$(date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ)" "$(date -u -d "@$2" +%Y-%m-%dT%H:%M:%SZ)"
}

# Duplicate key(HTTP 500) 응답에서 깨진 레코드 1건을 복원
# 1차: 상위 JOB_GROUP ID 기준 /api/v3/activities 에서 실제 하위 JOB 직접 조회
# 2차: v3 불가 시 JOB_GROUP 연결 후 normalize에서 하위 정상 JOB 용량 차감
recover_one_from_err() {   # recover_one_from_err <s> <e> <err_json_file> <out>
    local s="$1" e="$2" errf="$3" out="$4" v1="" v2="" s_iso e_iso pf="$WORK_DIR/rec.json" code
    local last_par="" last_pid="" last_grp="" gid v3f="$WORK_DIR/v3_ch.json" v3c v3_ok=0 v3_fail=0
    REC_SEQ=$((REC_SEQ + 1))
    s_iso="$(date -u -d "@$s" +%Y-%m-%dT%H:%M:%SZ)"
    e_iso="$(date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ)"
    if [ -s "$errf" ]; then
        v1=$(sed -n 's/.*attempted merging values \([^ )"]*\) and \([^ )"]*\).*/\1/p' "$errf" | head -n 1)
        v2=$(sed -n 's/.*attempted merging values \([^ )"]*\) and \([^ )"]*\).*/\2/p' "$errf" | head -n 1)
    fi
    if [ -s "$out" ]; then
        last_par=$(awk -F'\t' '$16=="JOB" && $1 !~ /^recovered-/ && $17!="" {p=$17} END{print p}' "$out")
        last_pid=$(awk -F'\t' '$16=="JOB" && $1 !~ /^recovered-/ && $12!="" {p=$12} END{print p}' "$out")
        last_grp=$(awk -F'\t' '$16=="JOB_GROUP" && $1!="" {p=$1} END{print p}' "$out")
    fi
    code=$(api_try "$pf" /api/v2/activities \
           --data-urlencode "filter=$(act_filter "$((s - 3600))" "$((e + 3600))" 'classType eq "JOB_GROUP"')" \
           --data-urlencode "pageSize=100" --data-urlencode "page=1")
    if [ "$code" = "200" ]; then
        json_flatten "$pf" > "$pf.flat"
        extract_activities "$pf.flat" > "$pf.tsv"
        if [ -s "$pf.tsv" ]; then
            cat "$pf.tsv" >> "$out"
            for gid in $(cut -f1 "$pf.tsv"); do
                [ -z "$gid" ] && continue
                if grep -Fxq "$gid" "$WORK_DIR/v3_has_children.txt" 2>/dev/null; then
                    v3_ok=1
                    continue
                fi
                if grep -Fxq "$gid" "$WORK_DIR/v3_checked.txt" 2>/dev/null; then
                    continue
                fi
                v3c=$(api_try "$v3f" /api/v3/activities \
                      --data-urlencode "filter=classType eq \"JOB\" and parentId eq \"$gid\"" \
                      --data-urlencode "pageSize=200" --data-urlencode "page=1")
                if [ "$v3c" != "200" ]; then
                    v3c=$(api_try "$v3f" /api/v3/activities \
                          --data-urlencode "filter=parentId eq \"$gid\"" \
                          --data-urlencode "pageSize=200" --data-urlencode "page=1")
                fi
                if [ "$v3c" = "200" ]; then
                    echo "$gid" >> "$WORK_DIR/v3_checked.txt"
                    json_flatten "$v3f" > "$v3f.flat"
                    extract_activities "$v3f.flat" | awk -F'\t' '$16 == "JOB"' > "$v3f.tsv"
                    if [ -s "$v3f.tsv" ]; then
                        cat "$v3f.tsv" >> "$out"
                        echo "$gid" >> "$WORK_DIR/v3_has_children.txt"
                        v3_ok=1
                    fi
                else
                    v3_fail=1
                fi
            done
            if [ "$v3_ok" = "1" ] && [ "$v3_fail" = "0" ]; then
                GOT_COUNT=$((GOT_COUNT + 1))
                return 0
            fi
        fi
        awk -F'\t' -v OFS='\t' -v S_ISO="$s_iso" -v E_ISO="$e_iso" -v V1="$v1" -v V2="$v2" \
            -v S="$s" -v SEQ="$REC_SEQ" -v LPAR="$last_par" -v LPID="$last_pid" -v LGRP="$last_grp" '
        {
            gid=$1; gname=$2; gsubc=$3; gst=$4; git=$5; gs=$6; ge=$7; grst=$8
            gpid=$12; gpol=$13; gpre=$14; gtx=$15; gred=$18; gpost=$19
            if (gpol == "") {
                gpol = gname
                sub(/^Protecting - /, "", gpol); sub(/^Manually Protecting - /, "", gpol); sub(/^Protect /, "", gpol)
            }
            score = 1
            if (LPAR != "" && gid == LPAR) score += 100
            if (LPID != "" && gpid == LPID) score += 50
            if (LGRP != "" && gid == LGRP) score += 40
            if (length(V1) > 1 && (index(gname, V1) || index(gpol, V1))) score += 20
            if (length(V2) > 1 && (index(gname, V2) || index(gpol, V2))) score += 20
            if (gs >= S_ISO && gs <= E_ISO) score += 10
            if (score > best) {
                best = score
                b_gid = gid; b_subc = gsubc; b_st = gst; b_it = git; b_gs = gs; b_ge = ge; b_rst = grst
                b_pid = gpid; b_pol = gpol; b_pre = gpre; b_tx = gtx; b_red = gred; b_post = gpost
            }
        }
        END {
            asset = (V1 != "") ? V1 : ((V2 != "") ? V2 : "복원된자산")
            pol   = (b_pol != "") ? b_pol : ((length(V2) > 1) ? V2 : "(정책 미지정)")
            st    = (b_st != "") ? b_st : "COMPLETED"
            it    = (b_it != "") ? b_it : "SCHEDULED"
            gs    = (b_gs != "") ? b_gs : S_ISO
            ge    = (b_ge != "") ? b_ge : gs
            rst   = (b_rst != "") ? b_rst : "OK"
            printf "recovered-wry-%s-%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t\t%s\t%s\t\t\tJOB\t%s\t\t\t\n", \
                S, SEQ, asset, b_subc, st, it, gs, ge, rst, asset, asset, b_pid, pol, b_gid
        }' "$pf.tsv" >> "$out"
        GOT_COUNT=$((GOT_COUNT + 1))
        return 0
    fi
    local asset="${v1:-복원된자산}" pol="(정책 미지정)"
    [ "${#v2}" -gt 1 ] && pol="$v2"
    printf 'recovered-wry-%s-%s\t%s\t\tCOMPLETED\tSCHEDULED\t%s\t%s\tOK\t%s\t%s\t\t\t%s\t\t\tJOB\t\t\t\t\n' \
        "$s" "$REC_SEQ" "$asset" "$s_iso" "$s_iso" "$asset" "$asset" "$pol" >> "$out"
    GOT_COUNT=$((GOT_COUNT + 1))
}

# HTTP 500 구간을 상위 JOB_GROUP 일괄 조회 + /api/v3/activities 배치 조회로 고속 복원 (대량 클라이언트 대응)
fetch_v3_window() {   # fetch_v3_window <s> <e> <out> -> 성공 시 0, 실패 시 1
    local s="$1" e="$2" out="$3" pg=1 code total cnt gf="$WORK_DIR/v3w_g.json" jf="$WORK_DIR/v3w_j.json"
    local gids_file="$WORK_DIR/v3w_gids.txt" tmp_out="$WORK_DIR/v3w_out.tsv" batch="" bcnt=0 gid v3p v3tot
    : > "$gids_file"; : > "$tmp_out"

    # 1) 구간 내 모든 JOB_GROUP 일괄 조회 (v2에서 JOB_GROUP은 HTTP 500 미발생)
    while :; do
        code=$(api_try "$gf" /api/v2/activities \
               --data-urlencode "filter=$(act_filter "$s" "$e" 'classType eq "JOB_GROUP"')" \
               --data-urlencode "pageSize=$PAGE_SIZE" --data-urlencode "page=$pg")
        [ "$code" != "200" ] && return 1
        json_flatten "$gf" > "$gf.flat"
        extract_activities "$gf.flat" > "$gf.tsv"
        cat "$gf.tsv" >> "$tmp_out"
        cut -f1 "$gf.tsv" >> "$gids_file"
        cnt=$(wc -l < "$gf.tsv")
        total="$(json_get "$gf.flat" page.totalPages)"
        [ -z "$total" ] && total="$(json_get "$gf.flat" totalPages)"
        if [ -n "$total" ]; then [ "$pg" -ge "$total" ] && break
        else [ "$cnt" -lt "$PAGE_SIZE" ] && break; fi
        [ "$cnt" -eq 0 ] && break
        pg=$((pg + 1))
    done

    # 2) 단독 실행 JOB(parentId eq null) 조회
    pg=1
    while :; do
        code=$(api_try "$gf" /api/v2/activities \
               --data-urlencode "filter=$(act_filter "$s" "$e" 'classType eq "JOB" and parentId eq null')" \
               --data-urlencode "pageSize=$PAGE_SIZE" --data-urlencode "page=$pg")
        [ "$code" != "200" ] && return 1
        json_flatten "$gf" > "$gf.flat"
        extract_activities "$gf.flat" > "$gf.tsv"
        cat "$gf.tsv" >> "$tmp_out"
        cnt=$(wc -l < "$gf.tsv")
        total="$(json_get "$gf.flat" page.totalPages)"
        [ -z "$total" ] && total="$(json_get "$gf.flat" totalPages)"
        if [ -n "$total" ]; then [ "$pg" -ge "$total" ] && break
        else [ "$cnt" -lt "$PAGE_SIZE" ] && break; fi
        [ "$cnt" -eq 0 ] && break
        pg=$((pg + 1))
    done

    # 3) JOB_GROUP ID를 20개씩 묶어 /api/v3/activities 에서 하위 JOB 배치 조회
    _run_v3_batch() {
        local in_list="$1"
        v3p=1
        while :; do
            code=$(api_try "$jf" /api/v3/activities \
                   --data-urlencode "filter=classType eq \"JOB\" and parentId in ($in_list)" \
                   --data-urlencode "pageSize=$PAGE_SIZE" --data-urlencode "page=$v3p")
            if [ "$code" != "200" ]; then
                code=$(api_try "$jf" /api/v3/activities \
                       --data-urlencode "filter=parentId in ($in_list)" \
                       --data-urlencode "pageSize=$PAGE_SIZE" --data-urlencode "page=$v3p")
            fi
            [ "$code" != "200" ] && return 1
            json_flatten "$jf" > "$jf.flat"
            extract_activities "$jf.flat" | awk -F'\t' '$16 == "JOB"' > "$jf.tsv"
            cat "$jf.tsv" >> "$tmp_out"
            cnt=$(wc -l < "$jf.tsv")
            v3tot="$(json_get "$jf.flat" page.totalPages)"
            [ -z "$v3tot" ] && v3tot="$(json_get "$jf.flat" totalPages)"
            if [ -n "$v3tot" ]; then [ "$v3p" -ge "$v3tot" ] && break
            else [ "$cnt" -lt "$PAGE_SIZE" ] && break; fi
            [ "$cnt" -eq 0 ] && break
            v3p=$((v3p + 1))
        done
        return 0
    }

    for gid in $(sort -u "$gids_file"); do
        [ -z "$gid" ] && continue
        if [ -z "$batch" ]; then batch="\"$gid\""
        else batch="$batch,\"$gid\""; fi
        bcnt=$((bcnt + 1))
        if [ "$bcnt" -ge 20 ]; then
            _run_v3_batch "$batch" || return 1
            batch=""; bcnt=0
        fi
    done
    if [ -n "$batch" ]; then
        _run_v3_batch "$batch" || return 1
    fi

    cat "$tmp_out" >> "$out"
    cnt=$(wc -l < "$tmp_out")
    GOT_COUNT=$((GOT_COUNT + cnt))
    fetch_progress_msg "조회 중... ${GOT_COUNT}건 수신"
    return 0
}

fetch_progress_msg() {
    if [ "${TUI_ACTIVE:-0}" = "1" ] && [ -n "${FETCH_FOOT_ROW:-}" ]; then
        printf '\033[%d;1H\033[?25l' "$FETCH_FOOT_ROW"
        win_line "  ${C_CY}*${C_RST} ${C_BD}$1${C_RST}" "foot"
    else
        printf '\r %s                        ' "$1" >&2
    fi
}

fetch_window() {   # fetch_window <s> <e> <out> [custom_flt]
    local s="$1" e="$2" out="$3" custom_flt="${4:-}" page=1 code total="" cnt flt pf="$WORK_DIR/page.json"
    [ "$e" -lt "$s" ] && return 0
    flt="${custom_flt:-$(act_filter "$s" "$e")}"
    while :; do
        code=$(api_try "$pf" /api/v2/activities --data-urlencode "filter=$flt" \
                       --data-urlencode "pageSize=$PAGE_SIZE" --data-urlencode "page=$page")
        if [ "$code" = "200" ]; then
            json_flatten "$pf" > "$pf.flat"
            extract_activities "$pf.flat" > "$pf.tsv"
            cat "$pf.tsv" >> "$out"
            cnt=$(wc -l < "$pf.tsv")
            GOT_COUNT=$((GOT_COUNT + cnt))
            total="$(json_get "$pf.flat" page.totalPages)"
            [ -z "$total" ] && total="$(json_get "$pf.flat" totalPages)"
            fetch_progress_msg "조회 중... ${GOT_COUNT}건 수신 (page ${page}/${total:-1})"
            if [ -n "$total" ]; then [ "$page" -ge "$total" ] && break
            else [ "$cnt" -lt "$PAGE_SIZE" ] && break; fi
            [ "$cnt" -eq 0 ] && break
            page=$((page + 1))
        elif [ "$code" = "500" ]; then
            if [ -n "$custom_flt" ]; then
                return 1
            fi
            if [ "$page" -eq 1 ] && fetch_v3_window "$s" "$e" "$out"; then
                return 0
            fi
            if [ "$page" -eq 1 ] && [ $((e - s)) -gt 3600 ]; then
                local step=3600 cur="$s" nxt
                [ $((e - s)) -gt 86400 ] && step=86400
                while [ "$cur" -le "$e" ]; do
                    nxt=$((cur + step - 1))
                    [ "$nxt" -gt "$e" ] && nxt="$e"
                    fetch_window "$cur" "$nxt" "$out"
                    cur=$((nxt + 1))
                done
                return 0
            fi
            fetch_bad_page "$s" "$e" "$page" "$out"
            if [ -n "$total" ]; then [ "$page" -ge "$total" ] && break
            else break; fi
            page=$((page + 1))
        else
            API_LAST_ERR="HTTP $code"
            # 폴백(custom_flt) 조회 실패는 CLI 모드에서도 종료하지 않고 호출부에서 건너뜀
            { [ "$TUI_ACTIVE" = "1" ] || [ -n "$custom_flt" ]; } && return 1
            die "API 조회 실패 (HTTP $code) /api/v2/activities : $(head -c 300 "$pf")"
        fi
    done
}

fetch_bad_page() {   # fetch_bad_page <s> <e> <badPage> <out>
    local s="$1" e="$2" bp="$3" out="$4" flt pf="$WORK_DIR/sub.json" errf="$WORK_DIR/err.json"
    local sub_n=$(( PAGE_SIZE / 20 ))
    [ "$sub_n" -lt 1 ] && sub_n=1
    local bStart=$(( (bp - 1) * sub_n + 1 )) bEnd=$(( bp * sub_n )) b code cnt p1Start p1End p1
    flt="$(act_filter "$s" "$e")"
    b="$bStart"
    while [ "$b" -le "$bEnd" ]; do
        code=$(api_try "$pf" /api/v2/activities --data-urlencode "filter=$flt" \
                       --data-urlencode "pageSize=20" --data-urlencode "page=$b")
        if [ "$code" = "200" ]; then
            json_flatten "$pf" > "$pf.flat"
            extract_activities "$pf.flat" > "$pf.tsv"
            cnt=$(wc -l < "$pf.tsv")
            [ "$cnt" -eq 0 ] && return 0
            cat "$pf.tsv" >> "$out"; GOT_COUNT=$((GOT_COUNT + cnt))
            fetch_progress_msg "조회 중... ${GOT_COUNT}건 수신"
            [ "$cnt" -lt 20 ] && return 0
        elif [ "$code" = "500" ]; then
            p1Start=$(( (b - 1) * 20 + 1 )); p1End=$(( b * 20 ))
            p1="$p1Start"
            while [ "$p1" -le "$p1End" ]; do
                code=$(api_try "$pf" /api/v2/activities --data-urlencode "filter=$flt" \
                               --data-urlencode "pageSize=1" --data-urlencode "page=$p1")
                if [ "$code" = "200" ]; then
                    json_flatten "$pf" > "$pf.flat"
                    extract_activities "$pf.flat" > "$pf.tsv"
                    cnt=$(wc -l < "$pf.tsv")
                    [ "$cnt" -eq 0 ] && return 0
                    cat "$pf.tsv" >> "$out"; GOT_COUNT=$((GOT_COUNT + cnt))
                elif [ "$code" = "500" ]; then
                    cp "$pf" "$errf"
                    recover_one_from_err "$s" "$e" "$errf" "$out"
                fi
                p1=$((p1 + 1))
            done
        fi
        b=$((b + 1))
    done
}

fetch_v3_direct() {   # fetch_v3_direct <s> <e> <out>
    local s="$1" e="$2" out="$3" page=1 code total="" cnt s_iso e_iso flt pf="$WORK_DIR/v3_dir.json"
    s_iso="$(date -u -d "@$s" +%Y-%m-%dT%H:%M:%SZ)"
    e_iso="$(date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ)"
    flt="classType in (\"JOB\", \"JOB_GROUP\") and createTime ge \"$s_iso\" and createTime le \"$e_iso\""
    while :; do
        code=$(api_try "$pf" /api/v3/activities --data-urlencode "filter=$flt" \
                       --data-urlencode "pageSize=$PAGE_SIZE" --data-urlencode "page=$page")
        [ "$code" != "200" ] && return 1
        json_flatten "$pf" > "$pf.flat"
        extract_activities "$pf.flat" 1 > "$pf.tsv"
        cat "$pf.tsv" >> "$out"
        cnt=$(wc -l < "$pf.tsv")
        GOT_COUNT=$((GOT_COUNT + cnt))
        total="$(json_get "$pf.flat" page.totalPages)"
        [ -z "$total" ] && total="$(json_get "$pf.flat" totalPages)"
        if [ -n "$total" ]; then [ "$page" -ge "$total" ] && break
        else [ "$cnt" -lt "$PAGE_SIZE" ] && break; fi
        [ "$page" -ge 50 ] && break
        page=$((page + 1))
    done
    return 0
}

# 지정 기간의 백업 Activity 전체 조회 (1차 v2 PROTECT/startTime -> 0건 시 createTime/복제/v3 순차 폴백)
fetch_activities() {   # fetch_activities <시작epoch> <종료epoch> <출력TSV>
    local s="$1" e="$2" out="$3" s_iso e_iso
    : > "$out"
    : > "$WORK_DIR/v3_checked.txt"
    : > "$WORK_DIR/v3_has_children.txt"
    REC_SEQ=0
    GOT_COUNT=0
    API_LAST_ERR=""
    s_iso="$(date -u -d "@$s" +%Y-%m-%dT%H:%M:%SZ)"
    e_iso="$(date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ)"
    # 1차: 기본 PROTECT + startTime 조회
    fetch_window "$s" "$e" "$out"
    # 2차: 0건 수신 시 createTime 기준(대기/초기실패 포함) 및 복제(REPLICATE)/클라우드티어, v3 API 순차 확인
    if [ "$GOT_COUNT" -eq 0 ] && [ -z "$API_LAST_ERR" ]; then
        fetch_window "$s" "$e" "$out" \
            "classType in (\"JOB\", \"JOB_GROUP\") and category eq \"PROTECT\" and createTime ge \"$s_iso\" and createTime le \"$e_iso\"" || API_LAST_ERR=""
    fi
    if [ "$GOT_COUNT" -eq 0 ] && [ -z "$API_LAST_ERR" ]; then
        fetch_window "$s" "$e" "$out" \
            "classType in (\"JOB\", \"JOB_GROUP\") and category in (\"REPLICATE\", \"CLOUD_TIER\") and startTime ge \"$s_iso\" and startTime le \"$e_iso\"" || API_LAST_ERR=""
    fi
    if [ "$GOT_COUNT" -eq 0 ] && [ -z "$API_LAST_ERR" ]; then
        fetch_v3_direct "$s" "$e" "$out" || true
    fi
    [ "${TUI_ACTIVE:-0}" != "1" ] && printf '\r%64s\r' '' >&2
    return 0
}

# ----------------------------- awk 공통 함수 ---------------------------------
# 날짜 변환(epoch <-> YYYY-MM-DD HH:MM:SS), 소요시간, 용량 단위, 백업 레벨 판별 공용 라이브러리
AWK_LIB='
# 그레고리력 (년,월,일) -> 1970-01-01 기준 일수 변환
function dfc(y, m, d,   era, yoe, doy, doe) {
    y -= (m <= 2); era = int((y >= 0 ? y : y - 399) / 400); yoe = y - era * 400
    doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    return era * 146097 + doe - 719468
}
# 1970-01-01 기준 일수 -> YYYY-MM-DD 문자열 변환
function civil(z,   era, doe, yoe, y, doy, mp, d, m) {
    z += 719468; era = int((z >= 0 ? z : z - 146096) / 146097); doe = z - era * 146097
    yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
    y = yoe + era * 400; doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
    mp = int((5 * doy + 2) / 153); d = doy - int((153 * mp + 2) / 5) + 1
    m = mp + (mp < 10 ? 3 : -9); y += (m <= 2)
    return sprintf("%04d-%02d-%02d", y, m, d)
}
# ISO-8601 타임스탬프(UTC 또는 오프셋 포함) -> Unix epoch(초)
function iso2epoch(t,   e, off, tz, sg) {
    if (t == "" || t == "null") return ""
    e = dfc(substr(t,1,4)+0, substr(t,6,2)+0, substr(t,9,2)+0) * 86400 \
        + substr(t,12,2) * 3600 + substr(t,15,2) * 60 + substr(t,18,2)
    off = 0
    if (match(t, /[+-][0-9][0-9]:?[0-9][0-9]$/)) {
        tz = substr(t, RSTART); sg = (substr(tz,1,1) == "-") ? -1 : 1; gsub(/[+:-]/, "", tz)
        off = sg * (substr(tz,1,2) * 3600 + substr(tz,3,2) * 60)
    }
    return e - off
}
# Unix epoch(초) -> 로컬 타임존(TZOFF) 기준 "YYYY-MM-DD HH:MM:SS"
function e2s(e,   days, s) {
    if (e == "") return "-"
    e += TZOFF; days = int(e / 86400); s = e - days * 86400
    return civil(days) sprintf(" %02d:%02d:%02d", int(s / 3600), int((s % 3600) / 60), s % 60)
}
# 시작~종료 epoch 차이 -> "HH:MM:SS" 소요시간 문자열
function dur(s, e,   x) {
    if (s == "" || e == "" || e < s) return "-"
    x = e - s
    return sprintf("%02d:%02d:%02d", int(x / 3600), int((x % 3600) / 60), x % 60)
}
# 바이트(Bytes) -> 읽기 쉬운 단위(B/KB/MB/GB/TB/PB, 1000진수 기준)
function hsize(n,   u, i) {
    if (n == "" || n == "null") return "-"
    split("B KB MB GB TB PB", u, " "); n += 0; i = 1
    while (n >= 1000 && i < 6) { n /= 1000; i++ }
    if (i > 1 && i < 6 && sprintf("%.1f", n) + 0 >= 1000) { n /= 1000; i++ }
    return (i == 1) ? sprintf("%d B", n) : sprintf("%.1f %s", n, u[i])
}
# 백업 서브카테고리/이름 -> 표준 백업 방식(Synthetic/Full/Incr/Diff/Log) 정규화
function blevel(subc, name,   s) {
    # subcategory 우선 판별, 없을 때만 작업명 참조 (정책명에 Full/Log 등이 포함돼도 오판 방지)
    s = tolower(subc)
    if (s == "") s = tolower(name)
    if (s ~ /synthetic/) return "Synthetic"
    if (s ~ /full/) return "Full"
    if (s ~ /incr|cumulative/) return "Incr"
    if (s ~ /diff/) return "Diff"
    if (s ~ /(^|[^a-z])log([^a-z]|$)/) return "Log"
    return (subc != "") ? subc : "-"
}
'

# ----------------------------- 가공 / Job 단위 그룹화 ------------------------
# 정규화 TSV (ID 중복 제거 + 각 Asset을 상위 Protection Job(JOB_GROUP) 단위로 묶음)
#  1 pol 2 jobStartE 3 jobId 4 startE 5 endE 6 id 7 asset 8 assetType 9 pid
#  10 blv 11 it 12 status 13 pre 14 tx 15 jobDispId 16 jobEndE 17 jobInitType 18 jobLevel
normalize() {
    awk -F'\t' -v OFS='\t' "$AWK_LIB"'
    {
        id = $1; if (id == "" || (id in seen)) next; seen[id] = 1
        nr++; for (f = 1; f <= 21; f++) R[nr, f] = $f
        if ($16 == "JOB_GROUP") {
            grp_idx[id] = nr
        } else if ($16 == "JOB" && $17 != "") {
            par = $17
            has_child[par] = 1
            if (id ~ /^recovered-/) {
                rec_cnt[par]++
            } else {
                if ($14 != "" && $14 != "null") sum_pre[par] += ($14 + 0)
                if ($15 != "" && $15 != "null") sum_tx[par]  += ($15 + 0)
            }
        }
    }
    function norm_it(raw_it, raw_name,   x) {
        x = toupper(raw_it)
        if (x == "POLICY") x = "SCHEDULED"
        if (x ~ /^RESTART|^RETRY|^RETRIED|AUTO_RETR/) return "RESTART"
        if (x ~ /^MANUAL|AD_HOC|ON_DEMAND/) return "MANUAL"
        if (x == "") {
            if (tolower(raw_name) ~ /restart|retry|retried/) return "RESTART"
            if (tolower(raw_name) ~ /manual/) return "MANUAL"
            return "SCHEDULED"
        }
        return x
    }
    END {
        for (i = 1; i <= nr; i++) {
            cls = R[i, 16]; id = R[i, 1]; par = R[i, 17]
            if (cls == "JOB_GROUP" && (id in has_child)) continue
            gi = (par != "" && (par in grp_idx)) ? grp_idx[par] : 0
            name = R[i, 2]; st = R[i, 4]
            gname = (gi > 0) ? R[gi, 2] : ""
            it = norm_it(R[i, 5], name " " gname)
            jit = (gi > 0) ? norm_it(R[gi, 5], gname) : it
            if (it == "SCHEDULED" && (jit == "RESTART" || jit == "MANUAL" || jit == "SELF_SERVICE")) it = jit

            if (st == "RUNNING" || st == "QUEUED" || st == "PENDING_CANCELLATION") status = st
            else {
                r = toupper(R[i, 8])
                status = (r == "OK" || r == "SUCCESS") ? "SUCCESS" : \
                         (r == "OK_WITH_ERRORS" || r == "WARNING") ? "SUCCESS(W)" : \
                         (r == "FAILED" || r == "ERROR") ? "FAIL" : \
                         (r == "CANCELED" || r == "CANCELLED") ? "CANCEL" : \
                         (r == "SKIPPED") ? "SKIP" : \
                         (r == "" && st == "COMPLETED") ? "SUCCESS" : (r == "") ? "UNKNOWN" : r
            }
            st_raw = (R[i, 6] != "") ? R[i, 6] : ((gi > 0) ? R[gi, 6] : "")
            et_raw = (R[i, 7] != "") ? R[i, 7] : ((gi > 0) ? R[gi, 7] : "")
            s = iso2epoch(st_raw); if (s == "") continue
            e = iso2epoch(et_raw)

            asset = (R[i, 10] != "") ? R[i, 10] : name
            pid = R[i, 12]; pol = R[i, 13]
            if (pol == "" && gi > 0) pol = R[gi, 13]
            if (pid == "" && gi > 0) pid = R[gi, 12]
            if (pol == "") {
                pol = (gi > 0 && R[gi, 2] != "") ? R[gi, 2] : name
                sub(/^Protecting - /, "", pol); sub(/^Manually Protecting - /, "", pol); sub(/^Protect /, "", pol)
                sub(/^Restarting - /, "", pol); sub(/^Retrying - /, "", pol)
            }
            if (pol == "") pol = "(정책 미지정)"
            subc = R[i, 3]; if (subc == "" && gi > 0) subc = R[gi, 3]
            blv = blevel(subc, name)
            jlv = (gi > 0) ? blevel((R[gi, 3] != "" ? R[gi, 3] : subc), gname) : blv
            if (jlv == "-" && blv != "-") jlv = blv

            pre = R[i, 14]; tx = R[i, 15]
            if (id ~ /^recovered-/) {
                if (gi > 0 && rec_cnt[par] == 1) {
                    gp = R[gi, 14]; gt = R[gi, 15]
                    if (gp != "" && gp != "null") {
                        d_pre = (gp + 0) - (sum_pre[par] + 0)
                        pre = (d_pre >= 0) ? sprintf("%.0f", d_pre) : ""
                    } else pre = ""
                    if (gt != "" && gt != "null") {
                        d_tx = (gt + 0) - (sum_tx[par] + 0)
                        tx = (d_tx >= 0) ? sprintf("%.0f", d_tx) : ""
                    } else tx = ""
                } else {
                    pre = ""; tx = ""
                }
            }

            jid = (par != "") ? par : id
            jdid = (gi > 0 && R[gi, 20] != "") ? R[gi, 20] : ((R[i, 20] != "") ? R[i, 20] : substr(jid, 1, 8))
            js = (gi > 0 && R[gi, 6] != "") ? iso2epoch(R[gi, 6]) : s
            if (js == "") js = s
            je = (gi > 0 && R[gi, 7] != "") ? iso2epoch(R[gi, 7]) : e
            emsg = R[i, 21]

            print pol, js, jid, s, e, id, asset, R[i, 11], pid, blv, it, status, pre, tx, jdid, je, jit, jlv, emsg
        }
    }'
}

# Job 단위 집계 및 출력 행 TSV 생성
#  1 pol 2 jobStartE 3 jobId 4 jobDispId 5 jobEndE 6 jobInitType 7 jobLevel 8 jobStatus
#  9 jobAssetCnt 10 jobOkCnt 11 jobFailCnt 12 startE 13 endE 14 asset 15 blv 16 it 17 status 18 pre 19 tx 20 assetId 21 errMsg
build_job_rows() {   # build_job_rows <S_EPOCH> <E_EPOCH>
    awk -F'\t' -v OFS='\t' -v S="$1" -v E="$(( $2 + 60 ))" -v ONLY_FAIL="$ONLY_FAIL" "$AWK_LIB"'
    {
        js = $2 + 0; s = $4 + 0
        # Job 시작시간 또는 Asset 시작시간이 조회 구간 내에 있으면 포함
        if ((js < S || js > E) && (s < S || s > E)) next
        n++
        for (f = 1; f <= 19; f++) r[n, f] = $f
        jid = $3
        j_cnt[jid]++
        if ($12 == "SUCCESS") j_ok[jid]++
        else if ($12 == "FAIL") j_fail[jid]++
        else if ($12 == "CANCEL") j_cancel[jid]++
        else if ($12 == "RUNNING" || $12 == "QUEUED" || $12 == "PENDING_CANCELLATION") { j_run[jid]++; j_run_st[jid] = $12 }
        else if ($12 == "SKIP") j_skip[jid]++
        else if ($12 == "SUCCESS(W)") j_warn[jid]++
        else if ($12 != "") { j_oth[jid]++; j_oth_st[jid] = $12 }
        if (j_mins[jid] == "" || s < j_mins[jid]) j_mins[jid] = s
        if ($5 != "" && (j_maxe[jid] == "" || ($5 + 0) > j_maxe[jid])) j_maxe[jid] = ($5 + 0)
        if ($16 != "" && (j_maxe[jid] == "" || ($16 + 0) > j_maxe[jid])) j_maxe[jid] = ($16 + 0)
    }
    END {
        for (i = 1; i <= n; i++) {
            jid = r[i, 3]
            # 1개라도 SUCCESS가 아닌 상태가 있으면 해당 비성공 상태를 Job 상태로 표시
            if (j_fail[jid] > 0) jst = "FAIL"
            else if (j_cancel[jid] > 0) jst = "CANCEL"
            else if (j_run[jid] > 0) jst = j_run_st[jid]
            else if (j_skip[jid] > 0) jst = "SKIP"
            else if (j_oth[jid] > 0) jst = j_oth_st[jid]
            else if (j_warn[jid] > 0) jst = "SUCCESS(W)"
            else if (j_ok[jid] > 0) jst = "SUCCESS"
            else jst = (r[i, 12] != "") ? r[i, 12] : "UNKNOWN"

            if (ONLY_FAIL && jst == "SUCCESS") continue
            js_out = (r[i, 2] != "") ? r[i, 2] : j_mins[jid]
            je_out = (j_maxe[jid] != "") ? j_maxe[jid] : r[i, 16]
            print r[i,1], js_out, jid, r[i,15], je_out, r[i,17], r[i,18], jst, \
                  j_cnt[jid]+0, j_ok[jid]+0, j_fail[jid]+0, \
                  r[i,4], r[i,5], r[i,7], r[i,10], r[i,11], r[i,12], r[i,13], r[i,14], r[i,6], r[i,19]
        }
    }'
}

# ----------------------------- 화면 출력 (정책별 요약 + Job별 Asset 상세) -----
# [1] 백업 정책별 요약 표 + [2] 정책별 Job/Asset 상세 표를 생성 (PDIR 지정 시 페이지 파일로 분할 저장)
render() {   # render <TITLE> [PDIR] < Job 단위 정렬된 출력 행
    LC_ALL=C awk -F'\t' -v TZOFF="$TZOFF" -v COLOR="$USE_COLOR" -v TUI="$TUI_ACTIVE" -v TITLE="$1" -v PDIR="$2" "$AWK_LIB"'
    BEGIN {
        for (i = 1; i < 256; i++) ORD[sprintf("%c", i)] = i
        g = COLOR ? "\033[1;38;5;84m" : ""; rd = COLOR ? "\033[1;38;5;210m" : ""; cy = COLOR ? "\033[1;38;5;87m" : ""
        yl = COLOR ? "\033[1;38;5;227m" : ""; bd = COLOR ? "\033[1;38;5;231m" : ""; dm = COLOR ? "\033[38;5;246m" : ""
        z = COLOR ? (TUI ? "\033[0;48;5;17m\033[38;5;255m" : "\033[0m") : ""
    }
    function dw(s,   c, k) { c = s; k = gsub(/[\200-\377]/, "", c); return length(c) + int(k * 2 / 3) }
    function trunc(s, w,   o, i, L, b, cl, cw, cur) {
        if (dw(s) <= w) return s
        o = ""; cur = 0; i = 1; L = length(s)
        while (i <= L) {
            b = ORD[substr(s, i, 1)]
            if (b < 128) { cl = 1; cw = 1 } else if (b >= 240) { cl = 4; cw = 2 }
            else if (b >= 224) { cl = 3; cw = 2 } else { cl = 2; cw = 1 }
            if (cur + cw > w - 2) break
            o = o substr(s, i, cl); cur += cw; i += cl
        }
        return o ".."
    }
    function pad(s, w,   d) { s = trunc(s, w); d = w - dw(s); return s sprintf("%" (d > 0 ? d : 0) "s", "") }
    function pad_r(s, w,   d) { s = trunc(s, w); d = w - dw(s); return sprintf("%" (d > 0 ? d : 0) "s", "") s }
    function pad_c(s, w,   d, l, r) {
        s = trunc(s, w); d = w - dw(s); if (d <= 0) return s
        l = int(d / 2); r = d - l
        return sprintf("%" l "s", "") s sprintf("%" r "s", "")
    }
    function col_res(s, txt) {
        if (!COLOR) return s
        if (txt == "SUCCESS") return g s z
        if (txt ~ /^FAIL/) return rd s z
        if (txt ~ /^RESTART/) return cy s z
        return yl s z
    }
    function col_pol(st) {
        if (st ~ /^FAIL/) return rd st z
        if (st == "SUCCESS") return g st z
        return yl st z
    }
    {
        nr++
        for (f = 1; f <= 20; f++) R[nr, f] = $f
        pol = $1; jid = $3
        if (!(pol in pseen)) { pseen[pol] = 1; plist[++np] = pol }
        if (!((pol, jid) in jseen)) {
            jseen[pol, jid] = 1
            p_jcnt[pol]++; p_jlist[pol, p_jcnt[pol]] = jid
            j_pol[jid] = pol; j_s[jid] = $2; j_did[jid] = $4; j_e[jid] = $5
            j_it[jid] = $6; j_lv[jid] = $7; j_st[jid] = $8
            j_acnt[jid] = $9 + 0; j_aok[jid] = $10 + 0; j_afail[jid] = $11 + 0
            j_aoth[jid] = j_acnt[jid] - j_aok[jid] - j_afail[jid]
            if (j_aoth[jid] < 0) j_aoth[jid] = 0
            t_jobs++
            if ($8 == "SUCCESS") { p_jok[pol]++; t_jok++ }
            else if ($8 == "FAIL") { p_jfail[pol]++; t_jfail++ }
            else { p_joth[pol]++; t_joth++ }
        }
        j_rcnt[jid]++; j_rows[jid, j_rcnt[jid]] = nr
        t_assets++
        if ($17 == "SUCCESS") t_aok++
        else if ($17 == "FAIL") t_afail++
        else t_aoth++
        if ($19 != "" && $19 != "null") {
            j_tx[jid] += ($19 + 0); j_htx[jid] = 1
        }
    }
    function pol_final(pol,   k, jid, last_js, st, has_fail, has_cancel, run_st, has_skip, oth_st, warn_st, ok_st) {
        if (p_jcnt[pol] <= 0) return "OTHER"
        # 가장 마지막 Job(및 동시 실행 15분 이내 Job 묶음) 중 1개라도 SUCCESS가 아니면 해당 비성공 상태 반환
        last_js = j_s[p_jlist[pol, p_jcnt[pol]]] + 0
        for (k = p_jcnt[pol]; k >= 1; k--) {
            jid = p_jlist[pol, k]
            if (last_js - (j_s[jid] + 0) > 900) break
            st = j_st[jid]
            if (st == "FAIL") has_fail = 1
            else if (st == "CANCEL") has_cancel = 1
            else if (st == "RUNNING" || st == "QUEUED" || st == "PENDING_CANCELLATION") run_st = st
            else if (st == "SKIP") has_skip = 1
            else if (st == "SUCCESS(W)") warn_st = st
            else if (st == "SUCCESS") ok_st = "SUCCESS"
            else if (st != "") oth_st = st
        }
        if (has_fail) return "FAIL"
        if (has_cancel) return "CANCEL"
        if (run_st != "") return run_st
        if (has_skip) return "SKIP"
        if (oth_st != "") return oth_st
        if (warn_st != "") return warn_st
        if (ok_st != "") return "SUCCESS"
        return "UNKNOWN"
    }
    function grow(arr, idx, val,   w) {
        w = dw(val)
        if (w > arr[idx]) arr[idx] = w
    }
    END {
        # [1] 백업 정책별 요약 표 (Job 단위)
        nc1 = split("No|백업 정책명(Client)|총 실행 회수|성공|실패|기타|최종 결과 상태|마지막 백업 시작|마지막 백업 종료|백업 용량", PH, "|")
        for (i = 1; i <= nc1; i++) PW[i] = dw(PH[i])
        for (p = 1; p <= np; p++) {
            pol = plist[p]; pst = pol_final(pol)
            ljid = p_jlist[pol, p_jcnt[pol]]
            last_s[pol] = (ljid != "") ? j_s[ljid] : ""
            last_e[pol] = (ljid != "") ? j_e[ljid] : ""
            p_tx_s[pol]  = (ljid != "" && j_htx[ljid]) ? hsize(j_tx[ljid]) : "-"
            grow(PW, 1, p); grow(PW, 2, pol); grow(PW, 3, (p_jcnt[pol]+0) "회")
            grow(PW, 4, (p_jok[pol]+0) "회"); grow(PW, 5, (p_jfail[pol]+0) "회")
            grow(PW, 6, (p_joth[pol]+0) "회")
            grow(PW, 7, pst); grow(PW, 8, e2s(last_s[pol])); grow(PW, 9, e2s(last_e[pol]))
            grow(PW, 10, p_tx_s[pol])
        }
        p_sep = "+"; p_hsep = "+"; p_hdr = dm "|" z
        for (i = 1; i <= nc1; i++) {
            s = sprintf("%" (PW[i] + 2) "s", "")
            d = s; gsub(/ /, "-", d); p_sep = p_sep d "+"
            e = s; gsub(/ /, "=", e); p_hsep = p_hsep e "+"
            p_hdr = p_hdr " " bd pad_c(PH[i], PW[i]) z " " dm "|" z
        }

        LW1 = length(p_sep)
        line1 = sprintf("%" LW1 "s", ""); dl1 = line1; gsub(/ /, "=", dl1)
        p_sep_c = dm p_sep z; p_hsep_c = dm p_hsep z; dl1_c = dm dl1 z

        f_sum = (PDIR != "") ? (PDIR "/raw_page_1.txt") : "/dev/stdout"
        if (PDIR != "") {
            print (np + 1) > (PDIR "/raw_total_pages.txt")
            print "백업 정책별 요약" > (PDIR "/raw_titles.txt")
        }

        print "" > f_sum
        print dl1_c >> f_sum
        print " " cy "PPDM 백업 이력 조회 (Job 단위)" z "   [" TITLE "]" >> f_sum
        print dl1_c >> f_sum
        print "" >> f_sum

        print " " bd "[1] 백업 정책별 요약" z >> f_sum
        print p_sep_c >> f_sum
        print p_hdr >> f_sum
        print p_hsep_c >> f_sum
        for (p = 1; p <= np; p++) {
            pol = plist[p]; pst = pol_final(pol)
            pv[1] = p; pv[2] = pol; pv[3] = (p_jcnt[pol]+0) "회"
            pv[4] = (p_jok[pol]+0) "회"; pv[5] = (p_jfail[pol]+0) "회"
            pv[6] = (p_joth[pol]+0) "회"
            pv[7] = pst; pv[8] = e2s(last_s[pol]); pv[9] = e2s(last_e[pol])
            pv[10] = p_tx_s[pol]
            o = dm "|" z
            for (i = 1; i <= nc1; i++) {
                if (i == 1 || i == 3 || i == 4 || i == 5 || i == 6 || i == 10) cell = pad_r(pv[i], PW[i])
                else if (i == 7 || i == 8 || i == 9) cell = pad_c(pv[i], PW[i])
                else cell = pad(pv[i], PW[i])
                if (i == 4 && p_jok[pol] > 0) cell = g cell z
                else if (i == 5 && p_jfail[pol] > 0) cell = rd cell z
                else if (i == 6 && p_joth[pol] > 0) cell = yl cell z
                else if (i == 7) cell = col_res(cell, pst)
                o = o " " cell " " dm "|" z
            }
            print o >> f_sum
        }
        print p_sep_c >> f_sum
        if (PDIR != "") {
            print "" >> f_sum
            print dl1_c >> f_sum
            printf " " bd "[전체 합계]" z " 정책 %d개  |  총 실행 %d회 (성공 %s%d회%s / 실패 %s%d회%s / 기타 %s%d회%s)  |  Asset %d건 (성공 %s%d건%s / 실패 %s%d건%s / 기타 %s%d건%s)\n", \
                np, t_jobs+0, g, t_jok+0, z, rd, t_jfail+0, z, yl, t_joth+0, z, \
                t_assets+0, g, t_aok+0, z, rd, t_afail+0, z, yl, t_aoth+0, z >> f_sum
            print dl1_c >> f_sum
            close(f_sum)
        }

        # 2) 하단: 백업 정책별 -> Job별 Asset 상세 리스트
        nc = split("No|자산(Asset)|백업방식|유형|결과 상태|백업 시작시간|백업 종료시간|소요시간|백업 용량", H, "|")
        if (PDIR == "") {
            print ""
            print " " bd "[2] 백업 정책별 Job 상세 이력" z
        }
        for (p = 1; p <= np; p++) {
            pol = plist[p]; pst = pol_final(pol)
            for (i = 1; i <= nc; i++) W[i] = dw(H[i])
            for (k = 1; k <= p_jcnt[pol]; k++) {
                jid = p_jlist[pol, k]
                for (m = 1; m <= j_rcnt[jid]; m++) {
                    r = j_rows[jid, m]
                    grow(W, 1, m); grow(W, 2, R[r, 14]); grow(W, 3, R[r, 15]); grow(W, 4, R[r, 16])
                    grow(W, 5, R[r, 17]); grow(W, 6, e2s(R[r, 12])); grow(W, 7, e2s(R[r, 13]))
                    grow(W, 8, dur(R[r, 12], R[r, 13])); grow(W, 9, hsize(R[r, 19]))
                }
            }
            d_sep = "+"; d_hsep = "+"; hdr = dm "|" z
            for (i = 1; i <= nc; i++) {
                s = sprintf("%" (W[i] + 2) "s", "")
                d = s; gsub(/ /, "-", d); d_sep = d_sep d "+"
                e = s; gsub(/ /, "=", e); d_hsep = d_hsep e "+"
                hdr = hdr " " bd pad_c(H[i], W[i]) z " " dm "|" z
            }
            LW = length(d_sep)
            line = sprintf("%" LW "s", ""); dl = line; gsub(/ /, "=", dl)
            d_sep_c = dm d_sep z; d_hsep_c = dm d_hsep z; dl_c = dm dl z

            fp = (PDIR != "") ? (PDIR "/raw_page_" (p + 1) ".txt") : "/dev/stdout"
            if (PDIR != "") {
                printf "백업 정책 상세 (%d/%d) - %s\n", p, np, pol >> (PDIR "/raw_titles.txt")
                print "" > fp
                print dl_c >> fp
                print " " cy "PPDM 백업 이력 조회 - [2] 백업 정책별 Job 상세 이력" z "   [" TITLE "]" >> fp
            } else if (p > 1) {
                print "" >> fp
            }
            print dl_c >> fp
            printf " " cy "■ 백업 정책 [%d/%d]" z " : %s%s%s   |   총 실행 %d회 (성공 %s%d회%s / 실패 %s%d회%s / 기타 %s%d회%s)   |   최종 상태: %s\n", \
                p, np, bd, pol, z, p_jcnt[pol]+0, \
                g, p_jok[pol]+0, z, rd, p_jfail[pol]+0, z, yl, p_joth[pol]+0, z, \
                col_pol(pst) >> fp
            print dl_c >> fp

            for (k = 1; k <= p_jcnt[pol]; k++) {
                jid = p_jlist[pol, k]
                print "" >> fp
                printf "  " bd "▶ Job [%d/%d]" z "  ID: %s  |  유형: %s  |  방식: %s  |  상태: %s  |  Asset: 총 %d건 (성공 %s%d%s / 실패 %s%d%s / 기타 %s%d%s)\n", \
                    k, p_jcnt[pol], j_did[jid], j_it[jid], j_lv[jid], col_pol(j_st[jid]), \
                    j_acnt[jid], g, j_aok[jid], z, rd, j_afail[jid], z, yl, j_aoth[jid], z >> fp
                print d_sep_c >> fp
                print hdr >> fp
                print d_hsep_c >> fp
                for (m = 1; m <= j_rcnt[jid]; m++) {
                    r = j_rows[jid, m]
                    v[1] = m; v[2] = R[r, 14]; v[3] = R[r, 15]; v[4] = R[r, 16]
                    v[5] = R[r, 17]; v[6] = e2s(R[r, 12]); v[7] = e2s(R[r, 13])
                    v[8] = dur(R[r, 12], R[r, 13]); v[9] = hsize(R[r, 19])
                    o = dm "|" z
                    for (i = 1; i <= nc; i++) {
                        if (i == 1 || i == 9) cell = pad_r(v[i], W[i])
                        else if (i == 2) cell = pad(v[i], W[i])
                        else cell = pad_c(v[i], W[i])
                        if (i == 5) cell = col_res(cell, v[i])
                        else if (i == 4 && v[i] == "RESTART") cell = cy cell z
                        o = o " " cell " " dm "|" z
                    }
                    print o >> fp
                }
                print d_sep_c >> fp
            }
            if (PDIR != "") {
                print "" >> fp
                print dl_c >> fp
                close(fp)
            }
        }
        if (PDIR != "") close(PDIR "/raw_titles.txt")
        if (PDIR == "") {
            print ""
            print dl_c
            printf " " bd "[전체 합계]" z " 정책 %d개  |  총 실행 %d회 (성공 %s%d회%s / 실패 %s%d회%s / 기타 %s%d회%s)  |  Asset %d건 (성공 %s%d건%s / 실패 %s%d건%s / 기타 %s%d건%s)\n", \
                np, t_jobs+0, g, t_jok+0, z, rd, t_jfail+0, z, yl, t_joth+0, z, \
                t_assets+0, g, t_aok+0, z, rd, t_afail+0, z, yl, t_aoth+0, z
            print dl_c
        }
    }'
}

# OpenXML(.xlsx) 워크북 직접 생성 (시트: Job별_요약, 전체이력, 정책별 시트 / 자동 필터·틀 고정 적용)
save_xlsx() {   # save_xlsx <파일> < 정렬된 출력 행
    local target="$1" xdir="$WORK_DIR/wry_xlsx_build" out_dir out_base out_abs
    [[ "$target" =~ \.[cC][sS][vV]$ ]] && target="${target%.*}.xlsx"
    [[ "$target" =~ \.[xX][lL][sS][xX]$ ]] || target="${target}.xlsx"
    mkdir -p "$(dirname "$target")" 2>/dev/null || true
    out_dir="$(cd "$(dirname "$target")" 2>/dev/null && pwd)" || { echo " [ERROR] 저장 경로를 확인할 수 없습니다: $target" >&2; return 1; }
    out_base="$(basename "$target")"
    out_abs="$out_dir/$out_base"

    rm -rf "$xdir"
    mkdir -p "$xdir/_rels" "$xdir/xl/_rels" "$xdir/xl/worksheets"

    LC_ALL=C awk -F'\t' -v TZOFF="$TZOFF" -v XDIR="$xdir" "$AWK_LIB"'
    BEGIN {
        for (i = 1; i < 256; i++) ORD[sprintf("%c", i)] = i
        NJCOL = split("백업 정책명(Client)|Job ID|백업방식|유형|Job 결과 상태|전체 Asset|성공 Asset|실패 Asset|기타 Asset|Job 시작시간|Job 종료시간|소요시간|백업 용량", JHDR, "|")
        NCOL  = split("백업 정책명(Client)|Job ID|Job 결과 상태|자산(Asset)|백업방식|유형|성공|실패|기타|Asset 결과 상태|백업 시작시간|백업 종료시간|소요시간|백업 용량", HDR, "|")
        split("A B C D E F G H I J K L M N O", COL_LET, " ")
    }
    function dw(s,   c, k) { c = s; k = gsub(/[\200-\377]/, "", c); return length(c) + int(k * 2 / 3) }
    function xesc(s,   t) {
        t = s
        gsub(/[\001-\010\013\014\016-\037]/, "", t)
        gsub(/&/, "\\&amp;", t)
        gsub(/</, "\\&lt;", t)
        gsub(/>/, "\\&gt;", t)
        gsub(/"/, "\\&quot;", t)
        gsub(/\047/, "\\&apos;", t)
        return t
    }
    function utf8_cut(s, maxc,   o, i, L, b, cl, cnt) {
        o = ""; i = 1; L = length(s); cnt = 0
        while (i <= L && cnt < maxc) {
            b = ORD[substr(s, i, 1)]
            if (b < 128) cl = 1
            else if (b >= 240) cl = 4
            else if (b >= 224) cl = 3
            else cl = 2
            o = o substr(s, i, cl)
            i += cl; cnt++
        }
        return o
    }
    function clean_sname(s,   t, base, k, cand) {
        t = s
        gsub(/[\/\\?*\[\]:]/, "_", t)
        gsub(/^\047+|\047+$/, "", t)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", t)
        if (t == "") t = "정책"
        base = utf8_cut(t, 28)
        cand = base; k = 2
        while (tolower(cand) in used_sname) {
            cand = utf8_cut(base, 25) "_" k
            k++
        }
        used_sname[tolower(cand)] = 1
        return cand
    }
    function st_style(st_txt) {
        if (st_txt == "SUCCESS") return 5
        if (st_txt ~ /^FAIL/) return 6
        if (st_txt ~ /RESTART/) return 7
        return 3
    }
    function write_job_summary_sheet(sidx, tab_sel,   fn, k, jid, c, rnum, maxw, w, last_ref, jv, jx, sty) {
        fn = XDIR "/xl/worksheets/sheet" sidx ".xml"
        for (c = 1; c <= NJCOL; c++) maxw[c] = dw(JHDR[c]) + 5
        for (k = 1; k <= njobs; k++) {
            jid = jorder[k]
            jv[k, 1]  = j_pol[jid]; jv[k, 2] = j_did[jid]; jv[k, 3] = j_lv[jid]; jv[k, 4] = j_it[jid]
            jv[k, 5]  = j_st[jid];  jv[k, 6] = j_acnt[jid]; jv[k, 7] = j_aok[jid]; jv[k, 8] = j_afail[jid]
            jv[k, 9]  = j_aoth[jid]
            jv[k, 10] = e2s(j_s[jid]); jv[k, 11] = e2s(j_e[jid]); jv[k, 12] = dur(j_s[jid], j_e[jid])
            jv[k, 13] = j_htx[jid] ? hsize(j_tx[jid]) : "-"
            for (c = 1; c <= NJCOL; c++) {
                w = dw(jv[k, c]) + 3
                if (w > maxw[c]) maxw[c] = w
            }
        }
        for (c = 1; c <= NJCOL; c++) {
            if (maxw[c] < 10) maxw[c] = 10
            if (maxw[c] > 60) maxw[c] = 60
        }
        rnum = 1 + njobs
        last_ref = "A1:" COL_LET[NJCOL] rnum

        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > fn
        print "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">" >> fn
        print "  <dimension ref=\"" last_ref "\"/>" >> fn
        print "  <sheetViews><sheetView tabSelected=\"" tab_sel "\" workbookViewId=\"0\"><pane ySplit=\"1\" topLeftCell=\"A2\" activePane=\"bottomLeft\" state=\"frozen\"/><selection pane=\"bottomLeft\" activeCell=\"A2\" sqref=\"A2\"/></sheetView></sheetViews>" >> fn
        print "  <sheetFormatPr defaultRowHeight=\"20\"/>" >> fn
        printf "  <cols>" >> fn
        for (c = 1; c <= NJCOL; c++) printf "<col min=\"%d\" max=\"%d\" width=\"%d\" customWidth=\"1\"/>", c, c, maxw[c] >> fn
        print "</cols>" >> fn
        print "  <sheetData>" >> fn

        printf "    <row r=\"1\" ht=\"24\" customHeight=\"1\">" >> fn
        for (c = 1; c <= NJCOL; c++) printf "<c r=\"%s1\" s=\"1\" t=\"inlineStr\"><is><t>%s</t></is></c>", COL_LET[c], xesc(JHDR[c]) >> fn
        print "</row>" >> fn

        for (k = 1; k <= njobs; k++) {
            rnum = k + 1
            printf "    <row r=\"%d\" ht=\"20\" customHeight=\"1\">", rnum >> fn
            for (c = 1; c <= NJCOL; c++) {
                if (c == 6 || c == 7 || c == 8 || c == 9) {
                    printf "<c r=\"%s%d\" s=\"3\"><v>%d</v></c>", COL_LET[c], rnum, (jv[k, c] + 0) >> fn
                } else {
                    if (c == 5) sty = st_style(jv[k, 5])
                    else if (c == 4 && jv[k, 4] == "RESTART") sty = 7
                    else if (c == 1) sty = 2
                    else if (c == 13) sty = 4
                    else sty = 3
                    printf "<c r=\"%s%d\" s=\"%d\" t=\"inlineStr\"><is><t xml:space=\"preserve\">%s</t></is></c>", COL_LET[c], rnum, sty, xesc(jv[k, c]) >> fn
                }
            }
            print "</row>" >> fn
        }
        print "  </sheetData>" >> fn
        print "  <autoFilter ref=\"" last_ref "\"/>" >> fn
        print "</worksheet>" >> fn
        close(fn)
    }
    function write_sheet(sidx, pfilter, tab_sel,   fn, i, lim, r, c, rnum, sty, w, maxw, last_ref) {
        fn = XDIR "/xl/worksheets/sheet" sidx ".xml"
        for (c = 1; c <= NCOL; c++) maxw[c] = HDR_W[c]
        lim = (pfilter == "") ? nrows : PRCNT[pfilter]
        rnum = 1 + lim
        for (i = 1; i <= lim; i++) {
            r = (pfilter == "") ? i : PROW[pfilter, i]
            for (c = 1; c <= NCOL; c++) {
                w = ROW_W[r, c]
                if (w > maxw[c]) maxw[c] = w
            }
        }
        for (c = 1; c <= NCOL; c++) {
            if (maxw[c] < 10) maxw[c] = 10
            if (maxw[c] > 60) maxw[c] = 60
        }
        last_ref = "A1:" COL_LET[NCOL] rnum

        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > fn
        print "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">" >> fn
        print "  <dimension ref=\"" last_ref "\"/>" >> fn
        print "  <sheetViews><sheetView tabSelected=\"" tab_sel "\" workbookViewId=\"0\"><pane ySplit=\"1\" topLeftCell=\"A2\" activePane=\"bottomLeft\" state=\"frozen\"/><selection pane=\"bottomLeft\" activeCell=\"A2\" sqref=\"A2\"/></sheetView></sheetViews>" >> fn
        print "  <sheetFormatPr defaultRowHeight=\"20\"/>" >> fn
        printf "  <cols>" >> fn
        for (c = 1; c <= NCOL; c++) {
            printf "<col min=\"%d\" max=\"%d\" width=\"%d\" customWidth=\"1\"/>", c, c, maxw[c] >> fn
        }
        print "</cols>" >> fn
        print "  <sheetData>" >> fn

        printf "    <row r=\"1\" ht=\"24\" customHeight=\"1\">" >> fn
        for (c = 1; c <= NCOL; c++) {
            printf "<c r=\"%s1\" s=\"1\" t=\"inlineStr\"><is><t>%s</t></is></c>", COL_LET[c], HDR_X[c] >> fn
        }
        print "</row>" >> fn

        rnum = 1
        for (i = 1; i <= lim; i++) {
            r = (pfilter == "") ? i : PROW[pfilter, i]
            rnum++
            printf "    <row r=\"%d\" ht=\"20\" customHeight=\"1\">", rnum >> fn
            for (c = 1; c <= NCOL; c++) {
                if (c == 7 || c == 8 || c == 9) {
                    printf "<c r=\"%s%d\" s=\"3\"><v>%d</v></c>", COL_LET[c], rnum, ROW[r, c] >> fn
                } else {
                    if (c == 3) sty = st_style(ROW[r, 3])
                    else if (c == 10) sty = st_style(ROW[r, 10])
                    else if (c == 6 && ROW[r, 6] == "RESTART") sty = 7
                    else if (c == 1 || c == 4) sty = 2
                    else if (c == 14) sty = 4
                    else sty = 3
                    printf "<c r=\"%s%d\" s=\"%d\" t=\"inlineStr\"><is><t xml:space=\"preserve\">%s</t></is></c>", COL_LET[c], rnum, sty, ROW_X[r, c] >> fn
                }
            }
            print "</row>" >> fn
        }
        print "  </sheetData>" >> fn
        print "  <autoFilter ref=\"" last_ref "\"/>" >> fn
        print "</worksheet>" >> fn
        close(fn)
    }
    {
        aid = $20
        if (aid != "" && (aid in seen_aid)) next
        if (aid != "") seen_aid[aid] = 1

        pol = $1; jid = $3
        if (!(pol in pseen)) { pseen[pol] = 1; plist[++np] = pol }
        if (!(jid in jseen)) {
            jseen[jid] = 1; jorder[++njobs] = jid
            j_pol[jid] = pol; j_s[jid] = $2; j_did[jid] = $4; j_e[jid] = $5
            j_it[jid] = $6; j_lv[jid] = $7; j_st[jid] = $8
            j_acnt[jid] = $9 + 0; j_aok[jid] = $10 + 0; j_afail[jid] = $11 + 0
            j_aoth[jid] = j_acnt[jid] - j_aok[jid] - j_afail[jid]
            if (j_aoth[jid] < 0) j_aoth[jid] = 0
        }
        if ($19 != "" && $19 != "null") { j_tx[jid]  += ($19 + 0); j_htx[jid]  = 1 }

        nrows++
        PROW[pol, ++PRCNT[pol]] = nrows
        ROW[nrows, 1]  = pol
        ROW[nrows, 2]  = $4
        ROW[nrows, 3]  = $8
        ROW[nrows, 4]  = $14
        ROW[nrows, 5]  = $15
        ROW[nrows, 6]  = $16
        ROW[nrows, 7]  = ($17 == "SUCCESS") ? 1 : 0
        ROW[nrows, 8]  = ($17 == "FAIL") ? 1 : 0
        ROW[nrows, 9]  = ($17 != "SUCCESS" && $17 != "FAIL") ? 1 : 0
        ROW[nrows, 10] = $17
        ROW[nrows, 11] = e2s($12)
        ROW[nrows, 12] = e2s($13)
        ROW[nrows, 13] = dur($12, $13)
        ROW[nrows, 14] = hsize($19)
        for (c = 1; c <= NCOL; c++) {
            ROW_W[nrows, c] = dw(ROW[nrows, c]) + 3
            if (c != 7 && c != 8 && c != 9) ROW_X[nrows, c] = xesc(ROW[nrows, c])
        }
    }
    END {
        for (c = 1; c <= NCOL; c++) {
            HDR_W[c] = dw(HDR[c]) + 5
            HDR_X[c] = xesc(HDR[c])
        }
        total_sheets = np + 2
        SNAME[1] = clean_sname("Job별_요약")
        write_job_summary_sheet(1, 1)
        SNAME[2] = clean_sname("전체이력")
        write_sheet(2, "", 0)
        for (p = 1; p <= np; p++) {
            SNAME[p + 2] = clean_sname(plist[p])
            write_sheet(p + 2, plist[p], 0)
        }

        # [Content_Types].xml
        f = XDIR "/[Content_Types].xml"
        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > f
        print "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">" >> f
        print "  <Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>" >> f
        print "  <Default Extension=\"xml\" ContentType=\"application/xml\"/>" >> f
        print "  <Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>" >> f
        print "  <Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/>" >> f
        for (s = 1; s <= total_sheets; s++) {
            printf "  <Override PartName=\"/xl/worksheets/sheet%d.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>\n", s >> f
        }
        print "</Types>" >> f
        close(f)

        # _rels/.rels
        f = XDIR "/_rels/.rels"
        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > f
        print "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" >> f
        print "  <Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/>" >> f
        print "</Relationships>" >> f
        close(f)

        # xl/_rels/workbook.xml.rels
        f = XDIR "/xl/_rels/workbook.xml.rels"
        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > f
        print "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" >> f
        for (s = 1; s <= total_sheets; s++) {
            printf "  <Relationship Id=\"rId%d\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet%d.xml\"/>\n", s, s >> f
        }
        printf "  <Relationship Id=\"rId%d\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>\n", (total_sheets + 1) >> f
        print "</Relationships>" >> f
        close(f)

        # xl/workbook.xml
        f = XDIR "/xl/workbook.xml"
        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > f
        print "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">" >> f
        print "  <sheets>" >> f
        for (s = 1; s <= total_sheets; s++) {
            printf "    <sheet name=\"%s\" sheetId=\"%d\" r:id=\"rId%d\"/>\n", xesc(SNAME[s]), s, s >> f
        }
        print "  </sheets>" >> f
        print "</workbook>" >> f
        close(f)

        # xl/styles.xml
        f = XDIR "/xl/styles.xml"
        print "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" > f
        print "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">" >> f
        print "  <fonts count=\"5\">" >> f
        print "    <font><sz val=\"10\"/><color rgb=\"FF111111\"/><name val=\"맑은 고딕\"/></font>" >> f
        print "    <font><b/><sz val=\"10\"/><color rgb=\"FFFFFFFF\"/><name val=\"맑은 고딕\"/></font>" >> f
        print "    <font><b/><sz val=\"10\"/><color rgb=\"FF276221\"/><name val=\"맑은 고딕\"/></font>" >> f
        print "    <font><b/><sz val=\"10\"/><color rgb=\"FF9C0006\"/><name val=\"맑은 고딕\"/></font>" >> f
        print "    <font><b/><sz val=\"10\"/><color rgb=\"FF1F4E78\"/><name val=\"맑은 고딕\"/></font>" >> f
        print "  </fonts>" >> f
        print "  <fills count=\"6\">" >> f
        print "    <fill><patternFill patternType=\"none\"/></fill>" >> f
        print "    <fill><patternFill patternType=\"gray125\"/></fill>" >> f
        print "    <fill><patternFill patternType=\"solid\"><fgColor rgb=\"FF1F4E78\"/><bgColor indexed=\"64\"/></patternFill></fill>" >> f
        print "    <fill><patternFill patternType=\"solid\"><fgColor rgb=\"FFE2EFDA\"/><bgColor indexed=\"64\"/></patternFill></fill>" >> f
        print "    <fill><patternFill patternType=\"solid\"><fgColor rgb=\"FFFCE4D6\"/><bgColor indexed=\"64\"/></patternFill></fill>" >> f
        print "    <fill><patternFill patternType=\"solid\"><fgColor rgb=\"FFDDEBF7\"/><bgColor indexed=\"64\"/></patternFill></fill>" >> f
        print "  </fills>" >> f
        print "  <borders count=\"2\">" >> f
        print "    <border><left/><right/><top/><bottom/><diagonal/></border>" >> f
        print "    <border><left style=\"thin\"><color rgb=\"FFD0D7DE\"/></left><right style=\"thin\"><color rgb=\"FFD0D7DE\"/></right><top style=\"thin\"><color rgb=\"FFD0D7DE\"/></top><bottom style=\"thin\"><color rgb=\"FFD0D7DE\"/></bottom><diagonal/></border>" >> f
        print "  </borders>" >> f
        print "  <cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>" >> f
        print "  <cellXfs count=\"9\">" >> f
        print "    <xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"1\" fillId=\"2\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"center\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"left\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"center\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"right\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"2\" fillId=\"3\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"center\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"3\" fillId=\"4\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"center\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"4\" fillId=\"5\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"center\" vertical=\"center\"/></xf>" >> f
        print "    <xf numFmtId=\"0\" fontId=\"4\" fillId=\"5\" borderId=\"1\" xfId=\"0\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\"><alignment horizontal=\"left\" vertical=\"center\"/></xf>" >> f
        print "  </cellXfs>" >> f
        print "  <cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles>" >> f
        print "</styleSheet>" >> f
        close(f)
    }'

    rm -f "$out_abs"
    local py="" zrc=1
    command -v python3 >/dev/null 2>&1 && py=python3
    [ -z "$py" ] && command -v python >/dev/null 2>&1 && py=python
    if [ -n "$py" ]; then
        "$py" - "$xdir" "$out_abs" <<'PY'
import os, sys, zipfile
xdir, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
    for root, _, files in os.walk(xdir):
        for f in sorted(files):
            full = os.path.join(root, f)
            rel = os.path.relpath(full, xdir).replace("\\", "/")
            zf.write(full, rel)
PY
        zrc=$?
    elif command -v zip >/dev/null 2>&1; then
        (cd "$xdir" && zip -qr "$out_abs" '[Content_Types].xml' _rels xl); zrc=$?
    elif command -v jar >/dev/null 2>&1; then
        (cd "$xdir" && jar cfM "$out_abs" '[Content_Types].xml' _rels xl); zrc=$?
    else
        echo " [ERROR] 엑셀(.xlsx) 압축을 위한 도구(python3, python, zip, jar 중 하나)를 찾을 수 없습니다." >&2
        return 1
    fi
    if [ "$zrc" -ne 0 ] || [ ! -s "$out_abs" ]; then
        echo " [ERROR] 엑셀(.xlsx) 파일 생성 실패: $out_abs" >&2
        return 1
    fi
    echo " 엑셀(.xlsx) 저장 완료: $out_abs"
}

# ----------------------------- 날짜 / 시간 입력 및 TUI 유틸 ------------------
# 다양한 날짜/시간 입력(YYYY-MM-DD, YYYYMMDD, YYYY/MM/DD HH:MM 등) -> Unix epoch 변환
# 두 번째 인자(is_end=1)이면 날짜/분 단위 입력의 끝 시각(:59 / 23:59:59)으로 보정
to_epoch() {   # to_epoch <입력> <is_end(0/1)>
    local t="$1"
    t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
    t="${t//\//-}"
    if [[ "$t" =~ ^[0-9]{8}$ ]]; then t="${t:0:4}-${t:4:2}-${t:6:2}"; fi
    if [[ "$t" =~ ^[0-9]{8}[[:space:]][0-9]{4}$ ]]; then
        t="${t:0:4}-${t:4:2}-${t:6:2} ${t:9:2}:${t:11:2}"
    fi
    if [ "$2" = "1" ]; then
        if [[ "$t" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
            t="$t 23:59:59"
        elif [[ "$t" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{1,2}:[0-9]{2}$ ]]; then
            t="$t:59"
        fi
    fi
    [[ "$t" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}([[:space:]][0-9]{1,2}:[0-9]{2}(:[0-9]{2})?)?$ ]] || return 1
    date -d "$t" +%s 2>/dev/null
}

ask() {   # ask <프롬프트> <화면에보일예시> [엔터시_실제기본값]
    local p="$1" hint="$2" def="${3:-$2}"
    if [ -n "$hint" ]; then
        printf '%s %s[%s]%s: ' "$p" "$C_GR" "$hint" "$C_RST"
    else
        printf '%s: ' "$p"
    fi
    read -r REPLY || REPLY=""
    REPLY="${REPLY//$'\r'/}"
    REPLY="${REPLY#"${REPLY%%[![:space:]]*}"}"
    REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
    [ -z "$REPLY" ] && REPLY="$def"
}

get_term_size() {   # TERM_ROWS, TERM_COLS 전역 갱신
    local sz="" r="" c=""
    sz=$(stty size 2>/dev/null || stty size <&1 2>/dev/null || true)
    r="${sz%% *}"
    c="${sz#* }"
    [ "$r" = "$sz" ] && c=""
    [ -z "$r" ] && r=$(tput lines 2>/dev/null || true)
    [ -z "$c" ] && c=$(tput cols 2>/dev/null || true)
    if [[ "$r" =~ ^[0-9]+$ ]] && [ "$r" -ge 5 ]; then TERM_ROWS="$r"; else TERM_ROWS=30; fi
    if [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -ge 20 ]; then TERM_COLS="$c"; else TERM_COLS=120; fi
}

# raw_page_*.txt를 현재 터미널 높이에 맞게 페이지 분할 (Job 블록이 페이지 경계에서 잘리지 않도록 보호)
paginate_screens() {   # paginate_screens <PDIR> <BODY_ROWS> <TERM_COLS>
    local pdir="$1" body_rows="$2" term_cols="${3:-120}"
    local raw_total
    raw_total=$(cat "$pdir/raw_total_pages.txt" 2>/dev/null || echo 0)
    [ "$body_rows" -lt 8 ] && body_rows=8
    [ "$term_cols" -lt 40 ] && term_cols=40
    rm -f "$pdir"/page_*.txt
    : > "$pdir/page_titles.txt"
    : > "$pdir/page_meta.txt"
    LC_ALL=C awk -v PDIR="$pdir" -v MAXL="$body_rows" -v MAXC="$term_cols" -v RTOTAL="$raw_total" '
    function vis_rows(s,   clean, k, w) {
        clean = s
        gsub(/\033\[[0-9;]*m/, "", clean)
        k = gsub(/[\200-\377]/, "", clean)
        w = length(clean) + int(k * 2 / 3)
        if (w <= 0) return 1
        return int((w - 1) / MAXC) + 1
    }
    BEGIN {
        nt = 0
        while ((getline t < (PDIR "/raw_titles.txt")) > 0) titles[++nt] = t
        close(PDIR "/raw_titles.txt")
        out_p = 0
        for (idx = 1; idx <= RTOTAL; idx++) {
            rf = PDIR "/raw_page_" idx ".txt"
            n = 0; tot_vr = 0
            while ((getline ln < rf) > 0) {
                lines[++n] = ln
                vr[n] = vis_rows(ln)
                tot_vr += vr[n]
            }
            close(rf)
            if (n == 0) continue
            tbase = (idx <= nt) ? titles[idx] : ("페이지 " idx)
            if (tot_vr <= MAXL) {
                out_p++
                of = PDIR "/page_" out_p ".txt"
                for (j = 1; j <= n; j++) print lines[j] > of
                close(of)
                print tbase >> (PDIR "/page_titles.txt")
                printf "%d\t1\t%d\n", idx, n >> (PDIR "/page_meta.txt")
            } else if (idx > 1) {
                # 정책 상세 페이지: Job 단위로 묶어 Job이 페이지 경계에서 짤리지 않게 분할
                njobs = 0
                for (j = 1; j <= n; j++) {
                    if (index(lines[j], "▶ Job [") > 0) {
                        njobs++
                        jb_title[njobs] = j
                        jb_start[njobs] = (j > 1 && lines[j - 1] == "") ? (j - 1) : j
                    }
                }
                if (njobs == 0) {
                    # Job 마커가 없으면 일반 행 단위 분할
                    sub_cnt = 0; pos = 1
                    while (pos <= n) {
                        sub_cnt++; used = 0; lim = pos
                        while (lim <= n) {
                            if (used > 0 && used + vr[lim] > MAXL) break
                            used += vr[lim]; lim++
                        }
                        lim--; if (lim < pos) lim = pos
                        out_p++; of = PDIR "/page_" out_p ".txt"
                        for (j = pos; j <= lim; j++) print lines[j] > of
                        close(of)
                        printf "%s (%d)\n", tbase, sub_cnt >> (PDIR "/page_titles.txt")
                        printf "%d\t%d\t%d\n", idx, pos, lim >> (PDIR "/page_meta.txt")
                        pos = lim + 1
                    }
                } else {
                    # 각 Job 블록의 끝 행 계산 (마지막 2행 빈줄+구분선은 제외)
                    tail_end = (n >= 2 && lines[n - 1] == "") ? (n - 2) : n
                    for (jb = 1; jb < njobs; jb++) jb_end[jb] = jb_start[jb + 1] - 1
                    jb_end[njobs] = tail_end
                    ph_end = jb_start[1] - 1
                    # 이어지는 화면용 축약 정책 헤더 (4~6행: === / ■ 백업 정책 / ===)
                    ch_s = 0; ch_e = 0; ch_vr = 0
                    if (ph_end >= 6) {
                        for (h = 4; h <= 6; h++) ch_vr += vr[h]
                        if (ch_vr + 6 <= MAXL) { ch_s = 4; ch_e = 6 }
                    }
                    # 화면별 출력 행 목록을 먼저 구성 (총 분할 수 계산용)
                    sp_cnt = 0
                    sp_n = 0; sp_vr = 0; sp_jobs = 0; sp_first = 1; sp_last = 1
                    # 첫 화면에 정책 상단 헤더 적재
                    for (h = 1; h <= ph_end; h++) {
                        sp_lines[++sp_n] = lines[h]; sp_vr += vr[h]
                    }
                    sp_first = 1; sp_last = ph_end
                    for (jb = 1; jb <= njobs; jb++) {
                        j_vr = 0
                        for (j = jb_start[jb]; j <= jb_end[jb]; j++) j_vr += vr[j]
                        # 현재 화면에 이미 Job이 있고 이번 Job이 안 들어가면 다음 화면으로 넘김
                        if (sp_jobs > 0 && sp_vr + j_vr > MAXL) {
                            sp_cnt++
                            sp_cnt_n[sp_cnt] = sp_n
                            sp_m_s[sp_cnt] = sp_first; sp_m_e[sp_cnt] = sp_last
                            for (q = 1; q <= sp_n; q++) sp_buf[sp_cnt, q] = sp_lines[q]
                            sp_n = 0; sp_vr = 0; sp_jobs = 0
                            if (ch_s > 0) {
                                for (h = ch_s; h <= ch_e; h++) {
                                    sp_lines[++sp_n] = lines[h]; sp_vr += vr[h]
                                }
                            }
                            sp_first = jb_start[jb]; sp_last = jb_start[jb]
                        }
                        # 이번 Job이 통째로 들어가면 그대로 추가
                        if (sp_vr + j_vr <= MAXL) {
                            if (sp_jobs == 0 && sp_cnt > 0) sp_first = jb_start[jb]
                            for (j = jb_start[jb]; j <= jb_end[jb]; j++) {
                                sp_lines[++sp_n] = lines[j]; sp_vr += vr[j]
                            }
                            sp_last = jb_end[jb]
                            sp_jobs++
                        } else {
                            # 단일 Job 자체가 화면 높이보다 큰 경우에만 Job 내부 분할 (Job 헤더+표 헤더 유지)
                            jh_s = jb_title[jb]
                            jh_e = (jb_title[jb] + 3 <= jb_end[jb]) ? (jb_title[jb] + 3) : jb_title[jb]
                            jh_vr = 0
                            for (h = jh_s; h <= jh_e; h++) jh_vr += vr[h]
                            pos = jb_start[jb]
                            part = 0
                            while (pos <= jb_end[jb]) {
                                part++
                                if (part > 1) {
                                    sp_cnt++
                                    sp_cnt_n[sp_cnt] = sp_n
                                    sp_m_s[sp_cnt] = sp_first; sp_m_e[sp_cnt] = sp_last
                                    for (q = 1; q <= sp_n; q++) sp_buf[sp_cnt, q] = sp_lines[q]
                                    sp_n = 0; sp_vr = 0; sp_jobs = 0
                                    if (ch_s > 0 && ch_vr + jh_vr + 2 <= MAXL) {
                                        for (h = ch_s; h <= ch_e; h++) {
                                            sp_lines[++sp_n] = lines[h]; sp_vr += vr[h]
                                        }
                                    }
                                    if (sp_vr + jh_vr + 1 <= MAXL) {
                                        for (h = jh_s; h <= jh_e; h++) {
                                            sp_lines[++sp_n] = lines[h]; sp_vr += vr[h]
                                        }
                                    }
                                    sp_first = pos
                                }
                                lim = pos
                                added = 0
                                while (lim <= jb_end[jb]) {
                                    if (added > 0 && sp_vr + vr[lim] > MAXL) break
                                    sp_lines[++sp_n] = lines[lim]; sp_vr += vr[lim]
                                    added++; lim++
                                }
                                sp_last = lim - 1
                                sp_jobs++
                                pos = lim
                            }
                        }
                    }
                    # 마지막 화면 플러시
                    if (sp_n > 0) {
                        sp_cnt++
                        sp_cnt_n[sp_cnt] = sp_n
                        sp_m_s[sp_cnt] = sp_first; sp_m_e[sp_cnt] = sp_last
                        for (q = 1; q <= sp_n; q++) sp_buf[sp_cnt, q] = sp_lines[q]
                    }
                    for (sc = 1; sc <= sp_cnt; sc++) {
                        out_p++
                        of = PDIR "/page_" out_p ".txt"
                        for (q = 1; q <= sp_cnt_n[sc]; q++) print sp_buf[sc, q] > of
                        close(of)
                        if (sp_cnt == 1) print tbase >> (PDIR "/page_titles.txt")
                        else printf "%s (%d/%d)\n", tbase, sc, sp_cnt >> (PDIR "/page_titles.txt")
                        printf "%d\t%d\t%d\n", idx, sp_m_s[sc], sp_m_e[sc] >> (PDIR "/page_meta.txt")
                    }
                }
            } else {
                # 요약 페이지(1번)는 테이블 헤더(6~9행)를 이어지는 화면에도 유지
                hstart = 0; hend = 0; hdr_vr = 0
                if (idx == 1 && n >= 9) {
                    for (h = 6; h <= 9; h++) hdr_vr += vr[h]
                    if (hdr_vr + 4 <= MAXL) { hstart = 6; hend = 9 }
                }
                sub_cnt = 0
                pos = 1
                while (pos <= n) {
                    sub_cnt++
                    budget = (sub_cnt == 1 || hstart == 0) ? MAXL : (MAXL - hdr_vr)
                    used = 0
                    lim = pos
                    while (lim <= n) {
                        if (used > 0 && used + vr[lim] > budget) break
                        used += vr[lim]
                        lim++
                    }
                    lim--
                    if (lim < pos) lim = pos
                    s_from[sub_cnt] = pos; s_to[sub_cnt] = lim
                    pos = lim + 1
                }
                for (sc = 1; sc <= sub_cnt; sc++) {
                    out_p++
                    of = PDIR "/page_" out_p ".txt"
                    if (sc > 1 && hstart > 0) {
                        for (h = hstart; h <= hend; h++) print lines[h] > of
                    }
                    for (j = s_from[sc]; j <= s_to[sc]; j++) print lines[j] >> of
                    close(of)
                    printf "%s (%d/%d)\n", tbase, sc, sub_cnt >> (PDIR "/page_titles.txt")
                    printf "%d\t%d\t%d\n", idx, s_from[sc], s_to[sc] >> (PDIR "/page_meta.txt")
                }
            }
        }
        close(PDIR "/page_titles.txt")
        close(PDIR "/page_meta.txt")
        print out_p > (PDIR "/total_pages.txt")
        close(PDIR "/total_pages.txt")
    }'
}

find_page_by_meta() {   # find_page_by_meta <PDIR> <RAW_IDX> <LINE_NO>
    awk -F'\t' -v r="$2" -v l="$3" '
        $1 == r && $2 <= l && l <= $3 { print NR; found = 1; exit }
        $1 == r && first == 0 { first = NR }
        END { if (!found) print (first > 0 ? first : 1) }
    ' "$1/page_meta.txt" 2>/dev/null
}

find_next_policy_page() {   # find_next_policy_page <PDIR> <CUR_P> -> 다음 정책의 첫 페이지 번호 (없으면 0)
    awk -F'\t' -v cp="$2" '
        NR == cp { cur_r = $1 + 0 }
        cur_r > 0 && ($1 + 0) > cur_r { print NR; found = 1; exit }
        END { if (!found) print 0 }
    ' "$1/page_meta.txt" 2>/dev/null
}

# 백업 정책 목록 팝업 창 (선택한 정책의 첫 페이지 번호를 전역 SELECTED_P에 반환)
select_policy_window() {   # select_policy_window <PDIR> <CUR_P> -> 전역 SELECTED_P (취소 시 0)
    local pdir="$1" cur_p="$2"
    local items=() pages=() total=0 cur=1 off=0 max_vis vis_h i lbl pg cur_raw prev_r prev_c
    SELECTED_P=0
    # 현재 보고 있는 raw_idx를 기본 커서 위치로 설정
    cur_raw=$(awk -F'\t' -v n="$cur_p" 'NR==n{print $1+0; exit}' "$pdir/page_meta.txt" 2>/dev/null)
    [[ "$cur_raw" =~ ^[0-9]+$ ]] && [ "$cur_raw" -ge 1 ] && cur="$cur_raw"
    while IFS= read -r lbl; do
        total=$((total + 1))
        if [ "$total" -eq 1 ]; then
            items[$total]="[요약] 백업 정책별 요약"
        else
            # "백업 정책 상세 (1/9) - 정책명" -> "정책명" 추출
            if [[ "$lbl" == *" - "* ]]; then
                items[$total]="${lbl#* - }"
            else
                items[$total]="$lbl"
            fi
        fi
        pg=$(find_page_by_meta "$pdir" "$total" 1)
        [[ "$pg" =~ ^[0-9]+$ ]] || pg=1
        pages[$total]="$pg"
    done < "$pdir/raw_titles.txt"
    [ "$total" -lt 1 ] && return 0
    [ "$cur" -gt "$total" ] && cur="$total"

    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    tui_noecho
    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
    tui_clear
    while :; do
        max_vis=$((TERM_ROWS - 11))
        [ "$max_vis" -lt 5 ] && max_vis=5
        [ "$max_vis" -gt 18 ] && max_vis=18
        vis_h="$total"
        [ "$vis_h" -gt "$max_vis" ] && vis_h="$max_vis"
        if [ "$cur" -le "$off" ]; then off=$((cur - 1)); fi
        if [ "$cur" -gt $((off + vis_h)) ]; then off=$((cur - vis_h)); fi
        [ "$off" -lt 0 ] && off=0

        tui_home
        draw_topbar "${PPDM_HOST} | Policy List (${cur}/${total})"
        win_open "백업 정책 목록 선택 (총 $((total - 1))개 정책)" 76 "$((vis_h + 9))"
        win_line ""
        for (( i = off + 1; i <= off + vis_h && i <= total; i++ )); do
            if [ "$i" -eq 1 ]; then
                lbl="${items[$i]}"
                if [ "$cur" -eq "$i" ]; then
                    win_line "  ${C_CY}|${C_RST}${C_SEL}  0. ${lbl}  (p.${pages[$i]})  ${C_RST}"
                else
                    win_line "     ${C_CY}0.${C_RST} ${C_BD}${lbl}${C_RST}  ${C_DIM}(p.${pages[$i]})${C_RST}"
                fi
            else
                lbl="${items[$i]}"
                if [ "$cur" -eq "$i" ]; then
                    win_line "  ${C_CY}|${C_RST}${C_SEL}  $((i - 1)). ${lbl}  (p.${pages[$i]})  ${C_RST}"
                else
                    win_line "     ${C_GR}$((i - 1)).${C_RST} ${C_BD}${lbl}${C_RST}  ${C_DIM}(p.${pages[$i]})${C_RST}"
                fi
            fi
        done
        win_line ""
        win_sep
        win_line " ${C_PILL} Up/Dn ${C_RST} ${C_TXT}이동${C_RST}  ${C_PILL} PgUp/PgDn ${C_RST} ${C_TXT}스크롤${C_RST}  ${C_PILL} Enter ${C_RST} ${C_TXT}해당 정책 이동${C_RST}  ${C_PILL} Esc/q ${C_RST} ${C_TXT}닫기${C_RST}" "foot"
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    break
                fi
                continue
            fi
            case "$KEY" in
                UP|k|K)    cur=$((cur > 1 ? cur - 1 : total)); break ;;
                DOWN|j|J)  cur=$((cur < total ? cur + 1 : 1)); break ;;
                PGUP)      cur=$((cur - vis_h)); [ "$cur" -lt 1 ] && cur=1; break ;;
                PGDN)      cur=$((cur + vis_h)); [ "$cur" -gt "$total" ] && cur="$total"; break ;;
                HOME|g)    cur=1; break ;;
                END|G)     cur="$total"; break ;;
                ENTER|" ") SELECTED_P="${pages[$cur]}"; return 0 ;;
                ESC|q|Q|EOF) SELECTED_P=0; return 0 ;;
            esac
        done
    done
}

# 비성공 Activity의 상세 오류 메시지 조회 (v3/v2 상세, messages, steps, 직접 하위 TASK, 일치 알람 순차 탐색)
fetch_activity_err_detail() {   # fetch_activity_err_detail <act_id> <job_id> <fallback_msg> <out_file>
    local act_id="$1" job_id="$2" fb_msg="$3" out_f="$4"
    local jf="$WORK_DIR/err_act.json" tmp_f="$WORK_DIR/err_tmp.txt" act_flat="$WORK_DIR/err_main.flat"
    local code c_v3="-" c_v2="-" c_tk="-"
    rm -f "$jf" "$jf.flat" "$tmp_f" "$act_flat" "$out_f"
    : > "$out_f"
    : > "$tmp_f"
    : > "$act_flat"

    _parse_err_flat() {   # 단일 객체 또는 content[] 목록 JSON flat 파일에서 실제 오류/원인/조치/단계 메시지 추출
        awk -F'\t' -v SRC="$2" -v TID="$3" '
        {
            p = $1; val = $2
            if (p ~ /^(content|activities|results|steps|messages)\.[0-9]+\./) {
                split(p, a, "."); idx = a[1] "." a[2]
                f = substr(p, length(idx) + 2)
            } else {
                idx = "root"; f = p
            }
            if (!(idx in seen_idx)) { seen_idx[idx] = 1; order[++nidx] = idx }
            v[idx, f] = val
            if (f ~ /^result\.issues\.[0-9]+\./) { split(f, r, "."); if (int(r[3]) > maxi[idx]) maxi[idx] = int(r[3]) }
            if (f ~ /^result\.summaries\.[0-9]+/) { split(f, r, "."); if (int(r[3]) > maxs[idx]) maxs[idx] = int(r[3]) }
            if (f ~ /^messages\.[0-9]+\./) { split(f, r, "."); if (int(r[2]) > maxm[idx]) maxm[idx] = int(r[2]) }
            if (f ~ /^steps\.[0-9]+\./) { split(f, r, "."); if (int(r[2]) > maxst[idx]) maxst[idx] = int(r[2]) }
        }
        function gv(idx, k) { return (v[idx, k] != "" && v[idx, k] != "null") ? v[idx, k] : "" }
        function emit(lbl, txt,   key) {
            if (txt == "" || txt == "null") return
            key = lbl "|" txt
            if (key in dup) return
            dup[key] = 1
            print lbl " " txt
            printed = 1
        }
        END {
            printed = 0
            for (k = 1; k <= nidx; k++) {
                idx = order[k]
                # Alert 목록인 경우 해당 Activity/Job ID와 일치하는 알람만 허용 (전역 알람 혼입 방지)
                if (SRC == "alert" && TID != "") {
                    al_aid = gv(idx, "activityId"); al_jid = gv(idx, "jobId")
                    if (al_aid != TID && al_jid != TID) continue
                }
                tname = gv(idx, "name")
                if (tname == "") tname = gv(idx, "description")
                # 1) result.issues[] (PPDM v3/v2 표준 오류/경고)
                for (i = 0; i <= maxi[idx] + 0; i++) {
                    mid = gv(idx, "result.issues." i ".messageId")
                    msg = gv(idx, "result.issues." i ".message")
                    det = gv(idx, "result.issues." i ".details")
                    ext = gv(idx, "result.issues." i ".extendedReason")
                    rem = gv(idx, "result.issues." i ".remediation")
                    if (mid == "" && msg == "" && det == "" && ext == "" && rem == "") continue
                    if (printed) print ""
                    if (SRC != "" && tname != "") emit("[대상 작업]", tname)
                    emit("[메시지 ID]", mid)
                    emit("[오류 메시지]", msg)
                    emit("[상세 내용]", det)
                    emit("[상세 원인]", ext)
                    emit("[조치 방법]", rem)
                }
                # 2) result.error (PPDM v2 표준 오류 객체)
                ec  = gv(idx, "result.error.code")
                em  = gv(idx, "result.error.message")
                er  = gv(idx, "result.error.reason")
                ed  = gv(idx, "result.error.detailedDescription")
                eex = gv(idx, "result.error.extendedReason")
                erm = gv(idx, "result.error.remediation")
                if (ec != "" || em != "" || er != "" || ed != "" || eex != "" || erm != "") {
                    if (printed) print ""
                    if (SRC != "" && tname != "") emit("[대상 작업]", tname)
                    emit("[오류 코드]", ec)
                    emit("[오류 메시지]", em)
                    emit("[오류 원인]", er)
                    emit("[상세 설명]", ed)
                    emit("[상세 원인]", eex)
                    emit("[조치 방법]", erm)
                }
                # 3) result.summaries[]
                for (i = 0; i <= maxs[idx] + 0; i++) {
                    sm = gv(idx, "result.summaries." i)
                    if (sm == "") sm = gv(idx, "result.summaries." i ".message")
                    if (sm == "") sm = gv(idx, "result.summaries." i ".summary")
                    if (sm == "") sm = gv(idx, "result.summaries." i ".description")
                    if (sm != "") {
                        if (printed) print ""
                        emit("[요약 메시지]", sm)
                    }
                }
                # 4) messages[]
                for (i = 0; i <= maxm[idx] + 0; i++) {
                    mm = gv(idx, "messages." i ".message")
                    if (mm == "") mm = gv(idx, "messages." i ".summary")
                    mmid = gv(idx, "messages." i ".messageId")
                    if (mm != "") {
                        if (printed) print ""
                        emit("[메시지" (mmid != "" ? " " mmid : "") "]", mm)
                    }
                }
                # 5) stateDetails / steps
                sdm = gv(idx, "stateDetails.message"); sdr = gv(idx, "stateDetails.reason")
                if (sdm != "" || sdr != "") {
                    if (printed) print ""
                    if (SRC != "" && tname != "") emit("[단계/작업]", tname)
                    emit("[상태 메시지]", sdm)
                    emit("[상태 사유]", sdr)
                }
                for (i = 0; i <= maxst[idx] + 0; i++) {
                    st_d = gv(idx, "steps." i ".description")
                    st_m = gv(idx, "steps." i ".stateDetails.message")
                    if (st_m == "") st_m = gv(idx, "steps." i ".message")
                    if (st_m != "") {
                        if (printed) print ""
                        emit("[실행 단계]", (st_d != "" ? st_d " - " : "") st_m)
                    }
                }
                # 6) Alert 또는 /messages 전용 응답
                if (SRC == "alert" || SRC == "msg") {
                    am = gv(idx, "message"); ad = gv(idx, "detailedDescription"); ar = gv(idx, "remediation")
                    aid_m = gv(idx, "messageID"); if (aid_m == "") aid_m = gv(idx, "messageId")
                    if (am != "" || ad != "" || ar != "") {
                        if (printed) print ""
                        emit("[메시지 ID]", aid_m)
                        emit("[오류 메시지]", am)
                        emit("[상세 설명]", ad)
                        emit("[조치 방법]", ar)
                    }
                }
                emit("[실패 사유]", gv(idx, "failureReason"))
                emit("[오류 메시지]", gv(idx, "errorMessage"))
                emit("[취소 사유]", gv(idx, "cancelReason"))
                emit("[상태 사유]", gv(idx, "statusReason"))
            }
        }' "$1"
    }

    _try_err_endpoint() {
        local ep="$1" src="$2" tid="$3"; shift 3
        code=$(api_try "$jf" "$ep" "$@")
        if [ "$code" = "200" ]; then
            json_flatten "$jf" > "$jf.flat"
            if [ -z "$src" ] && [ ! -s "$act_flat" ]; then
                cp "$jf.flat" "$act_flat"
            fi
            _parse_err_flat "$jf.flat" "$src" "$tid" >> "$tmp_f"
        fi
    }

    if [ -n "$act_id" ] && [[ "$act_id" != recovered-* ]]; then
        # 1) PPDM v3 / v2 해당 Activity 상세 조회
        _try_err_endpoint "/api/v3/activities/${act_id}" "" "$act_id"; c_v3="$code"
        [ ! -s "$tmp_f" ] && { _try_err_endpoint "/api/v2/activities/${act_id}" "" "$act_id"; c_v2="$code"; }
        # 2) Activity Messages / Steps 조회
        [ ! -s "$tmp_f" ] && _try_err_endpoint "/api/v3/activities/${act_id}/messages" "msg" "$act_id" --data-urlencode "pageSize=50" --data-urlencode "page=1"
        [ ! -s "$tmp_f" ] && _try_err_endpoint "/api/v2/activities/${act_id}/messages" "msg" "$act_id" --data-urlencode "pageSize=50" --data-urlencode "page=1"
        [ ! -s "$tmp_f" ] && _try_err_endpoint "/api/v3/activities/${act_id}/steps" "step" "$act_id" --data-urlencode "pageSize=50" --data-urlencode "page=1"
        [ ! -s "$tmp_f" ] && _try_err_endpoint "/api/v2/activities/${act_id}/steps" "step" "$act_id" --data-urlencode "pageSize=50" --data-urlencode "page=1"
        # 3) 하위 TASK 조회 (해당 Asset의 직접 하위 parentId 기준만 조회)
        if [ ! -s "$tmp_f" ]; then
            _try_err_endpoint "/api/v3/activities" "task" "$act_id" \
                --data-urlencode "filter=parentId eq \"${act_id}\"" --data-urlencode "pageSize=50" --data-urlencode "page=1"
            c_tk="$code"
        fi
        if [ ! -s "$tmp_f" ]; then
            _try_err_endpoint "/api/v2/activities" "task" "$act_id" \
                --data-urlencode "filter=parentId eq \"${act_id}\"" --data-urlencode "pageSize=50" --data-urlencode "page=1"
        fi
        # 4) 관련 PPDM Alerts 조회 (해당 act_id와 정확히 일치하는 알람만 추출 - 상위 JOB_GROUP 오류 혼입 방지)
        if [ ! -s "$tmp_f" ]; then
            _try_err_endpoint "/api/v2/alerts" "alert" "$act_id" \
                --data-urlencode "filter=activityId eq \"${act_id}\"" --data-urlencode "pageSize=10" --data-urlencode "page=1"
        fi
    fi

    if [ -s "$tmp_f" ]; then
        mv "$tmp_f" "$out_f"
    elif [ -n "$fb_msg" ]; then
        printf '[오류 메시지] %s\n' "$fb_msg" > "$out_f"
    else
        # PPDM에 별도 issues/alerts가 없는 경우(예: CANCEL/SKIP 등) 해당 Activity 자체 상태 요약 표시
        if [ -s "$act_flat" ]; then
            awk -F'\t' -v CV3="$c_v3" -v CV2="$c_v2" -v CTK="$c_tk" '
            { v[$1] = $2 }
            function gv(k) { return (v[k] != "" && v[k] != "null") ? v[k] : "" }
            END {
                st = gv("state"); rst = gv("result.status"); nm = gv("name"); desc = gv("description")
                it = gv("activityInitiatedType"); if (it == "") it = gv("initiatedType")
                prog = gv("progress")
                if (rst == "CANCELED" || rst == "CANCELLED") {
                    print "[안내] 해당 자산의 백업 작업이 취소(CANCEL)되었습니다. (별도 오류 메시지 없음)"
                } else if (rst == "SKIPPED") {
                    print "[안내] 해당 자산의 백업 작업이 건너뛰기(SKIP) 처리되었습니다. (별도 오류 메시지 없음)"
                } else {
                    print "[안내] 해당 작업에 기록된 별도 오류 코드(issues/alerts)가 없습니다."
                }
                if (st != "" || rst != "") print "[작업 상태] state=" (st != "" ? st : "-") " / result=" (rst != "" ? rst : "-") (prog != "" ? " (" prog "%)" : "")
                if (it != "") print "[실행 유형] " it
                if (nm != "") print "[작업 이름] " nm
                if (desc != "" && desc != nm) print "[작업 설명] " desc
            }' "$act_flat" > "$out_f"
        fi
        if [ ! -s "$out_f" ]; then
            printf '[안내] 해당 작업에 기록된 별도 오류 메시지가 없습니다. (ID: %s, v3=%s, v2=%s)\n' "${act_id:--}" "$c_v3" "$c_v2" > "$out_f"
        fi
    fi
}

# 선택한 비성공 항목의 상세 오류 메시지 팝업 창 (UTF-8 자동 줄바꿈 및 스크롤 지원)
view_error_detail_window() {   # view_error_detail_window <pol> <job_did> <asset> <status> <start_s> <end_s> <act_id> <job_id> <fb_msg>
    local pol="$1" jdid="$2" asset="$3" st="$4" s_s="$5" e_s="$6" act_id="$7" job_id="$8" fb_msg="$9"
    local raw_f="$WORK_DIR/err_detail_raw.txt" wrap_f="$WORK_DIR/err_detail_wrap.txt"
    local win_w vis_h total=0 off=0 i ln st_c prev_r prev_c wrap_w max_off

    get_term_size
    tui_clear
    draw_topbar "${PPDM_HOST} | Error Detail"
    win_open "오류 / 상태 상세 메시지 조회 중" 74 10
    win_line ""
    win_line "  ${C_ACC}대상 정책${C_RST} : ${C_BD}${pol}${C_RST}  (${C_TXT}${asset}${C_RST})"
    win_line "  ${C_CY}*${C_RST} PPDM 서버에서 상세 오류 메시지를 불러오는 중..."
    win_line ""
    win_close

    fetch_activity_err_detail "$act_id" "$job_id" "$fb_msg" "$raw_f"

    if [[ "$st" == FAIL* ]]; then st_c="${C_RD}${st}${C_RST}"
    else st_c="${C_YL}${st}${C_RST}"; fi

    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    tui_noecho
    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
    tui_clear

    while :; do
        win_w=$((TERM_COLS - 8))
        [ "$win_w" -gt 108 ] && win_w=108
        [ "$win_w" -lt 48 ] && win_w=48
        wrap_w=$((win_w - 8))
        [ "$wrap_w" -lt 30 ] && wrap_w=30

        LC_ALL=C awk -v W="$wrap_w" '
        BEGIN { for (i = 1; i < 256; i++) ORD[sprintf("%c", i)] = i }
        {
            s = $0
            if (s == "") { print ""; next }
            i = 1; L = length(s); cur = 0; out = ""
            while (i <= L) {
                b = ORD[substr(s, i, 1)]
                if (b < 128) { cl = 1; cw = 1 }
                else if (b >= 240) { cl = 4; cw = 2 }
                else if (b >= 224) { cl = 3; cw = 2 }
                else { cl = 2; cw = 1 }
                if (cur + cw > W && out != "") {
                    print out
                    out = ""; cur = 0
                }
                out = out substr(s, i, cl); cur += cw; i += cl
            }
            if (out != "") print out
        }' "$raw_f" > "$wrap_f"

        local wlines=()
        total=0
        while IFS= read -r ln; do
            total=$((total + 1))
            wlines[$total]="$ln"
        done < "$wrap_f"

        vis_h=$((TERM_ROWS - 15))
        [ "$vis_h" -lt 5 ] && vis_h=5
        [ "$vis_h" -gt 20 ] && vis_h=20
        max_off=$((total - vis_h))
        [ "$max_off" -lt 0 ] && max_off=0
        [ "$off" -gt "$max_off" ] && off="$max_off"
        [ "$off" -lt 0 ] && off=0

        tui_home
        draw_topbar "${PPDM_HOST} | Error Detail"
        win_open "오류 / 상태 상세 메시지" "$win_w" "$((vis_h + 13))"
        win_line ""
        win_line "  ${C_ACC}백업 정책${C_RST} : ${C_BD}${pol}${C_RST}   ${C_ACC}Job ID${C_RST} : ${C_CY}${jdid}${C_RST}   ${C_ACC}상태${C_RST} : ${st_c}"
        win_line "  ${C_ACC}자산(Asset)${C_RST}: ${C_TXT}${asset}${C_RST}   ${C_ACC}시각${C_RST} : ${C_DIM}${s_s} ~ ${e_s}${C_RST}"
        win_line ""
        win_sep
        for (( i = 1; i <= vis_h; i++ )); do
            local idx=$((off + i))
            if [ "$idx" -le "$total" ]; then
                ln="${wlines[$idx]}"
                if [[ "$ln" == "[메시지 ID]"* ]] || [[ "$ln" == "[오류 코드]"* ]]; then
                    win_line "  ${C_CY}${ln}${C_RST}"
                elif [[ "$ln" == "[오류 메시지]"* ]] || [[ "$ln" == "[실패 사유]"* ]] || [[ "$ln" == "[상세 원인]"* ]]; then
                    win_line "  ${C_RD}${ln}${C_RST}"
                elif [[ "$ln" == "[조치 방법]"* ]]; then
                    win_line "  ${C_GR}${ln}${C_RST}"
                elif [[ "$ln" == "["*"]"* ]]; then
                    win_line "  ${C_YL}${ln}${C_RST}"
                else
                    win_line "  ${C_TXT}${ln}${C_RST}"
                fi
            else
                win_line ""
            fi
        done
        win_sep
        if [ "$total" -gt "$vis_h" ]; then
            win_line " ${C_PILL} Up/Dn ${C_RST} ${C_TXT}스크롤 ($((off + 1))-$((off + vis_h))/${total})${C_RST}   ${C_PILL} Enter / Esc ${C_RST} ${C_TXT}목록으로${C_RST}" "foot"
        else
            win_line " ${C_PILL} Enter / Esc ${C_RST} ${C_TXT}목록으로 돌아가기${C_RST}" "foot"
        fi
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    tui_clear; break
                fi
                continue
            fi
            case "$KEY" in
                UP|k|K)    [ "$off" -gt 0 ] && off=$((off - 1)); break ;;
                DOWN|j|J)  [ "$off" -lt "$max_off" ] && off=$((off + 1)); break ;;
                PGUP)      off=$((off - vis_h)); [ "$off" -lt 0 ] && off=0; break ;;
                PGDN)      off=$((off + vis_h)); [ "$off" -gt "$max_off" ] && off="$max_off"; break ;;
                HOME|g)    off=0; break ;;
                END|G)     off="$max_off"; break ;;
                ENTER|ESC|q|Q|EOF) return 0 ;;
            esac
        done
    done
}

# 성공(SUCCESS) 제외 백업 이력 검색/필터 창 (/ 키로 키워드 검색, Enter로 상세 오류 조회)
search_error_window() {   # search_error_window <ROWS_TSV>
    local rows_f="$1" all_f="$WORK_DIR/err_all.tsv" flt_f="$WORK_DIR/err_flt.tsv" disp_f="$WORK_DIR/err_disp.txt"
    local total_all=0 total=0 cur=1 off=0 vis_h win_w i query="" prev_r prev_c

    # 성공(SUCCESS) 제외한 모든 백업 이력 추출 (Activity ID 중복 제거)
    LC_ALL=C awk -F'\t' -v OFS='\t' -v TZOFF="$TZOFF" "$AWK_LIB"'
    $17 != "SUCCESS" {
        aid = $20
        if (aid != "" && (aid in seen)) next
        if (aid != "") seen[aid] = 1
        print $1, $4, $14, $17, e2s($12), e2s($13), $20, $3, $21
    }' "$rows_f" > "$all_f"
    total_all=$(wc -l < "$all_f")

    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    tui_noecho
    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'

    if [ "$total_all" -eq 0 ]; then
        tui_clear
        draw_topbar "${PPDM_HOST} | Error Search (0)"
        win_open "오류 / 비성공 이력 검색" 72 11
        win_line ""
        win_line "  ${C_GR}[OK] 조회 기간 내 성공 외(실패/취소/경고 등) 백업 이력이 없습니다.${C_RST}"
        win_line ""
        win_sep
        win_line "  ${C_PILL} Enter / Esc ${C_RST} ${C_TXT}돌아가기${C_RST}" "foot"
        win_close
        while :; do
            read_key 0.3
            [ "$KEY" = "ENTER" ] || [ "$KEY" = "ESC" ] || [ "$KEY" = "q" ] || [ "$KEY" = "Q" ] || [ "$KEY" = "EOF" ] && break
        done
        return 0
    fi

    tui_clear
    while :; do
        # 검색어 필터링 (대소문자 무시: 정책명, JobID, 자산, 상태, 시각, 오류메시지 전체 대상)
        if [ -n "$query" ]; then
            LC_ALL=C awk -F'\t' -v Q="$query" '
            BEGIN { ql = tolower(Q) }
            {
                hay = tolower($1 " " $2 " " $3 " " $4 " " $5 " " $9)
                if (index(hay, ql) > 0) print $0
            }' "$all_f" > "$flt_f"
        else
            cp "$all_f" "$flt_f"
        fi
        total=$(wc -l < "$flt_f")
        [ "$total" -gt 0 ] && [ "$cur" -gt "$total" ] && cur="$total"
        [ "$cur" -lt 1 ] && cur=1

        win_w=$((TERM_COLS - 6))
        [ "$win_w" -gt 118 ] && win_w=118
        [ "$win_w" -lt 58 ] && win_w=58
        vis_h=$((TERM_ROWS - 14))
        [ "$vis_h" -lt 5 ] && vis_h=5
        [ "$vis_h" -gt 18 ] && vis_h=18
        if [ "$total" -gt 0 ]; then
            if [ "$cur" -le "$off" ]; then off=$((cur - 1)); fi
            if [ "$cur" -gt $((off + vis_h)) ]; then off=$((cur - vis_h)); fi
        else
            off=0
        fi
        [ "$off" -lt 0 ] && off=0

        # 표시용 행 포맷팅 (UTF-8 폭 기준 안전한 잘림 처리)
        LC_ALL=C awk -F'\t' -v W="$((win_w - 10))" '
        BEGIN { for (i = 1; i < 256; i++) ORD[sprintf("%c", i)] = i }
        function dw(s,   c, k) { c = s; k = gsub(/[\200-\377]/, "", c); return length(c) + int(k * 2 / 3) }
        function trunc(s, w,   o, i, L, b, cl, cw, cur) {
            if (w <= 2) return ""
            if (dw(s) <= w) return s
            o = ""; cur = 0; i = 1; L = length(s)
            while (i <= L) {
                b = ORD[substr(s, i, 1)]
                if (b < 128) { cl = 1; cw = 1 } else if (b >= 240) { cl = 4; cw = 2 }
                else if (b >= 224) { cl = 3; cw = 2 } else { cl = 2; cw = 1 }
                if (cur + cw > w - 2) break
                o = o substr(s, i, cl); cur += cw; i += cl
            }
            return o ".."
        }
        function pad(s, w,   d) { s = trunc(s, w); d = w - dw(s); return s sprintf("%" (d > 0 ? d : 0) "s", "") }
        {
            st = $4; pol = $1; asset = $3; ts = substr($5, 6, 11); msg = ($9 != "" ? $9 : "(Enter로 상세 오류 조회)")
            w_st = 10; w_pol = 18; w_ast = 16; w_ts = 11
            w_msg = W - (w_st + w_pol + w_ast + w_ts + 12)
            if (w_msg < 12) w_msg = 12
            printf "%s\t%s | %s | %s | %s | %s\n", st, pad(st, w_st), pad(pol, w_pol), pad(asset, w_ast), ts, trunc(msg, w_msg)
        }' "$flt_f" > "$disp_f"

        local d_st=() d_ln=() dn=0 st_v ln_v
        while IFS=$'\t' read -r st_v ln_v; do
            dn=$((dn + 1))
            d_st[$dn]="$st_v"
            d_ln[$dn]="$ln_v"
        done < "$disp_f"

        tui_home
        draw_topbar "${PPDM_HOST} | Error Search (${total}/${total_all})"
        win_open "오류 / 비성공 백업 이력 검색 (총 ${total_all}건)" "$win_w" "$((vis_h + 11))"
        win_line ""
        if [ -n "$query" ]; then
            win_line "  ${C_ACC}검색어${C_RST} : ${C_GR}${query}${C_RST}   ${C_DIM}(검색 결과: ${total} / ${total_all}건, c: 초기화)${C_RST}"
        else
            win_line "  ${C_ACC}검색어${C_RST} : ${C_DIM}(전체 보기 - / 키로 정책/자산/상태/오류메시지 검색)${C_RST}"
        fi
        win_sep
        if [ "$total" -eq 0 ]; then
            win_line ""
            win_line "  ${C_YL}[!] '${query}'와 일치하는 비성공 이력이 없습니다. (c: 검색 초기화)${C_RST}"
            for (( i = 3; i <= vis_h; i++ )); do win_line ""; done
        else
            for (( i = 1; i <= vis_h; i++ )); do
                local idx=$((off + i))
                if [ "$idx" -le "$total" ]; then
                    if [ "$cur" -eq "$idx" ]; then
                        win_line " ${C_CY}|${C_RST}${C_SEL} ${d_ln[$idx]} ${C_RST}"
                    else
                        if [[ "${d_st[$idx]}" == FAIL* ]]; then
                            win_line "   ${C_RD}${d_ln[$idx]}${C_RST}"
                        else
                            win_line "   ${C_YL}${d_ln[$idx]}${C_RST}"
                        fi
                    fi
                else
                    win_line ""
                fi
            done
        fi
        win_line ""
        win_sep
        win_line " ${C_PILL} Up/Dn ${C_RST} ${C_TXT}이동${C_RST}  ${C_PILL} Enter ${C_RST} ${C_TXT}상세 오류 보기${C_RST}  ${C_PILL} / ${C_RST} ${C_TXT}검색${C_RST}  ${C_PILL} c ${C_RST} ${C_TXT}초기화${C_RST}  ${C_PILL} Esc ${C_RST} ${C_TXT}닫기${C_RST}" "foot"
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    tui_clear; break
                fi
                continue
            fi
            case "$KEY" in
                UP|k|K)    [ "$total" -gt 0 ] && cur=$((cur > 1 ? cur - 1 : total)); break ;;
                DOWN|j|J)  [ "$total" -gt 0 ] && cur=$((cur < total ? cur + 1 : 1)); break ;;
                PGUP)      [ "$total" -gt 0 ] && { cur=$((cur - vis_h)); [ "$cur" -lt 1 ] && cur=1; }; break ;;
                PGDN)      [ "$total" -gt 0 ] && { cur=$((cur + vis_h)); [ "$cur" -gt "$total" ] && cur="$total"; }; break ;;
                HOME|g)    cur=1; break ;;
                END|G)     [ "$total" -gt 0 ] && cur="$total"; break ;;
                "/"|f|F)
                    if win_ask_row "$((WIN_TOP + 4))" "검색어" "" 0 "" 2; then
                        query="$REPLY"
                        cur=1; off=0
                    fi
                    tui_noecho
                    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
                    tui_clear
                    break ;;
                c|C)
                    query=""; cur=1; off=0; break ;;
                ENTER|" ")
                    if [ "$total" -gt 0 ]; then
                        local e_pol e_jdid e_ast e_st e_s e_e e_aid e_jid e_msg
                        e_pol=$(awk -F'\t' -v n="$cur" 'NR==n{print $1; exit}' "$flt_f")
                        e_jdid=$(awk -F'\t' -v n="$cur" 'NR==n{print $2; exit}' "$flt_f")
                        e_ast=$(awk -F'\t' -v n="$cur" 'NR==n{print $3; exit}' "$flt_f")
                        e_st=$(awk -F'\t' -v n="$cur" 'NR==n{print $4; exit}' "$flt_f")
                        e_s=$(awk -F'\t' -v n="$cur" 'NR==n{print $5; exit}' "$flt_f")
                        e_e=$(awk -F'\t' -v n="$cur" 'NR==n{print $6; exit}' "$flt_f")
                        e_aid=$(awk -F'\t' -v n="$cur" 'NR==n{print $7; exit}' "$flt_f")
                        e_jid=$(awk -F'\t' -v n="$cur" 'NR==n{print $8; exit}' "$flt_f")
                        e_msg=$(awk -F'\t' -v n="$cur" 'NR==n{print $9; exit}' "$flt_f")
                        view_error_detail_window "$e_pol" "$e_jdid" "$e_ast" "$e_st" "$e_s" "$e_e" "$e_aid" "$e_jid" "$e_msg"
                        tui_noecho
                        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
                        tui_clear
                    fi
                    break ;;
                ESC|q|Q|EOF) return 0 ;;
            esac
        done
    done
}

# ----------------------------- TUI 플로팅 창 / 입력 위젯 ---------------------
# 현재 리눅스(RHEL) 서버의 실시간 CPU / 메모리 사용률 측정 (/proc 기반, 2초 주기 갱신)
_SYS_PREV_TOT=""
_SYS_PREV_IDLE=""
_SYS_LAST_TS=0
SYS_CPU_PCT=""
SYS_MEM_PCT=""
SYS_METRIC_STR=""
TOPBAR_LAST_RIGHT=""

sample_local_sys_metrics() {   # sample_local_sys_metrics [force:0|1]
    local force="${1:-0}" now
    [ -r /proc/stat ] && [ -r /proc/meminfo ] || return 0
    now=$(date +%s)
    if [ "$force" != "1" ] && [ -n "$SYS_METRIC_STR" ] && [ $((now - _SYS_LAST_TS)) -lt 2 ]; then
        return 0
    fi
    _SYS_LAST_TS="$now"

    local _lbl u n s id io irq sirq st _rest cur_tot cur_idle dtot didle
    read -r _lbl u n s id io irq sirq st _rest < /proc/stat 2>/dev/null || return 0
    cur_tot=$(( ${u:-0} + ${n:-0} + ${s:-0} + ${id:-0} + ${io:-0} + ${irq:-0} + ${sirq:-0} + ${st:-0} ))
    cur_idle=$(( ${id:-0} + ${io:-0} ))
    if [ -n "$_SYS_PREV_TOT" ]; then
        dtot=$((cur_tot - _SYS_PREV_TOT))
        didle=$((cur_idle - _SYS_PREV_IDLE))
        if [ "$dtot" -gt 0 ]; then
            SYS_CPU_PCT=$(( (dtot - didle) * 100 / dtot ))
            [ "$SYS_CPU_PCT" -lt 0 ] && SYS_CPU_PCT=0
            [ "$SYS_CPU_PCT" -gt 100 ] && SYS_CPU_PCT=100
        fi
    elif [ "$cur_tot" -gt 0 ]; then
        SYS_CPU_PCT=$(( (cur_tot - cur_idle) * 100 / cur_tot ))
    fi
    _SYS_PREV_TOT="$cur_tot"
    _SYS_PREV_IDLE="$cur_idle"

    local mem_info
    mem_info=$(awk '
        /^MemTotal:/     { tot = $2 + 0 }
        /^MemAvailable:/ { avail = $2 + 0; has_av = 1 }
        /^MemFree:/      { mfree = $2 + 0 }
        /^Buffers:/      { buf = $2 + 0 }
        /^Cached:/       { cac = $2 + 0 }
        END {
            if (tot <= 0) exit
            av = has_av ? avail : (mfree + buf + cac)
            used = tot - av
            if (used < 0) used = 0
            pct = int((used * 100.0) / tot + 0.5)
            printf "%d", pct
        }
    ' /proc/meminfo 2>/dev/null)
    [ -n "$mem_info" ] && SYS_MEM_PCT="$mem_info"
    if [ -n "$SYS_CPU_PCT" ] && [ -n "$SYS_MEM_PCT" ]; then
        SYS_METRIC_STR="CPU ${SYS_CPU_PCT}% | MEM ${SYS_MEM_PCT}%"
    fi
}

# 최상단 파란색 상태 바 출력 (실시간 CPU/MEM 포함, 터미널 너비에 따라 좌측 타이틀 자동 축약)
draw_topbar() {   # draw_topbar <우측표시문자열(ASCII)>
    local raw_right="$1" right="$1" left_txt="PPDM Backup Monitor | PowerProtect Data Manager"
    local cols="${TERM_COLS:-120}" pad
    TOPBAR_LAST_RIGHT="$raw_right"
    sample_local_sys_metrics 0
    if [ -n "$SYS_METRIC_STR" ]; then
        if [ $((${#SYS_METRIC_STR} + ${#raw_right} + 16)) -le "$cols" ]; then
            right="${SYS_METRIC_STR} | ${raw_right}"
        fi
    fi
    if [ "$USE_COLOR" = "1" ]; then
        if [ $((${#left_txt} + ${#right} + 8)) -gt "$cols" ]; then
            left_txt="PPDM Backup Monitor"
        fi
        if [ $((${#left_txt} + ${#right} + 8)) -gt "$cols" ]; then
            left_txt="PPDM"
        fi
        pad=$((cols - ${#left_txt} - ${#right} - 7))
        if [ "$pad" -lt 1 ]; then
            printf '%s %s\033[K%s\n' "$C_BAR" "${right:0:$((cols - 2))}" "$C_RST"
        else
            printf '%s  %s*%s%s %s%*s%s*%s%s %s \033[K%s\n' \
                "$C_BAR" "$C_CY" "$C_RST" "$C_BAR" "$left_txt" \
                "$pad" "" \
                "$C_GR" "$C_RST" "$C_BAR" "$right" "$C_RST"
        fi
    else
        echo "----------------------------------------------------------------"
        echo "  $left_txt   [$right]"
        echo "----------------------------------------------------------------"
    fi
}

# 키 대기 유휴 시 2초마다 상단바(1행)만 깜빡임 없이 실시간 갱신
refresh_topbar_live() {
    [ "$TUI_ACTIVE" = "1" ] && [ "$USE_COLOR" = "1" ] && [ -n "$TOPBAR_LAST_RIGHT" ] || return 0
    [ -r /proc/stat ] || return 0
    local now
    now=$(date +%s)
    [ $((now - _SYS_LAST_TS)) -ge 2 ] || return 0
    printf '\033[s\033[1;1H'
    draw_topbar "$TOPBAR_LAST_RIGHT"
    printf '\033[u'
}

# 단일 키 입력 읽기 (방향키/PgUp/PgDn/Home/End/Esc/Enter/Ctrl+C 시퀀스 파싱)
read_key() {   # read_key <timeout_sec> -> 전역 KEY 설정
    local t="${1:-0.3}" ch="" seq="" extra="" rc
    IFS= read -r -s -n 1 -t "$t" ch
    rc=$?
    if [ "$rc" -eq 130 ]; then tui_leave; echo; echo "중단되었습니다."; exit 130; fi
    if [ "$rc" -eq 142 ]; then refresh_topbar_live; KEY="TIMEOUT"; return 0; fi
    if [ "$rc" -ne 0 ]; then KEY="EOF"; return 0; fi
    if [ "$ch" = $'\003' ]; then tui_leave; echo; echo "중단되었습니다."; exit 130; fi
    if [ -z "$ch" ]; then KEY="ENTER"; return 0; fi
    if [ "$ch" = $'\177' ] || [ "$ch" = $'\010' ]; then KEY="BS"; return 0; fi
    if [ "$ch" = $'\033' ]; then
        IFS= read -r -s -n 2 -t 0.05 seq || true
        case "$seq" in
            "[A"|"OA") KEY="UP" ;;
            "[B"|"OB") KEY="DOWN" ;;
            "[C"|"OC") KEY="RIGHT" ;;
            "[D"|"OD") KEY="LEFT" ;;
            "[H"|"OH") KEY="HOME" ;;
            "[F"|"OF") KEY="END" ;;
            "[1"|"[7") IFS= read -r -s -n 1 -t 0.05 extra || true; KEY="HOME" ;;
            "[4"|"[8") IFS= read -r -s -n 1 -t 0.05 extra || true; KEY="END" ;;
            "[5")      IFS= read -r -s -n 1 -t 0.05 extra || true; KEY="PGUP" ;;
            "[6")      IFS= read -r -s -n 1 -t 0.05 extra || true; KEY="PGDN" ;;
            "")        KEY="ESC" ;;
            *)         KEY="OTHER" ;;
        esac
        return 0
    fi
    KEY="$ch"
}

pad_top() {   # pad_top <줄수>
    local k=0 n="${1:-0}"
    while [ "$k" -lt "$n" ]; do printf '%s\033[K\n' "$C_RST"; k=$((k + 1)); done
}

# 중앙 정렬 플로팅 창 열기 (타이틀 바·테두리·그림자 출력 및 WIN_W/WIN_PX/WIN_TOP 계산)
win_open() {   # win_open <제목> <너비> <높이> -> PAD_X, WIN_W 설정 후 상단 타이틀 바 출력
    local title="$1" req_w="$2" req_h="$3" iw dash rcol
    local cols="${TERM_COLS:-120}" rows="${TERM_ROWS:-30}" px py
    WIN_W="$req_w"
    [ "$WIN_W" -gt $((cols - 4)) ] && WIN_W=$((cols - 4))
    [ "$WIN_W" -lt 24 ] && WIN_W=24
    px=$(( (cols - WIN_W - 2) / 2 ))
    [ "$px" -lt 0 ] && px=0
    py=$(( (rows - req_h - 1) / 2 ))
    [ "$py" -lt 0 ] && py=0
    WIN_PX="$px"
    WIN_TOP=$((2 + py))
    PAD_X=$(printf '%*s' "$px" '')
    printf '\033[?7l'
    pad_top "$py"
    iw=$((WIN_W - 2))
    rcol=$((px + WIN_W))
    dash=$(printf '%*s' "$iw" '' | tr ' ' '-')
    printf '%s%s%s+%s+%s\033[K\n' "$C_RST" "$PAD_X" "$C_WBDR" "$dash" "$C_RST"
    printf '%s%s%s|%s  %s\033[K\033[%dG%s|%s  %s\033[K\n' \
        "$C_RST" "$PAD_X" "$C_WBDR" "$C_WTITLE" "$title" "$rcol" "$C_WBDR" "$C_SHD" "$C_RST"
    printf '%s%s%s+%s+%s  %s\033[K\n' "$C_RST" "$PAD_X" "$C_WBDR" "$dash" "$C_SHD" "$C_RST"
}

win_sep() {
    local iw=$((WIN_W - 2)) dash
    dash=$(printf '%*s' "$iw" '' | tr ' ' '-')
    printf '%s%s%s+%s+%s  %s\033[K\n' "$C_RST" "$PAD_X" "$C_WBDR" "$dash" "$C_SHD" "$C_RST"
}

win_line() {   # win_line [텍스트] [배경모드: win|foot] - 순수 Bash 고속 출력 (깜빡임 방지)
    local txt="${1:-}" mode="${2:-win}" bg="$C_WIN" bg_repl=$'\033[0;48;5;236m' rcol=$((WIN_PX + WIN_W))
    if [ "$mode" = "foot" ]; then bg="$C_WFOOT"; bg_repl=$'\033[0;48;5;234m'; fi
    txt="${txt//$'\033[0;48;5;17m'/$bg_repl}"
    printf '\033[?7l%s%s%s|%s %s%s\033[K\033[%dG%s|%s  %s\033[K\033[?7h\n' \
        "$C_RST" "$PAD_X" "$C_WBDR" "$bg" "$txt" "$bg" "$rcol" "$C_WBDR" "$C_SHD" "$C_RST"
}

win_close() {
    local iw=$((WIN_W - 2)) dash shd_w
    dash=$(printf '%*s' "$iw" '' | tr ' ' '-')
    shd_w=$(printf '%*s' "$WIN_W" '')
    printf '%s%s%s+%s+%s  %s\033[K\n' "$C_RST" "$PAD_X" "$C_WBDR" "$dash" "$C_SHD" "$C_RST"
    printf '%s%s  %s%s%s\033[K\033[?7h\n' "$C_RST" "$PAD_X" "$C_SHD" "$shd_w" "$C_RST"
}

# 백업 이력 페이지 파일 1장을 플로팅 창 안에 고속 렌더링 (절대 열 위치 지정으로 우측 테두리 정렬 유지)
render_win_page() {   # render_win_page <파일> <창제목> <페이지배지> <푸터텍스트> <TERM_COLS> <TERM_ROWS>
    local f="$1" title="$2" badge="$3" foot="$4" cols="$5" rows="$6"
    [ -f "$f" ] || return 0
    LC_ALL=C awk -v COLS="$cols" -v ROWS="$rows" -v T="$title" -v BADGE="$badge" -v FOOT="$foot" \
        -v WT="$C_WTITLE" -v WB="$C_WBDR" -v WIN="$C_WIN" -v WF="$C_WFOOT" -v SH="$C_SHD" -v Z="$C_RST" '
    function dw(s,   c, k) {
        c = s
        gsub(/\033\[[0-9;]*m/, "", c)
        k = gsub(/[\200-\377]/, "", c)
        return length(c) + int(k * 2 / 3)
    }
    {
        ln = $0
        gsub(/\033\[0;48;5;17m/, "\033[0;48;5;236m", ln)
        lines[++n] = ln
        w = dw(ln)
        if (w > maxw) maxw = w
    }
    END {
        gsub(/\033\[0;48;5;17m/, "\033[0;48;5;234m", FOOT)
        fw = dw(FOOT)
        tw = dw(T) + dw(BADGE) + 4
        need = maxw
        if (fw > need) need = fw
        if (tw > need) need = tw
        iw = need + 2
        if (iw + 6 <= COLS) {
            win_w = iw + 2
            px = int((COLS - win_w - 2) / 2)
            if (px < 1) px = 1
            rcol = px + win_w
            bcol = rcol - dw(BADGE) - 2
            win_h = n + 7
            py = int((ROWS - win_h - 1) / 2)
            if (py < 1) py = 1
            pxs = sprintf("%" px "s", "")
            dash = sprintf("%" iw "s", ""); gsub(/ /, "-", dash)
            shdw = sprintf("%" win_w "s", "")
            for (i = 0; i < py; i++) printf "%s\033[K\n", Z
            printf "\033[?7l"
            printf "%s%s%s+%s+%s\033[K\n", Z, pxs, WB, dash, Z
            printf "%s%s%s|%s  %s\033[K\033[%dG%s%s\033[%dG%s|%s  %s\033[K\n", Z, pxs, WB, WT, T, bcol, WT, BADGE, rcol, WB, SH, Z
            printf "%s%s%s+%s+%s  %s\033[K\n", Z, pxs, WB, dash, SH, Z
            for (i = 1; i <= n; i++) {
                printf "%s%s%s|%s %s%s\033[K\033[%dG%s|%s  %s\033[K\n", Z, pxs, WB, WIN, lines[i], WIN, rcol, WB, SH, Z
            }
            printf "%s%s%s+%s+%s  %s\033[K\n", Z, pxs, WB, dash, SH, Z
            printf "%s%s%s|%s %s%s\033[K\033[%dG%s|%s  %s\033[K\n", Z, pxs, WB, WF, FOOT, WF, rcol, WB, SH, Z
            printf "%s%s%s+%s+%s  %s\033[K\n", Z, pxs, WB, dash, SH, Z
            printf "%s%s  %s%s%s\033[K\033[?7h\n", Z, pxs, SH, shdw, Z
            printf "%s\033[J", Z
        } else {
            # 터미널이 표보다 좁을 때도 줄바꿈으로 밀리지 않게 잘라 안전 출력
            printf "\033[?7l"
            for (i = 1; i <= n; i++) printf "%s%s\033[K\n", Z, lines[i]
            printf "%s\033[K\n", Z
            printf "%s  %s %s\033[K\n", Z, BADGE, T
            printf "%s  %s\033[K\033[?7h\n", Z, FOOT
            printf "%s\033[J", Z
        }
    }' "$f"
}

confirm_exit_window() {   # 종료 확인 창 -> 예(0) / 아니오(1)
    local sel=1 prev_r prev_c btn_yes btn_no
    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    tui_noecho
    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
    tui_clear
    while :; do
        if [ "$sel" -eq 0 ]; then
            btn_yes="${C_SEL}   예 (종료)   ${C_RST}"
            btn_no="${C_PILL}  아니오 (취소)  ${C_RST}"
        else
            btn_yes="${C_PILL}   예 (종료)   ${C_RST}"
            btn_no="${C_SEL}  아니오 (취소)  ${C_RST}"
        fi
        tui_home
        if [ -n "${TOKEN:-}" ]; then
            draw_topbar "${PPDM_HOST} | Exit Confirmation"
        else
            draw_topbar "Server Connection | Exit Confirmation"
        fi
        win_open "프로그램 종료 확인" 58 11
        win_line ""
        win_line "   ${C_BD}PPDM 백업 모니터링을 종료하시겠습니까?${C_RST}"
        win_line ""
        win_line "        ${btn_yes}      ${btn_no}"
        win_line ""
        win_sep
        win_line " ${C_PILL} <-/-> ${C_RST} ${C_TXT}선택${C_RST}   ${C_PILL} Enter ${C_RST} ${C_TXT}확인${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}취소${C_RST}" "foot"
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    tui_clear
                    break
                fi
                continue
            fi
            case "$KEY" in
                LEFT|RIGHT|UP|DOWN|$'\t'|h|H|l|L) sel=$((1 - sel)); break ;;
                y|Y) return 0 ;;
                n|N|ESC|q|Q) return 1 ;;
                ENTER|" ") return "$sel" ;;
                EOF) return 0 ;;
            esac
        done
    done
}

confirm_logout_window() {   # 로그아웃 확인 창 -> 예(0) / 아니오(1)
    local sel=1 prev_r prev_c btn_yes btn_no
    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    tui_noecho
    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
    tui_clear
    while :; do
        if [ "$sel" -eq 0 ]; then
            btn_yes="${C_SEL}  예 (로그아웃)  ${C_RST}"
            btn_no="${C_PILL}  아니오 (취소)  ${C_RST}"
        else
            btn_yes="${C_PILL}  예 (로그아웃)  ${C_RST}"
            btn_no="${C_SEL}  아니오 (취소)  ${C_RST}"
        fi
        tui_home
        draw_topbar "${PPDM_HOST} | Logout Confirmation"
        win_open "로그아웃 확인" 62 11
        win_line ""
        win_line "  ${C_BD}현재 서버(${C_GR}${PPDM_HOST}${C_BD})에서 로그아웃하시겠습니까?${C_RST}"
        win_line ""
        win_line "        ${btn_yes}      ${btn_no}"
        win_line ""
        win_sep
        win_line " ${C_PILL} <-/-> ${C_RST} ${C_TXT}선택${C_RST}   ${C_PILL} Enter ${C_RST} ${C_TXT}확인${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}취소${C_RST}" "foot"
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    tui_clear
                    break
                fi
                continue
            fi
            case "$KEY" in
                LEFT|RIGHT|UP|DOWN|$'\t'|h|H|l|L) sel=$((1 - sel)); break ;;
                y|Y) return 0 ;;
                n|N|ESC|q|Q) return 1 ;;
                ENTER|" ") return "$sel" ;;
                EOF) return 1 ;;
            esac
        done
    done
}

confirm_menu_window() {   # 메뉴 이동 확인 창 [제목] [메시지] -> 예(0) / 아니오(1)
    local title="${1:-메뉴 이동 확인}" msg="${2:-현재 백업 이력 화면을 닫고 메뉴로 돌아가시겠습니까?}"
    local sel=1 prev_r prev_c btn_yes btn_no
    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    tui_noecho
    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
    tui_clear
    while :; do
        if [ "$sel" -eq 0 ]; then
            btn_yes="${C_SEL}   예 (메뉴로)   ${C_RST}"
            btn_no="${C_PILL}  아니오 (취소)  ${C_RST}"
        else
            btn_yes="${C_PILL}   예 (메뉴로)   ${C_RST}"
            btn_no="${C_SEL}  아니오 (취소)  ${C_RST}"
        fi
        tui_home
        draw_topbar "${PPDM_HOST} | Menu Confirmation"
        win_open "$title" 66 11
        win_line ""
        win_line "  ${C_BD}${msg}${C_RST}"
        win_line ""
        win_line "          ${btn_yes}      ${btn_no}"
        win_line ""
        win_sep
        win_line " ${C_PILL} <-/-> ${C_RST} ${C_TXT}선택${C_RST}   ${C_PILL} Enter ${C_RST} ${C_TXT}확인${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}취소${C_RST}" "foot"
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    tui_clear
                    break
                fi
                continue
            fi
            case "$KEY" in
                LEFT|RIGHT|UP|DOWN|$'\t'|h|H|l|L) sel=$((1 - sel)); break ;;
                y|Y) return 0 ;;
                n|N|ESC|q|Q) return 1 ;;
                ENTER|" ") return "$sel" ;;
                EOF) return 1 ;;
            esac
        done
    done
}

ask_unit_period() {   # 특정 기간 조회 (시간 / 일 / 월 / 년 단위 선택) -> 설정 시 0, 뒤로가기 시 1
    local ucur=1 usel prev_r prev_c err_msg="" now_ep today_s yest_s ym_s yr_s d ts te ym yr next_m next_ep idle_now
    now_ep=$(ppdm_now)
    today_s="$(date -d "@$now_ep" +%Y-%m-%d)"
    yest_s="$(date -d "@$((now_ep - 86400))" +%Y-%m-%d)"
    ym_s="$(date -d "@$now_ep" +%Y-%m)"
    yr_s="$(date -d "@$now_ep" +%Y)"
    local ulabels=(
        ""
        "시간 단위 조회  (특정 날짜의 시간대, 예: 09:00~18:00)"
        "일 단위 조회    (특정 날짜 하루 전체, 예: ${yest_s})"
        "월 단위 조회    (특정 연-월 전체, 예: ${ym_s})"
        "년 단위 조회    (특정 연도 전체, 예: ${yr_s})"
    )
    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    TERM_RESIZED=0
    trap 'TERM_RESIZED=1' WINCH

    while :; do
        usel=""
        tui_noecho
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
        tui_clear
        while :; do
            tui_home
            draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
            win_open "특정 기간 조회 - 조회 단위 선택" 84 15
            win_line ""
            win_line " ${C_ACC}> 조회할 기간 단위를 선택하세요.${C_RST}"
            win_line ""
            for i in 1 2 3 4; do
                if [ "$ucur" -eq "$i" ]; then
                    win_line "  ${C_CY}|${C_RST}${C_SEL}  [${i}]  ${ulabels[$i]}  ${C_RST}"
                else
                    win_line "     ${C_CY}${i}${C_RST}   ${C_BD}${ulabels[$i]}${C_RST}"
                fi
            done
            win_line ""
            win_sep
            win_line " ${C_PILL} Up/Dn ${C_RST} ${C_TXT}이동${C_RST}   ${C_PILL} Enter ${C_RST} ${C_TXT}선택${C_RST}   ${C_PILL} 1-4 ${C_RST} ${C_TXT}바로가기${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}뒤로가기${C_RST}" "foot"
            win_close
            tui_clr_below

            while :; do
                read_key 0.3
                if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                    TERM_RESIZED=0
                    idle_now=$(date +%s)
                    if [ $((idle_now - ${LOGIN_TIME:-$idle_now})) -lt "${SESSION_MAX_SEC:-3600}" ] && [ $((idle_now - ${TOKEN_TIME:-0})) -ge 600 ]; then
                        api_refresh_token || true
                    fi
                    get_term_size
                    if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                        prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                        tui_clear; break
                    fi
                    continue
                fi
                case "$KEY" in
                    UP|k|K)      ucur=$((ucur > 1 ? ucur - 1 : 4)); break ;;
                    DOWN|j|J)    ucur=$((ucur < 4 ? ucur + 1 : 1)); break ;;
                    HOME)        ucur=1; break ;;
                    END)         ucur=4; break ;;
                    ENTER|" ")   usel="$ucur"; break 2 ;;
                    1|2|3|4)     usel="$KEY"; ucur="$KEY"; break 2 ;;
                    ESC|b|B|q|Q) tui_echo; [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'; trap - WINCH; return 1 ;;
                    EOF)         exit 0 ;;
                esac
            done
        done
        tui_echo
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'
        trap - WINCH

        now_ep=$(ppdm_now)
        today_s="$(date -d "@$now_ep" +%Y-%m-%d)"
        yest_s="$(date -d "@$((now_ep - 86400))" +%Y-%m-%d)"
        ym_s="$(date -d "@$now_ep" +%Y-%m)"
        yr_s="$(date -d "@$now_ep" +%Y)"
        err_msg=""

        case "$usel" in
            1) # 시간 단위 조회 (특정 날짜의 시간대)
                while :; do
                    get_term_size; tui_clear
                    draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
                    win_open "시간 단위 조회 (특정 날짜의 시간대)" 74 16
                    win_line ""
                    win_line "  ${C_CY}(예: 날짜 ${today_s} / 시작 00:00 / 종료 23:59)${C_RST}"
                    win_line ""
                    win_sep
                    win_line "  ${C_TXT}날짜     ${C_RST} ${C_GR}[${today_s}]${C_RST}:"
                    win_line "  ${C_TXT}시작 시간${C_RST} ${C_GR}[00:00]${C_RST}:"
                    win_line "  ${C_TXT}종료 시간${C_RST} ${C_GR}[23:59]${C_RST}:"
                    win_line ""
                    win_sep
                    if [ -n "$err_msg" ]; then
                        win_line "  ${C_YL}${err_msg}${C_RST}" "foot"; err_msg=""
                    else
                        win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}기본값 / 다음${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}뒤로가기${C_RST}" "foot"
                    fi
                    win_close
                    win_ask_row "$((WIN_TOP + 7))" "날짜     " "$today_s" 0 "$today_s" 2 || break
                    d="$REPLY"; [ "$d" = "b" ] || [ "$d" = "B" ] && break
                    win_ask_row "$((WIN_TOP + 8))" "시작 시간" "00:00" 0 "00:00" 2 || break
                    ts="$REPLY"
                    win_ask_row "$((WIN_TOP + 9))" "종료 시간" "23:59" 0 "23:59" 2 || break
                    te="$REPLY"
                    [[ "$ts" =~ ^[0-9]{1,2}$ ]] && ts="$ts:00"
                    [[ "$te" =~ ^[0-9]{1,2}$ ]] && te="$te:59"
                    S_EPOCH=$(to_epoch "$d $ts" 0) || { err_msg="! 시작 일시 형식 오류: $d $ts (YYYY-MM-DD / HH:MM)"; continue; }
                    E_EPOCH=$(to_epoch "$d $te" 1) || { err_msg="! 종료 일시 형식 오류: $d $te (YYYY-MM-DD / HH:MM)"; continue; }
                    [ "$E_EPOCH" -lt "$S_EPOCH" ] && { err_msg="! 종료 시간이 시작 시간보다 빠릅니다."; continue; }
                    PERIOD_MODE="fixed"; return 0
                done ;;
            2) # 일 단위 조회 (특정 날짜 00:00:00 ~ 23:59:59)
                while :; do
                    get_term_size; tui_clear
                    draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
                    win_open "일 단위 조회 (특정 날짜 전체)" 72 14
                    win_line ""
                    win_line "  ${C_CY}(예: ${yest_s} 또는 ${yest_s//-/} -> 해당 일 00:00~23:59 조회)${C_RST}"
                    win_line ""
                    win_sep
                    win_line "  ${C_TXT}조회 날짜${C_RST} ${C_GR}[${yest_s}]${C_RST}:"
                    win_line ""
                    win_sep
                    if [ -n "$err_msg" ]; then
                        win_line "  ${C_YL}${err_msg}${C_RST}" "foot"; err_msg=""
                    else
                        win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}조회 실행${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}뒤로가기${C_RST}" "foot"
                    fi
                    win_close
                    win_ask_row "$((WIN_TOP + 7))" "조회 날짜" "$yest_s" 0 "$yest_s" 2 || break
                    d="$REPLY"; [ "$d" = "b" ] || [ "$d" = "B" ] && break
                    S_EPOCH=$(to_epoch "$d" 0) || { err_msg="! 날짜 형식 오류: $d (예: YYYY-MM-DD)"; continue; }
                    E_EPOCH=$(to_epoch "$d" 1) || { err_msg="! 날짜 형식 오류: $d (예: YYYY-MM-DD)"; continue; }
                    PERIOD_MODE="fixed"; return 0
                done ;;
            3) # 월 단위 조회 (특정 연-월 1일 00:00:00 ~ 말일 23:59:59)
                while :; do
                    get_term_size; tui_clear
                    draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
                    win_open "월 단위 조회 (특정 연-월 전체)" 72 14
                    win_line ""
                    win_line "  ${C_CY}(예: ${ym_s} 또는 ${ym_s//-/} -> 해당 월 1일~말일 전체 조회)${C_RST}"
                    win_line ""
                    win_sep
                    win_line "  ${C_TXT}조회 연-월${C_RST} ${C_GR}[${ym_s}]${C_RST}:"
                    win_line ""
                    win_sep
                    if [ -n "$err_msg" ]; then
                        win_line "  ${C_YL}${err_msg}${C_RST}" "foot"; err_msg=""
                    else
                        win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}조회 실행${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}뒤로가기${C_RST}" "foot"
                    fi
                    win_close
                    win_ask_row "$((WIN_TOP + 7))" "조회 연-월" "$ym_s" 0 "$ym_s" 2 || break
                    ym="$REPLY"; [ "$ym" = "b" ] || [ "$ym" = "B" ] && break
                    ym="${ym//\//-}"
                    [[ "$ym" =~ ^[0-9]{6}$ ]] && ym="${ym:0:4}-${ym:4:2}"
                    if [[ "$ym" =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ ]]; then
                        S_EPOCH=$(date -d "${ym}-01 00:00:00" +%s 2>/dev/null) || { err_msg="! 연-월 변환 오류: $ym"; continue; }
                        next_m=$(date -d "${ym}-01 +1 month" +%Y-%m-%d 2>/dev/null) || { err_msg="! 연-월 변환 오류: $ym"; continue; }
                        next_ep=$(date -d "${next_m} 00:00:00" +%s 2>/dev/null) || { err_msg="! 연-월 변환 오류: $ym"; continue; }
                        E_EPOCH=$((next_ep - 1))
                        PERIOD_MODE="fixed"; return 0
                    fi
                    err_msg="! 형식 오류: $ym (예: YYYY-MM 또는 YYYYMM)"
                done ;;
            4) # 년 단위 조회 (특정 연도 01-01 00:00:00 ~ 12-31 23:59:59)
                while :; do
                    get_term_size; tui_clear
                    draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
                    win_open "년 단위 조회 (특정 연도 전체)" 72 14
                    win_line ""
                    win_line "  ${C_CY}(예: ${yr_s} -> 해당 연도 01-01 00:00 ~ 12-31 23:59 조회)${C_RST}"
                    win_line ""
                    win_sep
                    win_line "  ${C_TXT}조회 연도${C_RST} ${C_GR}[${yr_s}]${C_RST}:"
                    win_line ""
                    win_sep
                    if [ -n "$err_msg" ]; then
                        win_line "  ${C_YL}${err_msg}${C_RST}" "foot"; err_msg=""
                    else
                        win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}조회 실행${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}뒤로가기${C_RST}" "foot"
                    fi
                    win_close
                    win_ask_row "$((WIN_TOP + 7))" "조회 연도" "$yr_s" 0 "$yr_s" 2 || break
                    yr="$REPLY"; [ "$yr" = "b" ] || [ "$yr" = "B" ] && break
                    if [[ "$yr" =~ ^[0-9]{4}$ ]]; then
                        S_EPOCH=$(date -d "${yr}-01-01 00:00:00" +%s 2>/dev/null) || { err_msg="! 연도 변환 오류: $yr"; continue; }
                        E_EPOCH=$(date -d "${yr}-12-31 23:59:59" +%s 2>/dev/null) || { err_msg="! 연도 변환 오류: $yr"; continue; }
                        PERIOD_MODE="fixed"; return 0
                    fi
                    err_msg="! 4자리 연도를 입력하세요. (예: ${yr_s})"
                done ;;
        esac
        trap 'TERM_RESIZED=1' WINCH
    done
}

ask_period() {
    local now sel cur=1 prev_r prev_c m_msg="" ex_s ex_e
    now=$(ppdm_now)
    ex_s="$(date -d "@$now" +%Y-%m-01)"
    ex_e="$(date -d "@$now" +%Y-%m-%d)"
    local labels=(
        ""
        "어제 (00:00~23:59)"
        "특정 기간 조회 (시간 / 일 / 월 / 년 선택)"
        "시작 일시 ~ 종료 일시 직접 입력 (예: ${ex_s} ~ ${ex_e})"
    )
    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    TERM_RESIZED=0
    trap 'TERM_RESIZED=1' WINCH

    while :; do
        sel=""
        tui_noecho
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
        tui_clear
        while :; do
            tui_home
            draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
            win_open "PPDM Backup Monitor - 조회 기간 선택" 90 12
            win_line ""
            for i in 1 2 3; do
                if [ "$cur" -eq "$i" ]; then
                    win_line "  ${C_CY}|${C_RST}${C_SEL}  [${i}]  ${labels[$i]}  ${C_RST}"
                else
                    if [ "$i" -eq 1 ]; then
                        win_line "     ${C_CY}1${C_RST}   ${C_BD}어제${C_RST} ${C_GR}(00:00~23:59)${C_RST}"
                    elif [ "$i" -eq 2 ]; then
                        win_line "     ${C_CY}2${C_RST}   ${C_BD}특정 기간 조회${C_RST} ${C_GR}(시간 / 일 / 월 / 년 선택)${C_RST}"
                    else
                        win_line "     ${C_CY}3${C_RST}   ${C_BD}시작 일시 ~ 종료 일시 직접 입력${C_RST} ${C_GR}(예: ${ex_s} ~ ${ex_e})${C_RST}"
                    fi
                fi
            done
            if [ -n "$m_msg" ]; then
                win_line "  ${m_msg}"
                m_msg=""
            else
                win_line ""
            fi
            win_sep
            win_line " ${C_PILL} Up/Dn ${C_RST} ${C_TXT}이동${C_RST} ${C_PILL} Enter ${C_RST} ${C_TXT}선택${C_RST} ${C_PILL} 1-3 ${C_RST} ${C_TXT}바로가기${C_RST} ${C_PILL} r ${C_RST} ${C_TXT}새로고침${C_RST} ${C_PILL} l ${C_RST} ${C_TXT}로그아웃${C_RST} ${C_PILL} Esc ${C_RST} ${C_TXT}종료${C_RST}" "foot"
            win_close
            tui_clr_below

            while :; do
                read_key 0.3
                if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                    TERM_RESIZED=0
                    # 1시간 로그인 유지 범위 내 유휴 시 10분마다 토큰 자동 갱신
                    now=$(date +%s)
                    if [ $((now - ${LOGIN_TIME:-$now})) -lt "${SESSION_MAX_SEC:-3600}" ] && [ $((now - ${TOKEN_TIME:-0})) -ge 600 ]; then
                        api_refresh_token || true
                    fi
                    get_term_size
                    if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                        prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                        tui_clear
                        break
                    fi
                    continue
                fi
                case "$KEY" in
                    UP|k|K)    cur=$((cur > 1 ? cur - 1 : 3)); break ;;
                    DOWN|j|J)  cur=$((cur < 3 ? cur + 1 : 1)); break ;;
                    HOME)      cur=1; break ;;
                    END)       cur=3; break ;;
                    ENTER|" ") sel="$cur"; break 2 ;;
                    1|2|3)     sel="$KEY"; cur="$KEY"; break 2 ;;
                    r|R)       sel="refresh"; break 2 ;;
                    l|L)       sel="logout"; break 2 ;;
                    ESC|q|Q)   sel="quit"; break 2 ;;
                    EOF)       exit 0 ;;
                esac
            done
        done
        tui_echo
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'
        trap - WINCH

        case "$sel" in
            quit)
                if confirm_exit_window; then exit 0; fi ;;
            logout)
                if confirm_logout_window; then DO_LOGOUT=1; return; fi ;;
            refresh)
                api_ensure_token
                m_msg="${C_GR}[OK] 새로고침 완료 ($(date +%H:%M:%S))${C_RST}" ;;
            1) PERIOD_MODE="yesterday"; recalc_period; return ;;
            2)
                if ask_unit_period; then return; fi ;;
            3)
                local sd st_t ed et_t err_msg="" today_s
                while :; do
                    today_s="$(date -d "@$(ppdm_now)" +%Y-%m-%d)"
                    get_term_size
                    tui_clear
                    draw_topbar "${PPDM_HOST} | ${PPDM_USER} | $(date +%H:%M)"
                    win_open "시작 일시 ~ 종료 일시 직접 입력" 74 17
                    win_line ""
                    win_line "  ${C_CY}(예: 2026-12-01 00:00 ~ ${today_s} 23:59)${C_RST}"
                    win_line ""
                    win_sep
                    win_line "  ${C_TXT}시작 날짜${C_RST} ${C_GR}[${today_s}]${C_RST}:"
                    win_line "  ${C_TXT}시작 시간${C_RST} ${C_GR}[00:00]${C_RST}:"
                    win_line "  ${C_TXT}종료 날짜${C_RST} ${C_GR}[${today_s}]${C_RST}:"
                    win_line "  ${C_TXT}종료 시간${C_RST} ${C_GR}[23:59]${C_RST}:"
                    win_line ""
                    win_sep
                    if [ -n "$err_msg" ]; then
                        win_line "  ${C_YL}${err_msg}${C_RST}" "foot"
                        err_msg=""
                    else
                        win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}기본값 / 다음${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}뒤로가기${C_RST}" "foot"
                    fi
                    win_close
                    win_ask_row "$((WIN_TOP + 7))" "시작 날짜" "$today_s" 0 "$today_s" 2 || break
                    sd="$REPLY"
                    if [ "$sd" = "b" ] || [ "$sd" = "B" ]; then break; fi
                    if [[ "$sd" == *" "* ]]; then
                        S_EPOCH=$(to_epoch "$sd" 0) || { err_msg="! 형식 오류: $sd (예: YYYY-MM-DD)"; continue; }
                    else
                        win_ask_row "$((WIN_TOP + 8))" "시작 시간" "00:00" 0 "00:00" 2 || break
                        st_t="$REPLY"
                        [[ "$st_t" =~ ^[0-9]{1,2}$ ]] && st_t="$st_t:00"
                        S_EPOCH=$(to_epoch "$sd $st_t" 0) || { err_msg="! 형식 오류: $sd $st_t (YYYY-MM-DD / HH:MM)"; continue; }
                    fi
                    win_ask_row "$((WIN_TOP + 9))" "종료 날짜" "$today_s" 0 "$today_s" 2 || break
                    ed="$REPLY"
                    if [[ "$ed" == *" "* ]]; then
                        E_EPOCH=$(to_epoch "$ed" 1) || { err_msg="! 형식 오류: $ed (예: YYYY-MM-DD)"; continue; }
                    else
                        win_ask_row "$((WIN_TOP + 10))" "종료 시간" "23:59" 0 "23:59" 2 || break
                        et_t="$REPLY"
                        [[ "$et_t" =~ ^[0-9]{1,2}$ ]] && et_t="$et_t:59"
                        E_EPOCH=$(to_epoch "$ed $et_t" 1) || { err_msg="! 형식 오류: $ed $et_t (YYYY-MM-DD / HH:MM)"; continue; }
                    fi
                    [ "$E_EPOCH" -lt "$S_EPOCH" ] && { err_msg="! 종료 일시가 시작 일시보다 빠릅니다."; continue; }
                    PERIOD_MODE="fixed"; return
                done ;;
        esac
        trap 'TERM_RESIZED=1' WINCH
    done
}

ppdm_now() {
    echo $(( $(date +%s) + ${CLOCK_OFFSET:-0} ))
}

recalc_period() {
    local now today0
    now=$(ppdm_now)
    today0=$(date -d "$(date -d "@$now" +%Y-%m-%d)" +%s)
    case "${PERIOD_MODE:-fixed}" in
        yesterday) S_EPOCH=$((today0 - 86400)); E_EPOCH=$((today0 - 1)) ;;
    esac
}

# 플로팅 창 내부의 지정 행에서 사용자 입력 수신 (비밀번호 마스킹, Esc 종료/취소 분기 지원)
win_ask_row() {   # win_ask_row <row> <label> <hint> <secret:0|1> [def] [esc_exit:0|1] -> REPLY
    local row="$1" label="$2" hint="$3" secret="${4:-0}" def="${5:-$3}" esc_exit="${6:-0}" prompt_txt col val="" ch="" esc_seq="" rc
    if [ -n "$hint" ]; then
        prompt_txt="  ${C_BD}${label}${C_RST} ${C_GR}[${hint}]${C_RST}: "
    else
        prompt_txt="  ${C_BD}${label}${C_RST} : "
    fi
    col=$(LC_ALL=C awk -v PX="$WIN_PX" -v TXT="$prompt_txt" '
        BEGIN {
            c = TXT; gsub(/\033\[[0-9;]*m/, "", c)
            k = gsub(/[\200-\377]/, "", c)
            print PX + 3 + length(c) + int(k * 2 / 3)
        }')
    printf '\033[%d;1H' "$row"
    win_line "$prompt_txt"
    printf '\033[%d;%dH\033[?25h%s%s' "$row" "$col" "$C_WIN" "$C_BD"
    tui_noecho
    while :; do
        IFS= read -r -s -n 1 -t 0.2 ch
        rc=$?
        if [ "$rc" -eq 130 ]; then
            tui_leave; echo; echo "중단되었습니다."; exit 130
        elif [ "$rc" -eq 142 ]; then
            continue
        elif [ "$rc" -ne 0 ]; then
            break
        fi
        if [ "$ch" = $'\003' ] || [ "$ch" = $'\004' ]; then
            tui_leave; echo; echo "중단되었습니다."; exit 130
        elif [ "$ch" = $'\t' ] && [ "$esc_exit" = "1" ]; then
            tui_echo
            return 3
        elif [ -z "$ch" ] || [ "$ch" = $'\r' ]; then
            break
        elif [ "$ch" = $'\177' ] || [ "$ch" = $'\010' ]; then
            if [ -n "$val" ]; then
                val="${val%?}"
                [ "$secret" != "1" ] && printf '\b \b'
            fi
        elif [ "$ch" = $'\033' ]; then
            esc_seq=""
            IFS= read -r -s -n 2 -t 0.05 esc_seq || true
            if [[ "$esc_seq" =~ ^\[[0-9]$ ]]; then
                IFS= read -r -s -n 1 -t 0.05 _ || true
            elif [ -z "$esc_seq" ] && [ "$esc_exit" = "1" ]; then
                if confirm_exit_window; then
                    tui_echo; tui_leave; exit 0
                fi
                tui_echo
                return 2
            elif [ -z "$esc_seq" ] && [ "$esc_exit" = "2" ]; then
                tui_echo
                return 2
            fi
        else
            val="${val}${ch}"
            [ "$secret" != "1" ] && printf '%s' "$ch"
        fi
    done
    tui_echo
    val="${val//$'\r'/}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    [ -z "$val" ] && val="$def"
    REPLY="$val"
    printf '\033[%d;1H' "$row"
    if [ "$secret" = "1" ]; then
        win_line "  ${C_TXT}${label}${C_RST} : ${C_GR}********${C_RST}"
    else
        win_line "  ${C_TXT}${label}${C_RST} : ${C_GR}${REPLY}${C_RST}"
    fi
}

# ----------------------------- 멀티 서버 프로필 관리 -------------------------
# 기존 단일 설정(.ppdm_backup_monitor.conf)이 있으면 서버 목록 파일에 최초 시드
server_profile_seed() {
    if [ ! -f "$SERVER_LIST_FILE" ] && [ -n "${LAST_HOST:-}" ] && [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
        printf '%s\t%s\t%s\t%s\n' "$LAST_HOST" "$LAST_HOST" "${LAST_PORT:-8443}" "${LAST_USER:-admin}" > "$SERVER_LIST_FILE" 2>/dev/null || true
        chmod 600 "$SERVER_LIST_FILE" 2>/dev/null || true
    fi
}

# 저장된 PPDM 서버 프로필 개수 반환
server_profile_count() {
    if [ -f "$SERVER_LIST_FILE" ]; then
        awk -F'\t' 'NF>=2 && $2!="" { c++ } END { print c+0 }' "$SERVER_LIST_FILE" 2>/dev/null
    else
        echo 0
    fi
}

# 서버 프로필 추가 또는 갱신 (최근 접속/등록 항목을 최상단으로 이동, host:port 기준 중복 제거)
server_profile_upsert() {   # server_profile_upsert <host> <port> <user> [label]
    local host="$1" port="${2:-8443}" user="${3:-admin}" label="${4:-}" tmp="$WORK_DIR/srv_upsert.tmp" old_lbl=""
    [ -n "$host" ] || return 0
    [ -n "${HOME:-}" ] && [ -d "$HOME" ] || return 0
    label="${label//$'\t'/ }"; host="${host//$'\t'/ }"; port="${port//$'\t'/ }"; user="${user//$'\t'/ }"
    if [ -f "$SERVER_LIST_FILE" ]; then
        old_lbl=$(awk -F'\t' -v h="$host" -v p="$port" '$2==h && ($3==p || ($3=="" && p=="8443")) { print $1; exit }' "$SERVER_LIST_FILE" 2>/dev/null)
    fi
    if [ -z "$label" ]; then
        label="${old_lbl:-$host}"
    fi
    {
        printf '%s\t%s\t%s\t%s\n' "$label" "$host" "$port" "$user"
        if [ -f "$SERVER_LIST_FILE" ]; then
            awk -F'\t' -v h="$host" -v p="$port" '
                NF>=2 && $2!="" && !($2==h && ($3==p || ($3=="" && p=="8443"))) { print }
            ' "$SERVER_LIST_FILE" 2>/dev/null
        fi
    } > "$tmp" && mv -f "$tmp" "$SERVER_LIST_FILE" 2>/dev/null || rm -f "$tmp"
    chmod 600 "$SERVER_LIST_FILE" 2>/dev/null || true
}

# 지정 순번(1-based)의 서버 프로필 삭제
server_profile_delete() {   # server_profile_delete <idx>
    local idx="$1" tmp="$WORK_DIR/srv_del.tmp"
    [ -f "$SERVER_LIST_FILE" ] || return 0
    awk -F'\t' -v n="$idx" 'NF>=2 && $2!="" { c++; if (c != n) print }' "$SERVER_LIST_FILE" > "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$SERVER_LIST_FILE" 2>/dev/null || rm -f "$tmp"
    chmod 600 "$SERVER_LIST_FILE" 2>/dev/null || true
}

# 멀티 PPDM 서버 프로필(즐겨찾기) 선택 · 추가 · 삭제 팝업 창 (선택 시 0, 취소 시 1 반환)
select_server_profile_window() {
    local labels=() hosts=() ports=() users=() total=0 cur=1 off=0 max_vis vis_h i prev_r prev_c
    local p_msg="" line l h pt u add_lbl add_host add_port add_user
    server_profile_seed

    get_term_size
    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
    while :; do
        labels=(); hosts=(); ports=(); users=(); total=0
        if [ -f "$SERVER_LIST_FILE" ]; then
            while IFS=$'\t' read -r l h pt u; do
                [ -z "$h" ] && continue
                total=$((total + 1))
                labels[$total]="${l:-$h}"
                hosts[$total]="$h"
                ports[$total]="${pt:-8443}"
                users[$total]="${u:-admin}"
            done < "$SERVER_LIST_FILE"
        fi
        [ "$total" -gt 0 ] && [ "$cur" -gt "$total" ] && cur="$total"
        [ "$cur" -lt 1 ] && cur=1

        max_vis=$((TERM_ROWS - 12))
        [ "$max_vis" -lt 5 ] && max_vis=5
        [ "$max_vis" -gt 14 ] && max_vis=14
        vis_h="$total"
        [ "$vis_h" -lt 3 ] && vis_h=3
        [ "$vis_h" -gt "$max_vis" ] && vis_h="$max_vis"
        if [ "$cur" -le "$off" ]; then off=$((cur - 1)); fi
        if [ "$cur" -gt $((off + vis_h)) ]; then off=$((cur - vis_h)); fi
        [ "$off" -lt 0 ] && off=0

        tui_noecho
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
        tui_clear
        tui_home
        draw_topbar "Server Profiles (${total})"
        win_open "PPDM 서버 프로필 목록 (즐겨찾기 ${total}개)" 80 "$((vis_h + 10))"
        win_line ""
        if [ "$total" -eq 0 ]; then
            win_line "  ${C_DIM}저장된 PPDM 서버 프로필이 없습니다.${C_RST}"
            win_line "  ${C_CY}[a] 키를 눌러 새 서버 프로필을 추가하거나, 로그인 시 자동 저장됩니다.${C_RST}"
            win_line ""
        else
            for (( i = off + 1; i <= off + vis_h && i <= total; i++ )); do
                local disp_lbl="${labels[$i]}" disp_addr="${hosts[$i]}:${ports[$i]}" disp_usr="${users[$i]}"
                if [ "$disp_lbl" = "${hosts[$i]}" ]; then
                    line="${disp_addr}  (${disp_usr})"
                else
                    line="[${disp_lbl}]  ${disp_addr}  (${disp_usr})"
                fi
                if [ "$cur" -eq "$i" ]; then
                    win_line "  ${C_CY}|${C_RST}${C_SEL}  ${i}. ${line}  ${C_RST}"
                else
                    win_line "     ${C_GR}${i}.${C_RST} ${C_BD}${line}${C_RST}"
                fi
            done
            for (( i = total; i < vis_h; i++ )); do win_line ""; done
        fi
        if [ -n "$p_msg" ]; then
            win_line "  ${p_msg}"
            p_msg=""
        else
            win_line ""
        fi
        win_sep
        win_line " ${C_PILL} Up/Dn ${C_RST} ${C_TXT}이동${C_RST}  ${C_PILL} Enter ${C_RST} ${C_TXT}접속 선택${C_RST}  ${C_PILL} a ${C_RST} ${C_TXT}서버 추가${C_RST}  ${C_PILL} d ${C_RST} ${C_TXT}삭제${C_RST}  ${C_PILL} Esc ${C_RST} ${C_TXT}닫기${C_RST}" "foot"
        win_close
        tui_clr_below

        while :; do
            read_key 0.3
            if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                TERM_RESIZED=0
                get_term_size
                if [ "$TERM_ROWS" != "$prev_r" ] || [ "$TERM_COLS" != "$prev_c" ]; then
                    prev_r="$TERM_ROWS"; prev_c="$TERM_COLS"
                    break
                fi
                continue
            fi
            case "$KEY" in
                UP|k|K)
                    [ "$total" -gt 0 ] && cur=$((cur > 1 ? cur - 1 : total))
                    break ;;
                DOWN|j|J)
                    [ "$total" -gt 0 ] && cur=$((cur < total ? cur + 1 : 1))
                    break ;;
                PGUP)
                    [ "$total" -gt 0 ] && { cur=$((cur - vis_h)); [ "$cur" -lt 1 ] && cur=1; }
                    break ;;
                PGDN)
                    [ "$total" -gt 0 ] && { cur=$((cur + vis_h)); [ "$cur" -gt "$total" ] && cur="$total"; }
                    break ;;
                HOME|g)
                    cur=1; break ;;
                END|G)
                    [ "$total" -gt 0 ] && cur="$total"; break ;;
                ENTER|" ")
                    if [ "$total" -gt 0 ]; then
                        PPDM_HOST="${hosts[$cur]}"
                        PPDM_PORT="${ports[$cur]}"
                        PPDM_USER="${users[$cur]}"
                        tui_echo
                        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'
                        return 0
                    fi ;;
                a|A)
                    tui_echo
                    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'
                    get_term_size
                    tui_clear
                    draw_topbar "Add Server Profile"
                    win_open "새 PPDM 서버 프로필 등록" 72 16
                    win_line ""
                    win_line "  ${C_DIM}자주 접속하는 PPDM 서버를 즐겨찾기로 저장합니다.${C_RST}"
                    win_line ""
                    win_sep
                    win_line "  ${C_TXT}별칭(선택)${C_RST} ${C_DIM}(예: 본사-PPDM, 비우면 IP 사용)${C_RST}:"
                    win_line "  ${C_TXT}PPDM 주소 ${C_RST} ${C_GR}[${PPDM_HOST}]${C_RST}:"
                    win_line "  ${C_TXT}포트      ${C_RST} ${C_GR}[8443]${C_RST}:"
                    win_line "  ${C_TXT}사용자    ${C_RST} ${C_GR}[${PPDM_USER}]${C_RST}:"
                    win_line ""
                    win_sep
                    win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}확인 / 다음${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}취소${C_RST}" "foot"
                    win_close
                    win_ask_row "$((WIN_TOP + 7))" "별칭(선택)" "" 0 "" 2 || { p_msg="${C_DIM}추가가 취소되었습니다.${C_RST}"; break; }
                    add_lbl="$REPLY"
                    win_ask_row "$((WIN_TOP + 8))" "PPDM 주소 " "$PPDM_HOST" 0 "$PPDM_HOST" 2 || { p_msg="${C_DIM}추가가 취소되었습니다.${C_RST}"; break; }
                    add_host="$REPLY"
                    win_ask_row "$((WIN_TOP + 9))" "포트      " "8443" 0 "8443" 2 || { p_msg="${C_DIM}추가가 취소되었습니다.${C_RST}"; break; }
                    add_port="$REPLY"
                    [[ "$add_port" =~ ^[0-9]+$ ]] || add_port="8443"
                    win_ask_row "$((WIN_TOP + 10))" "사용자    " "$PPDM_USER" 0 "$PPDM_USER" 2 || { p_msg="${C_DIM}추가가 취소되었습니다.${C_RST}"; break; }
                    add_user="$REPLY"
                    if [ -n "$add_host" ]; then
                        server_profile_upsert "$add_host" "$add_port" "$add_user" "$add_lbl"
                        cur=1
                        p_msg="${C_GR}[OK] '${add_lbl:-$add_host}' (${add_host}:${add_port}) 등록 완료${C_RST}"
                    fi
                    break ;;
                d|D)
                    if [ "$total" -gt 0 ]; then
                        local del_name="${labels[$cur]} (${hosts[$cur]})"
                        server_profile_delete "$cur"
                        p_msg="${C_YL}[삭제] ${del_name} 프로필을 삭제했습니다.${C_RST}"
                        break
                    fi ;;
                ESC|q|Q|EOF)
                    tui_echo
                    [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'
                    return 1 ;;
            esac
        done
    done
}

# PPDM 서버 접속 정보(주소/사용자/비밀번호) 입력 및 인증 창 (실패 시 인라인 오류 표시 후 재입력)
do_connect_prompt() {
    local pw="" msg="${1:-}" err_msg="" srv_cnt=0 skip_host_user=0 wrc=0
    server_profile_seed
    if [ "$TUI_ACTIVE" = "1" ] && [ "$INTERACTIVE" = "1" ]; then
        while :; do
            srv_cnt=$(server_profile_count)
            get_term_size
            tui_clear
            draw_topbar "Server Connection"
            win_open "PPDM Server Connection" 74 17
            win_line ""
            win_line "  ${C_ACC}PowerProtect Data Manager 백업 이력 모니터링${C_RST}"
            if [ -n "$err_msg" ]; then
                win_line "  ${C_RD}${err_msg}${C_RST}"
            elif [ -n "$msg" ]; then
                win_line "  ${C_GR}${msg}${C_RST}"
            elif [ "$srv_cnt" -gt 0 ]; then
                win_line "  ${C_DIM}접속 정보를 입력하거나 ${C_CY}Tab${C_DIM} 키로 저장된 서버(${srv_cnt}개)를 선택하세요.${C_RST}"
            else
                win_line "  ${C_DIM}접속할 PPDM 서버 주소와 계정 정보를 입력하세요.${C_RST}"
            fi
            win_line ""
            win_sep
            win_line "  ${C_TXT}PPDM 주소${C_RST} ${C_GR}[${PPDM_HOST}]${C_RST}:"
            win_line "  ${C_TXT}사용자   ${C_RST} ${C_GR}[${PPDM_USER}]${C_RST}:"
            win_line "  ${C_TXT}비밀번호 ${C_RST} :"
            win_line ""
            win_sep
            win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}기본값 / 다음${C_RST}   ${C_PILL} Tab ${C_RST} ${C_TXT}서버 목록(${srv_cnt})${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}종료${C_RST}" "foot"
            win_close

            if [ "$skip_host_user" = "1" ]; then
                skip_host_user=0
                printf '\033[%d;1H' "$((WIN_TOP + 8))"
                win_line "  ${C_TXT}PPDM 주소${C_RST} : ${C_GR}${PPDM_HOST}${C_RST}"
                printf '\033[%d;1H' "$((WIN_TOP + 9))"
                win_line "  ${C_TXT}사용자   ${C_RST} : ${C_GR}${PPDM_USER}${C_RST}"
            else
                win_ask_row "$((WIN_TOP + 8))" "PPDM 주소" "$PPDM_HOST" 0 "$PPDM_HOST" 1
                wrc=$?
                if [ "$wrc" -eq 3 ]; then
                    if select_server_profile_window; then
                        skip_host_user=1; err_msg=""; msg="[OK] 서버 선택됨: ${PPDM_HOST}:${PPDM_PORT} (${PPDM_USER})"
                    fi
                    continue
                elif [ "$wrc" -ne 0 ]; then
                    continue
                fi
                if [ "$REPLY" = "q" ] || [ "$REPLY" = "Q" ]; then
                    if confirm_exit_window; then exit 0; else continue; fi
                fi
                PPDM_HOST="$REPLY"
                win_ask_row "$((WIN_TOP + 9))" "사용자   " "$PPDM_USER" 0 "$PPDM_USER" 1
                wrc=$?
                if [ "$wrc" -eq 3 ]; then
                    if select_server_profile_window; then
                        skip_host_user=1; err_msg=""; msg="[OK] 서버 선택됨: ${PPDM_HOST}:${PPDM_PORT} (${PPDM_USER})"
                    fi
                    continue
                elif [ "$wrc" -ne 0 ]; then
                    continue
                fi
                PPDM_USER="$REPLY"
            fi
            ROOT_URL="https://${PPDM_HOST}:${PPDM_PORT}"
            if [ -n "$PPDM_PASSWORD" ] && [ -z "$msg" ] && [ -z "$err_msg" ]; then
                pw="$PPDM_PASSWORD"
                printf '\033[%d;1H' "$((WIN_TOP + 10))"
                win_line "  ${C_TXT}비밀번호 ${C_RST} : ${C_GR}********${C_RST}"
            else
                win_ask_row "$((WIN_TOP + 10))" "비밀번호 " "" 1 "" 1
                wrc=$?
                if [ "$wrc" -eq 3 ]; then
                    if select_server_profile_window; then
                        skip_host_user=1; err_msg=""; msg="[OK] 서버 선택됨: ${PPDM_HOST}:${PPDM_PORT} (${PPDM_USER})"
                    fi
                    continue
                elif [ "$wrc" -ne 0 ]; then
                    continue
                fi
                pw="$REPLY"
            fi
            printf '\033[%d;1H\033[?25l' "$((WIN_TOP + 13))"
            win_line "  ${C_CY}*${C_RST} ${C_BD}${PPDM_HOST} 서버 인증 중...${C_RST}" "foot"
            printf '\033[%d;1H' "$((WIN_TOP + 17))"
            if api_login "$pw"; then
                unset pw; return 0
            fi
            unset pw
            err_msg="${LOGIN_ERR:-[!] 서버 인증에 실패했습니다. 다시 입력하세요.}"
            msg=""
        done
    fi
    PAD_X="  "
    echo
    echo "${C_DIM}------------------------------------------------------------${C_RST}"
    echo "  ${C_CY}[*]${C_RST} ${C_BD}PowerProtect Data Manager 백업 이력 모니터링 (CLI)${C_RST}"
    echo "${C_DIM}------------------------------------------------------------${C_RST}"
    echo
    if [ "$INTERACTIVE" = "1" ]; then
        ask "  ${C_TXT}PPDM 주소${C_RST}" "$PPDM_HOST"; PPDM_HOST="$REPLY"
        ask "  ${C_TXT}사용자   ${C_RST}" "$PPDM_USER"; PPDM_USER="$REPLY"
        ROOT_URL="https://${PPDM_HOST}:${PPDM_PORT}"
    fi
    if [ -n "$PPDM_PASSWORD" ] && [ -z "$msg" ]; then pw="$PPDM_PASSWORD"
    else printf '  %s비밀번호 %s: ' "$C_TXT" "$C_RST"; read -r -s pw; echo; fi
    api_login "$pw"; unset pw
}

probe_empty_server() {   # 결과 0건일 때 서버의 실제 정책 수 / 누적 이력 수 / 최근 백업 시각 확인
    local pf="$WORK_DIR/diag_p.json" af="$WORK_DIR/diag_a.json" c1 c2 raw_ts
    DIAG_POL_CNT="-"; DIAG_ACT_CNT="-"; DIAG_LAST_TS=""
    c1=$(api_try "$pf" /api/v2/protection-policies --data-urlencode "pageSize=1" --data-urlencode "page=1")
    if [ "$c1" = "200" ]; then
        json_flatten "$pf" > "$pf.flat"
        DIAG_POL_CNT="$(json_get "$pf.flat" page.totalElements)"
        [ -z "$DIAG_POL_CNT" ] && DIAG_POL_CNT="$(json_get "$pf.flat" totalElements)"
        [ -z "$DIAG_POL_CNT" ] && DIAG_POL_CNT="0"
    fi
    c2=$(api_try "$af" /api/v2/activities \
         --data-urlencode 'filter=classType in ("JOB", "JOB_GROUP") and category in ("PROTECT", "REPLICATE", "CLOUD_TIER")' \
         --data-urlencode 'orderby=createTime DESC' \
         --data-urlencode 'pageSize=1' --data-urlencode 'page=1')
    if [ "$c2" = "200" ]; then
        json_flatten "$af" > "$af.flat"
        DIAG_ACT_CNT="$(json_get "$af.flat" page.totalElements)"
        [ -z "$DIAG_ACT_CNT" ] && DIAG_ACT_CNT="$(json_get "$af.flat" totalElements)"
        [ -z "$DIAG_ACT_CNT" ] && DIAG_ACT_CNT="0"
        raw_ts="$(json_get "$af.flat" content.0.startTime)"
        if [ -z "$raw_ts" ] || [ "$raw_ts" = "null" ]; then
            raw_ts="$(json_get "$af.flat" content.0.createTime)"
        fi
        if [ -n "$raw_ts" ] && [ "$raw_ts" != "null" ]; then
            DIAG_LAST_TS=$(awk -v T="$raw_ts" -v TZOFF="$TZOFF" "$AWK_LIB"'BEGIN { e = iso2epoch(T); print (e != "" ? e2s(e) : T) }')
        fi
    fi
}

# ----------------------------- 메인 실행 루프 --------------------------------
# 로컬 타임존 오프셋(TZOFF, 초 단위) 계산 (예: +0900 -> 32400)
_wry_calc_tzoff() {
    local z sgn=1
    z=$(date +%z); [ "${z:0:1}" = "-" ] && sgn=-1
    TZOFF=$(( sgn * (10#${z:1:2} * 3600 + 10#${z:3:2} * 60) ))
}
_wry_calc_tzoff

# 1) TUI 화면 진입 및 최초 PPDM 서버 로그인
tui_enter
do_connect_prompt ""

DO_REFRESH=0
DO_LOGOUT=0
SAVED_P=1
while :; do
    # 2) 로그아웃 요청 시 기존 세션 종료 후 로그인 창으로 복귀
    if [ "$DO_LOGOUT" = "1" ]; then
        api_logout
        DO_LOGOUT=0; DO_REFRESH=0; SAVED_P=1
        do_connect_prompt "[OK] 로그아웃 완료 - 다른 PPDM 서버로 로그인하세요."
        continue
    fi
    # 3) 조회 기간 결정 (새로고침 / 대화형 메뉴 / CLI 옵션)
    if [ "$DO_REFRESH" = "1" ]; then
        recalc_period
    elif [ "$INTERACTIVE" = "1" ]; then
        ask_period
        [ "$DO_LOGOUT" = "1" ] && continue
        SAVED_P=1
    elif [ -n "$OPT_HOURS" ]; then
        [[ "$OPT_HOURS" =~ ^[0-9]+$ ]] && [ "$OPT_HOURS" -gt 0 ] || die "--hours 값은 1 이상의 정수여야 합니다: $OPT_HOURS"
        E_EPOCH=$(ppdm_now); S_EPOCH=$((E_EPOCH - OPT_HOURS * 3600))
    else
        S_EPOCH=$(to_epoch "$OPT_START" 0) || die "시작 일시 형식 오류: $OPT_START (예: 2026-11-01 또는 '2026-11-01 18:00')"
        if [ -n "$OPT_END" ]; then
            E_EPOCH=$(to_epoch "$OPT_END" 1) || die "종료 일시 형식 오류: $OPT_END"
        else
            E_EPOCH=$(ppdm_now)
        fi
    fi

    # 4) 토큰 유효성 확인(1시간 만료 시 재로그인, 10분 경과 시 자동 갱신) 및 조회 진행 창 표시
    api_ensure_token
    TITLE="$(date -d "@$S_EPOCH" '+%Y-%m-%d %H:%M:%S') ~ $(date -d "@$E_EPOCH" '+%Y-%m-%d %H:%M:%S')"
    FETCH_FOOT_ROW=""
    if [ "$TUI_ACTIVE" = "1" ]; then
        get_term_size
        tui_clear
        if [ "$DO_REFRESH" = "1" ]; then
            draw_topbar "${PPDM_HOST} | Refreshing..."
            win_open "백업 이력 새로고침" 68 12
        else
            draw_topbar "${PPDM_HOST} | Fetching..."
            win_open "백업 이력 조회 중" 68 12
        fi
        win_line ""
        win_line " ${C_ACC}대상 서버${C_RST}  :  ${C_GR}${PPDM_HOST}${C_RST}"
        win_line " ${C_ACC}조회 기간${C_RST}  :  ${C_BD}${TITLE}${C_RST}"
        win_line ""
        win_sep
        win_line "  ${C_CY}*${C_RST} ${C_BD}PPDM API 백업 이력 요청 중...${C_RST}" "foot"
        win_close
        FETCH_FOOT_ROW=$((WIN_TOP + 8))
    else
        echo
        echo "  ${C_BD}조회 기간:${C_RST} ${C_CY}${TITLE}${C_RST}"
    fi

    RAW="$WORK_DIR/raw.tsv"; ROWS="$WORK_DIR/rows.tsv"
    fetch_activities "$S_EPOCH" "$E_EPOCH" "$RAW"
    FETCH_FOOT_ROW=""
    normalize < "$RAW" | build_job_rows "$S_EPOCH" "$E_EPOCH" |
        LC_ALL=C sort -t"$TAB" -k1,1 -k2,2n -k3,3 -k12,12n -k14,14 > "$ROWS"

    WAS_REFRESH="$DO_REFRESH"
    DO_REFRESH=0

    if [ ! -s "$ROWS" ]; then
        if [ "$TUI_ACTIVE" = "1" ]; then
            probe_empty_server
            while :; do
                get_term_size
                tui_clear
                draw_topbar "${PPDM_HOST} | No Results"
                win_open "조회 결과 없음" 76 15
                win_line ""
                if [ -n "${API_LAST_ERR:-}" ]; then
                    win_line "  ${C_RD}[!] API 조회 중 오류가 발생했습니다 (${API_LAST_ERR}).${C_RST}"
                else
                    win_line "  ${C_YL}[!] 선택한 조회 기간에 백업 이력이 없습니다.${C_RST}"
                fi
                win_line "  ${C_ACC}대상 서버${C_RST} : ${C_GR}${PPDM_HOST}${C_RST}  (조회 구간 수신: ${GOT_COUNT:-0}건)"
                win_line "  ${C_ACC}조회 기간${C_RST} : ${C_BD}${TITLE}${C_RST}"
                win_line "  ${C_ACC}서버 현황${C_RST} : 등록 정책 ${C_CY}${DIAG_POL_CNT}개${C_RST}  |  누적 백업 이력 ${C_CY}${DIAG_ACT_CNT}건${C_RST}"
                if [ -n "$DIAG_LAST_TS" ]; then
                    win_line "  ${C_ACC}최근 백업${C_RST} : ${C_GR}${DIAG_LAST_TS}${C_RST}"
                else
                    win_line "  ${C_ACC}최근 백업${C_RST} : ${C_DIM}이력 없음 (다른 서버 조회는 [l] 로그아웃 후 변경)${C_RST}"
                fi
                win_line ""
                win_sep
                win_line "  ${C_PILL} Enter / Esc ${C_RST} ${C_TXT}메뉴${C_RST}   ${C_PILL} l ${C_RST} ${C_TXT}로그아웃 (서버 변경)${C_RST}" "foot"
                win_close
                tui_noecho
                NR_REDRAW=0
                while :; do
                    read_key 0.3
                    if [ "$KEY" = "l" ] || [ "$KEY" = "L" ]; then
                        if confirm_logout_window; then DO_LOGOUT=1; break; fi
                        NR_REDRAW=1; break
                    fi
                    [ "$KEY" = "ENTER" ] || [ "$KEY" = "ESC" ] || [ "$KEY" = "q" ] || [ "$KEY" = "Q" ] || [ "$KEY" = "EOF" ] && break
                done
                [ "$NR_REDRAW" = "1" ] && continue
                break
            done
            tui_echo
            [ "$DO_LOGOUT" = "1" ] && continue
        else
            echo
            echo "  ${C_YL}[!] 조회 기간에 백업 이력이 없습니다.${C_RST}"
        fi
    elif [ -t 1 ]; then
        PDIR="$WORK_DIR/pages"
        rm -rf "$PDIR"; mkdir -p "$PDIR"
        render "$TITLE" "$PDIR" < "$ROWS"
        get_term_size
        PREV_ROWS="$TERM_ROWS"; PREV_COLS="$TERM_COLS"
        BODY_ROWS=$((TERM_ROWS - 11))
        [ "$BODY_ROWS" -lt 5 ] && BODY_ROWS=5
        paginate_screens "$PDIR" "$BODY_ROWS" "$((TERM_COLS - 6))"
        TOTAL_P=$(cat "$PDIR/total_pages.txt" 2>/dev/null || echo 1)
        [[ "$TOTAL_P" =~ ^[0-9]+$ ]] && [ "$TOTAL_P" -ge 1 ] || TOTAL_P=1
        CUR_P="$SAVED_P"
        [ "$CUR_P" -gt "$TOTAL_P" ] && CUR_P="$TOTAL_P"
        [ "$CUR_P" -lt 1 ] && CUR_P=1
        if [ "$WAS_REFRESH" = "1" ]; then
            P_MSG="${C_GR}[OK] 새로고침 완료 ($(date +%H:%M:%S))${C_RST}"
        else
            P_MSG=""
        fi
        TERM_RESIZED=0
        trap 'TERM_RESIZED=1' WINCH
        SKIP_XLSX=0
        tui_noecho
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
        tui_clear
        while :; do
            tui_home
            draw_topbar "${PPDM_HOST} | Page ${CUR_P}/${TOTAL_P}"
            PAGE_TITLE=$(awk -v n="$CUR_P" 'NR==n{print; exit}' "$PDIR/page_titles.txt" 2>/dev/null)
            if [ -n "$P_MSG" ]; then
                W_FOOT="${C_YL}${P_MSG}${C_RST}"
                P_MSG=""
            else
                W_FOOT="${C_PILL} <-/-> ${C_RST} ${C_TXT}페이지${C_RST}  ${C_PILL} Enter ${C_RST} ${C_TXT}다음 정책${C_RST}  ${C_PILL} m ${C_RST} ${C_TXT}정책 목록${C_RST}  ${C_PILL} e ${C_RST} ${C_TXT}오류 검색${C_RST}  ${C_PILL} r ${C_RST} ${C_TXT}새로고침${C_RST}  ${C_PILL} s ${C_RST} ${C_TXT}저장${C_RST}  ${C_PILL} Esc ${C_RST} ${C_TXT}메뉴${C_RST}"
            fi
            render_win_page "$PDIR/page_${CUR_P}.txt" "${PAGE_TITLE}" "[ ${CUR_P} / ${TOTAL_P} ]" "$W_FOOT" "$TERM_COLS" "$TERM_ROWS"
            [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25l'
            P_QUIT=0
            while :; do
                read_key 0.3
                if [ "$KEY" = "TIMEOUT" ] || [ "$TERM_RESIZED" = "1" ]; then
                    TERM_RESIZED=0
                    P_NOW=$(date +%s)
                    if [ $((P_NOW - ${LOGIN_TIME:-$P_NOW})) -lt "${SESSION_MAX_SEC:-3600}" ] && [ $((P_NOW - ${TOKEN_TIME:-0})) -ge 600 ]; then
                        api_refresh_token || true
                    fi
                    get_term_size
                    if [ "$TERM_ROWS" != "$PREV_ROWS" ] || [ "$TERM_COLS" != "$PREV_COLS" ]; then
                        CUR_META=$(awk -v n="$CUR_P" 'NR==n{print; exit}' "$PDIR/page_meta.txt" 2>/dev/null)
                        CUR_RAW="${CUR_META%%$TAB*}"
                        CUR_REST="${CUR_META#*$TAB}"
                        CUR_LINE="${CUR_REST%%$TAB*}"
                        PREV_ROWS="$TERM_ROWS"; PREV_COLS="$TERM_COLS"
                        BODY_ROWS=$((TERM_ROWS - 11))
                        [ "$BODY_ROWS" -lt 5 ] && BODY_ROWS=5
                        paginate_screens "$PDIR" "$BODY_ROWS" "$((TERM_COLS - 6))"
                        TOTAL_P=$(cat "$PDIR/total_pages.txt" 2>/dev/null || echo 1)
                        [[ "$TOTAL_P" =~ ^[0-9]+$ ]] && [ "$TOTAL_P" -ge 1 ] || TOTAL_P=1
                        if [ -n "$CUR_RAW" ] && [ -n "$CUR_LINE" ]; then
                            CUR_P=$(find_page_by_meta "$PDIR" "$CUR_RAW" "$CUR_LINE")
                        fi
                        [[ "$CUR_P" =~ ^[0-9]+$ ]] || CUR_P=1
                        [ "$CUR_P" -gt "$TOTAL_P" ] && CUR_P="$TOTAL_P"
                        [ "$CUR_P" -lt 1 ] && CUR_P=1
                        tui_clear
                        break
                    fi
                    continue
                fi
                case "$KEY" in
                    RIGHT|DOWN|PGDN|n|N|" ")
                        if [ "$CUR_P" -lt "$TOTAL_P" ]; then CUR_P=$((CUR_P + 1))
                        else P_MSG="! 마지막 페이지입니다. (s: 저장, Esc: 메뉴)"; fi
                        break ;;
                    LEFT|UP|PGUP|p|P)
                        if [ "$CUR_P" -gt 1 ]; then CUR_P=$((CUR_P - 1))
                        else P_MSG="! 첫 페이지입니다."; fi
                        break ;;
                    HOME|g)
                        CUR_P=1; break ;;
                    END|G)
                        CUR_P="$TOTAL_P"; break ;;
                    r|R)
                        SAVED_P="$CUR_P"
                        DO_REFRESH=1
                        P_QUIT=1; break ;;
                    m|M)
                        select_policy_window "$PDIR" "$CUR_P"
                        if [[ "${SELECTED_P:-0}" =~ ^[0-9]+$ ]] && [ "$SELECTED_P" -ge 1 ] && [ "$SELECTED_P" -le "$TOTAL_P" ]; then
                            CUR_P="$SELECTED_P"
                        fi
                        break ;;
                    e|E|"/")
                        search_error_window "$ROWS"
                        tui_clear; break ;;
                    ENTER)
                        NEXT_POL_P=$(find_next_policy_page "$PDIR" "$CUR_P")
                        if [[ "$NEXT_POL_P" =~ ^[0-9]+$ ]] && [ "$NEXT_POL_P" -ge 1 ]; then
                            CUR_P="$NEXT_POL_P"
                        else
                            P_MSG="! 마지막 정책입니다. (s: 저장, Esc: 메뉴)"
                        fi
                        break ;;
                    s|S)
                        SKIP_XLSX=0; P_QUIT=1; break ;;
                    ESC|q|Q)
                        if confirm_menu_window; then
                            SKIP_XLSX=1; P_QUIT=1; break
                        fi
                        tui_clear; break ;;
                    EOF)
                        SKIP_XLSX=1; P_QUIT=1; break ;;
                esac
            done
            [ "$P_QUIT" = "1" ] && break
        done
        tui_echo
        [ "$TUI_ACTIVE" = "1" ] && printf '\033[?25h'
        trap - WINCH
    else
        render "$TITLE" "" < "$ROWS"
    fi

    [ "$DO_REFRESH" = "1" ] || [ "$DO_LOGOUT" = "1" ] || [ "$SKIP_XLSX" = "1" ] && continue

    if [ -n "$OPT_CSV" ]; then
        save_xlsx "$OPT_CSV" < "$ROWS" || { [ "$INTERACTIVE" = "1" ] || exit 1; }
    elif [ "$INTERACTIVE" = "1" ] && [ -s "$ROWS" ]; then
        if [ "$TUI_ACTIVE" = "1" ]; then
            def_xlsx="ppdm_backup_$(date -d "@$S_EPOCH" +%Y%m%d_%H%M)_$(date -d "@$E_EPOCH" +%Y%m%d_%H%M).xlsx"
            save_out=""
            while :; do
                get_term_size
                tui_clear
                draw_topbar "${PPDM_HOST} | Export XLSX"
                win_open "엑셀(.xlsx) 내보내기" 78 14
                win_line ""
                win_line "  ${C_ACC}조회 결과를 엑셀(.xlsx) 파일로 저장할 수 있습니다.${C_RST}"
                win_line ""
                win_sep
                win_line "  ${C_TXT}저장 여부 (y/N)${C_RST} ${C_GR}[N]${C_RST}:"
                win_line "  ${C_TXT}파일명         ${C_RST} ${C_DIM}(y 입력 시 지정)${C_RST}"
                win_line ""
                win_sep
                win_line "  ${C_PILL} Enter ${C_RST} ${C_TXT}확인 / 건너뛰기(N)${C_RST}   ${C_PILL} Esc ${C_RST} ${C_TXT}취소 (메뉴로)${C_RST}" "foot"
                win_close
                if ! win_ask_row "$((WIN_TOP + 7))" "저장 여부 (y/N)" "N" 0 "N" 2; then
                    if confirm_menu_window "엑셀 저장 취소 확인" "엑셀 저장을 취소하고 메뉴로 돌아가시겠습니까?"; then
                        break
                    fi
                    continue
                fi
                if [ "$REPLY" = "y" ] || [ "$REPLY" = "Y" ]; then
                    if ! win_ask_row "$((WIN_TOP + 8))" "파일명         " "$def_xlsx" 0 "$def_xlsx" 2; then
                        if confirm_menu_window "엑셀 저장 취소 확인" "엑셀 저장을 취소하고 메뉴로 돌아가시겠습니까?"; then
                            break
                        fi
                        continue
                    fi
                    printf '\033[%d;1H\033[?25l' "$((WIN_TOP + 11))"
                    win_line "  ${C_CY}*${C_RST} ${C_BD}엑셀 파일 생성 중...${C_RST}" "foot"
                    printf '\033[%d;1H' "$((WIN_TOP + 9))"
                    if save_out=$(save_xlsx "$REPLY" < "$ROWS" 2>&1); then
                        win_line "  ${C_GR}[OK]${C_RST} ${C_BD}${save_out}${C_RST}"
                    else
                        win_line "  ${C_RD}[실패]${C_RST} ${C_BD}${save_out}${C_RST}"
                    fi
                    printf '\033[%d;1H' "$((WIN_TOP + 11))"
                    win_line "  ${C_PILL} Enter / Esc ${C_RST} ${C_TXT}메뉴로 돌아가기${C_RST}" "foot"
                    tui_noecho
                    while :; do
                        read_key 0.3
                        [ "$KEY" = "ENTER" ] || [ "$KEY" = "ESC" ] || [ "$KEY" = "q" ] || [ "$KEY" = "Q" ] || [ "$KEY" = "EOF" ] && break
                    done
                    tui_echo
                fi
                break
            done
        else
            echo
            echo "${C_DIM}  ------------------------------------------------------------${C_RST}"
            ask "  ${C_YL}>> 엑셀(.xlsx)로 저장하시겠습니까? (y/N)${C_RST}" "N"
            if [ "$REPLY" = "y" ] || [ "$REPLY" = "Y" ]; then
                ask "  파일명" "ppdm_backup_$(date -d "@$S_EPOCH" +%Y%m%d_%H%M)_$(date -d "@$E_EPOCH" +%Y%m%d_%H%M).xlsx"
                save_xlsx "$REPLY" < "$ROWS"
            fi
        fi
    fi

    [ "$INTERACTIVE" = "1" ] || break
    echo
done
exit 0
