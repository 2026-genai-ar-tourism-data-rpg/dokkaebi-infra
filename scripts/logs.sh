#!/usr/bin/env bash
# ============================================================
# [v1] logs.sh — 프로덕션 EC2 로그 실시간 보기
# pipeline: 인프라 / 운영 관측
# ⚠️ 이 스크립트는 **맥(로컬)에서** 실행한다. 서버 안에서 돌리는 게 아니다.
#    보는 대상은 언제나 배포 EC2(3.37.85.193)다 — ssh로 붙어 그쪽에서
#    docker compose logs 를 실행하고 출력만 받아와 가공한다. 맥에는 docker가 없다.
# 구현(요약): ssh 별칭 `dokkaebi`로 붙어 compose 로그를 따라붙는다(-f).
#            시간은 컨테이너가 UTC로 찍으므로 KST(+9)로 변환해 보여준다 —
#            "12일 데이터가 왜 11일로 보이지"에 두 번 당하지 않으려는 것.
#            22포트는 보안그룹 등록 IP만 열려 있어 `sg` 서브커맨드로 현재 IP를 연다.
# 구현일: 2026-09-12 | 작성: kys
# ============================================================
set -uo pipefail

HOST=dokkaebi                       # ~/.ssh/config 의 Host 별칭
REMOTE_DIR='~/dokkaebi/dokkaebi-infra'
COMPOSE="docker compose -f docker-compose.prod.yml"
SG_ID=sg-04075e0ba91310e20
AWS_PROFILE_NAME=deploy
REGION=ap-northeast-2

RED=$'\033[31m'; YEL=$'\033[33m'; GRN=$'\033[32m'; DIM=$'\033[2m'; OFF=$'\033[0m'

usage() {
  cat <<'USAGE'
사용법: ./scripts/logs.sh [서비스] [옵션]
       (맥에서 실행 — 대상은 배포 EC2 3.37.85.193)

서비스 (생략하면 server+ai 동시)
  server        게임 서버(NestJS)   ※ 404 등 4xx는 여기 안 남는다
  ai            AI 백엔드(FastAPI)  — 시나리오 생성·LLM 호출이 보인다
  caddy         리버스 프록시       — 모든 요청의 경로·상태코드·클라이언트IP
  postgres      DB
  redis         캐시
  all           전부

옵션
  -n N          과거 N줄부터 (기본 100)
  -s TIME       기준 시각부터 (예: 30m, 2h, 2026-09-12T06:00:00)
  -g PATTERN    패턴만 (대소문자 무시)
  -1            따라붙지 않고 한 번만 출력
  -u            시각을 UTC 원본 그대로 (기본은 KST 변환)

서브커맨드
  status        컨테이너 상태
  sg            현재 공인 IP를 보안그룹 22포트에 등록 (접속 안 될 때)
  psql "SQL"    프로덕션 DB 조회 (시각은 KST로 변환해 출력)

예시
  ./scripts/logs.sh                      # server+ai 실시간
  ./scripts/logs.sh ai -s 1h             # AI 최근 1시간부터 따라붙기
  ./scripts/logs.sh caddy                # 들어오는 요청 전부 실시간
  ./scripts/logs.sh caddy -g verify-location -n 500 -1   # 도착 인증 요청만
  ./scripts/logs.sh psql "SELECT * FROM quest_runs ORDER BY started_at DESC LIMIT 5;"
USAGE
}

