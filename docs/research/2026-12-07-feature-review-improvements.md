# lite-docker-registry 전체 기능 리뷰 — 개선 항목

- 작성일: 2026-12-07
- 대상: `lite-docker-registry-v2.0.0` 배포 직후의 `main` (`110664e`)
- 성격: 조사 문서. 1–6절은 조사 당시 기록이고(코드·다른 문서는 고치지 않음, 항목은 모두 제안), 후속 판정과 반영 내역은 7절에 있다.
- 용어: GC(가비지 컬렉션, 쓰이지 않는 블롭·매니페스트 정리) · PAT(Personal Access Token, 개인 접근 토큰) · CI(지속 통합, 여기서는 로컬 `bin/ci`) · ADR(아키텍처 결정 기록) · OCI(Open Container Initiative, 컨테이너 이미지·레지스트리 표준)

## 1. 결론 요약

가장 먼저 할 일은 **SEC-01(매니페스트 안의 다이제스트를 검증하지 않아 저장소 밖 파일이 지워지는 결함)** 수정이다.  
push 권한이 있는 사용자는 누구나 `sha256:../../production.sqlite3` 같은 값을 레이어 다이제스트로 넣은 매니페스트를 올렸다가 지울 수 있고, 그러면 그 값으로 만들어진 블롭 행이 마지막으로 갱신된 지 1시간이 지난 뒤 GC(30분 주기)가 운영 데이터베이스 파일을 지운다.  
로그인 허용 도메인(`REGISTRY_ALLOWED_EMAIL_DOMAINS`)을 비워 두면 Google 계정이 있는 누구나 토큰을 만들어 새 저장소에 처음 push할 수 있으므로 공격 조건이 낮다.

그다음은 다음 다섯 가지다.

- **INT-09**: 업로드 완료 요청이 처리되는 동안 같은 세션에 청크가 추가되면, 다이제스트와 내용이 다른 블롭이 그 다이제스트 이름으로 저장된다. 블롭은 저장소 전체가 공유하므로, 이후 같은 레이어를 쓰는 다른 이미지도 잘못된 내용을 가리키게 된다. 저장 계층에서 실제 동시 실행으로 확인했다.
- **INT-01**: 보존 정책(`RETENTION_ENABLED=true`, 기본값은 꺼짐)을 켜면, 방금 push한 태그라도 가리키는 매니페스트가 삭제 조건에 들면 다음 실행(매일 03시) 때 지워진다. 삭제 조건은 마지막 pull이 기준 기간(기본 90일)보다 오래됐거나 없고, 누적 pull 횟수가 기준(기본 5회) 미만인 것이다. 새 이미지는 push 뒤 한 번도 pull하지 않으면 해당한다. `latest`(기본 설정일 때)와 태그 보호 정책에 걸린 태그는 제외된다. 기존 문서에 적힌 기준이어서 바꿀지는 소유자 결정이 필요하다. 결정 전에는 이 설정을 켜지 않는다.
- **INT-05**: 태그가 없는 매니페스트는 다음 GC 실행(30분 주기) 때 유예 없이 지워지고, 본문은 서버에 남지 않는다. 다이제스트로만 push한 매니페스트와, 태그가 새 이미지로 옮겨 간 뒤의 이전 매니페스트가 해당한다. 문서에 적힌 정리 동작이어서 유지 정책은 소유자 결정이 필요하다. 결정 전에는 다이제스트로만 push하지 않고, 다이제스트로 고정해 쓰는 이미지에는 옮기지 않는 태그를 하나 붙여 둔다. 이 회피는 보존 정책을 켜지 않았을 때만 통한다(INT-01).
- **INT-06**: 레지스트리 API에서 태그 이름으로 매니페스트를 DELETE하면, 그 태그만이 아니라 이미지와 같은 이미지를 가리키는 다른 태그까지 지워진다. 기존 시험 계획에 적힌 동작이어서 바꿀지는 소유자 결정이 필요하다. 결정 전에는 태그 하나만 지울 때 웹 UI의 태그 삭제를 쓴다.
- **OPS-01**: 운영 이미지의 Thruster가 기본값으로, 자신이 직접 받는 요청·응답을 30초에서 끊는다(Thruster 단독 실측). Compose 경로는 Caddy가 요청 본문을 그대로 흘려보내므로 30초 넘게 걸리는 레이어 전송이 실패할 것으로 판단한다. 배포 경로 전체의 실측은 하지 않았다.

그 밖에 `bin/ci`가 시험을 돌리지 않는 문제(QA-01)는 심각도는 중간이지만, 이후 모든 코드 수정의 완료 판정이 여기에 기대므로 순서상 앞에 둔다.

항목은 모두 35개다(CRITICAL 6 · HIGH 16 · MEDIUM 10 · LOW 3. 추정 심각도인 INT-07·OPS-02·OPS-03을 포함한 수다).  
이 가운데 25개는 코드·설정·실측으로 확인했고, 3개는 추가 확인이 필요한 의심, 4개는 동작과 영향은 확인했지만 기존 문서에 적힌 동작이어서 바꿀지에 소유자 결정이 필요한 항목, 3개는 기존 문서에 이미 계획·기록된 항목을 순서에 맞춰 다시 적은 것이다(그 가운데 OPS-05에는 백업 절차의 보완점을 덧붙였다).

## 2. 리뷰 범위와 방법

### 2.1 읽은 영역

- 코드 전체: `app/controllers`(V2 API 6개, 웹 UI·인증 7개), `app/models`, `app/services`, `app/jobs`, `app/errors`, `app/views`, `lib/tasks/registry.rake`
- 설정·배포: `config/`(routes·환경·초기화·`recurring.yml`·`database.yml`·`puma.rb`·`deploy.yml`·`ci.rb`), `db/schema.rb`와 마이그레이션, `Dockerfile`, `docker-compose.yml`, `Caddyfile`, `install.sh`, `.env.example`, `bin/`
- 문서: `README.md`, `docs/INSTALL.md`, `docs/PRE_SERVER_REGISTRATION_TODO.md`(전체 1,178줄), `docs/decisions/`(ADR 0000–0003), `docs/standards/`, `docs/qa-audit/`(`TEST_PLAN.md` 포함), `docs/superpowers/specs`·`plans`(해당 부분)
- 시험: `test/` 구성과 주요 시험 파일, `e2e/`

### 2.2 실행한 명령과 결과

| 명령 | 결과 |
|---|---|
| `bin/rails test` | `725 runs, 2160 assertions, 0 failures, 0 errors, 3 skips` (종료 코드 0) |
| `bin/rubocop` | `174 files inspected, no offenses detected` (종료 코드 0) |
| `bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error` | `Security Warnings: 0`, `Ignored Warnings: 1` (종료 코드 0) |
| `bin/bundler-audit` | `No vulnerabilities found` (종료 코드 0) |
| `bin/importmap audit` | `No vulnerable packages found` (종료 코드 0) |
| 재현 시험(저장소 밖 임시 파일 19개를 `bin/rails test <파일>`로 실행) | `52 runs, 71 assertions, 0 failures, 0 errors, 0 skips` — 관측값은 5절 각 항목에 적음 |
| Thruster 0.1.17 실측(임시 포트, 가짜 상류 서버, 환경 변수 기본값) | 60 KiB/s 업로드가 `30.002s`에 `curl: (52) Empty reply from server`로 끊김 · 2 MiB/s 다운로드가 `32.5s`에 `curl: (18) end of response with 32275403 bytes missing`로 끊김 |
| `bin/rails runner -e test '…connection_pool.size…'` | `pool_size=5`, Puma 스레드 기본값 16 |
| `bin/rails runner -e test '…increment!/decrement!…'` | 참조 수 증감은 블롭의 `updated_at`을 바꾸지 않음(`bumped updated_at=false`) |
| `bin/rails runner -e test '…GET /v2/…'` | 익명 pull이 켜져 있으면 `200`(인증 요구 없음), 꺼져 있으면 `401`과 `WWW-Authenticate: Basic realm="Registry"` |
| `bin/rails runner '…Regexp.timeout…'`(시험·운영 환경 설정) · `bin/rails runner -e test '…tag_protected?…'` | `Regexp.timeout`은 두 환경 모두 `1.0` · 역참조가 든 사용자 정규식(`^(\w+)*\1$`)의 대조가 1.0초 뒤 `Regexp::TimeoutError`로 끝남 |

재현 시험과 실측용 파일은 저장소 밖 임시 폴더에 만들었고, 저장소에는 이 문서만 추가했다.  
재현 시험의 관측값은 시험 환경 기준이다. 시험 환경에서 예외가 그대로 올라온 경우는 운영에서 500 응답이 된다.

### 2.3 실행하지 못한 것

- Playwright E2E(`npx playwright test`): 브라우저와 개발 서버 기동이 필요해 실행하지 않았다.
- `test/integration/docker_cli_test.sh`와 실제 Docker 클라이언트 push·pull, Kamal·Compose 배포: 실행하지 않았다. 그래서 OPS-02·OPS-03은 의심으로 분류했다.
- 동시성 경합(INT-07)은 실제 동시 요청으로 재현하지 않았다. 블롭 삭제와 push, 유예 갱신과 GC, 웹 태그 삭제와 push, V2 매니페스트 삭제와 태그 추가의 교차는 순서를 끼워 넣은 시험으로 결과를 확인했다. 고아 매니페스트 정리·보존 잡과 push의 교차는 코드 읽기로만 판단했다. 저장소 생성 경합(INT-08)은 모델 수준에서만, 업로드 완료 경합(INT-09)은 저장 계층에서만 실제 동시 실행으로 확인했고, 둘 다 요청 수준은 순서를 끼워 넣어 확인했다.

### 2.4 항목에서 뺀 것

설계로 확정된 것:

- 저장소 이름은 두 구간(`org/app`)까지만 지원: 운영자 확정 설계(`docs/qa-audit/TEST_PLAN.md:90`).
- 다중 아키텍처 매니페스트 거부(415): 설계에서 보류 확정(`docs/superpowers/specs/2026-04-23-registry-auth-tech-design.md:28`). 다만 최신 Docker 기본 동작과의 충돌 가능성은 OPS-03으로 따로 적었다.
- 태그 보호 정책은 저장소 자체의 삭제를 막지 않음: 설계가 범위 밖으로 명시(`docs/superpowers/specs/2026-04-22-tag-immutability-design.md:25`).

기존 점검표에 결정 항목으로 이미 올라 있어 새 항목으로 다시 적지 않은 것(셋 다 아직 미결정이다. 지금 동작이 출시 정책으로 승인된 것은 아니다):

- 단일 노드 구성: D2(`docs/PRE_SERVER_REGISTRATION_TODO.md:55`).
- 익명 pull 기본값 `true`: D3(`docs/PRE_SERVER_REGISTRATION_TODO.md:58`).
- `:read` 권한이 항상 허용: D7(`docs/PRE_SERVER_REGISTRATION_TODO.md:67`). 블롭 조회가 경로의 저장소로 한정되지 않는 점은 이 결정에 달려 있어 SEC-02에 기록만 했다.

기존 점검표의 나머지 미완료 항목:

- `docs/PRE_SERVER_REGISTRATION_TODO.md`의 미완료 항목 전체를 이 문서에 옮겨 적지는 않았다. 이번 리뷰에서 코드로 다시 확인했거나 이 문서의 순서·선행에 얽히는 것만 `[기존]`으로 적었다(OPS-05, SEC-03, SEC-05, 그리고 INT-01·INT-04·OPS-04·PERF-01의 일부). 나머지는 점검표가 원본이고, 점검표 자체의 현행화는 DOC-04에서 다룬다.

확인했지만 항목으로 올리지 않고 기록만 한 것(MEDIUM 이하):

- 매니페스트가 선언한 config·레이어 크기를 저장된 블롭의 크기와 대조하지 않는다(`app/services/manifest_processor.rb:10-16`). 크기를 틀리게 적은 매니페스트의 PUT이 `201`이었고, 조회하면 틀린 크기가 그대로 나온다. 블롭 행이 이미 있는 보통의 경우에는 영향이 그 매니페스트를 올린 이미지에 한정된다. 블롭 행의 크기는 업로드 때 저장된 파일에서 재고(`app/controllers/v2/blob_uploads_controller.rb:54`, `:129`), 저장소 용량도 그 값으로 계산하기 때문이다(`app/services/manifest_processor.rb:151-154`). 재현에서도 매니페스트 PUT 뒤 `blobs.size`와 `total_size`는 실제 크기(300) 그대로였다. 블롭 행이 없는 상태에서는 다르다. push가 매니페스트에 선언된 크기로 행을 새로 만들므로(`app/services/manifest_processor.rb:111-114`. INT-07의 교차에서 생기는 상태다), 틀린 크기가 그 블롭을 참조하는 다른 이미지의 용량 표시에도 들어간다. 실제 클라이언트가 이런 이미지의 pull에서 실패하는지는 확인하지 않았다. 고친다면 VAL-01의 본문 검증에 함께 넣는다.

## 3. 개선 항목 표

- 순서는 선후관계를 반영한 실행 순서다. 심각도와 순서는 다를 수 있다(이유는 4절).
- 심각도는 문제가 일어났을 때의 영향으로 매긴다. "기본값이 꺼져 있다", "문서에 적힌 동작이다" 같은 발생 조건은 항목에 따로 적는다. 적용 기준은 다음과 같다.
  - CRITICAL: 서버가 저장을 끝냈다고 응답한 데이터(이미지·태그·DB)가 없어지거나 손상된다. 또는 저장소 밖 파일에 손이 닿는 보안 문제다.
  - HIGH: 문서에 적힌 정상 사용 경로의 요청이 실패한다. 보호·제한 기능이 문서나 화면과 다르게 동작하거나 우회된다. 인증 정보가 노출될 수 있는 설정·안내도 여기에 둔다. 운영 장애로 이어질 수 있는 설정 누락과 복구·감시 수단의 부재도 여기에 둔다. 진행 중인 push의 데이터가 지워져 그 push가 실패하는 경우는, 실패가 클라이언트에 드러나고 원본이 클라이언트에 있으므로 HIGH다.
  - MEDIUM: 비정상 입력에서만 나는 오류, 운영 절차를 잘못 이끄는 문서 불일치, 요청 처리와 저장 데이터에는 영향이 없고 화면의 참고 값만 틀리는 오류, 부하에서 문제가 되는 성능, 유지보수성.
  - LOW: 선택적 개선. 지금 문제를 일으키지 않는 효율 개선과, 절차에 영향이 없는 세부 서술 불일치.
  - 여러 건을 묶은 항목은 그 안에서 가장 높은 것의 심각도를 쓴다. `(추정)`은 `[의심]` 항목에 붙으며, 사실로 확인됐을 때의 심각도다.
- 항목 앞 표시: `[확인]` 코드·설정·실측으로 확인 · `[의심]` 추가 확인 필요 · `[결정]` 동작과 영향은 확인했지만 기존 문서에 적힌 동작이어서, 바꿀지에 소유자 결정이 필요 · `[기존]` 기존 문서에 이미 계획·기록됨(괄호 안은 `docs/PRE_SERVER_REGISTRATION_TODO.md`의 항목 번호).

