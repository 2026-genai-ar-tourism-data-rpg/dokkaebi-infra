# dokkaebi-infra

> 전체 서비스의 배포·운영 설정 단일 진실 공급원(SSOT).

## 로컬 풀스택 실행

> 전제: 레포들을 **형제 폴더**로 클론 (`dokkaebi-ai`·`dokkaebi-server`·`dokkaebi-infra` 가 같은 부모 폴더 아래).

```bash
# 1) AI 서비스 환경변수 준비 (키 없으면 provider=mock 으로 구동)
cp ../dokkaebi-ai/.env.example ../dokkaebi-ai/.env   # 필요시 키 채우기

# 2) 풀스택 기동 (현재 = ai + postgres + redis)
cd dokkaebi-infra
docker compose up --build
#  → ai:       http://localhost:8001/v1/health
#  → postgres: localhost:5432 (dokkaebi/dokkaebi)
#  → redis:    localhost:6379
```

## 구성 (`docker-compose.yml`)

| 서비스 | 이미지/빌드 | 포트 | 비고 |
|---|---|---|---|
| `postgres` | postgres:16 | 5432 | 게임/노드 DB (healthcheck) |
| `redis` | redis:7 | 6379 | 세션·파티룸·랭킹·캐시 |
| `ai` | build `../dokkaebi-ai` | 8001 | 핫패스(LangGraph+LLM), `.env` 주입 |
| `server` | (TODO) `../dokkaebi-server` | 8000 | 생기면 주석 해제 |

## 배포 모델 (요약)

> 상세: [report/아키텍처_파이프라인.md](../report/아키텍처_파이프라인.md) 9절

- **Persistent 컨테이너**: `ai`(+`server`) — 실시간·인메모리·LLM 때문에 Lambda ❌
- **Serverless(Lambda/스케줄)**: 데이터 배치(수집·노드빌더·임베딩)·온디맨드 fetch. 무거운 배치는 AWS Batch/Fargate Task

## 내용 (확장 예정)

- `docker-compose.yml` — 로컬 풀스택 ✅
- 배포 매니페스트 (ECS/Fargate) — TODO
- GitHub Actions 재사용 워크플로우 — TODO
- DB 마이그레이션 정책 — TODO
