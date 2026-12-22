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
  O -- "SQL :3306" --> PS["Service mariadb-primary<br/>(operator trỏ vào pod primary, ban đầu mariadb-0)"]
  PS --> M0
  subgraph G["Replication semi-sync: mỗi pod 1 PVC longhorn-db (1 bản sao, vì MariaDB tự nhân bản dữ liệu)"]
    M0[("mariadb-0 primary<br/>(ghi)")] -->|"binlog (GTID)"| M1[("mariadb-1 replica<br/>(chỉ đọc)")]
    M0 -->|"binlog (GTID)"| M2[("mariadb-2 replica<br/>(chỉ đọc)")]
  end
```

## Các quyết định chính

| Chủ đề | Chọn | Lý do |
|---|---|---|
| Image app | `openemr/openemr:8.6.0` | Bản ổn định mới nhất (= tag `latest` lúc viết). Ghim version, không dùng `latest` |
| Operator DB | [mariadb-operator](https://github.com/mariadb-operator/mariadb-operator) 26.10.2 (MIT) | MariaDB là DB mặc định của OpenEMR. Operator này khai báo được `Database`, `User`, `Grant`, `Backup` bằng YAML, giống cách CloudNativePG làm với Postgres |
| Chế độ HA | **Replication semi-sync 3 pod** (1 primary + 2 replica), mỗi node 1 pod (gồm cả master). Primary chết → operator đẩy replica mới nhất lên, `mariadb-primary` tự trỏ theo | Giống `pg`. Đi qua 3 lần đổi: replication 2 pod (1a, master hết CPU request) → Galera 3 pod (1b, sau khi giảm request) → replication 3 pod (1c, vì **OpenEMR chưa chạy được trên Galera**). Bản K8s chính thức của OpenEMR cũng dùng replication semi-sync |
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
| 1c | Dựng cluster MariaDB replication 3 pod, kiểm tra chép dữ liệu |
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
- Apache chỉ bật **sau khi** cài xong (lệnh cuối của `openemr.sh`), nên trong lúc cài mọi probe HTTP đều thất bại →
  **startup probe phải chờ đủ lâu** (chọn 20 phút ở 1d) để K8s không giết pod giữa chừng.
- Root DB chỉ cần cho lần cài đầu, nhưng image luôn đọc `MYSQL_ROOT_PASS`. Siết lại ở phase DevSecOps.

### 5. Chọn version

| Thành phần | Version | Lý do |
|---|---|---|
| OpenEMR | `openemr/openemr:8.6.0` | Bản ổn định mới nhất, release `v8_6_0` (09/12) |
| MariaDB | **`mariadb:11.8.10`** (chốt ở 1c) | 11.8 là LTS. Ở 1b định chọn `12.3.4` (compose production của OpenEMR), nhưng ở 1c thấy **bản K8s chính thức của OpenEMR** (repo `openemr-devops`, cùng operator 26.10.2) chạy `11.8.10` → chọn theo bản đã được kiểm chứng trên K8s |
| mariadb-operator | chart `mariadb-operator-crds` + `mariadb-operator` 26.10.2 | Bản mới nhất, cần Kubernetes ≥ 1.26 (cluster đang 1.36) |
| Cluster MariaDB | chart `mariadb-cluster` 26.10.2 | Chart chính thức của operator. Mặc định của chart là Galera 3 pod → phải tắt Galera, bật replication (1c) |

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

### Đổi plan: 3 pod thay vì 2

> **Cập nhật ở 1c:** phần dưới chọn Galera, nhưng sau đó phát hiện OpenEMR 8.6.0 chưa chạy được trên Galera → dùng
> **replication 3 pod**. Phần đo đạc và ngân sách request vẫn giữ nguyên. Lý do xem đầu mục 1c.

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
| `mariadb-operator-webhook-...` | **Admission webhook**: API server hỏi nó trước khi lưu object (vd. từ chối object bật cùng lúc cả Galera lẫn replication, xem 1c) |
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
kubectl explain mariadb.spec.replication.primary                      # đọc tài liệu field ngay trên cluster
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

---

## 1c. Dựng cluster MariaDB (replication 3 pod)

### Vì sao bỏ Galera (bài học)

Khi viết file cấu hình, kiểm tra schema của OpenEMR bản `v8_6_0` (`sql/database.sql`):
- 293 bảng, đều InnoDB, nhưng **45 bảng không có PRIMARY KEY**, gồm cả bảng trung tâm `patient_data`.
- Galera nhân bản theo từng dòng và **cần PRIMARY KEY** để làm việc đó. Chính đội OpenEMR ghi trong issue
  [openemr#15245](https://github.com/openemr/openemr/pull/15245): *"Even primary-pinned Galera won't work without
  [PRIMARY KEY migration]"*. PR thêm khoá cho 45 bảng ([#15246](https://github.com/openemr/openemr/pull/15246)) chưa merge.
- Bản Kubernetes chính thức của OpenEMR ([openemr-devops](https://github.com/openemr/openemr-devops), thư mục
  `kubernetes/mysql/`) dùng **cùng operator 26.10.2, chế độ replication semi-sync**, image `mariadb:11.8.10`.

→ Dùng **replication 3 pod**, bám theo bản chính thức (họ dùng 2 pod, mình dùng 3 vì đã dọn chỗ trên master ở 1b).
Bài học: **trước khi chọn kiểu HA cho database, kiểm tra app có hỗ trợ không** (schema, tài liệu, issue của app).

### Replication MariaDB so với CNPG

Cùng ý tưởng: **1 primary nhận ghi, 2 replica chép lại và chỉ cho đọc**. Khác ở chi tiết:

| | `pg` (CNPG) | `mariadb` (mariadb-operator) |
|---|---|---|
| Chép cái gì | **WAL**: nhật ký thay đổi ở mức trang dữ liệu | **Binlog** (dạng `row`): nhật ký từng dòng bị thêm/sửa/xoá, đánh số bằng **GTID** (mã giao dịch toàn cục, vd. `0-10-155`) |
| Chờ replica không | Mặc định không chờ (bất đồng bộ) | **Semi-sync `AfterSync`**: commit chỉ trả về khi ≥ 1 replica đã nhận → failover không mất giao dịch đã commit. Replica im quá 10 s thì primary tạm về bất đồng bộ để không treo |
| Replica có ghi được không | Không (hot standby) | Không: `read_only=ON` (**trừ root**, xem bước 5) |
| Ai chọn primary mới | Operator + instance manager trong pod | Operator (qua container `agent` trong pod): chọn replica Ready có GTID cao nhất. Không có bỏ phiếu đa số như Mongo |
| Pod | Operator tự tạo pod `pg-1..3` | **StatefulSet** `mariadb` → `mariadb-0..2` |
| Service | `pg-rw` (ghi), `pg-ro` (replica), `pg-r` (tất cả) | `mariadb-primary` (ghi), `mariadb-secondary` (replica), `mariadb` (tất cả) |
| Dựng lại replica hỏng | `kubectl cnpg destroy` (1 lệnh) | Operator làm được nếu có khai báo nguồn sao lưu (`replica.bootstrapFrom` + `PhysicalBackup`) → **phase Backup**. Hiện chưa có → xoá PVC + pod bằng tay như StatefulSet thường |

```mermaid
flowchart LR
  APP["OpenEMR"] -- "ghi + đọc" --> PS["Service mariadb-primary"] --> M0[("mariadb-0<br/>primary")]
  M0 -- "binlog, chờ ≥ 1 ACK (semi-sync)" --> M1[("mariadb-1<br/>replica, read_only")]
  M0 -- "binlog, chờ ≥ 1 ACK (semi-sync)" --> M2[("mariadb-2<br/>replica, read_only")]
  SS["Service mariadb-secondary"] --> M1
  SS --> M2
  OP["mariadb-operator"] -. "theo dõi, failover:<br/>đổi podIndex, trỏ lại Service" .-> M0
