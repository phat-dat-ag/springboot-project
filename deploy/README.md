# CI, phát hành và vận hành Hospital

## Pull request

- User yêu cầu `User CI / verify` cho PR vào `develop`. POM nhắm Java 17. Maven Wrapper chạy `clean verify` và in hai phiên bản. Bộ User hiện dùng mock và web/metrics context, kiểm tra MySQL thật nằm ở stack.
- Hospital yêu cầu `Hospital CI / fast` và `Hospital CI / postgres`. Job nhanh build và chạy hợp đồng OpenAPI, patient portal, demographics, search và chữ ký nội bộ. Sau đó chạy **toàn bộ suite mặc định**. Bộ so sánh đọc Surefire XML theo testcase, loại exception và nguyên nhân. Lỗi mới, lỗi đổi nguyên nhân, testcase lỗi bị bỏ qua/mất và lỗi Maven ngoài suite đều chặn PR. Danh sách chuẩn ở repo Hospital. Môi trường suite mặc định không bật các test PostgreSQL.
- Job PostgreSQL cấp database riêng cho schema mới, upgrade, startup, room, ancillary, settlement và pharmacy. Workflow Hospital lấy SQL từ SHA root ghi trong `MIGRATION_ROOT`. Khi SQL mới được phát triển đồng thời, review SHA SQL tương thích trong PR, hoặc chứng minh thay đổi trên workflow stack của root chứa cả hai revision. Các suite opt-in registration, search, encounter, phase 4.2, intake và finalization nằm ngoài job tập trung. Chạy chúng với database mới theo đúng biến `CLINICAL_*_TESTS`, `CLINICAL_*_JDBC_URL`, `CLINICAL_*_DB_USER` và `CLINICAL_*_DB_PASSWORD` trong từng lớp test. Báo riêng mọi lỗi hoặc skip của nhóm mở rộng.
- Root yêu cầu `Hospital root PR / contracts`. Checkout gitlink của PR merge revision, ghi SHA, kiểm tra Compose, build Gateway, chạy Gateway và Hospital OpenAPI. `Hospital full stack` chạy thủ công từ revision được chọn. Nó tạo khóa và database tổng hợp, chạy hai Flyway, thực hiện login thật, policy Gateway, khám và thanh toán, FE 7 và thử khôi phục DB. Workflow dùng runner Linux GitHub tiêu chuẩn và giữ báo cáo tổng hợp có trạng thái testcase, SHA và digest. Chỉ publish `release.json`, `staging.json`, `revisions.json` và `restore-result.json`. Giữ log riêng, SQL dump, browser trace, cookie và response body trên môi trường test đã giới hạn.
- Với repo công khai, dùng `github.token` mặc định. Với dependency riêng tư, cấu hình `HOSPITAL_SUBMODULES_READ_TOKEN` ở root cho HTTPS checkout, cấp `Contents: Read` trên root và đúng dependency riêng tư trong bốn gitlink. Tại Hospital cấu hình `HOSPITAL_ROOT_READ_TOKEN` nếu root riêng tư. Có thể thay bằng GitHub App read-only được giới hạn cùng danh sách repo. Fork PR không có các secret này. Nếu gitlink riêng tư khiến checkout bị chặn, maintainer review rồi chạy từ nhánh tin cậy nội bộ. Workflow PR có quyền đọc và không dùng khóa deploy, tài khoản registry hoặc cấp quyền production. [Tài liệu checkout của GitHub](https://github.com/actions/checkout)
- GitHub workflow Web và JWKS vẫn chạy tại repo riêng. Mỗi root có PR cập nhật gitlink riêng, sau khi kiểm tra đúng các consumer của root đó. Hospital cần cả owner `user` và `learning`, issuer của Hospital, login, xác thực User và xác thực nội bộ Hospital → User. Japanese Learning cần `user`, `learning` rỗng, issuer/audience riêng, .NET User và Quarkus cùng chấp nhận User token qua config của Japanese Learning. Chạy `scripts/verify-final-e2e.py` trên root đó hoặc `scripts/verify-jwks-migration.py` với ba URL của stack cô lập. Cập nhật JWKS develop không tự đổi gitlink tại bất kỳ root nào.

## Build và staging

Chạy từ root. Cần Python 3.10+, Git, tar, OpenSSL, Node 24, Docker Engine Linux amd64 và Compose hỗ trợ `!override` (2.24.4 trở lên). Mỗi đường dẫn đích release phải mới. Lệnh archive lấy đúng Git objects, kể cả khi checkout con đang ở SHA khác. Với release có quyền publish, nhà vận hành đối chiếu SHA được phê duyệt, fetch gitlink, checkout đúng các pin và dùng registry dự án đã duyệt. Ví dụ namespace dưới đây dùng GHCR. Docker lưu xác thực riêng bằng credential helper hoặc tài khoản triển khai tạm thời. [Docker Compose merge](https://docs.docker.com/reference/compose-file/merge/) · [Docker digest](https://docs.docker.com/learn/content/prove-where-your-image-came-from/?path=secure-your-software-supply-chain)

```bash
REV=<full-approved-root-sha>
python3 deploy/release.py "$REV" --verify-checkout
npm ci --prefix tests/stack
npm --prefix tests/stack exec -- playwright-core install --with-deps chromium

# Build local, kiểm tra nội bộ.
python3 -u deploy/release.py "$REV" --destination data/release-local

# Chỉ dùng lệnh này cho lần build đã được phê duyệt publish.
# Cấp writer cho đúng namespace/package, cấp reader cho máy staging/production.
docker login ghcr.io
python3 -u deploy/release.py "$REV" --destination data/release-approved --registry ghcr.io/<owner>
```

Chọn thư mục tương ứng với đúng manifest vừa tạo. Luồng có registry build rồi push một lần và kéo lại theo digest để chạy staging. Luồng local đối chiếu image ID. Khi đã có quyền registry, xây một ứng viên publish mới rồi chạy lại staging trên digest registry trước khi duyệt production.

```bash
DIR=data/release-approved
python3 deploy/stack.py validate "$DIR/release.json"
python3 -u deploy/stack.py stage "$DIR/release.json"
python3 -u deploy/stack.py restore-rehearsal "$DIR/release.json" --backup data/restore-approved
python3 deploy/stack.py stop "$DIR/release.json"
```

Staging dùng project và volume theo thư mục release. Các cổng 13737–13738 và 19680–19683 chỉ bind loopback. Dừng stack trước khi chạy staging khác trên cùng máy. FE 7 dùng Playwright Chromium đã ghim trong lockfile. Có thể đặt `PLAYWRIGHT_CHANNEL=msedge` nếu máy Windows đã cài Edge. Proxy thử nghiệm chỉ có trên staging và tái hiện mất phản hồi sau giao dịch để kiểm tra idempotency. Bộ Gateway và bộ browser tự cấp tài khoản tổng hợp, giữ token trong bộ nhớ, kiểm tra chủ sở hữu dữ liệu, cấp/thu hồi quyền, khám, settle và cấp thuốc. `STAGING_DEBUG=1` chỉ dùng khi điều tra local với fixture tổng hợp.

Manifest phiên bản 1 gồm `root`, `submodules`, `platform`, `migrations.{postgres,mysql}.{latest,files}` (tên SQL và SHA-256 mỗi migration), `images.<service>.{localImage,imageId,buildManifestDigest,registryImage}`. `registryImage` chỉ có sau khi publish. `staging.json` ràng buộc kết quả Gateway và browser với SHA-256 chính xác của manifest. `--jwks-candidate <full-sha>` là chế độ thử local, ghi thêm `jwksCandidate`; manifest này không được promote. Chạy lại lệnh stage cho đúng hai root khi xem xét thay pin. Để thử rollback bằng hai manifest local có cùng chữ ký migration, giữ stack của ứng viên đang chạy và dùng:

```bash
python3 deploy/stack.py rollback-rehearsal data/release-previous/release.json \
  --current data/release-candidate/release.json
```

## Chuẩn bị production một host

- Phương án đề xuất là một máy Linux amd64, Docker/Compose, reverse proxy HTTPS trên host, DNS và chứng chỉ tin cậy. Dùng [Caddyfile mẫu](Caddyfile.example) nếu Caddy là ingress được duyệt. Chuyển toàn bộ public origin vào cổng loopback Web, giữ Host và forwarded protocol của HTTPS. Mở 443, mở 80 nếu dùng redirect/ACME, chỉ cho phép SSH quản trị. HTTPS origin hệt `WEB_ORIGIN`, bao gồm port nếu dùng port ngoài 443. Trình duyệt gửi same-origin tới Next.js. Gateway và JWKS chỉ truy cập trên mạng Docker; giữ route allowlist của Gateway. Các cổng database, debug và telemetry không publish ra host. Health dùng readiness API nội bộ và `/health` của Web.
- Chuẩn bị secret bên ngoài checkout theo [mẫu môi trường](production.env.example) và các template service. Tệp env chỉ cấp quyền cho operator/Docker. Cấp các PEM đúng `kid` và issuer theo cấu hình đã duyệt, giữ khóa cũ trong cửa sổ rotation. API Hospital cần đọc PEM private với UID 10001 và JWKS cần đọc các PEM public riêng. Giữ nguyên dữ liệu và credentials khi tiếp quản database đã tồn tại. Cấp hai external volume riêng và chỉ định **đúng** tên đang chứa dữ liệu hiện hành. Compose sẽ báo lỗi khi volume thiếu. Với host mới được phê duyệt, tạo volume mới và khôi phục dữ liệu theo kế hoạch trước khi mở lưu lượng. Chỉ chuyển quyền quản lý từ stack cũ sau khi đã dừng mọi writer và xác định database thật.
- Hai database và ba log volume có vòng đời riêng với container. Dùng lưu trữ bền vững, encrypted backup và tài khoản có quyền tối thiểu. Overlay release không chạy profile observability development; thiết lập giám sát readiness và thu log riêng, hoặc tích hợp pipeline production đã được phê duyệt. Xem [production readiness của observability](../observability/production-readiness.md).
- Trước khi chạy lần đầu, chuẩn bị thư mục staging artifact được bảo vệ trên host, Docker registry read login, quyền ghi lock `/var/lock/hospital-production-deploy`, quyền ghi kho backup riêng và quyền đọc secret files. Review effective config bằng `validate` trên staging, sau đó script kiểm tra lại config production thật. Không xuất `docker compose config` đầy đủ vào log vì chứa thông tin kết nối.

## Promote và kiểm tra sau deploy

Sau khi review manifest, hai kết quả staging, và bản thử restore nếu schema đổi, reviewer ghi SHA-256 manifest vào release record. Nếu GitHub plan có protected environment, cấu hình reviewer và concurrency riêng. Luồng operator dưới đây cũng dùng được khi plan không hỗ trợ phê duyệt GitHub. Tất cả operator chạy trên cùng host production và cùng lock. Nếu tiến trình dừng bất thường, xác minh tiến trình triển khai đã kết thúc trước khi xóa lock rỗng. Chỉ operator có quyền tạo deployment và quyền đọc registry trên host.

```bash
MANIFEST=/srv/hospital/releases/<release>/release.json
APPROVED=<sha256-from-reviewed-release-record>
ENV_FILE=/etc/hospital/production.env
# Checkout root SHA trong MANIFEST, ở thư mục có deploy/stack.py.
python3 deploy/stack.py promote "$MANIFEST" --approve "$APPROVED" \
  --env-file "$ENV_FILE" --backup /srv/hospital/backups/<new-protected-directory>
```

Script xác minh gitlink và staging, pull các image theo cùng registry digest và đối chiếu image ID. Sau khi database healthy, dừng app/writer, tạo cặp backup, chạy `clinical-database-init`, `flyway-postgres migrate`, `flyway-mysql migrate`, rồi validate cả hai history và so version với manifest. Hospital khởi động và kiểm lại SQL classpath cùng nguồn, User chờ schema MySQL. Khởi động JWKS, User, Hospital, Gateway rồi Web. Smoke GET kiểm tra readiness nội bộ, Gateway trả 401 trên một route outpatient được bảo vệ và 404 trên route nội bộ, Web health/login và bảo vệ workspace qua HTTPS. Operator kiểm tra trạng thái chứng chỉ, log giới hạn và theo dõi lỗi 5xx sau khi mở ingress. Giữ login thật, hồ sơ bệnh, thanh toán và cấp thuốc cho staging.

## Khôi phục ứng dụng và database

Nếu hai manifest có cùng SHA-256 từng migration và version của hai database khớp, kiểm tra bản thử rollback trên staging rồi chạy từ clean checkout của **bản trước**:

```bash
python3 deploy/stack.py rollback "$PREVIOUS_MANIFEST" --current "$CURRENT_MANIFEST" \
  --approve "$PREVIOUS_REVIEWED_SHA256" --env-file /etc/hospital/production.env
```

Lệnh dùng image digest của bản đã qua staging, giữ các database và bỏ qua migration jobs. Nếu schema khác hoặc Flyway bị lỗi, giữ ingress đóng và dừng writer. Ghi lại thời điểm, backup nguồn và Flyway history. DBA so thay đổi schema, tính độ mất dữ liệu sau backup và ưu tiên bản sửa tiến nếu còn có thể. Với quyết định phục hồi, tạo **hai volume mới**, dùng đúng phiên bản engine/locale/credentials của backup, chạy một cặp database cô lập, rồi nạp logic dump vào các DB đích rỗng bằng `pg_restore --exit-on-error -U <role> -d <empty-db> < postgres.dump` và `mysql -u <role> -p <empty-db> < mysql.sql`. Đọc lại `flyway_schema_history`, so số dòng các bảng trọng yếu và đối chiếu dữ liệu phát sinh sau snapshot với kế hoạch phục hồi. Sau khi kiểm thử và được phê duyệt, dùng file env riêng trỏ hai external volume mới, giữ volume nguồn cho điều tra, chạy lại bản app tương thích rồi kiểm tra GET và mở ingress. Flyway không chạy undo, repair, clean hoặc auto-baseline trong quy trình này. Backup/restore staging chỉ chứng minh dữ liệu tổng hợp và logical dump, thời gian khôi phục production phụ thuộc dữ liệu và hạ tầng thật.