| 순서 | ID | 항목 | 심각도(CRITICAL/HIGH/MEDIUM/LOW) | 근거(path:line) | 권장 방안 | 선행 |
|---|---|---|---|---|---|---|
| 1 | SEC-01 | `[확인]` 매니페스트 안의 config·레이어 다이제스트를 검증하지 않아 경로 탈출 발생. GC가 저장소 밖 파일을 삭제하고, 파일 존재 여부와 JSON 일부가 노출됨 | CRITICAL | `app/services/manifest_processor.rb:10-16`, `:74-86`, `:88-92`, `:111-114` · `app/services/blob_store.rb:39-47` · `app/jobs/cleanup_orphaned_blobs_job.rb:35` | 매니페스트 검증에서 다이제스트 형식을 강제하고 `BlobStore#path_for`에서도 거부. 이미 저장된 비정상 다이제스트(블롭 행·매니페스트)를 조사해 정리 | 없음(운영 DB 정리만 OPS-05의 백업 뒤) |
| 2 | INT-09 | `[확인]` 업로드 완료의 다이제스트 검증과 저장이 같은 내용을 보지 않음. 완료 요청이 처리되는 동안 같은 세션에 청크가 추가되면, 다이제스트와 내용이 다른 블롭이 그 이름으로 저장되고 다시 올려도 고쳐지지 않음. 복사가 끝나기 전에 다른 세션이 같은 다이제스트를 먼저 게시해도 그 블롭을 덮어씀 | CRITICAL | `app/services/blob_store.rb:15-33`, `:61-69`, `:79-84` · `app/controllers/v2/blob_uploads_controller.rb:29-34`, `:42-63` · `app/controllers/v2/blobs_controller.rb:33-36` | 검증한 바로 그 내용이 저장되게 함(임시 사본으로 복사하면서 계산한 다이제스트를 대조한 뒤 최종 이름을 붙이거나, 세션 단위 잠금으로 진행 중인 청크 수신이 끝난 뒤 검증·저장. 업로드 파일의 이름만 바꾸는 방식은 불충분). 게시는 이미 있는 블롭을 덮어쓰지 않게 함. 저장된 블롭의 다이제스트를 한 번 전수 검사 | 없음(어긋난 블롭의 정리만 OPS-05의 백업 뒤) |
| 3 | INT-01 | `[결정][일부 기존 M4]` 보존 정책이 방금 push한 태그를 삭제. 태그가 가리키는 매니페스트의 pull 이력(마지막 pull 시각·누적 횟수)만 보기 때문. 한 번도 pull하지 않은 새 매니페스트의 태그와, pull 이력이 오래되고 횟수가 기준 미만인 기존 매니페스트에 새로 붙이거나 다시 push한 태그가 해당(`latest`(기본 설정)와 보호 정책에 걸린 태그는 제외). 조건: `RETENTION_ENABLED=true`(기본값은 꺼짐) | CRITICAL | `app/jobs/enforce_retention_policy_job.rb:13-23` · `app/services/manifest_processor.rb:39`, `:121-148` · `test/jobs/enforce_retention_policy_job_test.rb:5-14` · `docs/superpowers/specs/2026-04-13-self-hosted-registry-design.md:835`, `:861` · `docs/qa-audit/TEST_PLAN.md:572` · `docs/PRE_SERVER_REGISTRATION_TODO.md:979-988` | 기준을 바꿀지 결정(기존 문서에 적힌 기준임). 결정 전에는 설정을 켜지 않음. 권장안: 삭제 기준에 태그 자신의 마지막 push 시각을 더함(보존 기간보다 오래된 태그만 대상, 같은 다이제스트 재전송도 push 시각에 반영). 유지하면 README·설정 설명에 영향을 명시 | 없음(소유자 결정이 먼저. 기존 M4의 결정과 함께 하며, M4의 선행인 기존 결정 D3를 0단계에서 먼저 정함. M4의 다른 선행 H4는 이미 고쳐짐) |
| 4 | INT-05 | `[결정]` 태그가 없는 매니페스트를 다음 GC 실행(30분 주기) 때 유예 없이 삭제. 다이제스트로만 push한 매니페스트와, 태그가 다른 매니페스트로 옮겨 간 이전 매니페스트가 해당. 지워진 본문은 서버에 남지 않음. 문서에 적힌 의도된 동작임 | CRITICAL | `app/jobs/cleanup_orphaned_blobs_job.rb:40-45` · `app/models/manifest.rb:10` · `app/services/manifest_processor.rb:27`, `:55` · `README.md:452`, `:479` · `test/jobs/cleanup_orphaned_blobs_job_test.rb:141` · `docs/qa-audit/TEST_PLAN.md:554` | 태그 없는 매니페스트의 유지 정책(유예 시간 등)을 결정하고 시험으로 고정. 결정 전에는 다이제스트로만 push하지 않고, 다이제스트로 고정해 쓰는 이미지에 옮기지 않는 태그를 붙여 둠(보존 정책을 켜지 않았을 때만 통함, INT-01). 바꾸면 호환성 변경 여부를 판정해(4.4절) 해당하면 ADR-0003의 세 조건을 완료 조건에 넣고, 유지하면 README에 영향을 명시 | 없음(소유자 결정이 먼저) |
| 5 | INT-06 | `[결정]` 태그 참조로 매니페스트를 DELETE하면 매니페스트와 그 매니페스트의 다른 태그까지 모두 삭제. OCI 규격은 태그만 지우는 것으로 정의하고, 기존 시험 계획은 지금 동작을 기대값으로 적음 | CRITICAL | `app/controllers/v2/manifests_controller.rb:59-90`, `:132-139` · `docs/qa-audit/TEST_PLAN.md:93-100` · `docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:22-24` | 규격을 따를지(태그만 삭제) 지금 계약을 유지할지 결정. 결정 전에는 태그 하나만 지울 때 웹 UI의 태그 삭제를 씀. 바꾸면 ADR-0003에 따라 마이그레이션 경로·릴리스 노트·새 ADR을 완료 조건에 넣고, 유지하면 README·Help에 동작을 명시 | 없음(소유자 결정이 먼저) |
| 6 | QA-01 | `[확인]` `bin/ci`에 시험 단계가 없음. ADR-0001과 `TOOLS.md`는 시험을 돌린다고 적음 | MEDIUM | `config/ci.rb:3-12` · `docs/decisions/ADR-0001-quality-gates-owned-by-precommit.md:39-41` · `docs/standards/TOOLS.md:65` | `config/ci.rb`에 `bin/rails test`(와 `TOOLS.md`가 적은 시드 검증) 단계 추가 | 없음 |
| 7 | OPS-05 | `[기존 B18·H3·H8]` 외부 백업, 디스크 감시, 오류 수집이 미구현. 기존 백업 절차에는 DB 백업과 블롭 복사 사이에 일어나는 삭제와, INT-09를 고치기 전의 블롭 덮어쓰기를 다루는 조건이 없음 | HIGH | `docs/PRE_SERVER_REGISTRATION_TODO.md:439-461`, `:500-516`, `:598-624` · `docs/INSTALL.md:95-108` · `app/jobs/cleanup_orphaned_blobs_job.rb:28-37` · `app/services/blob_store.rb:17`, `:29` · `app/controllers/v2/manifests_controller.rb:144-157` | 기존 계획(DB는 온라인 백업, 블롭 폴더는 복사)을 유지하되 블롭 복사에 일관성 조건을 보완. DB 백업을 시작할 때부터 블롭 복사가 끝날 때까지 업로드·삭제·GC를 모두 멈추는 방식은 언제든 가능하고, 업로드를 멈추지 않는 블롭 복사는 INT-09의 코드 수정 뒤에만 씀(그때도 GC·삭제는 중지). 볼륨 전체의 같은 시점 스냅샷도 가능. DB 파일을 그대로 복사하는 방식은 쓰지 않음. 복구 연습에 블롭 존재·다이제스트 대조를 넣음. 다른 항목과 병행해 일찍 시작하고, 실제 서버 등록 전 게이트로 둠 | 없음(업로드를 멈추지 않는 블롭 복사만 INT-09의 코드 수정 뒤. 기존 계획이 적은 선행 B4·H1·D4는 유지) |
| 8 | OPS-01 | `[확인]` Thruster 기본 `HTTP_READ_TIMEOUT`·`HTTP_WRITE_TIMEOUT` 30초: Thruster가 직접 받는 요청·응답이 30초를 넘으면 끊음(단독 실측). 요청 본문을 버퍼링 없이 넘기는 Compose 경로에서는 30초 넘는 블롭 업로드·다운로드가 끊길 것으로 판단(전체 경로는 미실측). 저장소 어디에도 이 값을 바꾸는 설정이 없음 | HIGH | `Dockerfile:77` · `Caddyfile:17-21` · `docker-compose.yml:21-24` · `config/deploy.yml:40-56` · `docs/PRE_SERVER_REGISTRATION_TODO.md:658-670` | 두 값을 대용량 레이어 전송 시간에 맞게 설정(예: `Dockerfile`의 `ENV`). 30초 넘는 push·pull 실측을 게이트로 둠 | 없음(값은 기존 결정 항목 D5와 함께 정함) |
| 9 | OPS-02 | `[의심]` Kamal 경로의 kamal-proxy 기본값(요청 버퍼링 켜짐·본문 상한 1GB, 응답 제한 30초)이 대용량 push를 막을 가능성 | HIGH(추정) | `config/deploy.yml:23-25` · `docs/PRE_SERVER_REGISTRATION_TODO.md:258-279`, `:664-665` | Kamal 경로에서 1GB 초과·30초 초과 push를 실측하고, 막히면 `proxy.buffering`·`proxy.response_timeout`을 설정 | OPS-01 |
| 10 | OPS-03 | `[의심]` 최신 Docker 기본 빌드가 증명(provenance) 첨부 때문에 이미지 인덱스를 push하면 415로 거부될 가능성. 안내 문구에는 해결 옵션이 없음 | HIGH(추정) | `app/controllers/v2/manifests_controller.rb:6-9`, `:35-40` · `app/views/help/show.html.erb:142-158` · `README.md:281` | 최신 Docker 기본 설정으로 push 실측. 거부되면 오류 문구·Help·README에 해결 옵션 안내 추가 | OPS-01 |
| 11 | INT-02 | `[확인]` 같은 레이어 다이제스트가 두 번 든 매니페스트를 push하면 유일 색인 위반으로 500 | HIGH | `db/schema.rb:54` · `db/migrate/20260413030323_create_registry_tables.rb:53` · `app/services/manifest_processor.rb:110-118` · `README.md:439` · `docs/qa-audit/TEST_PLAN.md:637` | `(manifest_id, blob_id)` 유일 색인 제거(위치 유일 색인은 유지). 이 유일 조건을 적은 README와 시험 계획의 기대값도 함께 고침 | QA-01, SEC-01 |
| 12 | INT-03 | `[확인]` 이미 저장된 블롭을 다시 올리면 업로드 완료가 422(HTML 오류 화면)로 실패하고, 블롭의 GC 유예 시각도 갱신되지 않음. 기존 시험 계획의 기대값은 201 | HIGH | `app/controllers/v2/blob_uploads_controller.rb:51-58`, `:126-131` · `app/models/blob.rb:5` · `app/services/blob_store.rb:15-17` · `test/integration/blob_reference_touch_test.rb:72-77` · `docs/qa-audit/TEST_PLAN.md:148` | 업로드 완료를 멱등하게 처리(이미 있으면 201)하고, 그때 기존 블롭 행의 `updated_at`을 갱신 | QA-01 |
| 13 | INT-08 | `[확인]` 아직 없는 저장소 이름으로 쓰기 요청이 겹치면, 저장소 생성에서 진 쪽이 422(HTML 오류 화면)로 실패. 코드와 기존 시험은 진 쪽이 유일 색인 충돌을 받는다고 가정하지만 실제로는 검증 실패가 남 | HIGH | `app/controllers/v2/blob_uploads_controller.rb:78-93` · `app/controllers/v2/manifests_controller.rb:106-115` · `app/models/repository.rb:16` · `test/controllers/v2/blob_uploads_controller_test.rb:278-298` | 검증 실패로 진 경우에도 기존 저장소를 다시 조회하고 쓰기 권한을 다시 검사. 실제 동시 생성 시험 추가(INT-03과 원인이 같아 함께 고침) | QA-01 |
| 14 | INT-04 | `[확인][일부 기존 H5]` 1시간 고정 기준이 진행 중인 push의 데이터를 지움: (가) 업로드 세션 정리가 시작 시각만 보아, 시작 후 1시간이 지나면 진행 중인 업로드까지 지움 (나) 미참조 블롭의 GC 유예가 1시간이라, 레이어를 올린 뒤 매니페스트 PUT까지 1시간이 넘으면 그 레이어를 지움. 만료된 세션의 `blob_uploads` 행은 남음 | HIGH | `app/services/blob_store.rb:55-59`, `:90-108` · `app/controllers/v2/blob_uploads_controller.rb:29-35` · `app/jobs/cleanup_orphaned_blobs_job.rb:6-13`, `:18`, `:28-37` · `docs/PRE_SERVER_REGISTRATION_TODO.md:539-557` · `docs/qa-audit/TEST_PLAN.md:554` | (가) 정리 기준을 마지막 활동 시각으로 바꾸고 삭제 직전에 다시 확인. 보호되는 것은 마지막 활동 뒤 (기준 시간 − 요청 하나의 전송 시간 상한) 안에 시작한 요청뿐이므로 그 여유를 두고 기준 시간을 정함. 전송 시간 상한은 앞단 프록시의 버퍼링·대기까지 넣어 배포 경로별로 확인. 그보다 늦게 시작한 요청은 정리 전에 도착하면 정상 처리, 정리 뒤에 도착하면 404(500이 되지 않게). 행과 폴더를 함께 정리 (나) 블롭 유예 시간을 허용할 최대 push 시간에 맞춰 정함 | QA-01, OPS-01, OPS-02 |
| 15 | SEC-02 | `[확인]` 삭제 권한이 있는 아무 저장소 경로로, 다른 사용자가 올리는 중인 미참조 블롭을 삭제할 수 있음 | HIGH | `app/controllers/v2/blobs_controller.rb:30-40`, `:51-54` | 블롭 직접 삭제에 GC와 같은 유예 시간 조건을 적용(완화책이며, 유예 시간 값은 INT-04에서 정한 값을 씀) | QA-01, INT-03, INT-04 |
| 16 | INT-11 | `[확인]` 삭제·정리 경로 세 곳이 두 쓰기를 트랜잭션 없이 차례로 함. 고아 매니페스트 정리는 레이어 참조 수를 줄인 뒤 매니페스트를 지우고, 웹 UI의 태그 삭제와 보존 잡은 삭제 이력을 적은 뒤 태그를 지움. 중간에 실패하면 앞의 쓰기만 남고, 다시 하면 한 번 더 쌓임(실패를 끼워 넣은 시험에서 참조 수 `1` → `0` → `-1`, 삭제 이력 2건). 블롭 삭제는 실제 참조 검사가 막아 참조 수와 이력의 어긋남에 그침 | MEDIUM | `app/jobs/cleanup_orphaned_blobs_job.rb:24-33`, `:40-45` · `app/controllers/tags_controller.rb:14-23` · `app/jobs/enforce_retention_policy_job.rb:25-33` · `app/controllers/v2/manifests_controller.rb:64-87` · `app/controllers/repositories_controller.rb:40-49` · `app/models/blob.rb:12-14` · `app/models/manifest.rb:3` · `db/schema.rb:152` · `README.md:46` | 세 경로 각각 두 쓰기를 한 트랜잭션으로 묶음(같은 일을 하는 V2 매니페스트 삭제와 같은 방식). 중간 실패 뒤 다시 실행해도 참조 수가 실제 `Layer` 행 수와 같고, 태그가 남았으면 삭제 이력도 남지 않는다는 시험으로 고정. INT-07의 동시 재현 결과를 기다리지 않음 | QA-01, INT-01, INT-05 |
| 17 | INT-07 | `[의심]` GC·삭제·보존 잡 경합: push의 존재 검사와 블롭 삭제(GC·직접 삭제)가 교차하면 201로 저장된 이미지의 레이어 파일이 없어짐(순서를 끼워 넣은 시험에서 확인, 실제 동시 발생은 미확인). GC가 블롭을 고른 뒤에 조회(HEAD·GET)가 유예를 갱신해도 삭제가 이어짐(같은 방식의 시험에서 확인). 고아 매니페스트 정리에 잠금이 없고(트랜잭션이 없어 중간 실패 때 참조 수가 어긋나는 확인된 결함은 INT-11로 분리), 보존 잡과 웹 UI의 태그 삭제가 같은 태그의 push와 경합 가능(웹 삭제는 같은 방식의 시험에서 확인). V2 매니페스트 삭제의 보호 검사 뒤에 같은 매니페스트에 태그가 붙으면 삭제가 500으로 실패(같은 방식의 시험에서 확인. 태그와 이미지는 남음) | CRITICAL(추정) | `app/jobs/cleanup_orphaned_blobs_job.rb:28-37`, `:40-45` · `app/controllers/v2/blobs_controller.rb:15`, `:31-39` · `app/jobs/enforce_retention_policy_job.rb:17-34` · `app/controllers/tags_controller.rb:11-23` · `app/controllers/v2/manifests_controller.rb:60-87` · `app/services/manifest_processor.rb:10-16`, `:33`, `:111-114` · `app/models/manifest.rb:3` · `db/schema.rb:152` | 실제 동시 요청으로 재현한 뒤, 존재 검사·참조 검사와 정리·삭제를 잠금·트랜잭션 안에서 다시 확인. 유예 갱신과 삭제도 겹치지 않게 함. V2 매니페스트 삭제는 잠금 안에서 태그와 보호 여부를 다시 확인 | INT-01, INT-04, INT-05, SEC-02, INT-11(동시 재현 확인은 선행 없이 먼저 시작) |
| 18 | TAG-01 | `[확인]` 태그 보호 정책을 켜면 보호 대상 이름의 새 태그를 만들 수 없음(최초 push가 409). 문서는 덮어쓰기·삭제만 막는다고 적고, 기존 시험 주석은 생성 거부를 의도된 동작으로 적음 | HIGH | `app/services/manifest_processor.rb:34-37` · `app/models/repository.rb:86-95` · `docs/superpowers/specs/2026-04-22-tag-immutability-design.md:89-99` · `README.md:399-401` · `app/views/repositories/show.html.erb:88` · `test/integration/v2_tag_protection_atomicity_test.rb:22-27` | 요구 동작을 확정. 문서대로(덮어쓰기·삭제만 거부)라면 기존 태그가 없을 때는 통과시키고, 최초 생성·덮어쓰기·같은 다이제스트 재전송을 시험으로 고정 | QA-01 |
| 19 | SEC-04 | `[확인]` V2 쓰기 요청 제한이 검증 전의 `Authorization` 헤더 원문을 키로 씀. 헤더 값을 매번 바꾸면 인증되지 않은 요청이 제한을 받지 않고, 유효한 토큰을 가진 사용자도 이메일의 대소문자 표기만 바꿔 한도를 새로 받음 | HIGH | `config/initializers/rack_attack.rb:16-24` · `app/controllers/v2/base_controller.rb:50-60` · `app/services/auth/pat_authenticator.rb:17` · `test/integration/rack_attack_v2_throttle_test.rb:53-80` · `docs/PRE_SERVER_REGISTRATION_TODO.md:740-752` | 같은 토큰의 요청은 헤더 표기와 무관하게 한 한도로 묶이게 하고, 인증에 실패한 요청은 클라이언트 주소 기준으로 제한. 두 경우의 회귀 시험 추가 | QA-01 |
| 20 | SEC-05 | `[기존 H6·H18]` 익명 pull이 켜진 기본 설정에서, 인증도 횟수 제한도 없는 매니페스트 GET이 요청마다 DB 쓰기 3회와 `pull_events` 행 1개를 만듦. 그 행은 90일 뒤에야 정리됨. 블롭 GET·HEAD도 같은 조건에서 요청마다 갱신 1회를 함 | HIGH | `config/initializers/registry.rb:3-4` · `app/controllers/v2/base_controller.rb:36-48` · `config/initializers/rack_attack.rb:19-20` · `app/controllers/v2/manifests_controller.rb:29`, `:144-157` · `app/controllers/v2/blobs_controller.rb:15` · `app/jobs/prune_old_events_job.rb:5` · `docs/PRE_SERVER_REGISTRATION_TODO.md:559-576`, `:754-768` | 기존 H6(익명 pull은 `pull_events` 행을 만들지 않고 갱신을 한 번으로 합침)과 H18(읽기 제한을 둘지 결정)을 적용. H18의 결정과 시험에는 블롭 GET·HEAD를 포함(H6은 매니페스트 조회의 쓰기만 줄임). 익명 pull이 켜져 있으면 토큰을 보낸 읽기 요청도 인증을 거치지 않으므로, 그런 요청의 pull 기록을 어떻게 남길지 먼저 정함. `pull_count`·`last_pulled_at`을 누구의 조회로 갱신할지는 D3·INT-01의 결정을 따름(익명 조회를 사용 이력에 넣으면 지금처럼 모든 조회에서 갱신, 빼면 인증된 요청에서만 갱신) | QA-01, SEC-04(기존 H6·H18의 선행 D3는 0단계에서 INT-01과 함께 정함) |
| 21 | VAL-03 | `[확인]` 매니페스트 본문과 config 블롭을 크기 제한 없이 메모리로 읽고, 본문을 그대로 메타데이터 DB에 저장. 큰 입력이나 겹친 요청으로 메모리가 고갈될 수 있음(실제 고갈은 미측정) | HIGH | `app/controllers/v2/manifests_controller.rb:44` · `app/services/manifest_processor.rb:42-51`, `:88-92` · `docs/PRE_SERVER_REGISTRATION_TODO.md:638-656` | 매니페스트 본문과 config 블롭 읽기에 상한을 두고, 넘으면 읽기 전에 거부. 상한 값은 소유자 결정 | QA-01, SEC-01 |
| 22 | AUTH-01 | `[확인]` 관리자 플래그를 계정 최초 생성 때만 평가(README에 적힌 동작). 기존 런북은 로그인을 먼저 하라고 적어, 그대로 하면 관리자가 생기지 않음. 관리자를 바꿀 때 이전 관리자의 전역 권한(기존 PAT 포함)을 거두는 수단이 코드에도 문서에도 없음 | HIGH | `app/services/auth/session_creator.rb:32-35` · `app/models/concerns/auth/login_tracker.rb:9-16` · `app/controllers/concerns/repository_authorization.rb:15-18` · `README.md:153` · `docs/PRE_SERVER_REGISTRATION_TODO.md:1129-1139` | 런북의 순서를 고치고, 관리자를 부여·회수하는 방법을 소유자가 정함(설정값과 자동으로 맞추기, 또는 수동 절차를 런북·설치 문서에 적기). 어느 쪽이든 회수는 재로그인 없이 기존 PAT까지 미쳐야 함. 완료 기준: 정한 방법으로 회수한 뒤(자동이면 설정 변경, 수동이면 문서에 적은 절차의 실행), 이전 관리자가 소유자도 멤버도 아닌 저장소에서는 쓰기·삭제가 거부되고, 소유자·멤버인 저장소에서는 역할별 권한대로 판정(소유자·`admin` 멤버는 쓰기·삭제, `writer` 멤버는 쓰기만) | QA-01 |
| 23 | SEC-03 | `[기존 H19·M10·H27·H28]` CSP 미설정, Host 허용 목록·OmniAuth `full_host` 미설정, 사용자 정규식 전용 방어 없음(전역 1초 제한의 예외를 처리하지 않음), PAT에 범위가 없고 만료 칸을 비우거나 0·음수·숫자가 아닌 값을 보내면 종류와 무관하게 무기한(상한 없음). Help 화면이 비보안 접속 설정(`insecure-registries`, `http://` 주소와 인증서 검증 생략)을 먼저 안내 | HIGH | `config/initializers/content_security_policy.rb:7-29` · `config/environments/production.rb:85-92` · `config/initializers/omniauth.rb:1-15` · `app/models/repository.rb:72`, `:99-104` · `app/views/help/show.html.erb:11-14`, `:109-113` · `app/views/settings/tokens/_form.html.erb:11`, `:16` · `app/controllers/settings/tokens_controller.rb:53-58` · `docs/PRE_SERVER_REGISTRATION_TODO.md:770-785`, `:885-899`, `:901-916`, `:1042-1048` · `docs/qa-audit/discovery/auth.md:242`, `:264` · `docs/superpowers/specs/2026-04-22-tag-immutability-design.md:232`, `:273` | 기존 계획·결정 항목(D1·D8·D11) 그대로 진행. 정규식 시간 초과는 그 항목들에 없고 기존 설계의 미해결 권고(검증 경로 대상)로만 남아 있으므로, 대조 경로의 처리 방식과 시험을 따로 추가 | 없음(기존 계획이 적은 선행 D1·D8·D11은 유지) |
| 24 | OPS-04 | `[확인][일부 기존 H12·H7]` Compose 경로에 DB 연결 풀(5)·Puma 스레드(16) 불일치가 그대로 있고, 로그 회전 설정이 Compose 파일에 없음 | HIGH | `config/database.yml:9` · `config/puma.rb:8` · `docker-compose.yml:15-36` · `.env.example:38-42` · `docs/PRE_SERVER_REGISTRATION_TODO.md:578-596`, `:672-684` | `RAILS_MAX_THREADS` 명시(`PUMA_THREADS`만 정하면 풀은 그대로임)와 `logging:` 회전을 Compose 경로에도 적용. 실제 스레드 수와 풀 크기를 비교해 판정 | OPS-01 |
| 25 | VAL-01 | `[확인]` 매니페스트 본문·참조 검증 부족: 형태가 틀리면 500, 참조 다이제스트와 본문이 달라도 201, 참조를 태그와 다이제스트로 가르는 기준이 저장과 조회에서 달라 `sha512:…`나 `foo:bar` 참조는 태그로 저장(201)되고 같은 참조로 조회·삭제되지 않음 | MEDIUM | `app/services/manifest_processor.rb:13`, `:25-27`, `:74-86` · `app/controllers/v2/manifests_controller.rb:15`, `:60`, `:132-135`, `:148` · `app/controllers/v2/base_controller.rb:90-104` · `config/routes.rb:35` · `app/models/tag.rb:5` | 레이어 원소 형태·참조 다이제스트 일치 검증 추가. 참조 분류와 허용 알고리즘을 저장·조회·삭제에서 일치시키고 태그 이름 형식을 검증 | SEC-01, QA-01 |
| 26 | VAL-02 | `[확인]` 입력 경계에서 예외가 500으로 샘: 0바이트 업로드 완료, 목록 밖 태그 보호 정책 값. 업로드 확정 시 파일을 닫지 않음 | MEDIUM | `app/controllers/v2/blob_uploads_controller.rb:47-51` · `app/services/blob_store.rb:79-84` · `app/models/repository.rb:12-14` · `app/controllers/repositories_controller.rb:30` | 빈 업로드 처리, 블록 형태 `File.open`, enum `validate: true` | QA-01, INT-09 |
| 27 | AUTH-02 | `[확인]` 저장소 멤버·소유권 이전 기능이 모델에만 있고 호출 경로가 없음. 설계 문서는 Stage 2 범위로 적음. 소유권 이전은 기존 2단계 계획에 콘솔 명령으로만 있고 운영 문서에는 없으며, 멤버 추가·제거는 절차가 없음 | MEDIUM | `app/models/repository.rb:28-61` · `config/routes.rb:17-30` · `docs/superpowers/plans/2026-04-24-registry-auth-stage2-plan.md:2518` · `docs/superpowers/specs/2026-04-23-registry-auth-tech-design.md:898`, `:908`, `:1519` | 범위 결정. 최소안은 이미 있는 소유권 이전 콘솔 명령을 운영 문서로 옮기고 멤버 추가·제거 절차를 새로 적는 것, 설계대로라면 UI 구현 | AUTH-01 |
| 28 | AUTH-03 | `[결정]` `REGISTRY_ANONYMOUS_PULL=false`여도 웹 UI는 로그인 없이 저장소·태그·이미지 config와 태그 변경 이력(작업자 이메일 포함)을 보여 줌 | MEDIUM | `app/controllers/repositories_controller.rb:5-27` · `app/controllers/tags_controller.rb:6-9`, `:30-34` · `app/views/tags/history.html.erb:25` · `app/controllers/v2/base_controller.rb:44-48` · `README.md:154`, `:184` · `docs/qa-audit/TEST_PLAN.md:518-525` | 설정 설명에 "웹 UI는 항상 공개"를 명시하거나, 같은 설정으로 웹 조회도 막을지 결정 | 없음 |
| 29 | INT-10 | `[확인]` 매니페스트가 지워져도 저장소 용량(`total_size`)이 갱신되지 않음. 용량은 매니페스트 PUT 때만 다시 계산되어, 삭제·정리 뒤에도 화면과 용량순 정렬에 이전 값이 남음 | MEDIUM | `app/services/manifest_processor.rb:57`, `:151-154` · `app/controllers/v2/manifests_controller.rb:59-90` · `app/jobs/cleanup_orphaned_blobs_job.rb:40-45` · `app/views/repositories/show.html.erb:16` · `app/views/repositories/_repository_card.html.erb:27` · `app/controllers/repositories_controller.rb:15` · `README.md:291-292` | 매니페스트를 지우는 두 경로(V2 DELETE, 고아 매니페스트 정리)에서도 용량을 다시 계산하고 시험으로 고정. 이미 어긋난 값은 한 번 다시 계산 | QA-01, INT-06, INT-07 |
| 30 | PERF-01 | `[확인][일부 기존 H14]` 요청마다 SQLite 쓰기 발생: PAT 인증 절차가 도는 요청마다 1회, 블롭 조회마다 1회(매니페스트 GET의 3회는 SEC-05) | MEDIUM | `app/controllers/v2/base_controller.rb:5`, `:57` · `app/controllers/v2/blobs_controller.rb:12-15` · `docs/PRE_SERVER_REGISTRATION_TODO.md:701-710` | 기존 H14 방안 적용. 블롭 `touch`를 줄일 때는 GC 유예 기준과 함께 설계 | QA-01, INT-03, INT-07 |
| 31 | PERF-02 | `[확인]` 업로드 확정 시 파일을 두 번 읽고 복사함. 매니페스트 삭제 시 pull 이벤트를 한 줄씩 삭제 | LOW | `app/services/blob_store.rb:15-33`, `:79-84` · `app/models/manifest.rb:6` | 읽기를 한 번으로 줄임(INT-09의 수정과 함께). `File.rename` 이동은 세션 단위 잠금이 있을 때만 씀. pull 이벤트는 `dependent: :delete_all` | INT-09, VAL-02, INT-03 |
| 32 | DOC-01 | `[확인]` "관리자가 먼저 로그인해야 첫 push가 성공한다"는 안내가 현재 동작과 다름 | MEDIUM | `README.md:109-110` · `docs/INSTALL.md:46`, `:67-71`, `:157` · `.env.example:16-18` · `install.sh:150-152` · `app/controllers/v2/blob_uploads_controller.rb:82-93` · `test/integration/manifest_first_push_test.rb:3-12` | 네 곳의 안내를 현재 동작(첫 push 사용자가 소유자)으로 고침 | AUTH-01 |
| 33 | DOC-02 | `[확인]` README 세부가 코드와 다름: 속도 제한, mount 시 참조 수, 다이제스트 유일성, GC 설명. 워커 기본값은 README가 아니라 `.env.example`과 `config/deploy.yml`의 주석이 코드와 다름 | LOW | `README.md:214`, `:387`, `:402`, `:436`, `:439`, `:452` · `config/initializers/rack_attack.rb:6-8`, `:19-24` · `app/controllers/v2/blob_uploads_controller.rb:147-150` · `db/schema.rb:74` · `.env.example:38` · `config/deploy.yml:61-62` · `config/puma.rb:12` · `README.md:148` | 해당 문장을 코드에 맞춰 고침 | INT-02, INT-05, INT-06, SEC-04, SEC-05, PERF-01 |
| 34 | DOC-03 | `[확인]` `TOOLS.md`·`STACK.md`에 다른 프로젝트 템플릿 내용이 남아 있음 | LOW | `docs/standards/TOOLS.md:53-57`, `:94-100` · `docs/standards/STACK.md:10`, `:13`, `:117` | 이 저장소에 없는 도구·기능 서술을 지우고 `bin/ci` 단계 설명을 실제와 맞춤 | QA-01 |
| 35 | DOC-04 | `[확인]` `PRE_SERVER_REGISTRATION_TODO.md`가 현재 코드와 어긋남: 해결되었거나 무효가 된 항목이 미완료로 남고, Thruster 시간 제한이 빠져 있음 | MEDIUM | `docs/PRE_SERVER_REGISTRATION_TODO.md:330-345`, `:347-383`, `:439-461`, `:518-557`, `:658-684`, `:740-752`, `:931-956`, `:979-988`, `:1129-1139` · `docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:25-26` | 항목을 다시 분류(해결·무효·유효)하고 이 문서의 새 항목을 반영 | INT-01, OPS-01, OPS-02, OPS-04, OPS-05, INT-04, SEC-04, AUTH-01 |

## 4. 선후관계 설명

### 4.1 단계

| 단계 | 포함 항목 | 왜 이 순서인가 | 다음 단계로 가는 게이트 |
|---|---|---|---|
| 0. 즉시 차단 | SEC-01, INT-09, INT-01, INT-05, INT-06 | 다섯 다 CRITICAL이고 다른 항목에 기대지 않는다. 시험은 `bin/rails test`로 바로 돌릴 수 있어 QA-01을 기다릴 필요가 없다. SEC-01과 INT-09는 코드 수정으로 막는다. SEC-01은 배포 전에 로그인 허용 도메인을 제한해 새 계정의 유입을 줄일 수 있지만, 이미 가입한 계정은 막지 못한다. INT-01·INT-05·INT-06은 지금 동작이 기존 문서에 적혀 있어 소유자 결정이 먼저이고, 결정 전에는 운영상의 회피로 막는다. INT-01은 `RETENTION_ENABLED`를 켜지 않는다. INT-01의 결정은 기존 M4의 결정과 함께 하는데 M4의 선행이 기존 결정 D3(익명 pull 정책)이므로, D3도 이 단계에서 INT-01보다 먼저 정한다. 4단계의 SEC-05는 그 결정을 받아 쓴다. INT-05는 다이제스트로만 push하지 않고, 다이제스트로 고정해 쓰는 이미지에 옮기지 않는 태그를 붙여 둔다. 이 회피는 INT-01의 회피(보존 정책을 켜지 않음)를 함께 지킬 때만 통한다. 보존 잡이 그 태그를 지우면 매니페스트가 다시 정리 대상이 되기 때문이다. INT-06은 태그 하나만 지울 때 웹 UI의 태그 삭제를 쓴다. INT-05와 INT-06은 물려 있어(태그만 지우게 바꾸면 태그가 없어진 매니페스트가 INT-05의 정책을 따른다) 함께 결정한다 | 경로 탈출 다이제스트가 400으로 거부되는 시험 통과(코드 차단) · 완료와 청크 추가가 겹쳐도 저장된 블롭의 다이제스트가 이름과 같거나 완료가 거부되는 시험 통과 · 다른 세션이 먼저 게시한 블롭의 내용이, 뒤따른 완료 요청이 성공하든 거부되든 바뀌지 않는 시험 통과 · 기존 결정 D3(익명 pull 정책)의 결정 기록 · INT-01·INT-05·INT-06 각각의 소유자 결정 기록. 바꾸기로 한 항목은 새 기준의 시험 통과, 유지하기로 한 항목은 지금 기준을 고정한 시험과 영향 안내(README·설정 설명) 반영. 운영 DB의 비정상 다이제스트 정리와 다이제스트가 어긋난 블롭의 정리는 백업이 필요하므로 1단계 게이트에서 다룬다 |
| 1. 기반 복구 | QA-01, OPS-05 | QA-01: 이후 모든 코드 항목의 완료 판정이 "`bin/ci` 통과"인데 지금의 `bin/ci`는 시험을 돌리지 않는다. OPS-05: 이 문서 안에 선행이 없고, 외부 백업은 이후의 운영 데이터 작업(SEC-01의 비정상 행 정리, INT-02의 마이그레이션)과 데이터 손실 결함에 대한 유일한 복구 수단이라 일찍 시작한다 | `bin/ci`가 시험을 포함해 종료 코드 0 · 백업 1회와 복구 연습 1회 성공(복구 연습에 블롭 존재·다이제스트 대조 포함) · 그 뒤 SEC-01의 운영 DB 비정상 다이제스트 조사·정리와 INT-09의 저장 블롭 전수 검사·정리 완료(디스크 감시·오류 수집은 병행하되 실제 서버 등록 전 완료) |
| 2. 핵심 사용 경로 | OPS-01 → OPS-02, OPS-03 | 큰 이미지를 올리고 받는 것이 이 서비스의 본래 용도다. OPS-01은 설정만 바꾸면 되고, OPS-02·OPS-03은 같은 실측 환경(실제 Docker로 큰 이미지를 push·pull)을 쓰므로 OPS-01 뒤에 묶는다 | 30초 넘게 걸리는 레이어의 push·pull이 Compose 경로에서 성공 · Kamal 경로와 최신 Docker 기본 설정의 실측 결과 기록 |
| 3. 데이터 무결성 | INT-02, INT-03, INT-08, INT-04 → SEC-02, INT-11 → INT-07 | INT-02는 SEC-01과 같은 파일(`manifest_processor.rb`)을 고치므로 SEC-01 뒤에 둔다. INT-08은 INT-03과 원인이 같아(유일성 검증이 있는 모델의 생성 경합) 바로 뒤에 두고 함께 고친다. INT-04의 기준 시간은 OPS-01·OPS-02에서 확인하는 요청 전송 시간의 상한에 클라이언트에 보장할 유휴 시간을 더해 정하므로 2단계 뒤에 온다. SEC-02의 유예 조건은 `updated_at`과 유예 시간 값에 기대므로, 재업로드 때 그 값을 갱신하는 INT-03과 유예 시간을 정하는 INT-04 뒤에 둔다. INT-11은 동시 실행 없이도 확인된 결함이고, 고아 매니페스트 정리 기준을 정하는 INT-05와 보존 잡의 삭제 기준을 정하는 INT-01 말고는 기대는 항목이 없어 이 단계의 다른 항목과 병행한다. INT-07의 수정은 INT-01·INT-04·INT-05·SEC-02·INT-11과 같은 잡·삭제 경로를 고치므로 그 뒤에 둔다. INT-07의 실제 동시 재현(확인 작업)은 선행이 없어 0단계와 병행해 먼저 시작한다 | 항목마다 재현 시험이 먼저 실패했다가 통과 · `bin/ci` 통과 |
| 4. 보호·제한 기능과 운영 설정 | TAG-01, SEC-04, SEC-05, VAL-03, AUTH-01, SEC-03, OPS-04 | 일곱 다 HIGH다. TAG-01·SEC-04·AUTH-01은 QA-01 말고는 기대는 항목이 없다. SEC-05는 기존 계획 H6·H18을 따르고, 0단계에서 정한 기존 결정 D3(익명 pull 정책)를 받아 쓴다. SEC-04와 같은 제한 설정 파일과 시험을 고치므로 그 뒤에 둔다. 익명 pull을 유지하면서 읽기 제한을 두지 않기로 하면, 6단계 PERF-01의 블롭 `touch` 축소를 SEC-05와 함께 이 단계에서 한다(PERF-01의 선행 INT-03·INT-07은 3단계에서 끝난다). VAL-03은 SEC-01이 고치는 매니페스트 검증 위에 얹으므로 그 뒤다. TAG-01은 요구 동작의 확정이, AUTH-01은 부여·회수 방법의 결정이 먼저다. SEC-03은 기존 계획·결정 항목(D1·D8·D11)을 따르므로 다른 단계와 겹치지 않는다. OPS-04는 OPS-01과 같은 Compose·이미지 설정을 고치므로 2단계 뒤에 둔다 | 보호 태그의 최초 생성·덮어쓰기·같은 다이제스트 재전송 시험 통과(새 보호 태그의 생성을 허용하기로 했으면, 매니페스트 삭제의 보호 검사 뒤에 보호 태그가 붙어도 그 태그가 남는 시험 포함) · 헤더 값을 바꿔 보낸 인증 실패 요청이 429로 제한되는 시험과, 같은 토큰으로 이메일 표기만 바꾼 요청이 한 한도로 묶이는 시험 통과 · 읽기 제한 여부(H18)의 결정 기록(매니페스트 GET과 블롭 GET·HEAD를 함께 다룸), 그리고 D3의 결정에 맞는 시험 통과. 익명 pull을 유지하면 세 가지다: 인증 없는 매니페스트 GET이 200으로 성공하면서 `pull_events` 행을 만들지 않는 시험, 조회 횟수·시각이 결정대로 움직이는 시험(익명 조회를 사용 이력에 넣기로 했으면 익명 GET 뒤 `pull_count`·`last_pulled_at`이 갱신되고, 빼기로 했으면 익명 GET 뒤 두 값이 그대로이며 인증된 GET에서만 갱신된다), 한도를 넘은 인증 없는 매니페스트 GET과 블롭 GET·HEAD가 429를 받고 실제 pull 크기의 요청 묶음은 제한되지 않는 시험(읽기 제한을 두지 않기로 했으면 그 대신 익명 블롭 조회의 갱신 빈도를 줄인 시험). 익명 pull을 끄면 인증 없는 매니페스트 GET과 블롭 GET·HEAD가 401로 거부되는 시험. 어느 쪽이든 유효한 토큰을 보낸 pull의 기록이 남는 시험 통과 · 상한을 넘는 매니페스트 본문과 config 블롭이 거부되는 시험 통과 · 정한 방법으로 관리자 권한을 회수한 뒤(자동이면 설정 변경, 수동이면 문서에 적은 절차의 실행) 이전 관리자의 기존 PAT로, 그가 소유자도 멤버도 아닌 저장소에 보낸 쓰기·삭제 요청은 거부되고, 소유자·멤버인 저장소에서는 역할별 권한대로(`writer` 멤버의 삭제는 거부) 판정되는 것을 확인 · 기존 결정 항목(D1·D8·D11) 기록 · 사용자 정규식의 시간 초과가 500이나 잡 중단으로 이어지지 않는 시험 통과 · Compose 경로에서 실제 Puma 스레드 수가 연결 풀 크기 이하 |
| 5. 입력 검증·권한·표시 정합 | VAL-01, VAL-02, AUTH-02, AUTH-03, INT-10 | VAL-01은 SEC-01의 형식 검사 위에 얹으므로 그 뒤다. INT-10은 INT-06·INT-07이 고치는 매니페스트 삭제·정리 경로를 다시 건드리므로 그 뒤다. VAL-02는 INT-09가 고친 `finalize_upload`를 다시 건드리므로 그 뒤다. AUTH-02의 최소안(누가 멤버를 관리하는가)은 4단계 AUTH-01의 결정(관리자 권한을 어떻게 주고 거두는가)이 전제다. AUTH-03은 결정만 필요해 언제든 할 수 있다 | 소유자 결정 기록 · 해당 시험 통과 |
| 6. 성능 | PERF-01, PERF-02 | PERF-01은 INT-03·INT-07이 고치는 GC 유예 판단(`updated_at`)과 같은 열을 건드리므로 그 뒤에 둔다. PERF-02는 INT-09·VAL-02가 고치는 `finalize_upload`와 INT-03이 고치는 업로드 완료 경로를 다시 고치므로 그 뒤에 두고, INT-09의 보장(검증한 내용이 저장됨)을 깨지 않게 한다 | 기존 시험과 추가 시험 통과 |
| 7. 문서 현행화 | DOC-01, DOC-02, DOC-03, DOC-04 | 동작이 확정된 뒤에 문서를 고쳐야 두 번 고치지 않는다. DOC-01은 AUTH-01, DOC-02는 INT-02·INT-05·INT-06·SEC-04·SEC-05·PERF-01, DOC-04는 INT-01·OPS-01·OPS-02·OPS-04·OPS-05·INT-04·SEC-04·AUTH-01의 결과를 받는다 | 문서의 명령·기본값이 코드와 일치 |

### 4.2 심각도와 순서가 다른 곳

- QA-01은 MEDIUM이지만 6번째다. 뒤 항목 전부의 완료 기준이 여기에 걸려 있기 때문이다.
- OPS-05는 기존 계획 항목이지만 7번째다. 백업이 있어야 뒤 단계의 운영 데이터 작업을 되돌릴 수 있기 때문이다. 완료 게이트는 실제 서버 등록 전이다.
- OPS-02·OPS-03은 의심 단계인데도 앞에 둔다. 사실이면 핵심 사용 경로가 막히고, 확인 비용(실측 1회)이 작기 때문이다.
- INT-01·INT-05·INT-06은 CRITICAL이지만 수정 방향에 소유자 결정이 필요하다. 그래서 0단계에서는 운영상의 회피로 먼저 막고 결정을 받는다.
- INT-11은 MEDIUM이지만 16번째다. 동시 실행 없이도 확인된 결함이어서 INT-07의 재현 결과를 기다릴 이유가 없고, 같은 삭제·정리 경로를 고치는 INT-07의 수정이 그 위에 얹히기 때문이다.
- INT-07은 CRITICAL(추정)이지만 17번째(3단계의 마지막)다. 실제 동시 요청에서 일어나는지가 아직 확인되지 않았고, 수정은 같은 잡과 삭제 경로를 고치는 INT-01·INT-04·INT-05·SEC-02·INT-11이 끝난 뒤에 해야 두 번 고치지 않기 때문이다. 확인 작업(실제 동시 재현)은 0단계와 병행해 먼저 시작하고, 재현되면 수정을 앞당길지 다시 판단한다.
- DOC-01·DOC-04는 MEDIUM이지만 맨 뒤다. 동작이 확정된 뒤에 고쳐야 두 번 고치지 않기 때문이다.

### 4.3 병행할 수 있는 묶음

- SEC-01·INT-09의 코드 수정, INT-01·INT-05·INT-06의 결정, QA-01, OPS-05, OPS-01은 동시에 진행할 수 있다. 서로 다른 파일·작업이기 때문인데, SEC-01과 INT-09만은 둘 다 `app/services/blob_store.rb`를 고친다(SEC-01은 `path_for`, INT-09는 `finalize_upload`와 `put`). 고치는 함수가 달라 병행은 되지만, 같은 파일의 변경이므로 병합 순서를 정해 두고 맞춘다. OPS-05의 백업을 INT-09의 코드 수정보다 먼저 뜰 때는 업로드·삭제 요청·GC 잡을 모두 멈춘 채 블롭 폴더를 복사하거나(DB는 온라인 백업) 볼륨 전체를 같은 시점의 스냅샷으로 뜬다. INT-07의 동시 재현도 이때 함께 시작할 수 있다.
- TAG-01·SEC-04·AUTH-01은 QA-01 뒤라면 다른 단계와 병행할 수 있다. SEC-05는 SEC-04 뒤라면 병행할 수 있다(D3는 0단계에서 정해져 있다). VAL-03은 SEC-01의 코드 수정 뒤라면 병행할 수 있다. INT-11은 QA-01과 INT-01·INT-05의 결정 뒤라면 병행할 수 있다.
- AUTH-03과 SEC-03은 결정·기존 계획 항목이라 다른 단계와 겹치지 않는다.

### 4.4 모든 단계에 걸친 게이트

ADR-0003은 Launch 단계에서 호환성이 깨지는 변경마다 마이그레이션 경로, 릴리스 노트, ADR을 요구한다(`docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:22-24`).  
각 항목을 구현하기 전에 호환성이 깨지는 변경인지 먼저 판정하고, 해당하면 이 세 가지를 완료 조건에 넣는다.  
문서화된 동작을 바꾸게 되는 INT-01, INT-05, INT-06, TAG-01, AUTH-01, AUTH-03(웹 조회를 막는 안을 고를 때)은 이 판정이 필요하다.