```

### 1. Namespace + Secret mật khẩu root

```bash
kubectl create namespace mariadb
kubectl -n mariadb create secret generic mariadb-root --from-literal=password="$(openssl rand -hex 16)"
kubectl -n mariadb get secret mariadb-root          # chỉ xem tên + số key (DATA 1), không xem nội dung
```
- `openssl rand -hex 16`: 16 byte ngẫu nhiên viết dạng hex (32 ký tự). Chạy ngay trong lệnh nên mật khẩu không hiện
  trên màn hình, không nằm trong file nào. Ở 1d sẽ chép Secret này sang namespace của OpenEMR (installer cần root).
- Không tạo Secret cho user replication: operator tự sinh `mariadb-repl-password` (ngẫu nhiên).

### 2. File values

[`database/cluster-values.yaml`](../database/cluster-values.yaml). Chart `mariadb-cluster` chỉ sinh **1 object
`kind: MariaDB`**, chép nguyên khối `mariadb:` thành `spec`; mọi thứ còn lại do operator tạo. Các chỗ đáng chú ý:

| Field | Giá trị | Vì sao |
|---|---|---|
| `galera.enabled` | `false` | **Chart mặc định bật Galera**, Helm **gộp** values của mình vào values mặc định → nếu chỉ ghi `replication.enabled: true` thì thành bật cả 2. Lúc chạy thử, webhook từ chối: *"you may only enable one HA method at a time"* |
| `replicas` | `3` | 1 primary + 2 replica (mặc định 1 = server đơn) |
| `replication.semiSyncWaitPoint` | `AfterSync` | Mặc định `AfterCommit` (commit xong mới chờ replica → có lúc client đã thấy dữ liệu mà replica chưa có). `AfterSync` = như bản chính thức của OpenEMR |
| `replication.primary.autoFailover` | `true` (mặc định) | Primary chết → tự đẩy replica lên |
| `replication.agent.resources` | 10m / 64 Mi | Container phụ `agent` không có request mặc định |
| `resources` | 40m / 512 Mi, limit 1 CPU / 1 Gi | Theo ngân sách 1b: 40 + 10 = 50m mỗi pod |
| `storage` | 3 Gi, `longhorn-db` | Đĩa master chỉ còn ~12 Gi trống và Longhorn giữ lại 25% (`storage-minimal-available-percentage`) → 5 Gi quá sát. DB OpenEMR ban đầu < 1 Gi; nới rộng tại chỗ được (`resizeInUseVolumes`) |
| `affinity.antiAffinityEnabled` | `true` | **Mặc định `false`** → 2 pod có thể nằm cùng node, mất node đó là mất 2/3. `true` = mỗi pod 1 node |
| `podDisruptionBudget.maxUnavailable` | `1` | `kubectl drain` một node chỉ được đuổi 1 pod MariaDB mỗi lần |
| `myCnf` | `utf8mb4`, buffer pool 256M... | `utf8mb4_general_ci` là collation OpenEMR dùng (`MYSQL_COLLATION` trong `openemr.sh`). Buffer pool ~25% của limit 1 Gi |
| `tls.required` | `false` (mặc định) | Operator vẫn cấp chứng chỉ, nhưng cho phép kết nối không mã hoá. Bắt buộc TLS ở phase DevSecOps |
| `metrics.enabled` | `false` (mặc định) | Bật ở phase Monitoring |

Xem kỹ hơn bằng tài liệu ngay trên cluster: `kubectl explain mariadb.spec.replication --recursive | less`.

### 3. Xem trước, cho webhook kiểm tra

```bash
cd ~/hospital-platform/database
helm template mariadb mariadb-operator/mariadb-cluster --version 26.10.2 -n mariadb -f cluster-values.yaml
helm template mariadb mariadb-operator/mariadb-cluster --version 26.10.2 -n mariadb -f cluster-values.yaml \
  | kubectl apply --dry-run=server -f -          # mariadb.k8s.mariadb.com/mariadb created (server dry run)
```
- `helm template`: in YAML Helm sẽ gửi, không cài gì. Thấy đúng 1 object `kind: MariaDB` với `galera: enabled: false`.
- `kubectl apply --dry-run=server -f -`: gửi lên API server để **kiểm tra như thật** (schema CRD + webhook của operator)
  nhưng **không lưu**. `-f -` = đọc YAML từ ống dẫn `|`. Cách này bắt được lỗi Galera ở trên trước khi cài.

### 4. Cài và theo dõi

```bash
helm install mariadb mariadb-operator/mariadb-cluster --version 26.10.2 -n mariadb -f cluster-values.yaml
```
Terminal thứ 2:
```bash
watch -n 2 'kubectl get mariadb -n mariadb; kubectl get pods,pvc -n mariadb -o wide'
```
Sẽ thấy (2-4 phút, lâu nhất là tải image lần đầu):
1. PVC `storage-mariadb-0..2` được tạo (`Pending` → `Bound`), Longhorn tạo volume.
2. Pod `mariadb-0..2`: `Init` (init container chuẩn bị cấu hình) → `Running` với **READY `2/2`** (container `mariadb` + `agent`).
3. `kubectl get mariadb`: `READY True`, `STATUS Running`, `PRIMARY mariadb-0`.

Nếu kẹt:
```bash
kubectl -n mariadb describe mariadb mariadb | tail -20      # Events: operator đang làm gì / lỗi gì
kubectl -n mariadb logs mariadb-0 -c mariadb --tail=30      # log của MariaDB
kubectl -n mariadb logs mariadb-0 -c agent --tail=30        # log của agent (probe, lệnh từ operator)
kubectl -n mariadb-system logs deploy/mariadb-operator --tail=30 | grep -i mariadb/mariadb
kubectl get events -n mariadb --sort-by=.lastTimestamp | tail -20
```
Pod `Pending` với lý do `didn't match pod anti-affinity` / `Insufficient cpu` → kiểm tra node còn chỗ (bước 3 của 1a).

### 5. Kiểm tra

**Object, pod, ổ đĩa, Service:**
```bash
kubectl get mariadb -n mariadb                                   # PRIMARY mariadb-0
kubectl -n mariadb get pods -o wide                              # 3 pod, 3 node khác nhau (có cả rke2-master)
kubectl -n mariadb get sts,pvc,svc,pdb
kubectl -n mariadb get endpointslices                            # mỗi Service đang trỏ vào IP pod nào
```
- `mariadb-primary` phải trỏ vào **1 IP** (của `mariadb-0`), `mariadb-secondary` vào **2 IP** (2 replica), `mariadb`
  vào cả 3, `mariadb-internal` là headless service (cấp DNS riêng cho từng pod như mục 9 tuần 2).
- `endpointslices`: danh sách IP thật sau mỗi Service (thay cho `endpoints`, đã cũ).

**Trạng thái replication do operator ghi lại:**
```bash
kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status.replication}' | jq
```
- `roles`: `mariadb-0: Primary`, 2 pod còn lại `Replica`.
- Mỗi replica: `slaveIORunning: true` (luồng nhận binlog), `slaveSQLRunning: true` (luồng áp dụng), `secondsBehindMaster: 0`,
  `gtidCurrentPos` bằng nhau.
- `jq`: công cụ đọc JSON, ở đây chỉ dùng để in cho dễ nhìn.

**Hỏi thẳng MariaDB.** Tạo hàm ngắn để chạy SQL trong 1 pod bằng root, mật khẩu lấy từ biến môi trường **bên trong**
container (operator gắn Secret vào biến `MARIADB_ROOT_PASSWORD`), không hiện ra màn hình:
```bash
q() { kubectl -n mariadb exec "$1" -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -t -e "$0"' "$2"; }

for p in mariadb-0 mariadb-1 mariadb-2; do q $p "SELECT @@hostname, @@server_id, @@read_only, @@gtid_current_pos"; done
```
- `q() { ...; }`: hàm shell, dùng `q <pod> "<SQL>"`. Chỉ tồn tại trong terminal hiện tại.
- `sh -c '<lệnh>' "$2"`: chạy lệnh trong container; câu SQL truyền vào thành biến `$0` của `sh`. Dấu nháy đơn giữ nguyên
  `$MARIADB_ROOT_PASSWORD` để nó được đọc **trong container**, không phải trên bastion.
- `-t`: in kết quả dạng bảng. `@@tên`: đọc biến hệ thống của server.
- Kết quả đúng: `mariadb-0` có `read_only = 0`; `mariadb-1`, `mariadb-2` có `read_only = 1`; `server_id` khác nhau;
  `gtid_current_pos` giống nhau.

**Semi-sync trên primary, luồng chép trên replica:**
```bash
q mariadb-0 "SHOW STATUS LIKE 'Rpl_semi_sync_master_%'" | grep -E 'status|clients'   # status ON, clients 2
q mariadb-1 "SHOW REPLICA STATUS\G" | grep -E 'Master_Host|_Running:|Using_Gtid|Seconds_Behind'
```
- `Rpl_semi_sync_master_clients = 2`: cả 2 replica đang gửi ACK. `status = ON`: đang chạy semi-sync (OFF = đã tạm về bất
  đồng bộ vì quá 10 s không có ACK).
- `\G`: in dọc, mỗi cột 1 dòng (bảng quá rộng). `Master_Host` là tên DNS của `mariadb-0`; 2 dòng `..._Running: Yes`;
  `Using_Gtid: Current_Pos`.

**Ghi trên primary, đọc trên replica:**
```bash
q mariadb-0 "CREATE DATABASE lab; CREATE TABLE lab.t (id INT PRIMARY KEY, note VARCHAR(50)); INSERT INTO lab.t VALUES (1, 'ghi tren primary')"
for p in mariadb-1 mariadb-2; do q $p "SELECT @@hostname, t.* FROM lab.t t"; done   # cả 2 replica đều thấy dòng 1
q mariadb-0 "DROP DATABASE lab"
q mariadb-2 "SHOW DATABASES LIKE 'lab'"                          # rỗng: lệnh xoá cũng được chép
```

