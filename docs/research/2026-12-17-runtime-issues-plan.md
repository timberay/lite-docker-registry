# lite-registry 실구동 예상 오류 7건 — 구현 기획

- 작성일: 2026-12-17
- 기준: `main` `290fdef` (`lite-registry-v4.0.0`)
- 대상: 2026-12-17 실구동 관점 검토에서 찾은 7건
- 작업 목록: 저장소 루트의 `TASK.md` (`RT-01`–`RT-08`)
- 이 문서는 기획만 담는다. 코드는 바꾸지 않았다.

## 1. 결론

- 바로 고칠 수 있는 수정은 4건이다(매니페스트 인코딩, 임시 파일 정리, 색인, 저장소 삭제). 모두 하위 호환이 유지되는 수정(PATCH)이다.
- 2건은 실측이 먼저다(빈 자격 증명의 익명 pull, 업로드 중 디스크 사용 배수). 실측 결과에 따라 수정 또는 폐기한다.
- 1건(3단 이상 저장소 이름)은 결함이 아니라 2026-04-24에 운영자가 확정한 설계다. 뒤집을지는 소유자 결정이다.
- 권장 순서: `RT-01` → `RT-02` → `RT-03` → `RT-04` → `RT-05`(실측) → `RT-06`·`RT-07` → `RT-08`(결정).

## 2. 큰 그림

| 단계 | 내용 | 작업 | 다음 단계로 가는 조건 |
|---|---|---|---|
| 1 | 선행 없는 수정 | `RT-01`, `RT-02`, `RT-03`, `RT-04` | 작업마다 실패 시험 → 구현 → `bin/ci` 통과 |
| 2 | 실측 | `RT-05` | 두 측정의 결과 기록 |
| 3 | 실측에 달린 작업 | `RT-06`, `RT-07` | `RT-06`은 실측에서 재현되고 소유자가 ADR(아키텍처 결정 기록)-0004 대체를 승인한 경우만 |
| 4 | 결정 항목 | `RT-08` | 소유자 결정 |

- 1단계의 네 작업은 서로 독립이다. 순서는 사용자에게 드러나는 실패가 큰 것부터다.
- 배포판: 1단계만 담으면 PATCH(`lite-registry-v4.0.1`)다. `RT-08`을 허용으로 결정해 함께 담으면 새 기능이 들어가므로 MINOR(`lite-registry-v4.1.0`)다. 최종 버전 이름은 소유자가 정한다.

## 3. 소유자 결정이 필요한 지점

| 결정 | 선택지 | 권고 | 걸린 작업 |
|---|---|---|---|
| 3단 이상 저장소 이름을 허용할지 | (가) 허용: `/v2` 경로를 다단으로 넓히고 새 ADR 작성 (나) 현행 유지: README·Help에 "최대 2단" 안내만 추가 | 근거가 갈린다. 5.8절 참고 | `RT-08` |
| ADR-0004의 "헤더가 있으면 항상 판정"에 빈 자격 증명 예외를 둘지 | (가) 예외를 두고 `/supersede ADR-0004`로 대체 ADR 작성 (나) 두지 않음 | 실측에서 재현되면 (가) | `RT-06` |
| 운영에서 가장 큰 저장소의 매니페스트 수 | 500개 이상이면 `RT-04`를 앞당김 | 값 확인 | `RT-04` 우선순위 |

## 4. 근거의 종류

- **확인**: 코드를 읽어 실패 경로를 끝까지 따라갔거나, 프로젝트 DB를 쓰지 않는 인메모리 스크립트로 재현했다.
- **담당 실측**: 설계 판단을 맡은 추론 담당 에이전트가 임시 DB로 잰 값이다. 개발 장비 기준이고 메인이 다시 재지 않았다. 구현 작업에서 시험으로 다시 고정한다.
- **미실측**: 실제 클라이언트·서버 기동이 있어야 확정된다.

## 5. 항목별 기획

### 5.1 RT-01 — 비ASCII 문자가 든 매니페스트 PUT이 500 (HIGH, 확인)