## 5. 항목별 상세

### SEC-01 — 매니페스트 안의 다이제스트 미검증으로 인한 경로 탈출 (CRITICAL, 확인)

- **발생 조건**: PAT로 인증한 사용자가 매니페스트를 PUT할 때 `config.digest`나 `layers[].digest`에 `sha256:../../production.sqlite3`처럼 경로 조각이 든 값을 넣는다. 새 저장소 이름으로 처음 push하면 그 사용자가 소유자가 되므로(`app/controllers/v2/manifests_controller.rb:106-115`) 별도 권한이 필요 없다. `REGISTRY_ALLOWED_EMAIL_DOMAINS`가 비어 있으면 Google 계정이 있는 누구나 해당한다. 이 값은 코드 기본값과 Compose 경로의 예시(`.env.example:32`)에서 비어 있고, Kamal 경로의 `config/deploy.yml:56`은 `timberay.com`으로 제한한다.
- **기술적 근거**:
  - `ManifestProcessor#validate_schema!`는 `config.digest`가 비어 있지 않은지만 본다(`app/services/manifest_processor.rb:74-86`). 다이제스트 형식 검사(`V2::BaseController#validate_digest!`, `app/controllers/v2/base_controller.rb:95-104`)는 URL 매개변수에만 쓰인다.
  - `BlobStore#path_for`는 `digest.split(":")`의 결과를 그대로 `File.join`에 넣는다(`app/services/blob_store.rb:43-47`). `sha256:../../production.sqlite3`은 `<STORAGE_PATH>/blobs/sha256/../../../production.sqlite3`, 곧 `/rails/storage/production.sqlite3`이 된다.
  - 레이어로 넣으면 `Blob.find_or_create_by!(digest: …)`가 그 값으로 행을 만든다(`manifest_processor.rb:111-114`). 매니페스트를 지우면 참조 수가 0이 된다(`app/controllers/v2/manifests_controller.rb:82-84`). 그 뒤 GC가 `blob_store.delete(blob.digest)`를 호출해 그 경로의 파일을 지운다(`app/jobs/cleanup_orphaned_blobs_job.rb:28-36`, `blob_store.rb:39-41`).
  - GC의 유예 1시간은 매니페스트를 지운 시각이 아니라 블롭 행의 `updated_at` 기준이다(`cleanup_orphaned_blobs_job.rb:29`). 참조 수 증감(`increment!`·`decrement!`)은 `updated_at`을 바꾸지 않으므로(`bin/rails runner`로 확인), 여기서는 행이 만들어진 매니페스트 PUT 시각이 기준이 된다. PUT 뒤 1시간이 지났다면 매니페스트를 지운 직후의 GC 실행에서 바로 지워진다.
  - config로 넣으면 `exists?` 결과가 201과 400으로 갈려 파일 존재 여부가 드러나고(`manifest_processor.rb:10-11`), `extract_config`가 그 파일을 통째로 읽어 JSON이면 `architecture`·`os`·`config` 값을 매니페스트에 저장한다(`:88-98`). 이 값은 태그 상세 화면에 나온다(`app/views/tags/show.html.erb:25`, `:107-111`).
  - `config/brakeman.ignore:22`의 메모는 "경로 탈출에 도달할 수 없다"고 적지만, 그 근거는 URL 매개변수 경로에만 해당한다.
- **재현 결과**: 운영 배치(`<볼륨>/registry`가 `STORAGE_PATH`, 그 위에 `production.sqlite3`)를 임시 폴더에 흉내 내고 요청을 보냈다.
  - 레이어 다이제스트 `sha256:../../production.sqlite3`인 매니페스트 PUT → `201`, 그 값의 `Blob` 행 생성(`references_count=1`).
  - 매니페스트 DELETE → `202`. 2시간 뒤 시각으로 `CleanupOrphanedBlobsJob.perform_now` → 저장소 밖 파일이 삭제됨.
  - config 다이제스트 `sha256:../../secret.json`(존재) → `201`, 매니페스트에 `arch="LEAKED-ARCH"`, `docker_config="{\"Env\":[\"TOKEN=leaked\"]}"` 저장. 없는 파일 → `400`.
- **영향**: 컨테이너의 `rails` 사용자(uid 1000)가 지울 수 있는 파일이 대상이다. 삭제는 `FileUtils.rm_f`로 하므로(`app/services/blob_store.rb:39-41`), 파일이 든 폴더에 쓰기 권한이 있고 경로에 닿을 수 있는 파일에 한한다. 볼륨 하나에 SQLite 4개와 블롭이 모두 있으므로(`docker-compose.yml:26`) 메타데이터 전체와 임의 블롭을 잃을 수 있다.
- **수정 전 완화책**: 수정을 배포하기 전에는 `REGISTRY_ALLOWED_EMAIL_DOMAINS`를 설정해 새로 로그인할 수 있는 계정 범위를 좁혀 둔다. 이 설정은 로그인만 막는다(`app/services/auth/session_creator.rb:54-70`). 이미 발급된 다른 도메인 계정의 토큰은 `bin/rails registry:revoke_disallowed_pats`로 폐기할 수 있다(`lib/tasks/registry.rake:3-18`). 그러나 그 계정의 살아 있는 웹 세션은 끊기지 않아(`app/controllers/application_controller.rb:18-26`) 새 토큰을 다시 발급할 수 있다(`app/controllers/settings/tokens_controller.rb:3`, `:9-26`). 세션을 한꺼번에 무효화하는 수단이 있는지는 확인하지 못했다. 그래서 이 완화책은 새 계정의 유입만 줄이고, 이미 가입한 계정과 허용된 도메인 계정의 악용은 막지 못한다. 완화책에 기대지 말고 코드 수정을 먼저 배포한다.
- **권장 해결 방안**:
  1. 재현 시험을 먼저 추가한다(경로 탈출 다이제스트 → `400 MANIFEST_INVALID`, 저장소 밖 파일 불변).
  2. `validate_schema!`에서 `config.digest`와 모든 `layers[].digest`를 `validate_digest!`와 같은 규칙으로 검사한다.
  3. `BlobStore#path_for`에서도 같은 형식이 아니면 예외를 내 저장 계층에서 한 번 더 막는다. GC는 형식이 틀린 행을 만나면 파일을 건드리지 않고 건너뛰어야 한다. 그렇지 않으면 그 행에서 잡이 예외로 멈춘다.
  4. 이미 저장된 비정상 값을 조사한다. 대상은 세 곳이다: `blobs.digest`, `manifests.config_digest`(블롭 행 없이 매니페스트에만 남는다), 매니페스트 본문의 레이어 다이제스트.
  5. 조사에서 나온 매니페스트는 정상 이미지가 아니므로 매니페스트 단위로 정리한다. 블롭 행만 골라 지우면 안 된다. `Blob`은 `has_many :layers, dependent: :destroy`(`app/models/blob.rb:2`)라서 행을 지우면 연결된 레이어 행도 함께 사라진다. 어느 경우에도 그 다이제스트가 가리키는 경로의 파일은 지우지 않는다.
  6. 4·5번의 운영 DB 작업은 백업(OPS-05) 뒤에 한다.

### INT-09 — 업로드 완료 중에 추가된 청크가 검증 없이 저장됨 (CRITICAL, 확인)

- **발생 조건**: 같은 업로드 세션에 완료 요청(PUT)과 청크 요청(PATCH)이 겹쳐 들어온다. 저장소에 쓸 수 있는 사용자는 자기 세션에 두 요청을 동시에 보낼 수 있다. 새 저장소 이름으로 처음 push하는 사용자도 해당한다(SEC-01의 발생 조건과 같다). 대상은 완료 요청이 존재를 검사하는 시점(`app/services/blob_store.rb:17`)에 저장되어 있지 않은 다이제스트다. 검사 뒤 복사가 끝나기 전에 다른 세션이 같은 다이제스트를 먼저 게시해도, 마지막의 `File.rename`이 그 파일을 덮어쓴다(`:29`).
- **기술적 근거**: `finalize_upload`는 업로드 파일을 열어 다이제스트를 검증한 뒤, 같은 파일을 다시 열어 블롭 위치로 복사한다(`app/services/blob_store.rb:79-84`, `:15-33`). 청크 요청은 같은 파일에 덧붙인다(`app/controllers/v2/blob_uploads_controller.rb:29-34`, `app/services/blob_store.rb:61-69`). 완료 처리에는 두 요청을 묶는 잠금이 없다(`app/controllers/v2/blob_uploads_controller.rb:42-63`). 그래서 검증이 끝난 뒤 복사가 끝나기 전에 덧붙은 바이트는 검증 없이 블롭에 들어간다. `put`은 파일이 이미 있으면 아무것도 하지 않으므로(`app/services/blob_store.rb:17`), 한 번 잘못 저장된 블롭은 같은 다이제스트를 다시 올려도 고쳐지지 않는다.
- **재현 결과**:
  - 실제 동시 실행(저장 계층, 코드 변경 없음): 한 스레드가 48MiB 업로드를 `finalize_upload`로 확정하는 동안, 다른 스레드가 복사가 시작된 것을 보고 같은 세션에 1KiB를 덧붙였다. 5번 모두 확정은 성공했고, 저장된 블롭의 실제 다이제스트가 이름과 달랐다.
  - 요청 수준(검증 직후에 덧붙임이 끝나도록 순서를 끼워 넣음): 완료 PUT → `201`. 4,096바이트를 올렸는데 4,107바이트가 저장됐다. `GET blobs/<digest>` → `200`이고, 본문의 다이제스트가 요청한 값과 달랐다. 올바른 내용을 다시 올려도(`422`, INT-03) 저장된 파일은 그대로였다.
  - 게시 경합(순서를 끼워 넣음): 한 세션의 완료 요청이 존재 검사를 지난 직후에, 다른 저장소가 같은 다이제스트의 블롭을 올리고(`201`) 그 블롭을 참조하는 매니페스트를 저장했다(`201`). 이어서 처음 세션에 청크가 덧붙었다(`202`). 처음 세션의 완료 PUT은 `422`(INT-03)였지만 이미 게시된 블롭이 4,107바이트로 바뀌었고, 다른 저장소의 `GET blobs/<digest>`가 다이제스트와 다른 내용을 `200`으로 돌려줬다.
- **같은 구조의 다른 경우(청크끼리)**: 청크 요청은 범위 검사, 덧붙임, 오프셋 갱신을 잠금 없이 차례로 한다(`app/controllers/v2/blob_uploads_controller.rb:29-34`, `:174-195`). 같은 범위의 청크 요청 둘이 모두 범위 검사를 통과한 뒤에 덧붙이도록 순서를 끼워 넣으니, 둘 다 `202`였고 1,024바이트 청크가 두 번 덧붙어 2,048바이트가 됐다. 이어진 완료 PUT은 `400 DIGEST_INVALID`였고 블롭은 저장되지 않았다. 이 경우는 완료 단계의 다이제스트 검증이 막으므로 저장된 블롭은 손상되지 않고 그 업로드만 실패한다.
- **확인하지 못한 범위**: 실제 서버(Puma)에 동시 요청을 보내는 재현은 하지 않았다. 일반적인 Docker 클라이언트는 한 세션에 두 요청을 겹쳐 보내지 않으므로, 우연히 생기기보다 의도적인 요청에서 생긴다고 판단한다.
- **영향**: 다이제스트와 내용이 다른 블롭이 그 다이제스트 이름으로 저장된다. 블롭은 저장소 전체가 공유한다. 이후 같은 다이제스트의 레이어를 가진 이미지를 push하는 사용자는 "이미 있음" 응답을 받아 그 레이어를 올리지 않고, 그 이미지는 잘못된 내용을 가리키게 된다. 위 게시 경합에 걸리면 방금 게시되어 이미 매니페스트가 참조하는 블롭도 바뀐다. 매니페스트가 참조하기 시작한 블롭은 API로 지울 수 없다(`app/controllers/v2/blobs_controller.rb:33-36`).
- **심각도 근거**: 서버가 201로 저장을 끝냈다고 응답한 블롭의 내용이 손상되고 다른 사용자의 이미지까지 영향을 받으므로 CRITICAL이다.
- **권장 해결 방안**:
  1. 재현 시험을 먼저 추가한다(완료와 청크 추가가 겹쳐도 저장된 블롭의 다이제스트가 이름과 같거나, 완료가 거부된다. 다른 세션이 먼저 게시한 블롭은 뒤따른 완료 요청이 성공하든 거부되든 바뀌지 않는다).
  2. 검증한 바로 그 내용이 저장되게 한다. 한 가지 방법은 블롭 위치의 임시 파일로 복사하면서 다이제스트를 계산하고, 그 값이 요청한 다이제스트와 같을 때만 최종 이름을 붙이는 것이다. 임시 파일은 다른 요청이 쓰지 못하므로 검증한 사본이 곧 저장되는 사본이 된다. 다른 방법은 세션 단위 잠금으로 이미 시작된 청크 수신이 끝난 뒤에 검증과 저장을 하는 것이다. 업로드 파일의 이름만 바꾸는 방식은 충분하지 않다. 그 파일을 이미 연 청크 요청은 이름이 바뀐 뒤에도 계속 쓸 수 있기 때문이다(`app/services/blob_store.rb:61-69`). 게시 단계는 이미 있는 블롭을 덮어쓰지 않게 한다(이미 있으면 임시 사본을 버린다). 검증한 사본만 게시하면 덮어써도 같은 내용이지만, 존재 검사와 이름 붙이기 사이의 틈은 따로 닫아 둔다.
  3. 이미 저장된 블롭 가운데 내용과 이름이 다른 것이 있는지 한 번 검사한다(다이제스트 재계산). 검사는 읽기만 하므로 바로 할 수 있고, 어긋난 블롭의 정리는 백업(OPS-05) 뒤에 한다.
  4. 청크끼리 겹치는 경우도 시험으로 고정한다(같은 범위의 청크 둘이 겹쳐도 다이제스트가 어긋난 블롭이 저장되지 않는다). 세션 단위 잠금을 택하면 범위 검사·덧붙임·오프셋 갱신을 같은 잠금 안에 넣어 겹침 자체를 막고, 임시 사본 방식을 택하면 지금처럼 완료 단계의 검증이 막는다.
  5. 같은 함수를 고치는 VAL-02와 PERF-02는 이 수정 뒤에 하고, 이 보장을 깨지 않게 한다.

### INT-01 — 보존 정책이 방금 올린 태그를 삭제 (CRITICAL, 결정 필요, 일부 기존 M4)

- **발생 조건**: `RETENTION_ENABLED=true`이고, 다음 실행(매일 03시, `config/recurring.yml:10-12`) 시점에 태그가 가리키는 매니페스트가 삭제 조건에 든다. 삭제 조건은 마지막 pull이 `RETENTION_DAYS_WITHOUT_PULL`(기본 90일)보다 오래됐거나 없고, 누적 pull 횟수가 `RETENTION_MIN_PULL_COUNT`(기본 5회) 미만인 것이다(`app/jobs/enforce_retention_policy_job.rb:7-8`, `:13-15`). 이 설정의 기본값은 `false`라서, 켠 환경에서만 일어난다. 세 경우가 있다.
  - 새 매니페스트를 push한 뒤 한 번도 pull하지 않았다.
  - pull 이력이 오래되고 pull 횟수가 적은 기존 매니페스트에 새 태그를 붙였다(같은 이미지를 다른 태그로 다시 push).
  - 그런 매니페스트를 가리키는 기존 태그에 같은 이미지를 다시 push했다.
  - 태그 보호 정책에 걸린 태그는 제외된다. `latest`는 `RETENTION_PROTECT_LATEST`가 `true`(기본값)일 때만 제외된다(`app/jobs/enforce_retention_policy_job.rb:9`, `:19`).
- **기술적 근거**: 대상 조건이 매니페스트의 `last_pulled_at < ? OR last_pulled_at IS NULL`과 `pull_count < ?`뿐이고, 태그가 언제 push됐는지는 보지 않는다(`app/jobs/enforce_retention_policy_job.rb:13-23`). 새 매니페스트는 `last_pulled_at`이 NULL이고 `pull_count`가 0이므로 곧바로 대상이 된다. push는 같은 다이제스트의 기존 매니페스트를 재사용하고 태그만 새로 만들므로(`app/services/manifest_processor.rb:39`, `:121-148`) 새 태그도 매니페스트의 오래된 이력으로 판정된다. 기존 태그가 이미 같은 다이제스트를 가리키면 push는 태그 행을 건드리지 않으므로(`manifest_processor.rb:124-137`) 태그의 `updated_at`도 예전 값 그대로다. 기존 시험은 `last_pulled_at: 100.days.ago`인 매니페스트만 쓴다(`test/jobs/enforce_retention_policy_job_test.rb:5-14`).
- **기존 문서와의 관계**: 지금 동작은 문서에 명시된 동작이다. 설계 문서의 질의(`docs/superpowers/specs/2026-04-13-self-hosted-registry-design.md:835`)와 시험 계획(`docs/qa-audit/TEST_PLAN.md:572`, "`last_pulled_at=NULL`이고 `pull_count=0`이면 대상")이 pull 이력이 없는 매니페스트를 대상에 넣는다. 설계 문서의 설정 설명은 "N일간 pull 없으면 대상"이라고만 적어(`docs/superpowers/specs/2026-04-13-self-hosted-registry-design.md:861`), 방금 push한 태그를 빼려는 뜻이었는지는 문서로 확정할 수 없다. 확인된 것은 결과다. 이 설정을 켜면 방금 push한 태그가 지워진다.
- **기존 계획 M4와의 관계**: 기존 점검표의 M4는 보존 정책을 켤지와 값을 정하고(끈 채로 두는 것도 의도적으로 정하라고 적는다), 태그 보호와 삭제 연쇄를 확인하는 일을 이미 계획한다(`docs/PRE_SERVER_REGISTRATION_TODO.md:979-988`). 선행은 H4(재push 참조 수 누수)와 D3(익명 pull 정책)다. H4가 가리킨 누수는 현재 코드에서 고쳐져 있다(DOC-04). M4의 완료 기준은 "켰다면 의도한 오래된 태그만 지워진다"인데, 방금 push한 태그가 지워지는 경우는 M4에 적혀 있지 않다. 이 항목이 새로 더하는 것은 그 위험의 확인과 재현, 그리고 결정 전에 켜지 않는다는 조건이다. 이 항목의 결정은 M4의 결정과 함께 하고, M4의 선행인 D3를 먼저 정한다(4.1절의 0단계). D3가 선행인 까닭은 익명 pull이 켜져 있으면 인증 없는 조회도 `pull_count`와 `last_pulled_at`을 올리기 때문이다(`app/controllers/v2/manifests_controller.rb:144-146`). 그러면 누구나 조회만으로 이미지를 보존 대상에서 뺄 수 있다. 익명 조회를 보존 판단에 넣을지는 이 결정에서 함께 정한다.
- **재현 결과**:
  - 매니페스트를 `v-new` 태그로 PUT(`201`)한 직후 잡을 실행하니 태그가 사라졌다.
  - 매니페스트의 `last_pulled_at`을 100일 전, `pull_count`를 1로 둔 뒤 같은 본문을 `fresh` 태그로 PUT(`201`)하고 잡을 실행하니 `fresh` 태그가 사라졌다.
  - 120일 전 태그 `v1`(매니페스트 pull 이력 100일 전, 1회)에 같은 본문을 다시 PUT(`201`)하니 태그의 `updated_at`이 바뀌지 않았고, 잡을 실행하니 `v1`이 사라졌다.
  - 태그가 지워진 매니페스트와 블롭은 이후 GC에서 삭제된다.
- **심각도 근거**: 저장이 끝난 태그가 사용자 행동 없이 지워지고, 태그가 지워진 매니페스트와 블롭도 GC로 사라지므로 데이터 손실(CRITICAL)로 분류했다. 설정을 켠 환경에서만 일어난다는 점과 문서에 적힌 기준이라는 점은 발생 조건이다.
- **권장 해결 방안**: 결정 전에는 `RETENTION_ENABLED`를 켜지 않는다. 삭제 기준에 태그의 push 시각을 더하는 것은 문서화된 동작을 바꾸는 정책 변경이므로 소유자가 결정한다. 지금 기준을 유지하기로 하면, 그 기준을 고정한 시험(방금 push한 태그도 대상이 되는 경우 포함)을 두고 README와 설정 설명에 "켜면 한 번도 pull하지 않은 새 태그도 다음 실행 때 지워진다"는 영향을 적는다. 바꾸기로 하면 호환성이 깨지는 변경인지 먼저 판정하고(4.4절), 해당하면 ADR-0003의 세 조건(마이그레이션 경로·릴리스 노트·새 ADR, `docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:22-24`)을 완료 조건에 넣는다. 권장안은 다음과 같다. 세 경우의 재현 시험을 먼저 추가한다. 매니페스트의 pull 이력과 별개로, 후보 태그마다 태그 자신의 마지막 push 시각이 보존 기간보다 오래된 경우에만 삭제한다. 지금은 같은 태그·같은 다이제스트의 재전송이 태그에 남지 않으므로, 그 경우에도 push 시각이 기록되게 해야 한다(예: 태그의 `updated_at` 갱신). README의 조건 설명(`README.md:453`, `:468`)과 위 두 문서의 기대값도 함께 맞춘다. 잡이 후보를 고른 뒤 같은 태그가 다시 push되는 경합은 INT-07에서 다룬다.

### INT-05 — 태그 없는 매니페스트의 무유예 삭제 (CRITICAL, 결정 필요)

- **발생 조건**: 매니페스트에 태그가 하나도 없는 상태로 다음 GC 실행(30분 주기)을 맞는다. 경합과 무관하게 항상 일어난다. 두 경우가 있다.
  - 다이제스트 참조로만 push했다(`PUT /v2/<repo>/manifests/sha256:…`).
  - 태그를 다른 매니페스트로 옮겼다(같은 태그로 새 이미지를 push). 이전 매니페스트가 해당한다.
- **기술적 근거**: 참조가 다이제스트이면 태그를 만들지 않고 매니페스트만 저장한다(`app/services/manifest_processor.rb:27`, `:55`). 고아 매니페스트 정리는 시간 조건 없이 태그 없는 매니페스트를 모두 지운다(`app/jobs/cleanup_orphaned_blobs_job.rb:40-45`). 블롭에는 유예 1시간이 있지만 매니페스트에는 없다. 매니페스트 본문은 그 행의 `payload` 열에 있으므로(`app/models/manifest.rb:10`) 행을 지우면 본문도 서버에서 사라진다.
- **기존 문서와의 관계**: 이 정리는 문서화된 의도된 동작이다. README와 시험 계획이 "태그 없는 매니페스트를 지운다"고 적고(`README.md:452`, `:479`, `docs/qa-audit/TEST_PLAN.md:554`), 시험으로 고정되어 있다(`test/jobs/cleanup_orphaned_blobs_job_test.rb:141`). 다만 아래 영향은 어느 문서에도 없다.
- **재현 결과**:
  - 다이제스트 참조로 PUT → `201`. 곧바로 GC 실행 → 매니페스트 없음, `GET manifests/<digest>` → `404`.
  - `stable` 태그를 매니페스트 A에서 B로 옮긴 뒤 곧바로 GC 실행 → `GET manifests/<A의 digest>` → `404`.
  - 진행 중인 pull(순서를 끼워 넣음): `GET manifests/stable`(`200`)로 A를 받은 뒤 태그를 B로 옮기고 GC를 실행하니 A의 레이어는 남았다. 31분 뒤 GC를 한 번 더 실행하니 A의 레이어가 지워졌고 `GET blobs/<A의 레이어>` → `404`였다. 그 레이어의 마지막 조회가 1시간보다 오래된 경우다.
- **영향**: 서버가 201로 받은 매니페스트가 다음 GC 실행 때 사라진다. 정상 일정은 30분 주기이고(`config/recurring.yml:6-8`), 잡이 밀리거나 멈추면 그만큼 늦어진다. 본문이 서버에 남지 않으므로, 외부 백업이 없으면(아직 구현되지 않았다, OPS-05) 그 이미지를 가진 쪽에서 다시 push해야 되살릴 수 있고, 레이어 블롭도 참조가 없어지면 GC 대상이 된다. 이미지를 다이제스트로 고정해 pull하는 배포(`image@sha256:…`)는 태그가 옮겨 간 뒤 실패한다. 태그로만 push·pull하는 흐름은 태그가 옮겨 간 뒤에 시작한 pull이라면 영향이 없다. 다만 옮겨 가기 전에 이전 매니페스트를 받은 pull이 30분 넘게 이어지면, 아직 받지 않은 레이어가 그 사이에 지워져 pull이 실패할 수 있다(위 재현. 실제 클라이언트로는 확인하지 않았다).
- **심각도 근거**: 서버가 저장을 끝냈다고 응답한 매니페스트가 알림 없이 지워지고 백업 없이는 서버에서 되살릴 수 없으므로, INT-06과 같은 기준으로 데이터 손실(CRITICAL)로 분류했다. 태그가 없는 매니페스트만 해당한다는 점과 문서에 적힌 정리 동작이라는 점은 발생 조건이다.
- **권장 해결 방안**: 문서에 적힌 동작을 바꾸는 일이므로, 태그 없는 매니페스트를 얼마나 유지할지 소유자가 정한다. 결정 전에는 다이제스트 참조로만 push하지 않고, 다이제스트로 고정해 쓰는 이미지에는 옮기지 않는 태그(예: 버전 태그)를 하나 붙여 둔다. 태그가 하나라도 있는 매니페스트는 이 정리의 대상이 아니다. 다만 이 회피는 보존 정책을 켜지 않았을 때만 통한다. 보존 정책을 켠 환경에서는 그 태그도 매니페스트의 pull 이력에 따라 지워질 수 있고(INT-01, 태그 보호 정책의 대상인 태그는 제외), 그러면 매니페스트가 다시 정리 대상이 된다(`app/jobs/enforce_retention_policy_job.rb:13-34`). 그래서 INT-01의 회피(보존 정책을 켜지 않음)를 함께 지킨다. 최소안은 블롭과 같은 방식의 유예 시간을 두는 것이다. 유예 시간은 이전 매니페스트를 받은 pull이 레이어를 다 받을 때까지를 덮도록 잡는다. 유예는 매니페스트의 생성·수정 시각이 아니라 마지막 태그가 없어진 시점(태그 이동·태그 삭제)부터 센다. 태그를 옮길 때 이전 매니페스트의 시각은 갱신되지 않으므로(`app/services/manifest_processor.rb:124-137`), 매니페스트의 시각을 기준으로 삼으면 오래된 매니페스트는 태그가 옮겨 간 직후의 정리에서 바로 지워진다. 다이제스트로만 push한 매니페스트는 저장 시각부터 센다. 바꾸기로 하면 호환성이 깨지는 변경인지 먼저 판정하고(4.4절), 해당하면 ADR-0003의 세 조건(마이그레이션 경로·릴리스 노트·새 ADR, `docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:22-24`)을 완료 조건에 넣는다. 지금 동작을 유지한다면 README에 위 영향을 적는다. 정한 정책은 두 경우의 시험으로 고정한다. 유예를 두기로 하면, 오래된 매니페스트에서 태그를 옮긴 직후의 정리에서 그 매니페스트가 남는 시험을 더한다.

### INT-06 — 태그 참조 DELETE가 다른 태그까지 삭제 (CRITICAL, 결정 필요)

- **발생 조건**: `DELETE /v2/<repo>/manifests/<tag>`를 보낸다. 같은 매니페스트를 가리키는 다른 태그가 있다.
- **기술적 근거**: `find_manifest!`가 태그를 매니페스트로 바꾼 뒤(`app/controllers/v2/manifests_controller.rb:132-139`), `destroy`가 그 매니페스트의 태그 전부와 매니페스트를 지운다(`:59-90`).
- **규격과 기존 계약의 충돌**: OCI 배포 규격의 "Deleting tags" 절은 태그 참조 삭제를 태그 제거로 정의한다. 반면 기존 시험 계획은 지금 동작을 기대값으로 적는다(`docs/qa-audit/TEST_PLAN.md:93-100`, "태그 또는 다이제스트 참조 → 매니페스트 삭제, 태그 연쇄 삭제"). 영향은 아래처럼 크지만 지금 동작이 기록된 계약이므로, 어느 쪽을 따를지는 소유자 결정 사항이다. 기존 시험은 보호 태그일 때 409만 고정한다(`test/controllers/v2/manifests_controller_test.rb:292-299`).
- **재현 결과**: 같은 매니페스트에 `v1`과 `latest`를 붙인 뒤 `DELETE manifests/v1` → `202`, 남은 태그 `[]`, 남은 매니페스트 0.
- **영향**: 태그 하나만 지우려던 호출이 이미지와 다른 태그까지 지운다. 지워진 매니페스트 본문은 서버에 남지 않고(감사 기록 `TagEvent`에는 다이제스트만 남는다), 레이어 블롭은 참조가 없어지면 GC 대상이 된다. 외부 백업이 없으면(아직 구현되지 않았다, OPS-05) 복구 방법은 그 이미지를 가진 쪽에서 다시 push하는 것뿐이다. 같은 매니페스트의 태그 가운데 하나라도 보호 정책에 걸려 있으면 요청 전체가 409로 거부된다(`app/controllers/v2/manifests_controller.rb:62`).
- **심각도 근거**: 요청하지 않은 태그와 이미지가 지워지고 백업 없이는 서버에서 되살릴 수 없으므로 데이터 손실(CRITICAL)로 분류했다. 삭제 권한이 있는 사용자가 직접 보낸 삭제 요청에서만 일어난다는 점과 기존 계약에 적힌 동작이라는 점은 발생 조건이다.
- **권장 해결 방안**: 소유자가 결정한다. 결정 전에는 태그 하나만 지울 때 API의 태그 참조 DELETE 대신 웹 UI의 태그 삭제를 쓴다(그 태그만 지운다, `app/controllers/tags_controller.rb:11-24`). 규격을 따른다면 태그 참조 삭제는 그 태그만 지우고 `TagEvent`를 남기며, 마지막 태그가 지워져 태그가 없어진 매니페스트는 그때의 GC 정책(INT-05)을 따른다. 이 변경은 기존 계약을 바꾸는 호환성 파괴이므로, ADR-0003에 따라 마이그레이션 경로·릴리스 노트·새 ADR을 모두 완료 조건에 넣고(`docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:22-24`) 시험 계획의 기대값도 고친다. 지금 계약을 유지한다면 README와 Help에 이 동작을 적는다.

### QA-01 — `bin/ci`에 시험 단계 없음 (MEDIUM, 확인)

- **발생 조건**: push 전에 `bin/ci`를 돌려도 시험이 실행되지 않는다.
- **기술적 근거**: `config/ci.rb:3-12`의 단계는 설정·rubocop·bundler-audit·importmap audit·brakeman뿐이다. ADR-0001은 `bin/ci`가 "the test suite + seed verification"을 돌리는 유일한 전체 게이트라고 적고(`docs/decisions/ADR-0001-quality-gates-owned-by-precommit.md:39-41`), `docs/standards/TOOLS.md:65`도 `bin/rails test`와 `db:seed:replant`를 단계로 적는다. 커밋 훅은 파일 정리·비밀 탐지·rubocop을 돌리고 시험은 돌리지 않는다(`.pre-commit-config.yaml:20-35`, `docs/decisions/ADR-0001-quality-gates-owned-by-precommit.md:35-38`). GitHub CI는 없다(`docs/decisions/ADR-0001-quality-gates-owned-by-precommit.md:42-43`).
- **영향**: 시험 725건은 지금 모두 통과하지만, 이를 자동으로 확인하는 장치가 없다. 회귀가 push까지 걸러지지 않는다.
- **권장 해결 방안**: `config/ci.rb`에 `bin/rails test` 단계와 `TOOLS.md:65`가 적은 `RAILS_ENV=test bin/rails db:seed:replant` 단계를 추가한다. 일부러 뺀 것이라면 ADR-0001을 `/supersede`로 뒤집고 `TOOLS.md`를 맞춘다. Accepted ADR의 본문은 고치지 않는다.