> **Không ghi vào replica bằng root.** `read_only=1` chặn user thường (như user `openemr` sau này), nhưng **root có quyền
> `READ ONLY ADMIN` nên vẫn ghi được** (operator cần quyền này để cấu hình replica). Ghi tay vào replica tạo ra giao dịch
> mà primary không có → `gtidStrictMode` làm luồng chép dừng lỗi, phải dựng lại replica. Vì vậy không thử "ghi vào replica"
> bằng root.

### 6. Tài nguyên thật

```bash
kubectl top pods -n mariadb --containers         # CPU/RAM từng container: mariadb, agent
kubectl describe nodes | grep -E '^Name:|^  cpu  |^  memory  '   # master ~1965m (98%) như tính ở 1b
```
`--containers`: tách số đo theo container trong pod. Ghi lại số đo vào bảng 1b (cột "Dùng thật").

### 7. Commit

```bash
cd ~/hospital-platform
git add database/cluster-values.yaml docs/01-deploy.md
git commit -m "Add MariaDB replication cluster"
git push
```

**Gỡ (nếu cần làm lại từ đầu):** `helm uninstall mariadb -n mariadb` xoá object `MariaDB` → operator xoá StatefulSet,
Service... Kiểm tra `kubectl -n mariadb get pvc`: PVC còn thì dữ liệu cũ còn, cài lại sẽ dùng lại; muốn trắng hẳn thì
`kubectl -n mariadb delete pvc --all` (**mất dữ liệu**).

---

## 1d. Helm chart OpenEMR, cài, dùng thử

Chart tự viết ở `helm/openemr/`, cùng khuôn với chart Odoo/Fineract ở repo trước: 1 Deployment + 1 PVC + 1 Service.

### Đọc kỹ image trước khi viết chart (3 cái bẫy)

Đọc `docker/release/openemr.sh`, `Dockerfile`, `meta/health/index.php` ở tag `v8_6_0` (cùng cách `curl raw...` ở 1a)
thấy 3 chỗ mà nếu chỉ copy compose sang K8s sẽ hỏng:

| Bẫy | Chi tiết | Chart xử lý |
|---|---|---|
| **PVC mới là thư mục rỗng** | Docker tự chép file có sẵn trong image vào *named volume* rỗng; **Kubernetes thì không**. Gắn PVC rỗng vào `sites/` sẽ che mất `sites/default/sqlconf.php` → cài lỗi. Image có sẵn 1 bản sạch ở `/swarm-pieces/sites`, nhưng `openemr.sh` chỉ chép lại khi bật `SWARM_MODE` | Init container `sites-init` chép `/swarm-pieces/sites` vào PVC **1 lần** (khi chưa có `sites/default`) |
| **`readyz` luôn trả HTTP 200** | Kể cả DB chết, trang vẫn trả 200 với nội dung `{"checks":{"database":false}}` → probe `httpGet` lúc nào cũng "khỏe" | Readiness là probe `exec`: `curl` lấy JSON rồi `grep` tìm `"status":"ready"` và `"database":true` |
| **`MYSQL_COLLATION` không có tác dụng** | Biến được khai báo trong `openemr.sh` nhưng không truyền vào installer; installer luôn dùng `utf8mb4_general_ci` | Không đặt biến này. Bảng mã đã khớp với `collation-server` ở 1c |

Ngoài ra kiểm tra thêm (đã thử thật từ pod `mariadb-1`):
- `root@'%'` (root đăng nhập từ pod khác qua mạng) **có sẵn**, do operator tạo → installer dùng được.
- Kết nối tới `mariadb-primary` đi bằng **TLS 1.3**: client MariaDB 11.x mặc định kiểm tra chứng chỉ server mà vẫn kết
  nối được với chứng chỉ do operator cấp → không cần cấu hình TLS phía OpenEMR.
- Một số lệnh của script dùng `mariadb --skip-ssl` → **phải giữ `tls.required: false`** ở `cluster-values.yaml` (1c).
  Muốn bắt buộc TLS thì để phase DevSecOps làm (cần thêm biến `FORCE_DATABASE_SSL_CONNECT` + chứng chỉ).

### Vì sao không dùng thẳng manifest K8s chính thức

Repo `openemr-devops` có thư mục `kubernetes/` (đã xem ở 1c). Bản đó làm cho môi trường lớn:

| | Bản chính thức | Bản của ta |
|---|---|---|
| Số pod OpenEMR | 3, `SWARM_MODE=yes` (bầu 1 pod "leader" lo việc cài, các pod khác chờ) | 1, `SWARM_MODE=no` |
| Volume `sites` | NFS, **RWX** (nhiều node cùng ghi) | Longhorn, **RWO** + strategy `Recreate` |
| Session đăng nhập | Redis Sentinel 3 pod | File trong container (pod khởi động lại = phải đăng nhập lại) |
| Kết nối DB/Redis | mTLS, chứng chỉ do cert-manager + trust-manager cấp | TLS mặc định của operator, không chứng chỉ client |
| Giữ lại | `preStop: sleep 10`, startup probe 20 phút, `automountServiceAccountToken: false`, limit 1 CPU / 1 GB | Lấy cả 4 ý này |

Nhiều pod chỉ thật sự HA khi có cả RWX lẫn Redis → để sau, ghi ở bảng quyết định ("Nhiều pod").

### Pod khởi động thế nào

```mermaid
flowchart TD
  A["Pod được xếp lên 1 worker<br/>Longhorn gắn PVC openemr-sites"] --> I{"init container sites-init:<br/>có sites/default chưa?"}
  I -->|"chưa (PVC mới)"| C["rsync /swarm-pieces/sites → PVC"] --> S
  I -->|"có rồi"| S["container openemr chạy openemr.sh"]
  S --> Q{"sqlconf.php: $config = 1?"}
  Q -->|"0 (lần đầu)"| INST["auto_configure.php bằng root:<br/>tạo DB openemr, user openemr@'%',<br/>~300 bảng, user web admin<br/>(5-15 phút)"] --> W["ghi $config = 1 vào sqlconf.php"] --> AP
  Q -->|"1"| AP["bật Apache :80<br/>(vài giây)"]
  AP --> P["startup probe /livez qua<br/>→ readiness (readyz + database:true)<br/>→ 1/1 READY, Service có endpoint"]
```

### 1. Namespace + Secret

```bash
kubectl create namespace openemr

# Bản sao mật khẩu root MariaDB (Secret chỉ đọc được trong namespace của nó)
kubectl -n openemr create secret generic openemr-db-root \
  --from-literal=password="$(kubectl -n mariadb get secret mariadb-root -o jsonpath='{.data.password}' | base64 -d)"

# Mật khẩu user DB "openemr" + mật khẩu tài khoản web "admin"
kubectl -n openemr create secret generic openemr-credentials \
  --from-literal=db-password="$(openssl rand -hex 16)" \
  --from-literal=admin-password="$(openssl rand -hex 16)"

kubectl -n openemr get secrets          # 2 secret, cột DATA: 1 và 2
```
- Pod chỉ đọc được Secret **cùng namespace**, nên phải tạo bản sao `mariadb-root` trong `openemr` (giống `odoo-db` ở
  repo trước). Bản sao **không tự cập nhật**: đổi mật khẩu root thì phải tạo lại.
- `-o jsonpath='{.data.password}'`: chỉ lấy 1 trường của object. Giá trị trong `data` được mã hoá **base64** (không
  phải mã hoá bảo mật, chỉ là cách viết) → `base64 -d` giải mã. Cả chuỗi nằm trong `$(...)` nên mật khẩu đi thẳng vào
  lệnh tạo Secret, **không hiện ra màn hình**.
- Mật khẩu dạng hex (chỉ 0-9a-f) là **bắt buộc**: script ghép các mật khẩu thành 1 chuỗi cách nhau bằng dấu cách rồi
  tách lại → mật khẩu có dấu cách hoặc ký tự lạ sẽ hỏng.

### 2. Các file của chart

```
helm/openemr/
├── Chart.yaml              # tên, version chart 0.1.0, appVersion 8.6.0
├── values.yaml             # mọi giá trị chỉnh được, có chú thích
└── templates/
    ├── _helpers.tpl        # tên + label dùng chung
    ├── pvc.yaml            # PVC openemr-sites 2Gi longhorn, giữ lại khi helm uninstall
    ├── service.yaml        # Service openemr :80 (ClusterIP)
    ├── deployment.yaml     # pod: init sites-init + container openemr
    └── NOTES.txt           # hướng dẫn in ra sau helm install
```

Những điểm chính trong `deployment.yaml` / `values.yaml`:

