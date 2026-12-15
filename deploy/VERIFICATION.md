# Kết quả xác minh CI/CD local

Root Hospital `4a7f5cdaa991bb88b0482737abc6fc1d2fc23f5a`, nhánh `develop`.
Gitlink của root:

| Checkout | SHA |
| --- | --- |
| Web | `8672620537011d7b6a5093f2e788d75b67069ed5` |
| User | `2646b6b87d4c7bc306e606a7f078bd14bf32cd43` |
| Hospital | `40a398cf2ced8342a03ad6eb8b1602095b20c9cf` |
| JWKS | `ce012c84f1a1acc8f9b3a0a3039906b37be3332c` |

Docker Desktop chạy Linux amd64, Engine 29.10.1, Compose 5.8.1. Kiểm tra
Java dùng JDK 17.0.19, Maven 3.9.16 hoặc Wrapper 3.10.0 theo từng lệnh.
Các đường dẫn `data/` là bằng chứng local trong workspace; không đưa vào Git.

## Maven

| Lệnh chạy | Kết quả |
| --- | --- |
| `mvn -o -B -ntp -f springboot-user-api/pom.xml clean verify` | 125 pass, exit 0 |
| `.mvnw.cmd -v` và `.mvnw.cmd -B -ntp -o clean verify` từ repo User | Maven 3.10.0, 125 pass, exit 0 sau khi cấp quyền cache lock |
| `mvn -o -B -ntp -f springboot-gateway-api/pom.xml clean verify` | 8 pass, exit 0 |
| `mvn -o -B -ntp -f springboot-jwks-api/pom.xml clean verify` | 83 pass, exit 0 trên ứng viên |
| `mvn -o -B -ntp -f data/release-cicd-01/source/springboot-hospital-api/pom.xml -Dtest=OpenApiDocumentationTest,PatientPortalServiceTest,PatientDemographicsControllerTest,PatientSearchControllerTest,InternalJwtTokenServiceTest verify` | 73 pass, exit 0 |
| `mvn -o -B -ntp -f springboot-hospital-api/pom.xml -Dtest=ClinicalSchemaMigrationTest,PostgresStartupTest,ManagedRoomCareIntegrationTest,AncillaryWorkflowIntegrationTest,OutpatientSettlementIntegrationTest,PharmacyPurchaseIntegrationTest test` | 36 pass, exit 0, PostgreSQL thật với host port ngẫu nhiên |
| `mvn -o -B -ntp -f springboot-hospital-api/pom.xml clean verify` và cùng lệnh với POM snapshot `data/release-cicd-01/source/springboot-hospital-api/pom.xml` | Cả hai exit 1, mỗi lượt 268 pass, 12 failures, 46 errors, 106 skip |
| `python -B springboot-hospital-api/.github/ci/compare.py data/ci-hospital-baseline-reports springboot-hospital-api/.github/ci/baseline.json 1` | Exit 0, đối chiếu tên testcase, tham số, exception và nguyên nhân, không có lỗi mới |
| `mvn -o -B -ntp -f data/japanese-learning-inspect/quarkus/pom.xml -Dtest=JwtSecurityTest,SafeConfigurationTest -Dquarkus.http.test-port=0 test` | 32 pass, exit 0 |
| `dotnet restore data/japanese-learning-inspect/dotnet/JapaneseLearning.User.sln --ignore-failed-sources -p:NuGetAudit=false --verbosity minimal` và `dotnet test data/japanese-learning-inspect/dotnet/JapaneseLearning.User.sln --no-restore --verbosity minimal` | 152 pass, exit 0. SDK local 9.0.315, có cảnh báo từ bước con yêu cầu SDK đã ghim 9.0.317 |

Windows từ chối bind cổng cố định 56492 cho PostgreSQL test, nên dùng
`docker run -d --name hospital-cicd-postgres-test2 -e POSTGRES_USER=clinical_ci -e POSTGRES_PASSWORD=clinical_ci -p 127.0.0.1::5432 postgres:17.6`.
Lấy host port bằng `docker port hospital-cicd-postgres-test2 5432/tcp`,
tạo bảy database test và đặt biến như `springboot-hospital-api/.github/ci/postgres.sh`.
Dừng container sau khi chạy. Các nhóm PostgreSQL opt-in ngoài sáu lớp đã nêu
chưa chạy trong lượt này.