### OPS-05 — 백업·디스크 감시·오류 수집 (HIGH, 기존 B18·H3·H8)

- **기술적 근거**: 세 항목 모두 기존 문서에 미완료로 있다(`docs/PRE_SERVER_REGISTRATION_TODO.md:439-461`, `:500-516`, `:598-624`). 설치 문서도 "자동 외부 백업이 없다"고 적는다(`docs/INSTALL.md:95-108`). ADR-0003은 이 목록을 실제 서버 배포마다의 게이트로 둔다(`docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:25-26`).
- **선행**: 백업 자체는 이 문서의 다른 항목에 기대지 않는다. 볼륨 전체를 같은 시점의 스냅샷으로 뜨거나, 업로드·삭제 요청·GC 잡을 모두 멈춘 채 블롭 폴더를 복사하면 언제든 할 수 있다(블롭 폴더를 복사하는 방식에서 DB는 기존 계획대로 온라인 백업으로 뜬다). 업로드를 멈추지 않고 블롭을 복사하는 방식만 INT-09의 코드 수정 뒤에 쓴다(아래 보완할 점). 기존 계획이 적은 선행은 한 곳만 빼고 그대로다. H13(SQLite 저널 모드 확인)은 자신이 B18의 선행이라고 적으면서 선행 칸에는 B18을 적어, 둘이 서로를 가리킨다(`docs/PRE_SERVER_REGISTRATION_TODO.md:690`, `:699`). 저널 모드 확인은 백업 도구 없이 할 수 있으므로 첫 백업 전에 하고, 스냅샷의 무결성 검사는 B18의 완료 기준에도 있으므로(`:458-460`) 첫 백업과 함께 한다. 온라인 백업에 WAL이 꼭 필요하다는 H13의 전제는 이 리뷰에서 검증하지 않았다(시험 환경의 저널 모드는 `wal`이었다). B18은 B4(`master.key` 준비)와 H1(볼륨 크기 산정)(`docs/PRE_SERVER_REGISTRATION_TODO.md:461`), H3와 H8은 D4(오류 수집 방식 결정)(`docs/PRE_SERVER_REGISTRATION_TODO.md:516`, `:624`)에 달려 있다.
- **순서에 대한 근거**: 백업 대상(SQLite 4개와 블롭)은 기존 계획에 이미 정해져 있어(`docs/PRE_SERVER_REGISTRATION_TODO.md:449-451`) 이 문서의 다른 항목을 기다릴 이유가 없다. 반대로 이 문서의 SEC-01(비정상 행 정리)과 INT-02(마이그레이션)는 운영 데이터를 바꾸므로 백업이 먼저 있어야 한다.
- **기존 계획에 보완할 점(확인)**: B18은 DB 4개를 온라인 백업한 뒤 블롭 폴더를 따로 복사하고, 블롭은 "내용 주소 방식이라 바뀌지 않으므로 운영 중에 복사해도 안전하다"고 적는다(`docs/PRE_SERVER_REGISTRATION_TODO.md:449-451`, 같은 설명이 `docs/INSTALL.md:102-105`). 이 전제는 두 곳에서 깨진다. 첫째, 블롭 파일은 삭제된다(GC `app/jobs/cleanup_orphaned_blobs_job.rb:28-37`, 블롭 직접 삭제 `app/controllers/v2/blobs_controller.rb:30-40`). DB 백업과 블롭 복사 사이에 삭제가 끼면, 백업된 DB가 참조하는 블롭이 복사본에 없을 수 있다. 둘째, INT-09를 고치기 전에는 게시된 블롭의 내용도 바뀔 수 있다. 존재 검사와 `File.rename` 사이에 게시된 블롭은 덮어써지기 때문이다(`app/services/blob_store.rb:17`, `:29`, INT-09의 게시 경합). 그러면 복사 시점에 따라 백업본의 블롭 내용이 이름(다이제스트)과 어긋날 수 있다. 복구 연습의 완료 기준인 "아는 이미지 하나의 pull 성공"(`docs/PRE_SERVER_REGISTRATION_TODO.md:455-456`)으로는 이런 누락과 어긋남을 찾지 못한다.
- **권장 해결 방안**: 기존 계획을 따르되 백업 절차에 위 조건을 보완한다. DB는 기존 계획대로 온라인 백업(`.backup`)으로 뜨고, 파일을 그대로 복사하지 않는다(`docs/INSTALL.md:102-103`). 업로드·삭제·GC를 멈춰도 조회 요청이 DB에 쓰기 때문에(`app/controllers/v2/manifests_controller.rb:144-157`, `app/controllers/v2/blobs_controller.rb:15`) 그 조건으로는 DB 쓰기가 멈추지 않는다. 여기서 보완하는 것은 블롭 폴더의 복사 조건이고, 방식은 둘로 나눈다. DB 백업을 시작할 때부터 블롭 복사가 끝날 때까지 업로드·삭제 요청·GC 잡을 모두 멈추는 방식은 INT-09와 상관없이 쓸 수 있다. 업로드를 멈추지 않고 블롭을 복사하는 방식은 INT-09의 코드 수정 뒤에만 쓰고, 그때도 같은 구간 동안 GC 잡과 삭제 요청은 멈춘다. 볼륨 전체를 같은 시점의 스냅샷으로 뜨는 방식은 이와 따로 쓸 수 있다. 복구 연습에서는 복구한 DB가 참조하는 블롭 파일이 모두 있는지와, 블롭 내용의 다이제스트가 이름과 같은지를 대조한다. 여기서 어긋난 블롭이 나오면 INT-09의 전수 검사 결과와 맞춰 본다. 순서는 이 문서에서 정한 대로, 다른 항목과 병행해 일찍 시작하고 실제 서버 등록 전에 끝낸다.

### OPS-01 — Thruster 기본 30초 제한 (HIGH, 확인)

- **발생 조건**: Thruster가 직접 받는 요청 본문의 수신이나 응답의 전송이 30초를 넘는다. 앞단 프록시가 본문을 버퍼링하지 않으면 클라이언트의 전송 시간이 그대로 여기에 걸린다. 예를 들어 100Mbps 회선에서 400MB 레이어는 30초를 넘긴다.
- **기술적 근거**:
  - 운영 이미지는 `./bin/thrust ./bin/rails server`로 뜬다(`Dockerfile:77`). Compose에서는 Caddy가 `app:80`(Thruster)으로 넘기고(`Caddyfile:21`), Kamal에서도 같은 이미지를 쓴다.
  - 번들된 Thruster 0.1.17의 README는 `HTTP_READ_TIMEOUT` 기본 30(클라이언트가 요청 헤더와 본문을 보내는 최대 시간), `HTTP_WRITE_TIMEOUT` 기본 30(클라이언트가 응답을 읽는 최대 시간)이라고 적는다.
  - 저장소 전체에 `HTTP_READ_TIMEOUT`·`HTTP_WRITE_TIMEOUT`·`HTTP_IDLE_TIMEOUT` 설정이 없다(`grep -rn` 결과 0건). `docker-compose.yml:21-24`와 `config/deploy.yml:40-56`의 환경 변수에도 없다.
  - 기존 계획 H11은 Nginx 시간 제한만 다루고 "kamal-proxy 경로는 추가 설정 없음"이라고 적었다(`docs/PRE_SERVER_REGISTRATION_TODO.md:664-665`). 같은 항목의 완료 기준("5분 넘는 업로드 성공", `:668-669`)을 실제로 돌리면 이 문제가 드러나지만, 조치 단계에는 Thruster가 없다. H10은 `MAX_REQUEST_BODY`만 다룬다(`:638-656`).
- **실측 결과**(Thruster 0.1.17 바이너리, 환경 변수 기본값, 가짜 상류 서버):
  - 3 MiB를 60 KiB/s로 업로드 → `30.002s`에 `curl: (52) Empty reply from server`(전송 1,843,200바이트).
  - 96 MiB를 2 MiB/s로 다운로드 → `32.5s`에 `curl: (18) end of response with 32275403 bytes missing`.
  - 속도 제한이 없는 3 MiB 업로드는 `201`로 성공(대조군).
- **확인하지 못한 범위**: 확인한 것은 Thruster 단독의 제한이다. 배포 경로 전체는 실측하지 않았다. Compose 경로는 Caddy가 요청 본문을 버퍼링 없이 넘기므로(`Caddyfile:17-21`의 주석과 설정) 클라이언트의 전송 시간이 그대로 Thruster에 걸린다고 판단한다. Kamal 경로는 kamal-proxy가 요청을 버퍼링하면 업로드에는 이 제한이 걸리지 않을 수 있다(OPS-02). 실제 Rails 앱과 Docker 클라이언트 조합에서의 재시도·이어받기 동작도 실측하지 않았다.
- **권장 해결 방안**: `HTTP_READ_TIMEOUT`과 `HTTP_WRITE_TIMEOUT`을 예상 최대 레이어 전송 시간보다 크게 잡는다(기존 결정 항목 D5 "예상 최대 이미지 크기"와 함께 정한다). 두 배포 경로가 같은 이미지를 쓰므로 `Dockerfile`의 `ENV`에 두면 한 곳에서 끝난다. 30초 넘게 걸리는 레이어의 push·pull 실측을 게이트로 둔다.

### OPS-02 — kamal-proxy 기본 버퍼링·응답 제한 (HIGH 추정, 의심)

- **발생 조건**: Kamal 경로로 배포하고 1GB를 넘는 레이어를 올리거나, 요청 하나가 30초를 넘는다.
- **기술적 근거**: 번들된 Kamal 2.10.1의 설정 문서(`lib/kamal/configuration/docs/proxy.yml`)는 "버퍼링은 기본으로 켜져 있고 요청 본문 상한은 1GB", "`response_timeout` 기본 30초"라고 적는다. `config/deploy.yml:23-25`의 `proxy:` 블록은 주석 상태이고, 기존 계획 B9는 `ssl`·`host`·`app_port`만 설정한다(`docs/PRE_SERVER_REGISTRATION_TODO.md:258-279`).
- **확인하지 못한 범위**: Kamal로 배포해 실측하지 않았다. `response_timeout`이 본문 전송 시간까지 포함하는지도 확인하지 않았다.
- **권장 해결 방안**: Kamal 경로에서 1GB 초과 레이어와 30초 초과 push를 실측한다. 막히면 `proxy.buffering`(요청 버퍼링 끄기 또는 상한 올리기)과 `proxy.response_timeout`을 설정하고 기존 계획 B9·H11에 반영한다.

### OPS-03 — 최신 Docker 기본 빌드와 415 (HIGH 추정, 의심)

- **발생 조건**: 이미지 저장소가 containerd 방식인 최신 Docker에서 기본 옵션으로 빌드해 push한다. 이때 빌드 증명(provenance)이 첨부되어 단일 플랫폼이어도 이미지 인덱스 형태로 올라갈 수 있다.
- **기술적 근거**: 이 레지스트리는 단일 매니페스트 두 종류만 받고 나머지는 415로 거부한다(`app/controllers/v2/manifests_controller.rb:6-9`, `:35-40`). 오류 문구와 Help, README는 `--platform linux/amd64`만 안내한다(`manifests_controller.rb:39`, `app/views/help/show.html.erb:152`, `README.md:281`).
- **확인하지 못한 범위**: 실제 push로 확인하지 않았다. 리뷰 장비의 Docker 29.1.3은 이미지 저장 방식이 기존 방식(`overlay2`)이라 조건을 만들 수 없었다. 클라이언트 버전·설정에 따라 다를 수 있다.
- **권장 해결 방안**: 최신 Docker 기본 설정으로 `docker build` 뒤 `docker push`를 실측한다. 거부되면 최소 조치로 오류 문구·Help·README에 증명 첨부를 끄는 옵션(`--provenance=false`) 안내를 추가한다. 인덱스 지원 여부는 기존 설계 결정(보류)을 유지하되 소유자 판단 사항으로 남긴다.

### INT-02 — 중복 레이어 매니페스트 push가 500 (HIGH, 확인)

- **발생 조건**: 매니페스트의 `layers`에 같은 다이제스트가 두 번 이상 있다. 이미지 규격상 허용되는 형태다. 내용이 같은 레이어가 반복되는 이미지에서만 생기므로 빈도는 낮다.
- **기술적 근거**: `layers` 표에 `(manifest_id, blob_id)` 유일 색인이 있고(`db/schema.rb:54`, `db/migrate/20260413030323_create_registry_tables.rb:53`), `create_layers!`는 레이어마다 `Layer.create!`를 호출한다(`app/services/manifest_processor.rb:110-118`). `ActiveRecord::RecordNotUnique`를 처리하는 `rescue_from`이 없다(`app/controllers/v2/base_controller.rb:9-28`). README는 이 유일 조건을 모델 설명에 적고 있고(`README.md:439`), 시험 계획도 같은 조건을 기대값으로 적는다(`docs/qa-audit/TEST_PLAN.md:637`).
- **재현 결과**: 같은 레이어를 두 번 넣은 매니페스트 PUT → `ActiveRecord::RecordNotUnique: UNIQUE constraint failed: layers.manifest_id, layers.blob_id`. 운영에서는 500이다.
- **권장 해결 방안**: 재현 시험을 먼저 추가하고, `(manifest_id, blob_id)` 유일 색인을 없애는 마이그레이션을 넣는다. `(manifest_id, position)` 유일 색인은 유지한다. 참조 수는 `Layer` 행 단위로 늘고 줄기 때문에 따로 고칠 것이 없다. 색인을 없애면 README의 모델 설명과 시험 계획의 기대값(`docs/qa-audit/TEST_PLAN.md:637`)이 틀려지므로, 둘을 함께 고치는 것을 완료 조건에 넣는다. Launch 단계이므로 스키마 변경을 릴리스 노트에 적고, 운영 적용 전에 백업(OPS-05)을 둔다.

### INT-03 — 이미 있는 블롭의 업로드 완료가 422 (HIGH, 확인)

- **발생 조건**: 클라이언트가 이미 `Blob` 행이 있는 다이제스트의 업로드를 완료한다. 두 경우가 있다.
  - 두 push가 같은 새 레이어를 겹쳐서 올린다. 둘 다 존재 확인에서 "없음"을 받고 업로드를 시작한 뒤, 늦게 끝난 쪽이 해당한다. 같은 기반 이미지를 쓰는 여러 이미지를 CI가 동시에 push할 때 생길 수 있다.
  - 존재 확인(HEAD) 없이 바로 올리는 클라이언트를 쓴다.
- **기술적 근거**: 업로드 완료의 두 경로가 `Blob.create_or_find_by!(digest: …)`를 쓴다(`app/controllers/v2/blob_uploads_controller.rb:53-56`, `:128-131`). 이 메서드는 먼저 `create!`를 시도하는데, `Blob`에 `validates :digest, uniqueness: true`가 있어(`app/models/blob.rb:5`) 행이 이미 있으면 유일 색인 충돌(`RecordNotUnique`)이 아니라 검증 실패(`RecordInvalid`)가 난다. `create_or_find_by!`가 되찾는 예외는 `RecordNotUnique`뿐이다. 파일 쪽은 `BlobStore#put`이 이미 있으면 그대로 돌아오므로(`app/services/blob_store.rb:15-17`) 문제가 없다.
- **기존 문서와의 관계**: 시험 계획은 이 경우의 기대값을 "멱등 201"로 적는다(`docs/qa-audit/TEST_PLAN.md:148`). 그런데 이를 고정한 시험이 없고, 통합 시험의 주석은 "클라이언트는 이미 아는 블롭을 다시 확정하지 않는다"는 가정으로 이 경로를 검사하지 않는다(`test/integration/blob_reference_touch_test.rb:72-77`).
- **재현 결과**:
  - 같은 내용을 두 번 monolithic 업로드 → 첫 번째 `201`, 두 번째 `422`(`text/html` 오류 화면, 레지스트리 오류 형식이 아님).
  - 청크 업로드 완료(`PUT …?digest=`) → `422`, `blob_uploads` 행이 남음.
  - `Blob.create_or_find_by!`를 직접 호출 → `ActiveRecord::RecordInvalid: Validation failed: Digest has already been taken`.
  - 2시간 전에 만들어진 미참조 블롭을 다시 올린 경우: `422`이고 `updated_at`이 그대로다. 직후 GC가 그 블롭을 지웠고, 이어진 매니페스트 PUT은 `400`(`layer blob not found`)이었다.
- **확인하지 못한 범위**: Docker 클라이언트가 422를 받은 뒤 재시도로 회복하는지는 확인하지 않았다. 서버가 정상 요청에 422를 돌려준다는 점은 확인했다.
- **권장 해결 방안**: 재현 시험을 먼저 추가한다. 업로드 완료에서 블롭 행이 이미 있으면 그 행을 그대로 쓰고 201을 돌려준다. 이때 기존 행의 `updated_at`을 갱신해, 다시 올린 블롭이 GC 유예(`app/jobs/cleanup_orphaned_blobs_job.rb:6-13`의 주석이 적은 "re-finalized" 경우)와 SEC-02의 유예 조건으로 보호되게 한다.

### INT-08 — 새 저장소의 첫 쓰기 요청이 겹치면 진 쪽이 422 (HIGH, 확인)

- **발생 조건**: 아직 없는 저장소 이름으로 쓰기 요청(업로드 시작 POST나 매니페스트 PUT) 두 개 이상이 동시에 들어온다. 새 저장소에 처음 push하면서 클라이언트가 레이어 여러 개의 업로드를 동시에 시작할 때 해당한다.
- **기술적 근거**: 저장소를 만드는 두 경로는 `Repository.find_or_create_by!`를 부르고 `ActiveRecord::RecordNotUnique`만 되찾는다(`app/controllers/v2/blob_uploads_controller.rb:82-93`, `app/controllers/v2/manifests_controller.rb:106-115`). 그런데 `Repository`에는 `validates :name, uniqueness: true`가 있어(`app/models/repository.rb:16`), 늦은 쪽의 `create!`는 유일 색인 충돌이 아니라 검증 실패(`RecordInvalid`)로 끝난다. INT-03과 같은 원인이다. `RecordInvalid`를 처리하는 `rescue_from`은 없다(`app/controllers/v2/base_controller.rb:9-28`).
- **기존 시험과의 관계**: 코드 주석은 진 쪽이 `RecordNotUnique`를 받는다고 적는다(`app/controllers/v2/blob_uploads_controller.rb:78-81`). 기존 시험도 그 예외를 일부러 일으키는 방식으로 경합을 흉내 낸다(`test/controllers/v2/blob_uploads_controller_test.rb:278-298`). 검증 실패로 지는 경우를 다룬 시험은 없다.
- **재현 결과**:
  - 실제 동시 실행(모델 수준): DB 연결이 서로 다른 스레드 4개가 같은 새 이름으로 `Repository.find_or_create_by!`를 동시에 부르기를 60번 반복했다. 성공 60건, `ActiveRecord::RecordInvalid` 180건, `RecordNotUnique` 0건이었다. 진 쪽은 모두 검증 실패였다.
  - 요청 수준(진 쪽의 첫 조회가 빗나가도록 순서를 끼워 넣음): 업로드 시작 POST와 매니페스트 PUT 모두 `422`(`text/html` 오류 화면)였다. 끼워 넣지 않은 대조군은 `202`였다.
- **확인하지 못한 범위**: 실제 Docker 클라이언트의 첫 push에서 요청이 얼마나 자주 겹치는지, 422를 받은 뒤 재시도로 회복하는지는 확인하지 않았다.
- **영향**: 새 저장소의 첫 push에서 일부 요청이 레지스트리 오류 형식이 아닌 422로 실패할 수 있다. 진 쪽은 아무것도 만들지 못하고 끝나므로, 쓰기 권한 검사를 건너뛰는 일은 없다.
- **권장 해결 방안**: 실제 동시 생성의 재현 시험을 먼저 추가한다. 검증 실패로 진 경우에도 기존 저장소를 다시 조회하고, 지금의 `RecordNotUnique` 경로와 똑같이 쓰기 권한을 다시 검사한다. INT-03과 원인이 같으므로 함께 고친다.

### INT-04 — 1시간 고정 기준이 진행 중인 push의 데이터를 지움 (HIGH, 확인, 일부 기존 H5)

- **발생 조건**: push 하나에서 아래 두 시간 가운데 하나가 1시간을 넘는다. 요청 하나의 시간 제한(OPS-01의 30초)과는 별개의 제한이다.
  - (가) 업로드 세션: 세션 하나의 전체 시간이 시작부터 1시간을 넘는다. 30초 안에 끝나는 청크 요청을 여러 번 보내는 세션은 지금도 해당할 수 있다. 한 번의 긴 요청으로 올리는 경우는 지금은 OPS-01의 30초에 먼저 걸릴 수 있고(앞단이 본문을 버퍼링하지 않는 경로), 그 제한이 풀리면 이 1시간에 걸린다.
  - (나) 미참조 블롭: 레이어 업로드를 마친 뒤 매니페스트 PUT까지 1시간을 넘는다. 레이어가 여러 개인 큰 이미지에서 먼저 끝난 레이어가 해당한다.
- **기술적 근거 (가)**: 세션을 만들 때 `startedat` 파일에 시작 시각을 한 번 적고(`app/services/blob_store.rb:55-59`), 정리는 이 값이 1시간보다 오래되면 폴더를 통째로 지운다(`:90-108`, `app/jobs/cleanup_orphaned_blobs_job.rb:18`). 청크를 받는 경로는 `startedat`을 갱신하지 않는다(`app/controllers/v2/blob_uploads_controller.rb:29-35`, `blob_store.rb:61-69`). 따라서 마지막 활동과 무관하게 시작 후 1시간이 지난 세션은 다음 정리(30분 주기) 때 데이터가 지워진다. 한 번의 긴 요청도 마찬가지다. Puma는 기본 설정(`queue_requests`, `config/puma.rb`에 변경 없음)에서 요청 본문을 다 받은 뒤에 앱을 부르므로, 전송 중에 폴더가 지워지면 전송이 끝난 뒤 `append_upload`의 `File.open`이 실패한다(`blob_store.rb:61-63`, 코드로 판단).
- **기술적 근거 (나)**: 블롭 GC는 참조 수가 0 이하이고 `updated_at`이 1시간보다 오래된 블롭을 지운다(`app/jobs/cleanup_orphaned_blobs_job.rb:13`, `:28-37`). 코드 주석은 이 유예를 진행 중인 push를 지키는 장치로 설명하고, 시간을 업로드 세션 정리와 같게 맞췄다고 적는다(`app/jobs/cleanup_orphaned_blobs_job.rb:6-13`). 레이어는 매니페스트가 저장될 때까지 미참조 상태이므로, 올린 뒤 1시간이 지나면 push가 진행 중이어도 지워진다.
- **기존 문서와의 관계**: 시험 계획은 "1시간이 지난 업로드 세션을 정리한다"를 기대값으로 적는다(`docs/qa-audit/TEST_PLAN.md:554`). 기준이 시작 시각이라는 점과 진행 중인 세션은 다루지 않는다. 기존 계획 H5는 만료된 세션의 `blob_uploads` 행이 남는 문제만 다루고, 행의 `created_at`을 기준으로 함께 지우라고 적는다(`docs/PRE_SERVER_REGISTRATION_TODO.md:539-557`). 이 기준도 시작 시각이라 진행 중인 업로드를 지우는 문제는 그대로 남는다. 행을 지우는 코드는 완료·취소 경로뿐이어서(`blob_uploads_controller.rb:58`, `:69`), 다이제스트 불일치나 INT-03의 422로 완료가 실패한 세션도 행이 남는다.
- **재현 결과**:
  - (가) 세션 시작 → 50분 뒤 첫 청크 PATCH(`202`) → 61분 시점(마지막 청크 11분 뒤)에 GC 실행 → 업로드 폴더 없음. 이어진 PATCH와 완료 PUT → `Errno::ENOENT`(운영에서는 500).
  - (가) 세션을 열고 2시간 뒤 시각으로 GC 실행 → 폴더 없음, `blob_uploads` 행 있음.
  - (나) 레이어 업로드(`201`) → 61분 뒤 GC 실행 → 블롭 행과 파일 없음 → 이어진 매니페스트 PUT → `400 MANIFEST_INVALID`(`layer blob not found`).
- **확인하지 못한 범위**: Docker 클라이언트가 이 실패 뒤 재시도로 회복하는지는 확인하지 않았다. 서버가 진행 중인 push의 데이터를 지운다는 점은 확인했다.
- **심각도 근거**: 지워지는 것은 아직 이미지로 저장이 끝나지 않은 업로드 데이터와 미참조 레이어다. push는 실패로 드러나고 원본은 클라이언트에 있으므로, 데이터 손실(CRITICAL)이 아니라 기능 오류(HIGH)로 분류했다.
- **권장 해결 방안**: 재현 시험을 먼저 추가한다.
  - (가) 정리 기준을 시작 시각이 아니라 마지막 활동 시각(예: `data` 파일의 수정 시각)으로 바꾸고, 행과 폴더를 같은 기준으로 함께 지운다. 기준만 바꿔서는 "정리가 대상을 고른 직후 청크가 도착하는" 순간을 막지 못하므로, 삭제 직전에 활동 시각을 다시 확인하고 청크 수신과 정리가 겹치지 않게 하는 방법(예: 세션 행 잠금)을 함께 정한다. 전송 중인 요청은 본문이 다 도착하기 전에는 앱이 기록하는 활동 시각에 잡히지 않는다. 그래서 기준 시간을 T, 클라이언트가 요청을 보내기 시작한 때부터 앱이 본문을 받을 때까지 걸릴 수 있는 최대 시간을 R이라 하면, 보호되는 것은 마지막 활동 뒤 T − R 안에 시작한 요청뿐이다. R은 배포 경로마다 다르다. Thruster가 클라이언트의 전송을 직접 받는 경로(본문을 버퍼링 없이 넘기는 Compose 경로)에서는 OPS-01에서 정하는 `HTTP_READ_TIMEOUT`이 R을 제한한다. 앞단 프록시가 본문을 먼저 버퍼링하는 경로(Kamal 경로의 kamal-proxy, OPS-02)에서는 클라이언트의 전송 시간이 Thruster의 제한에 잡히지 않으므로, 그 프록시의 제한과 대기 시간까지 합친 상한을 OPS-02의 실측으로 확인한 뒤 R을 정한다. T를 R보다 길게 잡는 것만으로는 그보다 늦게 시작한 요청을 지키지 못한다(예: T가 1시간, R이 30초일 때 마지막 활동 59분 59초 뒤에 시작한 전송). 클라이언트에 보장할 유휴 시간(T − R)을 먼저 정하고 거기에 R을 더해 T를 고른다. 그보다 늦게 시작한 요청은 보호 대상이 아니다. 앱은 본문이 다 도착한 뒤에야 요청을 보므로 요청이 언제 시작됐는지 알 수 없고, 결과는 도착 시점에 정리 잡이 그 세션을 이미 지웠는지에 따라 갈린다. 지우기 전에 도착하면 정상 처리되고 활동 시각이 갱신된다. 지운 뒤에 도착하면 404(`BLOB_UPLOAD_UNKNOWN`)를 받아야 한다. 행이 없는 세션에 온 요청은 지금도 404를 받으므로(`app/controllers/v2/blob_uploads_controller.rb:104-108`, `app/controllers/v2/base_controller.rb:10`), 행과 폴더를 함께 지우고 청크 수신과 정리가 겹치지 않게 하면 두 결과 가운데 하나가 된다. 완료 기준은 늦은 요청이 모두 404가 되는 것이 아니라, 500이 나지 않고 행과 폴더 가운데 하나만 남는 상태가 없는 것이다. 시험 기준은 네 가지다: 1시간 넘게 이어지는 여러 청크 세션, 한 번의 긴 요청, 전송 중에 정리 잡이 도는 경우, 만료 직전에 시작한 전송이 정리와 겹치는 경우(응답이 202이거나 404이고, 500이 아니며 행과 폴더의 상태가 일치한다).
  - (나) 블롭 유예 시간을 허용할 최대 push 시간(레이어 업로드 완료부터 매니페스트 PUT까지)에 맞춰 정한다. 유예를 늘리면 미참조 블롭의 회수가 그만큼 늦어지므로 값은 소유자가 정한다(기존 결정 항목 D5 "예상 최대 이미지 크기"와 함께).
  - 기존 계획 H5는 이 기준으로 고쳐 적는다(DOC-04).

### SEC-02 — 다른 저장소 경로로 미참조 블롭 삭제 (HIGH, 확인)

- **발생 조건**: 삭제 권한이 있는 저장소를 하나라도 가진 사용자(자기 저장소를 처음 push해 만든 사용자 포함)가, 아직 어떤 매니페스트도 참조하지 않는 블롭의 다이제스트를 알고 `DELETE /v2/<자기 저장소>/blobs/<digest>`를 보낸다.
- **기술적 근거**: 삭제 권한은 경로의 저장소로 확인하지만(`app/controllers/v2/blobs_controller.rb:51-54`), 블롭은 전역에서 찾는다(`:31`). 참조 중인 블롭은 막지만(`:33-36`), 업로드는 끝났고 매니페스트 PUT은 아직인 블롭은 미참조 상태다. GC에는 이런 블롭을 지키는 유예 1시간이 있지만(`app/jobs/cleanup_orphaned_blobs_job.rb:13`, `:29`) 이 경로에는 없다. 시험 계획의 블롭 삭제 절(`docs/qa-audit/TEST_PLAN.md:118-128`)은 진행 중인 블롭의 경우를 다루지 않는다.
- **재현 결과**: 사용자 A가 레이어를 올린 뒤, 사용자 B가 자기 저장소 경로로 DELETE → `202`, 파일 삭제됨. 이어진 A의 매니페스트 PUT → `400 MANIFEST_INVALID`(`layer blob not found`).
- **영향**: 다른 사용자의 진행 중 push를 실패시킬 수 있다. 이미 매니페스트가 참조하는 블롭의 삭제 요청은 거부된다(`app/controllers/v2/blobs_controller.rb:33-36`). 다만 이 참조 검사와 삭제 사이에 매니페스트 PUT이 끼어드는 경우는 막지 못하고, 그때는 저장된 이미지의 레이어 파일이 없어진다(INT-07에서 다룬다).
- **심각도 근거**: 진행 중인 push가 실패로 드러나는 경우이므로 INT-04와 같은 기준으로 HIGH다. 저장된 이미지가 손상되는 교차 경우는 INT-07(CRITICAL 추정)에 따로 두었다.
- **권장 해결 방안**: 블롭 직접 삭제에 GC와 같은 유예 조건(`updated_at`이 유예 시간보다 오래됨)을 적용한다. 이것은 완화책이다. 유예는 마지막 갱신에서 정해진 시간 동안만 보호하므로, 레이어를 올린 뒤 매니페스트 PUT까지 그 시간을 넘기는 push는 직접 삭제에서도 GC에서도 보호되지 않는다(INT-04의 (나)). 그래서 유예 시간 값은 INT-04에서 정한 값을 함께 쓴다. 이 조건은 `updated_at`이 "마지막 사용 시각"일 때만 뜻이 있으므로, 재업로드 때 그 값을 갱신하는 INT-03을 먼저 고친다. 회귀 시험은 두 가지를 직접 삭제와 GC 양쪽에 둔다: 오래된 미참조 블롭을 다시 올린 직후, 그리고 유예 시간 안에서 레이어 업로드와 매니페스트 PUT 사이가 긴 push.
- **읽기 쪽의 같은 구조(기록, 기존 결정 D7·D3에 달림)**: 블롭 조회도 경로의 저장소가 있는지만 확인하고 블롭은 전역에서 찾는다(`app/controllers/v2/blobs_controller.rb:5-10`). 저장소 X에 올리고 아직 어떤 매니페스트도 참조하지 않는 블롭을, 인증 없이 저장소 Y의 경로로 조회하니 `200`으로 내용이 나왔다(익명 pull이 켜진 기본 설정). 다이제스트를 알아야 하고, 지금은 읽기 권한이 모든 저장소에 허용되므로(`app/controllers/concerns/repository_authorization.rb:23`, D7) 현재 정책 안에서 새로 드러나는 것은 매니페스트에 연결되기 전의 업로드 블롭뿐이다. 그것까지 공개 범위로 볼지는 정해져 있지 않다. 저장소별 읽기 제한을 넣기로 하면 이 조회가 다른 저장소 경로를 통한 우회 통로가 되므로, D7을 정할 때 블롭 조회를 그 저장소가 참조하는 블롭으로 한정할지 함께 정한다. 새 항목으로 세지 않았다.