| Phần | Giá trị | Vì sao |
|---|---|---|
| `strategy` | `Recreate` | PVC RWO: pod cũ phải dừng, nhả volume rồi pod mới mới gắn được (như Odoo) |
| `affinity` | không lên node có label `control-plane` | Master đã 98% CPU request |
| `tolerations` | `not-ready` / `unreachable` 300 s | Giá trị mặc định của K8s, viết rõ ra để test 1e có thể chỉnh |
| `env` | `MYSQL_HOST=mariadb-primary.mariadb.svc.cluster.local`, `MYSQL_USER/DATABASE=openemr`, `MYSQL_ROOT_USER=root`, mật khẩu lấy từ Secret | Tên DNS đầy đủ vì Service ở namespace khác. `mariadb-primary` luôn trỏ vào primary hiện tại → failover không cần sửa gì |
| `MANUAL_SETUP` / `SWARM_MODE` | `no` / `no` | Đều là mặc định, viết ra cho rõ: tự cài, 1 pod |
| `startupProbe` | `GET /meta/health/livez`, 120 × 10 s = 20 phút | Apache chỉ bật sau khi cài xong |
| `readinessProbe` | exec `curl readyz` + `grep` | Xem bẫy số 2. Lỗi → pod bị rút khỏi Service, **không** bị khởi động lại |
| `livenessProbe` | `GET /livez` mỗi 20 s | Không hỏi DB → lúc đổi primary MariaDB, pod không bị giết oan |
| `preStop` | `sleep 10` | Khi xoá pod, Service rút endpoint không ngay lập tức; Apache phục vụ thêm 10 s (bài học 14e của Fineract) |
| `resources` | 250m / 512Mi, limit 1 CPU / 1Gi | Ngân sách 1a |
| Chạy bằng root | không đặt `runAsNonRoot` | `openemr.sh` cần root (sửa `/etc/php*`, sinh key TLS, `chmod` trong `sites`) rồi **tự hạ quyền** xuống user `apache` (uid 1000) cho installer và Apache |

### 3. Xem trước, kiểm tra

```bash
cd ~/hospital-platform
helm lint helm/openemr
helm template openemr helm/openemr -n openemr | less
helm template openemr helm/openemr -n openemr | kubectl apply --dry-run=server -f -
```
- `helm lint`: kiểm tra cú pháp chart. Một dòng `[INFO] icon is recommended` là bình thường.
- `helm template`: in ra YAML cuối cùng (sau khi điền values) mà không cài. Xem phần `deployment` có đủ `env`, probe.
- `--dry-run=server`: gửi lên API server kiểm tra nhưng không tạo gì → 3 dòng `... created (server dry run)`.

### 4. Cài và theo dõi lần cài đầu

```bash
helm install openemr helm/openemr -n openemr
watch -n 5 kubectl -n openemr get pods,pvc -o wide
```
Thứ tự sẽ thấy: PVC `Bound` → pod `Init:0/1` (kéo image ~600 MB dạng nén, lần đầu mất 1-2 phút) → `PodInitializing` →
`Running 0/1` (đang cài, lâu nhất) → `Running 1/1`. Bấm `Ctrl+C` để thoát `watch`.

Ở terminal khác, xem log:
```bash
kubectl -n openemr logs deploy/openemr -c sites-init          # "empty sites volume: copying ..." + danh sách file
kubectl -n openemr logs deploy/openemr -c openemr -f           # log cài đặt, -f = đi theo log mới
```
- `-c <tên>`: chọn container trong pod (pod này có 2: `sites-init` và `openemr`).
- Các dòng mốc trong log: `Running quick setup!` → `Running OpenEMR auto configuration...` →
  `[TIMING] Auto-configuration took ...s` → `Setup Complete!` → `Starting Apache!`. **Ghi lại số giây
  Auto-configuration** để so sánh (semi-sync + `sync_binlog=1` làm mỗi lần ghi chậm hơn 1 chút so với DB đơn).

> **Kết quả thật (21/12):** `Auto-configuration took 34.0s`, cả script `36.0s` trước khi bật Apache → pod `1/1` chưa tới
> 1 phút sau khi kéo xong image. Nhanh hơn nhiều so với "5-10 phút" trong tài liệu của OpenEMR (số đó tính cả kéo image
> và máy yếu). Startup probe 20 phút vẫn giữ, phòng khi DB chậm. Sau khi cài: **298 bảng** trên cả 3 pod MariaDB (bằng nhau → việc
> cài đã chép đủ sang 2 replica), **46 bảng không có primary key**. Lúc rảnh OpenEMR dùng
> ~8m CPU / ~130 Mi RAM.

Nếu kẹt:

| Hiện tượng | Xem | Thường do |
|---|---|---|
| `Pending` | `kubectl -n openemr describe pod -l app.kubernetes.io/name=openemr` → `Events` | Thiếu CPU request trên worker (Odoo/Fineract đang bật?) |
| `Init:CreateContainerConfigError` | như trên | Thiếu Secret hoặc sai tên key |
| Log lặp `Couldn't set up` | log container `openemr` | Sai mật khẩu root (Secret `openemr-db-root`), hoặc MariaDB không `Ready` |
| `Running 0/1` mãi sau khi đã có `Starting Apache!` | `kubectl -n openemr exec deploy/openemr -c openemr -- curl -s http://127.0.0.1/meta/health/readyz` | Xem trường nào `false` |

### 5. Kiểm tra

**Phía Kubernetes:**
```bash
kubectl -n openemr get deploy,pod,svc,endpointslices,pvc -o wide
kubectl -n openemr exec deploy/openemr -c openemr -- curl -s http://127.0.0.1/meta/health/readyz; echo
kubectl -n openemr exec deploy/openemr -c openemr -- grep -E '^.(host|port|login|dbase|config)[[:space:]=]' sites/default/sqlconf.php
```
- `readyz` trả dạng `{"status":"ready","checks":{"installed":true,"database":true,...}}`.
- `grep` chỉ in các dòng `$host`, `$port`, `$login`, `$dbase`, `$config` của `sqlconf.php`, **cố ý bỏ dòng `$pass`**.
  Phải thấy host `mariadb-primary...` và `$config = 1`. (`.` trong regex khớp ký tự `$`; `[[:space:]=]` để không khớp
  nhầm tên biến dài hơn.)

**Phía MariaDB** (hàm `q` của 1c, định nghĩa lại nếu đã mở terminal mới):
```bash
q() { kubectl -n mariadb exec "$1" -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -t -e "$0"' "$2"; }

q mariadb-0 "SELECT user, host FROM mysql.user WHERE user = 'openemr'"          # openemr | %
# Số bảng trên CẢ 3 pod phải bằng nhau: việc cài đặt đã được chép sang 2 replica
for p in mariadb-0 mariadb-1 mariadb-2; do
  q $p "SELECT @@hostname, COUNT(*) AS tables FROM information_schema.tables WHERE table_schema = 'openemr'"
done
# Số bảng KHÔNG có primary key: lý do OpenEMR chưa chạy được trên Galera (1c)
q mariadb-0 "SELECT COUNT(*) AS no_pk FROM information_schema.tables t
  WHERE t.table_schema = 'openemr' AND t.table_type = 'BASE TABLE' AND NOT EXISTS (
    SELECT 1 FROM information_schema.table_constraints c
    WHERE c.table_schema = t.table_schema AND c.table_name = t.table_name AND c.constraint_type = 'PRIMARY KEY')"
kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status.replication}' | jq '.replicas[] | {gtidCurrentPos, secondsBehindMaster}'
```
- Nếu pod primary đã đổi (`kubectl get mariadb -n mariadb`, cột PRIMARY), thay `mariadb-0` bằng tên primary.
- `NOT EXISTS (SELECT ...)`: lấy những bảng mà **không có** dòng nào kiểu `PRIMARY KEY` trong danh sách ràng buộc.
  Replication dạng `row` vẫn chạy với các bảng này, chỉ là replica áp dụng thay đổi chậm hơn (phải quét cả bảng để tìm
  dòng); với dữ liệu lab thì không đáng kể.

### 6. Đăng nhập, tạo dữ liệu mẫu

```bash
kubectl -n openemr get secret openemr-credentials -o jsonpath='{.data.admin-password}' | base64 -d; echo
kubectl -n openemr port-forward svc/openemr 18081:80
```
- Lệnh 1 **in mật khẩu admin ra màn hình** (cần để đăng nhập) → đừng dán vào chỗ khác. `; echo` để xuống dòng.
- Mở `http://localhost:18081` (VS Code tự chuyển tiếp port từ bastion về máy, như Fineract ở cổng 18080). Đăng nhập
  `admin` + mật khẩu trên. Trang đăng nhập có ô chọn ngôn ngữ giao diện.

Thử 1 vòng nghiệp vụ:
1. **Patient → New/Search**: tạo bệnh nhân (họ, tên, ngày sinh, giới tính) → **Create New Patient**.
2. Trong hồ sơ bệnh nhân vừa tạo: thêm 1 **lịch hẹn** (Appointments → Add) hoặc vào **Calendar** đặt lịch cho hôm nay.
3. (Tuỳ chọn) **Encounter** (lần khám): ghi lý do khám, rồi thêm vital signs (huyết áp, cân nặng).

Đọc lại dữ liệu **từ 1 replica** (chứng minh dữ liệu web ghi ở primary đã sang replica):
```bash
q mariadb-2 "SELECT pid, fname, lname, DOB, sex FROM openemr.patient_data"
q mariadb-2 "SELECT pc_eid, pc_pid, pc_title, pc_eventDate, pc_startTime FROM openemr.openemr_postcalendar_events ORDER BY pc_eid DESC LIMIT 3"
```
`patient_data` chính là 1 trong các bảng không có primary key ở trên.

