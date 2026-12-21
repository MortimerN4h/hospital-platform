# Phase 1: Deploy OpenEMR lên RKE2

## OpenEMR là gì

[OpenEMR](https://github.com/openemr/openemr) là phần mềm quản lý phòng khám / bệnh viện mã nguồn mở phổ biến nhất
(GPL-3.0, cập nhật hằng ngày). Chức năng chính: hồ sơ bệnh nhân, lịch hẹn, bệnh án điện tử (EMR), kê đơn, thanh toán,
báo cáo, cổng thông tin bệnh nhân, API chuẩn FHIR.

**Vì sao không đọc hết source?** Repo OpenEMR có ~15.000 commit. Làm DevOps không cần hiểu code nghiệp vụ, chỉ cần
biết "giao diện vận hành" của app: image nào, database gì, cấu hình bằng biến nào, file nào cần giữ, port, health
check. Bước 1a trả lời các câu đó bằng cách đọc ~3 file của họ.

**So với 2 app trước** (repo bài tập tuần 2):

| | Odoo | Fineract | **OpenEMR** |
|---|---|---|---|
| Ngôn ngữ | Python | Java | **PHP** (Apache + PHP-FPM trong 1 container) |
| Database | PostgreSQL (cluster `pg` có sẵn) | PostgreSQL (cluster `pg`) | **MariaDB** (cluster mới, operator mới) |
| File cần giữ (PVC) | filestore | không | thư mục **`sites`** (cấu hình + tài liệu bệnh nhân upload) |
| Lần đầu khởi động | init container tạo bảng | Liquibase tạo bảng | script `openemr.sh` tự cài (tạo DB + user + bảng), **cần tài khoản root DB** |
| Health check | `/web/health` | `/actuator/health/*` | `/meta/health/livez`, `/meta/health/readyz` |

**OpenEMR chỉ hỗ trợ MySQL/MariaDB**, không dùng được PostgreSQL: `composer.json` chỉ khai báo driver
`ext-mysqli`, `ext-pdo_mysql`; file tạo bảng `sql/database.sql` viết bằng cú pháp MySQL. App quyết định database,
DevOps không chọn được.

## Kiến trúc

```mermaid
flowchart TD
  B["trình duyệt"] -- "kubectl port-forward" --> S["Service openemr :80"] --> O["Pod OpenEMR<br/>(1 pod, worker)"]
  O --- SITES[("PVC sites<br/>Longhorn 3 bản sao, RWO")]
  O -- "SQL :3306" --> PS["Service mariadb-primary<br/>(operator trỏ vào 1 pod, mặc định mariadb-0)"]
  PS --> M0
  subgraph G["Galera: mỗi pod 1 PVC longhorn-db (1 bản sao, vì Galera tự nhân bản dữ liệu)"]
    M0[("mariadb-0<br/>master")] <-->|"đồng bộ"| M1[("mariadb-1<br/>worker")]
    M1 <-->|"đồng bộ"| M2[("mariadb-2<br/>worker-2")]
  end
```

## Các quyết định chính

| Chủ đề | Chọn | Lý do |
|---|---|---|
| Image app | `openemr/openemr:8.6.0` | Bản ổn định mới nhất (= tag `latest` lúc viết). Ghim version, không dùng `latest` |
| Operator DB | [mariadb-operator](https://github.com/mariadb-operator/mariadb-operator) 26.10.2 (MIT) | MariaDB là DB mặc định của OpenEMR. Operator này khai báo được `Database`, `User`, `Grant`, `Backup` bằng YAML, giống cách CloudNativePG làm với Postgres |
| Chế độ HA | **Galera 3 pod**, mỗi node 1 pod (gồm cả master). Operator tự chuyển `mariadb-primary` sang pod khác khi primary chết | Giống pg/mongo: 3 member, cần đa số (2/3). Ban đầu định dùng replication 2 pod vì master hết CPU request; sau khi đo mức dùng thật (1b) thì giảm request để vừa master. Xem "Đổi plan" ở 1b |
| Tài khoản DB | Lần cài đầu, OpenEMR dùng **tài khoản root** để tự tạo DB `openemr` + user `openemr` | Script cài của image không có biến môi trường nào để bỏ root. Mật khẩu root chỉ nằm trong Secret. Phase DevSecOps sẽ siết lại |
| Volume app | PVC `sites` 2 Gi, StorageClass `longhorn` (3 bản sao), RWO, Deployment strategy `Recreate` | Giống filestore Odoo: bản duy nhất của file → cần Longhorn nhân bản. RWO + Recreate để tránh lỗi Multi-Attach |
| Log | Không dùng PVC cho `/var/log`, xem bằng `kubectl logs` | Compose mẫu có volume log, nhưng trên K8s sẽ gom log tập trung ở phase Logging |
| HTTP | Chỉ dùng port 80 | Image có thêm 443 với chứng chỉ tự ký, không cần khi đi qua port-forward |
| Nhiều pod (`K8S=admin/worker`) | Không dùng | Chế độ này cần volume `sites` dạng RWX (nhiều node cùng ghi). Ghi chú để làm sau |

## Các bước

| Bước | Nội dung |
|---|---|
| **1a** | Khởi tạo repo, kiểm tra cluster, đọc giao diện vận hành của OpenEMR, ngân sách tài nguyên, chọn version |
| 1b | Giảm CPU request của `pg` để master có chỗ, cài mariadb-operator (chart CRD + chart operator) |
| 1c | Dựng cluster MariaDB Galera 3 pod, kiểm tra đồng bộ |
| 1d | Viết Helm chart OpenEMR, cài, đăng nhập, tạo dữ liệu mẫu (bệnh nhân, lịch hẹn) |
| 1e | Test HA: xoá pod, đổi primary MariaDB, tắt 1 worker |

---

## 1a. Khởi tạo repo, kiểm tra cluster, chọn version

### 1. Đưa thư mục lên GitHub

Thư mục `~/hospital-platform` đã có sẵn `README.md`, `.gitignore`, `docs/01-deploy.md`. Repo trên GitHub đang
trống, nên ta biến thư mục này thành repo git rồi nối vào GitHub (thay cho `git clone`):
```bash
cd ~/hospital-platform
git init -b main
git remote add origin git@github.com:MortimerN4h/hospital-platform.git
git config user.name  "$(git -C ~/devops-tma config user.name)"
git config user.email "$(git -C ~/devops-tma config user.email)"
git status
```
- `git init -b main`: tạo repo git mới trong thư mục hiện tại (sinh thư mục ẩn `.git`), nhánh đầu tiên tên `main`.
- `git remote add origin <url>`: khai báo địa chỉ repo trên GitHub, đặt tên ngắn là `origin` (dùng khi `git push`).
  Dùng URL dạng `git@github.com:...` (SSH) giống 2 repo trước, đi bằng SSH key đã có.
- `git config user.name/user.email` (không có `--global`): đặt danh tính commit **chỉ cho repo này**.
  `git -C ~/devops-tma config user.email` đọc lại giá trị đang dùng ở repo cũ (email noreply của GitHub), nên 3 repo
  dùng cùng một danh tính và không lộ email thật.
- `git status`: lúc này thấy 3 file ở mục *Untracked files*. **Chưa commit**, commit ở cuối bước 1a.

### 2. Cluster khỏe chưa

```bash
kubectl get nodes                                         # 3 node Ready
kubectl get pods -A | grep -vE 'Running|Completed'        # chỉ còn dòng tiêu đề
kubectl -n longhorn-system get volumes.longhorn.io        # cột ROBUSTNESS: healthy, hoặc unknown nếu volume đang detached
kubectl get deploy -n odoo; kubectl get deploy -n fineract   # READY 0/0: Odoo, Fineract đang tạm tắt
```
- Odoo và Fineract đã được `kubectl scale ... --replicas=0` để nhường chỗ. Volume `odoo-data` của Odoo lúc này ở
  trạng thái `detached` (không gắn vào node nào), ROBUSTNESS hiện `unknown`. Đó là bình thường, dữ liệu vẫn còn.

### 3. Còn bao nhiêu chỗ

Scheduler xếp pod theo **request** (phần đặt chỗ), không theo mức dùng thật:
```bash
kubectl describe nodes | grep -E '^Name:|^  cpu  |^  memory  '
```
Kết quả lúc viết (17/12, Odoo + Fineract đã về 0):

| Node | CPU request | RAM request | Còn trống |
|---|---|---|---|
| rke2-master | 1965m (98%) | 3.5 Gi | gần 0 → **không** đặt pod OpenEMR/MariaDB lên master |
| rke2-worker | 890m (44%) | 1.1 Gi | ~1.1 CPU, ~6.5 Gi |
| rke2-worker-2 | 990m (49%) | 1.25 Gi | ~1 CPU, ~6.5 Gi |

**Ngân sách:**

| Pod | Số pod | Request | Limit | Ghi chú |
|---|---|---|---|---|
| MariaDB | 2 (1 mỗi worker) | 250m CPU / 512 Mi | 1 CPU / 1 Gi | `innodb_buffer_pool_size` sẽ đặt ~256 Mi cho vừa limit (bước 1c) |
| OpenEMR | 1 | 250m / 512 Mi | 1 CPU / 1 Gi | README image của họ đo được ~100 MB RAM khi chạy; lần cài đầu nặng hơn |

Tổng ~750m CPU, chia trên 2 worker → vừa, mỗi worker còn dư ~0.6 CPU. Nếu bật lại Odoo (300m) hoặc Fineract (550m) cùng
lúc thì có thể thiếu chỗ → tắt bớt hoặc thêm worker.

**Ổ đĩa:**

| PVC | StorageClass | Dung lượng | Vì sao |
|---|---|---|---|
| MariaDB (mỗi pod 1 cái) | `longhorn-db` (1 bản sao) | 5 Gi | MariaDB tự nhân bản dữ liệu sang pod kia, Longhorn không cần nhân bản thêm |
| OpenEMR `sites` | `longhorn` (3 bản sao) | 2 Gi | Bản duy nhất của file upload + `sqlconf.php` |

### 4. Đọc "giao diện vận hành" của OpenEMR

Chỉ đọc file của đúng bản sẽ dùng (tag `v8_6_0` trên GitHub), xem thẳng trên terminal:
```bash
V=v8_6_0
curl -s https://raw.githubusercontent.com/openemr/openemr/$V/docker/production/docker-compose.yml
curl -s https://raw.githubusercontent.com/openemr/openemr/$V/docker/release/openemr.sh | sed -n 55,85p
```
- `raw.githubusercontent.com/<owner>/<repo>/<tag>/<đường dẫn>`: trả nội dung thô của 1 file tại 1 tag, không cần
  clone repo 1 GB.
- `sed -n 55,85p`: chỉ in dòng 55 → 85 (`-n` = không in gì trừ khi được bảo; `p` = in). Đó là đoạn khai báo biến
  môi trường và giá trị mặc định ở đầu script khởi động.

Trả lời 6 câu hỏi:

| Câu hỏi | Trả lời | Thấy ở đâu |
|---|---|---|
| Image? | `openemr/openemr:8.6.0` (Alpine + Apache + PHP) | `docker-compose.yml`, service `openemr` |
| Database? | MariaDB (compose mẫu dùng `mariadb:12.3.4`) | service `mysql` |
| Cấu hình bằng biến nào? | `MYSQL_HOST`, `MYSQL_PORT` (mặc định 3306), `MYSQL_ROOT_USER` (mặc định `root`), `MYSQL_ROOT_PASS`, `MYSQL_DATABASE` / `MYSQL_USER` / `MYSQL_PASS` (mặc định đều `openemr`), `OE_USER` / `OE_PASS` (tài khoản admin web, mặc định `admin` / `pass`) | `openemr.sh` dòng 55-85 |
| File cần giữ? | `/var/www/localhost/htdocs/openemr/sites` | `volumes:` của service `openemr` |
| Port? | 80 (HTTP), 443 (HTTPS tự ký) | `ports:` |
| Health check? | `/meta/health/livez` (chỉ kiểm tra PHP còn chạy) và `/meta/health/readyz` (kiểm tra cả DB) | `healthcheck:` + source `meta/health/index.php` |

**Lần khởi động đầu tiên làm gì** (đọc trong `openemr.sh`):
1. Chờ MariaDB nhận kết nối (đăng nhập bằng tài khoản **root**).
2. Nếu `sites/default/sqlconf.php` còn ghi `$config = 0` (chưa cài) → chạy `auto_configure.php`: tạo database
   `openemr`, user `openemr`, ~300 bảng, tài khoản admin web. Mất **5-10 phút** (theo `DOCKER_README.md` của họ).
3. Ghi thông tin kết nối vào `sqlconf.php` với `$config = 1`. Các lần khởi động sau thấy `1` → bỏ qua bước cài.

Hệ quả quan trọng cho K8s:
- **`sqlconf.php` nằm trong PVC `sites`** → mất PVC mà DB còn = app tưởng chưa cài, cài lại đè lên DB cũ. Đây là
  lý do PVC `sites` dùng Longhorn 3 bản sao.
- `readyz` trả lỗi trong lúc cài → **startup probe phải chờ đủ lâu** (~15 phút) để K8s không giết pod giữa chừng.
- Root DB chỉ cần cho lần cài đầu, nhưng image luôn đọc `MYSQL_ROOT_PASS`. Siết lại ở phase DevSecOps.

### 5. Chọn version

| Thành phần | Version | Lý do |
|---|---|---|
| OpenEMR | `openemr/openemr:8.6.0` | Bản ổn định mới nhất, release `v8_6_0` (09/12) |
| MariaDB | ~~`mariadb:11.8`~~ → **`mariadb:12.3.4`** (chốt ở 1b) | Tạm chọn 11.8 (LTS). Ở 1b kiểm tra: operator 26.10.2 mặc định `mariadb:12.3.3`, compose production của OpenEMR dùng `12.3.4`, và `12.3.4` đang là tag `lts` trên Docker Hub → chọn `12.3.4` |
| mariadb-operator | chart `mariadb-operator-crds` + `mariadb-operator` 26.10.2 | Bản mới nhất, cần Kubernetes ≥ 1.26 (cluster đang 1.36) |
| Cluster MariaDB | chart `mariadb-cluster` 26.10.2 | Chart chính thức của operator. Mặc định của chart là Galera 3 pod (đúng plan sau khi đổi ở 1b) |

Xem tag có sẵn (không cần đăng nhập):
```bash
curl -s "https://hub.docker.com/v2/repositories/openemr/openemr/tags?page_size=15" | grep -o '"name":"[^"]*"'
curl -s "https://hub.docker.com/v2/repositories/library/mariadb/tags?page_size=25&name=11.8" | grep -o '"name":"[^"]*"'
helm repo add mariadb-operator https://helm.mariadb.com/mariadb-operator
helm repo update mariadb-operator
helm search repo mariadb-operator                          # 3 chart: -crds, -operator, mariadb-cluster
```
- Docker Hub API: `library/mariadb` là image chính thức (không có tên tổ chức). `&name=11.8` lọc tag chứa "11.8".
- `helm repo add <tên> <url>`: thêm kho chart vào máy (giống `apt` thêm nguồn). `helm repo update <tên>`: tải danh
  sách chart mới nhất của kho đó. `helm search repo <tên>`: liệt kê chart và version trong kho.
- Tag OpenEMR có dạng `8.6.0` và `8.6.0-<ngày>`: tag có ngày là bản build lại hằng ngày (vá lỗi hệ điều hành, thư
  viện). Ta ghim `8.6.0`, khi nâng cấp thì đổi tag rõ ràng.

### 6. Commit bước 1a

```bash
git add .
git status                                  # 3 file: .gitignore, README.md, docs/01-deploy.md
git commit -m "Add project overview and deploy plan"
git push -u origin main
```
- `git push -u origin main`: lần đẩy đầu tiên; `-u` ghi nhớ nhánh `main` local đi với `origin/main`, các lần sau chỉ
  cần `git push`.

Bước 1a **chưa tạo gì trên cluster**, chỉ kiểm tra và chuẩn bị.

---

## 1b. Đổi plan, giảm CPU request của `pg`, cài mariadb-operator

### Đổi plan: Galera 3 pod thay vì replication 2 pod

Ở 1a, master đã đặt chỗ 98% CPU nên plan ban đầu là MariaDB 2 pod chỉ trên worker. Nhưng **mức dùng thật** thấp hơn nhiều
(`kubectl top`, lúc rảnh, 17/12):

| Pod trên master | CPU request | CPU dùng thật |
|---|---|---|
| Control plane RKE2 (apiserver, etcd, kube-proxy, canal, scheduler...) | ~1815m | ~150m |
| `pg-2` (cluster Postgres) | 100m | ~6m |
| `mongo-rs0-2` (cluster Mongo) | 50m | ~26m |
| **Tổng** | 1965m (trống 35m) | ~430m (21%) |

```bash
kubectl top nodes                       # mức dùng thật của node (metrics-server có sẵn trong RKE2)
kubectl top pods -A --sort-by=cpu       # mức dùng thật của từng pod, pod tốn CPU nhất ở trên
```
- `kubectl top`: đọc số đo từ **metrics-server** (lấy mẫu mỗi ~15 s). Khác `kubectl describe node` (chỉ cộng request/limit
  khai báo trong manifest).

**Giảm request theo số đo** (gọi là *right-sizing*), có nguyên tắc:

| | CPU | RAM |
|---|---|---|
| Thiếu thì sao | Bị **chia ít CPU hơn**, chạy chậm lại (CPU "nén được"), pod không chết | Pod bị **giết** (OOMKilled) hoặc bị đuổi khỏi node |
| Đặt request | ≈ mức dùng thường ngày + dư | ≥ mức dùng thật, **không cắt** |

Không đụng control plane RKE2: muốn đổi phải sửa cấu hình RKE2 trên master và restart control plane, hỏng là mất cả cluster.
Chỉ giảm pod mình quản lý:

| Pod | Request cũ | Request mới | Dùng thật |
|---|---|---|---|
| `pg-1..3` | 100m / 512 Mi | **50m** / 512 Mi | ~5m / ~110 Mi |
| MariaDB (mỗi pod, 3 pod) | 250m / 512 Mi (plan cũ, 2 pod) | **50m** / 576 Mi (container `mariadb` 40m/512Mi + container phụ `agent` 10m/64Mi) | (đo ở 1c) |
| OpenEMR | 250m / 512 Mi | giữ nguyên (worker còn rộng), đo lại sau 1d | |

Master: 1965 − 50 (`pg-2`) + 50 (MariaDB) = **1965m**, vừa (< 2000m). Vì vậy đổi sang **Galera 3 pod, mỗi node 1 pod**,
giống pg và mongo.

**Galera khác replication thế nào?**

| | Replication (plan cũ) | **Galera** (plan mới) |
|---|---|---|
| Ghi | Chỉ primary | Pod nào cũng ghi được (multi-master); operator vẫn trỏ `mariadb-primary` vào 1 pod để tránh tranh chấp |
| Chép dữ liệu | **Bất đồng bộ**: primary commit xong mới gửi cho replica → primary chết có thể mất vài giao dịch cuối | **Đồng bộ lúc commit**: commit chỉ thành công khi cả cụm nhận → failover không mất giao dịch |
| Cần bao nhiêu pod | 2 là chạy được | 3 (số lẻ), cần **đa số** (2/3) mới nhận ghi, giống Mongo |
| Mất 1 node | Còn 1 pod, không còn dự phòng | Còn 2/3, vẫn chạy |
| Trong operator | "still in alpha" (tài liệu operator) | Bản khuyên dùng cho HA, và là mặc định của chart `mariadb-cluster` |

**3 app chạy cùng lúc được không?** Tính theo request (CPU), sau khi đổi:

| Node | Hệ thống + DB | + app | Tổng | Trống |
|---|---|---|---|---|
| rke2-master | 1965m | không đặt app lên master | 1965m | 35m |
| rke2-worker | 990m | Fineract 550m (API 500 + web 50) | 1540m | ~460m |
| rke2-worker-2 | 890m | Odoo 250m + OpenEMR 250m | 1390m | ~610m |

→ **Được**, scheduler tự chia (con số ở trên là một cách chia hợp lệ, thực tế nó có thể chọn khác). RAM còn rộng
(mỗi worker ~7.6 Gi, request ~3-4 Gi). Lưu ý: bật cả 3 **cùng lúc** thì lúc khởi động tranh CPU thật (Fineract JVM ăn
tới 1 CPU ~2 phút) → khởi động chậm hơn, không lỗi.

### 1. Giảm CPU request của `pg` (repo `devops-lab`)

Đã sửa sẵn [`task_week2/postgres/cluster-values.yaml`](https://github.com/MortimerN4h/devops-lab/blob/main/task_week2/postgres/cluster-values.yaml)
(repo bài tập tuần 2): `cpu: 100m` → `cpu: 50m`. Xem trước rồi upgrade, giống lúc thêm role Odoo/Fineract:
```bash
cd ~/devops-tma/task_week2/postgres
helm get manifest pg -n databases > /tmp/pg-old.yaml
helm template pg cnpg/cluster --version 0.9.0 -n databases -f cluster-values.yaml > /tmp/pg-new.yaml
diff /tmp/pg-old.yaml /tmp/pg-new.yaml      # chỉ "cpu: 100m" → "cpu: 50m" (+ job pg-ping-test của helm test, bỏ qua)
helm upgrade pg cnpg/cluster --version 0.9.0 -n databases -f cluster-values.yaml
```
**Lần này CÓ restart**: request nằm trong spec của pod, mà pod không sửa request tại chỗ được → CNPG phải tạo lại từng pod.
Theo dõi (terminal thứ 2):
```bash
watch -n 2 'kubectl get pods -n databases -o wide; kubectl get cluster pg -n databases'
```
Thứ tự sẽ thấy (vì `primaryUpdateMethod: switchover` trong values):
1. 2 replica lần lượt bị xoá và tạo lại (STATUS `Terminating` → `Init` → `Running`).
2. **Switchover**: 1 replica đã cập nhật được đẩy lên primary (cột PRIMARY của `kubectl get cluster` đổi tên).
3. Primary cũ (`pg-2`) tạo lại, thành replica.

Tổng ~2-3 phút. Odoo/Fineract đang tắt nên không ứng dụng nào bị ảnh hưởng. Kiểm tra:
```bash
kubectl get cluster pg -n databases                                     # 3/3, "Cluster in healthy state", primary mới
kubectl get pods -n databases -o custom-columns=POD:.metadata.name,CPU:.spec.containers[0].resources.requests.cpu,NODE:.spec.nodeName
kubectl describe nodes | grep -E '^Name:|^  cpu  '                      # mỗi node giảm 50m
```
- `-o custom-columns=TÊN:đường.dẫn,...`: tự chọn cột hiển thị; đường dẫn đi theo cấu trúc YAML của pod.

### 2. Cài CRD của mariadb-operator

```bash
cd ~/hospital-platform/database
helm install mariadb-operator-crds mariadb-operator/mariadb-operator-crds --version 26.10.2 \
  -n mariadb-system --create-namespace
kubectl get crd | grep k8s.mariadb.com          # 12 CRD
```
- `--create-namespace`: tạo namespace `mariadb-system` nếu chưa có.
- 12 loại object mới, quan trọng nhất: `MariaDB` (1 cluster), `Database`, `User`, `Grant` (khai báo DB/user/quyền bằng
  YAML, giống `databases:`/`roles:` của CNPG), `Backup`, `Restore`, `PhysicalBackup` (phase Backup sau này), `MaxScale` (proxy, không dùng).

**Vì sao CRD là chart riêng?** Helm chỉ cài CRD trong thư mục `crds/` của chart **lần đầu**, không bao giờ nâng cấp hay xoá
chúng. Tách thành chart riêng thì `helm upgrade mariadb-operator-crds` nâng cấp được CRD theo version operator.
**Cảnh báo:** `helm uninstall mariadb-operator-crds` xoá CRD → Kubernetes xoá **mọi** object `MariaDB`/`Database`/`User`...
→ cluster MariaDB bị xoá theo. Không bao giờ gỡ chart này khi còn database.

### 3. Cài operator

File values: [`database/operator-values.yaml`](../database/operator-values.yaml) (toàn giá trị mặc định, ghi ra để biết
mình đang chạy gì).
```bash
helm install mariadb-operator mariadb-operator/mariadb-operator --version 26.10.2 \
  -n mariadb-system -f operator-values.yaml
kubectl -n mariadb-system get pods -o wide      # 3 pod Running
```

| Pod | Việc |
|---|---|
| `mariadb-operator-...` | Controller: thấy object `MariaDB` → tạo StatefulSet, Service, Secret, ConfigMap, PVC...; theo dõi Galera, tự failover, tự recovery |
| `mariadb-operator-webhook-...` | **Admission webhook**: API server hỏi nó trước khi lưu object (vd. từ chối `replicas: 2` với Galera vì số chẵn) |
| `mariadb-operator-cert-controller-...` | Tự cấp và gia hạn chứng chỉ TLS cho webhook (API server chỉ gọi webhook qua HTTPS). Thay cho cert-manager |

So với 2 operator đã dùng:

| | CNPG (Postgres) | Percona (Mongo) | **mariadb-operator** |
|---|---|---|---|
| Số pod operator | 1 | 1 | 3 (controller + webhook + cert-controller) |
| Tạo pod DB bằng | Tự tạo pod (không StatefulSet) | StatefulSet (`OnDelete`) | **StatefulSet** (mục 1c) |
| Khai báo DB/user bằng YAML | Có (`databases:`, `roles:`) | Có (`users:`) | Có (`Database`, `User`, `Grant` là object riêng) |

Kiểm tra:
```bash
kubectl -n mariadb-system logs deploy/mariadb-operator --tail=20      # không có dòng "error" lặp lại
kubectl -n mariadb-system logs deploy/mariadb-operator-cert-controller --tail=20   # có dòng tạo/cập nhật certificate
kubectl get validatingwebhookconfiguration | grep mariadb             # webhook đã đăng ký với API server
kubectl explain mariadb.spec.galera.primary                           # đọc tài liệu field ngay trên cluster
```
- `kubectl explain <loại>.<đường.dẫn>`: in mô tả field lấy từ schema của CRD (giống `api_reference.md` của operator).
  Field `podIndex` (pod nào làm primary) và `autoFailover` (tự đổi primary) sẽ dùng ở 1c và 1e.
- 3 pod operator không đặt request (`resources: {}`) → không chiếm chỗ của node nào.

**Gỡ (nếu cần làm lại):** `helm uninstall mariadb-operator -n mariadb-system` (chỉ gỡ operator; CRD và database vẫn còn).

### 4. Commit

Repo `hospital-platform`:
```bash
cd ~/hospital-platform
git add database/operator-values.yaml docs/01-deploy.md
git commit -m "Switch to Galera plan and add MariaDB operator"
git push
```
Repo `devops-lab` (request của `pg`):
```bash
cd ~/devops-tma
git add task_week2/postgres/cluster-values.yaml
git commit -m "Lower Postgres CPU request to measured usage"
git push
```