### INT-11 — 트랜잭션 없는 삭제·정리 경로: 중간 실패 때 참조 수와 삭제 이력이 어긋남 (MEDIUM, 확인)

- **발생 조건**: 아래 세 경로 가운데 하나가 첫 쓰기를 한 뒤, 둘째 쓰기를 하기 전에 예외가 나거나 프로세스가 멈춘다. 동시 실행은 필요 없다.
- **기술적 근거**:
  - 고아 매니페스트 정리(GC 잡의 두 번째 단계)는 매니페스트마다 레이어의 참조 수를 하나씩 줄이고(`app/jobs/cleanup_orphaned_blobs_job.rb:42`), 그다음에 `destroy!`를 부른다(`:43`). 중간에 멈추면 감소만 남고 매니페스트는 그대로여서, 다음 실행(30분 주기)이 같은 매니페스트의 참조 수를 다시 줄인다. `destroy!`가 실패하는 경로는 코드에 하나 있다. 정리 대상을 조회한 뒤에 그 매니페스트에 태그가 붙으면, `dependent: :nullify`(`app/models/manifest.rb:3`)와 `tags.manifest_id`의 NOT NULL(`db/schema.rb:152`)이 부딪혀 예외가 난다(같은 예외를 V2 삭제 경로에서 확인했다, INT-07). 이때 매니페스트는 태그가 붙은 채 남고, 그 레이어의 참조 수는 실제보다 1씩 적다.
  - 웹 UI의 태그 삭제는 삭제 이력(`TagEvent`)을 먼저 만들고, 그다음에 태그를 지운다(`app/controllers/tags_controller.rb:14-23`). 보존 잡도 같은 순서다(`app/jobs/enforce_retention_policy_job.rb:25-33`). 중간에 멈추면 태그는 남았는데 삭제 이력이 남고, 다시 지우면 이력이 한 건 더 생긴다. README는 이 이력을 태그의 생성·변경·삭제를 남기는 감사 기록으로 적는다(`README.md:46`).
  - 세 경로 모두 두 쓰기를 묶는 트랜잭션이 없다. 같은 종류의 일을 하는 V2 매니페스트 삭제와 저장소 삭제는 트랜잭션 안에 있고, 중간 실패가 참조 수를 흘리거나 이력만 남기지 않게 한다는 이유를 주석으로 적어 두었다(`app/controllers/v2/manifests_controller.rb:64-87`, `app/controllers/repositories_controller.rb:40-49`).
- **재현 결과(실패를 끼워 넣음)**:
  - 고아 매니페스트 정리: 레이어 2개를 가진 매니페스트를 고아로 만든 뒤, 정리 잡이 참조 수를 줄인 직후의 `destroy!`가 한 번 실패하도록 했다. 첫 실행은 예외로 끝났고, 두 레이어의 참조 수는 `1`에서 `0`이 됐으며 고아 매니페스트는 남았다. 다시 실행하니 정리는 끝났지만 두 레이어의 참조 수가 `-1`이 됐다.
  - 웹 UI의 태그 삭제: 이력을 적은 직후의 태그 삭제가 한 번 실패하도록 했다. 요청은 예외로 끝났고(운영에서는 500), 태그는 남았으며 삭제 이력이 1건 생겼다. 다시 삭제하니 `302`로 지워졌고 삭제 이력은 2건이 됐다.
  - 보존 잡: 같은 방식으로 첫 실행은 예외로 끝났고, 태그는 남았으며 삭제 이력이 1건 생겼다. 다시 실행하니 태그가 지워졌고 삭제 이력은 2건이 됐다.
- **영향**: 참조 수의 어긋남만으로 블롭이 잘못 지워지지는 않는다. GC는 참조 수가 0 이하인 블롭을 후보로 삼되, 실제 참조가 있으면 건너뛰기 때문이다(`app/jobs/cleanup_orphaned_blobs_job.rb:24-33`, `app/models/blob.rb:12-14`). 남는 것은 `references_count`가 실제 참조와 어긋나는 것이다. 참조가 살아 있는데 참조 수가 0 이하인 블롭은 GC가 돌 때마다 후보로 올라와 실제 참조 조회를 거친다. 태그 이력에는 지워지지 않은 태그의 삭제 기록이나 한 번의 삭제에 대한 기록 두 건이 남아, 태그가 언제 누구에 의해 지워졌는지를 잘못 읽게 된다.
- **심각도 근거**: 저장된 이미지와 태그가 없어지지 않고, 참조 수와 감사 기록의 정합성 그리고 GC의 불필요한 조회에 그치므로 3절의 기준에 따라 MEDIUM이다.
- **권장 해결 방안**: 재현 시험을 먼저 추가한다. 정리는 `destroy!`가 한 번 실패한 뒤 다시 실행해도 참조 수가 실제 `Layer` 행 수와 같아야 하고, 태그 삭제는 실패하면 삭제 이력도 남지 않아야 한다. 그다음 세 경로 각각 두 쓰기를 한 트랜잭션으로 묶는다. V2 매니페스트 삭제와 같은 방식이다. INT-07의 동시 재현 결과를 기다리지 않는다. INT-07의 수정(저장소 잠금과 대상 재확인)은 이 트랜잭션 위에 얹는다. 같은 함수의 기준을 정하는 INT-05(고아 매니페스트 정리)와 INT-01(보존 잡) 뒤에 한다.

### INT-07 — GC·삭제·보존 잡 경합 (CRITICAL 추정, 의심)

- **코드로 확인한 사실**:
  - push는 저장소 잠금 밖에서 블롭 파일의 존재를 검사하고(`app/services/manifest_processor.rb:10-16`), 잠금 안에서 레이어 참조를 만든다(`:33`, `:110-118`). 이때 블롭 행이 없으면 `find_or_create_by!`로 다시 만든다(`:111-114`).
  - 블롭 삭제는 두 경로 모두 참조 검사 뒤에 잠금 없이 파일과 행을 지운다. GC는 `reload` 뒤 참조 수와 실제 참조만 다시 보고 `updated_at`은 다시 보지 않는다(`app/jobs/cleanup_orphaned_blobs_job.rb:31-36`). 직접 삭제도 같은 구조다(`app/controllers/v2/blobs_controller.rb:31-39`).
  - 블롭 조회(HEAD·GET)는 `touch`로 `updated_at`을 갱신해 유예를 늘린다(`app/controllers/v2/blobs_controller.rb:15`). GC가 후보를 고른 뒤에 이 갱신이 성공해도 GC는 `updated_at`을 다시 보지 않으므로 삭제가 이어진다. 마운트도 같은 갱신을 한다(`app/controllers/v2/blob_uploads_controller.rb:151-155`). 다만 마운트는 원본 저장소의 매니페스트가 그 블롭을 참조할 때만 성공하고 GC는 참조된 블롭을 건너뛰므로(`app/jobs/cleanup_orphaned_blobs_job.rb:33`), 그 매니페스트가 같은 때에 지워지는 경우에만 해당한다.
  - 고아 매니페스트 정리는 대상을 조회한 뒤 잠금 없이 참조 수를 줄이고 매니페스트를 지운다(`app/jobs/cleanup_orphaned_blobs_job.rb:40-45`). 두 동작을 묶는 트랜잭션도 없다. 그 때문에 중간 실패 때 참조 수가 어긋나는 것은 동시 실행 없이도 확인된 결함이어서 INT-11로 따로 적었다. 여기서는 정리와 push가 겹치는 경우를 다룬다.
  - `Manifest`의 `has_many :tags, dependent: :nullify`(`app/models/manifest.rb:3`)는 `tags.manifest_id`의 NOT NULL(`db/schema.rb:152`)과 맞지 않는다. 정리 대상 조회와 삭제 사이에 그 매니페스트에 태그가 붙으면 예외가 난다(이미 줄인 참조 수는 남는다, INT-11).
  - V2 매니페스트 삭제는 매니페스트의 태그를 읽어 보호 여부를 검사한 뒤(`app/controllers/v2/manifests_controller.rb:60-62`), 잠금 없이 트랜잭션을 열어 읽어 둔 태그와 매니페스트를 지운다(`:67-87`). 검사와 삭제 사이에 같은 매니페스트에 새로 붙은 태그는 보호 검사도 태그 삭제도 거치지 않는다. 다만 매니페스트를 지울 때 남은 태그의 `manifest_id`를 비우려다 위의 NOT NULL에 걸려 예외가 나고, 트랜잭션 전체가 되돌려진다.
  - 보존 잡은 후보를 조회한 뒤 잠금 없이 태그를 지운다(`app/jobs/enforce_retention_policy_job.rb:17-34`). push는 저장소 잠금 안에서 태그를 바꾸지만(`app/services/manifest_processor.rb:33`) 보존 잡은 그 잠금을 쓰지 않는다. 후보 판정과 삭제 사이에 같은 태그가 다시 push되면 새로 올린 태그가 지워질 수 있다. 삭제 이력 기록과 태그 삭제가 한 트랜잭션이 아닌 점은 웹 UI의 태그 삭제와 함께 INT-11에 적었다.
  - 웹 UI의 태그 삭제도 태그를 읽은 뒤 잠금 없이 지운다(`app/controllers/tags_controller.rb:3`, `:11-23`, `:42-44`). 읽기와 삭제 사이에 같은 태그가 새 매니페스트로 옮겨지면(`app/services/manifest_processor.rb:124-137`) 방금 push된 태그가 지워진다.
- **순서를 끼워 넣은 시험 결과**: push의 존재 검사 직후에 블롭 삭제가 끝나도록 순서를 강제했다. 직접 삭제(`202`)를 끼운 경우와 GC 실행(블롭이 미참조이고 유예가 지난 상태)을 끼운 경우 모두 결과가 같았다. 매니페스트는 저장되고(`GET manifests/v1` → `200`) 레이어의 블롭 행은 다시 만들어졌지만 파일은 없었다(`GET blobs/<digest>` → `404`). 곧 push는 성공으로 끝나고 pull할 수 없는 이미지가 남는다.
- **순서를 끼워 넣은 시험 결과(유예 갱신)**: GC가 후보(미참조이고 유예가 지난 블롭)를 고른 직후에 같은 블롭의 `HEAD`가 끝나도록 순서를 강제했다. `HEAD` → `200`이고 `updated_at`이 갱신됐다. 그런데도 GC는 블롭 행과 파일을 지웠고, 이어진 매니페스트 PUT → `400 MANIFEST_INVALID`(`layer blob not found`). 같은 `HEAD`를 GC 시작 전에 보낸 대조 실행에서는 블롭이 남았다. "있음" 응답을 받은 클라이언트는 그 레이어를 다시 올리지 않으므로 push가 실패한다.
- **순서를 끼워 넣은 시험 결과(웹 태그 삭제)**: 웹 삭제 요청이 `stable` 태그를 읽은 직후에 같은 태그로 새 이미지를 push했다(`201`). 웹 삭제는 그대로 끝났고(`302`) `stable` 태그가 없어졌다. 새 매니페스트는 태그 없이 남았다가 이어진 GC에서 지워졌다. 곧 방금 push가 성공한 이미지가 사라진다.
- **순서를 끼워 넣은 시험 결과(V2 매니페스트 삭제)**: 삭제 요청이 보호 검사를 지난 직후에 같은 이미지를 다른 태그(`other`)로 push했다(`201`). 삭제는 `ActiveRecord::NotNullViolation`으로 끝났고(운영에서는 500), 매니페스트와 두 태그는 남았으며 삭제 이벤트와 참조 수 감소도 되돌려졌다. 붙는 태그가 보호 대상 이름인 경우도 결과가 같았다. 지금은 보호 대상 이름의 새 태그를 push로 만들 수 없어(`409`, TAG-01) 태그 행을 직접 만들어 흉내 냈는데, 삭제는 같은 예외로 끝났고 보호 태그는 남았다. 곧 이 교차는 보호 태그가 지워지는 것이 아니라 삭제 요청이 500으로 실패하는 것으로 드러난다. 보호 태그를 지켜 주는 것은 다시 하는 검사가 아니라 `dependent: :nullify`와 NOT NULL의 불일치다.
- **확인하지 못한 범위**: 실제 동시 요청에서 이 순서가 생기는지는 재현하지 않았다. 잡에는 동시 실행 제한(`limits_concurrency`)이 없어(`app/jobs/cleanup_orphaned_blobs_job.rb:1-2`, `app/jobs/enforce_retention_policy_job.rb:1-2`), 한 번의 실행이 다음 일정까지 끝나지 않으면 같은 잡이 겹쳐 돌 수 있다고 판단하지만 이것도 확인하지 않았다. 창은 좁다. 앞의 교차는 존재 검사와 참조 생성 사이이고, 유예 갱신의 교차는 GC가 후보 묶음(100개씩, `app/jobs/cleanup_orphaned_blobs_job.rb:4`, `:28-30`)을 조회한 때부터 그 블롭을 지울 때까지다. 고아 매니페스트 정리와 보존 잡의 경합은 코드 읽기로만 판단했다. 코드 주석은 계수 어긋남을 `referenced?` 검사로 막는다고 적는다(`app/jobs/cleanup_orphaned_blobs_job.rb:24-27`).
- **심각도 근거**: 일어나면 성공으로 응답한 이미지가 손상되거나 방금 올린 태그가 지워지므로, 3절의 기준에 따라 CRITICAL로 추정했다. 실제 동시 발생은 확인하지 못해 의심으로 둔다. 유예 갱신과 GC의 교차는 push가 실패로 드러나는 경우여서 그것만으로는 HIGH에 해당하고, 묶음의 심각도는 가장 높은 것을 따랐다. V2 매니페스트 삭제와 태그 추가의 교차는 삭제 요청이 500으로 실패할 뿐 데이터는 남고, 다시 보내면 새 태그까지 검사해 처리되므로 그것만으로는 MEDIUM에 해당한다.
- **권장 해결 방안**: 먼저 실제 동시 요청으로 재현한다. 이 확인은 다른 항목을 기다리지 않고 일찍 시작한다. 확인되면 push는 저장소 잠금 안에서 블롭 존재를 다시 확인하고, 블롭 삭제(GC·직접 삭제)는 참조 검사와 삭제가 push의 참조 생성과 겹치지 않게 한다. 고아 매니페스트 정리는 INT-11에서 묶은 트랜잭션에 저장소 잠금을 더해, 그 안에서 대상을 다시 확인한 뒤 수행한다. 보존 잡과 웹 UI의 태그 삭제도 INT-11에서 묶은 트랜잭션 위에 아래의 재확인을 얹는다. 블롭 GC는 `reload` 뒤 유예 조건도 다시 본다. 다시 보는 것만으로는 재확인 직후에 들어온 갱신과 삭제가 겹치는 순간이 남으므로, 유예 갱신(`touch`)과 삭제가 서로 겹치지 않게 한다(갱신이 먼저면 삭제하지 않고, 삭제가 먼저면 조회가 404를 받는다). 유예가 막 끝난 블롭의 조회와 GC가 교차하는 경우를 완료 시험에 넣는다. 보존 잡은 삭제 직전에 저장소 잠금 안에서 태그의 현재 참조와 마지막 push 시각을 다시 확인한다. 웹 UI의 태그 삭제도 같은 잠금 안에서, 지우려던 매니페스트를 그 태그가 아직 가리키는지 다시 확인한다. V2 매니페스트 삭제는 같은 잠금 안에서 태그를 다시 읽고 보호 여부를 다시 검사한다. 지금 이 교차에서 보호 태그를 지켜 주는 것은 `dependent: :nullify`와 NOT NULL의 불일치뿐이므로, 그 불일치를 손볼 때는 이 재검사를 먼저 넣는다. 완료 시험은 삭제의 보호 검사 뒤에 태그가 붙는 경우다(응답이 500이 아니고, 붙은 태그가 보호 대상이면 삭제가 거부되어 태그가 남는다). 보호 대상 이름의 새 태그는 TAG-01을 고친 뒤에야 push로 만들 수 있으므로, 그 경우의 시험은 TAG-01에서 함께 둔다.

### TAG-01 — 보호 정책을 켜면 보호 대상 이름의 새 태그를 만들 수 없음 (HIGH, 확인)

- **발생 조건**: 저장소의 태그 보호 정책이 `none`이 아니다(기본값은 `none`). 그 정책이 보호하는 이름이면서 아직 없는 태그를 처음 push한다. 예를 들어 `semver` 정책에서 새 버전 `v1.0.1`을 올린다.
- **기술적 근거**: push는 태그가 아직 없어도 보호 검사를 부른다(`app/services/manifest_processor.rb:34-37`). 검사는 기존 태그가 있고 다이제스트가 같을 때만 통과시키고, 기존 태그가 없으면 예외를 낸다(`app/models/repository.rb:86-95`).
- **기존 문서·시험과의 관계**: 문서는 덮어쓰기와 삭제만 막는다고 적는다. 설계 문서는 기존 태그가 있고 다이제스트가 다를 때만 거부한다(`docs/superpowers/specs/2026-04-22-tag-immutability-design.md:89-99`). README(`README.md:399-401`), 설정 화면의 안내("덮어쓰기와 삭제로부터 보호", `app/views/repositories/show.html.erb:88`), 시험 계획(`docs/qa-audit/TEST_PLAN.md:82-83`)도 같다. 반면 기존 시험의 주석은 "생성을 포함한 모든 변경을 거부한다"를 의도된 의미로 적고, 정책이 `none`일 때 태그를 만든 뒤 정책을 켜는 순서로 시험한다(`test/integration/v2_tag_protection_atomicity_test.rb:22-27`, `:44-50`). 모델 시험은 "보호 대상이고 기존 태그가 없으면 예외"를 고정하지만 다이제스트 없이 부르는 형태다(`test/models/repository_test.rb:198-203`). push 경로에서 새 태그의 최초 생성을 직접 다룬 시험은 없다.
- **재현 결과**: `semver` 정책과 `all_except_latest` 정책의 저장소에 새 태그 `v1.0.1`을 처음 push → 둘 다 `409 DENIED`, 태그는 만들어지지 않음. 같은 저장소의 `latest` push → `201`.
- **영향**: 보호 정책을 켠 저장소에는 보호 대상 이름의 새 태그를 올릴 수 없다. `semver`에서는 새 릴리스 태그를, `all_except_latest`에서는 `latest` 말고는 어떤 새 태그도 올릴 수 없다. 올리려면 정책을 `none`으로 바꿨다가 다시 켜야 한다.
- **권장 해결 방안**: 요구 동작을 소유자가 확정한다. 문서대로 "덮어쓰기와 삭제만 거부"인지, 시험 주석대로 "생성도 거부"인지다. 문서대로라면 기존 태그가 없을 때는 통과시키도록 고치고, 최초 생성·다른 다이제스트로 덮어쓰기·같은 다이제스트 재전송의 세 경우를 시험으로 고정한다. 새 보호 태그를 push로 만들 수 있게 되면 매니페스트 삭제의 보호 검사 뒤에 보호 태그가 붙는 교차(INT-07)가 생기므로, 그때도 보호 태그가 남는다는 시험을 함께 둔다. 지금 동작을 유지한다면 README·설정 화면·설계 문서의 설명을 고친다.

### SEC-04 — 쓰기 요청 제한의 키가 인증 헤더 원문이어서 우회됨 (HIGH, 확인)

- **발생 조건**: V2 쓰기 요청(GET·HEAD가 아닌 요청)을 보내면서 `Authorization` 헤더 값을 요청마다 바꾼다. 두 경우가 있다.
  - 인증되지 않은 클라이언트가 임의의 값을 넣는다. 값이 유효한 토큰일 필요가 없다.
  - 유효한 PAT를 가진 사용자가 같은 토큰으로 이메일의 대소문자 표기만 바꾼다.
- **기술적 근거**: `v2_protected` 제한의 키는 `Authorization` 헤더가 있으면 그 값의 해시이고, 없을 때만 클라이언트 주소다(`config/initializers/rack_attack.rb:19-24`). 이 제한은 인증보다 먼저 도는 미들웨어라서 헤더가 유효한지 알지 못한다. 주석은 "인증된 PAT를 키로 쓰고, 인증되지 않은 쓰기는 주소로 제한한다"고 적지만(`config/initializers/rack_attack.rb:16-18`), 임의의 헤더 값도 저마다 새 한도를 받는다. 요청은 그대로 PAT 인증 처리까지 도달한다(`app/controllers/v2/base_controller.rb:50-60`). 유효한 토큰도 마찬가지다. 인증은 이메일을 대소문자 구분 없이 비교하므로(`app/services/auth/pat_authenticator.rb:17`), 같은 토큰에 이메일 표기만 바꾼 헤더는 모두 인증에 성공하면서 서로 다른 키를 받는다.
- **기존 문서·시험과의 관계**: 기존 시험은 유효한 토큰 두 개가 한도를 따로 받는 것과 헤더가 없는 요청이 주소 기준으로 제한되는 것만 고정한다(`test/integration/rack_attack_v2_throttle_test.rb:53-80`). 기존 계획 H17은 계수기 저장소와 미들웨어 활성 여부를 다루고 이 우회는 다루지 않는다(`docs/PRE_SERVER_REGISTRATION_TODO.md:740-752`). 시험 계획은 "주소당 분당 30회, 토큰별 제한 없음"이라고 적어 현재 코드와 다르다(`docs/qa-audit/TEST_PLAN.md:493-495`).
- **재현 결과**: 한도를 3으로 낮추고 한 주소에서 쓰기 요청 10건을 보냈다.
  - 요청마다 다른 가짜 `Authorization` 값을 붙이면 10건 모두 `401`이었고 `429`는 없었다. 같은 주소에서 헤더 없이 보낸 대조군은 4번째부터 `429`였다.
  - 유효한 토큰 하나에 이메일 표기 10가지를 번갈아 붙이면 10건 모두 `202`였고 `429`는 없었다. 표기를 고정한 대조군은 한도를 채운 뒤 `429`였다.
- **영향**: 인증에 실패하는 쓰기 요청의 횟수를 제한하지 못하고, 유효한 토큰을 가진 사용자의 쓰기 횟수도 제한하지 못한다. 토큰 추측 시도와 본문이 큰 쓰기 요청을 횟수 제한 없이 보낼 수 있다. 실제로 장애가 나는 부하 수준은 측정하지 않았다. GET·HEAD는 원래 제한 대상이 아니며, 제한할지는 기존 결정 항목 H18에 있다(`docs/PRE_SERVER_REGISTRATION_TODO.md:754`). 읽기 요청이 제한 없이 DB 쓰기를 만드는 문제는 SEC-05에 적었다.
- **권장 해결 방안**: 두 경우의 재현 시험을 먼저 추가한다. 제한 키가 헤더 원문에 좌우되지 않게 해서, 같은 토큰의 요청은 이메일 표기와 무관하게 한 한도로 묶이게 한다. 인증에 실패한 요청은 헤더 값과 무관하게 클라이언트 주소 기준으로 제한되게 한다. 유효한 토큰끼리 한도를 나누는 지금의 동작(같은 출구 주소를 쓰는 여러 CI의 push 보호)은 유지한다.

### SEC-05 — 익명·무제한 읽기 요청의 DB 쓰기 증폭 (HIGH, 기존 H6·H18)

- **발생 조건**: 익명 pull이 켜져 있다(`REGISTRY_ANONYMOUS_PULL`의 기본값이 `true`, `config/initializers/registry.rb:3-4`). 인증 없는 클라이언트가 매니페스트 GET이나 블롭 GET·HEAD를 반복한다.
- **기술적 근거**: 익명 pull이 켜져 있으면 읽기 요청은 인증 없이 통과한다(`app/controllers/v2/base_controller.rb:36-48`). 요청 제한은 GET·HEAD를 대상에서 뺀다(`config/initializers/rack_attack.rb:19-20`). 매니페스트 GET은 요청마다 `record_pull_event`를 불러 쓰기를 3회 한다. `pull_count` 증가, `last_pulled_at` 갱신, `pull_events` 행 1개 추가다(`app/controllers/v2/manifests_controller.rb:29`, `:144-157`). `pull_events` 행은 90일이 지나야 지워진다(`app/jobs/prune_old_events_job.rb:5`). 이 표는 push가 쓰는 것과 같은 DB에 있다(`db/schema.rb:95`). 블롭 GET·HEAD도 익명 요청마다 갱신을 1회 한다(`app/controllers/v2/blobs_controller.rb:15`, 행은 늘지 않는다).
- **기존 문서와의 관계**: 기존 계획에 이미 있다. H6은 익명 pull이 `pull_events` 행을 만들지 않게 하고 두 갱신을 하나로 합치는 수정이고(`docs/PRE_SERVER_REGISTRATION_TODO.md:559-576`), H18은 읽기 요청에 제한을 둘지의 결정이다(`:754-768`). 두 항목 모두 이 조합을 쓰기 증폭과 서비스 거부 경로로 적고, 선행은 익명 pull 정책 결정 D3다. H6이 줄이는 것은 매니페스트 GET의 쓰기뿐이고 블롭 GET·HEAD의 갱신은 범위 밖이다. H18이 예로 든 제한 조건은 `/v2/`의 GET·HEAD 전체에 걸리지만(`:762`), 완료 기준은 `_catalog` 요청만 본다(`:766-767`). 기존 시험은 GET이 제한되지 않는 것을 지금 동작으로 고정한다(`test/integration/rack_attack_v2_throttle_test.rb:82-88`). 이 문서에서는 순서와 선행에 얽혀 다시 적었다.
- **기존 H6 방안에서 보완할 점**: H6의 2단계는 `current_user`가 있을 때만 `pull_events` 행을 만들라고 적고, 완료 기준은 인증된 pull의 기록이 남는 것이다(`docs/PRE_SERVER_REGISTRATION_TODO.md:569-574`). 그런데 익명 pull이 켜져 있으면 읽기 요청은 인증 헤더가 있어도 인증 절차를 건너뛰므로(`app/controllers/v2/base_controller.rb:5`, `:44-48`) `current_user`가 비어 있다. 방안을 그대로 적용하면 유효한 토큰을 보낸 사용자의 pull 기록도 함께 사라진다(코드로 판단).
- **재현 결과**: 쓰기 한도를 3으로 낮춘 상태에서, 한 주소에서 인증 없이 매니페스트 GET을 50번 보냈다. 50번 모두 `200`이었고 `pull_events` 행이 50개, `pull_count`가 50 늘었다. 같은 조건에서 인증 없이 블롭 HEAD와 GET을 번갈아 50번 보내니 50번 모두 `200`이었고 `blobs` 행의 UPDATE가 50번 실행됐다.
- **확인하지 못한 범위**: 매니페스트 조회와 블롭 조회 어느 쪽이든 실제로 장애가 나는 부하 수준, DB가 커지는 속도, 쓰기 경합으로 push가 실패하는지는 측정하지 않았다.
- **심각도 근거**: 인증도 횟수 제한도 없는 요청이 DB 쓰기와 행 증가를 만들고, 그 DB와 디스크를 push가 함께 쓴다. 제한 수단이 없어 운영 장애로 이어질 수 있는 설정이므로 3절의 기준에 따라 HIGH다. 기존 점검표도 두 항목을 High 묶음에 둔다.
- **권장 해결 방안**: D3는 0단계에서 INT-01과 함께 정한다(4.1절). 익명 pull을 유지하면 기존 H6 방안을 적용하고 읽기 제한(H18)을 둔다. H6을 적용하기 전에, 익명 pull이 켜진 상태에서 인증 헤더가 있는 읽기 요청을 어떻게 다룰지(헤더가 있으면 인증을 시도해 기록을 남길지) 정한다. 시험 기준은 D3의 결정에 따라 나눈다. 익명 pull을 유지하면, 인증 없는 GET이 200으로 성공하면서 행을 만들지 않는다(거부된 요청에 행이 없는 것으로는 통과가 아니다). 끄면, 인증 없는 GET이 401로 거부된다. 어느 쪽이든 유효한 토큰을 보낸 GET은 행을 하나 만든다. 읽기 제한은 매니페스트 GET만이 아니라 블롭 GET·HEAD에도 걸리게 하고, 한도를 넘은 인증 없는 블롭 조회가 429를 받는 시험을 넣는다. H6을 적용해도 익명 블롭 조회의 요청마다 갱신은 남기 때문이다. 한 번의 pull이 GET 수십 건이므로 제한 값은 실제 pull이 걸리지 않는 수준으로 잡는다(H18의 지침). 제한을 두어도 한도 안의 요청은 요청마다 갱신하므로, 갱신 빈도를 줄이는 PERF-01은 그대로 남는다. 익명 pull을 유지하면서 읽기 제한을 두지 않기로 하면, 익명 블롭 조회의 쓰기를 묶을 수단이 PERF-01의 `touch` 축소뿐이므로 그것을 6단계로 미루지 않고 이 항목과 함께 한다(PERF-01의 선행 INT-03·INT-07은 3단계에서 끝난다). 익명 pull을 끄면 읽기에 토큰이 필요해져 위험이 줄어들고, 읽기 제한을 두지 않는다는 결정을 H18에 기록한다. `pull_count`와 `last_pulled_at`을 누구의 조회로 갱신할지는 D3·INT-01의 결정을 따른다. 보존 정책(INT-01)이 이 두 값으로 삭제 대상을 고르는데, 지금은 인증 없는 조회만으로도 이미지가 삭제 대상에서 빠진다(위 재현에서 익명 GET 50번에 `pull_count`가 50 늘었다). 이것이 문제인지는 익명 조회를 사용 이력으로 볼지에 달려 있다. 사용 이력에 넣기로 하면 기존 H6 방안대로 모든 조회에서 갱신을 유지하고, 시험은 익명 GET 뒤 두 값이 갱신되는 것이다. 넣지 않기로 하면 갱신을 인증된 요청으로 한정하고, 시험은 익명 GET 뒤 두 값이 그대로이며 인증된 GET에서만 갱신되는 것이다. 뒤의 경우는 H6의 4단계 시험(익명 GET에서 `pull_count`가 1 늘어야 함, `docs/PRE_SERVER_REGISTRATION_TODO.md:572-573`)과 어긋나므로 그 기대값도 함께 고친다. 읽기 제한은 SEC-04가 고치는 제한 설정과 같은 파일·시험을 고치므로 그 뒤에 한다.