### 7. Tài nguyên thật

```bash
kubectl top pods -n openemr --containers
kubectl top pods -n mariadb --containers
kubectl describe nodes | grep -E '^Name:|^  cpu  |^  memory  '
```
Ghi lại mức dùng lúc rảnh và lúc đang thao tác trên web, so với request 250m / 512Mi.

### 8. Commit

```bash
cd ~/hospital-platform
git add helm/openemr docs/01-deploy.md
git commit -m "Add OpenEMR Helm chart"
git push
```

**Gỡ / cài lại từ đầu:** `helm uninstall openemr -n openemr` xoá Deployment + Service, **giữ PVC** (annotation `keep`).
PVC `sites` và DB `openemr` là **1 cặp**: `sqlconf.php` trong PVC nói "đã cài" và trỏ vào DB. Muốn cài trắng thì
phải xoá **cả hai**:
```bash
kubectl -n openemr delete pvc openemr-sites
q mariadb-0 "DROP DATABASE openemr; DROP USER 'openemr'@'%'"     # mariadb-0 = primary hiện tại
```
Chỉ xoá PVC mà giữ DB → installer gặp DB/user `openemr` đã có sẵn, cài lỗi và log lặp `Couldn't set up`. Chỉ xoá DB mà
giữ PVC → pod tưởng đã cài, Apache chạy nhưng không kết nối được DB → mãi `0/1`.

---

## 1e. Test HA: OpenEMR và MariaDB sống sót qua sự cố thế nào

Bốn bài, đi từ nhẹ tới nặng. Mỗi bài ghi lại: **thời gian gián đoạn** của web và của việc ghi DB, **dữ liệu còn đủ
không**, **pod OpenEMR có bị khởi động lại không**. Cuối mục có bảng so sánh với Odoo và Fineract (repo trước).

| Bài | Làm gì | Câu hỏi muốn trả lời |
|---|---|---|
| 1 | Xoá pod OpenEMR | App 1 pod + volume RWO mất bao lâu để quay lại? Người dùng có bị đăng xuất không? |
| 2 | **Switchover**: chủ động đổi primary MariaDB | Đổi primary có kế hoạch thì app có cảm thấy gì không? |
| 3 | **Failover**: xoá pod primary MariaDB | Primary chết bất ngờ: operator chọn primary mới mất bao lâu, có mất giao dịch nào không? |
| 4 | Tắt node đang chạy **cả** OpenEMR **lẫn** primary | Trường hợp xấu nhất: app và DB chính cùng chết một lúc |

Mọi lệnh dưới đây viết **đầy đủ**, không dùng hàm hay biến tự định nghĩa: copy từng khối là chạy được, kể cả ở terminal
mới mở. Chỗ nào phải thay tên pod/số thì có ghi chú ngay bên cạnh.

### Đã sửa gì sau các lần chạy trước (tóm tắt)

Hướng dẫn này là bản cuối, sau 21-22/12 chạy nhiều lần và gặp các lỗi sau. Cấu hình hiện tại đã sửa hết những gì sửa
được:

| Lỗi gặp | Vì sao | Đã sửa bằng |
|---|---|---|
| Bài 3: **mất 28 giao dịch** đã báo `ok` (split-brain) | `semiSyncBootAsReplica: false` (mặc định): primary cũ khởi động lại thì **ghi được**, trong khi Service `mariadb-primary` (chọn pod theo tên) vẫn trỏ vào nó vì failover chưa xong | `semiSyncBootAsReplica: true`: pod nào khởi động cũng ở `read_only`, chỉ operator cho primary thật ghi |
| Replica hỏng sau split-brain, operator không tự sửa | Replication không có cách dựng lại replica khi chưa khai báo nguồn dữ liệu | `PhysicalBackup` mẫu + `bootstrapFrom` + `recovery`: operator tự chụp backup từ pod khoẻ rồi dựng lại replica lỗi |
| Sau failover, 1 replica vẫn chép từ **primary cũ** (đứng yên mà vẫn báo `io/sql true`) → switchover sau đó treo, primary bị khoá ghi | Lỗi của operator 26.10.2 | Kiểm tra `Master_Host` của từng replica sau mỗi bài; sai thì `CHANGE MASTER` tay (mục *Lệnh kiểm tra*) |
| Bài 4: failover bị chặn hoàn toàn | Webhook của operator chỉ 1 pod, nằm đúng node bị tắt; webhook có `failurePolicy: Fail` → API server từ chối mọi thay đổi object `MariaDB` | Operator và webhook mỗi loại 2 pod, anti-affinity bắt buộc khác node (`database/operator-values.yaml`) |
| Bài 4: operator **thấy** primary chết (`currentPrimaryFailingSince`) nhưng **không tự failover** khi mất cả node | Chưa rõ: lỗi bị ghi ở mức log debug (ẩn). Xoá pod primary (bài 3) thì failover tự động chạy bình thường | **Failover tay** bằng `patch podIndex` (bài 4, bước 4). Production nên dùng MaxScale (proxy của MariaDB tự failover) |
| Bài 4: giữa lúc mất node, operator **dựng lại 1 replica khoẻ** từ backup | Replica chỉ không nối được tới primary đã chết, nhưng lỗi kéo dài quá `errorDurationThreshold: 5m` → bị coi là hỏng | Nâng `errorDurationThreshold` lên `30m` (lỗi 1236 vẫn được dựng lại ngay) |

Bài học chung: HA "tự động" cấu hình sai có thể **tệ hơn** không HA: không failover thì chỉ gián đoạn, failover sai thì
**mất dữ liệu client tưởng đã lưu**. Watcher ghi + đếm `ok` là cách duy nhất phát hiện, vì nhìn `kubectl get` thì mọi
thứ đều `Running`.

### 0. Chuẩn bị

**0.1. Áp cấu hình mới nhất** (chạy lại cũng không sao: không đổi gì thì Helm chỉ tăng số revision):
```bash
cd ~/hospital-platform
helm upgrade mariadb-operator mariadb-operator/mariadb-operator --version 26.10.2 -n mariadb-system \
  -f database/operator-values.yaml
helm upgrade mariadb mariadb-operator/mariadb-cluster --version 26.10.2 -n mariadb \
  -f database/cluster-values.yaml
kubectl get mariadb -n mariadb -w            # chờ READY True, STATUS Running rồi Ctrl+C
```
Những gì cấu hình này bật (đọc chú thích trong 2 file values):

| File | Khoá | Giá trị | Ý nghĩa |
|---|---|---|---|
| `cluster-values.yaml` | `replication.semiSyncBootAsReplica` | `true` | Pod khởi động lên ở `read_only`, không bao giờ 2 primary |
| | `replication.replica.bootstrapFrom` | `physicalBackupTemplateRef: mariadb-pb-template` | Dựng replica mới/hỏng từ backup theo mẫu này |
| | `replication.replica.recovery` | `enabled: true`, `errorDurationThreshold: 30m` | Tự dựng lại replica lỗi: lỗi 1236 → ngay; lỗi khác → sau 30 phút |
| | `physicalBackups` (cuối file) | mẫu `pb-template`: `schedule.suspend: true`, `target: PreferReplica`, `waitForIt: false`, PVC `longhorn` 1Gi | Chart tạo object `PhysicalBackup` tên `mariadb-pb-template`, **chỉ là khuôn**, không tự chạy |
| `operator-values.yaml` | `ha` | `enabled: true`, `replicas: 2` | 2 pod operator, chỉ 1 pod (**leader**) làm việc, pod kia giành quyền sau ~15 s nếu leader chết |
| | `affinity` / `webhook.affinity` | `podAntiAffinity` bắt buộc theo `kubernetes.io/hostname` | 2 pod cùng loại không bao giờ cùng node |
| | `webhook.ha` | `enabled: true`, `replicas: 2` | 2 pod webhook, không cần leader, Service chia request |
| | `pdb` / `webhook.pdb` | `maxUnavailable: 1` | `kubectl drain` chỉ được đuổi 1 pod mỗi loại một lúc |
| | `certController` | 1 pod | Chết thì chỉ việc gia hạn chứng chỉ (90 ngày) phải chờ |

- `PhysicalBackup` = bản chụp vật lý (`mariadb-backup` chép nguyên thư mục dữ liệu). PVC backup dùng `longhorn`
  (3 bản sao) để sống được khi mất 1 node. Đây **chưa phải backup thật** (cùng cluster); phase Backup đưa ra S3.
- `waitForIt: false`: mặc định backup chỉ chạy khi object `MariaDB` Ready; lúc cần phục hồi thì cluster không Ready.
- Vì sao operator 2 pod chứ không 3: anti-affinity bắt buộc + 3 pod = cần cả 3 node, mất 1 node thì pod thứ 3 `Pending`.