- **현상**: 주석(annotations)에 한글·악센트 문자가 든 매니페스트를 push하면, 레이어를 다 올린 뒤 매니페스트 PUT이 500으로 끝난다. 다시 해도 같다.
- **원인**: `app/controllers/v2/manifests_controller.rb:168`이 본문을 바이너리 문자열(`.b`)로 만든다. `app/services/manifest_processor.rb:66-78`이 그대로 저장한다. SQLite 어댑터(`activerecord-8.1.4.1`의 `sqlite3/quoting.rb:109-110`)가 바이너리 문자열을 UTF-8로 변환하다 `Encoding::UndefinedConversionError`를 낸다. `app/controllers/v2/base_controller.rb:9-29`에는 이 예외의 처리가 없다.
- **재현(확인)**: 인메모리 SQLite에서 ASCII 본문은 저장되고, 한글이 든 바이너리 본문은 `Encoding::UndefinedConversionError: "\xED" from ASCII-8BIT to UTF-8`이 났다.
- **권고안**: `ManifestProcessor#call` 첫머리에서 본문의 인코딩 표시를 UTF-8로 바꾸고(`force_encoding`), 유효한 UTF-8이 아니면 `Registry::ManifestInvalid`(400 `MANIFEST_INVALID`)로 거부한다. 바이트는 바뀌지 않으므로 다이제스트와 `size`는 그대로다.
- **기각안**: `manifests.payload` 열을 BLOB으로 바꾸는 것. 마이그레이션과 조회 경로 변경이 따르고, 깨진 UTF-8을 걸러 주지도 않는다.
- **유효성 검사가 필요한 이유(담당 확인)**: `JSON.parse`와 SQLite는 깨진 UTF-8을 통과시킨다. 검사 없이 표시만 바꾸면 깨진 본문이 저장된다.
- **먼저 쓸 실패 시험**: `test/controllers/v2/manifests_controller_test.rb` — 한글 주석이 든 매니페스트 PUT이 201이고, GET이 같은 바이트와 같은 `Docker-Content-Digest`를 돌려준다. 보조: 깨진 UTF-8 본문은 400 `MANIFEST_INVALID`.
- **함께 바뀌는 것**: `CHANGELOG.md`의 `## Unreleased`.
- **호환성**: PATCH. ADR 불필요.
- **위험·되돌리기**: 커밋 revert. 유효한 JSON은 UTF-8이므로 지금까지 저장되던 본문이 새로 거부되지는 않는다.
- **유래**: 매니페스트 크기 상한(VAL-03, PR #82)이 넣은 바이너리 읽기에서 생겼다.

### 5.2 RT-02 — 업로드 확정 중 강제 종료되면 `*.tmp`가 남음 (MEDIUM, 확인)

- **현상**: 큰 레이어의 확정(복사·해시) 중에 재배포·재기동으로 프로세스가 강제 종료되면 `blobs/<알고리즘>/<앞 두 자리>/<해시>.<난수>.tmp`가 남고, 치우는 코드가 없다. 레이어 크기만큼 디스크가 샌다.
- **원인**: `app/services/blob_store.rb:37-57`은 `ensure`로만 임시 파일을 지운다. `app/jobs/cleanup_orphaned_blobs_job.rb:27-50`은 DB 행만 본다. `script/ops/backup.sh:121`은 백업에서 제외만 한다.
- **권고안**: `BlobStore`에 `BlobStore::UPLOAD_TTL`(24시간)보다 오래된 `blobs/*/*/*.tmp`를 수정 시각 기준으로 지우는 메서드를 두고, `CleanupOrphanedBlobsJob#perform`에서 부른다.
- **잠금을 두지 않는 이유**: `put`은 한 요청 안에서 로컬 파일을 복사하고, 다 쓰면 곧바로 `File.link`로 게시한다(`app/services/blob_store.rb:40-52`). 임시 파일의 수정 시각은 쓸 때마다 갱신되지만, 복사가 멈춰 있는 동안에는 갱신되지 않는다. 그래서 24시간 넘게 멈춘 확정이 있다면 정리가 그 임시 파일을 지울 수 있다.
- **잔여 위험(수용 제안)**: 그 경우 재개된 확정은 `File.link`에서 `Errno::ENOENT`로 실패한다. 링크는 다이제스트 검증 뒤에 실행되고 실패하면 블롭 행을 만드는 단계에 가지 않으므로(`app/services/blob_store.rb:48-52`, `app/controllers/v2/blob_uploads_controller.rb:55-58`), 잘못된 블롭이 게시되거나 이미 게시된 블롭이 바뀌지는 않는다. 응답은 경로에 따라 다르다. 분할 업로드의 확정(`complete`, `app/controllers/v2/blob_uploads_controller.rb:50-56`)은 업로드 세션 폴더가 남아 있으면 500이고, 같은 24시간 기준으로 세션 정리(`app/jobs/cleanup_orphaned_blobs_job.rb:18-25`)가 세션 폴더까지 지운 뒤라면 `with_upload_session`(`app/controllers/v2/blob_uploads_controller.rb:109-115`)이 404 `BLOB_UPLOAD_UNKNOWN`으로 바꾼다. 단일 요청 업로드(`handle_monolithic_upload`, `app/controllers/v2/blob_uploads_controller.rb:128-140`)는 `with_upload_session`을 거치지 않으므로 세션 폴더가 지워졌어도 500이다. 어느 쪽이든 클라이언트가 그 레이어를 다시 올려야 한다.
- **잠금을 넣지 않는 판단**: 확정은 로컬 파일 복사라서 24시간 넘게 멈추는 경우는 드물다고 본다. 다만 이를 보장하는 시간 제한은 없다(Thruster의 900초는 전송 시간 제한이다). 드문 경우의 결과가 그 요청의 실패와 재업로드에 그치므로 잠금·동기화는 넣지 않는다.
- **기각안**: 전용 임시 폴더로 옮기는 것. `File.link`가 같은 파일 시스템을 요구하는 조건을 다시 따져야 하고 변경 범위가 커진다.
- **먼저 쓸 실패 시험**: `test/services/blob_store_test.rb` — 25시간 된 임시 파일은 지워지고, 방금 만든 임시 파일과 게시된 블롭은 남는다. 보조: `test/jobs/cleanup_orphaned_blobs_job_test.rb`에서 잡 실행이 오래된 임시 파일을 지운다.
- **함께 바뀌는 것**: `CHANGELOG.md`의 `## Unreleased`.
- **호환성**: PATCH. ADR 불필요.
- **위험·되돌리기**: 커밋 revert. 삭제 대상은 `.tmp`로 끝나는 이름뿐이므로 게시된 블롭(확장자 없음)은 대상이 아니다.

### 5.3 RT-03 — 정리 잡이 설정 블롭을 색인 없이 대조 (MEDIUM, 확인·영향은 담당 실측)

- **현상**: 30분 주기 정리 잡이 매니페스트 수가 늘수록 느려진다.
- **원인**: 이미지 설정 블롭은 참조 수를 올리지 않아(`app/models/blob.rb:38-44`) 매번 정리 후보가 된다(`app/jobs/cleanup_orphaned_blobs_job.rb:32-37`). 후보마다 `Manifest.exists?(config_digest: …)`를 실행하는데 `manifests.config_digest`에 색인이 없다(`db/schema.rb`의 `manifests` 표).
- **영향 크기(담당 실측)**: 매니페스트 1만 건에서 정리 1회가 약 12초, 색인을 두면 약 1.6초. 1천 건은 0.2초로 문제가 되지 않는다. 읽기라서 다른 쓰기를 막지는 않는다.
- **권고안**: `manifests.config_digest` 색인을 더하는 마이그레이션. 기동할 때 `db:prepare`(`bin/docker-entrypoint:5`)로 적용된다.
- **기각안**: 잡에서 참조 집합을 미리 계산하는 것. 코드가 늘고 색인 하나로 같은 효과가 난다.
- **먼저 쓸 실패 시험**: `test/migrations/`의 기존 형식(`add_untagged_at_to_manifests_test.rb` 등)을 따라, `config_digest` 조회의 `EXPLAIN QUERY PLAN`이 색인을 쓰는지 확인한다.
- **함께 바뀌는 것**: `db/schema.rb`, `CHANGELOG.md`의 `## Unreleased`.
- **호환성**: PATCH. ADR 불필요.
- **위험·되돌리기**: 색인 제거 마이그레이션. 급하지 않다(1만 건 이상에서만 체감).

### 5.4 RT-04 — 큰 저장소 삭제 중 다른 push·pull이 실패 (MEDIUM, 의심·소요 시간은 담당 실측)

- **현상**: 매니페스트가 많은 저장소를 웹 UI에서 지우는 동안 다른 쓰기 요청이 5초 대기 뒤 실패할 수 있다.
- **원인**: `app/controllers/repositories_controller.rb:44-50`이 한 트랜잭션에서 레이어마다 참조 수를 줄이고 행마다 콜백을 돌려 지운다. 다른 쓰기의 대기 한도는 5초다(`config/database.yml:10`). 매니페스트 GET도 쓰기다(`app/controllers/v2/manifests_controller.rb:218`).
- **소요 시간(담당 실측, 개발 장비)**: 매니페스트 200 / 1,000 / 3,000개(레이어 10개씩)에 1.0 / 5.3 / 17.3초, SQL 문은 최대 87,018개. 약 1,000개부터 대기 한도를 넘는다.
- **권고안**: 한 트랜잭션은 유지하고, 블롭별 참조 수를 묶음 SQL로 한 번에 줄인 뒤 자식 행을 `delete_all`로 지운다. SQL 문 수가 매니페스트 수와 무관해진다.
- **기각안**: 삭제를 백그라운드 잡으로 넘기는 것. "삭제 중" 상태와 그 사이의 push 처리가 새로 필요해 범위가 커진다.
- **주의**: 참조 수 감소 계산이 틀리면 다른 저장소와 공유하는 블롭이 일찍 정리 대상이 된다. 정리 잡은 실제 참조(`Blob#referenced?`)를 다시 확인하므로 파일 삭제까지 가지는 않지만, 시험으로 값을 고정한다.
- **먼저 쓸 실패 시험**: `test/controllers/repositories_controller_test.rb` — 삭제에 쓰인 SQL 문 수가 매니페스트 수에 비례하지 않는다. 다른 저장소와 공유하는 블롭의 `references_count`가 실제 `Layer` 행 수와 같다. 보조: 한 매니페스트에 같은 블롭이 두 번 든 경우.
- **함께 바뀌는 것**: `CHANGELOG.md`의 `## Unreleased`.
- **호환성**: PATCH. ADR 불필요.
- **위험·되돌리기**: 커밋 revert. 콜백을 건너뛰므로 `Repository`의 자식 관계(`tags`, `manifests`, `layers`, `pull_events`, `tag_events`, `blob_uploads`, `repository_members`)를 빠짐없이 지우는지 시험으로 확인한다.
- **우선순위**: 운영에서 가장 큰 저장소의 매니페스트가 500개를 넘는지에 달렸다(3절).

### 5.5 RT-05 — 실측 두 건 (선행 작업)

코드는 바꾸지 않는다. 결과는 이 문서의 6절에 기록한다.

1. **빈 자격 증명 헤더**: 로그인하지 않은 `podman pull`과 `skopeo copy`가 `Authorization: Basic Og==`를 보내는지 확인한다. 방법: 로컬 서버에 평문 HTTP로 요청하게 하고 `tcpdump -A`로 헤더를 본다. 서버 쪽 동작만 볼 때는 `curl -H 'Authorization: Basic Og==' <host>/v2/<repo>/manifests/<tag>`.
2. **업로드 중 디스크 사용 배수**: 1GB 레이어를 push하는 동안 컨테이너 `/tmp`와 데이터 볼륨의 `df` 최고치를 잰다. Puma의 임시 파일은 만든 즉시 이름이 지워져 `ls`로는 보이지 않고 `df`로만 보인다(`puma-7.2.4`의 `client.rb:567-569`, 담당 확인).

- **주의**: 시험이 끝나면 만든 컨테이너·볼륨·이미지를 정리하고 목록 명령으로 남은 것이 없는지 확인한다.

### 5.6 RT-06 — 빈 자격 증명의 익명 pull이 401 (HIGH 추정, 서버 쪽은 확인·클라이언트는 미실측)

- **현상(추정)**: `REGISTRY_ANONYMOUS_PULL=true`(기본값)에서 podman·skopeo·CRI-O 계열이 로그인 없이 pull하면 401이 된다.
- **원인**: `Authorization` 헤더가 있으면 익명 허용에서 빠진다(`app/controllers/v2/base_controller.rb:54`). 빈 이메일은 `app/services/auth/pat_authenticator.rb:10`에서 거부된다. 이 계열 클라이언트가 자격 증명이 없어도 빈 Basic 헤더를 붙인다는 부분은 추정이다.
- **권고안**: `anonymous_pull_allowed?`에서 Basic 자격 증명이 사용자·비밀번호 모두 빈 값일 때만 "헤더 없음"으로 취급한다. 한쪽만 비었거나 형식이 깨진 헤더는 지금처럼 401이다.
- **판정은 엄격하게**: 기존 인증 경로가 쓰는 `ActionController::HttpAuthentication::Basic.user_name_and_password`(`app/services/auth/v2_credentials.rb:22`)는 관대한 Base64 해석을 쓴다. 그 결과가 빈 값인지로만 판정하면 `Basic Og==!` 같은 깨진 헤더도 빈 자격 증명으로 읽힐 수 있다. 방식이 `Basic`이고 자격 증명 부분이 엄격한 Base64 해석으로 정확히 `:`일 때만 예외로 둔다.
- **기각안**: Bearer 토큰 방식(ADR-0004의 선택지 2). 범위가 훨씬 크다.
- **ADR**: ADR-0004의 결정 문구("`Authorization` 헤더를 보낸 요청은 익명 엔드포인트에서도 검증", `docs/decisions/ADR-0004-…md:33-35`)를 일부 뒤집는다. 취지(낡은 자격 증명을 감춰 성공으로 보이게 하지 않음)는 유지된다. Accepted ADR은 본문을 고칠 수 없으므로, 소유자 승인 뒤 `/supersede ADR-0004`로 새 ADR을 만든다. 새 ADR은 ADR-0004의 결정을 그대로 옮기고 빈 자격 증명 예외만 더한다. ADR-0004의 `Status:`와 `docs/decisions/README.md` 색인, `PROJECT_STATE.md`의 Locked Decisions도 함께 갱신한다.
- **쓰기 제한과의 관계(담당 확인)**: 익명 경로는 GET·HEAD뿐이고 쓰기 제한(`config/initializers/rack_attack.rb:22`)은 그 밖의 메서드만 세므로 영향이 없다.
- **먼저 쓸 실패 시험**: `test/integration/anonymous_pull_regression_test.rb` — `Authorization: Basic Og==`가 붙은 매니페스트 GET이 200. 보조: 같은 헤더의 `GET /v2/`와 PUT은 401, 한쪽만 빈 자격 증명은 401, 깨진 Base64 헤더(`Basic Og==!`)는 401.
- **함께 바뀌는 것**: `README.md:195`, `docs/INSTALL.md:316-318`의 "항상 검증" 문장, `CHANGELOG.md`의 `## Unreleased`, ADR-0004를 대체하는 새 ADR과 `docs/decisions/README.md` 색인, `PROJECT_STATE.md`.
- **호환성**: PATCH(401이던 요청이 200이 됨, 기존에 성공하던 요청은 그대로).
- **선행**: `RT-05`의 1번에서 재현될 것, 소유자의 ADR-0004 대체 승인. 재현되지 않으면 이 작업은 폐기한다.
- **위험·되돌리기**: 커밋 revert.

### 5.7 RT-07 — 업로드 중 디스크 사용 안내 (MEDIUM, 의심)

- **현상(추정)**: 레이어 하나를 올리는 동안 순간적으로 레이어 크기의 2–3배 공간이 필요하다. 첫 사본은 데이터 볼륨이 아니라 컨테이너 쓰기 계층(`Dir.tmpdir`)에 쌓인다.
- **원인(확인)**: Puma는 112KiB를 넘는 요청 본문을 임시 파일로 먼저 받는다(`puma-7.2.4`의 `client.rb:567-569`). 그 뒤 `uploads/<uuid>/data`에 붙이고(`app/services/blob_store.rb:88-96`), 확정 때 블롭 임시 파일로 다시 복사한다(`app/services/blob_store.rb:106-111`).
- **권고안**: 코드는 바꾸지 않는다. `RT-05`의 2번 실측값으로 `docs/INSTALL.md`의 디스크 여유 안내(`docs/INSTALL.md:159` 부근)에 배수와 위치(컨테이너 쓰기 계층, 데이터 볼륨)를 적는다.
- **기각안**: `TMPDIR` 기본값을 볼륨으로 바꾸는 것(실측 전에는 근거가 없고, 볼륨에 임시 파일 정리 책임이 생긴다). 확정 때의 복사를 없애는 것(`app/services/blob_store.rb:30-33`이 보장하는 "검증한 바이트가 곧 저장되는 바이트"가 깨진다).
- **호환성**: 문서만. 시험 없음.
- **선행**: `RT-05`의 2번.

### 5.8 RT-08 — 3단 이상 저장소 이름 (결정 항목)

- **사실**: `/v2` 경로는 `:name`과 `:ns/:name` 두 형태만 정의한다(`config/routes.rb:37-38`, `:44`, `:60`). `/v2/org/team/app/…`은 경로가 없어 레지스트리 형식 JSON이 아닌 일반 404가 된다(`recognize_path`로 확인).
- **이것은 결함이 아니다**: 2026-04-24에 운영자가 "내부 단일 조직 레지스트리이므로 2단(`org/app`)이 최대"로 확정했고(`docs/qa-audit/TEST_PLAN.md:90`), 3단 거부를 시험이 고정한다(`test/controllers/v2/manifest_push_edges_test.rb:280-292`).
- **남은 문제**: 이 제한이 README·`docs/INSTALL.md`·Help 화면에는 없다. `README.md:381`은 "`:ns/:name` 지원"만 적는다. 3단 이름으로 push한 사용자는 원인을 알 수 없는 404를 본다.
- **선택지**
  - (가) **허용**: `config/routes.rb:60-74`의 2단 전용 묶음을 지우고 `:name` 제약을 현행 세그먼트 패턴의 `/` 반복으로 넓힌다. 인메모리 경로표로 1–4단 매칭, 대문자 거부, `_catalog` 무영향을 확인했다(담당 확인). 시험 e15의 거부 기대를 뒤집고, 새 ADR을 쓴다. 새 기능이므로 MINOR다.
  - (나) **현행 유지**: 코드는 그대로 두고 README와 Help에 "저장소 이름은 최대 2단"을 적는다. 문서만 바뀐다.
- **판단 근거**: 추론 담당은 (가)를 권고했다. 이유는 ADR-0003으로 프로젝트가 Launch 단계가 되어 "내부 단일 조직" 전제가 약해졌다는 것이다. 반대 근거는 이것이 요청된 적 없는 기능 확장이고, 시험이 "의도를 확인하고 바꾸라"고 명시한다는 것이다. 3단 이름을 쓰려는 사용자가 실제로 있는지가 판단 기준이다.
- **문서 안내**: (가)로 정하면 README와 Help에 다단 이름 지원을 적는다. (나)로 정하면 최대 2단 제한을 적는다. 결정이 늦어지면 그동안은 현행 제한(최대 2단)을 먼저 안내해 둘 수 있다.
- **하지 않는 것**: 대문자 이름용 `NAME_INVALID` JSON 응답. 규격상 거부가 맞고 클라이언트가 보통 미리 막는다.

## 6. 실측 기록

`RT-05`를 수행한 뒤 채운다.

| 측정 | 일자 | 환경 | 결과 | 판정 |
|---|---|---|---|---|
| 빈 자격 증명 헤더 (podman·skopeo) | — | — | — | — |
| 업로드 중 디스크 사용 배수 | — | — | — | — |

## 7. 공통 완료 기준

- 실패하는 시험을 먼저 쓰고, 수정 전에 실패하는 것을 확인한다(프로젝트 규칙: TDD).
- 구조 변경과 동작 변경은 다른 커밋으로 나눈다.
- `bin/rails test <해당 시험 파일>`과 `bin/ci`가 종료 코드 0으로 끝난다.
- 사용자에게 보이는 동작이 바뀌면 `CHANGELOG.md`의 `## Unreleased`에 적는다.

## 8. 하지 않기로 한 것

- Bearer 토큰 인증 방식 도입
- 저장소 삭제용 백그라운드 잡
- 대문자 저장소 이름용 `NAME_INVALID` 응답
- `TMPDIR` 기본값 변경과 확정 때의 복사 제거
- `manifests.payload` 열의 BLOB 전환

## 9. 이미 기록돼 있어 이 기획에서 뺀 것

- 최신 Docker 기본 빌드의 이미지 인덱스·증명(provenance) push가 415 (OPS-03, 실측 미완)
- 레거시 Docker 클라이언트의 익명 pull은 `docker login` 필요 (ADR-0004)
- Compose 경로에서 약 270KiB/s보다 느린 다운로드 끊김 (`PROJECT_STATE.md`)
- 레이어 업로드 뒤 매니페스트 PUT까지 1시간이 넘으면 그 레이어가 정리됨 (INT-04 (나))

## 10. 확인하지 못한 범위

- 서버 기동과 실제 클라이언트 push·pull은 하지 않았다.
- ADR-0005–0009 본문, `db/migrate` 본문, `script/ops` 대부분, Help·저장소 상세·토큰 뷰, 1.x·2.x 업그레이드 절은 읽지 않았다.
- 다운로드가 Puma 스레드를 점유하는지(Thruster의 파일 직접 전송 동작 여부)는 판정하지 못했다.