# 로그 앞머리의 UTC 타임스탬프를 KST로 바꾼다. 형식 두 가지를 다룬다:
#   2026-09-12T06:31:15.971Z        (docker --timestamps)
#   2026-09-12 06:31:15,971         (python logging)
to_kst() {
  python3 -c '
import sys, re
from datetime import datetime, timedelta
# 소수점 이하와 Z까지 통째로 먹어치운다 — 안 그러면 "15:07:16KST.080526999Z"가 된다.
PAT = re.compile(r"(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:[.,]\d+)?Z?")
def shift(m):
    try:
        dt = datetime.strptime(m.group(1) + " " + m.group(2), "%Y-%m-%d %H:%M:%S") + timedelta(hours=9)
    except ValueError:
        return m.group(0)
    return dt.strftime("%m-%d %H:%M:%S")
# 한 줄에 docker 프리픽스와 앱 로거 시각이 둘 다 있을 수 있다. 하나만 바꾸면
# KST와 UTC가 한 줄에 섞여 더 헷갈리므로 전부 바꾸고, 나란히 같은 값이 되면 접는다.
DUP = re.compile(r"(\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s+\1(?=\s|$)")

# NestJS는 자체 포맷으로 한 번 더 찍는다: "08/31/2026, 1:41:07 PM".
# 이것만 UTC로 남으면 KST 프리픽스와 한 줄에 섞여 시각을 두 번 읽게 된다.
NEST = re.compile(r"(\d{2})/(\d{2})/(\d{4}), (\d{1,2}:\d{2}:\d{2}) (AM|PM)")
def shift_nest(m):
    try:
        dt = datetime.strptime(f"{m.group(3)}-{m.group(1)}-{m.group(2)} {m.group(4)} {m.group(5)}",
                               "%Y-%m-%d %I:%M:%S %p") + timedelta(hours=9)
    except ValueError:
        return m.group(0)
    return dt.strftime("%m-%d %H:%M:%S")

for line in sys.stdin:
    line = NEST.sub(shift_nest, PAT.sub(shift, line))
    sys.stdout.write(DUP.sub(r"\1", line))
    sys.stdout.flush()
' 2>/dev/null
}

# Caddy 액세스 로그는 JSON 한 줄이 화면을 가득 채운다. 눈으로 훑을 수 있게 접는다:
#   16:36:25  118.235.14.91  POST /v1/runs/…/verify-location  404  2ms
# 액세스 로그가 아닌 줄(기동·TLS 갱신 등)은 그대로 흘려보낸다.
fmt_caddy() {
  python3 -c '
import sys, os, json
from datetime import datetime, timedelta
SHIFT = int(os.environ.get("TZSHIFT", "9"))   # -u 로 UTC 보기를 고르면 0
C = {2:"\033[32m", 3:"\033[36m", 4:"\033[33m", 5:"\033[31m"}   # 2xx 초록 3xx 청록 4xx 노랑 5xx 빨강
OFF, DIM = "\033[0m", "\033[2m"
for line in sys.stdin:
    i = line.find("{")
    if i == -1:
        sys.stdout.write(line); sys.stdout.flush(); continue
    try:
        d = json.loads(line[i:])
    except Exception:
        sys.stdout.write(line); sys.stdout.flush(); continue
    if not str(d.get("logger","")).startswith("http.log.access"):
        sys.stdout.write(line); sys.stdout.flush(); continue
    r  = d.get("request", {})
    ts = datetime.utcfromtimestamp(d.get("ts", 0)) + timedelta(hours=SHIFT)
    st = int(d.get("status", 0))
    ms = d.get("duration", 0) * 1000
    ua = (r.get("headers", {}).get("User-Agent") or [""])[0][:28]
    sys.stdout.write("{} {}{:<15}{} {:<6} {:<52} {}{:>3}{} {:>6.0f}ms {}{}{}\n".format(
        ts.strftime("%m-%d %H:%M:%S"), DIM, r.get("client_ip",""), OFF,
        r.get("method",""), (r.get("uri","") or "")[:52],
        C.get(st//100, ""), st, OFF, ms, DIM, ua, OFF))
    sys.stdout.flush()
' 2>/dev/null
}

reachable() { nc -z -w 6 3.37.85.193 22 >/dev/null 2>&1; }

hint_unreachable() {
  echo "${RED}EC2 22번 포트에 닿지 않습니다.${OFF}" >&2
  echo "  현재 공인 IP: $(curl -fsS -m 5 https://checkip.amazonaws.com 2>/dev/null || echo '확인 실패')" >&2
  echo "  → ${YEL}./scripts/logs.sh sg${OFF} 로 현재 IP를 보안그룹에 등록하세요." >&2
  echo "  ${DIM}모바일 테더링(SKT/KT)에서는 등록해도 안 되는 경우가 있습니다 —" >&2
  echo "   캐리어 NAT 때문에 AWS가 보는 출발지 IP가 달라서입니다. 집 Wi-Fi를 쓰세요.${OFF}" >&2
}

cmd_sg() {
  local ip; ip=$(curl -fsS -m 8 https://checkip.amazonaws.com) || { echo "${RED}공인 IP 확인 실패${OFF}" >&2; exit 1; }
  echo "현재 IP: ${GRN}${ip}${OFF} — 보안그룹 ${SG_ID} 22포트에 등록합니다."
  AWS_PROFILE=$AWS_PROFILE_NAME AWS_DEFAULT_REGION=$REGION \
    aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
      --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${ip}/32,Description=kys $(date +%Y-%m-%d)}]" \
      --output text >/dev/null 2>&1 \
    && echo "${GRN}등록 완료${OFF}" \
    || echo "${YEL}이미 등록돼 있거나 실패했습니다.${OFF}"
  echo "--- 현재 22포트 허용 목록 ---"
  AWS_PROFILE=$AWS_PROFILE_NAME AWS_DEFAULT_REGION=$REGION \
    aws ec2 describe-security-group-rules --filters Name=group-id,Values="$SG_ID" \
      --query "SecurityGroupRules[?IsEgress==\`false\` && FromPort==\`22\`].[CidrIpv4,Description]" --output text
  reachable && echo "${GRN}22번 포트 도달 확인${OFF}" || hint_unreachable
}

cmd_status() {
  reachable || { hint_unreachable; exit 1; }
  ssh "$HOST" "cd $REMOTE_DIR && $COMPOSE ps --format '{{.Service}}\t{{.Status}}'"
}

cmd_psql() {
  [ $# -ge 1 ] || { echo "SQL을 넘기세요." >&2; exit 1; }
  reachable || { hint_unreachable; exit 1; }
  local sql=$1
  ssh "$HOST" "cd $REMOTE_DIR && $COMPOSE exec -T postgres psql -U dokkaebi -d dokkaebi -c \"${sql//\"/\\\"}\"" | to_kst
}

# ── 인자 파싱 ────────────────────────────────────────────────
case "${1:-}" in
  -h|--help|help) usage; exit 0 ;;
  status)         cmd_status; exit $? ;;
  sg)             cmd_sg; exit $? ;;
  psql)           shift; cmd_psql "$@"; exit $? ;;
