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