### VAL-03 — 매니페스트 본문과 config 블롭을 크기 제한 없이 읽음 (HIGH, 확인)

- **발생 조건**: push할 수 있는 사용자가 매우 큰 매니페스트 본문을 PUT하거나, 큰 블롭을 올린 뒤 그 다이제스트를 매니페스트의 config로 지정한다. 새 저장소 이름으로 처음 push하는 사용자도 해당한다(SEC-01의 발생 조건과 같다).
- **기술적 근거**: 매니페스트 PUT은 본문 전체를 `request.raw_post`로 메모리에 읽고(`app/controllers/v2/manifests_controller.rb:44`), 그 문자열을 그대로 `manifests.payload` 열에 저장한다(`app/services/manifest_processor.rb:42-51`). config는 지정된 블롭 파일을 통째로 읽어 JSON으로 해석한다(`app/services/manifest_processor.rb:88-92`). 앱에는 요청 본문 크기를 제한하는 코드가 없다. 앞단의 Thruster도 기본값이 무제한이고, 기존 계획 H10은 큰 레이어를 받기 위해 그 값을 무제한(0)으로 고정하라고 적는다(`docs/PRE_SERVER_REGISTRATION_TODO.md:638-656`). 그래서 매니페스트 경로에는 따로 상한이 필요하다.
- **재현 결과**:
  - 16MiB 본문(유효한 매니페스트 뒤에 공백을 붙임)을 PUT → `201`. `manifests.payload`에 16MiB가 그대로 저장됐다.
  - 16MiB JSON 블롭을 config로 지정한 매니페스트를 PUT → `201`. 블롭 전체를 읽어 `architecture` 값을 뽑아냈다.
- **확인하지 못한 범위**: 프로세스 메모리가 실제로 고갈되는 크기와 동시 요청 수, 배포 환경의 메모리 한도는 측정하지 않았다.
- **영향**: 본문이나 config가 클수록, 같은 요청이 겹칠수록 프로세스가 메모리를 그만큼 쓴다. 메모리가 고갈되면 프로세스가 죽어 운영 장애가 될 수 있다. 큰 본문은 메타데이터 DB에도 그대로 쌓이고, 그 매니페스트를 조회할 때마다 다시 읽힌다.
- **심각도 근거**: 상한이 없다는 점은 확인했다. 그 결과가 운영 장애로 이어질 수 있으므로 3절의 기준에 따라 HIGH다. 실제 고갈은 측정하지 않았다.
- **권장 해결 방안**: 재현 시험을 먼저 추가한다. 매니페스트 본문에 상한을 두고, 넘으면 읽기 전에 거부한다. config 블롭도 읽기 전에 크기를 확인해 상한을 넘으면 거부한다. 상한 값은 소유자가 정한다. Thruster의 `MAX_REQUEST_BODY`는 레이어 업로드에도 적용되므로 이 용도로 쓰지 않고 기존 H10을 유지한다.

### AUTH-01 — 관리자 플래그 평가 시점 (HIGH, 확인)

- **발생 조건**: 관리자 계정이 `REGISTRY_ADMIN_EMAIL` 설정 전에 먼저 로그인했거나, 운영 중에 이 값을 다른 계정으로 바꾼다.
- **기술적 근거**: `admin` 값은 사용자 행을 처음 만들 때만 정한다(`app/services/auth/session_creator.rb:32-35`). 로그인 추적은 이 값을 건드리지 않는다(`app/models/concerns/auth/login_tracker.rb:9-16`). 권한 판정은 저장된 열을 읽고(`app/controllers/concerns/repository_authorization.rb:18`), PAT 인증도 설정값과 다시 대조하지 않는다(`app/services/auth/pat_authenticator.rb:13-21`). README는 "첫 로그인 때 부여"라고 적어 코드와 맞지만(`README.md:153`), 기존 런북은 "먼저 로그인하고 그다음 `REGISTRY_ADMIN_EMAIL`을 설정"하라고 적는다(`docs/PRE_SERVER_REGISTRATION_TODO.md:1129-1139`). 런북대로 하면 관리자가 생기지 않는다.
- **재현 결과**: 설정이 없는 상태로 로그인(`admin=false`) → 설정 후 다시 로그인 → 여전히 `admin=false`. 반대로 설정을 다른 메일로 바꾼 뒤에도 이전 관리자는 `admin=true`.
- **영향**: 관리자는 모든 저장소에 쓰고 지울 수 있다(`repository_authorization.rb:15-18`). 부여가 안 되면 비상 복구 수단이 없고, 회수가 안 되면 이전 관리자의 권한(PAT 포함)이 남는다.
- **심각도 근거**: 관리자 권한은 모든 저장소의 쓰기·삭제다. 관리자를 바꾼 뒤에도 이전 관리자가 그 권한을 계속 가지는데(기존 PAT 포함), 이를 거두는 수단이 코드에도 문서에도 없다. 런북대로 하면 관리자가 아예 생기지 않는다. 전역 권한을 거둘 수단이 없는 것이므로 3절의 기준(보호·제한 기능)에 따라 HIGH다. 설정값을 바꾸면 자동으로 회수되어야 한다는 것은 기존 문서의 계약이 아니다. README는 "첫 로그인 때 부여"라고만 적는다(`README.md:153`).
- **권장 해결 방안**: 확인된 문제는 둘이다. 런북의 순서가 틀렸고, 관리자를 나중에 부여하거나 회수하는 수단이 없다. 런북은 코드에 맞게 고친다(DOC-04). 부여·회수 방법은 정책 결정이므로 소유자가 정한다. 선택지는 설정값과 자동으로 맞추는 것과, 수동 절차를 런북·설치 문서에 적는 것이다. 어느 쪽이든 회수는 재로그인 없이 기존 PAT까지 미쳐야 한다. 자동으로 맞추기로 하면 로그인 때 동기화하는 방식만으로는 회수가 되지 않는다. 이전 관리자가 다시 로그인하지 않으면 실행되지 않고, 기존 PAT는 로그인 없이 계속 쓰이기 때문이다. 회수까지 보장하려면 권한을 판정할 때 설정값과 대조하거나 부팅 때 전체 사용자를 설정값과 맞춰야 한다. 회수 대상은 전역 관리자 권한뿐이다. 저장소의 소유자나 멤버로서 가진 권한은 관리자 여부와 따로 판정되므로(`app/models/repository.rb:28-40`, `app/controllers/concerns/repository_authorization.rb:18-26`) 그대로 남아야 한다. 완료 기준은 두 가지이고, 정한 방법으로 회수한 뒤에 확인한다. 자동으로 맞추기로 했으면 설정을 바꾼 뒤이고 시험으로 고정한다. 수동 절차로 정했으면 그 절차를 실행한 뒤다. 이전 관리자의 기존 PAT로, 그가 소유자도 멤버도 아닌 저장소에 보낸 쓰기·삭제 요청은 403으로 거부된다. 그가 소유자이거나 멤버인 저장소에 보낸 요청은 전역 관리자 권한을 뺀 역할별 권한대로 판정된다. 소유자와 `admin` 멤버는 쓰기와 삭제가 허용되고, `writer` 멤버는 쓰기만 허용되고 삭제는 403이다(`app/models/repository.rb:28-40`). 관리자였을 때 되던 `writer` 멤버의 삭제가 회수 뒤에 거부되는 것은 올바른 결과다. 자동 회수 대신 수동 절차를 택한다면 런북과 설치 문서에 순서와 회수 절차를 적고, 절차를 수행한 뒤 같은 요청으로 확인한다.

### SEC-03 — 기존에 기록된 보안 강화 항목 (HIGH, 기존 H19·M10·H27·H28)

- **기술적 근거**: 모두 기존 점검표에 이미 있는 항목이다.
  - CSP(콘텐츠 보안 정책)가 전부 주석이다(`config/initializers/content_security_policy.rb:7-29`, 기존 H19 `docs/PRE_SERVER_REGISTRATION_TODO.md:770-785`).
  - `config.hosts`가 주석이다(`config/environments/production.rb:85-92`, 기존 M10·D11 `docs/PRE_SERVER_REGISTRATION_TODO.md:1042-1048`). 시험 실행 로그에 OmniAuth가 "콜백 URL을 요청의 Host 헤더로 만든다"는 경고를 낸다(`config/initializers/omniauth.rb:1-15`에 `full_host` 설정 없음).
  - 사용자 정의 태그 보호 정규식에 전용 방어가 없다(기존 기록 `docs/qa-audit/discovery/auth.md:242`, `:264`). 태그 보호 설계 문서도 `Regexp::TimeoutError` 처리를 미해결 권고로 남겼다(`docs/superpowers/specs/2026-04-22-tag-immutability-design.md:232`, `:273`). 그 권고가 가리킨 곳은 정규식 검증 경로인데, 검증은 정규식을 만들기만 하고 `RegexpError`를 처리한다(`app/models/repository.rb:106-111`). 시간 초과가 실제로 나는 곳은 아래의 대조 경로다. 전역 `Regexp.timeout`이 1초여서(Rails 8.1 기본 설정, `bin/rails runner`로 확인) 대조 한 번은 1초에서 끊긴다. 그때 나는 `Regexp::TimeoutError`를 처리하는 코드는 없다. 예외 처리는 정규식을 만드는 곳에만 있고 대조하는 곳에는 없다(`app/models/repository.rb:72`, `:99-104`). 역참조가 든 패턴(`^(\w+)*\1$`)으로 `tag_protected?`를 부르니 1.0초 뒤 예외가 났다.
  - PAT 정책(기존 H27·D8 `docs/PRE_SERVER_REGISTRATION_TODO.md:885-899`): 범위가 없어 모든 토큰이 사용자 권한 전체를 가진다. 생성 화면은 종류를 "CLI (default, 90-day)"와 "CI (may never expire)"로 보여 주고 만료 칸에 90을 미리 채워 둔다(`app/views/settings/tokens/_form.html.erb:11`, `:16`). 그 칸을 비우거나 0을 넣으면 종류와 무관하게 무기한이 되고(`app/controllers/settings/tokens_controller.rb:53-58`), 만료의 상한은 없다. 음수나 숫자가 아닌 값도 오류 없이 무기한이 된다. 화면의 입력 칸은 0 이상의 숫자만 받으므로 화면을 거치지 않은 요청에서 생긴다. `-5`, `abc`, `0`, 빈 값으로 토큰을 만드니 네 경우 모두 만들어졌고 만료일이 없었다. 기존 H27도 빈 값·0·음수가 무기한이 된다고 적는다. CLI 토큰에 무기한을 허용할지는 기존 결정 D8에 있다.
  - Help 화면의 접속 안내(기존 H28, `docs/PRE_SERVER_REGISTRATION_TODO.md:901-916`): 화면의 첫 안내가 이 레지스트리를 `insecure-registries`에 넣는 설정이고(`app/views/help/show.html.erb:11-14`), containerd 예시는 `http://` 주소와 `insecure_skip_verify = true`다(`:109-113`). 원격 서버에 이대로 따라 하면 PAT가 평문으로 전송될 수 있다. H28은 기존 결정 D1(TLS 종단 방식)에 달려 있다(`docs/PRE_SERVER_REGISTRATION_TODO.md:916`).
- **심각도 근거**: 묶음 안에서 가장 높은 것을 따랐다. 인증 정보가 평문으로 나갈 수 있는 접속 안내(H28)가 HIGH에 해당한다.
- **권장 해결 방안**: 기존 계획과 결정 항목(D1·D8·D11)을 그대로 진행한다. D8의 만료 정책을 적용할 때, 음수와 숫자가 아닌 만료 입력은 무기한으로 바꾸지 않고 거부하는 검증을 함께 넣는다. `config.hosts`를 정할 때 OmniAuth `full_host`도 같이 정한다. 사용자 정규식의 시간 초과는 이 결정 항목들에 들어 있지 않다. 감사 문서의 미완료 항목(`docs/qa-audit/discovery/auth.md:264`)과 태그 보호 설계의 미해결 권고(`docs/superpowers/specs/2026-04-22-tag-immutability-design.md:273`, 검증 경로 대상)로만 남아 있으므로 따로 처리한다. 이번에 확인한 것은 그 권고가 다루지 않은 대조 경로(push·삭제 요청과 보존 잡)다. 대조에서 시간 초과가 나면 예외를 그대로 올리지 않고 정해진 방식으로 처리한다(권장: 보호 대상으로 보아 변경을 거부하고, 보존 잡은 그 태그를 건너뛴다). 완료 기준은 시간 초과를 일으키는 패턴에서 push·삭제 요청이 500이 아닌 정해진 응답으로 끝나고, 보존 잡이 중단되지 않는 것이다.

### OPS-04 — Compose 경로의 기본값 누락 (HIGH, 확인, 일부 기존 H12·H7)

- **기술적 근거**: Puma 스레드 수는 `PUMA_THREADS`, 없으면 `RAILS_MAX_THREADS`, 둘 다 없으면 16이다(`config/puma.rb:8`). DB 연결 풀은 `RAILS_MAX_THREADS`만 읽고, 없으면 5다(`config/database.yml:9`). `docker-compose.yml:21-24`와 `.env.example`은 두 변수를 모두 정하지 않으므로, Compose 기본 설치는 스레드 16에 풀 5다. `docker-compose.yml`의 서비스에는 `logging:` 설정이 없다(`docker-compose.yml:15-36`). 기존 계획 H12·H7은 `config/deploy.yml`(Kamal)만 대상으로 적혀 있다(`docs/PRE_SERVER_REGISTRATION_TODO.md:672-684`, `:578-596`).
- **실행 결과**: `pool_size=5`, Puma 스레드 기본값 16.
- **확인하지 못한 범위**: 이 불일치로 실제 `ConnectionTimeoutError`가 나는지는 부하 실측을 하지 않았다. 로그가 실제로 제한 없이 쌓이는지는 호스트의 Docker 로그 드라이버 설정에 달려 있어 확인하지 않았다.
- **심각도 근거**: 설정 불일치와 회전 설정 누락은 확인했다. 연결 대기 시간 초과와 로그로 인한 디스크 소진은 운영 장애로 이어질 수 있으므로 HIGH로 분류했다. 실제로 일어나는지는 위에 적은 대로 측정하지 않았다.
- **권장 해결 방안**: Compose 경로에도 `RAILS_MAX_THREADS`를 명시하고 로그 회전 옵션을 넣는다. `PUMA_THREADS`만 정하면 Puma만 그 값을 따르고 풀은 5로 남아 다시 어긋난다. 그래서 두 값을 한 변수(`RAILS_MAX_THREADS`)로만 정하도록 안내하고, 완료 판정은 설정값이 아니라 실제 값으로 한다(실행 중인 Puma 스레드 수가 `ActiveRecord::Base.connection_pool.size` 이하). 기존 H12의 "`RAILS_MAX_THREADS`(또는 `PUMA_THREADS`)를 정한다"는 문구(`docs/PRE_SERVER_REGISTRATION_TODO.md:679`)도 같은 이유로 고쳐 적는다(DOC-04). `.env.example:38`의 "워커 기본 1" 설명은 DOC-02에서 고친다.

### VAL-01 — 매니페스트 본문·참조 검증 부족 (MEDIUM, 확인)

- **발생 조건과 재현 결과**:
  - config 다이제스트에 `:`이 없음 → `NoMethodError`(운영에서는 500).
  - `layers: [1]` → `TypeError`. 레이어에 `digest`가 없음 → `NoMethodError`.
  - `PUT /v2/<repo>/manifests/sha256:aaaa…`(본문 다이제스트와 다름) → `201`, 응답의 `Docker-Content-Digest`는 실제 다이제스트.
  - `PUT /v2/<repo>/manifests/sha512:<16진수 128자>` → `201`, 그 문자열이 태그 이름으로 저장됨. 같은 참조로 GET → `404 MANIFEST_UNKNOWN`.
  - `PUT /v2/<repo>/manifests/foo:bar` → `201`, 태그 `foo:bar` 저장. 같은 참조로 GET → `400 DIGEST_INVALID`.
- **기술적 근거**: `validate_schema!`는 `layers`가 배열인지만 본다(`app/services/manifest_processor.rb:83-85`). 참조가 다이제스트일 때 본문과 비교하지 않는다(`:25-27`). 참조가 태그인지 다이제스트인지 가르는 기준이 저장과 조회에서 다르다. 저장은 `sha256:`으로 시작할 때만 다이제스트로 보고 나머지는 모두 태그 이름으로 저장한다(`manifest_processor.rb:27`). 조회와 삭제는 `:`이 들어 있으면 다이제스트로 보고, 형식을 검사한 뒤 다이제스트로만 찾는다(`app/controllers/v2/manifests_controller.rb:15`, `:60`, `:132-135`). 이 형식 검사는 `sha512`도 받는다(`app/controllers/v2/base_controller.rb:90-104`). 경로 규칙은 참조에 `:`을 허용하고(`config/routes.rb:35`), 태그 이름에는 형식 검증이 없다(`app/models/tag.rb:5`). 그래서 `sha256:`으로 시작하지 않으면서 `:`이 든 참조는 태그로 저장되고, 같은 참조로는 조회도 삭제도 되지 않는다. pull 기록도 `sha256:` 기준으로 태그 이름을 가른다(`manifests_controller.rb:148`). 본문과 config 블롭에 크기 상한이 없는 문제는 VAL-03으로 따로 적었다.
- **심각도 근거**: 모두 일반적인 클라이언트가 보내지 않는 입력에서만 일어난다고 판단했다. 형태가 틀린 본문, 본문과 다른 다이제스트 참조, `sha512:` 참조, `:`이 든 태그 이름이 그렇다(태그 이름 문법은 `:`을 허용하지 않는다). `sha512:` 참조나 `:`이 든 이름으로 올린 매니페스트는 태그가 붙어 저장되므로 지워지지 않고, 실제 다이제스트로 조회된다. 본문과 다른 `sha256:` 참조로 올린 매니페스트는 태그 없이 저장되어(`app/services/manifest_processor.rb:27`, `:55`) INT-05의 정리 대상이 된다. 그 영향은 다이제스트가 맞는 참조로 올려도 똑같으므로 INT-05(CRITICAL)에서 다룬다. 이 항목이 더하는 것은 틀린 참조를 400이 아니라 201로 받는다는 점이어서 MEDIUM이다.
- **권장 해결 방안**: 레이어 원소가 `digest`와 `size`를 가진 객체인지 검사해 `MANIFEST_INVALID`로 돌려준다. 참조가 다이제스트이면 본문 다이제스트와 같은지 검사해 다르면 `DIGEST_INVALID`로 돌려준다. 참조를 태그와 다이제스트로 가르는 기준을 한 곳에 두어 저장·조회·삭제가 같은 기준을 쓰게 하고, 받는 다이제스트 알고리즘도 맞춘다(저장은 `sha256`만 계산한다, `app/services/digest_calculator.rb:4-18`). 다이제스트가 아닌 참조는 태그 이름 형식으로 검증한다. `sha512:` 참조와 `:`이 든 참조의 저장·조회 시험을 추가하고, 이미 저장된 태그 가운데 `:`이 든 이름이 있는지 조사한다. SEC-01의 형식 검사 위에 얹는다.

### VAL-02 — 입력 경계의 500과 파일 미닫힘 (MEDIUM, 확인)

- **발생 조건과 재현 결과**:
  - 업로드 세션을 연 뒤 PATCH 없이 빈 본문으로 `PUT …?digest=<빈 내용의 sha256>` → `Errno::ENOENT`(운영에서는 500). `complete`는 본문이 있을 때만 `data` 파일을 만든다(`app/controllers/v2/blob_uploads_controller.rb:47-49`).
  - 웹 UI에서 `tag_protection_policy=bogus`로 PATCH → `ArgumentError: 'bogus' is not a valid tag_protection_policy`(운영에서는 500). enum이 목록 밖 값에서 예외를 낸다(`app/models/repository.rb:12-14`, `app/controllers/repositories_controller.rb:30`).
- **기술적 근거(파일 미닫힘)**: `finalize_upload`가 `File.open`을 블록 없이 두 번 호출하고 닫지 않는다(`app/services/blob_store.rb:81-82`). 가비지 수집 전까지 파일 디스크립터가 남는다.
- **권장 해결 방안**: 빈 업로드는 0바이트 블롭으로 처리한다. `File.open`을 블록 형태로 바꾼다. enum에 Rails 표준 옵션 `validate: true`를 써서 목록 밖 값이 검증 오류(422)가 되게 한다.

### AUTH-02 — 저장소 멤버·소유권 이전 수단 부재 (MEDIUM, 확인)

- **기술적 근거**: 쓰기·삭제 권한은 소유자와 멤버(`writer`/`admin`)에게 준다(`app/models/repository.rb:28-40`). 그런데 `RepositoryMember`를 만들거나 `transfer_ownership_to!`(`:46-61`)를 부르는 컨트롤러·rake 작업이 없다(`app`·`lib`·`config`에서 `grep` 결과는 모델 정의뿐, `config/routes.rb:17-30`에 해당 경로 없음). 설계 문서는 멤버 관리 시험과 소유권 이전 흐름 시험, 소유권 이전 UI 확인을 Stage 2 범위로 적었다(`docs/superpowers/specs/2026-04-23-registry-auth-tech-design.md:898`, `:908`, `:1519`). 해당 시험 파일은 없다. 소유권 이전은 기존 2단계 계획의 배포 점검 목록에 콘솔 명령(`repo.transfer_ownership_to!(…)`)으로 적혀 있다(`docs/superpowers/plans/2026-04-24-registry-auth-stage2-plan.md:2518`). 운영자가 보는 README와 `docs/INSTALL.md`에는 이 절차가 없고, 멤버 추가·제거는 어느 문서에도 절차가 없다.
- **영향**: 등록된 `writer`·`admin` 멤버는 push할 수 있지만(`app/models/repository.rb:28-32`) 멤버를 등록하는 화면이나 명령이 없다. 그래서 콘솔로 멤버 행을 직접 넣지 않는 한, 저장소에 push할 수 있는 사람은 처음 push한 사용자(소유자)와 전역 관리자뿐이다. 사람과 CI가 같은 저장소에 push하려면 Rails 콘솔로 행을 넣어야 한다.
- **권장 해결 방안**: 범위를 소유자가 결정한다. 최소안은 기존 계획에 이미 있는 소유권 이전 콘솔 명령을 운영 문서로 옮기고, 멤버 추가·제거 절차(콘솔 명령 또는 rake 작업)를 새로 적는 것이다. 설계대로라면 UI를 구현한다. 어느 쪽이든 README에 지금의 한계를 적는다.

### AUTH-03 — 익명 pull을 꺼도 웹 UI는 공개 (MEDIUM, 결정 필요)

- **기술적 근거**: `REGISTRY_ANONYMOUS_PULL`은 V2 API에만 적용된다(`app/controllers/v2/base_controller.rb:44-48`). 웹의 저장소 목록·상세와 태그 상세는 인증을 요구하지 않는다(`app/controllers/repositories_controller.rb:5-27`, `app/controllers/tags_controller.rb:6-9`). 태그 상세는 이미지 config(환경 변수 포함)를 보여 준다(`app/views/tags/show.html.erb:107-111`).
- **재현 결과**: `anonymous_pull_enabled=false`에서 익명 요청 → V2 `tags/list`는 `401`, 웹 저장소 화면과 태그 화면은 `200`. 태그 변경 이력 화면도 `200`이고 작업자의 이메일이 본문에 들어 있었다(`app/controllers/tags_controller.rb:30-34`, `app/views/tags/history.html.erb:25`, `app/models/tag_event.rb:12-16`).
- **기존 결정과의 관계**: README는 "웹 조회는 의도적으로 공개"라고 적고(`README.md:184`), 시험 계획과 감사 문서도 설계상 공개 전용으로 분류했다(`docs/qa-audit/TEST_PLAN.md:518-525`, `docs/qa-audit/QA_REPORT.md:78`). 다만 설정 설명(`README.md:154`, `.env.example:34-36`)만 읽으면 `false`로 비공개가 된다고 이해하기 쉽다.
- **심각도 근거**: README와 시험 계획이 웹 조회를 의도된 공개로 적고 있어 문서와 동작은 일치한다. 오해를 부르는 것은 설정 설명이므로 MEDIUM이다. 공개 범위 자체를 바꿀지는 아래 결정에 달려 있다.
- **권장 해결 방안**: 소유자가 결정한다. 최소안은 설정 설명에 "웹 UI는 이 설정과 무관하게 공개"를 적는 것이다. 다른 안은 `false`일 때 웹 조회도 로그인을 요구하는 것이다. 기존 결정 항목 D3·D7과 함께 정한다.

### INT-10 — 매니페스트 삭제 뒤 저장소 용량이 갱신되지 않음 (MEDIUM, 확인)

- **발생 조건**: 저장소의 매니페스트가 지워진다. V2 매니페스트 DELETE와, 태그가 없어진 매니페스트의 정리(GC)가 해당한다. 그 저장소에 다음 push가 있을 때까지 이어진다.
- **기술적 근거**: `total_size`는 `ManifestProcessor`가 매니페스트를 저장할 때만 다시 계산한다(`app/services/manifest_processor.rb:57`, `:151-154`). 매니페스트를 지우는 두 경로는 이 값을 건드리지 않는다(`app/controllers/v2/manifests_controller.rb:59-90`, `app/jobs/cleanup_orphaned_blobs_job.rb:40-45`). 이 값은 저장소 상세 화면과 목록 카드에 표시되고(`app/views/repositories/show.html.erb:16`, `app/views/repositories/_repository_card.html.erb:27`) 용량순 정렬에 쓰인다(`app/controllers/repositories_controller.rb:15`). README는 카드의 용량 표시와 용량순 정렬을 기능으로 적는다(`README.md:291-292`).
- **재현 결과**:
  - 5,000바이트 레이어의 이미지를 push하니 `total_size`가 5,000이 됐다. `DELETE manifests/v1` → `202`로 매니페스트가 0개가 된 뒤에도 `total_size`는 5,000이었다.
  - `stable` 태그를 5,000바이트 이미지에서 100바이트 이미지로 옮긴 뒤 GC를 실행했다. 남은 매니페스트의 레이어 합은 100인데 `total_size`는 5,100이었다.
- **영향**: 요청 처리와 저장된 이미지에는 영향이 없다. 화면의 용량과 용량순 정렬에 지워진 매니페스트의 몫이 남는다. 이 값은 매니페스트별 레이어 크기의 합이어서 원래도 실제 디스크 사용량과 같지 않다. 같은 블롭을 여러 매니페스트가 참조하면 겹쳐 세고, config 블롭은 빠지며, 블롭은 저장소 사이에 공유된다(`app/services/manifest_processor.rb:151-154`). 어긋나는 것은 그 합계가 지금 남아 있는 매니페스트를 반영하지 않는다는 점이다. 그 저장소에 다음 push가 오면 바로잡힌다.
- **심각도 근거**: 화면의 참고 값만 틀리고 요청과 저장 데이터에는 영향이 없으므로 3절의 기준에 따라 MEDIUM이다.
- **권장 해결 방안**: 재현 시험을 먼저 추가하고, 매니페스트를 지우는 두 경로에서도 용량을 다시 계산한다. 이미 어긋난 값은 한 번 다시 계산한다. 같은 삭제·정리 경로를 고치는 INT-06·INT-07 뒤에 한다.

### PERF-01 — 요청마다 SQLite 쓰기 (MEDIUM, 확인, 일부 기존 H14)

- **기술적 근거**:
  - PAT 인증 절차가 도는 요청마다 `last_used_at` 갱신 1회(`app/controllers/v2/base_controller.rb:57`). 익명 pull이 켜져 있으면 pull 요청은 인증 절차를 건너뛰므로(`:5`, `:44-48`) 인증 헤더가 있어도 갱신하지 않는다. 쓰기 요청과, 익명 pull을 끈 환경의 pull 요청이 해당한다.
  - 블롭 GET·HEAD마다 `touch` 1회(`app/controllers/v2/blobs_controller.rb:15`). GC 유예를 위한 의도된 동작이지만(같은 파일 `:12-14`) 익명 pull에도 쓰기가 생긴다(행은 늘지 않는다. 읽기 요청에 횟수 제한이 없는 문제는 SEC-05에서 다룬다).
  - `last_used_at` 갱신은 기존 계획 H14에 있다(`docs/PRE_SERVER_REGISTRATION_TODO.md:701-710`). 기존 점검표는 H14를 High 묶음에 두지만, 인증된 요청에서만 생기는 쓰기여서 이 문서에서는 3절의 기준에 따라 성능 항목으로 보아 MEDIUM이다. 인증 없는 요청으로도 생기는 매니페스트 GET의 쓰기 3회는 SEC-05로 따로 적었다.
- **권장 해결 방안**: 기존 H14 방안을 적용한다. 블롭 `touch`를 줄이는 것은 GC 유예 기준과 함께 설계해야 한다. 조회가 "진행 중인 push"의 신호이고 GC는 마지막 갱신에서 1시간이 지나면 지우므로, `touch`를 건너뛰면 그만큼 보호 시간이 줄어든다(마지막 갱신 59분 뒤의 조회에서 건너뛰면 보호가 1분만 남는다). 건너뛰는 간격만큼 유예를 늘리는 식으로 보호 시간을 유지하고, 경계 시각의 push를 시험으로 둔다. 같은 열의 유예 판단을 고치는 INT-03·INT-07 뒤에 한다. 익명 pull을 유지하면서 읽기 제한을 두지 않기로 한 경우에는 이 `touch` 축소를 SEC-05와 함께 4단계에서 한다.

### PERF-02 — 업로드 확정의 이중 읽기·복사 (LOW, 확인)

- **기술적 근거**: `finalize_upload`는 업로드 파일을 한 번 읽어 다이제스트를 계산하고, 다시 읽어 블롭 위치로 복사한 뒤 원본을 지운다(`app/services/blob_store.rb:79-84`, `:15-33`). 업로드 폴더와 블롭 폴더는 같은 `STORAGE_PATH` 아래에 있다. 매니페스트 삭제 시 pull 이벤트를 한 줄씩 지운다(`app/models/manifest.rb:6`).
- **권장 해결 방안**: 읽기를 한 번으로 줄인다. INT-09에서 "복사하면서 다이제스트를 계산"하는 방법을 택하면 이중 읽기는 함께 없어진다. 검증한 업로드 파일을 `File.rename`으로 블롭 위치에 옮기면 복사까지 없앨 수 있지만, 그 파일을 아직 열고 있는 청크 요청이 게시된 블롭에 계속 쓸 수 있다. 그래서 이 방식은 INT-09에서 세션 단위 잠금을 넣은 경우에만 쓴다. pull 이벤트는 `dependent: :delete_all`로 바꾼다.

### DOC-01 — "관리자 선 로그인" 안내 불일치 (MEDIUM, 확인)

