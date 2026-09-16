# 도깨비 배포 가이드 (서버 배포 + App Store 등록)

> 담당: 김예슬 (서버 배포) · 작성 2026-08-26 · 수정 2026-08-31
> 범위: AWS 서버 배포(ai+server+pg+redis) 및 **iOS(아이폰) App Store 등록** 절차.
> **타깃은 아이폰(iOS) 우선** — Android(Google Play)는 §7에 절차만 남겨두고 iOS 출시 후 진행.
> 멀티플레이(socket) 관련 인프라는 스토어 배포 완료 후 별도 진행 — 이 문서에서 제외.

---

## ✅ 실배포 현황 (2026-08-31 완료)

| 항목 | 값 |
|---|---|
| EC2 | `i-0e095c0a24ec30e15` (t3.medium, 서울, Ubuntu 24.04, 30GB gp3) — AWS 프로파일 `deploy` (계정 894831047310) |
| Elastic IP | `3.37.85.193` |
| 도메인 | `https://dokkaebi-api.yeseulkim.cloud` (Route 53, TLS 자동발급 확인) |
| 보안그룹 | `dokkaebi-sg`(`sg-04075e0ba91310e20`) — 80/443 전체, **22는 김예슬 IP만**(IP 바뀌면 콘솔/CLI로 추가). Actions 러너는 워크플로우가 자기 IP를 **배포 중에만** 열었다 닫음(§4.5) |
| SSH 키 | `~/.ssh/dokkaebi-ec2` (본인 접속용) · `~/.ssh/dokkaebi-gha` (Actions 배포용, authorized_keys 등록됨) |
| Secrets | `DEPLOY_HOST`/`DEPLOY_SSH_KEY` — org 권한 없어 **레포별 등록** (ai·server·infra 3곳) |
| 검증 | `/v1/health` 200 + 게스트 로그인(토큰 발급) 성공. 스택 5개 전부 Up |
| EC2 체크아웃 | ai=dev, server·infra=`deploy-cicd/kys/v1` (PR 머지 전 임시) → main 머지 후 첫 CI 실행이 main으로 정렬 |