## Build và staging

```powershell
$rev = '4a7f5cdaa991bb88b0482737abc6fc1d2fc23f5a'
python -u deploy/release.py $rev --destination data/release-cicd-01
python -u deploy/release.py $rev --destination data/release-cicd-jwks --jwks-candidate a2e0287592bc03733d961d85a33005f1c64a6bae
python -u deploy/release.py $rev --destination data/release-cicd-final
$env:PLAYWRIGHT_CHANNEL = 'msedge'
python deploy/stack.py validate data/release-cicd-final/release.json
python -u deploy/stack.py stage data/release-cicd-final/release.json
python -u deploy/stack.py restore-rehearsal data/release-cicd-final/release.json --backup data/staging-backup-cicd-final
python deploy/stack.py stop data/release-cicd-final/release.json
```

Các lệnh trên exit 0. Build cuối ghi 5 BuildKit manifest digest và 5 image
ID. Stage cuối đi qua 13 kịch bản Gateway (316 HTTP responses) và 17 kịch bản
browser, PostgreSQL Flyway V29 và MySQL V2. Trước đó smoke đã phát hiện
Next.js trả redirect trong HTML stream; lần chạy lại kiểm tra đúng cả HTTP
redirect và redirect do Next.js stream. Hai backup đã khôi phục vào database
mới, đối chiếu version Flyway và số dòng `patients`, `outpatient_visits`,
`users` và `refresh_tokens`. Không xóa volume.

```powershell
python -u deploy/stack.py stage data/release-cicd-jwks/release.json
python -u deploy/stack.py rollback-rehearsal data/release-cicd-01/release.json --current data/release-cicd-jwks/release.json
python deploy/stack.py stop data/release-cicd-jwks/release.json
```

Các lệnh trên exit 0. Ứng viên đạt 13 Gateway và 17 FE 7 trên Hospital.
Rollback dùng cặp manifest local cùng chữ ký schema và giữ V29/V2.
Không có manifest lịch sử production để diễn tập.

## Japanese Learning

Clone ở `data/japanese-learning-inspect` từ `develop`
`77a74aa28b1f019ac3fc50911a1aa5991d6e3609`. Chạy
`git -C data/japanese-learning-inspect submodule update --init --depth 1`
và đọc pin JWKS `ce012c84f1a1acc8f9b3a0a3039906b37be3332c`. Với từng image
JWKS của pin và ứng viên, container cô lập dùng PEM public tổng hợp từ
Japanese Learning với một owner USER. Mỗi lượt đạt năm kiểm tra HTTP
(readiness, owner User và cache/fields, owner Learning rỗng, unknown owner
và đường dẫn JWKS cũ). Log `data/ci-japanese-jwks-endpoints.log`.
Kết quả consumer độc lập nằm ở bảng Maven/.NET. Gitlink của Japanese
Learning giữ nguyên.

`python -X utf8 -B data/japanese-learning-inspect/scripts/verify-final-e2e.py`
exit 1 do thiếu DB dev mà harness dùng cho fingerprint. Sau khi tách phần
fingerprint DB dev đang vắng và dùng cấu hình tổng hợp, preflight của chính
repo vẫn chặn build tại audit vì mẫu chuỗi PEM trong
`observability/roadmap/p02-fixtures/requests.json`. Audit đó được giữ nguyên.
Chưa có bằng chứng login/refresh/logout với .NET và Quarkus thật chạy cùng
ứng viên. Cần runner Japanese đã vượt preflight, SDK 9.0.317 và kiểm tra độc
lập live bằng `scripts/verify-jwks-migration.py` hoặc full E2E trước PR gitlink.

## Phạm vi chứng nhận

Workflow YAML đã parse local, script Python và JavaScript qua kiểm tra cú
pháp, `git diff --check` exit 0. Chưa chạy workflow trên GitHub Actions.
Staging là Docker cô lập tại máy local. Production Compose đã validate
với giá trị mẫu. Chưa có host production, DNS/TLS, storage/backup và
credentials đã duyệt, namespace registry đã cấp quyền hoặc phê duyệt phát
hành. Chưa publish image, chưa triển khai production, chưa commit, push hay
merge. Hai gitlink lệch sẵn trong checkout Web và JWKS được loại khỏi PR này.