**0.2. Operator và webhook nằm ở 2 node khác nhau:**
```bash
kubectl -n mariadb-system get pods -o wide
kubectl -n mariadb-system get lease -o custom-columns=NAME:.metadata.name,HOLDER:.spec.holderIdentity
```
Đúng: 2 pod `mariadb-operator-...` ở 2 node khác nhau, 2 pod `mariadb-operator-webhook-...` ở 2 node khác nhau,
1 pod `cert-controller`. `Lease` = object nhỏ dùng làm "ghế leader": `HOLDER` là tên pod operator đang làm việc.

**0.3. Bảng ghi thử.** Watcher sẽ ghi 1 dòng mỗi giây vào bảng này. Xem pod nào là primary rồi tạo bảng trên pod đó:
```bash
kubectl get mariadb -n mariadb                         # cột PRIMARY, ví dụ mariadb-0
kubectl -n mariadb exec mariadb-0 -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "
  CREATE TABLE IF NOT EXISTS openemr.ha_probe (id INT AUTO_INCREMENT PRIMARY KEY, ts DATETIME(3) DEFAULT NOW(3));
  TRUNCATE TABLE openemr.ha_probe"'                    # đổi mariadb-0 thành pod PRIMARY
```
- `-c mariadb`: pod có 2 container (`mariadb` + `agent` của operator), phải chọn container chạy MariaDB.
- `sh -c '...'`: chạy lệnh trong shell **của container**, để `$MARIADB_ROOT_PASSWORD` (biến môi trường của container,
  lấy từ secret `mariadb-root`) được thay ở trong đó; mật khẩu không đi qua terminal của mình.
- `DATETIME(3)` = thời gian có phần nghìn giây; `DEFAULT NOW(3)` tự điền lúc ghi.
- `TRUNCATE`: xoá hết dòng, id đếm lại từ 1, để mỗi lần demo đếm từ đầu.
- Bảng nằm trong DB `openemr` vì user `openemr` (watcher dùng) chỉ có quyền ở đó. Xoá ở bước dọn dẹp.

**0.4. Pod theo dõi** [`tests/watcher.yaml`](../tests/watcher.yaml): đặt thẳng lên master (master không bị tắt ở bài
nào), gồm 2 container:

| Container | Mỗi lần | Dòng in ra | Ý nghĩa |
|---|---|---|---|
| `web` (2 s) | gọi `/livez` và `/readyz` qua Service `openemr` | `live=200 db=ok` | `live`: mã HTTP của PHP. `db`: `readyz` nói gì về DB (`ok` / `FAIL` / `ERR` / `000` = không ai trả lời) |
| `db` (1 s) | `INSERT` 1 dòng vào `ha_probe` qua `mariadb-primary`, bằng user `openemr` | `ok id=57 host=mariadb-0` | `ok` chỉ in ra khi server đã xác nhận COMMIT; `host` = pod đang làm primary. `ERR ...` = dòng lỗi đầu tiên |

```bash
kubectl -n openemr delete pod watcher --force --grace-period=0 --ignore-not-found   # xoá watcher cũ nếu còn
kubectl apply -f tests/watcher.yaml
kubectl -n openemr wait pod watcher --for=condition=Ready --timeout=120s
kubectl -n openemr logs -f watcher -c web       # terminal 1, để chạy suốt 1e
kubectl -n openemr logs -f watcher -c db        # terminal 2
```
- `--force --grace-period=0`: xoá ngay khỏi API, không chờ pod tự tắt. Dùng được vì watcher không giữ dữ liệu, và cần
  khi watcher cũ kẹt `Unknown` (cluster từng bị tắt). `--ignore-not-found`: không báo lỗi nếu chưa có.
- `kubectl wait --for=condition=Ready`: đứng chờ tới khi pod Ready (tối đa 120 s).
- Watcher dùng user `openemr`, **không dùng root**: nếu Service lỡ trỏ vào replica, `read_only` từ chối lệnh ghi.
  Root thì vẫn ghi được (quyền `READ ONLY ADMIN`, xem 1c) và làm hỏng replica.
- Service chỉ gửi request tới pod **Ready**. Nếu DB chết lâu hơn ~30 s (readiness hỏng 3 lần × 10 s), pod OpenEMR bị
  rút khỏi Service → `web` in `live=000 db=000` dù PHP vẫn chạy. Đúng thiết kế.

### Lệnh kiểm tra (chạy sau mỗi bài, ở terminal 3)

**K1. Trạng thái chung:**
```bash
kubectl get mariadb -n mariadb
kubectl -n mariadb get pods -o wide
kubectl -n openemr get pods -o wide
kubectl -n mariadb get svc mariadb-primary -o jsonpath='{.spec.selector.statefulset\.kubernetes\.io/pod-name}'; echo
```
Đúng: `READY True`, `STATUS Running`; 3 pod `mariadb-N` `2/2`; OpenEMR `1/1`; dòng cuối (Service `mariadb-primary`
đang gửi vào pod nào) **trùng** cột `PRIMARY`.

**K2. Từng pod: vai trò, vị trí dữ liệu, số dòng:**
```bash
for p in mariadb-0 mariadb-1 mariadb-2; do
  kubectl -n mariadb exec $p -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -e "
    SELECT @@hostname, IF(@@read_only, \"replica\", \"PRIMARY\"), @@gtid_current_pos,
           (SELECT COUNT(*) FROM openemr.ha_probe), (SELECT COUNT(*) FROM openemr.patient_data)"'
done
kubectl -n openemr logs watcher -c db | grep -c ' ok '
```
- `for p in ...; do ...; done`: vòng lặp bash, chạy lệnh bên trong lần lượt với `p` = từng tên pod.
- `-N`: không in tên cột, mỗi pod 1 dòng: `tên  vai  GTID  số_dòng_ha_probe  số_bệnh_nhân`.
- `\"replica\"`: chuỗi trong SQL viết bằng nháy kép (MariaDB cho phép); `\` để nháy kép đi qua được shell.
- `grep -c ' ok '`: đếm số dòng `ok` watcher đã in.

Đúng:
- Đúng **1** pod `PRIMARY`, trùng cột `PRIMARY` ở K1.
- 3 pod **cùng GTID** và cùng số dòng (hoặc kém nhau 1-2 vì watcher đang ghi, pod hỏi sau thấy nhiều hơn).
- Số bệnh nhân = 1 (tạo ở 1d).
- **Số dòng `ha_probe` trên primary ≥ số dòng `ok`** → không mất giao dịch nào đã báo thành công. Có thể lớn hơn: đôi
  khi COMMIT xong nhưng câu trả lời không về tới client (kết nối đứt đúng lúc), client in `ERR` dù dòng đã ghi.
  **Nhỏ hơn = mất dữ liệu**, điều semi-sync phải ngăn.
- Pod đang không chạy (bài 4) thì lệnh `exec` của pod đó báo lỗi, bỏ qua.

**K3. Từng replica đang chép từ đâu** (operator có thể báo replica khoẻ dù nó chép từ nhầm nguồn):
```bash
for p in mariadb-0 mariadb-1 mariadb-2; do
  echo "== $p"
  kubectl -n mariadb exec $p -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "SHOW REPLICA STATUS\G"' |
    grep -E ' (Master_Host|Slave_IO_Running|Slave_SQL_Running|Last_IO_Error|Last_SQL_Error|Gtid_IO_Pos):'
done
```
- `\G`: in kết quả dọc (mỗi cột 1 dòng) thay vì bảng ngang rất dài; `grep -E` chỉ giữ vài dòng cần xem.

Đúng: primary in trống (nó không chép từ ai). Mỗi replica: `Master_Host: <primary>.mariadb-internal...`,
`Slave_IO_Running: Yes`, `Slave_SQL_Running: Yes`, 2 dòng `Last_..._Error` trống, `Gtid_IO_Pos` ≈ GTID của primary.

**Nếu 1 replica có `Master_Host` không phải primary** (lỗi operator, xem bảng tóm tắt): trỏ tay nó về primary. Chỉ đổi
**nguồn** chép; user, mật khẩu, chế độ GTID giữ nguyên:
```bash
kubectl -n mariadb exec mariadb-2 -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "
  STOP REPLICA;
  CHANGE MASTER TO MASTER_HOST=\"mariadb-0.mariadb-internal.mariadb.svc.cluster.local\";
  START REPLICA"'                      # mariadb-2 = replica bị sai, mariadb-0 = primary hiện tại: đổi cho đúng
