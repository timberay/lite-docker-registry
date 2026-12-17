# lite-registry 작업 목록

- 완료 칸: `[x]` 완료, `[ ]` 미완료
- 완료 기준의 공통 조건: 실패하는 시험을 먼저 쓰고 수정 전 실패를 확인 · 구조 변경과 동작 변경은 다른 커밋 · `bin/ci` 종료 코드 0 · 사용자에게 보이는 동작이 바뀌면 `CHANGELOG.md`의 `## Unreleased`에 기재
- 선행 칸의 `결정`은 소유자 결정이 먼저라는 뜻이다

## 2026-12-17 실구동 예상 오류 7건 (소유자 지시: 구현 기획과 작업 기록, 구현 전)

출처: 2026-12-17 실구동 관점 검토(기준 `main` `290fdef`, `lite-registry-v4.0.0`).

설계: `docs/research/2026-12-17-runtime-issues-plan.md`. 항목별 원인·권고안·기각안·위험은 그 문서의 5절에 있다.

| 완료 | ID | 작업 | 완료 기준 | 선행 | 완료 일자 |
|---|---|---|---|---|---|
| [ ] | RT-01 | 비ASCII 문자가 든 매니페스트 PUT의 500을 고친다. `ManifestProcessor#call` 첫머리에서 본문을 UTF-8로 표시하고, 유효한 UTF-8이 아니면 400 `MANIFEST_INVALID`로 거부한다 (HIGH, 설계 5.1) | 범위: `app/services/manifest_processor.rb` · 검증: `test/controllers/v2/manifests_controller_test.rb`에서 한글 주석 매니페스트 PUT이 201이고 GET이 같은 바이트와 같은 `Docker-Content-Digest`를 돌려줌 · 깨진 UTF-8 본문은 400 `MANIFEST_INVALID` | 없음 | |
| [ ] | RT-02 | 확정 중 강제 종료로 남은 `blobs/*/*/*.tmp`를 정리한다. `BlobStore`에 `UPLOAD_TTL`(24시간)보다 오래된 임시 파일을 지우는 메서드를 두고 `CleanupOrphanedBlobsJob`에서 부른다. 잠금은 두지 않는다(24시간 넘게 멈춘 확정의 임시 파일이 지워지면 그 요청이 500 또는 404 `BLOB_UPLOAD_UNKNOWN`으로 실패하고 레이어를 다시 올려야 하는 잔여 위험. 잘못된 블롭 게시는 없음) (MEDIUM, 설계 5.2) | 범위: `app/services/blob_store.rb`, `app/jobs/cleanup_orphaned_blobs_job.rb` · 검증: `test/services/blob_store_test.rb`에서 25시간 된 임시 파일은 지워지고 새 임시 파일과 게시된 블롭은 남음 · `test/jobs/cleanup_orphaned_blobs_job_test.rb`에서 잡 실행이 오래된 임시 파일을 지움 | 없음 | |
| [ ] | RT-03 | `manifests.config_digest` 색인을 더하는 마이그레이션을 추가한다 (MEDIUM, 설계 5.3) | 범위: `db/migrate`, `db/schema.rb` · 검증: `test/migrations/`의 기존 형식을 따른 시험에서 `config_digest` 조회의 `EXPLAIN QUERY PLAN`이 색인을 씀 | 없음 | |
| [ ] | RT-04 | 웹 UI의 저장소 삭제를 묶음 SQL로 바꾼다. 한 트랜잭션은 유지하고, 블롭별 참조 수를 한 번에 줄인 뒤 자식 행을 `delete_all`로 지운다 (MEDIUM, 설계 5.4) | 범위: `app/controllers/repositories_controller.rb` · 검증: `test/controllers/repositories_controller_test.rb`에서 삭제의 SQL 문 수가 매니페스트 수에 비례하지 않음 · 다른 저장소와 공유하는 블롭의 `references_count`가 실제 `Layer` 행 수와 같음 · 저장소의 자식 행(`tags`, `manifests`, `layers`, `pull_events`, `tag_events`, `blob_uploads`, `repository_members`)이 남지 않음 | 없음(우선순위는 운영 최대 저장소의 매니페스트 수에 따라 조정) | |
| [ ] | RT-05 | 실측 두 건을 수행하고 설계 문서 6절에 기록한다. (1) 로그인하지 않은 podman·skopeo가 `Authorization: Basic Og==`를 보내는지 (2) 1GB 레이어 push 중 컨테이너 `/tmp`와 데이터 볼륨의 `df` 최고치. 코드는 바꾸지 않는다 (설계 5.5) | 검증: 설계 문서 6절의 두 행에 일자·환경·결과·판정이 채워짐 · 시험용 컨테이너·볼륨·이미지를 정리하고 목록 명령으로 남은 것이 없음을 확인 | 없음 | |
| [ ] | RT-06 | 사용자·비밀번호가 모두 빈 Basic 헤더를 익명 pull에서 "헤더 없음"으로 취급한다. 판정은 방식이 `Basic`이고 자격 증명 부분이 엄격한 Base64 해석으로 정확히 `:`일 때만이다. 소유자 승인 뒤 `/supersede ADR-0004`로 대체 ADR을 만든다. `RT-05`에서 재현되지 않으면 폐기한다 (HIGH 추정, 설계 5.6) | 범위: `app/controllers/v2/base_controller.rb`, ADR-0004를 대체하는 새 ADR·ADR-0004의 `Status:`·`docs/decisions/README.md`·`PROJECT_STATE.md`, `README.md:195`, `docs/INSTALL.md:316-318` · 검증: `test/integration/anonymous_pull_regression_test.rb`에서 `Basic Og==`가 붙은 매니페스트 GET이 200 · 같은 헤더의 `GET /v2/`와 PUT은 401 · 한쪽만 빈 자격 증명은 401 · 깨진 Base64 헤더(`Basic Og==!`)는 401 · ADR 색인에 ADR-0004가 Superseded로, 새 ADR이 Accepted로 적힘 | RT-05, 결정(ADR-0004 대체) | |
| [ ] | RT-07 | 업로드 중 디스크 사용 배수와 위치(컨테이너 쓰기 계층, 데이터 볼륨)를 `docs/INSTALL.md`에 적는다. 코드는 바꾸지 않는다 (MEDIUM, 설계 5.7) | 범위: `docs/INSTALL.md` · 검증: 안내의 배수가 설계 문서 6절의 실측값과 일치 | RT-05 | |
| [ ] | RT-08 | 3단 이상 저장소 이름의 처리를 결정하고 반영한다. (가) 허용: `/v2` 경로를 다단으로 넓히고 새 ADR 작성, 시험 e15의 기대를 뒤집음 (나) 현행 유지: README와 Help에 "최대 2단" 안내 추가 (결정 항목, 설계 5.8) | 범위: (가) `config/routes.rb`, `test/controllers/v2/manifest_push_edges_test.rb`, 새 ADR, `README.md:381`과 Help 뷰(다단 이름 지원 안내) (나) `README.md`와 Help 뷰(최대 2단 제한 안내) · 검증: (가) `org/team/app` 매니페스트 PUT이 201이고 대문자 이름과 `_catalog` 동작은 그대로 · README와 Help에 다단 지원이 적힘 (나) README와 Help에 최대 2단 제한이 적힘 | 결정(3단 이름 허용 여부) | |
