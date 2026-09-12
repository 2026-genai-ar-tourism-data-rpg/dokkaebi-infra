#!/usr/bin/env bash
# ============================================================
# [v1] logs.sh — 프로덕션 EC2 로그 실시간 보기
# pipeline: 인프라 / 운영 관측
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

서비스 (생략하면 server+ai 동시)
  server        게임 서버(NestJS)   ※ 404 등 4xx는 여기 안 남는다
  ai            AI 백엔드(FastAPI)  — 시나리오 생성·LLM 호출이 보인다
  caddy         리버스 프록시       ※ 액세스 로그가 꺼져 있으면 기동 로그뿐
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
  ./scripts/logs.sh server -g verify -1  # verify 관련만 한 번 출력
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
PAT = re.compile(r"(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})")
def shift(m):
    try:
        dt = datetime.strptime(m.group(1) + " " + m.group(2), "%Y-%m-%d %H:%M:%S") + timedelta(hours=9)
    except ValueError:
        return m.group(0)
    return dt.strftime("%m-%d %H:%M:%S") + "\033[2mKST\033[0m"
for line in sys.stdin:
    sys.stdout.write(PAT.sub(shift, line, count=1))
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

if [ -n "$PATTERN" ]; then
  if [ "$KST" -eq 1 ]; then run | grep --line-buffered -i "$PATTERN" | to_kst
  else                       run | grep --line-buffered -i "$PATTERN"; fi
else
  if [ "$KST" -eq 1 ]; then run | to_kst
  else                       run; fi
fi