esac

SERVICES=""; TAIL=100; SINCE=""; PATTERN=""; FOLLOW=1; KST=1
if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
  case "$1" in
    all) SERVICES="" ;;
    *)   SERVICES="$1" ;;
  esac
  shift
else
  SERVICES="server ai"
fi

while [ $# -gt 0 ]; do
  case "$1" in
    -n) TAIL="$2"; shift 2 ;;
    -s) SINCE="$2"; shift 2 ;;
    -g) PATTERN="$2"; shift 2 ;;
    -1) FOLLOW=0; shift ;;
    -u) KST=0; shift ;;
    *)  echo "알 수 없는 옵션: $1" >&2; usage; exit 1 ;;
  esac
done

reachable || { hint_unreachable; exit 1; }

ARGS="--tail $TAIL --timestamps"
[ -n "$SINCE" ] && ARGS="$ARGS --since $SINCE"
[ "$FOLLOW" -eq 1 ] && ARGS="$ARGS -f"

echo "${DIM}▶ ${SERVICES:-전체} | tail=$TAIL${SINCE:+ since=$SINCE}${PATTERN:+ grep=$PATTERN} | $([ $KST -eq 1 ] && echo KST || echo UTC)${OFF}" >&2
[ "$FOLLOW" -eq 1 ] && echo "${DIM}  (Ctrl+C 로 종료)${OFF}" >&2

# -t 로 TTY를 잡아야 Ctrl+C 가 원격 docker 까지 전달돼 세션이 남지 않는다.
run() { ssh -t "$HOST" "cd $REMOTE_DIR && $COMPOSE logs $ARGS $SERVICES" 2>/dev/null; }

# grep은 포매팅 전(원본 JSON)에 건다 — 접고 나면 사라지는 필드까지 찾을 수 있게.
# fmt_caddy는 액세스 로그가 아닌 줄을 그대로 통과시키므로 항상 끼워도 안전하다.
export TZSHIFT=$([ "$KST" -eq 1 ] && echo 9 || echo 0)
if [ -n "$PATTERN" ]; then
  if [ "$KST" -eq 1 ]; then run | grep --line-buffered -i "$PATTERN" | fmt_caddy | to_kst
  else                       run | grep --line-buffered -i "$PATTERN" | fmt_caddy; fi
else
  if [ "$KST" -eq 1 ]; then run | fmt_caddy | to_kst
  else                       run | fmt_caddy; fi
fi