- **기술적 근거**: 네 곳이 "관리자가 첫 push 전에 먼저 로그인해야 한다"고 안내한다(`README.md:109-110`, `docs/INSTALL.md:46`, `:67-71`, `:157`, `.env.example:16-18`, `install.sh:150-152`). 그 가운데 세 곳(`docs/INSTALL.md`, `.env.example`, `install.sh`)은 그러지 않으면 첫 push가 실패한다(500)고 적고, README는 순서만 적는다. 현재 코드는 첫 push 사용자를 소유자로 삼고 관리자 계정을 조회하지 않는다(`app/controllers/v2/blob_uploads_controller.rb:82-93`, `app/controllers/v2/manifests_controller.rb:106-115`). 이를 고정한 시험도 있다(`test/integration/manifest_first_push_test.rb:3-12`). `config/deploy.yml:52`의 "마이그레이션에도 필요"는 소유자 없는 기존 저장소가 있을 때만 해당한다(`db/migrate/20260423221943_add_owner_identity_to_repositories.rb:10-15`).
- **권장 해결 방안**: 네 곳을 현재 동작으로 고친다. 관리자 계정의 로그인 순서는 AUTH-01의 결정에 따라 적는다.

### DOC-02 — README·설정 예시의 세부 불일치 (LOW, 확인)

| 문서·설정 예시의 서술 | 실제 |
|---|---|
| 쓰기 속도 제한 "IP당 분당 30회"(`README.md:214`) | 기본 분당 600회, 인증 헤더 기준(`config/initializers/rack_attack.rb:6-8`, `:19-24`) |
| 블롭 mount 시 `references_count` 증가(`README.md:387`) | 증가시키지 않음(`app/controllers/v2/blob_uploads_controller.rb:147-150`) |
| 매니페스트 다이제스트가 전역 유일(`README.md:402`, `:436`) | 저장소별 유일(`db/schema.rb:74`) |
| GC가 `references_count == 0`인 블롭 삭제(`README.md:452`) | `<= 0`이면서 유예 1시간이 지나고 실제 참조가 없는 블롭(`app/jobs/cleanup_orphaned_blobs_job.rb:28-33`) |
| `Layer`가 `(manifest_id, blob_id)` 유일(`README.md:439`) | INT-02를 고치면 바뀜 |
| Puma 워커 기본 1(`.env.example:38`, `config/deploy.yml:61-62`) | 기본 2(`config/puma.rb:12`, `README.md:148`) |

- **권장 해결 방안**: INT-02·INT-05·INT-06·SEC-04·SEC-05·PERF-01이 끝난 뒤 한 번에 고친다.

### DOC-03 — 표준 문서의 템플릿 잔재 (LOW, 확인)

- **기술적 근거**: `docs/standards/TOOLS.md:53-57`은 이 저장소에 없는 `playwright-ruby-client`, 경매 스크레이퍼, "`package.json` 없음", `test/system/`을 적는다(실제로는 `package.json`과 Node 기반 Playwright가 있다). `:94-100`은 없는 환경 변수(`USE_MOCK`, `LLM_PROVIDER`)와 dotenv를 적는다. `docs/standards/STACK.md:10`, `:13`, `:117`에도 같은 잔재가 있다. `TOOLS.md:65`의 `bin/ci` 단계 설명은 QA-01과 같은 불일치다.
- **권장 해결 방안**: 없는 도구·기능 서술을 지우고 실제 구성(Minitest, Node 기반 Playwright)으로 고친다.

### DOC-04 — 사전 등록 점검표의 현행화 (MEDIUM, 확인)

- **기술적 근거**: ADR-0003은 이 점검표를 실제 서버 배포마다의 게이트로 두고 미완료 83건이라고 적는다(`docs/decisions/ADR-0003-transition-stage-setup-to-launch.md:25-26`). 그런데 미완료로 남은 항목 가운데 일부는 이미 해결되었거나 전제가 사라졌다. 아래 목록에서 파일 이름 없이 적은 줄 번호는 모두 `docs/PRE_SERVER_REGISTRATION_TODO.md`의 것이다.
  - B12(`:330-345`): 완료 기준이 "`/v2/`가 401과 `WWW-Authenticate`를 돌려준다"와 "`docker login`이 `Login Succeeded`를 낸다"이다. 익명 pull의 기본값은 켜짐이고(`config/initializers/registry.rb:3-4`), 그때 `/v2/`는 인증 없이 200을 돌려준다(`app/controllers/v2/base_controller.rb:36-48`, 실행 결과는 2.2절). 기본 설정에서는 첫 기준이 통과하지 못하고, 인증 요구가 없으므로 `docker login`의 성공도 토큰이 맞다는 증거가 되지 못한다고 판단한다(Docker 클라이언트로는 실측하지 않았다). 토큰은 push 단계에서 검증된다. B12의 선행에는 익명 pull 결정(D3)이 없어서, 이 기준이 어느 설정을 전제하는지 적혀 있지 않다.
  - B13·B14(`:347-383`): 관리자 계정을 조회하던 코드가 없어졌다(DOC-01 참고). B16의 "관리자가 이미 있어야 한다"(`:405`)와 H16의 "관리자 메일이 비면 첫 push에서 500"(`:728-729`)도 같은 전제에 서 있다.
  - 첫 배포 런북 5–8단계(`:1129-1139`): 로그인을 먼저 하고 `REGISTRY_ADMIN_EMAIL`을 나중에 설정하라고 적는다. 현재 코드에서는 이 순서로 관리자가 생기지 않는다(AUTH-01).
  - H4(`:518-537`): 재push 참조 수 누수는 고쳐졌다(`app/services/manifest_processor.rb:104-108`).
  - H5(`:539-557`): 정리 기준을 세션 시작 시각으로 적어, 진행 중인 업로드를 지우는 문제(INT-04)가 남는다.
  - M4(`:979-988`): 선행으로 적힌 H4는 이미 고쳐졌고, 방금 push한 태그가 지워지는 경우(INT-01)가 완료 기준에 없다.
  - H30(`:931-943`): `docker-compose.yml`이 생겼다.
  - H31(`:945-956`): README가 기본값 `true`로 고쳐졌다(`README.md:154`).
  - B10·H20(`:281-299`, `:787-801`): TLS 설정이 환경 변수로 바뀌어(`config/environments/production.rb:32-37`) 적힌 줄 번호와 절차가 맞지 않는다.
  - H6(`:559-576`): `current_user` 조건이 익명 pull 상태에서는 토큰을 보낸 요청에도 비어 있다는 점이 빠져 있다(SEC-05). 적힌 줄 번호(`manifests_controller.rb:120-133`)도 현재 코드(`app/controllers/v2/manifests_controller.rb:144-157`)와 다르다.
  - H11(`:658-670`): Thruster 시간 제한(OPS-01)과 kamal-proxy 기본값(OPS-02)이 빠져 있다.
  - H17(`:740-752`): 완료 기준이 "한 주소에서 31번째 POST가 429"인데, 현재 기본 한도는 분당 600회이고 키는 인증 헤더 기준이다(`config/initializers/rack_attack.rb:6-8`, `:19-24`). SEC-04의 우회도 다루지 않는다.
  - B18·H13(`:461`, `:690`, `:699`): H13은 B18의 선행이라고 적으면서 선행 칸에는 B18을 적어 순서가 서로 물린다(OPS-05).
  - B18(`:439-461`): 백업 절차에 DB 백업과 블롭 복사 사이의 삭제와 INT-09 수정 전의 블롭 덮어쓰기를 다루는 조건이 없고, 복구 연습에 블롭 대조가 없다(OPS-05).
  - H12(`:672-684`): "`RAILS_MAX_THREADS`(또는 `PUMA_THREADS`)"를 정하라고 적지만, `PUMA_THREADS`만 정하면 연결 풀은 그대로다(OPS-04).
- **권장 해결 방안**: 항목을 해결·무효·유효로 다시 분류하고, 이 문서의 새 항목(SEC-01, OPS-01, OPS-02 등)을 반영한다. 게이트 문서이므로 INT-01·OPS-01·OPS-02·OPS-04·OPS-05·INT-04·SEC-04·AUTH-01의 결과가 나온 뒤에 한다.

## 6. Codex 적대 리뷰 기록

초안을 쓴 뒤 Codex를 읽기 전용으로 돌려 문서를 저장소 실물과 대조했다(`codex exec -s read-only -m gpt-6.1-terra -c model_reasoning_effort=high`, 라운드마다 새 독립 세션).  
25라운드까지는 문서에 빠진 결함을 심각도와 상관없이 모두 지적으로 세고 반영했다. 그러다 보니 MEDIUM 이하의 새 누락이 라운드마다 나와 지적 수가 0으로 줄지 않았다. 그래서 25라운드 반영부터는 문서 자체의 오류(틀린 주장·근거·모순·선후관계)와 빠진 CRITICAL·HIGH 결함만 반영하고, MEDIUM 이하의 새 누락은 2.4절에 기록만 한다. 26라운드부터는 Codex에도 같은 기준으로 지적을 세도록 지시했다.

| 라운드 | 지적 수 | 반영 내용 |
|---|---|---|
| 1 | 8 | (1) SEC-01의 기존 데이터 정리를 "블롭 행 삭제"에서 "블롭 행·매니페스트 config·레이어를 함께 조사하고 매니페스트 단위로 정리"로 고침 · (2) INT-01에 "pull 이력이 오래된 기존 매니페스트에 새 태그를 붙인 경우"를 추가하고 권장 방안을 태그별 push 시각 비교로 고침 · (3) 재업로드 때 유예 시각이 갱신되지 않는 점을 검증하다가 재업로드 자체가 422로 실패함을 확인해 INT-03을 새로 추가하고 SEC-02의 선행으로 둠 · (4) PERF-01에 `touch` 축소가 보호 시간을 줄인다는 제약을 추가 · (5) 태그 없는 매니페스트의 무유예 삭제를 경합 의심에서 떼어 확인 항목 INT-05로 분리 · (6) AUTH-01에 로그인 때 동기화만으로는 회수되지 않는다는 점과 PAT 사례를 추가 · (7) OPS-05를 선행 없는 병행 항목으로 앞당김 · (8) OPS-04의 "로그가 제한 없이 쌓인다"를 "Compose 파일에 회전 설정이 없다"로 고침 |
| 2 | 4 | (1) 업로드 세션 정리가 시작 시각만 보아 진행 중인 업로드를 지우는 결함을 재현으로 확인하고 INT-04에 넣어 HIGH로 올림(순서도 앞당김) · (2) INT-01에 "같은 태그·같은 다이제스트 재전송은 태그 시각을 갱신하지 않는다"는 세 번째 경우와 권장 방안 보완을 추가 · (3) 0단계 게이트에서 운영 DB 정리를 떼어 백업 뒤인 1단계 게이트로 옮김 · (4) `latest` 제외가 `RETENTION_PROTECT_LATEST=true`(기본값)일 때만이라는 조건을 명시 |
| 3 | 10 | (1) INT-01을 CRITICAL로 올리고 순서를 2번째로 앞당김. 심각도는 영향으로 매기고 발생 조건은 따로 적는다는 기준을 3절에 명시하고, 같은 기준으로 INT-05를 HIGH로 올림 · (2) 결론 요약의 SEC-01 문장에 "매니페스트 삭제와 1시간 유예 뒤"를 명시 · (3) 2.4절에서 D2·D3·D7을 "확정 설계"가 아니라 "미결정 결정 항목"으로 바로잡음 · (4) OPS-05에 기존 계획의 선행(B4·H1·D4)을 명시 · (5) INT-04에서 요청 하나의 제한과 세션 전체 수명을 구분해, 여러 청크 세션은 지금도 해당함을 명시 · (6) INT-04 권장 방안에 삭제 직전 재확인과 정리·수신 동기화를 추가 · (7) INT-06을 규격과 기존 시험 계획이 충돌하는 결정 항목으로 바꿈 · (8) SEC-03에 PAT의 "90일 표시와 무기한 동작" 불일치를 적고 MEDIUM으로 올림 · (9) PERF-01의 `last_used_at` 갱신을 "인증 절차가 도는 요청"으로 한정 · (10, 의심) 보존 잡과 태그 push의 경합을 INT-07에 추가. 아울러 기존 시험 계획(`docs/qa-audit/TEST_PLAN.md`)의 기대값과 다시 대조해 INT-01·INT-03·INT-04·INT-05·SEC-02·AUTH-03에 관계를 적음. 반영 뒤 자체 점검에서 파일 이름 없이 적은 줄 번호의 대상 파일을 명시하고, INT-04에 "Puma가 본문을 다 받은 뒤 앱을 부르므로 전송 중인 요청은 활동 시각에 잡히지 않는다"는 점과 선행 OPS-01을 추가 |
| 4 | 6 | (1) SEC-01의 유예 기준을 "매니페스트 삭제 시각"이 아니라 "블롭 행의 `updated_at`"으로 바로잡음 · (2) INT-01 요약과 표에 pull 횟수 조건과 보호 제외 조건을 명시 · (3) SEC-02의 유예를 완화책으로 표시하고, 긴 push에서 유예가 먼저 끝나는 문제를 재현으로 확인해 INT-04의 (나)로 넣음 · (4) OPS-05에 기존 백업 절차의 보완점(DB 백업과 블롭 복사 사이의 삭제)을 추가 · (5) OPS-04에 `PUMA_THREADS`와 `RAILS_MAX_THREADS`의 우선순위와 실제 값 비교 판정을 명시 · (6, 의심) 블롭 직접 삭제와 매니페스트 생성의 교차를 순서를 끼워 넣은 시험으로 확인해 INT-07에 넣고 HIGH(추정)로 올림. SEC-02의 "저장된 이미지는 손상되지 않는다"는 단정을 고침 |
| 5 | 4 | (1) 쓰기 요청 제한이 검증 전의 인증 헤더 값을 키로 써서 우회되는 결함을 재현으로 확인하고 SEC-04로 추가 · (2) INT-06을 HIGH로 올리고 순서를 INT-05 바로 뒤로 앞당김. 심각도 근거와 복구 조건을 명시 · (3) INT-01에서 "설계 의도와 어긋난다"는 단정을 지우고, 지금 동작이 문서화된 동작이며 기준 변경은 소유자 결정임을 명시 · (4) OPS-01의 확인 범위를 "Thruster가 직접 받는 요청·응답"으로 한정하고 배포 경로 전체는 미실측으로 표시. 아울러 집계 밖 의심 1건(OPS-01의 값 결정과 D5의 관계)을 선행 칸에 명시 |
| 6 | 4 | (1) 보호 정책이 켜진 저장소에서 보호 대상 이름의 새 태그를 처음 push하면 409로 거부되는 결함을 재현으로 확인하고 TAG-01로 추가 · (2) INT-06을 CRITICAL로 올려 0단계로 옮기고, 결정 전의 회피 방법을 명시 · (3) SEC-02를 HIGH로 올림 · (4) INT-06을 바꿀 때의 완료 조건에 ADR-0003의 세 가지(마이그레이션 경로·릴리스 노트·새 ADR)를 넣고, 같은 규칙을 4.4절에 모든 단계의 게이트로 적음. 아울러 표와 상세의 순서를 심각도와 선후관계에 맞춰 다시 정렬(HIGH 항목을 MEDIUM인 VAL-01·VAL-02 앞으로) |
| 7 | 4 | (1) 기존 점검표의 H28(Help 화면의 비보안 접속 안내)을 SEC-03에 넣고 기존 선행 D1을 명시. 묶음의 심각도를 HIGH로 올림 · (2) VAL-01에 참조 분류 기준이 저장과 조회에서 다른 문제를 재현(`sha512:…`·`foo:bar` 참조가 201로 저장되고 같은 참조로 조회되지 않음)과 함께 추가 · (3) 0단계 게이트를 "소유자 결정 기록"으로 바꾸고, 바꿀 때와 유지할 때의 완료 조건을 나눠 적음. INT-01을 결정 항목으로 표시 · (4) INT-05를 CRITICAL로 올려 0단계로 옮기고, 결정 전의 회피 방법과 본문이 서버에 남지 않는다는 근거를 추가. 아울러 심각도 적용 기준을 3절에 풀어 적고 같은 기준으로 INT-07을 CRITICAL(추정), OPS-04를 HIGH로 맞춤. 반영 중 자체 점검에서 SEC-03의 "정규식 시간 제한 없음"이 사실과 다름을 확인해(전역 제한 1초가 있고 그 예외를 처리하지 않음) 고침. 2.4절에 기존 점검표 항목을 옮겨 적은 기준을 명시 |
| 8 | 4 | (1) SEC-04에 유효한 토큰을 가진 사용자가 이메일의 대소문자 표기만 바꿔 한도를 새로 받는 경우를 재현으로 확인해 추가하고, 권장 방안을 "같은 토큰은 한 한도"로 보완 · (2) AUTH-01을 HIGH로 올려 4단계로 옮기고, 완료 기준(이전 관리자의 기존 PAT로 보낸 쓰기·삭제 요청의 거부)을 명시 · (3) SEC-03의 "화면 표시와 달리 무기한"이라는 표현을 지우고, 무기한 허용 여부를 기존 결정 D8의 사항으로 적음 · (4, 의심) 저장소 생성 경합에서 진 쪽이 검증 실패로 422가 되는 문제를 실제 동시 실행(모델 수준)과 순서를 끼워 넣은 요청으로 확인해 INT-08로 추가 |
| 9 | 3 | (1) INT-05의 결정 전 회피(옮기지 않는 태그를 붙여 둠)가 보존 정책을 켜지 않았을 때만 통한다는 조건과 INT-01과의 관계를 명시 · (2) 매니페스트 본문과 config 블롭에 크기 상한이 없는 문제를 VAL-01에서 떼어 VAL-03(HIGH)으로 분리하고, 16MiB 입력이 201로 받아들여지는 것을 재현으로 확인. 실제 메모리 고갈은 미측정으로 표시 · (3) AUTH-01의 완료 기준을 "소유자도 멤버도 아닌 저장소에서는 거부, 소유자·멤버로서의 권한은 유지"로 고침. 아울러 자체 점검으로 SEC-01에 수정 전 완화책, AUTH-03에 태그 변경 이력 화면의 작업자 이메일 노출, INT-07에 잡 동시 실행 제한이 없다는 점, 2.4절에 "태그 보호는 저장소 삭제를 막지 않음(설계의 범위 밖)"을 추가 |
| 10 | 3 | (1) SEC-01의 수정 전 완화책에 "살아 있는 웹 세션으로 토큰을 다시 발급할 수 있어 이미 가입한 계정은 막지 못한다"는 한계를 명시 · (2) SEC-03의 권장 방안과 4단계 게이트에 사용자 정규식 시간 초과의 처리 방식과 완료 기준을 추가 · (3, 의심) 업로드 완료의 검증과 복사 사이에 같은 세션의 청크가 끼어드는 경합을 저장 계층의 실제 동시 실행(5회 모두 재현)과 순서를 끼워 넣은 요청으로 확인해 INT-09(CRITICAL)로 추가하고 0단계에 둠. 같은 함수를 고치는 VAL-02·PERF-02의 선행에 INT-09를 넣음 |
| 11 | 3 | (1) INT-09의 권장 방안에서 "업로드 파일을 옮겨 추가를 막는다"를 뺌. 이미 파일을 연 청크 요청은 계속 쓸 수 있어서다. 임시 사본을 검증해 게시하는 방법과 세션 단위 잠금으로 바꾸고, PERF-02의 `File.rename` 제안에도 같은 조건을 붙임 · (2) VAL-01의 "저장된 이미지가 없어지지 않는다"는 단정을 고침. 본문과 다른 `sha256:` 참조로 올린 매니페스트는 태그 없이 저장되어 INT-05의 정리 대상이 됨을 명시 · (3) INT-01에 기존 계획 M4와의 관계(M4가 이미 계획한 결정·검증, 선행 H4·D3, 이 항목이 새로 더하는 것)를 적고 표시와 선행을 맞춤. 아울러 자체 점검으로 DOC-04에 B12(기본 설정에서 `/v2/`가 200이라 완료 기준과 맞지 않음)와 M4를 추가 |
| 12 | 3 | (1) INT-04의 "기준 시간을 요청 하나의 최대 전송 시간보다 길게"를 고침. 보호되는 것은 마지막 활동 뒤 (기준 시간 − 최대 전송 시간) 안에 시작한 요청뿐임을 적고, 그보다 늦은 요청은 만료로 다뤄 404로 응답하게 하며, 만료 직전에 시작한 전송과 정리가 겹치는 경우를 시험 기준에 추가 · (2) AUTH-01의 완료 기준을 역할별 권한으로 고침(소유자·`admin` 멤버는 쓰기·삭제, `writer` 멤버는 쓰기만) · (3) INT-05의 "최대 30분"을 "다음 GC 실행 때(정상 일정 30분 주기)"로 고침 |
| 13 | 2 | (1) INT-02에 색인 제거가 기존 시험 계획의 기대값(`docs/qa-audit/TEST_PLAN.md:637`)과 충돌한다는 점을 적고, README와 시험 계획을 함께 고치는 것을 완료 조건에 넣음 · (2, 의심) GC가 블롭을 고른 뒤에 조회가 유예를 갱신해도 삭제가 이어지는 교차를 순서를 끼워 넣은 시험으로 확인해 INT-07에 넣고, 권장 방안에 유예 갱신과 삭제의 동기화와 경계 시점 시험을 추가. 마운트는 참조된 블롭에서만 성공하므로 따로 한정해 적음 |
| 14 | 3 | (1) 익명 pull이 켜진 기본 설정에서 인증·횟수 제한 없는 읽기 요청이 DB 쓰기와 `pull_events` 행을 만드는 위험을 PERF-01에서 떼어 SEC-05(HIGH, 기존 H6·H18)로 분리하고 재현으로 확인. 기존 선행 D3를 명시하고 부하 영향은 미측정으로 적음. PERF-01은 나머지(인증된 요청의 갱신과 블롭 조회 갱신)만 남김 · (2) 4.3절의 "서로 다른 파일"을 고침. SEC-01과 INT-09는 둘 다 `app/services/blob_store.rb`를 고치므로 병합 순서를 맞추도록 적음 · (3, 의심) 같은 세션의 청크 요청끼리 겹치는 경우를 순서를 끼워 넣은 시험으로 확인해 INT-09에 넣음. 완료 단계의 검증이 막아 저장된 블롭은 손상되지 않음을 적고 시험 기준에 추가 |
| 15 | 4 | (1) INT-09의 "아직 저장되지 않은 다이제스트만 대상"을 고침. 존재 검사 뒤 복사가 끝나기 전에 다른 세션이 게시한 블롭도 덮어쓰는 것을 순서를 끼워 넣은 시험으로 확인해 넣고, 게시가 이미 있는 블롭을 덮어쓰지 않게 하는 조건과 시험을 추가 · (2) INT-04의 "늦게 시작한 요청은 404로 응답"이라는 단정을 고침. 앱은 본문이 도착한 뒤에야 요청을 보므로 정리 전에 도착하면 정상 처리, 정리 뒤에 도착하면 404이고, 완료 기준은 500과 어긋난 상태가 없는 것임을 명시 · (3, 의심) INT-05의 "태그로만 쓰는 흐름에는 영향이 없다"를 고침. 이전 매니페스트를 받은 pull이 길게 이어지면 남은 레이어가 지워지는 경우를 순서를 끼워 넣은 시험으로 확인해 넣음 · (4, 의심) 블롭 조회가 경로의 저장소로 한정되지 않는 점을 재현으로 확인하고, 기존 결정 D7·D3에 달린 사항으로 SEC-02와 2.4절에 기록(새 항목으로 세지 않음) |
| 16 | 1 | (1) OPS-05의 "블롭 파일은 내용이 바뀌지 않는다"는 전제를 고침. INT-09를 고치기 전에는 게시된 블롭이 덮어써질 수 있으므로, 운영 중 복사 방식의 백업은 INT-09의 코드 수정 뒤에만 쓰고 그 전에는 업로드까지 멈추거나 스냅샷으로 뜨도록 적음. 복구 연습에 블롭 내용의 다이제스트 대조를 추가하고 표·1단계 게이트·4.3절·DOC-04를 맞춤 |
| 17 | 5 | (1) 0단계 게이트와 INT-09의 시험 기준에 "다른 세션이 먼저 게시한 블롭은 뒤따른 완료 요청이 성공하든 거부되든 바뀌지 않는다"를 추가 · (2) SEC-05에 기존 H6 방안의 빈틈(익명 pull이 켜져 있으면 토큰을 보낸 읽기 요청도 `current_user`가 비어 기록이 사라짐)을 적고, 인증된 pull의 기록 유지 시험을 게이트에 넣음 · (3) 매니페스트 삭제·정리 뒤 저장소 용량(`total_size`)이 갱신되지 않는 결함을 재현으로 확인해 INT-10(MEDIUM)으로 추가. 3절의 MEDIUM 기준에 "화면의 참고 값만 틀리는 오류"를 명시 · (4) AUTH-01에서 "설정값을 바꾸면 자동 회수되어야 한다"는 단정을 지움. 확인된 문제를 런북 오류와 부여·회수 수단의 부재로 적고, 자동 동기화 여부는 정책 결정으로 표시 · (5) AUTH-02에 기존 2단계 계획의 소유권 이전 콘솔 명령과의 관계를 적고, 새로 필요한 것(운영 문서 안내, 멤버 추가·제거 절차)을 구분. 집계 밖으로 언급된 VAL-01의 심각도 재검토 의견은 영향을 INT-05에 배정한 지금 분류를 유지 |
| 18 | 2 | (1) INT-05의 유예 시간 권장안에 유예의 시작 시점(마지막 태그가 없어진 시점, 다이제스트로만 push한 경우는 저장 시각)을 명시하고, 오래된 매니페스트에서 태그를 옮긴 직후의 정리 시험을 추가 · (2) INT-05·INT-06의 "다시 push하는 것뿐"이라는 표현에 "외부 백업이 없으면"이라는 조건을 붙임 |
| 19 | 2 | (1) INT-04의 보호 시간 계산에서 요청 전송 시간의 상한을 Thruster의 제한으로만 잡은 것을 고침. 앞단 프록시가 본문을 버퍼링하는 경로에서는 그 프록시의 제한과 대기까지 합쳐 배포 경로별로 확인하도록 적고 선행에 OPS-02를 추가 · (2) SEC-03에 태그 보호 설계 문서의 `Regexp::TimeoutError` 미해결 권고를 출처로 추가하고, 그 권고(검증 경로)와 이번에 확인한 대조 경로를 구분 |
| 20 | 3 | (1) INT-10의 "어느 저장소가 디스크를 쓰는지 잘못 판단"을 고침. `total_size`는 매니페스트별 레이어 크기의 합이어서 원래도 디스크 사용량이 아님을 적고, 영향을 "지워진 매니페스트의 몫이 남는다"로 한정 · (2) SEC-03에 음수·숫자가 아닌 만료 입력이 오류 없이 무기한 토큰이 되는 것을 재현으로 확인해 넣고, 거부 검증을 권장 방안에 추가 · (3, 의심) 웹 UI의 태그 삭제와 같은 태그의 push가 교차하면 방금 push된 태그가 지워지는 것을 순서를 끼워 넣은 시험으로 확인해 INT-07에 넣고, 삭제 직전 재확인을 권장 방안에 추가 |
| 21 | 3 | (1) INT-01의 선행(기존 결정 D3)과 단계 게이트가 맞물려 막히는 것을 고침. D3를 0단계에서 INT-01보다 먼저 정하도록 표·0단계·4단계·4.3절을 맞춤 · (2) SEC-05의 게이트와 시험 기준을 D3의 결정에 따라 나눔(유지하면 성공한 익명 조회가 행을 만들지 않는 시험, 끄면 익명 요청이 거부되는 시험) · (3, 의심) 익명 조회도 조회 횟수·시각을 올려 보존 판단에 들어간다는 점을 INT-01과 SEC-05에 적고, 익명 조회를 보존 판단에 넣을지를 D3·INT-01의 결정 사항으로 둠 |
| 22 | 3 | (1) SEC-05의 위험과 완료 조건이 매니페스트 조회에만 맞춰져 있던 것을 고침. 인증·횟수 제한 없는 블롭 GET·HEAD도 요청마다 갱신한다는 것을 재현으로 확인해 넣고, H18의 결정·시험과 4단계 게이트에 블롭 조회를 포함. 읽기 제한을 두지 않기로 하면 PERF-01의 `touch` 축소를 4단계로 앞당기도록 적음 · (2) SEC-05 표의 "`pull_count`·`last_pulled_at` 갱신은 유지"라는 단정을 상세와 맞춰 D3·INT-01의 결정에 따르도록 고치고, 익명 조회를 빼기로 한 경우의 시험(익명 GET 뒤 두 값이 그대로)을 표·4단계 게이트·상세에 명시 · (3) INT-07에 고아 매니페스트 정리가 중간에 실패한 뒤 다시 돌면 참조 수가 두 번 줄어드는 것을 실패를 끼워 넣은 시험으로 확인해 넣고(블롭 삭제는 실제 참조 검사가 막음), 감소와 삭제를 한 트랜잭션으로 묶는 것과 중간 실패 뒤 재실행 시험을 권장 방안에 추가 |
| 23 | 2 | (1) INT-07에 묶여 있던 확인된 결함(고아 매니페스트 정리가 중간에 실패하면 참조 수가 어긋남)을 INT-11(MEDIUM, 확인)로 분리해 표·집계·단계에 따로 올리고, INT-07의 동시 재현 결과와 상관없이 3단계에서 INT-07보다 먼저 고치도록 순서를 명시 · (2, 의심) V2 매니페스트 삭제의 보호 검사와 태그 추가가 교차하는 경우를 순서를 끼워 넣은 시험으로 확인해 INT-07에 넣음. 결과는 보호 태그의 삭제가 아니라 삭제 요청의 예외(운영에서는 500)와 되돌림이었고, 그것을 막아 주는 것이 `dependent: :nullify`와 NOT NULL의 불일치뿐이라는 점과 잠금 안의 재검사·시험을 권장 방안에 추가. 2.3절의 재현 범위 서술도 현행화 |
| 24 | 1 | (1) 웹 UI의 태그 삭제와 보존 잡이 삭제 이력을 적은 뒤 트랜잭션 없이 태그를 지워, 중간에 실패하면 태그는 남고 삭제 이력만 남는 결함(재시도하면 이력 2건)을 실패를 끼워 넣은 시험으로 확인. 같은 유형인 INT-11(트랜잭션 없는 삭제·정리 경로)에 넣어 항목 이름·표·상세를 넓히고, 선행에 보존 잡의 기준을 정하는 INT-01을 추가 |
| 25 | 4 | (1) AUTH-01의 완료 기준이 "설정을 바꾼 뒤"로만 적혀 수동 회수 방안과 맞지 않던 것을 고침. 표·4단계 게이트·상세를 "정한 방법으로 회수한 뒤"로 맞춤 · (2) AUTH-02의 "push할 수 있는 사람은 소유자와 전역 관리자뿐"에 조건(멤버를 등록할 수단이 없어서이고, 등록된 `writer`·`admin` 멤버는 push 가능)을 붙임 · (3) 매니페스트가 선언한 크기를 블롭과 대조하지 않는 점은 재현으로 확인했으나 MEDIUM 이하의 새 누락이어서 항목으로 올리지 않고 2.4절에 기록 · (4) 기존 점검표의 B18과 H13이 서로를 선행으로 가리키는 것을 OPS-05와 DOC-04에 적고 순서(저널 모드 확인 → 첫 백업과 무결성 검사)를 풀어 적음 |
| 26 | 1 | (1) 25라운드에 2.4절에 적은 "서버가 쓰는 크기 값은 실제 크기여서 영향이 그 이미지에 한정된다"는 단정을 고침. 블롭 행이 이미 있는 경우로 한정하고, 행이 없을 때는 push가 선언된 크기로 행을 만들어 다른 이미지의 용량 표시에도 들어간다는 점을 구분해 적음. 이 라운드부터 지적은 문서 자체의 오류와 빠진 CRITICAL·HIGH 결함만 셈 |
| 27 | 1 | (1) OPS-05의 백업 선행 조건이 표·선행 설명("운영 중 복사는 INT-09 수정 뒤에만")과 4.3절·권장 방안("수정 전에도 업로드를 멈추면 가능")에서 엇갈리게 읽히던 것을 고침. 백업 방식을 둘로 나눠(스냅샷이나 업로드·삭제·GC를 모두 멈춘 복사는 언제든 가능, 업로드를 멈추지 않는 복사는 INT-09 수정 뒤에만) 표·상세·4.3절을 같은 말로 맞춤 |
| 28 | 1 | (1) 27라운드에 고친 OPS-05의 문장에서 "복사"의 대상이 블롭 폴더라는 한정이 빠져, DB 파일도 복사해도 되는 것처럼 읽히던 것을 고침. DB는 기존 계획대로 온라인 백업으로 뜨고 파일을 그대로 복사하지 않는다는 점과 그 이유(조회 요청도 DB에 씀)를 적고, 보완 조건이 블롭 폴더의 복사에 관한 것임을 표·상세·4.3절에 명시 |
| 29 | 3 | (1) SEC-01의 영향 범위 "`rails` 사용자가 쓸 수 있는 모든 파일"을 "지울 수 있는 파일(폴더에 쓰기 권한이 있고 경로에 닿을 수 있는 파일)"로 좁힘 · (2) DOC-01의 "네 곳이 500이라고 안내"를 고침. 네 곳 모두 선 로그인을 요구하고 그 가운데 세 곳만 500을 적으며 README는 순서만 적는다고 구분 · (3) DOC-02 표의 "README의 워커 기본값이 다름"을 고침. 틀린 값은 `.env.example`과 `config/deploy.yml`의 주석에 있고 README는 코드와 같다고 적고, 상세의 표 머리와 항목 이름을 맞춤. 셋 다 LOW이고, 빠진 CRITICAL·HIGH 결함은 없다는 판정 |
| 30 | 0 | 새 지적 없음. Codex는 문서 형식과 확인·의심 구분, 기존 계획·ADR과의 충돌 여부, 선후관계, 주요 재현 주장(경로 탈출, 업로드 완료 경합, 태그 없는 매니페스트 정리)의 코드 대조에서 지적할 것을 찾지 못했다고 보고함. 임시 재현 시험과 실제 배포 환경의 동시 요청은 Codex가 다시 실행하지 않았음 |