⚠️ 첫 빌드에서 server Dockerfile 수정 필요했음: better-sqlite3(typeorm peer)가 `--omit=dev`에도 설치되어 python3/make/g++ 추가 (PR #16에 포함).

---

## 0. 전체 그림

```
[Flutter 앱] --HTTPS--> [Caddy :443] --> [dokkaebi-server :8000] --> [dokkaebi-ai :8001]
                                                    |                        |
                                                 [Postgres 16]           [Redis 7]
```

- **EC2 1대 + docker compose**로 전부 올린다. (MVP 규모에서 ECS/EKS는 과함)
- iOS 심사는 **HTTPS(ATS) 필수** → 도메인 + TLS가 선택이 아니라 필수.
  TLS는 Caddy가 Let's Encrypt로 자동 발급/갱신.
- 앱은 빌드 시 `--dart-define=SERVER_BASE_URL=https://<도메인>` 으로 서버 주소 주입
  ([dokkaebi-app/lib/config.dart](../dokkaebi-app/lib/config.dart) 참고).

**예상 비용**: EC2 t3.medium ~월 5만원 + Apple $99/년 (도메인은 보유한 yeseulkim.cloud 재사용, Google Play $25는 Android 진행 시)

---

## 1. 사전 준비 체크리스트

- [ ] AWS 계정 (있음) — 루트 대신 IAM 사용자로 작업 권장, MFA 켜기
- [x] 도메인: 보유 중인 `yeseulkim.cloud` 재사용 — 서브도메인 `dokkaebi-api.yeseulkim.cloud` (API용, 사용자 비노출이라 무방. 구매 불필요)
- [ ] **Upstage API 키** (실서비스 LLM: solar-pro) — https://console.upstage.ai
- [ ] **TourAPI 서비스 키** (공공데이터포털 "일반 인증키(Decoding)") — 이미 발급받은 키 재사용
- [ ] Apple Developer Program 가입 (§6) — **심사 대기 있으니 서버 작업과 동시에 미리 시작**
- [ ] ~~Google Play Console 가입~~ → iOS 출시 후로 미룸 (§7)

---

## 2. AWS 인프라 만들기

### 2-1. EC2 인스턴스 생성

1. AWS 콘솔 → EC2 → 인스턴스 시작
   - 리전: **ap-northeast-2 (서울)**
   - AMI: **Ubuntu 24.04 LTS**
   - 타입: **t3.medium** (2 vCPU / 4GB) — CI/CD가 서버에서 직접 이미지 빌드하므로 2GB는 부족 (비용 무시 결정, 2026-08-31)
   - 키 페어: 새로 생성 → `.pem` 파일 보관 (`chmod 400`)
   - 스토리지: **30GB gp3**
2. 보안 그룹 (인바운드):
   - `22` (SSH) — **내 IP만**
   - `80` (HTTP) — 0.0.0.0/0 (Let's Encrypt 발급 + HTTPS 리다이렉트용)
   - `443` (HTTPS) — 0.0.0.0/0
   - ⚠️ 8000/8001/5432/6379는 **열지 않는다** (전부 docker 내부 네트워크로만 통신)

### 2-2. 고정 IP (Elastic IP)

1. EC2 → 탄력적 IP → 할당 → 인스턴스에 연결
2. 이걸 안 하면 인스턴스 재시작 때마다 IP가 바뀌어서 DNS가 깨짐

### 2-3. DNS 연결

1. `yeseulkim.cloud`를 관리하는 DNS(구매처 콘솔 또는 Route 53) → A 레코드 생성:
   - `dokkaebi-api` (호스트) → Elastic IP
2. `dig dokkaebi-api.yeseulkim.cloud` 으로 전파 확인 (수 분~수 시간)

### 2-4. 서버 초기 세팅

```bash
ssh -i dokkaebi.pem ubuntu@<Elastic IP>

# Docker 설치
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker ubuntu   # 재로그인 필요

# 2GB 인스턴스 대비 스왑 (빌드 시 OOM 방지)
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

---

## 3. 코드 올리고 환경변수 채우기

**배포 기준 브랜치는 `main`** (2026-08-31 결정): 팀은 dev에서 작업 → dev 기준으로 실플레이 검증 → 통과하면 dev를 main에 머지 → main push가 자동 배포(§4.5)를 트리거.

compose가 형제 폴더 클론을 전제하므로 서버에서도 같은 구조로:

```bash
mkdir ~/dokkaebi && cd ~/dokkaebi
git clone -b main https://github.com/2026-genai-ar-tourism-data-rpg/dokkaebi-ai.git
git clone -b main https://github.com/2026-genai-ar-tourism-data-rpg/dokkaebi-server.git
git clone -b main https://github.com/2026-genai-ar-tourism-data-rpg/dokkaebi-infra.git
```

> 사설 레포면 GitHub → Settings → Developer settings → **Fine-grained PAT** (해당 레포 read-only) 발급해서 clone URL에 사용.

### 3-1. `dokkaebi-ai/.env` (프로덕션 값)

```bash
cd ~/dokkaebi/dokkaebi-ai && cp .env.example .env && nano .env
```

로컬 기본값에서 **반드시 바꿀 것**:

```ini
DOKKAEBI_ENV=prod
DOKKAEBI_LLM_PROVIDER=upstage          # mock → upstage
DOKKAEBI_LLM_API_KEY=<Upstage 키>
DOKKAEBI_TOURAPI_SERVICE_KEY=<TourAPI 키>
DOKKAEBI_CACHE_BACKEND=redis           # memory → redis (컨테이너 재시작에도 캐시 유지)
# DATABASE_URL / REDIS_URL 은 compose가 서비스명으로 주입하므로 그대로 둬도 됨
```

### 3-2. `dokkaebi-server/.env`

```bash
cd ~/dokkaebi/dokkaebi-server && cp .env.example .env && nano .env
```

```ini
PORT=8000
NODE_ENV=production
AUTH_SECRET=<openssl rand -hex 32 로 생성한 값>   # ⚠️ 기본값 금지
CORS_ORIGINS=*        # 모바일 앱만 붙으므로 일단 * 무방
DB_SYNC=true          # 첫 기동 때 스키마 생성용. 스키마 만들어진 뒤 false 권장
# DATABASE_URL / REDIS_URL / AI_BASE_URL 은 compose가 주입
```

### 3-3. Postgres 비밀번호 교체

[docker-compose.yml](docker-compose.yml)의 `dokkaebi/dokkaebi` 기본 계정은 프로덕션에서 교체.
compose의 `POSTGRES_PASSWORD`와 각 서비스의 `DATABASE_URL`을 같은 값으로 맞춘다 (§4의 prod 파일에서 한 번에).

---

## 4. 프로덕션 compose + Caddy (⚠️ 선행 작업)

현재 [docker-compose.yml](docker-compose.yml)은 **server 블록이 주석 처리**되어 있고 리버스 프록시가 없다.
→ ✅ [docker-compose.prod.yml](docker-compose.prod.yml) + [Caddyfile](Caddyfile) **실파일 작성 완료** (2026-08-31, `deploy-cicd/kys/v1`). 아래는 내용 참고용:

```yaml
# docker-compose.prod.yml — EC2 프로덕션 (Caddy TLS 포함)
services:
  postgres:
    image: postgres:16
    environment:
      POSTGRES_USER: dokkaebi
      POSTGRES_PASSWORD: ${PG_PASSWORD}       # infra/.env 에 정의
      POSTGRES_DB: dokkaebi
    volumes: [pgdata:/var/lib/postgresql/data]
    networks: [dokkaebi]
    restart: unless-stopped
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U dokkaebi"]
      interval: 5s
      timeout: 3s
      retries: 5

  redis:
    image: redis:7
    volumes: [redisdata:/data]
    networks: [dokkaebi]
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 5

  ai:
    build: ../dokkaebi-ai
    env_file: [../dokkaebi-ai/.env]
    environment:
      - DOKKAEBI_ENV=prod
      - DOKKAEBI_DATABASE_URL=postgresql://dokkaebi:${PG_PASSWORD}@postgres:5432/dokkaebi
      - DOKKAEBI_REDIS_URL=redis://redis:6379
    networks: [dokkaebi]
    restart: unless-stopped
    depends_on:
      postgres: { condition: service_healthy }
      redis: { condition: service_healthy }

  server:
    build: ../dokkaebi-server
    env_file: [../dokkaebi-server/.env]
    environment:
      - DATABASE_URL=postgresql://dokkaebi:${PG_PASSWORD}@postgres:5432/dokkaebi
      - REDIS_URL=redis://redis:6379
      - AI_BASE_URL=http://ai:8001
    networks: [dokkaebi]
    restart: unless-stopped
    depends_on:
      postgres: { condition: service_healthy }
      redis: { condition: service_healthy }
      ai: { condition: service_started }

  caddy:
    image: caddy:2
    ports: ["80:80", "443:443"]
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddydata:/data
    networks: [dokkaebi]
    restart: unless-stopped

networks:
  dokkaebi: { driver: bridge }
volumes:
  pgdata:
  redisdata:
  caddydata:
```

`Caddyfile` (같은 폴더):

```
dokkaebi-api.yeseulkim.cloud {
    reverse_proxy server:8000
}
```

`dokkaebi-infra/.env`:

```ini
PG_PASSWORD=<openssl rand -hex 16>
```

- 포트 매핑이 caddy 80/443뿐인 것에 주목 — ai/server/pg/redis는 외부 비노출.
- TLS 인증서는 Caddy가 자동 발급·갱신 (도메인 DNS가 EC2를 가리키고 80이 열려 있어야 함).
- [ ] 이 두 파일 + `.github/workflows/deploy.yml`을 `deploy-cicd/kys/v1` 브랜치로 dev에 PR → 검증 후 main 머지.

---

## 4.5. CI/CD — main 머지 = 자동 배포

세 레포 모두 `.github/workflows/deploy.yml` 작성 완료 (2026-08-31):

| 레포 | 트리거 | 하는 일 |
|---|---|---|
| dokkaebi-ai | main push | EC2 SSH → ai 레포 main 동기화 → `up -d --build ai` → 컨테이너 내부 `/v1/health` 확인 |
| dokkaebi-server | main push | EC2 SSH → server 레포 main 동기화 → `up -d --build server` → 공개 HTTPS `/v1/health` 확인 |
| dokkaebi-infra | main push | EC2 SSH → infra main 동기화 → `up -d` 전체 반영 + Caddyfile 리로드 |

세 워크플로우는 `concurrency: deploy-ec2`로 직렬화되어 EC2에서 동시에 빌드가 겹치지 않는다.

### 셋업 (1회)

- [x] GitHub Secrets 등록 — org 권한이 없어 **세 레포에 각각** 등록 (Settings → Secrets and variables → Actions):
  - `DEPLOY_HOST` = EC2 Elastic IP
  - `DEPLOY_SSH_KEY` = 배포 전용 ed25519 개인키 (`ssh-keygen -t ed25519 -f deploy_key -N ""` 로 새로 만들고, 공개키를 EC2 `~/.ssh/authorized_keys`에 추가. 기존 .pem 재사용보다 안전)
  - `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` = 보안그룹 규칙을 넣고 뺄 수 있는 IAM 키 (아래 "SG 동적 개방")
- [ ] EC2에서 GitHub clone용 인증(사설 레포면 fine-grained PAT 또는 deploy key) 설정 — 워크플로우의 `git fetch`가 동작해야 함

### SG 동적 개방 — 러너 IP를 배포 중에만 22포트에 허용 (2026-09-04, v2)

`dokkaebi-sg`의 22포트는 김예슬 IP만 열려 있는데 GitHub Actions 러너는 매번 다른 공인 IP에서 접속하므로
첫 자동 배포(ai #53)가 `dial tcp :22: i/o timeout`으로 실패했다. 22를 전체 개방하는 대신 워크플로우가:

1. `curl checkip.amazonaws.com`으로 러너 IP 확인 → `authorize-security-group-ingress`로 `<IP>/32`를 `gha-<run_id>` 설명으로 추가
   (이전 실행이 죽어 남은 `gha-*` 규칙이 있으면 먼저 회수)
2. `appleboy/ssh-action`으로 배포
3. `if: always()` 단계에서 해당 규칙 `revoke` — 실패해도 SG는 원상복구

세 워크플로우가 `concurrency: deploy-ec2`로 직렬화되므로 규칙 추가/회수가 서로 겹치지 않는다.

현재 `AWS_ACCESS_KEY_ID`에는 김예슬 `deploy` 프로파일 키가 들어가 있다(계정에 IAM 생성 권한이 없어 전용 유저를 못 만듦).
**콘솔(관리자)로 아래 최소권한 전용 유저를 만들면 그 키로 교체할 것**:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "ec2:DescribeSecurityGroupRules", "Resource": "*" },
    { "Effect": "Allow",
      "Action": ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress"],
      "Resource": "arn:aws:ec2:ap-northeast-2:894831047310:security-group/sg-04075e0ba91310e20" }
  ]
}
```

### 브랜치·DB 정책 (개발 단계)

- 팀 작업은 지금처럼 **dev**에서. dev 상태로 실플레이 검증이 되면 **dev → main 머지가 곧 배포**.
- 개발 단계 동안 서버 `.env`는 `DB_SYNC=true` 유지 + `NODE_ENV`는 production으로 두지 않는다
  (마이그레이션 파일이 없어서 스키마 변경 머지를 자동 반영하려면 sync가 필요.
  `NODE_ENV=production` + `DB_SYNC=true` 조합은 production-guard가 기동 거부함).
- 스토어 제출용 프리즈 시점에: `DB_SYNC=false` + `NODE_ENV=production` + 시크릿 재점검으로 전환.

---

## 5. 기동 및 검증

```bash
cd ~/dokkaebi/dokkaebi-infra
docker compose -f docker-compose.prod.yml up -d --build
docker compose -f docker-compose.prod.yml ps          # 전부 healthy/running 확인
docker compose -f docker-compose.prod.yml logs -f ai server   # 에러 없는지
```

체크:

- [ ] `curl https://dokkaebi-api.yeseulkim.cloud/health` (server 헬스 엔드포인트 — 경로는 server README 확인) → 200
- [ ] 인증서 확인: 브라우저로 `https://dokkaebi-api.yeseulkim.cloud` 접속 시 자물쇠
- [ ] 아이폰 실기기에서 프로덕션 서버로 E2E 1회:
  `flutter run --dart-define=SERVER_BASE_URL=https://dokkaebi-api.yeseulkim.cloud`
- [ ] 첫 기동 후 스키마 생성 확인되면 server `.env`의 `DB_SYNC=false`로 내리고 재기동

### 업데이트 배포 (반복 절차)

```bash
cd ~/dokkaebi/dokkaebi-ai && git pull        # (또는 server)
cd ~/dokkaebi/dokkaebi-infra
docker compose -f docker-compose.prod.yml up -d --build ai   # 바뀐 서비스만
```

### 개발 중 워크플로우 — AR은 로컬, 서버는 배포된 걸로

서버 스택을 EC2에 올려둔 뒤로는 **로컬 docker compose를 띄울 필요가 없다.**
AR은 폰 안에서 도는 클라이언트 기능이라 서버 위치와 무관 — 앱은 REST만 배포 서버로 보낸다.

```bash
# 맥에 아이폰 연결 후 (디버그 빌드 + 핫 리로드 그대로)
flutter run --dart-define=SERVER_BASE_URL=https://dokkaebi-api.yeseulkim.cloud
```

- LAN IP 맞추기·같은 Wi-Fi 확인 불필요, https라 ATS 예외도 불필요
- LLM은 배포 서버의 Upstage 실키 그대로 사용 (비용 무시하기로 함, 2026-08-31)
- 서버 코드를 같이 고치는 날만 로컬 compose + `http://<맥 LAN IP>:8000` 로 복귀
- 테스트 계정으로 플레이하고, 심사 제출 전 프로덕션 DB 테스트 데이터 1회 정리

### 운영 최소한

- [ ] DB 백업 크론: `docker exec <pg컨테이너> pg_dump -U dokkaebi dokkaebi | gzip > backup-$(date +%F).sql.gz` 를 cron으로 매일, 로컬로도 가끔 내려받기
- [ ] AWS 결제 알림 (Billing → Budgets, 예: 월 $30 초과 시 이메일)
- [ ] 디스크 확인 습관: `docker system prune -f` 로 옛 이미지 정리

---

## 6. iOS — App Store 등록 (메인 트랙)

앱 정보: 번들 ID `com.dokkaebi.dokkaebiApp`, 버전은 [pubspec.yaml](../dokkaebi-app/pubspec.yaml)의 `version: 1.0.0+1` 이 그대로 반영됨.

### 6-1. 계정 (먼저, 오래 걸림)

- [ ] https://developer.apple.com → Apple Developer Program 가입 ($99/년, 승인 1~2일)
  - 팀 계정이면 Organization(D-U-N-S 번호 필요, 수 주 소요) — **개인(Individual)으로 가입하는 게 빠름**

### 6-2. 앱 준비 (Xcode)

- [ ] Mac에서 `open ios/Runner.xcworkspace`
- [ ] Signing & Capabilities → Team 선택, "Automatically manage signing" 체크 (인증서·프로비저닝 자동 처리)
- [ ] `Info.plist` 권한 문구 확인 — **누락 시 심사 리젝 1순위**:
  - `NSLocationWhenInUseUsageDescription` (GPS 퀘스트 검증용 — 왜 필요한지 한글로)
  - 카메라(AR) 쓰게 되면 `NSCameraUsageDescription`
- [ ] 앱 아이콘 1024×1024 (알파 채널 없이) — `flutter_launcher_icons` 패키지로 일괄 생성 편함
- [ ] 앱 표시 이름(한글명) 확인: `CFBundleDisplayName`

### 6-3. App Store Connect 등록

- [ ] https://appstoreconnect.apple.com → 앱 → 신규 앱
  - 번들 ID `com.dokkaebi.dokkaebiApp` 선택 (없으면 developer.apple.com → Identifiers에서 먼저 등록)
- [ ] 필수 메타데이터:
  - 스크린샷: 6.7" (1290×2796) 필수 — 실기기 캡처를 규격에 맞게
  - 설명, 키워드, 지원 URL
  - **개인정보처리방침 URL (필수)** — 위치정보 수집을 명시해야 함. Notion 공개 페이지나 GitHub Pages로 간단히 만들어도 됨
  - 연령 등급 설문
- [ ] App Privacy 섹션: 위치 데이터 수집 → "앱 기능"목적으로 신고

### 6-4. 빌드 업로드 → 심사

```bash
cd dokkaebi-app
flutter build ipa --release --dart-define=SERVER_BASE_URL=https://dokkaebi-api.yeseulkim.cloud
```

- [ ] `build/ios/archive/Runner.xcarchive` 를 Xcode Organizer(또는 Transporter 앱)로 App Store Connect에 업로드
- [ ] TestFlight에서 팀원 내부 테스트 (업로드 후 처리 ~수십 분)
  - 내부 테스터(App Store Connect 팀원, 최대 100명)는 **심사 없이** 바로 아이폰에 설치 가능
  - → 스토어 심사 전에 팀 전원 아이폰에서 실사용해보는 경로가 이것. 심사 제출보다 먼저 돌릴 것
- [ ] 문제 없으면 해당 빌드 선택 → 심사 제출
  - 심사 기간: 통상 1~3일. **리뷰어용 테스트 계정**(로그인 있으면) 메모에 기재
  - GPS 기반 앱은 리뷰어가 종로에 없으므로 → 심사 메모에 데모 방법(테스트 모드/영상 링크) 안내 필수
- [ ] 리젝 시: Resolution Center 메시지 확인 → 수정 → 재제출 (흔한 사유: 권한 문구 부실, 개인정보 URL 없음, 데모 불가)

### 이후 업데이트

`pubspec.yaml` version 올리기 (`1.0.1+2`) → 다시 build ipa → 업로드 → 심사.

---

## 7. Android — Google Play 등록 (⏸ 보류 — iOS 출시 후 진행)

> 타깃을 아이폰으로 확정해서 이 섹션은 당장 안 함. 나중에 할 때를 위해 절차만 보존.
> 단, 비공개 테스트 14일 조건 때문에 Android도 하기로 결정되면 계정 가입만은 미리 해두는 게 좋음.

- [ ] https://play.google.com/console → 개발자 계정 ($25 1회, 본인 인증 수일)
  - ⚠️ 2024년 이후 개인 신규 계정은 **비공개 테스트(테스터 12명, 14일) 통과 후에야 정식 출시 가능** — 일정에 반영할 것
- [ ] 서명 키 생성 및 [android/](../dokkaebi-app/android/) 서명 설정:
  ```bash
  keytool -genkey -v -keystore ~/dokkaebi-upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
  ```
  `android/key.properties` 작성 + `build.gradle` signingConfig 연결 (Flutter 공식 문서 "Build and release an Android app" 절차 그대로). **jks 파일과 비밀번호는 잃어버리면 복구 불가 — 안전한 곳에 백업**
- [ ] 빌드:
  ```bash
  flutter build appbundle --release --dart-define=SERVER_BASE_URL=https://dokkaebi-api.yeseulkim.cloud
  ```
- [ ] Play Console → 앱 만들기 → `build/app/outputs/bundle/release/app-release.aab` 업로드
- [ ] 스토어 등록정보(스크린샷·설명), 데이터 보안 섹션(위치 수집 신고), 콘텐츠 등급 설문
- [ ] 비공개 테스트 트랙으로 시작 → 조건 충족 후 프로덕션 승격

---

## 8. 순서 요약 (내 할 일 타임라인)

1. **오늘 바로**: Apple Developer 가입 신청 (승인 대기가 김) / yeseulkim.cloud에 `dokkaebi-api` A 레코드 추가 준비
2. §2 AWS: EC2(t3.medium) + Elastic IP + DNS (`dokkaebi-api` A 레코드)
3. §4/§4.5 산출물(prod compose·Caddyfile·workflows) PR → dev 머지 → **dev 실플레이 검증 → dev를 main에 머지**
4. §3 서버에 main 클론 + `.env` 3개 채우기 (Upstage 키, TourAPI 키, AUTH_SECRET, PG 비번) + §4.5 Secrets 등록
5. §5 첫 기동 → HTTPS 헬스체크 → 아이폰 실기기 E2E
6. 이후 반영은 자동: 팀원 작업 dev 머지 → 검증 → **main 머지 = 배포** (§4.5). 수동 절차(§5)는 비상용
7. 앱 프리즈되면 §6 ipa 빌드 업로드 → **TestFlight로 팀 아이폰 배포** → 심사 제출
8. 출시 후: 멀티플레이 인프라(socket) 검토 + Android(§7) 여부 결정