```
Rồi chạy lại K3. Nếu replica báo lỗi `1236` (có giao dịch primary không có), operator tự dựng lại nó từ PhysicalBackup
(`STATUS Recovering replicas`, xem *Theo dõi phục hồi* ở bài 3).

### Bài 1. Xoá pod OpenEMR

Đăng nhập web trước (port-forward như 1d), mở trang bệnh nhân.
```bash
kubectl -n openemr delete pod -l app.kubernetes.io/name=openemr; date
kubectl -n openemr get pods -o wide -w        # chờ pod mới 1/1 rồi Ctrl+C
```
Mong đợi:
- Watcher `web`: `000` ngay khi bắt đầu xoá (pod đang tắt bị rút khỏi Service), rồi `200 ok` khi pod mới Ready.
  `db` **không bị ảnh hưởng** (MariaDB không bị đụng tới).
- Thứ tự: pod cũ `Terminating` (preStop `sleep 10` + tắt Apache) → Longhorn tháo volume → pod mới gắn volume →
  `sites-init` in `already initialized, skipping` → script vài giây (`$config = 1` nên không cài lại) → Ready.
- `kubectl port-forward` **chết** theo pod cũ (nó nối vào 1 pod cụ thể, không phải Service) → chạy lại:
  `kubectl -n openemr port-forward svc/openemr 18081:80`.
- Trình duyệt **bị đăng xuất**: session PHP lưu dạng file trong container, pod mới không có. Tab đang mở hiện trang
  trắng HTTP 400 (cookie session cũ) → mở lại URL gốc `http://localhost:18081/`. Bản chính thức dùng Redis để giữ
  session; ta chấp nhận điểm yếu này.

Kiểm tra không cài lại (không có dòng `Running quick setup`):
```bash
kubectl -n openemr logs deploy/openemr -c sites-init
kubectl -n openemr logs deploy/openemr -c openemr | grep -E 'Running quick setup|TIMING\] Total|Starting Apache'
```
Rồi chạy K1, K2.

### Bài 2. Switchover: đổi primary có kế hoạch

Chọn 1 replica làm primary mới. **Trước khi đổi, chạy K3**: replica đích phải chép từ primary hiện tại và `Gtid_IO_Pos`
bằng primary. Switchover khoá ghi trên primary trong lúc chờ replica đích bắt kịp; replica chép nhầm nguồn thì không
bao giờ kịp → treo, OpenEMR không ghi được.
```bash
kubectl get mariadb -n mariadb                            # cột PRIMARY hiện tại
kubectl -n mariadb get pods -o wide                       # pod nào ở node nào
kubectl patch mariadb mariadb -n mariadb --type=merge \
  -p '{"spec":{"replication":{"primary":{"podIndex":2}}}}'; date     # 2 = mariadb-2; chọn 1 replica, đổi số cho đúng
kubectl get mariadb -n mariadb -w                         # chờ PRIMARY đổi, STATUS Running rồi Ctrl+C
```
- `kubectl patch --type=merge -p '<JSON>'`: sửa đúng 1 trường của object, không cần file. Ở đây đổi
  `spec.replication.primary.podIndex`, trường operator dùng để biết pod nào phải là primary.
- `-w` (watch): in thêm 1 dòng mỗi khi object đổi: `STATUS` qua `Switching primary to 'mariadb-2'` rồi về `Running`.

Operator làm 6 bước (tài liệu operator, mục *Primary switchover*):
1. Khoá primary cũ bằng `FLUSH TABLES WITH READ LOCK`.
2. Bật `read_only` trên primary cũ.
3. Chờ mọi replica chép kịp (tối đa `syncTimeout` 10 s, hết thì thử lại).
4. Nâng replica đã chọn lên primary.
5. Nối các replica vào primary mới.
6. Biến primary cũ thành replica.

Vì dừng ghi **trước** rồi mới đổi, switchover không thể mất dữ liệu.

Mong đợi: `db` vài dòng `ERR` trong vài giây (bị khoá hoặc `read-only`), rồi `ok ... host=mariadb-2`. `web` có thể
`db=FAIL` 1-2 lần, `live=200` suốt, **OpenEMR không restart** (PHP mở kết nối mới cho mỗi request, nên tự đi theo
`mariadb-primary`). Rồi chạy K1, K2, K3 (cột `RESTARTS` của OpenEMR vẫn như cũ).

**Nếu `STATUS` lặp `timeout waiting for replica to be synced`** quá 1 phút: huỷ bằng cách đặt `podIndex` về **primary
hiện tại** (số trong cột `PRIMARY`), rồi sửa replica bằng K3:
```bash
kubectl patch mariadb mariadb -n mariadb --type=merge \
  -p '{"spec":{"replication":{"primary":{"podIndex":0}}}}'     # 0 = primary hiện tại, đổi cho đúng
```

> **Helm và thực tế lệch nhau.** `database/cluster-values.yaml` ghi `podIndex: 0`. Lần `helm upgrade mariadb` sau,
> Helm đặt lại `0` → **switchover ngoài ý muốn**. Bước dọn dẹp đưa primary về `0` cho khớp file.

### Bài 3. Failover: primary chết bất ngờ

```bash
kubectl get mariadb -n mariadb                            # cột PRIMARY, ví dụ mariadb-2
kubectl -n mariadb delete pod mariadb-2; date             # đổi thành pod PRIMARY
kubectl get mariadb -n mariadb -w                         # chờ PRIMARY đổi, STATUS Running rồi Ctrl+C
```
Lần này không ai báo trước. Operator thấy primary không còn Ready, `autoFailover: true` (1c) → chọn replica mới. Ứng
viên phải: đang `Ready`, chạy đủ 2 luồng IO + SQL, không còn sự kiện chưa áp dụng. Trong các ứng viên, chọn replica có
GTID cao nhất (đã nhận nhiều dữ liệu nhất).

Mong đợi (đo 21/12 với cấu hình hiện tại):

| Khoảng | Watcher `db` | Vì sao |
|---|---|---|
| ~30 s đầu | `ERR 2002 Can't connect` | Pod primary đang tắt / được tạo lại |
| ~50 s tiếp | `ERR 1290 ... --read-only option` | StatefulSet tạo lại pod **cùng tên**, Service (chọn theo tên pod) vẫn trỏ vào nó vì failover chưa xong. Nhờ `semiSyncBootAsReplica: true` pod này lên ở `read_only` → **từ chối** ghi thay vì nhận `ok` giả |
| sau ~80 s | `ok ... host=<pod mới>` | Failover xong, Service chuyển sang primary mới |

- Pod vừa xoá quay lại (cùng tên, cùng PVC, cùng node) làm **replica** của primary mới.
- **Semi-sync** là lý do không mất dữ liệu: mỗi dòng `ok` nghĩa là ít nhất 1 replica đã nhận dòng đó **trước khi**
  client được trả lời (`AfterSync`). Failover chọn replica GTID cao nhất → dòng `ok` cuối cùng phải còn.
- Gián đoạn ghi ~1 phút là chi phí của failover, khác với mất dữ liệu.

Kiểm tra: K1, K2 (**số dòng ≥ số `ok`**), K3 (**cả 2 replica** chép từ primary mới), rồi:
```bash
kubectl get mariadb mariadb -n mariadb -o jsonpath='{.spec.replication.primary.podIndex} {.status.currentPrimary}'; echo
```
`spec.podIndex` (điều mình khai báo) phải khớp `status.currentPrimary` (thực tế): sau failover operator **tự sửa**
`spec` → `helm upgrade` sau không kéo primary về chỗ cũ ngoài ý muốn (trừ khi file ghi số khác, xem bài 2).

**Theo dõi phục hồi** (khi K1 thấy `STATUS Recovering replicas`, hoặc K3 thấy lỗi `1236`). Mở 2 terminal:
```bash
watch -n 5 'kubectl -n mariadb get physicalbackups,jobs,pods,pvc'
kubectl -n mariadb-system logs -f deploy/mariadb-operator | grep -iE 'recover|physicalbackup|bootstrap'
```
- `watch -n 5 '<lệnh>'`: chạy lại lệnh mỗi 5 s, toàn màn hình. `Ctrl+C` để thoát.
- Thứ tự mong đợi: 1 `PhysicalBackup` mới tên `mariadb-pb-recovery` (`COMPLETE True`, chụp từ 1 pod khoẻ) → pod
  replica lỗi bị dựng lại, kèm 1 pod `...-pb-init-...` chép backup vào PVC (`Completed`) → `STATUS Running`.
- Giao dịch có trên replica lỗi mà primary không có bị **bỏ đi**. Ở hệ thống thật phải xem từng giao dịch đó trước.
- 15 phút không tiến triển: chụp `kubectl -n mariadb describe pod <pod kẹt>` + log operator để xem.

### Bài 4. Tắt node chạy cả OpenEMR và primary

> Chỉ làm khi K1-K3 đều đúng (3 pod khoẻ, 2 replica chép từ primary, GTID khớp).

**Cách làm (đã chốt sau nhiều lần thử):** tắt node → chờ ~2 phút xem operator có tự failover không → nếu không,
**failover tay** bằng `patch podIndex` sang replica có GTID cao nhất → bật lại node. Ở operator 26.10.2, xoá pod primary
(bài 3) thì failover tự chạy, nhưng mất **cả node** thì 2 lần thử operator đều không tự failover (xem bảng tóm tắt).
Phải failover tay **trong vài phút đầu**:
- Replica chỉ được coi là ứng viên khi còn `Ready`. Sau ~90 s mất primary (`slave_net_timeout` 60 s + readiness hỏng
  3 × 10 s), cả 2 replica thành `NotReady`. `patch` tay vẫn ép được, nhưng làm sớm thì sạch hơn.