## 7. 과설계 검토 반영 (2026-12-07)

이 문서에 대한 적대·과설계 리뷰의 지적을 코드와 대조해 판정하고, 바로 고칠 수 있는 항목을 반영했다.  
3·4절의 표와 단계는 조사 당시의 기록으로 두고 고치지 않는다. 앞으로의 실행 순서는 이 절의 세 묶음(7.3절)이 대신한다.

### 7.1 지적별 판정

| 지적 | 판정 | 근거 |
|---|---|---|
| 35개 항목·8단계가 점검표와 겹치는 두 번째 백로그다 | 일부 수용 | 이 문서는 점검표의 미완료 항목을 옮기지 않았고(2.4절) 겹치는 것은 `[기존]`으로 원본을 가리켜 완전한 중복은 아니다. 다만 0–7단계와 단계 게이트는 한 대의 SQLite 레지스트리에 무겁다. 단계 대신 7.3절의 세 묶음으로 실행하고, 점검표 현행화(DOC-04)는 3묶음에서 한 번에 한다 |
| 버그 수정·문서 명확화에도 ADR-0003의 세 조건을 요구한다 | 일부 수용 | 4.4절은 이미 "호환성이 깨지는 변경"에만 세 조건을 둔다. 그러나 그 목록의 TAG-01(코드가 문서와 다름)과 AUTH-01(런북 순서)은 문서에 맞추는 버그 수정이라 해당하지 않는다. 세 조건은 문서화된 동작을 바꾸기로 결정한 INT-01·INT-05·INT-06·AUTH-03에만 적용한다 |
| 간단한 수정(SEC-01·QA-01·OPS-01)이 OPS-05 백업 게이트에 막힌다 | 일부 수용 | SEC-01·INT-09의 코드 수정은 원래도 선행이 없었다(운영 데이터 정리만 백업 뒤). OPS-01은 1단계 게이트(백업·복구 연습) 뒤인 2단계에 놓여 실제로 늦춰졌으므로 그 연결을 없앤다. QA-01은 이번에 반영했다 |
| SEC-01은 진짜 CRITICAL이고 작은 수정이다 | 수용 | 코드로 확인. 이번에 반영(7.2절) |
| INT-09의 CRITICAL은 과장이다 | 거부 | 블롭은 저장소 전체가 공유한다. push 권한만 있으면 아직 저장되지 않은 다이제스트(예: 널리 쓰는 베이스 레이어)를 다른 내용으로 먼저 채울 수 있고, 이후 다른 사용자의 push는 "이미 있음"을 보고 그 레이어를 올리지 않는다. 3절의 심각도 기준(저장을 끝냈다고 응답한 데이터의 손상)에 맞는다. 어차피 이번에 고쳐 순서에는 영향이 없다 |
| INT-01·INT-05·INT-06은 정책 선택이다 | 수용 | 셋 다 `[결정]` 항목이다. 영향 기준의 심각도는 기록으로 두되, "즉시 차단" 단계에서 빼고 결정 묶음(3묶음)으로 옮긴다. 결정 전 회피(보존 정책을 켜지 않음, 다이제스트로만 push하지 않음, 웹 UI의 태그 삭제 사용)는 그대로 둔다 |
| INT-07(단일 노드 SQLite 경합)은 과장이다 | 수용 | 실제 동시 재현이 없는 추정이다. 잠금 설계 대신 INT-11의 트랜잭션과, GC가 `blob.reload` 뒤 `updated_at`이 유예 시간 안이면 건너뛰는 재확인으로 실용적 위험을 줄인다(2묶음) |
| `finalize_upload`를 INT-09 → VAL-02 → PERF-02로 나누지 말고 한 번에 고친다 | 수용 | 복사하면서 해시를 계산하는 한 번의 수정으로 셋 다 해결되고 세션 단위 잠금이 필요 없다. 이번에 반영(7.2절) |
| `ManifestProcessor`를 SEC-01 → INT-02 → VAL-03 → VAL-01로 나누지 말고 한 번의 검증으로 고친다 | 일부 수용 | 다이제스트 형식과 레이어 원소 형태 검사는 이번에 반영했다. 크기 상한(VAL-03)은 상한 값이 소유자 결정이어서, INT-02는 유일 색인을 지우는 마이그레이션이 필요해서, VAL-01의 나머지(참조 분류를 저장·조회·삭제에서 맞춤)는 컨트롤러를 함께 고쳐야 해서 2묶음에 둔다 |
| INT-04는 프록시 시간 계산 대신 `data` 파일 `mtime` + 넉넉한 TTL로 한다 | 수용 | `append_upload`가 `data` 파일에 덧붙일 때마다 `mtime`이 바뀌어 마지막 활동 시각으로 쓸 수 있다(`data`가 없으면 `startedat`). TTL을 6–24시간으로 넉넉히 잡으면 요청별 전송 시간 상한을 계산할 필요가 없다(2묶음) |
| SEC-05·PERF-01은 익명 pull의 `PullEvent` 생략 + `touch`·`last_used_at` 갱신 빈도 제한으로 충분하다 | 수용 | 익명 pull의 `PullEvent` 생략은 기존 H6과 같다. `touch`는 `updated_at`이 5분보다 오래됐을 때만 하면 GC 유예(1시간)와 충돌하지 않는다(2묶음) |
| AUTH-01·AUTH-02는 런북·기존 콘솔 명령으로 최소화한다 | 수용 | UI나 자동 동기화는 범위를 넓힌다. 런북 순서 수정과 콘솔 절차 문서화만 한다(3묶음) |
| 세 묶음으로 합친다 | 수용(조정) | OPS-01·OPS-04는 1묶음에 두지만, 시간 제한 값이 기존 결정 항목 D5에 걸려 있고 전체 배포 경로 실측이 필요해 이번에는 반영하지 않았다 |

### 7.2 이번에 반영한 것

- **SEC-01**: `BlobStore::DIGEST_FORMAT`과 `BlobStore.valid_digest?`(`sha256:` 64자리 또는 `sha512:` 128자리 16진수)를 추가했다. `BlobStore#path_for`는 형식이 틀리면 `Registry::DigestInvalid`를 낸다. `ManifestProcessor#validate_schema!`는 config와 모든 레이어 다이제스트를 같은 규칙으로 검사해 `400 MANIFEST_INVALID`로 거부한다. `CleanupOrphanedBlobsJob#cleanup_orphaned_blobs`는 형식이 틀린 기존 행을 만나면 파일을 건드리지 않고 경고 로그를 남긴 뒤 건너뛴다(행은 운영자 정리용으로 남김).
- **INT-09 + PERF-02(업로드 쪽)**: `BlobStore#put`이 입력을 비공개 임시 파일로 복사하면서 SHA-256을 계산하고, 요청한 다이제스트와 같을 때만 `File.link`로 게시한다. 저장되는 바이트가 곧 검증한 바이트이고, 게시는 이미 있는 블롭을 덮어쓰지 않는다(`Errno::EEXIST`면 임시 파일을 버림). `finalize_upload`의 이중 읽기와 `DigestCalculator.verify!` 호출이 없어졌다. 이미 있는 블롭을 다시 확정할 때도 검증을 위해 임시 사본을 한 번 쓴다.
- **VAL-02**: `finalize_upload`가 블록 형태의 `File.open`을 쓰고, PATCH 없이 빈 본문으로 확정하면 0바이트 블롭으로 저장한다. `Repository`의 `tag_protection_policy` enum에 `validate: true`를 붙여 목록 밖 값이 500 대신 422가 된다.
- **VAL-01 일부**: 레이어가 객체가 아니면 500 대신 `400 MANIFEST_INVALID`.
- **QA-01**: `config/ci.rb`에 `bin/rails test`와 `env RAILS_ENV=test bin/rails db:seed:replant` 단계를 추가해 ADR-0001·`TOOLS.md`의 설명과 맞췄다.
- **시험**: `test/services/blob_store_test.rb`(형식 거부, 저장소 밖 파일 불변, 확정 중 덧붙임, 빈 업로드, 임시 파일 정리), `test/services/manifest_processor_test.rb`(레이어·config 경로 탈출, 레이어 형태), `test/jobs/cleanup_orphaned_blobs_job_test.rb`(형식이 틀린 행을 건너뛰고 나머지는 정리), `test/controllers/repositories_controller_test.rb`(enum 422). 형식이 틀린 가짜 다이제스트를 쓰던 기존 시험 4건은 의도를 유지한 채 형식만 맞췄다.
- **검증**: `bin/rails test` → `735 runs, 2183 assertions, 0 failures, 0 errors, 3 skips` · `bin/rubocop` → `174 files inspected, no offenses detected` · `bin/ci` → 모든 단계 통과(종료 코드 0).

### 7.3 남은 묶음

- **1묶음(즉시, 남은 것)**: OPS-01(Thruster `HTTP_READ_TIMEOUT`·`HTTP_WRITE_TIMEOUT`)과 OPS-04(Compose의 `RAILS_MAX_THREADS`·로그 회전)의 값 결정(D5)과 반영·실측 · 운영 데이터 조사(SEC-01 권장 방안 4·5번, INT-09 권장 방안 3번. 조사는 읽기만 하므로 바로 하고 정리는 백업 뒤) · VAL-03 상한 값 결정 뒤 반영.
- **2묶음(버그 수정)**: INT-02, INT-03 + INT-08, INT-04(`mtime` + 넉넉한 TTL), INT-11 + INT-10 + INT-07 재확인 가드, SEC-02, SEC-04, TAG-01, SEC-05·PERF-01(+ PERF-02의 `dependent: :delete_all`), VAL-01의 나머지.
- **3묶음(결정·문서)**: INT-01, INT-05 + INT-06, AUTH-03, AUTH-01·AUTH-02 최소안, OPS-05, SEC-03, OPS-02·OPS-03 실측, 그리고 DOC-01–04를 결정이 끝난 뒤 한 번에 현행화.

### 7.4 2묶음과 결정 항목 반영 (2026-12-08)

7.3절의 2묶음 전부와, 1묶음 가운데 값이 정해진 OPS-01·OPS-04·VAL-03을 반영했다.  
소유자 결정 값은 Thruster 읽기·쓰기 시간 제한 각 900초, `RAILS_MAX_THREADS=16`과 서비스별 로그 `100m`×5, 매니페스트 본문·설정 블롭 각 4MiB다.  
작업공간 두 개(`write-path`, `delete-auth`)에서 시험을 먼저 쓰고 구현했으며, 단위마다 독립 리뷰와 검증을 거쳐 `main`에 반영했다.  
바뀐 동작은 `CHANGELOG.md`의 `Unreleased` 절에 모았고, `GET /v2/`의 Basic 인증 요구는 ADR-0004에 기록했다.

| 단위 | 리뷰 항목 | 반영 | 커밋 |
|---|---|---|---|
| delete-auth.OP1 | OPS-01 | `main` 직접 반영 | `0f58936` |
| write-path.R2a | INT-03 | PR #70 | `407860e` `59fefec` |
| delete-auth.OP2 | OPS-04 | PR #71 | `7f72b31` |
| write-path.R2b | INT-08 | PR #72 | `a7fdecb` `87e24ae` `793e77a` `3719904` `3fb0735` |
| write-path.R3 | INT-04 | PR #73 | `2276e82` `b630b71` `c6e7b14` `6210fa8` `50b6e4a` `a00f346` `6f492ec` `41847a9` |
| write-path.R7 | VAL-01 나머지 | PR #74 | `531d9e8` |
| delete-auth.DA1 | SEC-02, INT-07(GC 재확인) | PR #75 | `8e45120` `3fb8b6a` `9e56cf1` `acd8f8d` |
| write-path.R1 | INT-02 | PR #76 | `e7fb757` |
| delete-auth.DA4 | SEC-04 | PR #77 | `951689c` `1205b61` |
| delete-auth.DA2 | INT-11(매니페스트 삭제·고아 정리), INT-10 | PR #78 | `8637d14` `292c7eb` `922b57a` `b6586bf` |
| delete-auth.DA3 | TAG-01, INT-11(웹·보존 태그 삭제) | PR #79 | `0be6428` `66a1acc` `4cb2030` `d22a45b` `33e3439` `d63b215` |
| delete-auth.DA6 | SEC-05, PERF-01(토큰), PERF-02(`delete_all`), 기본 설정의 `docker login` 뒤 push 실패 | PR #80 | `127e2db` `72eeba1` `38e7882` `379f74f` `76ebdbe` |
| delete-auth.DA5 | PERF-01(블롭 접근 시각) | PR #81 | `eccd632` |
| write-path.D3 | VAL-03 | PR #82 | `2768231` `47abfc0` |
| delete-auth.DOC | 문서 현행화 | 이 절과 함께 | `c7b6694`(ADR-0004) `4dcb03d`(CHANGELOG) `368e081`(README) `7e6253e`(INSTALL) `aa12f8b`(점검표), 그리고 이 절을 더한 커밋 |

문서 반영: README·`docs/INSTALL.md`·`docs/PRE_SERVER_REGISTRATION_TODO.md`에서 바뀐 동작과 어긋난 문장만 고쳤다.  
점검표는 시험만으로 완료 기준이 증명되는 H6·H14만 닫고, H5·H7·H11·H12에는 진행 기록만 붙였다(Kamal·운영 확인은 열어 둠).

검증: 통합 트리(`main` `2cdc28e` 위 문서 커밋 `aa12f8b`)에서 `bin/ci` → 종료 코드 0. Setup·rubocop(`182 files inspected, no offenses detected`)·bundler-audit·importmap audit·brakeman(`No warnings found`) 통과, `bin/rails test` → `882 runs, 2817 assertions, 0 failures, 0 errors, 3 skips`, seeds 통과. 이 절을 더한 커밋은 문서만 바꿨다.

남은 것

1. **Kamal 경로 시간 제한과 900초 전송 실측 (2026-12-10 반영)**: `config/deploy.yml`에 `proxy.response_timeout: 900`을 넣었다(`f4d0fc4`). 두 배포 경로를 로컬에서 실측한 결과는 `docs/research/2026-12-10-transfer-timeout-measurement.md`에, 운영자 안내는 `docs/INSTALL.md` Transfer timeouts에 있다.
   - 처음 판단과 달리 kamal-proxy(v0.9.0, Kamal 2.10.1 기본)의 30초는 느린 전송을 끊지 않았다. 이 값은 요청을 앱에 다 넘긴 뒤 응답 헤더를 기다리는 시간이다. 바꾸기 전에도 983초 업로드·다운로드(96MiB, 100KiB/s)가 모두 성공했다. 응답 시작이 45초 걸리는 시험 서버는 바꾸기 전 30.0초에 `504`, 바꾼 뒤 45.0초에 `200`이었다.
   - Kamal은 kamal-proxy의 요청·응답 버퍼링을 켜므로, Thruster와 Puma는 전송을 로컬 속도로 받는다. 그래서 이 경로에서는 Thruster의 900초도 느린 클라이언트를 끊지 않는다. 대신 kamal-proxy 컨테이너 안 임시 파일에 레이어 전체가 쌓이고, 다운로드는 레이어를 다 읽은 뒤 시작한다.
   - Compose(Caddy 2.11.9)는 끝까지 흘려보내므로 Thruster의 900초가 한도다. 870초 업로드와 874초 다운로드는 성공했다. 983초 업로드는 900초에 `502`로, 971초 다운로드는 약 900초(클라이언트 907초)에 끊겼다.
   - 새로 찾은 위험: Compose 경로에서 약 100KiB/s 다운로드는 45–68초에 끊겼다. Puma 7.2.4가 10초 동안 쓰지 못한 연결을 닫기 때문이며(`WRITE_TIMEOUT = 10`, 설정 불가), Puma에 직접 받아도 62초에 끊겼다. 270KiB/s 이상에서는 끊기지 않았다. 이번 변경 전부터 있던 동작이며 고치지 않았다.
2. **주소 단위 쓰기 제한의 우회**: Thruster를 앞단 프록시 없이 직접 노출하면 클라이언트가 보낸 `X-Forwarded-For`가 접속 주소가 된다. 요청마다 이 헤더를 바꾸면 자격 증명이 없거나 틀린 요청의 주소 예산을 피할 수 있다(SEC-04 검증 보고). 운영자 안내는 `docs/INSTALL.md` Write rate limit에 있다. Compose의 Caddy가 이 헤더를 다시 쓰는지는 실측하지 않았다.
3. **저장소 삭제와 블롭 참조 수**: 웹 UI의 저장소 삭제(`RepositoriesController#destroy`)는 같은 트랜잭션에서 참조 수를 줄인다. 모델 메서드 `Repository#destroy!`만 단독으로 부르면(콘솔 등) 줄이지 않는다. 이번 변경 전부터 있던 동작이고 코드 결함은 아니다(INT-11 단위 결과의 문장을 검증 보고가 이렇게 정정).
4. **INT-04 수용 위험**: 업로드 세션 정리가 세션 폴더를 옮긴 뒤 최근 활동을 보고 되돌리려다 그 이름 바꾸기가 실패하면, 다음 정리가 그 세션을 지운다. 그 세션의 다음 요청은 404로 끝나고 클라이언트가 업로드를 다시 시작한다. 소유자가 2026-12-07에 잔여 위험으로 수용했다.
5. **`GET /v2/` Basic 인증 요구(ADR-0004)**: ADR, `CHANGELOG.md` 항목, `docs/INSTALL.md` 업그레이드 안내를 반영했다. 레거시 이미지 저장소(overlay2)를 쓰는 Docker의 익명 `docker pull`은 이제 `docker login`이 필요하다. containerd 저장소 Docker·crane·podman의 익명 pull은 측정하지 않았다. 모든 클라이언트의 익명 pull이 필요해지면 Bearer 토큰 방식(ADR-0004 선택지 2)을 검토한다.
6. **잠금 없는 경합**: 삭제·정리 경로는 트랜잭션과 재확인으로 막았지만, 마지막 확인과 파일 삭제 사이의 경합은 기획대로 남는다. 블롭 접근 시각을 5분 간격으로 쓰므로 접근 직후 남은 유예가 55분까지 짧아질 수 있다.
7. **그대로 남은 묶음**: 1묶음의 운영 데이터 조사(SEC-01 권장 방안 4·5번, INT-09 권장 방안 3번)와 3묶음 전부(INT-01, INT-05 + INT-06, AUTH-03, AUTH-01·AUTH-02, OPS-05, SEC-03, OPS-02·OPS-03 실측, DOC-01–04).
8. **배포 준비**: 다음 배포판은 호환성이 깨지는 변경(`GET /v2/` 401, `PUMA_THREADS` 무시, 4MiB 상한)을 담으므로 유의적 버전 기준으로 MAJOR 대상이다. 버전 이름과 `PROJECT_STATE.md` 갱신은 소유자가 정한다. 레이어 색인 마이그레이션은 기동할 때 `db:prepare`로 적용된다.

### 7.5 3묶음 결정 항목 반영 (2026-12-10)

7.3절 3묶음 가운데 소유자가 2026-12-10에 정한 네 항목(INT-01, INT-05, INT-06, AUTH-03)을 반영했다.  
네 항목 모두 문서에 적힌 동작을 바꾸므로, ADR-0003에 따라 항목마다 ADR(0005–0008), `CHANGELOG.md` `Unreleased`의 호환성 파괴 항목과 업그레이드 조치, `docs/INSTALL.md` Upgrading 안내를 더했다.  
시험을 먼저 써서 실패를 확인한 뒤 구현했고, 구조 변경(삭제 순서 추출)은 동작 변경과 다른 커밋으로 나눴다.

| 항목 | 소유자 결정 | 반영 | 커밋 |
|---|---|---|---|
| INT-01 | 매니페스트 pull 기준에 더해 태그 자신의 마지막 push 시각도 보존 기간보다 오래된 경우에만 삭제한다. 같은 태그·같은 다이제스트 재push도 push 시각을 갱신한다 | 태그의 push 시각 전용 열 `tags.pushed_at`을 더했다. 태그 생성·이동·같은 다이제스트 재push 때 기록하고(재push는 `TagEvent`도 `updated_at` 변경도 없음), `EnforceRetentionPolicyJob`이 `tags.pushed_at < 기준`인 태그만 고르고 잠금 안에서 다시 확인한다. 기존 태그의 실제 마지막 push는 알 수 없으므로 마이그레이션이 업그레이드 시각으로 채우고 `created_at`·`updated_at`(태그 정렬)은 그대로 둔다. 처음에는 기존 태그의 `updated_at`을 다시 쓰는 데이터 마이그레이션으로 고쳤다가(`5d291ed` `6c1b4fc`), 실제 시각과 정렬을 잃는다는 재리뷰 지적에 따라 이 열로 바꿨다. ADR-0005 | `93c8c7a` `5d291ed` `6c1b4fc` `b0ba42f` `da740d9` `80b4c2c`(`pushed_at` DB 기본값, 이전 판 코드의 태그 생성 호환) `e48af3e` |
| INT-05 | 태그 없는 매니페스트는 마지막 태그가 없어진 때(태그 이동·삭제)부터, 다이제스트로만 push한 것은 저장 시각부터 24시간 유예 뒤 삭제한다 | `manifests.untagged_at` 열과 마이그레이션(이미 태그 없는 행은 마이그레이션 시각으로 채움)을 더했다. `Tag`의 생성·이동·삭제 콜백이 값을 맞추고, 다이제스트 재push는 유예를 다시 시작한다. GC는 `Manifest::UNTAGGED_GRACE_PERIOD`(24시간)이 지난 것만 고르고 잠금 안에서 다시 확인한다. 이전 판 코드가 만든 태그 없는 매니페스트처럼 `untagged_at`이 비어 있으면 GC가 그때 유예를 시작한다(같은 실행에서는 지우지 않음). ADR-0006 | `76fc6d3` `2aa12d0`(빈 `untagged_at`의 유예 시작), 그리고 이 행을 고친 문서 커밋 |
| INT-06 | 태그 참조 DELETE는 그 태그만 지우고 `TagEvent`를 남긴다(OCI "Deleting tags"). 다이제스트 참조는 매니페스트 삭제를 유지하고, 보호 태그는 409를 유지한다 | `V2::ManifestsController#destroy`가 참조 종류로 나뉜다. 태그 참조는 그 태그의 보호만 판정하고, 남은 매니페스트는 INT-05의 유예를 따른다. ADR-0007 | `a9c2ad0`(구조) `bf1a0b7` |
| AUTH-03 | `REGISTRY_ANONYMOUS_PULL=false`이면 웹 조회 화면(저장소 목록·상세, 태그 상세·변경 이력)도 로그인을 요구한다. `true`이면 공개를 유지한다 | `ApplicationController#require_sign_in_unless_anonymous_pull!`를 두 컨트롤러의 조회 동작 앞(저장소 조회보다 먼저)에 걸었다. Help와 로그인 화면은 공개다. ADR-0008 | `ec663ac` |
| 문서 | — | ADR-0005–0008과 색인, `CHANGELOG.md`, `docs/INSTALL.md`(Configure 표와 Upgrading), README(설정 표, 인증 절, Web UI, 경로 표, 잡 표, Retention·Garbage Collection 절), `.env.example`, `docs/qa-audit/TEST_PLAN.md`(UC-V2-006, UC-UI-001, UC-AUTH-015, UC-JOB-001·002), 설계 문서의 보존 질의와 설정 설명 | `fbe821e`, 그리고 이 절을 더한 커밋 |

시험: 보존 잡의 세 재현 경우(방금 push한 태그, 오래된 매니페스트에 새 태그, 같은 다이제스트 재push)와 선택 뒤 재push, GC의 두 경우(다이제스트로만 push, 태그 이동 직후의 오래된 매니페스트)와 태그 삭제·선택 뒤 유예 재시작·다이제스트 재push, `Tag` 콜백, 마이그레이션 채움, 태그 참조 DELETE(그 태그만 삭제·마지막 태그·없는 태그·보호 판정·정책 변경·권한), 웹 조회 화면의 로그인 요구(`test/integration/web_read_access_test.rb`)를 더했다.  
새 기준과 어긋난 기존 시험(보존 잡이 방금 만든 태그를 지우기를 기대한 것, GC가 방금 태그가 없어진 매니페스트를 지우기를 기대한 것, 익명 pull을 꺼도 웹 태그 화면이 열리기를 기대한 UC-UI-006)은 의도를 새 기준에 맞춰 고쳤다.

검증: 이 브랜치(`2aa12d0` 위에 문서 수정을 얹은 작업 트리)에서 `bin/ci` → 종료 코드 0. Setup·rubocop(`187 files inspected, no offenses detected`)·bundler-audit·importmap audit·brakeman(`No warnings found`) 통과, `bin/rails test` → `918 runs, 2922 assertions, 0 failures, 0 errors, 3 skips`, seeds 통과. 처음 반영 때(`fbe821e`)는 `908 runs, 2907 assertions`로 통과했다. 이 절을 더하거나 고친 커밋은 문서만 바꿨다.

남은 것

1. **자주 다시 push하는 태그**: CI가 같은 태그를 주기적으로 다시 push하면 아무도 pull하지 않아도 그 태그는 보존 정책으로 만료되지 않는다(ADR-0005의 수용한 결과).
2. **디스크 회수 지연**: 태그를 옮기거나 지운 이미지의 공간은 24시간 유예와 블롭 유예(1시간)가 지난 뒤에 돌아온다. 바로 비우려면 다이제스트로 지운다.
3. **콜백을 거치지 않는 태그 변경**: `untagged_at`은 `Tag` 콜백으로 맞춘다. 콘솔 등에서 `update_all`·`delete_all`로 태그를 바꾸면 값이 갱신되지 않는다. 값이 비어 있는 태그 없는 매니페스트는 GC가 지우지 않으므로 데이터 손실 쪽이 아니라 남는 쪽으로 어긋난다.
4. **저장소 단위 읽기 권한 없음**: AUTH-03은 익명 방문자만 막는다. 로그인한 사용자는 모든 저장소를 읽는다(UC-AUTH-015의 단일 조직 전제).
5. **배포 준비**: 7.4절 8번의 MAJOR 판단에 태그 참조 DELETE 의미 변경(INT-06)과 웹 로그인 요구(AUTH-03)가 더해진다. `untagged_at`·`pushed_at` 마이그레이션은 기동할 때 `db:prepare`로 적용된다. 버전 이름과 `PROJECT_STATE.md` 갱신은 소유자가 정한다.
6. **그대로 남은 3묶음**: AUTH-01·AUTH-02 최소안, OPS-05, SEC-03, OPS-02·OPS-03 실측, DOC-01–04.

### 7.6 DOC-01–04 반영 (2026-12-13)

7.3절 3묶음의 DOC-01–04를 `main`(`c725607`)과 다시 대조해, 아직 어긋난 문장만 고쳤다.  
관리자 로그인 순서는 AUTH-01의 결정(ADR-0009, 판정 때마다 `REGISTRY_ADMIN_EMAIL` 대조)에 맞춰 "순서 없음"으로 적었다.

| 항목 | 그 사이 이미 해결된 것 | 이번에 고친 것 | 커밋 |
|---|---|---|---|
| DOC-01 | 없음(관리자 값 반영 방법은 ADR-0009 때 `README.md`·`docs/INSTALL.md`에 적음) | README·`docs/INSTALL.md`·`.env.example`·`install.sh`(출력 문자열만)의 선 로그인 안내와 "첫 push 500" 서술, `config/deploy.yml` 주석의 마이그레이션 서술 | `ba60fb1` |
| DOC-02 | 쓰기 속도 제한, GC 삭제 조건, `Layer` 유일 색인 | 블롭 mount의 `references_count`, 매니페스트 다이제스트 유일 범위, Puma 워커 기본값(`.env.example`·`config/deploy.yml`) | `e863fa9` |
| DOC-03 | `bin/ci`의 시험 단계(QA-01) | `TOOLS.md`·`STACK.md`의 없는 도구·기능 서술(Ruby Playwright·경매 스크레이퍼·시스템 시험·axe·`USE_MOCK`·dotenv·환경별 credentials·커밋 시점 시험 훅 등) | `18a566e` |
| DOC-04 | — | 점검표에 진행 기록을 붙이고 B14·H4·H30을 닫음(미완료 81 → 78건). 첫 배포 런북과 배포 뒤 점검을 ADR-0009와 D4에 맞춤. Kamal 2에 없는 `kamal env push`를 정정 | `1c721cc` |

검증: 닫은 항목의 근거 시험(`manifest_processor`·`manifest_first_push`·`cleanup_orphaned_blobs_job`·`anonymous_pull_regression`·`user`) → `114 runs, 284 assertions, 0 failures`.

남은 것

1. **ADR-0003의 "83건"**: Accepted ADR은 고치지 않으므로 2026-12-07 시점 기록으로 둔다. 현재 건수는 점검표의 체크 상자가 기준이다.
2. **DOC 범위 밖에서 확인한 어긋남**: README의 `credentials:edit --environment <env>`(저장소는 `config/credentials.yml.enc` 하나를 쓴다)와 `SENDFILE_HEADER` 무복사 서술(설정하는 코드 없음, 점검표 M7·D10)은 고치지 않았다.