- Lỗi replica kéo dài quá `errorDurationThreshold` (30 m) thì operator bắt đầu dựng lại replica.

**Bước 1. Đưa primary về cùng node với pod OpenEMR**, để cả hai chết cùng lúc:
```bash
kubectl -n openemr get pods -o wide                       # cột NODE của pod openemr-..., ví dụ rke2-worker
kubectl -n mariadb get pods -o wide                       # pod mariadb-N nằm trên node đó, ví dụ mariadb-0
kubectl get mariadb -n mariadb                            # nếu PRIMARY đã là pod đó: bỏ qua lệnh patch dưới
kubectl patch mariadb mariadb -n mariadb --type=merge \
  -p '{"spec":{"replication":{"primary":{"podIndex":0}}}}'     # 0 = số của pod mariadb-N vừa tìm, đổi cho đúng
kubectl get mariadb -n mariadb -w                         # chờ PRIMARY đổi, STATUS Running rồi Ctrl+C
```
Chạy K3 sau switchover: cả 2 replica chép từ primary mới.

**Bước 2. Kiểm tra operator và webhook còn ít nhất 1 pod ở node KHÁC node sắp tắt:**
```bash
kubectl -n mariadb-system get pods -o wide
```

**Bước 3. Tắt node** (giống bài 3 của Odoo/Fineract). Ghi giờ để đối chiếu với log watcher:
```bash
aws ec2 describe-instances --filters "Name=tag:Name,Values=devops-rke2-worker" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text     # đổi rke2-worker thành node ở bước 1; ra i-xxxx
aws ec2 stop-instances --force --instance-ids i-xxxxxxxxxxxxxxxxx; date     # dán ID vừa in
```
Theo dõi ở terminal 3:
```bash
watch -n 5 'kubectl get nodes; kubectl get mariadb -n mariadb; kubectl -n mariadb get pods -o wide; kubectl -n openemr get pods -o wide'
```
- ~40-50 s: node `NotReady` (kube-controller-manager không còn nghe kubelet báo) → pod trên đó thành không Ready.
- Nếu operator tự failover: cột `PRIMARY` đổi, watcher `db` in `ok` với `host` mới → bỏ qua bước 4.

**Bước 4. Failover tay** (nếu ~2 phút sau khi tắt mà `PRIMARY` chưa đổi). Hỏi GTID của 2 replica còn sống (bỏ pod trên
node đã tắt, lệnh của nó sẽ lỗi):
```bash
for p in mariadb-1 mariadb-2; do                          # 2 pod KHÔNG nằm trên node đã tắt, đổi cho đúng
  kubectl -n mariadb exec $p -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -e "SELECT @@hostname, @@gtid_current_pos"'
done
```
GTID dạng `0-10-8588` = `domain-server_id-số thứ tự`; so **số cuối**, chọn pod lớn hơn (bằng nhau thì chọn pod nào cũng
được). Semi-sync đảm bảo ít nhất 1 trong 2 có đủ mọi dòng đã `ok`.
```bash
kubectl patch mariadb mariadb -n mariadb --type=merge \
  -p '{"spec":{"replication":{"primary":{"podIndex":1}}}}'; date     # 1 = pod có GTID cao nhất, đổi cho đúng
kubectl get mariadb -n mariadb -w                         # chờ PRIMARY đổi rồi Ctrl+C
```
Kiểm tra failover đã **thật sự phục vụ ghi**:
```bash
kubectl -n mariadb get svc mariadb-primary -o jsonpath='{.spec.selector.statefulset\.kubernetes\.io/pod-name}'; echo
kubectl -n mariadb get endpoints mariadb-primary
kubectl -n openemr logs watcher -c db --tail=5
```
Đúng: selector = pod mới, `ENDPOINTS` có 1 IP, watcher in `ok host=<pod mới>`. Nếu selector vẫn là pod trên node chết
(`ENDPOINTS <none>`) quá 2 phút: chụp `kubectl get mariadb mariadb -n mariadb -o yaml | grep -A30 conditions:` để xem
operator đang kẹt ở bước nào; bước 5 (bật node) sẽ gỡ kẹt.

Diễn biến phía OpenEMR (không phụ thuộc failover):

| Khoảng | OpenEMR |
|---|---|
| 0 s | `web`: `000` (request tới pod trên node chết không có trả lời) |
| +300 s | Hết toleration mặc định (300 s) → pod bị đuổi, pod mới lên worker còn lại; Longhorn chuyển volume `sites` sang (bản sao trên 2 node kia vẫn còn) |
| +1-2 phút | Script nhanh (đã cài) → `200 ok`, **nếu DB đã có primary**; chưa có thì pod `0/1` và restart (liveness) tới khi có |

Với app 1 pod, **thời gian chờ phát hiện** (300 s) chiếm phần lớn, giống Odoo/Fineract.

**Vì sao pod MariaDB trên node chết không chuyển sang node khác?** Hết 300 s, pod bị đuổi (`TaintManagerEviction`) và
StatefulSet tạo pod mới cùng tên, nhưng pod mới **`Pending`** (hoặc kẹt `Init` với `FailedAttachVolume`): anti-affinity
cấm đặt cạnh 2 pod MariaDB kia, còn PVC `longhorn-db` của nó (1 bản sao) nằm trên chính node đã chết. StatefulSet cam
kết mỗi tên chỉ có **tối đa 1 pod** chạy, vì K8s không biết pod cũ đã thật sự dừng hay chỉ đứt mạng (có thể vẫn đang
ghi vào đĩa). Pod chỉ chạy lại khi node quay về → cluster chạy 2/3 trong lúc đó.

**Bước 5. Bật lại node:**
```bash
aws ec2 start-instances --instance-ids i-xxxxxxxxxxxxxxxxx     # ID ở bước 3
watch -n 5 'kubectl get nodes; kubectl get mariadb -n mariadb; kubectl -n mariadb get pods -o wide'
```
Chờ node `Ready`, 3 pod MariaDB `2/2`, `STATUS Running` (có thể qua `Recovering replicas` vài phút nếu operator dựng
lại pod vừa về, xem *Theo dõi phục hồi* ở bài 3). Rồi chạy K1, K2, K3: pod vừa về phải là **replica** chép từ primary
mới. Pod OpenEMR mới vẫn ở node kia (K8s không tự dời pod về).

### Dọn dẹp

```bash
kubectl delete -f tests/watcher.yaml --force --grace-period=0
kubectl get mariadb -n mariadb                            # cột PRIMARY
kubectl -n mariadb exec mariadb-0 -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "DROP TABLE openemr.ha_probe"'   # đổi thành pod PRIMARY
kubectl patch mariadb mariadb -n mariadb --type=merge \
  -p '{"spec":{"replication":{"primary":{"podIndex":0}}}}'     # đưa primary về mariadb-0 cho khớp cluster-values.yaml
kubectl get mariadb -n mariadb -w                         # chờ PRIMARY mariadb-0, Running rồi Ctrl+C
```
Chạy K3 lần cuối: 2 replica chép từ `mariadb-0`.

### Kết quả

| Bài | Gián đoạn web (watcher `web`) | Gián đoạn ghi DB (watcher `db`) | Số dòng / dòng `ok` | OpenEMR restart | Repo trước |
|---|---|---|---|---|---|
| 1. Xoá pod OpenEMR | **~1 phút** `000`. Tab đang mở bị HTTP 400 trắng (session mất), vào lại URL gốc | 0 (không đụng DB) | đủ | Pod mới, chuyển sang worker khác | Odoo 34 s, Fineract 2 phút 30 s |
| 2. Switchover | 0 (`web` luôn `200 ok`) | **~2 s** | đủ | Không | pg promote: Odoo ~7 s, Fineract ~2 s |
| 3. Failover (xoá pod primary) | Không gián đoạn | **~80 s**: 33 s `Can't connect`, rồi `ERR 1290 --read-only` tới khi failover xong | **254 / 253: không mất** | Không | (chưa làm với pg) |
| 4. Tắt node (OpenEMR + primary) | **~33 phút** (02:36:20 → 03:09:54): pod OpenEMR mới lên worker-2 sau 300 s nhưng `0/1`, restart 5 lần vì DB chưa có primary | **~33 phút** (02:36:22 → 03:09:44): operator **không tự failover**; failover tay `podIndex 1` thành công ở tầng DB nhưng Service chỉ chuyển sau khi bật lại node (recovery 5m đã chen vào, nay nâng lên 30m) | **231 / 231: không mất** | Pod mới ở worker-2 | Odoo 7 phút 7 s, Fineract 8 phút 31 s |

Bài 4 ghi thêm: operator có tự failover không; giờ tắt node, giờ node `NotReady`, giờ `patch` (nếu failover tay), giờ
watcher `db` in `ok` trở lại.

### Commit

```bash
cd ~/hospital-platform
git add tests/watcher.yaml README.md docs/01-deploy.md database/cluster-values.yaml database/operator-values.yaml
git commit -m "Add HA tests and replica recovery"
git push
```
Sau khi điền kết quả bài 4: `git commit -am "Record HA test results"` rồi `git push`.
