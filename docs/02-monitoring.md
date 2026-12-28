# Phase 2: Monitoring với Prometheus + Grafana

Mục tiêu: khi có sự cố như bài 4 ở [1e](01-deploy.md#1e-test-ha-openemr-và-mariadb-sống-sót-qua-sự-cố-thế-nào)
(tắt 1 node), ta **nhìn thấy trên Grafana** và **nhận cảnh báo trên Slack**: node chết, primary MariaDB chết, replica
trễ, OpenEMR down. Không phải ngồi đọc log watcher nữa.

## Kiến trúc

```mermaid
flowchart LR
  subgraph cluster[RKE2 cluster]
    subgraph mon[namespace monitoring]
      OP[Prometheus Operator]
      P[(Prometheus<br/>PVC 5Gi)]
      AM[Alertmanager]
      G[Grafana]
      KSM[kube-state-metrics]
    end
    NE[node-exporter<br/>1 pod / node]
    CP[control plane RKE2<br/>etcd, scheduler,<br/>controller-manager, kube-proxy]
    APP[MariaDB exporter, CNPG,<br/>Longhorn, OpenEMR readyz]
  end
  OP -- đọc CRD, sinh cấu hình --> P
  P -- kéo /metrics --> NE & KSM & CP & APP
  P -- alert --> AM -- webhook --> S[Slack #hospital-alerts]
  G -- PromQL --> P
```

- **Prometheus kéo (pull)** số liệu: cứ mỗi 30 s gọi `GET /metrics` của từng đích (target), lưu thành chuỗi thời gian.
- **Operator** đọc các object kiểu `ServiceMonitor`, `PodMonitor`, `PrometheusRule` rồi tự sinh cấu hình cho
  Prometheus; ta không sửa file cấu hình Prometheus bằng tay. Giống cách mariadb-operator biến object `MariaDB` thành pod.
- Cài cả bộ bằng 1 Helm chart: **kube-prometheus-stack**.

## Lộ trình

| Bước | Nội dung |
|---|---|
| 2a | Chuẩn bị cluster: mở metrics của control plane RKE2 |
| 2b | Đọc chart, viết `monitoring/kps-values.yaml`, cài kube-prometheus-stack |
| 2c | Khám phá: trang Targets, PromQL cơ bản, dashboard có sẵn |
| 2d | Giám sát app: MariaDB, CNPG, Longhorn, OpenEMR (blackbox `Probe`) |
| 2e | Cảnh báo: `PrometheusRule` + Alertmanager gửi Slack |
| **2f** | Dashboard as code + chạy lại bài 4 của 1e, xem đồ thị và cảnh báo |

## Phiên bản

| Thành phần | Phiên bản |
|---|---|
| Chart `kube-prometheus-stack` | 96.9.1 |
| Prometheus Operator | v0.96.0 (appVersion của chart) |
| RKE2 | v1.36.6+rke2r1 |
| Prometheus | v3.17.0 |
| Alertmanager | v0.35.1 |
| Grafana | 13.4.0 (subchart `grafana` 15.5.0) |
| kube-state-metrics | v2.21.0 (subchart 9.2.0) |
| node-exporter | v1.13.1 (subchart `prometheus-node-exporter` 6.0.1) |
| Chart `prometheus-blackbox-exporter` | 12.2.0 (blackbox exporter v0.30.0), bước 2d |
| mysqld-exporter | v0.15.1 (do mariadb-operator 26.10.2 chạy), bước 2d |

---

## 2a. Mở metrics của control plane RKE2

### Vấn đề

Ngoài node và pod, ta muốn theo dõi cả **bộ não** của cluster: etcd (CSDL của K8s), kube-scheduler (xếp pod lên
node), kube-controller-manager (các vòng điều khiển: Deployment, node chết → đuổi pod...), kube-proxy (định tuyến
Service trên từng node). Mỗi thành phần đều có sẵn endpoint `/metrics`, nhưng **RKE2 cho chúng nghe ở `127.0.0.1`**:
chỉ chính node đó gọi được. Prometheus chạy trong 1 pod trên worker → gọi sang thì bị từ chối → các target này sẽ
`DOWN` ngay sau khi cài chart (lỗi rất hay gặp với RKE2/k3s/kubeadm).

Kiểm tra hiện trạng (chỉ đọc):
```bash
kubectl -n kube-system get pod kube-scheduler-rke2-master -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep bind-address
kubectl -n kube-system get pod kube-controller-manager-rke2-master -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep bind-address
```
Cả 2 in `--bind-address=127.0.0.1`.

| Thành phần | Chạy ở | Cổng metrics | Giao thức | Mặc định RKE2 | Sau 2a |
|---|---|---|---|---|---|
| etcd | master | 2381 | HTTP | `127.0.0.1` | `0.0.0.0` |
| kube-controller-manager | master | 10257 | HTTPS + cần token | `127.0.0.1` | `0.0.0.0` |
| kube-scheduler | master | 10259 | HTTPS + cần token | `127.0.0.1` | `0.0.0.0` |
| kube-proxy | **cả 3 node** | 10249 | HTTP | `127.0.0.1` | `0.0.0.0` |
| kubelet (+ cAdvisor) | cả 3 node | 10250 | HTTPS | đã mở | không đổi |
| kube-apiserver | master | 6443 | HTTPS | đã mở | không đổi |

- `0.0.0.0` = nghe trên mọi địa chỉ của node. **Có an toàn không?** Security group `devops-rke2-sg` (Terraform tuần 2)
  chỉ cho các node trong cùng nhóm gọi nhau mọi cổng; từ ngoài chỉ vào được SSH và 6443 từ bastion. Nên các cổng
  này chỉ lộ **bên trong cluster**. controller-manager và scheduler còn đòi token có quyền đọc `/metrics` (chart sẽ
  cấp cho Prometheus qua RBAC).

### Cách sửa: file cấu hình bổ sung (drop-in)

RKE2 đọc `/etc/rancher/rke2/config.yaml`, rồi **gộp thêm mọi file `.yaml` trong `/etc/rancher/rke2/config.yaml.d/`**
(theo thứ tự tên file). Ta thêm 1 file riêng thay vì sửa file chính:
- Không phải mở file chính (file đó chứa **token join cluster**, không nên in ra hay sửa tay).
- Gỡ ra dễ: xoá file drop-in rồi restart.
- File drop-in nằm trong repo này → biết chính xác node đang chạy cấu hình gì.

Hai file trong [`monitoring/rke2/`](../monitoring/rke2/):

[`server-metrics.yaml`](../monitoring/rke2/server-metrics.yaml) cho master:
```yaml
etcd-expose-metrics: true              # default false
kube-controller-manager-arg+:
  - bind-address=0.0.0.0               # RKE2 default 127.0.0.1
kube-scheduler-arg+:
  - bind-address=0.0.0.0               # RKE2 default 127.0.0.1
kube-proxy-arg+:
  - metrics-bind-address=0.0.0.0:10249 # default 127.0.0.1:10249
```
[`agent-metrics.yaml`](../monitoring/rke2/agent-metrics.yaml) cho 2 worker: chỉ dòng `kube-proxy-arg+` (worker
không chạy control plane).

- `etcd-expose-metrics`: tuỳ chọn riêng của RKE2, cho etcd nghe metrics trên mọi địa chỉ (cổng 2381).
- `kube-controller-manager-arg`, `kube-scheduler-arg`, `kube-proxy-arg`: danh sách tham số RKE2 truyền thẳng vào
  từng thành phần K8s (`bind-address=...` thành `--bind-address=...`).
- **Dấu `+` sau tên khoá**: **nối thêm** vào danh sách nếu file chính đã khai báo khoá đó, thay vì ghi đè. Không có
  `+` thì giá trị ở file sau thay hẳn giá trị ở file trước, có thể làm mất tham số cũ.
- Tách 2 file vì server và agent nhận các tuỳ chọn khác nhau; đưa tuỳ chọn chỉ dành cho server vào agent là thừa
  và dễ gây nhầm.

### Restart RKE2 có làm chết app không?

- `systemctl restart rke2-server` (master): **control plane khởi động lại**, API server mất khoảng 1 phút
  (`kubectl` báo lỗi kết nối, rồi tự hết). Vì etcd chỉ có 1 member nên trong lúc đó **không đổi được gì** trên cluster.
- **Các pod đang chạy không bị restart**: service systemd của RKE2 đặt `KillMode=process`, chỉ tiến trình `rke2` bị
  dừng, còn containerd và container vẫn chạy. MariaDB, OpenEMR vẫn phục vụ bình thường.
- `systemctl restart rke2-agent` (worker): kubelet + kube-proxy khởi động lại vài giây, pod không bị ảnh hưởng.
- Làm **từng node một**, node trước `Ready` rồi mới sang node sau.

### Thực hiện

**0. Ghi lại trạng thái trước khi sửa** (để so sánh: số `RESTARTS` không được tăng):
```bash
cd ~/hospital-platform
kubectl get nodes
kubectl get pods -n mariadb -o wide
kubectl get pods -n openemr -o wide
kubectl get mariadb -n mariadb
```
Nếu có pod chưa khoẻ, sửa trước rồi mới làm 2a.

**1. Master.** Lấy IP nội bộ, chép file drop-in, restart:
```bash
kubectl get nodes -o wide                       # cột INTERNAL-IP: rke2-master = 172.31.0.20
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 \
  'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml.d/50-metrics.yaml' < monitoring/rke2/server-metrics.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo ls -l /etc/rancher/rke2/config.yaml.d/'
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo systemctl restart rke2-server'; date
```
- `ssh ... '<lệnh>' < file`: chạy lệnh trên node, nội dung file local được đưa vào **stdin** của lệnh đó. Không cần
  `scp` file lên trước.
- `install -D -m 600 /dev/stdin <đích>`: chép từ stdin ra file đích; `-D` tạo thư mục cha nếu chưa có (lần đầu chưa có
  `config.yaml.d/`); `-m 600` chỉ root đọc/ghi được (giống quyền của file `config.yaml` chính).
- `50-metrics.yaml`: số ở đầu để định thứ tự gộp; sau này thêm file khác có thể đặt `60-...`.
- Lệnh restart mất khoảng 30 s - 1 phút mới trả về; đợi nó xong.

Chờ master quay lại:
```bash
kubectl get nodes -w                            # lỗi kết nối 1 lúc là bình thường; chờ rke2-master Ready rồi Ctrl+C
kubectl -n kube-system get pods -o wide | grep -E 'etcd|scheduler|controller-manager|kube-proxy'
```
Các pod `etcd-`, `kube-scheduler-`, `kube-controller-manager-`, `kube-proxy-rke2-master` có cột `AGE` mới (vài phút),
`Running`. Kiểm tra tham số mới đã vào:
```bash
kubectl -n kube-system get pod kube-scheduler-rke2-master -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep bind-address
kubectl -n kube-system get pod kube-controller-manager-rke2-master -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep bind-address
kubectl -n kube-system get pod kube-proxy-rke2-master -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep metrics-bind
```
Đúng: `--bind-address=0.0.0.0` (2 dòng) và `--metrics-bind-address=0.0.0.0:10249`.

**2. Worker `rke2-worker`** (172.31.8.210):
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 \
  'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml.d/50-metrics.yaml' < monitoring/rke2/agent-metrics.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 'sudo systemctl restart rke2-agent'; date
kubectl get nodes                               # rke2-worker Ready
kubectl -n kube-system get pod kube-proxy-rke2-worker -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep metrics-bind
```

**3. Worker `rke2-worker-2`** (172.31.30.115):
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.30.115 \
  'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml.d/50-metrics.yaml' < monitoring/rke2/agent-metrics.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.30.115 'sudo systemctl restart rke2-agent'; date
kubectl get nodes                               # rke2-worker-2 Ready
kubectl -n kube-system get pod kube-proxy-rke2-worker-2 -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' | grep metrics-bind
```

> Nếu thấy `kube-proxy-rke2-worker...` chưa có tham số mới: pod kube-proxy là static pod, kubelet tạo lại theo file
> manifest RKE2 vừa sinh, đôi khi chậm vài chục giây. Chạy lại lệnh sau 30 s.

### Kiểm tra từ trong cluster

Gọi thử các cổng từ 1 pod tạm (giống vị trí của Prometheus sau này):
```bash
kubectl run metrics-check --rm -i --restart=Never --image=curlimages/curl:8.24.0 -- sh -c '
  echo "etcd               $(curl -s  -o /dev/null -w %{http_code} http://172.31.0.20:2381/metrics)"
  echo "controller-manager $(curl -sk -o /dev/null -w %{http_code} https://172.31.0.20:10257/metrics)"
  echo "scheduler          $(curl -sk -o /dev/null -w %{http_code} https://172.31.0.20:10259/metrics)"
  for ip in 172.31.0.20 172.31.8.210 172.31.30.115; do
    echo "kube-proxy $ip $(curl -s -o /dev/null -w %{http_code} http://$ip:10249/metrics)"
  done'
```
- `kubectl run ... --rm -i --restart=Never`: tạo 1 pod chạy đúng 1 lệnh, in kết quả rồi **tự xoá**.
- `curl -o /dev/null -w %{http_code}`: bỏ phần nội dung, chỉ in mã HTTP. `-k`: bỏ qua kiểm tra chứng chỉ (chứng chỉ
  tự ký của RKE2).

| Dòng | Mong đợi | Ý nghĩa |
|---|---|---|
| etcd | `200` | Đọc được metrics |
| controller-manager, scheduler | `401` hoặc `403` | **Đã nghe** và đòi xác thực (pod tạm không có token). Prometheus sẽ có token |
| kube-proxy (3 dòng) | `200` | Đọc được metrics |
| bất kỳ dòng nào `000` | | Không kết nối được: chưa restart, sai IP, hoặc tham số chưa vào (xem lại bước trên) |

Có thể chạy lệnh này **trước** khi làm bước 1 để thấy toàn `000`, rồi chạy lại sau để so sánh.

**4. Xác nhận app không bị ảnh hưởng:** chạy lại các lệnh ở bước 0; cột `RESTARTS` của pod MariaDB/OpenEMR không đổi,
`kubectl get mariadb -n mariadb` vẫn `Running`.

### Gỡ (nếu cần)

```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo rm /etc/rancher/rke2/config.yaml.d/50-metrics.yaml && sudo systemctl restart rke2-server'
# worker: như trên với IP worker và rke2-agent
```

### Chuẩn bị cho 2b

Đã đọc template của chart 96.9.1 (`helm pull` rồi xem `templates/exporters/`) để biết chart có khớp RKE2 không:

| Thành phần | Chart mặc định | Khớp RKE2? | Việc ở 2b |
|---|---|---|---|
| etcd | cổng `2381`, Service chọn pod nhãn `component: etcd` | Khớp | Không |
| controller-manager | `port: null` → chart tự dùng `10257` HTTPS | Khớp | Không |
| scheduler | `port: null` → chart tự dùng `10259` HTTPS | Khớp | Không |
| kube-proxy | cổng `10249`, Service chọn pod nhãn **`k8s-app: kube-proxy`** | **Không**: pod của RKE2 mang nhãn `component=kube-proxy` | Đặt `kubeProxy.service.selector: {component: kube-proxy}` |

Nghĩa là sau 2a, phía chart chỉ còn 1 chỗ cần sửa; phần việc chính là ở node (bước này).

### Commit

```bash
cd ~/hospital-platform
git add monitoring/rke2/ docs/02-monitoring.md README.md
git commit -m "Expose RKE2 control plane metrics"
git push
```

---

## 2b. Đọc chart và cài kube-prometheus-stack

Mục tiêu: cài cả bộ Prometheus + Alertmanager + Grafana bằng **1 lệnh helm**, với file values tự viết
[`monitoring/kps-values.yaml`](../monitoring/kps-values.yaml). Hiểu chart tạo ra những gì trước khi cài.

### Chart này gồm những gì?

kube-prometheus-stack là chart "ô dù": tự nó chứa operator + các object cấu hình, và kéo theo 4 chart con
(subchart, nằm trong thư mục `charts/` của chart):

| Thành phần | Do ai tạo | Loại | Việc |
|---|---|---|---|
| **CRD** (`Prometheus`, `ServiceMonitor`, `PrometheusRule`...) | subchart `crds` | CRD | Thêm loại object mới vào K8s |
| **Prometheus Operator** (`kps-operator`) | chart chính | Deployment | Đọc các CRD trên, sinh StatefulSet + file cấu hình cho Prometheus/Alertmanager |
| **Prometheus** (`prometheus-kps-prometheus-0`) | operator (từ object `Prometheus`) | StatefulSet | Kéo metrics, lưu chuỗi thời gian, tính rule |
| **Alertmanager** (`alertmanager-kps-alertmanager-0`) | operator (từ object `Alertmanager`) | StatefulSet | Nhận alert từ Prometheus, gom nhóm, gửi đi (Slack ở 2e) |
| **Grafana** (`kps-grafana`) | subchart `grafana` | Deployment | Vẽ dashboard, hỏi Prometheus bằng PromQL |
| **kube-state-metrics** | subchart `kube-state-metrics` | Deployment | Đọc API K8s, xuất metrics về **object**: pod Ready chưa, replica bao nhiêu, PVC... |
| **node-exporter** | subchart `prometheus-node-exporter` | DaemonSet | Xuất metrics về **máy**: CPU, RAM, đĩa, mạng của từng node |
| 13 `ServiceMonitor` | chart chính | CR | Bảo Prometheus kéo từ đâu: kubelet, apiserver, etcd, scheduler, kube-proxy, CoreDNS... |
| 35 `PrometheusRule` (~150 rule) | chart chính | CR | Rule cảnh báo + recording rule có sẵn |
| ~30 `ConfigMap` dashboard | chart chính | ConfigMap | Dashboard Grafana có sẵn (sidecar tự nạp) |

So với **metrics-server** (đã có sẵn trong RKE2, dùng cho `kubectl top`): metrics-server chỉ giữ số liệu **hiện tại**
trong RAM, không lưu lịch sử, không cảnh báo. Prometheus lưu lịch sử trên đĩa và tính cảnh báo.

### Đọc chart trước khi cài

Chart nằm ở registry OCI (giống image Docker), không cần `helm repo add`:
```bash
helm show chart oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1
helm show values oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 > /tmp/kps-default-values.yaml
wc -l /tmp/kps-default-values.yaml          # ~6500 dòng
grep -nE '^[a-zA-Z]' /tmp/kps-default-values.yaml   # các khoá cấp 1 = các khối lớn
```
- `helm show chart`: in `Chart.yaml` (version, appVersion, danh sách subchart).
- `helm show values`: in **toàn bộ giá trị mặc định**. Ta chỉ ghi vào file của mình những khoá muốn đổi; Helm gộp
  (merge) file của ta đè lên mặc định.
- `grep -nE '^[a-zA-Z]'`: dòng bắt đầu bằng chữ (không thụt lề) = khoá cấp 1: `alertmanager`, `grafana`,
  `prometheusOperator`, `prometheus`, `kubeEtcd`, `kubeProxy`...

Muốn xem template (chart sinh ra object gì từ values), tải hẳn chart về, **để ngoài repo**:
```bash
mkdir -p ~/charts && cd ~/charts
helm pull oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 --untar
ls kube-prometheus-stack/                   # Chart.yaml values.yaml charts/ templates/
ls kube-prometheus-stack/charts/            # crds grafana kube-state-metrics prometheus-node-exporter ...
ls kube-prometheus-stack/templates/         # alertmanager/ exporters/ grafana/ prometheus/ prometheus-operator/
cd ~/hospital-platform
```
Mẹo đọc chart lớn: tìm khoá trong `values.yaml`, rồi `grep -rn '<tên khoá>' templates/` để xem nó được dùng thế nào.
Ví dụ ở 2a ta đã tìm ra lỗi nhãn kube-proxy bằng cách đọc `templates/exporters/kube-proxy/service.yaml`.

Value của subchart nằm dưới **tên subchart**: `grafana.xxx`, `kube-state-metrics.xxx`,
`prometheus-node-exporter.xxx` (xem mặc định trong `charts/<tên>/values.yaml`).

### Các quyết định trong file values

**1. Tên ngắn: `fullnameOverride: kps`.** Mặc định tên = `<release>-<chart>` → `kps-kube-prometheus-stack-prometheus`.
Đặt `kps` thì gọn: `kps-prometheus`, `kps-alertmanager`, `kps-operator`, `kps-grafana`.

**2. Selector: bẫy hay gặp nhất.** Object `Prometheus` có trường `serviceMonitorSelector` quyết định nó **nhận**
ServiceMonitor nào. Chart mặc định (`serviceMonitorSelectorNilUsesHelmValues: true`) chỉ nhận ServiceMonitor có nhãn
`release: kps`. Tự viết ServiceMonitor mà quên nhãn → Prometheus lờ đi, không báo lỗi gì. Ta đặt `false` (cho cả
PodMonitor, Probe, ScrapeConfig, PrometheusRule) → selector thành `{}` = nhận **tất cả**, ở mọi namespace (các
`...NamespaceSelector: {}`). Cluster lab chỉ có 1 Prometheus nên không lo nhận nhầm.

**3. Chỗ chạy và tài nguyên: monitoring lên master.** Ở 1e ta chỉ tắt **worker** (master chết = mất cả cluster vì
chỉ có 1 etcd). Vậy đặt Prometheus, Alertmanager, kube-state-metrics, Grafana lên **master** thì chúng **sống qua mọi
bài test**, thấy và báo được sự cố trên worker. Nếu để ở worker, tắt đúng node đó là mất luôn monitoring.
- Chọn master bằng `nodeSelector: node-role.kubernetes.io/control-plane: "true"` (nhãn RKE2 gắn sẵn:
  `kubectl get nodes -L node-role.kubernetes.io/control-plane`).
- Điều kiện: master phải có chỗ. CPU: Phần A giải phóng ~790m. Đĩa: Phần B mở rộng đĩa master cho PVC Prometheus.
- Operator không cần lúc sự cố (chỉ dùng khi đổi cấu hình) → để chạy ở node nào cũng được.
- node-exporter là DaemonSet, có mặt trên **cả 3 node** → request rất nhỏ.

| Pod | Node | Request CPU / RAM | Limit CPU / RAM |
|---|---|---|---|
| Prometheus | master | 100m / 512Mi | 1 / 1536Mi |
| + config-reloader (sidecar do operator thêm) | master | operator tự đặt (nhỏ) | |
| Alertmanager (+ config-reloader) | master | 10m / 64Mi | 100m / 256Mi |
| Grafana | master | 50m / 192Mi | 500m / 512Mi |
| + 2 sidecar (nạp dashboard, datasource) | master | 10m / 64Mi mỗi cái | 100m / 128Mi |
| kube-state-metrics | master | 10m / 64Mi | 100m / 256Mi |
| Operator | bất kỳ | 20m / 64Mi | 200m / 256Mi |
| node-exporter | **mỗi node** | 10m / 32Mi | 200m / 64Mi |
| **Thêm vào master** | | **~220m / ~1.1Gi** | |

- CPU master: ~1175m (sau Phần A) + ~220m ≈ **1395m (70%)**.
- RAM là chỗ phải để ý: master đang **dùng thật** ~4.9 / 7.6 GiB (apiserver ~1.1GiB, các member DB). Prometheus
  thường dùng 300-600Mi → master lên ~75-80%. Vì vậy limit RAM của Prometheus đặt **1536Mi** (không phải 2Gi): lỡ
  Prometheus phình to thì nó bị OOMKilled, chứ không kéo cả master (và control plane) vào thiếu RAM.

**4. Lưu trữ Prometheus.** Mặc định `storageSpec: {}` = `emptyDir`: pod restart là **mất hết** số liệu. Ta dùng PVC
5Gi `longhorn-db`, `retention: 7d` (mặc định 10d), `retentionSize: 4GiB` (xoá dữ liệu cũ khi chạm 4GiB, chừa chỗ
cho WAL, để đĩa không bao giờ đầy).
- `longhorn-db` = 1 bản sao, Longhorn cố giữ bản sao **cùng node với pod** (`dataLocality: best-effort`) → nằm trên
  đĩa master, ghi nhanh, không tốn đĩa worker.
- Đổi lại: master chết thì mất monitoring, nhưng lúc đó cả cluster cũng chết. Production làm khác: 2 Prometheus +
  Thanos/remote write ra ngoài cluster.
- Alertmanager để `emptyDir` (mặc định): chỉ mất danh sách silence khi restart, chấp nhận được.

**5. Grafana.** Mật khẩu admin lấy từ Secret `grafana-admin` ta tự tạo (`admin.existingSecret`), không để chart tự
sinh. Không bật PVC: dashboard sẽ khai báo bằng ConfigMap (2f) nên Grafana có mất pod cũng không mất gì.
`defaultDashboardsTimezone: browser` để đồ thị hiện giờ Việt Nam thay vì UTC.

**6. Control plane (đã chuẩn bị ở 2a).** Chart tạo Service riêng trong `kube-system` (`kps-kube-etcd`,
`kps-kube-scheduler`...) trỏ vào static pod. Chỉ đổi `kubeProxy.service.selector: {component: kube-proxy}`. Cổng
HTTPS của scheduler/controller-manager: Prometheus gửi token ServiceAccount của nó; ClusterRole chart tạo cho
Prometheus đã có quyền `nonResourceURLs: /metrics`.

**7. CRD và `helm upgrade`.** Helm chỉ cài CRD lúc `helm install`; `helm upgrade` **không** cập nhật CRD (để tránh xoá
nhầm dữ liệu). Sau này nâng chart lên bản mới phải tự `kubectl apply --server-side` CRD trước (ghi chú trong release
note của chart). `crds.upgradeJob.enabled` (đang thử nghiệm) để `false`.

**8. Webhook của operator.** Operator có admission webhook kiểm tra `PrometheusRule` khi tạo. Chart đặt
`failurePolicy: Ignore` (vì `patch.enabled: true`): webhook chết thì API server **vẫn nhận** object, chỉ bỏ qua bước
kiểm tra. Khác mariadb-operator (`Fail`) đã chặn failover ở bài 4 của 1e.

### Phần A: giảm CPU request của control plane RKE2

**Vấn đề.** Master đặt chỗ 1965m/2000m CPU (98%) nhưng thực tế chỉ dùng ~315m (15%). Phần lớn chỗ đặt là của các
static pod control plane, RKE2 tự đặt request mặc định khá rộng tay:

| Pod | Chạy ở | Request mặc định RKE2 | Dùng thật (`kubectl top`, 22/12) | Đặt lại |
|---|---|---|---|---|
| kube-apiserver | master | 250m | ~111m | **150m** |
| etcd | master | 200m | ~26m | **50m** |
| kube-controller-manager | master | 200m | ~10m | **50m** |
| kube-scheduler | master | 100m | ~3m | **20m** |
| cloud-controller-manager | master | 100m | ~2m | **20m** |
| kube-proxy | **cả 3 node** | 250m | ~1m | **20m** |

Kết quả: master 1965m → **~1175m** (trống ~825m), mỗi worker cũng trống thêm 230m (kube-proxy).

**Có an toàn không?**
- Các pod này **không có limit** (`kubectl -n kube-system get pod kube-apiserver-rke2-master -o
  jsonpath='{.spec.containers[0].resources}'` chỉ có `requests`). Request chỉ là **chỗ đặt trước** cho scheduler và
  "trọng số" khi CPU bị tranh chấp; lúc cần, apiserver vẫn dùng được CPU rảnh vượt 150m.
- Giữ dư 2-5 lần mức đo, riêng apiserver giữ sát hơn vì nó bận nhất (sau khi cài Prometheus sẽ bận thêm một chút).
- Rủi ro duy nhất: khi master **thật sự** hết CPU (100%), control plane được chia ít hơn trước. Với mức dùng 15% hiện
  tại thì còn rất xa. 2c sẽ có đồ thị CPU master để theo dõi.
- RAM không đổi (giữ mặc định RKE2).
- Không đụng tới canal (250m mỗi node) và Longhorn instance-manager (240m mỗi node, = 12% CPU node): đổi 2 cái này
  làm CNI hoặc volume khởi động lại, không đáng rủi ro lúc này.

**Cách làm: giống hệt 2a**, thêm file drop-in thứ hai `60-resources.yaml` (gộp sau `50-metrics.yaml`):

[`server-resources.yaml`](../monitoring/rke2/server-resources.yaml) cho master:
```yaml
control-plane-resource-requests+:
  - kube-apiserver-cpu=150m             # RKE2 default 250m
  - etcd-cpu=50m                        # RKE2 default 200m
  - kube-controller-manager-cpu=50m     # RKE2 default 200m
  - kube-scheduler-cpu=20m              # RKE2 default 100m
  - cloud-controller-manager-cpu=20m    # RKE2 default 100m
  - kube-proxy-cpu=20m                  # RKE2 default 250m
```
[`agent-resources.yaml`](../monitoring/rke2/agent-resources.yaml) cho 2 worker: chỉ dòng `kube-proxy-cpu=20m`.

- `control-plane-resource-requests`: tuỳ chọn của RKE2 (có ở cả `rke2 server` và `rke2 agent`, xem
  `sudo rke2 server --help | grep resource`), mỗi phần tử dạng `<thành phần>-<cpu|memory>=<giá trị>`. RKE2 ghi giá
  trị này vào manifest static pod trong `/var/lib/rancher/rke2/agent/pod-manifests/`, kubelet thấy file đổi thì tạo
  lại pod.
- Có tuỳ chọn tương tự `control-plane-resource-limits`; ta **không** đặt limit (để control plane không bị bóp).

**A0. Ghi lại trước khi sửa:**
```bash
cd ~/hospital-platform
kubectl describe node rke2-master | grep -A5 'Allocated resources' | grep cpu
kubectl get pods -n mariadb; kubectl get pods -n openemr
```

**A1. Master** (giống bước 1 của 2a, restart mất ~1 phút API server):
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 \
  'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml.d/60-resources.yaml' < monitoring/rke2/server-resources.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo ls -l /etc/rancher/rke2/config.yaml.d/'   # 50-metrics.yaml + 60-resources.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo systemctl restart rke2-server'; date
kubectl get nodes -w                            # chờ rke2-master Ready rồi Ctrl+C
```
Nếu sau ~3 phút `rke2-master` vẫn không `Ready`: xem lỗi bằng
`ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo journalctl -u rke2-server --since "5 min ago" | grep -iE "level=(error|fatal)" | tail'`;
sai cú pháp thì xoá file `60-resources.yaml` rồi restart lại (pod đang chạy vẫn không bị ảnh hưởng).

Kiểm tra request mới:
```bash
for p in kube-apiserver etcd kube-controller-manager kube-scheduler cloud-controller-manager kube-proxy; do
  echo "$p $(kubectl -n kube-system get pod $p-rke2-master -o jsonpath='{.spec.containers[0].resources.requests}')"
done
```
Đúng: `kube-apiserver {"cpu":"150m","memory":"1Gi"}`, `etcd {"cpu":"50m",...}`... Tham số metrics của 2a vẫn còn
(`kubectl -n kube-system get pod kube-scheduler-rke2-master -o jsonpath='{.spec.containers[0].args}' | tr ',' '\n' |
grep bind-address` vẫn `0.0.0.0`) vì 2 file drop-in được **gộp**, không thay nhau.

**A2. Hai worker:**
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 \
  'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml.d/60-resources.yaml' < monitoring/rke2/agent-resources.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 'sudo systemctl restart rke2-agent'; date
kubectl get nodes                               # rke2-worker Ready

ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.30.115 \
  'sudo install -D -m 600 /dev/stdin /etc/rancher/rke2/config.yaml.d/60-resources.yaml' < monitoring/rke2/agent-resources.yaml
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.30.115 'sudo systemctl restart rke2-agent'; date
kubectl get nodes                               # rke2-worker-2 Ready

for n in rke2-master rke2-worker rke2-worker-2; do
  echo "$n $(kubectl -n kube-system get pod kube-proxy-$n -o jsonpath='{.spec.containers[0].resources.requests}')"
done                                            # cả 3: cpu 20m
```

**A3. So sánh:**
```bash
kubectl describe node rke2-master   | grep -A5 'Allocated resources' | grep cpu    # ~1175m (59%)
kubectl describe node rke2-worker   | grep -A5 'Allocated resources' | grep cpu    # ~660m
kubectl describe node rke2-worker-2 | grep -A5 'Allocated resources' | grep cpu    # ~1010m
kubectl get pods -n mariadb; kubectl get pods -n openemr                           # RESTARTS không đổi
```

Gỡ: xoá `/etc/rancher/rke2/config.yaml.d/60-resources.yaml` trên node rồi restart `rke2-server`/`rke2-agent`.

**Kết quả (22/12):** master 1965m → **1175m (58%)**, worker 890m → 660m, worker-2 1240m → 1010m. Tham số metrics
của 2a vẫn còn. Các pod DB/OpenEMR không restart. Có 4 pod restart 1 lần trong lúc API server khởi động lại:
`kube-apiserver`, operator `cnpg`, `mariadb-operator`, `longhorn-global-manager`. Log mariadb-operator ghi
`leader election lost`: controller giữ 1 "lease" (khoá) trên API server để chỉ 1 bản chạy; API server mất quá lâu thì
không gia hạn được khoá → **cố ý tự thoát** rồi khởi động lại. Bình thường, không ảnh hưởng dữ liệu.

### Phần B: mở rộng đĩa master (30 → 50 GB)

**Vấn đề.** PVC Prometheus 5Gi phải nằm trên master, nhưng Longhorn trên master chỉ còn cấp được ~1.6Gi:
```bash
kubectl -n longhorn-system get nodes.longhorn.io rke2-master -o jsonpath='{range .status.diskStatus.*}max={.storageMaximum} available={.storageAvailable} scheduled={.storageScheduled}{"\n"}{end}'
kubectl -n longhorn-system get nodes.longhorn.io rke2-master -o jsonpath='{range .spec.disks.*}reserved={.storageReserved}{"\n"}{end}'
```
(Đơn vị byte.) Longhorn chỉ cấp volume mới khi: `max - reserved - scheduled >= kích thước` (với
`storage-over-provisioning-percentage` = 100, mặc định).

| Node | max | reserved | scheduled (tổng kích thước volume đã cấp) | Còn cấp được |
|---|---|---|---|---|
| rke2-master (đĩa 30 GB) | 28.0Gi | 8.4Gi | 18.0Gi | **~1.6Gi** |
| rke2-master sau khi lên 50 GB | ~47Gi | 8.4Gi (giữ nguyên) | 18.0Gi | **~21Gi** |

- `reserved` = phần Longhorn chừa cho hệ điều hành, đặt **1 lần** lúc thêm đĩa (30% của 28Gi) và không tự tăng theo.
- `scheduled` tính theo **kích thước khai báo** của volume (pg 5Gi, mariadb 3Gi...), không phải dữ liệu thật.

**Cách làm.** EBS cho phép **tăng** kích thước khi máy đang chạy, không cần tắt, không mất dữ liệu (nhưng không bao
giờ giảm được, và sau mỗi lần sửa phải chờ 6 giờ mới sửa tiếp). Sau khi EBS to ra, phải nới phân vùng + filesystem
trong Linux. Chi phí: gp3 ~0.08 USD/GB/tháng → thêm 20 GB ≈ 1.6 USD/tháng.

Terraform (repo devops-lab) đã sửa: biến mới `master_disk_gb` (mặc định 50) trong
`task_week2/terraform/rke2/variables.tf`, `main.tf` dùng biến thay cho số 30 viết cứng.

**B1. Terraform:**
```bash
cd ~/devops-tma/task_week2/terraform/rke2
terraform plan
```
Phải thấy đúng 1 dòng thay đổi `~ volume_size = 30 -> 50` của `aws_instance.node["master"]`, **update in-place**
(`Plan: 0 to add, 1 to change, 0 to destroy`). Nếu thấy `must be replaced` hoặc `destroy` thì **dừng lại**, đừng apply.
```bash
terraform apply                                 # gõ yes
MASTER_ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values=devops-rke2-master \
  --query 'Reservations[].Instances[].InstanceId' --output text)
aws ec2 describe-volumes --filters Name=attachment.instance-id,Values=$MASTER_ID \
  --query 'Volumes[].{Id:VolumeId,Size:Size,State:State}' --output table
```
- `terraform apply` gọi API `ModifyVolume` của EBS. Xong trong vài giây, sau đó volume ở trạng thái `optimizing` một
  lúc (vẫn dùng bình thường).
- `describe-instances --filters Name=tag:Name,...`: tìm id máy master theo tag `Name` (Terraform đặt
  `devops-rke2-master`); `describe-volumes` lọc EBS gắn vào máy đó → cột `Size` phải là `50`.

**B2. Nới phân vùng và filesystem trên master** (online, không reboot):
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'lsblk /dev/nvme0n1; df -h /'
```
Thấy đĩa `nvme0n1` đã là `50G` nhưng phân vùng `nvme0n1p1` (gắn ở `/`) vẫn `29G`. Nới ra:
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo growpart /dev/nvme0n1 1 && sudo resize2fs /dev/nvme0n1p1'
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'lsblk /dev/nvme0n1; df -h /'
```
- `growpart /dev/nvme0n1 1`: kéo dài **phân vùng số 1** tới hết đĩa (chỉ sửa bảng phân vùng).
- `resize2fs /dev/nvme0n1p1`: nới **filesystem ext4** cho bằng phân vùng mới. ext4 nới được khi đang mount.
- Đúng: `df -h /` ra `Size` ~48G, `Avail` tăng ~20G.
- Nếu `growpart` báo `NOCHANGE`: EBS chưa to ra (chờ 1 phút, kiểm tra lại `lsblk`).

**B3. Longhorn nhận dung lượng mới** (tự quét lại đĩa, chờ ~1 phút):
```bash
kubectl -n longhorn-system get nodes.longhorn.io rke2-master -o jsonpath='{range .status.diskStatus.*}max={.storageMaximum} available={.storageAvailable} scheduled={.storageScheduled}{"\n"}{end}'
```
`max` lên ~50 tỷ byte (~47Gi). Trên Longhorn UI (Node) cũng thấy cột Size của master tăng.

**B4. Commit Terraform** (repo devops-lab, chỉ add 2 file .tf, vì README tuần 2 đang có thay đổi khác):
```bash
cd ~/devops-tma
git add task_week2/terraform/rke2/main.tf task_week2/terraform/rke2/variables.tf
git commit -m "Grow master root disk to 50 GB"
git push
cd ~/hospital-platform
```

### Phần C: cài chart

**0. Kiểm tra cluster và xem trước những gì sẽ tạo:**
```bash
cd ~/hospital-platform
kubectl get nodes
kubectl describe node rke2-master | grep -A5 'Allocated resources' | grep -E 'cpu|memory'   # ~1175m CPU
kubectl top node rke2-master                                                               # RAM dùng thật

helm template kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 \
  -n monitoring -f monitoring/kps-values.yaml | grep '^kind:' | sort | uniq -c | sort -rn
```
- `helm template`: sinh YAML từ chart + values **ngay trên máy**, không gửi lên cluster. Dùng để xem trước/kiểm tra
  values có lỗi cú pháp không. Kết quả mong đợi: 35 PrometheusRule, 34 ConfigMap, 13 ServiceMonitor, 11 Service,
  1 Prometheus, 1 Alertmanager, 3 Deployment, 1 DaemonSet...

Kiểm tra vài chỗ đã sửa có vào đúng không:
```bash
helm template kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 \
  -n monitoring -f monitoring/kps-values.yaml --show-only templates/exporters/kube-proxy/service.yaml
```
`--show-only <file template>`: chỉ in object sinh từ 1 file. Phải thấy `selector: component: kube-proxy`.

**1. Namespace + Secret mật khẩu Grafana:**
```bash
kubectl create namespace monitoring
kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -hex 16)"
```
- Mật khẩu sinh ngẫu nhiên ngay trong lệnh, không hiện ra màn hình, không nằm trong file nào của repo.
- Tạo namespace bằng tay (không dùng `--create-namespace`) vì Secret phải có **trước** khi Grafana chạy.

**2. Cài:**
```bash
helm install kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 \
  -n monitoring -f monitoring/kps-values.yaml
```
- `kps`: tên release (cũng là giá trị nhãn `release=kps` trên mọi object chart tạo).
- Lệnh chạy khoảng 1 phút: cài CRD → Job `kps-admission-create` tạo chứng chỉ webhook → các object → Job
  `kps-admission-patch` gắn chứng chỉ vào webhook.

**3. Theo dõi pod lên:**
```bash
watch -n 2 kubectl -n monitoring get pods -o wide
```
Mong đợi sau 1-2 phút (Ctrl+C để thoát):

| Pod | READY | Node |
|---|---|---|
| `prometheus-kps-prometheus-0` | 2/2 (prometheus + config-reloader) | rke2-master |
| `alertmanager-kps-alertmanager-0` | 2/2 | rke2-master |
| `kps-grafana-...` | 3/3 (grafana + 2 sidecar) | rke2-master |
| `kps-kube-state-metrics-...` | 1/1 | rke2-master |
| `kps-operator-...` | 1/1 | bất kỳ |
| `kps-prometheus-node-exporter-...` x3 | 1/1 | **mỗi node 1 pod** |

Nếu `prometheus-kps-prometheus-0` kẹt `Pending`/`ContainerCreating`: `kubectl -n monitoring describe pod
prometheus-kps-prometheus-0` xem phần Events (thường do PVC chưa gắn xong, chờ thêm 1 phút).

**4. Xem những gì đã tạo:**
```bash
kubectl get crd | grep monitoring.coreos.com          # 10 CRD
kubectl -n monitoring get prometheus,alertmanager      # object operator đọc
kubectl -n monitoring get statefulset                  # operator sinh ra từ 2 object trên
kubectl -n monitoring get pvc                          # prometheus-kps-prometheus-db-prometheus-kps-prometheus-0, 5Gi, Bound
kubectl get servicemonitor -A                          # 13 cái
kubectl get prometheusrule -A | wc -l                  # 35 (+1 dòng tiêu đề)
kubectl -n kube-system get svc | grep kps              # Service cho etcd, scheduler, controller-manager, kube-proxy, coredns
kubectl -n kube-system get endpointslice | grep kps-kube-proxy   # 3 địa chỉ = 3 node
```
- `kubectl get prometheus` dùng được vì CRD `prometheuses.monitoring.coreos.com` vừa được cài: giống
  `kubectl get mariadb` ở phase 1.
- Không có Deployment/StatefulSet nào cho Prometheus trong chart: **operator** tạo StatefulSet
  `prometheus-kps-prometheus` từ object `Prometheus`. Thử `kubectl -n monitoring get prometheus kps-prometheus -o yaml`
  để thấy các value ta viết (retention, storage, resources) đã thành `spec` của object.

**5. Tài nguyên sau khi cài:**
```bash
kubectl describe node rke2-master   | grep -A5 'Allocated resources' | grep -E 'cpu|memory'
kubectl describe node rke2-worker   | grep -A5 'Allocated resources' | grep -E 'cpu|memory'
kubectl describe node rke2-worker-2 | grep -A5 'Allocated resources' | grep -E 'cpu|memory'
kubectl -n monitoring top pods
```
Master ~1395m CPU request (tăng ~220m so với sau Phần A). `kubectl top` đo mức dùng thật (sau vài phút mới có số):
Prometheus thường 300-600Mi. Xem thêm RAM thật của master: `kubectl top node rke2-master` (nên dưới ~85%).

PVC Prometheus phải nằm trên master:
```bash
kubectl -n longhorn-system get replicas.longhorn.io -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName,NODE:.spec.nodeID \
  | grep $(kubectl -n monitoring get pvc prometheus-kps-prometheus-db-prometheus-kps-prometheus-0 -o jsonpath='{.spec.volumeName}')
```
Cột NODE = `rke2-master`. Nếu lúc đầu thấy ở worker: Longhorn tạo volume trước khi pod được xếp, `best-effort` sẽ tự
dựng bản sao trên master rồi xoá bản ở worker sau vài phút.

**6. Mở giao diện** (mỗi lệnh 1 terminal, giữ chạy; trên máy cá nhân mở tunnel SSH tới bastion giống phase 1):
```bash
kubectl -n monitoring port-forward svc/kps-prometheus 19090:9090
kubectl -n monitoring port-forward svc/kps-grafana 13000:80
kubectl -n monitoring port-forward svc/kps-alertmanager 19093:9093
```
Lấy mật khẩu Grafana để đăng nhập (user `admin`):
```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
```
`jsonpath` lấy trường `admin-password` (dạng base64) rồi `base64 -d` giải mã. Chỉ chạy khi cần đăng nhập, đừng dán kết
quả vào đâu.

**7. Kiểm tra target (đích kéo metrics).** Trên UI Prometheus `http://localhost:19090` → **Status → Target health**:
mọi target phải `UP`. Hoặc bằng API (chạy trên bastion khi port-forward 19090 đang mở):
```bash
curl -s localhost:19090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.health)\t\(.labels.job)\t\(.scrapeUrl)"' | sort
```
- `/api/v1/targets`: API của Prometheus trả danh sách target dạng JSON.
- `jq -r '...'`: lấy từng target, in `health` (up/down), `job` và URL đang kéo.

| job | Số target | Ghi chú |
|---|---|---|
| `apiserver` | 1 | |
| `kubelet` | 9 | 3 node x 3 đường (`/metrics`, `/metrics/cadvisor`, `/metrics/probes`) |
| `node-exporter` | 3 | |
| `kube-state-metrics` | 1 | |
| `kube-etcd` | 1 | `http://172.31.0.20:2381` |
| `kube-controller-manager`, `kube-scheduler` | 1 mỗi cái | `https://172.31.0.20:10257` / `10259` |
| `kube-proxy` | 3 | `http://<IP node>:10249` |
| `coredns` | 2 | |
| `kps-prometheus`, `kps-alertmanager` | 2 mỗi cái | tự giám sát (cổng web + config-reloader) |
| `kps-operator`, `kps-grafana` | 1 mỗi cái | tự giám sát |

Có dòng `down`: xem cột `lastError` trên UI. Nếu là control plane thì quay lại kiểm tra 2a (`000` = chưa mở cổng).

Thử 1 câu PromQL ở tab **Query**:
```promql
up == 0
```
`up` là metric Prometheus tự tạo cho mỗi target (1 = kéo được, 0 = lỗi). Kết quả rỗng = mọi target khoẻ.

**8. Alert có sẵn.** Tab **Alerts** của Prometheus (hoặc Alertmanager `http://localhost:19093`):
- `Watchdog` **luôn firing**: cố ý, để chứng minh đường alert hoạt động (2e sẽ dùng nó để test Slack).
- Có thể thấy `KubeCPUOvercommit` (sau 10 phút): tổng CPU request > tổng CPU của cluster trừ đi 1 node lớn nhất, nghĩa
  là **mất 1 node thì không đủ chỗ xếp lại hết pod**. Đúng thực tế lab (master gần hết request), không phải lỗi cài.
- `CPUThrottlingHigh` cho vài pod có limit CPU thấp: thông tin, chưa cần xử lý.
Chưa có gì gửi đi đâu: receiver mặc định là `null` cho đến 2e.

**9. Grafana.** `http://localhost:13000` → Dashboards: thử **Node Exporter / Nodes** (CPU/RAM từng node),
**Kubernetes / Compute Resources / Namespace (Pods)** chọn namespace `mariadb`, **etcd**. 2c sẽ đi kỹ từng cái.

### Kết quả (23/12)

| Hạng mục | Kết quả |
|---|---|
| Đĩa master | `/` 48G (dùng 41%); Longhorn master còn cấp được ~16Gi |
| Pod | Prometheus, Alertmanager, Grafana, kube-state-metrics trên `rke2-master`; operator trên `rke2-worker`; node-exporter 3 node |
| PVC Prometheus | 5Gi, bản sao duy nhất trên `rke2-master`, `healthy` |
| Target | **28/28 `up`** (kubelet 9, kube-proxy 3, node-exporter 3, etcd/scheduler/controller-manager 1, apiserver 1, coredns 2...) |
| Số chuỗi thời gian | ~90 nghìn series |
| Mức dùng thật | Prometheus 16m / 364Mi, Grafana ~13m / 340Mi (+2 sidecar ~80Mi mỗi cái) |
| Master | CPU request 1375m (68%); dùng thật CPU 25%, RAM 5.1/7.6 GiB (65%) |
| Alert firing | `Watchdog`, `InfoInhibitor` (luôn có, bình thường); `CPUThrottlingHigh` cho sidecar `grafana-sc-dashboard` |
| `KubeCPUOvercommit` | **Không** firing: Phần A đã giảm đủ request |

`InfoInhibitor`: alert "giả" chart tạo để **chặn** các alert mức `info` (không gửi đi) trừ khi có alert nặng hơn
cùng namespace. `CPUThrottlingHigh` sidecar: lúc khởi động sidecar nạp ~30 dashboard cùng lúc, vượt limit 100m → bị
"bóp" (throttle) trong các khoảng 100ms. Mức `info`, dùng thật chỉ 1m; xử lý ở 2c (nâng limit CPU sidecar) nếu còn.

### Gỡ (nếu cần)

```bash
helm uninstall kps -n monitoring
kubectl -n monitoring delete pvc prometheus-kps-prometheus-db-prometheus-kps-prometheus-0   # PVC do StatefulSet tạo, helm không xoá
kubectl get crd -o name | grep monitoring.coreos.com | xargs kubectl delete                  # CRD helm không xoá; xoá CRD = xoá mọi object loại đó
kubectl delete namespace monitoring
```

### Commit

```bash
cd ~/hospital-platform
git add monitoring/ docs/02-monitoring.md README.md
git commit -m "Lower control plane CPU, add kps values"
git push
```

---

## 2c. Khám phá: Targets, PromQL, dashboard có sẵn

Mục tiêu: đọc được giao diện Prometheus, viết PromQL để **tự trả lời câu hỏi về cluster**, đọc dashboard Grafana và
biết dashboard lấy số từ đâu. Cuối mục dùng PromQL tìm và sửa 1 vấn đề thật (alert `CPUThrottlingHigh`).
Mọi số liệu "kết quả" bên dưới là đo thật ngày 23/12.

### 0. Mở giao diện

Giống 2b, mỗi lệnh 1 terminal, giữ chạy:
```bash
kubectl -n monitoring port-forward svc/kps-prometheus 19090:9090
kubectl -n monitoring port-forward svc/kps-grafana 13000:80
kubectl -n monitoring port-forward svc/kps-alertmanager 19093:9093
```
Mở `http://localhost:19090` (Prometheus), `http://localhost:13000` (Grafana, user `admin`), `http://localhost:19093`
(Alertmanager). Editor có Remote-SSH sẽ tự chuyển tiếp cổng; nếu không thì từ máy cá nhân mở tunnel
`ssh -L 19090:localhost:19090 -L 13000:localhost:13000 -L 19093:localhost:19093 <bastion>`.

### 1. Các trang của Prometheus

| Trang | Xem gì | Dùng khi |
|---|---|---|
| **Query** | Gõ PromQL, xem dạng bảng (Table) hoặc đồ thị (Graph) | Hỏi số liệu |
| **Alerts** | Mọi rule cảnh báo, trạng thái `inactive` / `pending` / `firing` | Xem cái gì đang báo động |
| Status → **Target health** | Từng target: `UP/DOWN`, nhãn, lần kéo gần nhất, mất bao lâu, lỗi | Target thiếu hoặc `DOWN` |
| Status → **Service discovery** | Target **tìm thấy** (nhãn `__meta_*`) và nhãn **sau khi** relabel; target bị bỏ (dropped) | ServiceMonitor không ra target |
| Status → **Configuration** | File `prometheus.yml` operator sinh ra | Kiểm tra CRD đã thành cấu hình chưa |
| Status → **Rule health** | Mọi rule, lần tính gần nhất, lỗi | Rule viết sai |
| Status → **TSDB status** | Số series, metric nào nhiều series nhất | Prometheus tốn RAM bất thường |

**Thử:**
1. **Target health**: bấm vào `serviceMonitor/kube-system/kps-kube-proxy/0`, thấy 3 target `http://<IP node>:10249/metrics`.
   Cột *Labels* là các nhãn Prometheus **tự gắn** vào mọi metric của target đó: `job`, `instance`, `namespace`, `pod`,
   `service`, `endpoint`.
2. **Service discovery**: mở cùng job đó, di chuột vào 1 dòng. Bên trái là *Discovered labels*
   (`__meta_kubernetes_pod_name`, `__meta_kubernetes_service_name`...: thông tin lấy từ API K8s), bên phải là *Target
   labels* sau khi relabel (`pod="kube-proxy-rke2-master"`...). Nhãn bắt đầu bằng `__` bị xoá sau bước relabel. Số
   `dropped` lớn là bình thường: Prometheus thấy mọi endpoint trong namespace rồi bỏ những cái không khớp selector.
3. **TSDB status**: metric nhiều series nhất là `apiserver_request_duration_seconds_bucket` (~4700 series). Đây là
   histogram của API server, nhân theo verb × resource × bucket. Đó là ví dụ **cardinality** (số tổ hợp nhãn) cao.

Cấu hình sinh ra cũng xem được bằng lệnh (Secret do operator tạo, nén gzip):
```bash
kubectl -n monitoring get secret prometheus-kps-prometheus -o jsonpath='{.data.prometheus\.yaml\.gz}' | base64 -d | gunzip | less
```
Trong `less`: gõ `/kube-proxy` + Enter để tìm, `n` tìm tiếp, `q` thoát.

### 2. Một metric trông như thế nào

Xem thẳng `/metrics` của node-exporter trên master (đi qua API server, không cần port-forward):
```bash
NE=$(kubectl -n monitoring get pod -l app.kubernetes.io/name=prometheus-node-exporter \
  --field-selector spec.nodeName=rke2-master -o jsonpath='{.items[0].metadata.name}')
kubectl get --raw /api/v1/namespaces/monitoring/pods/$NE:9100/proxy/metrics | grep -A3 '^# HELP node_cpu_seconds_total'
kubectl get --raw /api/v1/namespaces/monitoring/pods/$NE:9100/proxy/metrics | grep -c '^[a-z]'      # ~2100 dòng số liệu
```
- `--field-selector spec.nodeName=rke2-master`: lọc pod theo trường (không phải nhãn): pod chạy trên master.
- `/api/v1/namespaces/<ns>/pods/<pod>:<cổng>/proxy/<đường dẫn>`: API server gọi hộ vào cổng của pod.

Kết quả:
```text
# HELP node_cpu_seconds_total Seconds the CPUs spent in each mode.
# TYPE node_cpu_seconds_total counter
node_cpu_seconds_total{cpu="0",mode="idle"} 8529.21
node_cpu_seconds_total{cpu="0",mode="iowait"} 99.94
```
- Mỗi dòng = **tên metric** + **nhãn** `{...}` + **giá trị**. Một tổ hợp tên + nhãn = 1 **series** (chuỗi thời gian).
- `# HELP`: mô tả. `# TYPE`: loại metric.

| Loại | Ý nghĩa | Ví dụ trong cluster | Dùng thế nào |
|---|---|---|---|
| **counter** | Chỉ tăng (reset về 0 khi process restart) | `node_cpu_seconds_total`, `kube_pod_container_status_restarts_total` | **Luôn** bọc `rate()` / `increase()` |
| **gauge** | Lên xuống tự do, giá trị tại thời điểm đo | `node_memory_MemAvailable_bytes`, `etcd_server_has_leader` | Dùng thẳng |
| **histogram** | Đếm số lần đo rơi vào từng "xô" (bucket) `le` = nhỏ hơn hoặc bằng; kèm `_sum`, `_count` | `etcd_disk_wal_fsync_duration_seconds` | `histogram_quantile()` để ra p99 |
| **summary** | Như histogram nhưng tự tính quantile phía app | `go_gc_duration_seconds{quantile="0.5"}` | Đọc thẳng, không gộp được nhiều pod |

Histogram trông thế này (etcd ghi WAL xuống đĩa, đã đếm 84 nghìn lần):
```bash
kubectl get --raw /api/v1/namespaces/kube-system/pods/etcd-rke2-master:2381/proxy/metrics | grep '^etcd_disk_wal_fsync_duration_seconds' | head -8
```
```text
etcd_disk_wal_fsync_duration_seconds_bucket{le="0.001"} 45055    ← 45055 lần ≤ 1 ms
etcd_disk_wal_fsync_duration_seconds_bucket{le="0.002"} 66129    ← 66129 lần ≤ 2 ms (đã gồm cả 45055 ở trên)
etcd_disk_wal_fsync_duration_seconds_bucket{le="0.004"} 83461
...
```

### 3. PromQL từng bước

Gõ vào tab **Query** của Prometheus, bấm *Execute*; tab *Table* xem giá trị hiện tại, *Graph* xem theo thời gian.

**3.1. Chọn series (selector).**
```promql
up
up{job="kube-proxy"}
up{job=~"kube-.*", instance!~"172.31.0.20.*"}
```
- `up`: metric Prometheus tự tạo cho mỗi target: 1 = kéo được, 0 = lỗi. Không ghi nhãn → lấy **mọi** series (28).
- `{job="kube-proxy"}`: lọc nhãn bằng đúng. Kết quả: 3 series, mỗi node 1.
- `=~` khớp regex, `!~` không khớp regex, `!=` khác. Ví dụ 3 = mọi job bắt đầu bằng `kube-`, trừ target trên master.

Kết quả dạng này gọi là **instant vector**: mỗi series 1 giá trị tại "bây giờ".

**3.2. Counter phải dùng `rate`.**
```promql
node_cpu_seconds_total{mode="idle", instance="172.31.0.20:9100"}
node_cpu_seconds_total{mode="idle", instance="172.31.0.20:9100"}[5m]
rate(node_cpu_seconds_total{mode="idle", instance="172.31.0.20:9100"}[5m])
```
- Câu 1: tổng số giây CPU rảnh từ lúc máy bật (8529 s...), con số tự nó vô nghĩa.
- Câu 2: thêm `[5m]` = **range vector**: mọi mẫu trong 5 phút qua (mỗi 30 s 1 mẫu → ~10 mẫu/series). Chỉ xem dạng
  bảng được, không vẽ được.
- Câu 3: `rate(...[5m])` = **tốc độ tăng trung bình mỗi giây** trong 5 phút. Ra 2 series (lõi `cpu="0"` và `"1"`),
  mỗi cái ~0.74: cứ 1 giây trôi qua thì lõi đó rảnh 0.74 giây → rảnh 74%, đang dùng 26%. `rate` tự xử lý chuyện counter reset về 0 khi restart.
- Cửa sổ `[5m]` nên ≥ 4 lần chu kỳ kéo (30 s) để luôn có đủ mẫu. `increase(x[1h])` = `rate(x[1h]) * 3600` = tăng
  bao nhiêu trong 1 giờ.

**3.3. Gộp nhóm (aggregation).**
```promql
1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m]))
```
- `node_cpu_seconds_total` có nhãn `cpu` (lõi 0, 1) và `mode` (idle, user, system...). `avg by (instance)` = lấy
  trung bình, **chỉ giữ** nhãn `instance` (gộp hết các lõi). `1 - rảnh` = % CPU đang dùng.
- `sum`, `avg`, `max`, `min`, `count` đều dùng được với `by (nhãn...)` (giữ nhãn đó) hoặc `without (nhãn...)` (bỏ
  nhãn đó, giữ phần còn lại).
- Kết quả 23/12: master **25%**, worker 9%, worker-2 8%.

**3.4. Phép tính giữa 2 vector.**
```promql
1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes
```
Prometheus ghép series bên trái với series bên phải có **cùng bộ nhãn** rồi chia. Kết quả: master **58%** RAM, 2
worker ~20%.

Khi 2 bên không cùng nhãn thì phải nói ghép theo nhãn nào bằng `on (...)` (xem 3.6).

**3.5. Histogram → phân vị (quantile).**
```promql
histogram_quantile(0.99, sum by (le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[5m])))
```
- `rate(..._bucket[5m])`: mỗi xô tăng bao nhiêu lần/giây trong 5 phút.
- `sum by (le)`: gộp mọi nhãn khác, **bắt buộc giữ `le`** (biên của xô).
- `histogram_quantile(0.99, ...)`: ước lượng p99 = 99% lần fsync nhanh hơn số này. Kết quả **~4 ms** (etcd khuyến
  cáo < 10 ms; chậm hơn là đĩa yếu, etcd dễ mất leader).
- Kết quả `NaN` = trong cửa sổ không có lần đo nào (0/0). Ví dụ `kubeproxy_sync_proxy_rules_duration_seconds_bucket`
  với `[5m]` hay ra `NaN` vì kube-proxy chỉ đồng bộ khi Service/Endpoint đổi.

**3.6. Vài hàm hay dùng.**
```promql
topk(5, sum by (namespace, pod) (container_memory_working_set_bytes{container!=""}))
absent(up{job="kube-etcd"} == 1)
sum by (node) (kube_pod_container_resource_requests{resource="cpu"})
sum by (node) (kube_pod_container_resource_requests{resource="cpu"} * on (namespace, pod) group_left () (kube_pod_status_phase{phase=~"Pending|Running"} == 1))
```
- `topk(5, ...)`: 5 pod tốn RAM nhất: `kube-apiserver` 1.2GB, Grafana 500MB, Prometheus 400MB, mongo ~250MB.
  `container!=""` bỏ dòng tổng của cả pod (cAdvisor có thêm 1 series không có nhãn container).
- `absent(...)`: trả về 1 khi **không có** series nào khớp. Dùng cho alert "metric biến mất". Hiện rỗng = etcd đang `up`.
- Câu 3 và 4 là một **bẫy thật**: câu 3 ra master **2.175** CPU request, trong khi `kubectl describe node` báo
  1375m. Lý do: kube-state-metrics vẫn xuất request của 8 pod **đã chạy xong** (`helm-install-rke2-*`, phase
  `Succeeded`), scheduler thì không tính chúng nữa. Câu 4 nhân với `kube_pod_status_phase == 1` để chỉ giữ pod
  `Pending|Running` → **1.375**, khớp kubectl.
  - `on (namespace, pod)`: chỉ ghép 2 bên theo 2 nhãn này (bên phải có nhãn `phase`, bên trái có `container`,
    `resource`... → không trùng hết nhãn).
  - `group_left ()`: bên trái có **nhiều** series (mỗi container 1) ghép với **1** series bên phải (mỗi pod 1).
  - Bài học: kiểm tra số PromQL với 1 nguồn khác (kubectl) trước khi tin, nhất là khi viết alert.

### 4. Bộ câu hỏi về cluster

| Câu hỏi | PromQL | Kết quả 23/12 |
|---|---|---|
| CPU từng node dùng bao nhiêu % | `1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m]))` | master 25%, worker 9%, worker-2 8% |
| RAM từng node | `1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes` | master 58%, worker 20%, worker-2 20% |
| Đĩa `/` từng node | `1 - node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}` | master 40%, worker 62%, worker-2 65% |
| CPU **đặt chỗ** theo node | `sum by (node) (cluster:namespace:pod_cpu:active:kube_pod_container_resource_requests)` | master 1.375, worker 0.94, worker-2 0.77 |
| CPU **dùng thật** theo node | `sum by (node) (rate(container_cpu_usage_seconds_total{container!=""}[5m]))` | master 0.30, worker 0.09, worker-2 0.08 |
| CPU theo namespace | `sum by (namespace) (rate(container_cpu_usage_seconds_total{container!=""}[5m]))` | kube-system 0.20, longhorn 0.11, mongodb 0.10, mariadb 0.003 |
| PVC đầy bao nhiêu % | `kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes` | pg ~14%, mariadb 8-10%, Prometheus 2% |
| Container restart trong 1 giờ | `increase(kube_pod_container_status_restarts_total[1h]) > 0` | rỗng (không có) |
| Pod không chạy | `kube_pod_status_phase{phase=~"Pending\|Unknown\|Failed"} == 1` | rỗng |
| etcd có leader không | `etcd_server_has_leader` | 1 |
| API server p99 theo verb | `histogram_quantile(0.99, sum by (le, verb) (rate(apiserver_request_duration_seconds_bucket{verb!~"WATCH\|CONNECT"}[5m])))` | GET 8 ms, LIST 5 ms, PUT/PATCH 25 ms |
| Pod chờ xếp lịch | `sum by (queue) (scheduler_pending_pods)` | 0 ở mọi hàng đợi |
| Prometheus nhận bao nhiêu mẫu/giây | `sum(rate(prometheus_tsdb_head_samples_appended_total[5m]))` | ~3300 |
| Metric nhiều series nhất | `topk(5, count by (__name__) ({__name__=~".+"}))` | apiserver/etcd histogram ~4700 mỗi cái |

- Xem bảng trên GitHub/preview thì copy bình thường. Nếu copy từ file `.md` gốc: 2 câu có `\|` (cách viết dấu `|`
  trong bảng Markdown) phải bỏ dấu `\`.
- So 2 dòng "đặt chỗ" và "dùng thật": master đặt 1.375 nhưng dùng 0.30. Đây chính là bài học scheduler xếp theo
  **request** từ tuần 2, giờ nhìn thấy bằng số.
- Dòng "Pod không chạy" cố ý không dùng `kube_pod_status_ready{condition="false"}`: câu đó cũng dính 8 pod
  `helm-install` đã xong (không Ready vì đã kết thúc).
- `kube_*` = từ kube-state-metrics (trạng thái **object** K8s), `node_*` = node-exporter (**máy**),
  `container_*` = cAdvisor trong kubelet (**container**), `kubelet_*`/`apiserver_*`/`etcd_*`/`scheduler_*` = chính
  thành phần đó tự xuất.

### 5. Recording rule có sẵn

Dòng "CPU đặt chỗ" ở trên dùng `cluster:namespace:pod_cpu:active:kube_pod_container_resource_requests`: đây không phải
metric gốc mà là **recording rule** do chart cài. Prometheus tính sẵn 1 câu PromQL dài (chính là câu có `on (...)
group_left` ở 3.6) mỗi 30 s và lưu kết quả thành metric mới. Lợi ích: dashboard/alert truy vấn nhanh, và viết 1 lần
dùng nhiều nơi.
- Tên theo quy ước `level:metric:operations`: `node_namespace_pod_container:container_cpu_usage_seconds_total:sum_rate5m`
  = metric `container_cpu_usage_seconds_total`, phép `sum` + `rate[5m]`, giữ nhãn node/namespace/pod/container.
- Thử: `topk(3, node_namespace_pod_container:container_cpu_usage_seconds_total:sum_rate5m)` → apiserver 0.10,
  2 mongod ~0.03.
- Xem định nghĩa: Status → **Rule health**, tìm tên rule; hoặc `kubectl -n monitoring get prometheusrule
  kps-k8s.rules.container-cpu-usage-seconds-total -o yaml`.

### 6. Grafana

Đăng nhập `http://localhost:13000` (user `admin`, mật khẩu lấy như bước 6 của 2b). Menu **Dashboards**: chart cài sẵn
29 dashboard. Những cái đáng mở:

| Dashboard | Xem gì |
|---|---|
| **Node Exporter / Nodes** | CPU, RAM, đĩa, mạng từng máy (chọn `instance` ở trên cùng) |
| **Kubernetes / Compute Resources / Cluster** | Tổng CPU/RAM: dùng thật vs request vs limit, theo namespace |
| **Kubernetes / Compute Resources / Namespace (Pods)** | Chọn namespace `mariadb`: CPU/RAM từng pod |
| **Kubernetes / Compute Resources / Node (Pods)** | Chọn `rke2-master`: pod nào đang chiếm master |
| **Kubernetes / Persistent Volumes** | % đầy của từng PVC |
| **etcd**, **Kubernetes / API server**, **Kubernetes / Scheduler**, **Kubernetes / Controller Manager**, **Kubernetes / Proxy** | Control plane: chỉ có số vì đã mở metrics ở 2a |
| **Prometheus / Overview** | Prometheus tự giám sát: số series, thời gian kéo |

Bỏ qua: `Node Exporter / AIX`, `/ MacOS`, `Compute Resources / Multi-Cluster` (không áp dụng cho lab).

**Cách đọc 1 dashboard:**
- **Biến (variables)** ở hàng trên cùng: `datasource`, `cluster`, `namespace`, `node`... Đổi biến = cả dashboard lọc
  lại. Bên trong, các câu PromQL viết `{namespace="$namespace"}`.
- **Khoảng thời gian** (góc phải trên, mặc định "Last 1 hour") và **refresh** (đặt 30s để tự cập nhật khi test).
- **Xem PromQL của 1 panel:** di chuột vào panel → menu ⋮ → **Explore** (hoặc phím `e` = Edit). Bạn sẽ thấy đúng các
  câu như mục 3-5. Ví dụ panel *CPU Usage* của dashboard Cluster dùng recording rule
  `node_namespace_pod_container:container_cpu_usage_seconds_total:sum_rate5m`.
- **Explore** (menu trái): gõ PromQL tự do trên Grafana như tab Query của Prometheus, có gợi ý tên metric.
- Dashboard có sẵn **không lưu sửa được** (chart đặt `allowUiUpdates: false`; sửa xong bấm Save sẽ báo lỗi). Muốn
  dashboard riêng: làm ở 2f, khai báo bằng ConfigMap trong repo.

### 7. Alert

- Prometheus → **Alerts**: mỗi rule có 3 trạng thái. `inactive` = điều kiện sai. `pending` = điều kiện đúng nhưng chưa
  đủ thời gian `for`. `firing` = đúng liên tục đủ `for` → gửi sang Alertmanager.
  - Ví dụ `KubePodCrashLooping` (file `kps-kubernetes-apps`): `max_over_time(kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff"}[5m]) >= 1`,
    `for: 15m`, `severity: warning`. Pod CrashLoop liên tục 15 phút mới báo.
  - `TargetDown`: > 10% target của 1 job `up == 0` trong 10 phút.
- Alertmanager `http://localhost:19093`: alert được **gom nhóm** (`group_by: namespace`). Nút **Silence** để tạm tắt
  1 alert (ví dụ trong lúc bảo trì). Receiver hiện là `null` (không gửi đi đâu) đến 2e.

### 8. Thực hành: tìm và sửa `CPUThrottlingHigh`

Sau 2b, alert `CPUThrottlingHigh` firing cho container `grafana-sc-dashboard` (sidecar nạp dashboard của Grafana).

**Hiểu vấn đề.** Limit CPU dùng cơ chế CFS của Linux: mỗi **chu kỳ 100 ms**, container có limit `100m` chỉ được chạy
**10 ms**. Hết 10 ms thì bị dừng tới chu kỳ sau = bị "bóp" (throttled). Trung bình dùng rất ít (1m) nhưng mỗi lần
sidecar thức dậy đọc ConfigMap thì chạy dồn > 10 ms → chu kỳ đó bị bóp, app chạy chậm hơn.

**Đo bằng PromQL:**
```promql
sum by (container) (increase(container_cpu_cfs_throttled_periods_total{namespace="monitoring"}[5m]))
/
sum by (container) (increase(container_cpu_cfs_periods_total{namespace="monitoring"}[5m]))
```
- `container_cpu_cfs_periods_total`: số chu kỳ 100 ms container **có chạy**.
- `container_cpu_cfs_throttled_periods_total`: trong đó bao nhiêu chu kỳ bị bóp.
- Kết quả trước khi sửa: `grafana-sc-dashboard` **0.5** (50% chu kỳ bị bóp), các container khác ~0.
- Rule `CPUThrottlingHigh` (file `kps-kubernetes-resources`) dùng đúng phép chia này, báo khi > 25% trong 15 phút,
  mức `info`.

**Sửa:** [`monitoring/kps-values.yaml`](../monitoring/kps-values.yaml) nâng limit CPU của sidecar `100m` → `300m`
(request giữ `10m`, nên không tốn thêm chỗ đặt trên master):
```yaml
  sidecar:
    resources:
      requests: {cpu: 10m, memory: 64Mi}
      limits: {cpu: 300m, memory: 128Mi}
```
```bash
cd ~/hospital-platform
helm upgrade kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 \
  -n monitoring -f monitoring/kps-values.yaml
kubectl -n monitoring rollout status deployment kps-grafana
kubectl -n monitoring get pod -l app.kubernetes.io/name=grafana \
  -o jsonpath='{.items[0].spec.containers[?(@.name=="grafana-sc-dashboard")].resources}'; echo
```
- `helm upgrade`: áp values mới lên release đang chạy; chỉ Deployment Grafana đổi → pod Grafana được tạo lại (vài giây
  mất UI Grafana, Prometheus không bị ảnh hưởng). `helm history kps -n monitoring` sẽ thấy REVISION 2.
- `rollout status`: chờ pod mới Ready.
- Lệnh cuối in resources của đúng container sidecar: phải thấy `"cpu":"300m"` ở limits.
- Port-forward Grafana sẽ đứt (pod cũ bị xoá) → chạy lại lệnh port-forward 13000.

**Kiểm tra:** chờ ~10 phút, chạy lại câu PromQL đo throttle ở trên nhưng gom theo cả `pod`
(`sum by (pod, container)`):
- Bẫy: nếu chỉ `sum by (container)`, trong 5 phút đầu cửa sổ `rate(...[5m])` vẫn chứa số liệu của pod **cũ** →
  kết quả trông như chưa sửa được (đo 09:40: 0.78). Gom thêm `pod` mới thấy pod mới riêng.
- Kỳ vọng: `grafana-sc-dashboard` xuống **dưới 0.25** (ngưỡng của alert), không nhất thiết về 0: sidecar ngủ gần
  hết thời gian nên trong 5 phút chỉ có ~20 chu kỳ CFS, bị bóp 3-4 chu kỳ lúc khởi động là tỉ lệ đã ~0.2.
- Alert `CPUThrottlingHigh` biến mất khi series của pod cũ hết hạn (vài phút sau khi pod cũ bị xoá); không còn
  dòng nào trong `ALERTS{alertname="CPUThrottlingHigh"}`.

### Kết quả

| Hạng mục | Kết quả |
|---|---|
| Đã xem Target health / Service discovery / TSDB status | Có. 28/28 target up. Service discovery: nhãn `__meta_*` bị bỏ sau relabel. TSDB: ~90k series, nhiều nhất `apiserver_request_duration_seconds_bucket` |
| Câu PromQL tự viết thêm (ghi lại 1-2 câu) | `sort_desc(sum by (pod) (container_memory_working_set_bytes{namespace="monitoring",container!=""}) / 1024 / 1024)` → Grafana 537 MiB (3 container), Prometheus 497 MiB, còn lại < 31 MiB. `kube_pod_container_status_restarts_total{namespace="mariadb"}` → 0 cho cả 3 pod (đếm theo pod hiện tại, pod tạo lại thì về 0) |
| Dashboard thấy hữu ích nhất | `Kubernetes / Compute Resources / Node (Pods)`: thấy pod nào đặt chỗ CPU/RAM nhiều nhất trên master. `Node Exporter / Nodes`: CPU, RAM, đĩa, mạng từng máy |
| Throttle sidecar trước → sau | 0.5 → 0.19 (pod mới, đo 09:46; dưới ngưỡng 0.25) |
| `CPUThrottlingHigh` hết firing lúc | ~09:45 (upgrade 09:35, revision 2) |

### Commit

```bash
cd ~/hospital-platform
git add monitoring/kps-values.yaml docs/02-monitoring.md
git commit -m "Explore Prometheus and fix sidecar throttling"
git push
```

---

## 2d. Giám sát app: MariaDB, PostgreSQL, Longhorn, OpenEMR

Mục tiêu: tới cuối 2c, Prometheus mới thấy **Kubernetes** (node, pod, control plane), chưa biết gì về bên trong
database hay app. 2d thêm 4 nguồn metrics. Mỗi nguồn dùng **một cách khai báo khác nhau** để học đủ các kiểu:

| Nguồn | Metrics lấy từ đâu | Object khai báo cho Prometheus | Ai tạo object |
|---|---|---|---|
| Longhorn | `longhorn-manager` có sẵn `/metrics` cổng 9500 (1 pod/node) | `ServiceMonitor` | Mình viết (`monitoring/targets/longhorn-servicemonitor.yaml`) |
| PostgreSQL (CNPG) | Mỗi pod `pg-N` có sẵn exporter cổng 9187 | `PodMonitor` | Mình viết (`monitoring/targets/cnpg-podmonitor.yaml`) |
| MariaDB | Chưa có → bật `metrics` trong `database/cluster-values.yaml`, operator chạy `mysqld-exporter` | `ServiceMonitor` | **Operator tự tạo** |
| OpenEMR | App không có `/metrics` → **blackbox exporter** gọi `/meta/health/*` từ bên ngoài | `Probe` | Mình viết (`monitoring/targets/openemr-probe.yaml`) |

```mermaid
flowchart LR
    P[Prometheus<br/>trên master]
    subgraph longhorn-system
        LM[longhorn-manager x3<br/>:9500/metrics]
    end
    subgraph databases
        PG[pg-1, pg-2, pg-3<br/>:9187/metrics]
    end
    subgraph mariadb
        EX[mariadb-metrics<br/>mysqld-exporter :9104]
        M[mariadb-0, -1, -2<br/>:3306]
    end
    subgraph monitoring
        BB[blackbox :9115]
    end
    subgraph openemr
        OE[Service openemr :80<br/>/meta/health/readyz, livez]
    end
    P -- ServiceMonitor longhorn --> LM
    P -- PodMonitor pg --> PG
    P -- "ServiceMonitor mariadb-metrics<br/>/probe?target=mariadb-N" --> EX
    EX -- SQL: SHOW STATUS... --> M
    P -- "Probe openemr-ready/live<br/>/probe?target=URL" --> BB
    BB -- HTTP GET --> OE
```

**Exporter "multi-target"** (MariaDB và blackbox dùng chung ý tưởng): chỉ **1** pod exporter. Prometheus gọi
`/probe?target=<đích>`, exporter đi hỏi đích đó rồi trả metrics về. Nhờ vậy không phải gắn sidecar vào từng pod
database (gắn sidecar = sửa pod = restart database).

### Các quyết định

| # | Quyết định | Vì sao |
|---|---|---|
| 1 | ServiceMonitor/PodMonitor/Probe tự viết, đặt ở ns `monitoring`, dùng `namespaceSelector` trỏ sang ns của app | Mọi target của cluster nằm 1 chỗ (`monitoring/targets/`), `kubectl -n monitoring get servicemonitor,podmonitor,probe` là thấy hết. Không phải `helm upgrade` chart Longhorn/CNPG đang chạy (repo devops-lab) |
| 2 | MariaDB: bật bằng `spec.metrics` của operator, không tự viết | Operator biết pod nào là primary, tự thêm/bớt endpoint khi switchover/scale, tự tạo user DB riêng quyền tối thiểu. Exporter là **Deployment riêng** → **pod MariaDB không restart** (đã đọc mã nguồn 26.10.2: phần tạo StatefulSet/pod không đụng tới `metrics`) |
| 3 | `mysqld-exporter` và blackbox chạy trên **master** | Giống phần còn lại của monitoring (2b): vẫn chạy khi tắt worker để test. Exporter nằm trên worker vừa tắt thì mất luôn số liệu đúng lúc cần |
| 4 | Probe OpenEMR kiểm tra **nội dung** JSON, không chỉ mã HTTP | `/meta/health/readyz` **luôn trả HTTP 200** kể cả khi DB chết (đã gặp ở 1d). Phải bắt buộc body có `"status":"ready"` và `"database":true` |
| 5 | Probe gọi qua **Service** `openemr.openemr.svc` | Giống đường đi của người dùng: pod chết/được tạo lại ở node khác vẫn đo đúng. Service không còn pod Ready → kết nối lỗi → `probe_success 0` |
| 6 | 2 Probe: `openemr-ready` (app + DB) và `openemr-live` (chỉ PHP/Apache) | live OK + ready lỗi = app sống nhưng DB hỏng → biết ngay lỗi ở đâu (giống `live=`/`db=` của watcher 1e) |
| 7 | Probe chạy mỗi **15 s** (mặc định 30 s) | Thấy rõ gián đoạn ngắn khi chạy lại bài test HA (2f) |
| 8 | Longhorn: mở NetworkPolicy cổng 9500 **chỉ** cho pod Prometheus (sửa values chart Longhorn ở repo devops-lab) | Chart 1.13 tự tạo policy chặn mọi nguồn ngoài Longhorn, kể cả Prometheus (mục 1.1) |
| 9 | Chưa thêm alert/dashboard | Alert ở 2e, dashboard ở 2f. Chart CNPG có sẵn `prometheusRule`, để 2e cân nhắc |

**Tài nguyên thêm** (đều trên master): `mysqld-exporter` 10m/32Mi, blackbox 10m/32Mi → request master
~1375m → ~1395m. Series thêm ước tính vài nghìn (CNPG ~480 dòng metrics/pod, Longhorn ~2700 dòng/pod master),
nhỏ so với ~90k hiện có.

### 0. Chuẩn bị

**0.1.** Bảng kết quả 2c đã điền nhưng chưa commit: nằm chung file `docs/02-monitoring.md` với mục 2d nên
commit chung ở cuối 2d.

**0.2. Cluster khoẻ:**
```bash
kubectl get nodes
kubectl get mariadb -n mariadb
kubectl get cluster -n databases
kubectl -n openemr get pod
```
Cần: 3 node `Ready`; MariaDB `Running`; cluster `pg` "Cluster in healthy state" 3/3; OpenEMR `1/1`.

**0.3. Mở Prometheus** (giữ chạy ở 1 terminal riêng, như 2c):
```bash
kubectl -n monitoring port-forward svc/kps-prometheus 19090:9090
```

### 1. Longhorn: `ServiceMonitor`

Đọc file `monitoring/targets/longhorn-servicemonitor.yaml`. Chuỗi Prometheus đi theo:
`ServiceMonitor` → chọn Service có nhãn `app: longhorn-manager` trong ns `longhorn-system` (= `longhorn-backend`)
→ lấy **danh sách pod** sau Service (EndpointSlice) → scrape **từng pod** ở cổng tên `manager` (9500).
Prometheus không gọi ClusterIP của Service (gọi ClusterIP thì mỗi lần trúng ngẫu nhiên 1 pod).

Xem trước Service và pod phía sau:
```bash
kubectl -n longhorn-system get svc longhorn-backend --show-labels
kubectl -n longhorn-system get endpointslices -l kubernetes.io/service-name=longhorn-backend \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} {.nodeName}{"\n"}{end}'
```
- `endpointslices`: danh sách IP pod mà Service đang trỏ tới; `-l kubernetes.io/service-name=...` lọc đúng
  Service này. Phải thấy 3 dòng, mỗi node 1 pod.

**1.1. Mở NetworkPolicy cho Prometheus.** Chart Longhorn 1.13 **luôn** tạo NetworkPolicy cho các pod nội bộ
(`networkPolicies.restrictInternalTraffic: true` là mặc định, không phụ thuộc `networkPolicies.enabled: false`):
```bash
kubectl get networkpolicy -n longhorn-system
kubectl -n longhorn-system get networkpolicy longhorn-manager -o yaml | sed -n '/^spec:/,$p'
```
- **NetworkPolicy**: luật tường lửa cho pod. Pod bị 1 policy `Ingress` chọn thì **chỉ** nhận kết nối từ nguồn được
  liệt kê; mọi nguồn khác bị **bỏ gói tin** (không báo lỗi) → bên gọi chờ tới timeout. CNI Canal (Calico) thực thi.
- Policy `longhorn-manager` chỉ liệt kê pod của Longhorn (manager, UI, CSI...) → Prometheus (ns `monitoring`)
  gọi `:9500/metrics` bị bỏ gói tin. Nếu áp ServiceMonitor mà chưa mở: Target health hiện **0/3 up**, lỗi
  `Get "http://10.42.x.x:9500/metrics": context deadline exceeded` (chờ hết `scrapeTimeout` 10 s).
- Gọi thử qua API server (`kubectl get --raw .../pods/<manager>:9500/proxy/metrics`) vẫn được với manager **trên
  master** (Calico luôn cho node gọi pod trên chính node đó) nhưng treo với manager trên worker → dễ tưởng lỗi của
  Longhorn trên worker. Đo bằng pod khác trên worker (node-exporter) trả lời bình thường → loại trừ lỗi mạng.

Chart có sẵn ô để mở đúng chỗ: `networkPolicies.metricsScrapeSources`. Đã thêm vào values Longhorn (repo
devops-lab, `task_week2/longhorn/values.yaml`): chỉ pod có nhãn `app.kubernetes.io/name: prometheus` **trong** ns
`monitoring` được vào cổng 9500 (namespaceSelector + podSelector trong **cùng 1 mục** = phải khớp cả 2; viết thành
2 mục riêng thì mọi pod trong ns monitoring, hoặc mọi pod tên prometheus ở bất kỳ ns nào, đều vào được. Cổng 9500
còn là REST API của Longhorn nên mở càng hẹp càng tốt).

```bash
cd ~/devops-tma/task_week2/longhorn
git diff values.yaml
helm upgrade longhorn longhorn/longhorn -n longhorn-system --version 1.13.0 -f values.yaml
kubectl -n longhorn-system get networkpolicy longhorn-manager -o yaml | grep -A12 'kubernetes.io/metadata.name: monitoring'
kubectl -n longhorn-system get pod -l app=longhorn-manager
```
- Bản render mới so với cũ chỉ khác NetworkPolicy này (đã kiểm tra bằng `helm template` + `diff`) → pod Longhorn
  **không** restart (cột AGE giữ nguyên). Volume không bị ảnh hưởng.

**1.2. Áp ServiceMonitor:**
```bash
cd ~/hospital-platform
kubectl apply -f monitoring/targets/longhorn-servicemonitor.yaml
kubectl -n monitoring get servicemonitor longhorn
```
Operator nhận object mới → sinh lại cấu hình Prometheus → Prometheus tự nạp lại (không restart), mất ~1 phút.

**Kiểm tra trên UI:** Status → Target health → tìm `serviceMonitor/monitoring/longhorn/0`: **3/3 up** (cột Last
scrape: thời gian scrape < 1 s).

**PromQL** (gõ ở trang Query):

| Câu hỏi | PromQL | Kỳ vọng |
|---|---|---|
| 3 target sống? | `up{job="longhorn-backend"}` | 3 dòng giá trị 1. `job` = tên Service vì `jobLabel` để trống |
| Trạng thái từng volume | `longhorn_volume_robustness == 1` | Mỗi volume 1 dòng, nhãn `state="healthy"`. Metric này có 1 series cho **mỗi trạng thái** (healthy/degraded/faulted/unknown), trạng thái hiện tại = 1, còn lại = 0 → `== 1` để chỉ giữ trạng thái hiện tại |
| Volume nào không khoẻ? | `longhorn_volume_robustness{state!="healthy"} == 1` | Chỉ còn `odoo-data` với `state="unknown"` (volume detached vì Odoo scale 0, không phải hỏng). Đây sẽ là gốc của alert ở 2e, khi đó phải loại `unknown` |
| Đĩa Longhorn còn cấp được bao nhiêu GiB/node | `(longhorn_node_storage_capacity_bytes - longhorn_node_storage_reservation_bytes - longhorn_node_storage_scheduled_bytes) / 1024^3` | master ~16 (khớp kết quả 2b, công thức `max - reserved - scheduled`) |
| 5 volume dùng đĩa thật nhiều nhất (MiB) | `topk(5, max by (pvc) (longhorn_volume_actual_size_bytes)) / 1024^2` | `max by (pvc)`: mỗi bản sao báo 1 dòng (volume 3 bản sao = 3 dòng), lấy lớn nhất |

**Bẫy:**
- Mỗi `longhorn-manager` chỉ báo những gì **trên node của nó**: volume đang gắn (attached) ở node đó, đĩa của node
  đó. Chỉ scrape 1 pod (ví dụ gọi qua ClusterIP) sẽ thiếu số liệu của 2 node kia.
- Volume **detached** (ví dụ `odoo-data` khi Odoo scale 0) vẫn có series nhưng `state="unknown"`: Longhorn chỉ biết
  độ khoẻ khi volume đang gắn (engine chạy). `count(longhorn_volume_robustness == 1)` = 12 (11 healthy + 1 unknown).
  Alert "volume không khoẻ" viết `state!="healthy"` sẽ báo nhầm volume detached → ở 2e dùng `state=~"degraded|faulted"`.

### 2. PostgreSQL: `PodMonitor`

CNPG đã chạy sẵn exporter trong mỗi pod (cổng tên `metrics` 9187), chỉ thiếu khai báo cho Prometheus.
Xem trước metrics thô của 1 pod (đi qua API server như 2c):
```bash
kubectl -n databases get pod pg-1 -o jsonpath='{range .spec.containers[*].ports[*]}{.name} {.containerPort}{"\n"}{end}'
kubectl get --raw /api/v1/namespaces/databases/pods/pg-1:9187/proxy/metrics | grep -E '^cnpg_collector_up|^cnpg_pg_replication_lag'
```

Đọc `monitoring/targets/cnpg-podmonitor.yaml`: **PodMonitor chọn thẳng pod** theo nhãn (`cnpg.io/cluster: pg`,
`cnpg.io/podRole: instance`), không qua Service. Dùng PodMonitor vì không có Service nào của CNPG mở cổng 9187
cho cả 3 pod (`pg-rw`/`pg-ro`/`pg-r` chỉ có 5432).

Áp:
```bash
kubectl apply -f monitoring/targets/cnpg-podmonitor.yaml
kubectl -n monitoring get podmonitor pg
```
**UI:** Target health → `podMonitor/monitoring/pg/0`: **3/3 up**.

| Câu hỏi | PromQL | Kỳ vọng |
|---|---|---|
| Exporter của 3 pod chạy? | `cnpg_collector_up` | 3 dòng giá trị 1, nhãn `cluster="pg"`. `job` của PodMonitor = `monitoring/pg` (`<namespace>/<tên>`) |
| Pod nào là primary? | `cnpg_pg_replication_in_recovery == 0` | 1 dòng, nhãn `pod` = primary. So với `kubectl -n databases get pod -l cnpg.io/instanceRole=primary` |
| Replica trễ bao nhiêu giây? | `max by (pod) (cnpg_pg_replication_lag)` | ~0 (lab ít ghi). Primary luôn 0 |
| Primary có mấy replica đang stream? | `cnpg_pg_replication_streaming_replicas` | Primary = 2, replica = 0 |
| Dung lượng từng database (MiB) | `max by (datname) (cnpg_pg_database_size_bytes) / 1024^2` | `odoo` ~56, `fineract_default` ~26, các DB khác ~8. Mỗi pod báo 1 bản → `max by` |
| Ai đang kết nối? | `sum by (datname, usename) (cnpg_backends_total)` | Có cả `cnpg_metrics_exporter` (chính exporter đang hỏi DB) |

### 3. MariaDB: bật metrics qua operator

Đọc khối `metrics:` trong `database/cluster-values.yaml` (chú thích đầu khối liệt kê những gì operator sẽ tạo).
So với cấu hình đang chạy chỉ khác khối này:
```bash
cd ~/hospital-platform
git diff database/cluster-values.yaml
```

**3.1. Áp** (đây là lệnh `helm upgrade` đã dùng ở 1e):
```bash
helm upgrade mariadb mariadb-operator/mariadb-cluster --version 26.10.2 -n mariadb \
  -f database/cluster-values.yaml
kubectl get mariadb -n mariadb -w            # chờ READY True, STATUS Running rồi Ctrl+C
```

**3.2. Pod MariaDB không bị restart:**
```bash
kubectl -n mariadb get pod -l app.kubernetes.io/name=mariadb -o wide
```
Cột `RESTARTS` và `AGE` của `mariadb-0..2` giữ nguyên như trước khi upgrade.

**3.3. Những gì operator vừa tạo:**
```bash
kubectl -n mariadb get deploy,svc,servicemonitor | grep metrics
kubectl -n mariadb get pod -o wide | grep metrics
kubectl -n mariadb get users.k8s.mariadb.com,grants.k8s.mariadb.com | grep metrics
kubectl -n mariadb get secret | grep metrics
```
- Deployment/Service/ServiceMonitor `mariadb-metrics`; pod exporter nằm trên `rke2-master`.
- `User`/`Grant`: object của operator; operator chạy `CREATE USER mariadb-metrics` + `GRANT` trong MariaDB.
  Quyền chỉ đọc: `SELECT, PROCESS, REPLICATION CLIENT, REPLICA MONITOR, SLAVE MONITOR`, tối đa 3 kết nối.
- Mật khẩu user nằm trong Secret do operator sinh, không ai phải gõ.

Xem ServiceMonitor operator viết ra, để thấy kiểu multi-target:
```bash
kubectl -n mariadb get servicemonitor mariadb-metrics -o yaml | grep -E 'path:|target:|- mariadb|replacement:|targetLabel:'
```
- 3 endpoint (mỗi pod 1), cùng `path: /probe`, khác `params.target` (`mariadb-N.mariadb-internal...:3306`).
- `relabelings` gắn nhãn `role` = `primary`/`replica`; `metricRelabelings` đổi nhãn `instance` thành tên miền của
  pod và `target` thành tên pod (`mariadb-0`). Khi switchover, operator sửa lại `role` trong object này.

**UI:** Target health → `serviceMonitor/mariadb/mariadb-metrics/0`, `/1`, `/2`: mỗi cái **1/1 up**.

| Câu hỏi | PromQL | Kỳ vọng |
|---|---|---|
| Exporter kết nối được 3 pod? | `mysql_up` | 3 dòng giá trị 1. **Lưu ý:** `up` = Prometheus gọi được exporter; `mysql_up` = exporter đăng nhập được MariaDB. DB chết thì `up` vẫn 1, `mysql_up` = 0 |
| Pod nào là primary? | `mysql_global_variables_read_only == 0` | 1 dòng. Replica có `read_only = 1`. So với nhãn `role` và `kubectl get mariadb -n mariadb` (cột PRIMARY) |
| Replication chạy? | `mysql_slave_status_slave_io_running` và `mysql_slave_status_slave_sql_running` | 2 dòng mỗi câu (chỉ replica có), giá trị 1 |
| Replica trễ bao nhiêu giây? | `mysql_slave_status_seconds_behind_master` | 0 |
| Số truy vấn/giây | `sum by (target) (rate(mysql_global_status_queries[5m]))` | Primary cao nhất (OpenEMR + operator) |
| Số kết nối đang mở | `mysql_global_status_threads_connected` | |

**Bẫy:** primary **không có** series `mysql_slave_status_*` (không chép từ ai). Alert kiểu
`mysql_slave_status_slave_io_running == 0` không bao giờ thấy "thiếu replica": replica chết thì series biến mất chứ
không thành 0. Ở 2e sẽ dùng `mysql_up` + `count(...)` để bắt trường hợp này.

### 4. OpenEMR: blackbox exporter + `Probe`

**4.1. Đọc chart** (giống 2b):
```bash
helm show chart oci://ghcr.io/prometheus-community/charts/prometheus-blackbox-exporter --version 12.2.0
helm show values oci://ghcr.io/prometheus-community/charts/prometheus-blackbox-exporter --version 12.2.0 | less
```
Đọc `monitoring/blackbox-values.yaml`. Chính là **module**: công thức kiểm tra có tên. Module `openemr_ready` =
HTTP GET, bắt buộc mã 200 **và** body khớp cả 2 regex `"status":"ready"`, `"database":true`.

**4.2. Cài:**
```bash
cd ~/hospital-platform
helm install blackbox oci://ghcr.io/prometheus-community/charts/prometheus-blackbox-exporter --version 12.2.0 \
  -n monitoring -f monitoring/blackbox-values.yaml
kubectl -n monitoring get pod -l app.kubernetes.io/instance=blackbox -o wide
```
Pod `blackbox-...` `1/1 Running` trên `rke2-master`.

**4.3. Tự gọi thử blackbox** trước khi giao cho Prometheus. Đây chính là request Prometheus sẽ gửi:
```bash
kubectl get --raw "/api/v1/namespaces/monitoring/services/blackbox:9115/proxy/probe?module=openemr_ready&target=http://openemr.openemr.svc/meta/health/readyz" \
  | grep -E '^probe_(success|http_status_code|duration_seconds) '
```
- Đặt URL trong dấu `"` vì có `&` (không có `"` thì shell hiểu `&` là chạy nền).
- Kỳ vọng: `probe_success 1`, `probe_http_status_code 200`.

Thử 1 lần **hỏng có chủ đích**, dùng module `openemr_ready` cho URL `livez` (body không có `"ready"`) và thêm
`debug=true` để xem blackbox giải thích:
```bash
kubectl get --raw "/api/v1/namespaces/monitoring/services/blackbox:9115/proxy/probe?module=openemr_ready&target=http://openemr.openemr.svc/meta/health/livez&debug=true" \
  | grep -iE 'regexp|probe_success|status code'
```
Kỳ vọng: dòng log `Body did not match regular expression`, `probe_success 0`, dù mã HTTP vẫn 200. Đây là lý do
không dùng module `http_2xx` mặc định.

**4.4. Áp Probe:**
```bash
kubectl apply -f monitoring/targets/openemr-probe.yaml
kubectl -n monitoring get probe
```
**UI:** Target health → `probe/monitoring/openemr-ready` và `openemr-live`: mỗi cái 1/1 up. Cột Endpoint hiện
`http://blackbox.monitoring.svc:9115/probe?module=...&target=...`: Prometheus gọi blackbox, không gọi OpenEMR.

| Câu hỏi | PromQL | Kỳ vọng |
|---|---|---|
| OpenEMR sống + DB OK? | `probe_success{app="openemr"}` | 2 dòng (`job` = `openemr-ready`, `openemr-live`), giá trị 1 |
| Trả lời mất bao lâu? | `probe_duration_seconds{app="openemr"}` | Vài chục ms (đo 24/12: readyz 36 ms, livez 6 ms) |
| Mã HTTP | `probe_http_status_code{app="openemr"}` | 200 |
| `up` khác `probe_success` | `up{job=~"openemr-.*"}` | `up` = Prometheus gọi được **blackbox**. OpenEMR chết thì `up` vẫn 1, chỉ `probe_success` = 0 |

**4.5. Thử OpenEMR ngừng (tuỳ chọn, mất OpenEMR ~2 phút):**
```bash
date -u +%T; kubectl -n openemr scale deployment openemr --replicas 0
# chờ ~1 phút, xem probe_success ở trang Query (Graph, khoảng 15m)
date -u +%T; kubectl -n openemr scale deployment openemr --replicas 1
kubectl -n openemr rollout status deployment openemr
```
- `scale --replicas 0`: xoá pod nhưng giữ Deployment/PVC; `--replicas 1` tạo lại pod.
- Kỳ vọng: cả 2 probe về 0 trong ≤ 15 s sau khi pod bị xoá (lần probe kế tiếp), lên lại 1 khi pod Ready.
  Ghi lại 2 mốc giờ vào bảng kết quả. Port-forward vào OpenEMR (nếu đang mở) sẽ chết, chạy lại.

### 5. Tổng kết

Đếm target theo job, xem lần nữa không còn target nào down:
```bash
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/targets?state=active' \
  | jq -r '.data.activeTargets[] | "\(.health) \(.labels.job)"' | sort | uniq -c
```
Kỳ vọng: 28 target cũ + Longhorn 3 + pg 3 + MariaDB 3 + 2 probe + blackbox tự giám sát 1 = **40**, tất cả `up`.

Số series sau khi thêm (so với ~90k ở 2b), trang Query: `prometheus_tsdb_head_series`.

Tài nguyên trên master:
```bash
kubectl describe node rke2-master | grep -A8 'Allocated resources'
```

### Kết quả (24/12)

| Hạng mục | Kết quả |
|---|---|
| Target mới (Longhorn / pg / MariaDB / probe) | Longhorn 3 (lần đầu 0/3 do NetworkPolicy, mục 1.1 → 3/3 sau `helm upgrade longhorn` revision 5), pg 3, MariaDB 3, probe 2, blackbox 1 |
| Tổng target up | **40/40** |
| Primary MariaDB theo `read_only == 0` / theo operator | `mariadb-0` / `mariadb-0` (nhãn `role="primary"` cũng khớp). 2 replica: IO running 1, trễ 0 s, `master_host` = mariadb-0 |
| Primary pg theo `in_recovery == 0` / theo `kubectl` | `pg-2` / `pg-2`; `streaming_replicas` = 2. DB lớn nhất `odoo` 57 MiB, `fineract_default` 26 MiB |
| Pod MariaDB có restart khi bật metrics không | Không (helm revision 6 lúc 04:13; RESTARTS 0, AGE giữ nguyên). Exporter `mariadb-metrics` 1 pod trên master |
| Thử OpenEMR ngừng: `probe_success` về 0 lúc / lên lại 1 lúc | live 0 lúc 04:42:35, ready 04:42:50 → pod mới tạo 04:51:01, Ready 04:51:23 → live 1 lúc 04:51:35, ready 04:51:50 (≤ 1 chu kỳ probe 15 s mỗi chiều) |
| Series trước → sau | ~90k → ~103k |
| CPU request master | 1375m → 1395m (69%); RAM request 5176Mi (66%) |

### Gỡ (nếu cần)

```bash
kubectl delete -f monitoring/targets/
helm uninstall blackbox -n monitoring
# MariaDB: đặt metrics.enabled: false rồi helm upgrade. ServiceMonitor do operator tạo
# KHÔNG tự xoá khi tắt metrics (tài liệu operator) → xoá tay:
kubectl -n mariadb delete servicemonitor mariadb-metrics
```

### Commit

Repo devops-lab (values Longhorn, mục 1.1):
```bash
cd ~/devops-tma
git add task_week2/longhorn/values.yaml
git commit -m "Allow Prometheus to scrape Longhorn metrics"
git push
```

Repo hospital-platform:
```bash
cd ~/hospital-platform
git add database/cluster-values.yaml monitoring/blackbox-values.yaml monitoring/targets/ README.md docs/02-monitoring.md
git commit -m "Add DB, storage and OpenEMR scrape targets"   # gồm cả bảng kết quả 2c
git push
```

---

## 2e. Cảnh báo: `PrometheusRule` + Alertmanager gửi Slack

Mục tiêu: khi OpenEMR, MariaDB, PostgreSQL hoặc Longhorn gặp sự cố, **có tin nhắn Slack** (và tin "đã hết" khi
khoẻ lại), không phải ngồi nhìn dashboard. Tới cuối 2d, Prometheus đã có số liệu nhưng:
- chưa có rule nào cho app của mình (chart chỉ có rule cho Kubernetes/node);
- Alertmanager gửi mọi alert vào receiver `"null"` = vứt đi.

```mermaid
flowchart LR
    subgraph Prometheus
        R["PrometheusRule hospital-alerts<br/>17 rule, tính mỗi 30 s"]
        D["Rule có sẵn của chart<br/>(node, pod, Kubernetes)"]
    end
    R -- "alert firing / resolved" --> AM
    D --> AM
    subgraph AM["Alertmanager"]
        direction TB
        G["Gom nhóm, chờ, lặp lại<br/>(group_wait, repeat_interval)"]
        I["Inhibit: ẩn alert thừa"]
        RT{"Route theo nhãn severity"}
        G --> I --> RT
    end
    RT -- "warning, critical" --> S["Slack<br/>(webhook trong Secret)"]
    RT -- "info, none" --> N["null (bỏ)"]
```

**Ai làm gì:**

| Thành phần | Việc | Ở đâu |
|---|---|---|
| Prometheus | Tính `expr` của rule; đúng liên tục đủ `for` → gửi alert sang Alertmanager | `PrometheusRule` (`monitoring/alerting/rules.yaml`) |
| Alertmanager | **Không tính toán gì**. Nhận alert → gom nhóm → ẩn alert thừa → chọn nơi gửi → gửi lại nếu còn firing → gửi "resolved" | Cấu hình chart + `AlertmanagerConfig` (`monitoring/alerting/slack.yaml`) |
| Prometheus Operator | Đọc 2 loại object trên → sinh file cấu hình thật cho Prometheus/Alertmanager → 2 bên tự nạp lại | (đã chạy từ 2b) |

**Vòng đời 1 alert:** `inactive` (expr rỗng) → `pending` (expr có kết quả, chưa đủ `for`) → `firing` (đủ `for`,
gửi sang Alertmanager) → `inactive` khi expr rỗng lại (Alertmanager gửi tin **resolved**).

### Các quyết định

| # | Quyết định | Vì sao |
|---|---|---|
| 1 | 1 file rule tự viết cho stack hospital (17 rule), **không** lặp lại rule chart đã có | Chart đã có: node NotReady, pod CrashLoop, `TargetDown`, đĩa node sắp đầy, PVC sắp đầy... (`kubectl -n monitoring get prometheusrule`). Rule CNPG có sẵn trong chart `cnpg/cluster` cũng không bật để mọi rule nằm 1 chỗ, viết theo đúng bẫy đã gặp |
| 2 | Chỉ `warning` + `critical` lên Slack; `info` và `none` bỏ | `info` (ví dụ `CPUThrottlingHigh`) không cần ai làm gì ngay → đọc trên UI khi rảnh. Kênh Slack ồn = mọi người tắt thông báo = mất tác dụng |
| 3 | Route khai báo bằng `AlertmanagerConfig` (CRD), không sửa `alertmanager.config` trong values chart | Thêm/sửa route = `kubectl apply`, không cần `helm upgrade`. Đúng lựa chọn đã chốt ở plan |
| 4 | `alertmanagerConfigMatcherStrategy: None` (sửa `kps-values.yaml`) | Mặc định `OnNamespace`: operator tự thêm điều kiện `namespace="monitoring"` (ns của object) vào route → chỉ nhận alert có nhãn `namespace=monitoring`, **mất** hết alert của `mariadb`, `databases`, `openemr`... |
| 5 | URL webhook chỉ nằm trong Secret `slack-webhook`, nhập bằng `read -s` | Ai có URL là post được vào kênh. Repo public. Không để URL trong file, lịch sử shell hay tham số lệnh |
| 6 | Gom nhóm theo `alertname` + `namespace`, nhắc lại mỗi 4 h | Tắt 1 node = nhiều alert cùng tên (3 volume faulted...) → 1 tin thay vì 3. 4 h: đủ nhắc, không spam |
| 7 | `OpenEMRDown` ẩn (inhibit) `OpenEMRNotReady` | App chết hẳn thì "not ready" chẳng nói thêm gì. Còn lại `NotReady` một mình = app sống nhưng DB/đĩa hỏng → biết ngay chỗ hỏng |
| 8 | Nâng CPU limit `mysqld-exporter` 100m → 300m trước khi nối Slack | Exporter bị bóp CPU ~28% chu kỳ (alert `CPUThrottlingHigh`, info) vì mỗi lần scrape mở 3 kết nối cùng lúc. Cùng cách sửa như sidecar Grafana ở 2c. Dọn nhiễu trước khi bật kênh |

### Các rule

File `monitoring/alerting/rules.yaml`. Mọi `expr` đều mô tả **trạng thái xấu**: có kết quả = có alert, rỗng =
khoẻ. Đã chạy thử từng `expr` trên cluster khoẻ (28/12): **cả 17 đều rỗng**.

| Nhóm | Alert | `expr` (rút gọn) | `for` | Mức |
|---|---|---|---|---|
| openemr | `OpenEMRDown` | `probe_success{job="openemr-live"} == 0` | 1m | critical |
| | `OpenEMRNotReady` | `probe_success{job="openemr-ready"} == 0` | 2m | critical |
| | `OpenEMRProbeMissing` | `absent(probe_success{job="openemr-ready"})` | 5m | warning |
| mariadb | `MariaDBDown` | `mysql_up == 0` | 1m | critical |
| | `MariaDBExporterDown` | `absent(up{job="mariadb-metrics"} == 1)` | 5m | warning |
| | `MariaDBNoPrimary` | `absent(mysql_global_variables_read_only == 0)` | 2m | critical |
| | `MariaDBMultiplePrimaries` | `count(mysql_global_variables_read_only == 0) > 1` | 1m | critical |
| | `MariaDBReplicationBroken` | `slave_io_running == 0 or slave_sql_running == 0` | 2m | warning |
| | `MariaDBReplicasMissing` | `(count(slave_sql_running == 1) or vector(0)) < 2` | 5m | warning |
| | `MariaDBReplicationLag` | `seconds_behind_master > 30` | 5m | warning |
| postgresql | `PostgresInstanceDown` | `cnpg_collector_up == 0` | 1m | critical |
| | `PostgresInstancesMissing` | `(count(cnpg_collector_up == 1) or vector(0)) < 3` | 5m | warning |
| | `PostgresNoPrimary` | `absent(cnpg_pg_replication_in_recovery == 0)` | 2m | critical |
| | `PostgresReplicationLag` | `cnpg_pg_replication_lag > 30` | 5m | warning |
| longhorn | `LonghornVolumeDegraded` | `longhorn_volume_robustness{state="degraded"} == 1` | 15m | warning |
| | `LonghornVolumeFaulted` | `longhorn_volume_robustness{state="faulted"} == 1` | 2m | critical |
| | `LonghornNodeStorageLow` | `(capacity - reservation - scheduled) / 1024^3 < 2` | 10m | warning |

**3 kỹ thuật PromQL cho alert** (đều từ bẫy ở 2d):

| Vấn đề | Ví dụ | Cách viết |
|---|---|---|
| Thành viên **biến mất** (pod chết → series mất) thì `x == 0` không bao giờ đúng | Replica MariaDB chết: series `mysql_slave_status_*` của nó mất luôn | Đếm cái **còn sống** rồi so: `count(x == 1) < 2`. Nhưng đếm 0 phần tử trả về **rỗng** chứ không phải 0 → thêm `or vector(0)` |
| Cần báo khi **không có** cái gì đó | Không pod MariaDB nào `read_only = 0` = không ai nhận ghi (đúng cảnh bài 4 của 1e) | `absent(expr)`: trả về 1 khi `expr` rỗng, rỗng khi `expr` có kết quả |
| Giá trị bình thường cũng "không khoẻ" | Volume detached có `state="unknown"` | Chỉ liệt kê trạng thái xấu thật: `state="degraded"`, `state="faulted"`, không dùng `state!="healthy"` |

`for` khác nhau theo mức tự lành: Longhorn tự dựng lại bản sao (vài phút) → `degraded` chờ 15m; không có primary
thì OpenEMR không ghi được → chờ 2m.

`absent(...)` và `count(...)` trả về series **không có nhãn** → rule tự gắn `labels: namespace: ...` để Alertmanager
gom nhóm và tin Slack ghi đúng namespace. Probe nằm ở ns `monitoring` nên rule OpenEMR ghi đè `namespace: openemr`.

### 0. Chuẩn bị

```bash
cd ~/hospital-platform
git status
kubectl get nodes
kubectl get mariadb -n mariadb
kubectl -n openemr get pod
```
Mở Prometheus (19090) và Alertmanager (19093), mỗi lệnh 1 terminal, giữ chạy:
```bash
kubectl -n monitoring port-forward svc/kps-prometheus 19090:9090
kubectl -n monitoring port-forward svc/kps-alertmanager 19093:9093
```
Trang Prometheus → **Alerts**: hiện chỉ có `Watchdog` firing, `InfoInhibitor` firing và
`CPUThrottlingHigh` (exporter MariaDB, info) pending/firing.

- `Watchdog`: luôn firing để chứng minh đường Prometheus → Alertmanager còn sống (hệ thống ngoài báo động khi
  **không** nhận được nó nữa). Chart gửi nó vào `"null"`.
- `InfoInhibitor`: firing khi trong 1 namespace có alert `info` mà không có `warning`/`critical` → dùng để ẩn
  alert `info`. Mức `none`, không bao giờ gửi đi.

### 1. Dọn nhiễu: CPU limit của exporter MariaDB

Đo mức bị bóp (cùng câu như 2c, gom theo pod):
```promql
sum by (pod) (rate(container_cpu_cfs_throttled_periods_total{namespace="mariadb",container="exporter"}[30m]))
/ sum by (pod) (rate(container_cpu_cfs_periods_total{namespace="mariadb",container="exporter"}[30m]))
```
Đo 28/12: **0.28** (ngưỡng alert 0.25), trong khi CPU dùng trung bình chỉ ~2m.

`database/cluster-values.yaml`: `metrics.exporter.resources.limits.cpu` 100m → 300m. Áp:
```bash
git diff database/cluster-values.yaml
helm upgrade mariadb mariadb-operator/mariadb-cluster --version 26.10.2 -n mariadb \
  -f database/cluster-values.yaml
kubectl -n mariadb get pod -o wide
```
Chỉ pod `mariadb-metrics-...` được tạo lại (AGE mới); `mariadb-0..2` giữ nguyên AGE, RESTARTS. Sau ~15–30 phút
chạy lại câu đo: xuống dưới 0.25, `CPUThrottlingHigh` biến khỏi trang Alerts.

### 2. Nạp rule

Đọc `monitoring/alerting/rules.yaml` (chú thích đầu file giải thích `expr`, `for`, `labels`, `annotations`).

**2.1. Kiểm tra cú pháp bằng `promtool`** (có sẵn trong pod Prometheus) trước khi apply:
```bash
python3 -c "import yaml; d=yaml.safe_load(open('monitoring/alerting/rules.yaml')); print(yaml.safe_dump({'groups': d['spec']['groups']}))" \
  | kubectl -n monitoring exec -i prometheus-kps-prometheus-0 -c prometheus -- promtool check rules /dev/stdin
```
- `promtool check rules`: kiểm tra file rule của Prometheus (PromQL đúng cú pháp, template annotation đúng).
- File của mình là object Kubernetes; `promtool` cần file rule gốc (chỉ có khoá `groups:`) → đoạn `python3` bóc
  `spec.groups` ra.
- `kubectl exec -i ... /dev/stdin`: đưa nội dung qua stdin vào lệnh trong pod, không cần chép file vào pod.
- Kỳ vọng: `SUCCESS: 17 rules found`.

(Lớp kiểm tra thứ 2: lúc `kubectl apply`, admission webhook của operator từ chối rule sai PromQL.)

**2.2. Apply:**
```bash
kubectl apply -f monitoring/alerting/rules.yaml
kubectl -n monitoring get prometheusrule hospital-alerts
```
Operator chuyển object thành file rule trong ConfigMap `prometheus-kps-prometheus-rulefiles-0`, sidecar
`config-reloader` báo Prometheus nạp lại (~1 phút).

**2.3. Kiểm tra:**
```bash
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/rules?type=alert' \
  | jq -r '.data.groups[] | select(.name|test("openemr|mariadb|postgresql|longhorn")) | "\(.name): \(.rules|length) rule, \([.rules[].state]|unique)"'
```
Kỳ vọng: `openemr: 3`, `mariadb: 7`, `postgresql: 4`, `longhorn: 3`, mọi state `inactive`. Nếu chạy ngay sau
`apply` mà thấy `["unknown"]`: nhóm đó **chưa được tính lần nào** (operator cần ~1 phút để nạp rule vào Prometheus,
rồi mỗi nhóm tự chờ tới lượt trong chu kỳ 30 s). Đợi 1 phút chạy lại là thành `inactive`. Trên UI: trang
**Alerts** → bộ lọc `inactive` → thấy 4 nhóm mới; bấm 1 rule để xem `expr`, `for`, `labels`.

### 3. Tạo Slack incoming webhook

**3.1. Trên Slack** (trình duyệt, đăng nhập workspace của bạn):
1. Tạo channel nhận cảnh báo, ví dụ `#alerts-lab`.
2. Mở `https://api.slack.com/apps` → **Create New App** → **From scratch** → tên `Alertmanager lab`, chọn workspace.
3. Menu trái **Incoming Webhooks** → bật **Activate Incoming Webhooks**.
4. **Add New Webhook** (cuối trang) → chọn channel `#alerts-lab` → **Allow**.
5. Bấm **Copy** URL dạng `https://hooks.slack.com/services/T.../B.../...`. **Không** dán URL vào file, chat, commit.

**3.2. Lưu vào Secret** (bastion):
```bash
read -rs -p "Slack webhook URL: " SLACK_URL; echo
echo "${#SLACK_URL} ký tự, bắt đầu: $(printf '%s' "$SLACK_URL" | cut -c1-33)"
printf '%s' "$SLACK_URL" | LC_ALL=C tr -d 'A-Za-z0-9:/._-' | od -c
curl -sS -X POST -H 'Content-type: application/json' --data '{"text":"Test từ bastion (2e)"}' "$SLACK_URL"; echo
printf '%s' "$SLACK_URL" | kubectl -n monitoring create secret generic slack-webhook --from-file=url=/dev/stdin
unset SLACK_URL
kubectl -n monitoring get secret slack-webhook
```
- `read -rs -p`: hỏi và đọc vào biến; `-s` không hiện chữ khi dán, `-r` giữ nguyên ký tự `\`. Không vào lịch sử
  shell (khác với gõ thẳng URL trong lệnh). Chạy **từng dòng**: dán cả khối thì `read` nuốt luôn dòng kế tiếp.
- 2 dòng kiểm tra (không in phần bí mật): dòng 1 in độ dài (~77-81) + 33 ký tự đầu (phải là
  `https://hooks.slack.com/services/`). Dòng 2 xoá mọi ký tự hợp lệ của URL rồi in phần còn lại bằng `od -c`
  (in từng byte, `\r` = Enter kiểu Windows, `   ` = dấu cách). Đúng thì chỉ in `0000000`. Biến rỗng, có dấu cách
  hay `\r` → `curl: (3) URL rejected: Malformed input to a URL function` → chạy lại `read`.
- `curl ... "$SLACK_URL"`: gửi thử 1 tin. Slack trả `ok` và channel có tin nhắn. Sai URL → `invalid_token` hoặc
  `no_service`.
- `printf '%s' ... | --from-file=url=/dev/stdin`: tạo Secret từ stdin. Không dùng `--from-literal=url=$SLACK_URL`
  (URL hiện trong danh sách tiến trình `ps`), không dùng `echo`/`<<<` (thêm ký tự xuống dòng vào cuối URL → Slack
  báo lỗi).
- `unset`: xoá biến khỏi shell.

### 4. Đổi cách operator ghép `AlertmanagerConfig`

`monitoring/kps-values.yaml`: thêm `alertmanagerConfigMatcherStrategy: {type: None}` (đọc chú thích trong file).
```bash
git diff monitoring/kps-values.yaml
helm upgrade kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 \
  -n monitoring -f monitoring/kps-values.yaml
kubectl -n monitoring get alertmanager kps-alertmanager -o jsonpath='{.spec.alertmanagerConfigMatcherStrategy}'; echo
```
Kỳ vọng `{"type":"None"}`. Helm lên revision 3.

### 5. Nối Slack: `AlertmanagerConfig`

Đọc `monitoring/alerting/slack.yaml`: `route` (chỉ `severity` = warning/critical, gom nhóm), `receivers`
(Slack, URL lấy từ Secret, mẫu tin nhắn), `inhibitRules`.

Mẫu tin nhắn là **Go template**, dữ liệu là 1 nhóm alert: `.Status` (`firing`/`resolved`), `.Alerts` (danh sách),
`.CommonLabels` (nhãn chung của cả nhóm). `{{ range .Alerts }}...{{ end }}` = lặp từng alert.

```bash
kubectl apply -f monitoring/alerting/slack.yaml
kubectl -n monitoring get alertmanagerconfig slack
```
Secret phải có **trước**: thiếu Secret thì operator bỏ qua cả object (log operator báo lỗi), không có route Slack.

**Xem cấu hình Alertmanager operator sinh ra** (lọc bỏ dòng chứa URL webhook, vì operator chép URL vào đây):
```bash
kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated -o jsonpath='{.data.alertmanager\.yaml\.gz}' \
  | base64 -d | gunzip | grep -v -i 'api_url'
```
Kỳ vọng:
- dưới `route.routes` có route mới: `receiver: monitoring/slack/slack` (tên = `<ns>/<object>/<receiver>`),
  `matchers: severity=~"warning|critical"`, **không** có `namespace="monitoring"` (nhờ bước 4);
- `receivers` có `monitoring/slack/slack` với `slack_configs`;
- `inhibit_rules` thêm luật OpenEMRDown → OpenEMRNotReady.

Alertmanager nạp được không:
```promql
alertmanager_config_last_reload_successful
```
Phải = 1. Trang Alertmanager (19093) → **Status** → mục Config hiện cấu hình đang chạy.

### 6. Thử đường gửi bằng alert giả (`amtool`)

`amtool` = công cụ dòng lệnh của Alertmanager, có sẵn trong pod. Gửi thẳng 1 alert vào Alertmanager (bỏ qua
Prometheus) để thử route + Slack:
```bash
kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- \
  amtool alert add alertname=SlackTest severity=warning namespace=monitoring \
  --annotation=summary="Test alert from amtool" --annotation=description="Step 2e, route check" \
  --alertmanager.url=http://localhost:9093
kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- \
  amtool alert query --alertmanager.url=http://localhost:9093
```
- Sau ~30 s (`groupWait`): tin `[FIRING:1] SlackTest` màu vàng trong channel.
- Alert thêm bằng tay không có giờ kết thúc → Alertmanager coi là hết sau `resolve_timeout` (5 phút) → tin
  `[RESOLVED] SlackTest` màu xanh (gửi ở lần `groupInterval` kế tiếp, tối đa thêm 5 phút).
- Thử thêm 1 alert `severity=info`: **không** có tin Slack (route chỉ nhận warning/critical).

### 7. Thử sự cố thật: OpenEMR ngừng (mất OpenEMR ~3 phút)

```bash
date -u +%T; kubectl -n openemr scale deployment openemr --replicas 0
```
Theo dõi trang Prometheus → Alerts: `OpenEMRDown` `pending` (≤ 15 s, lần probe kế) → `firing` sau 1 phút.
`OpenEMRNotReady` pending → firing sau 2 phút. Trang Alertmanager (19093): `OpenEMRDown` hiện, `OpenEMRNotReady`
**không** hiện (bật bộ lọc **Inhibited** mới thấy) → Slack chỉ nhận 1 tin `[FIRING:1] OpenEMRDown` màu đỏ.

Khi đã có tin Slack:
```bash
date -u +%T; kubectl -n openemr scale deployment openemr --replicas 1
kubectl -n openemr rollout status deployment openemr
```
Kỳ vọng: probe về 1 → alert về `inactive` → tin `[RESOLVED] OpenEMRDown` màu xanh (chờ tối đa `groupInterval`
5 phút sau khi hết).

Ghi các mốc giờ vào bảng kết quả: scale 0 → firing (Prometheus) → tin Slack → scale 1 → resolved.

### 8. Thử thêm các rule khác (tuỳ chọn; đã chạy 8a)

Mỗi bài: gây lỗi → chờ (cột "Chờ" = `for` + chu kỳ tính rule) → xem tin Slack → khôi phục → tin RESOLVED. Làm
**từng bài một**, khôi phục xong mới sang bài sau. Không bài nào làm mất dữ liệu. Trước khi làm, xem primary hiện tại
(lệnh dưới giả sử MariaDB primary = `mariadb-0`, Postgres primary = `pg-2`; nếu khác thì đổi tên pod sang 1 replica):
```bash
kubectl -n mariadb get mariadb mariadb -o jsonpath='{.status.currentPrimary}{"\n"}'
kubectl -n databases get cluster pg -o jsonpath='{.status.currentPrimary}{"\n"}'
```

| Bài | Rule kỳ vọng (severity) | Gây lỗi | Chờ | Khôi phục |
|---|---|---|---|---|
| 8a | `MariaDBReplicationBroken` (warning), sau đó `MariaDBReplicasMissing` (warning) | Dừng chép trên replica `mariadb-1` | ~2-3 m / ~5-6 m | `START SLAVE` |
| 8b | `PostgresInstanceDown` (critical), sau đó `PostgresInstancesMissing` (warning) | Fence replica `pg-3` (Postgres dừng, pod vẫn chạy) | ~1-2 m / ~5-6 m | Bỏ fence |
| 8c | `LonghornVolumeDegraded` (warning) | Đòi volume `openemr-sites` 4 bản sao trên 3 node | ~15-16 m | Trả về 3 |
| 8d | `OpenEMRProbeMissing` (warning) | Xoá 2 `Probe` của OpenEMR | ~10 m | Apply lại file probe |

**8a. Dừng chép trên 1 replica MariaDB:**
```bash
kubectl -n mariadb exec mariadb-1 -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "STOP SLAVE"'
# chờ tin Slack, rồi khôi phục:
kubectl -n mariadb exec mariadb-1 -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "START SLAVE"'
kubectl -n mariadb exec mariadb-1 -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "SHOW SLAVE STATUS\G"' | grep -E 'Running:|Behind'
```
- `STOP SLAVE`: dừng cả 2 luồng chép (IO: kéo binlog từ primary; SQL: chạy lại binlog đó) → `slave_io_running` và
  `slave_sql_running` = 0. Primary vẫn ghi bình thường, OpenEMR không ảnh hưởng.
- `$MARIADB_ROOT_PASSWORD` trong nháy đơn → đọc **trong container**, không lộ trên bastion (như 1c).
- Pod `mariadb-1` sẽ **NotReady** (agent readiness kiểm tra luồng chép) → bình thường.
- **Khôi phục trong vòng 30 phút**: quá `errorDurationThreshold` 30m, operator coi replica hỏng và dựng lại từ
  backup (mất thời gian, không mất dữ liệu).
- Nếu operator tự `START SLAVE` lại trước 2 phút thì không có alert. Đó cũng là kết quả, ghi vào bảng.
- Khôi phục đúng: 2 dòng `Running: Yes`, `Seconds_Behind_Master: 0`.

**8b. Fence 1 replica Postgres:**
```bash
kubectl cnpg fencing on pg 3 -n databases
kubectl -n databases get cluster pg -o jsonpath='{.metadata.annotations.cnpg\.io/fencedInstances}{"\n"}'   # phải ra ["pg-3"]
kubectl -n databases get pod -l cnpg.io/cluster=pg
# chờ tin Slack, rồi khôi phục:
kubectl cnpg fencing off pg 3 -n databases
kubectl cnpg status pg -n databases | head -30
```
- `fencing on pg 3`: số `3` = số thứ tự instance (pod `pg-3`). CNPG dừng Postgres trong pod `pg-3` nhưng **giữ pod và PVC** (dùng khi cần điều tra 1 instance mà không
  để operator dựng lại nó). Thực chất là thêm annotation `cnpg.io/fencedInstances` vào object `Cluster`.
- Exporter trong pod vẫn chạy nhưng không nối được Postgres → `cnpg_collector_up` = 0 → `PostgresInstanceDown`.
  Instance lỗi không còn `== 1` → đếm còn 2 < 3 → `PostgresInstancesMissing`.
- Odoo/Fineract dùng `pg-rw` (primary `pg-2`) → không ảnh hưởng.
- Khôi phục đúng: 3 pod `1/1`, status có 2 replica `streaming`.

**8c. Volume Longhorn degraded:**
```bash
V=$(kubectl -n openemr get pvc openemr-sites -o jsonpath='{.spec.volumeName}'); echo "$V"
kubectl -n longhorn-system patch volumes.longhorn.io "$V" --type merge -p '{"spec":{"numberOfReplicas":4}}'
kubectl -n longhorn-system get volumes.longhorn.io "$V" -o jsonpath='{.status.robustness}{"\n"}'
# chờ tin Slack (~15 phút), rồi khôi phục:
kubectl -n longhorn-system patch volumes.longhorn.io "$V" --type merge -p '{"spec":{"numberOfReplicas":3}}'
kubectl -n longhorn-system get volumes.longhorn.io "$V" -o jsonpath='{.status.robustness}{"\n"}'
```
- `spec.volumeName` của PVC = tên volume Longhorn (`pvc-...`).
- Đòi 4 bản sao, nhưng setting `replica-soft-anti-affinity` = `false` (mặc định: 2 bản sao không được nằm cùng
  node) → bản thứ 4 không có chỗ → volume `degraded` mãi, dù 3 bản sao cũ vẫn khoẻ. An toàn hơn xoá 1 bản sao thật.
- Rule có `for: 15m` (rebuild bình thường mất vài phút, không muốn báo). Muốn nhanh thì làm bài này song song với 8d.
- Khôi phục đúng: `robustness` về `healthy`.

**8d. Mất probe OpenEMR:**
```bash
kubectl -n monitoring delete probe openemr-live openemr-ready
# chờ tin Slack (~10 phút), rồi khôi phục:
kubectl apply -f monitoring/targets/openemr-probe.yaml
```
- Xoá `Probe` → Prometheus ngừng probe → series `probe_success` **không có giá trị mới**. Prometheus vẫn coi giá trị
  cũ là còn hiệu lực thêm 5 phút (staleness) rồi mới coi là mất → `absent()` đúng → thêm `for` 5 m = ~10 phút.
- Bài này cho thấy vì sao cần rule `absent()`: không có nó thì mất giám sát OpenEMR mà **không ai biết**
  (`OpenEMRDown` dựa trên `probe_success == 0`, không có series thì không bao giờ bắn).

**Không thử được an toàn** (ghi để biết): `MariaDBNoPrimary`/`PostgresNoPrimary` (xoá pod primary thì failover
thường xong trước 2 phút → không bắn; muốn thấy phải chạy lại bài 4 của 1e, sẽ làm ở 2f), `MariaDBMultiplePrimaries`
(split-brain), `MariaDBDown` (tắt mysqld = pod chết), `*ReplicationLag` (cần ghi rất nhiều), `LonghornVolumeFaulted`
(mất hết bản sao), `LonghornNodeStorageLow` (phải lấp đầy đĩa).

### Kết quả

| Hạng mục | Kết quả |
|---|---|
| Exporter MariaDB throttle trước → sau | 0.28 → 0 (`helm upgrade mariadb` revision 7); `CPUThrottlingHigh` của exporter hết |
| Rule nạp được (promtool / API) | promtool `SUCCESS: 17 rules`; API: openemr 3, mariadb 7, postgresql 4, longhorn 3, tất cả `inactive`/`ok` (ngay sau apply 3 nhóm `unknown` = chưa tính lần nào, ~30 s sau hết) |
| Cấu hình Alertmanager sinh ra | `helm upgrade kps` revision 3; route `monitoring/slack/slack` chỉ có matcher `severity=~"warning\|critical"` (không có `namespace`); `alertmanager_config_last_reload_successful` = 1 |
| Tin test từ `curl` / `amtool` (firing, resolved) | `curl` → `ok`; `SlackTest` firing 04:46:27, resolved 04:51:27 (đúng `resolve_timeout` 5 m) |
| Alert `info` có lên Slack không | Không (`CPUThrottlingHigh` info vẫn có trên UI, Slack không nhận) |
| Thử OpenEMR: scale 0 → `OpenEMRDown` firing → tin Slack → resolved | probe 0 lúc 04:49:30 → pending 04:49:45 → firing 04:50:45 (`for` 1 m) → tin Slack đỏ; scale 1 → probe 1 lúc 04:53:00 → tin RESOLVED xanh (resolved 04:52:40) |
| `OpenEMRNotReady` bị inhibit | Có: firing trong Prometheus 04:51:45-04:52:30 nhưng không có tin Slack. Alertmanager đếm 4 tin Slack (SlackTest + OpenEMRDown, mỗi cái firing + resolved), 0 lỗi |
| 8a MariaDB `STOP SLAVE` trên `mariadb-1` | Dừng 07:36:42 → `MariaDBReplicationBroken` pending 07:36:57, firing 07:38:57 (tin vàng) → `MariaDBReplicasMissing` firing 07:41:57 → `START SLAVE` ~07:43 → cả 2 resolved. Operator **không** tự `START SLAVE`; pod không restart; Slack tổng 8 tin, 0 lỗi |
| 8b, 8c, 8d | Không chạy (tuỳ chọn) |

### Gỡ (nếu cần)

```bash
kubectl delete -f monitoring/alerting/slack.yaml      # hết gửi Slack, alert vẫn hiện trên UI
kubectl delete -f monitoring/alerting/rules.yaml      # bỏ 17 rule
kubectl -n monitoring delete secret slack-webhook
```
URL webhook lộ ra ngoài: vào trang app Slack → Incoming Webhooks → **Revoke** URL cũ, tạo URL mới, tạo lại Secret.

### Commit

```bash
cd ~/hospital-platform
git add database/cluster-values.yaml monitoring/kps-values.yaml monitoring/alerting/ README.md docs/02-monitoring.md
git commit -m "Add alert rules and Slack notifications"
git push
```

## 2f. Dashboard as code + chạy lại bài 4 của 1e

Grafana có sẵn 29 dashboard (2c) nhưng toàn nhìn theo **K8s** (node, pod, namespace). Khi chạy bài 4 của 1e mình cần
1 màn hình trả lời ngay: OpenEMR còn sống không, primary MariaDB/Postgres là pod nào, replica có đang chép không, volume
nào thiếu bản sao, alert nào đang bắn. 2f viết **1 dashboard riêng** dưới dạng file JSON trong git, rồi dùng nó (cùng
Slack ở 2e) để xem lại bài 4.

**Vì sao "as code":** Grafana chạy **không có PVC** (2b). Dashboard tạo bằng tay trên UI nằm trong DB SQLite của pod →
pod restart là mất. Dashboard nằm trong git thì: không mất, xem được lịch sử/diff, cài lại cluster là có ngay.

```mermaid
flowchart LR
  F["monitoring/dashboards/<br/>hospital-overview.json"] -->|kubectl apply -k| CM["ConfigMap<br/>dashboard-hospital-overview<br/>nhãn grafana_dashboard=1"]
  CM -->|WATCH| SC["sidecar grafana-sc-dashboard<br/>(container trong pod Grafana)"]
  SC -->|ghi file| D["/tmp/dashboards/hospital-overview.json"]
  SC -->|POST /api/admin/provisioning/dashboards/reload| G["Grafana"]
  D --> G
  G -->|PromQL| P["Prometheus"]
```

- **Sidecar** = container phụ trong pod Grafana (đã có từ 2b, chính là container bị throttle ở 2c). Nó theo dõi
  (`WATCH`) mọi ConfigMap có nhãn `grafana_dashboard=1` ở **mọi namespace**, chép nội dung ra thư mục
  `/tmp/dashboards` rồi gọi API để Grafana nạp lại. 29 dashboard có sẵn cũng đi đường này.
- Dashboard nạp kiểu này là **provisioned**: sửa trên UI được nhưng **không Save được** (`allowUiUpdates: false`).
  Muốn sửa: sửa trên UI → **Export → Export as JSON** → thay file trong git → `apply` → commit.

### Quyết định

| # | Chọn | Vì sao |
|---|---|---|
| 1 | Tự viết 1 dashboard, không import từ grafana.com | Dashboard cộng đồng (MySQL, CNPG, Longhorn) dùng label/biến khác (`instance`, `job` riêng) → nhiều ô trống, phải sửa; tự viết thì hiểu từng câu query, chỉ dùng metric đã có (2d), cùng ngôn ngữ với alert 2e |
| 2 | `kustomize` `configMapGenerator` (`kubectl apply -k`) | JSON giữ nguyên là file `.json` (mở bằng editor, diff rõ), không phải nhét 1600 dòng JSON vào YAML. `kustomize` có sẵn trong `kubectl`, không cài thêm |
| 3 | `disableNameSuffixHash: true` | Mặc định kustomize thêm đuôi hash vào tên (`dashboard-...-7k2f9`) mỗi khi nội dung đổi → `apply` tạo ConfigMap **mới**, cái cũ ở lại → Grafana thấy 2 dashboard cùng `uid` |
| 4 | Datasource ghi cứng `uid: prometheus` | Chart kps tạo datasource Prometheus với `uid: prometheus` cố định (xem ConfigMap `kps-grafana-datasource`). Không cần biến `$datasource` vì chỉ có 1 Prometheus |
| 5 | `uid: hospital-overview` cố định | URL ổn định: `/d/hospital-overview`. Không có `uid` thì Grafana tự sinh, mỗi lần nạp lại có thể khác |
| 6 | Annotation từ `ALERTS` | Mỗi lần alert warning/critical firing → vạch đỏ dọc trên mọi đồ thị → nhìn ngay alert bắn lúc nào so với đồ thị |
| 7 | Chủ yếu dùng **state timeline** | Câu hỏi khi có sự cố là "trạng thái gì, từ lúc nào tới lúc nào" (UP/DOWN, PRIMARY/replica): state timeline vẽ thành dải màu theo thời gian, đọc nhanh hơn đường 0/1 |
| 8 | Refresh 30 s, mặc định 1 giờ gần nhất | Bằng chu kỳ scrape (30 s); lúc làm bài 4 chọn 10 s + 30 phút trên UI |

### Các ô (panel)

| Hàng | Ô | Query (rút gọn) | Bài 4 sẽ thấy |
|---|---|---|---|
| Tổng quan | Alert đang firing / Node Ready / OpenEMR / Primary MariaDB | `count(ALERTS{...})`, `sum(kube_node_status_condition{condition="Ready",status="true"})`, `min(probe_success)`, `read_only == 0` | Số alert tăng, Node 3 → 2 (đỏ), OpenEMR DOWN, Primary trống `KHÔNG CÓ` rồi tên pod mới |
| | Bảng alert đang firing | `ALERTS{alertstate="firing",severity=~"warning\|critical"}` | Danh sách giống Slack |
| OpenEMR | Probe (state timeline), thời gian trả lời | `probe_success`, `probe_duration_seconds` | Dải đỏ DOWN dài ~6-8 phút |
| MariaDB | Vai trò, up, luồng chép IO/SQL, độ trễ, câu lệnh/s, kết nối | `mysql_global_variables_read_only`, `mysql_up`, `mysql_slave_status_*`, `rate(mysql_global_status_questions[2m])` | PRIMARY chuyển từ pod này sang pod khác; pod trên node chết: up DOWN; replica còn lại: luồng IO dừng tới khi failover |
| PostgreSQL | Vai trò, up, độ trễ, kết nối theo DB | `cnpg_pg_replication_in_recovery`, `cnpg_collector_up`, `cnpg_pg_replication_lag`, `cnpg_backends_total` | Nếu primary pg nằm trên node tắt: PRIMARY chuyển pod (CNPG tự failover) |
| Longhorn | Volume theo trạng thái, bảng volume không khoẻ, dung lượng còn cấp | `longhorn_volume_robustness == 1`, `capacity - reservation - scheduled` | `degraded` tăng; volume gắn trên node chết **biến mất** khỏi đếm (manager của node đó chết) |
| Node | Ready, CPU, RAM dùng thật | `kube_node_status_condition`, `node_cpu_seconds_total`, `node_memory_*` | Node tắt: NotReady, đường CPU/RAM **đứt** (không còn số) |

Mẹo đọc query: `* on(instance) group_left(nodename) node_uname_info` = ghép thêm nhãn `nodename` (tên node) từ
`node_uname_info` vào kết quả theo nhãn chung `instance` (IP:9100), để chú thích hiện `rke2-worker` thay vì IP. Cùng
kiểu `on/group_left` đã gặp ở 2c.

### 0. Chuẩn bị

```bash
cd ~/hospital-platform
kubectl -n monitoring get cm -l grafana_dashboard=1 --no-headers | wc -l      # 29: dashboard có sẵn
kubectl -n monitoring port-forward svc/kps-grafana 13000:80                    # terminal riêng; như 2b
```
Mở `http://localhost:13000`, đăng nhập `admin` (mật khẩu trong secret `grafana-admin`, như 2b).

### 1. Xem trước

```bash
kubectl kustomize monitoring/dashboards/ | head -20
kubectl apply -k monitoring/dashboards/ --dry-run=server
```
- `kubectl kustomize <thư mục>`: đọc `kustomization.yaml` trong thư mục, **in ra** YAML sẽ được tạo (không gửi lên
  cluster). Thấy 1 ConfigMap `dashboard-hospital-overview`, ns `monitoring`, nhãn `grafana_dashboard: "1"`, khoá
  `hospital-overview.json` chứa nguyên file JSON.
- `kubectl apply -k`: như `apply -f` nhưng đầu vào là thư mục kustomize. `--dry-run=server`: API server kiểm tra
  nhưng không lưu → `configmap/dashboard-hospital-overview created (server dry run)`.

Đọc [`monitoring/dashboards/kustomization.yaml`](../monitoring/dashboards/kustomization.yaml) (ngắn) và lướt
[`hospital-overview.json`](../monitoring/dashboards/hospital-overview.json): mỗi phần tử trong `panels` là 1 ô, có
`type`, `title`, `gridPos` (vị trí: lưới 24 cột), `targets[].expr` (PromQL), `fieldConfig` (đơn vị, màu, ánh xạ
`0 → DOWN`).

### 2. Cài

```bash
kubectl apply -k monitoring/dashboards/
kubectl -n monitoring logs deploy/kps-grafana -c grafana-sc-dashboard --tail=5
kubectl -n monitoring get cm -l grafana_dashboard=1 --no-headers | wc -l      # 30
```
- Log sidecar có dòng ghi file `hospital-overview.json` và gọi reload (`/api/admin/provisioning/dashboards/reload`).
- Trên Grafana: **Dashboards** → tìm `Hospital` (hoặc lọc tag `hospital`) → **Hospital platform / Overview**. Hoặc
  vào thẳng `http://localhost:13000/d/hospital-overview`.

Kỳ vọng (cluster khoẻ): Alert firing `0` (xanh), Node Ready `3`, OpenEMR `UP`, Primary MariaDB `mariadb-0`; hàng
MariaDB: `mariadb-0` PRIMARY, 2 pod kia replica, luồng chép đều `Chạy`; Postgres 1 PRIMARY + 2 replica; Longhorn
`healthy` ~11, `unknown` 1 (volume Odoo detached vì Odoo scale 0), bảng volume không khoẻ trống.

**Thử tính "provisioned":** sửa tiêu đề 1 ô trên UI → **Save dashboard** → Grafana báo không lưu được dashboard
provisioned và đề nghị export JSON. Bỏ thay đổi (**Discard**). Đây là điều mình muốn: chỉ git mới đổi được dashboard.

### 3. Chuẩn bị bài 4

Bài 4 làm **y như 1e**, chỉ thêm màn hình theo dõi. Lệnh đầy đủ nằm ở
[01-deploy.md mục 1e](01-deploy.md#1e-test-ha-openemr-và-mariadb-sống-sót-qua-sự-cố-thế-nào):
1. Chạy mục **0.2** (operator + webhook ở 2 node khác nhau), **0.3** (tạo bảng `ha_probe`), **0.4** (watcher, terminal
   1 + 2), rồi **K1, K2, K3**: phải đúng hết trước khi tắt node.
2. Màn hình:
   - Grafana dashboard: góc trên phải chọn **Last 30 minutes**, refresh **10s**.
   - Alertmanager `http://localhost:19093` (port-forward như 2b): xem alert đến, nhóm, bị inhibit.
   - Kênh Slack.
3. Xem node đang chạy gì (để biết sẽ mất gì):
   ```bash
   kubectl -n openemr get pods -o wide
   kubectl -n mariadb get pods -o wide
   kubectl -n databases get pods -o wide
   ```
   Ghi lại: node của OpenEMR (node sẽ tắt), pod MariaDB trên node đó, và **pod Postgres** trên node đó (nếu là primary
   `pg` thì bài 4 thử luôn failover của CNPG; Odoo/Fineract đang scale 0 nên không ảnh hưởng app nào).

**Nếu `kubectl logs -f` dừng với `failed to create fsnotify watcher: too many open files`:** lỗi ở **node** chứa pod
(watcher nằm trên master), không phải ở bastion hay watcher. `logs -f` bắt kubelet theo dõi file log bằng *inotify*
(cơ chế Linux báo "file vừa đổi"); mỗi tiến trình theo dõi cần 1 *inotify instance*, mặc định tối đa **128 mỗi user**.
Trên master, user `root` đã dùng ~124 (mỗi container có 1 `containerd-shim` giữ 1 cái; thêm kube-prometheus-stack,
blackbox, exporter là nhiều container hơn) → kubelet không tạo thêm được. Nâng giới hạn trên cả 3 node (có hiệu lực
ngay, không restart gì; file trong `/etc/sysctl.d/` giữ qua reboot):
```bash
for ip in 172.31.0.20 172.31.8.210 172.31.30.115; do      # master, rke2-worker, rke2-worker-2
  ssh -i ~/.ssh/devops-rke2 ubuntu@$ip \
    'echo "fs.inotify.max_user_instances = 1024" | sudo tee /etc/sysctl.d/99-inotify.conf >/dev/null &&
     sudo sysctl -p /etc/sysctl.d/99-inotify.conf'
done
```
- `sysctl`: đọc/đặt tham số kernel. `-p <file>`: nạp tham số từ file. Mặc định Ubuntu `max_user_instances = 128`.
- Mỗi node in `fs.inotify.max_user_instances = 1024`. Rồi chạy lại `kubectl -n openemr logs -f watcher -c db`:
  watcher **vẫn ghi suốt** trong lúc đó (chỉ luồng log bị đứt), `--tail` không cần.

### 4. Chạy bài 4

Làm **bước 1 → 5 của bài 4 ở 1e** (đưa primary MariaDB về node của OpenEMR → kiểm tra operator → tắt node → chờ ~2
phút, failover tay nếu cần → bật lại node). Ghi giờ (`date`) mỗi bước.

Trong lúc chờ, theo dõi và ghi giờ các mốc dưới đây. Cột "Khi nào" tính từ lúc tắt node (T), theo `for` của rule:

| Khi nào | Dashboard | Alert (severity, nguồn) |
|---|---|---|
| T + 15-30 s | OpenEMR DOWN; MariaDB: pod trên node chết `up` DOWN, khoảng trống ở "Vai trò" | |
| T + ~50 s | Node Ready 3 → 2; node chết NotReady; đường CPU/RAM của nó đứt | |
| T + ~1,5 phút | | `OpenEMRDown` (critical, 2e) → Slack đỏ. `OpenEMRNotReady` bị inhibit (chỉ thấy ở Alertmanager, bộ lọc **Inhibited**) |
| T + ~1,5 phút | | `MariaDBDown` (critical, 2e): exporter không nối được pod trên node chết |
| T + ~2,5 phút | Primary MariaDB `KHÔNG CÓ` (nếu chưa failover) | `MariaDBNoPrimary` (critical, 2e). Failover tay trước 2 phút thì **có thể không thấy**: ghi lại |
| T + 2-3 phút | Replica còn lại: luồng IO `Dừng` | `MariaDBReplicationBroken` (warning, 2e), có thể |
| Sau failover tay | Primary đổi tên pod; watcher `db` in `ok` lại | `MariaDBNoPrimary` resolved |
| T + ~5-6 phút | Postgres: pod trên node chết mất khỏi "up" | `PostgresInstancesMissing`, `MariaDBReplicasMissing` (warning, 2e) |
| T + ~5 phút | Pod OpenEMR bị đuổi (toleration 300 s), lên node khác, OpenEMR UP lại khi DB đã có primary | `OpenEMRDown` resolved (Slack xanh) |
| T + ~10 phút | | `TargetDown` (warning, có sẵn trong chart): node-exporter, kubelet, longhorn-manager... của node chết |
| T + ~15 phút | Longhorn `degraded` | `LonghornVolumeDegraded` (2e), `KubeNodeNotReady`, `KubeNodeUnreachable`, `KubePodNotReady`, `KubeStatefulSetReplicasMismatch`... (warning, có sẵn) |
| Bật node lại | Node 3, các dải về xanh | Lần lượt **resolved** |

- Thời điểm là ước lượng: `for` + chu kỳ tính rule 30 s + `group_wait` 30 s của Slack. Có alert bắn sớm/muộn hơn,
  không bắn, hoặc alert không có trong bảng: ghi lại, đó chính là thứ cần học.
- Muốn ít tin Slack hơn thì bật lại node trước 10 phút (sau khi đã thấy failover + OpenEMR lên lại).
- Rule có sẵn của chart thường `for: 15m` (tránh báo động giả lúc nâng cấp node), nên 15 phút đầu chỉ alert của 2e báo.
  Đó là lý do phải viết rule riêng cho app.

### 5. Kiểm tra sau bài 4

1. Chạy **K1, K2, K3** của 1e (số dòng `ha_probe` ≥ số `ok`: không mất dữ liệu).
2. So giờ: tắt node (T) ↔ probe DOWN trên dashboard ↔ tin Slack `OpenEMRDown` ↔ watcher `web` `000`.
3. Dashboard chọn khoảng thời gian bao trọn bài 4 (kéo chuột trên 1 đồ thị để zoom), chụp màn hình lưu lại (không
   commit ảnh có thông tin Slack).
4. Đếm tin Slack của bài 4 (firing + resolved), có lỗi gửi không:
   ```bash
   kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=sum(alertmanager_notifications_total%7Bintegration%3D%22slack%22%7D)' | jq -r '.data.result[0].value[1]'
   kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=sum(alertmanager_notifications_failed_total%7Bintegration%3D%22slack%22%7D)' | jq -r '.data.result[0].value[1]'
   ```
   `%7B` `%7D` `%3D` `%22` = `{` `}` `=` `"` viết theo kiểu URL (encode), vì query nằm trong URL. Trước bài 4 tổng là 8.
5. **Dọn dẹp** như mục *Dọn dẹp* của 1e (xoá watcher, `DROP TABLE ha_probe`, `podIndex` về 0, K3 lần cuối).

### Kết quả

| Hạng mục | Kết quả |
|---|---|
| Dashboard nạp được (số ConfigMap 29 → 30, các ô có số) | 30 ConfigMap; dashboard hiện đủ số, sống suốt bài 4 (monitoring trên master) |
| Node tắt, giờ T | `rke2-worker` ~09:30:20 (NotReady 09:31:05). **Khác kế hoạch:** OpenEMR đã sang `rke2-worker-2` lúc 09:25 và primary MariaDB `mariadb-0` cũng ở đó → node tắt chỉ có `mariadb-2` (replica), `pg-2` (**primary Postgres**), 1 pod CoreDNS. Không chạy lại; failover MariaDB khi mất node đã đo ở bài 4 của 1e |
| OpenEMR DOWN trên dashboard / tin Slack `OpenEMRDown` | Lỗi ~45 s (09:30:26 → 09:31:11), dưới `for` 1 m → **không** có tin (đúng thiết kế) |
| MariaDB: failover tự hay tay, giờ primary mới | Không cần failover: primary `mariadb-0` sống. Ghi bị treo 09:30:20 → 09:31:09 (8 dòng `ERR` timeout), không phải do DB mà do **CoreDNS** (xem dưới) |
| `MariaDBNoPrimary` có bắn không | Không (luôn có primary). `MariaDBDown` chỉ pending 15 s: series `mysql_up` của `mariadb-2` **biến mất** chứ không về 0 → rule đếm `MariaDBReplicasMissing` bắt thay: firing 09:36:00 |
| Postgres: pod trên node tắt, failover (nếu primary) | CNPG **tự failover** `pg-2` → `pg-1`: không có primary 09:30:30 → 09:31:45 (~75 s) < `for` 2 m → `PostgresNoPrimary` không bắn (tự lành trước khi báo). `PostgresInstancesMissing` firing 09:36:00 |
| OpenEMR UP lại (dashboard / Slack resolved) | UP lại 09:31:13 sau khi DNS hết treo |
| Alert có sẵn của chart (tên, giờ) | ~30 alert pending từ ~09:31 (`TargetDown`, `KubeNodeNotReady`, `KubeNodeUnreachable`, `KubePodNotReady`, `KubeStatefulSetReplicasMismatch`, `KubeDaemonSetMisScheduled`, `KubePdbNotEnoughHealthyPods`...), `for` 10-15 m |
| Số tin Slack của bài 4, lỗi gửi | 8 → 21 (13 tin: firing + resolved của alert 2e và các alert có sẵn kịp firing trước khi bật node), 0 lỗi |
| Không mất dữ liệu (`ha_probe` ≥ `ok`) | User kiểm tra K2 trước khi dọn; sau bật node 3 pod MariaDB cùng GTID `0-10-10539`, 2 replica chép từ `mariadb-0`, Longhorn 11 healthy. Postgres: `pg-2` quay về **kẹt `0/1`** (xem dưới) |

**Sau khi bật node: `pg-2` kẹt `0/1`** (`PostgresInstanceDown` critical firing). Log: `streaming WAL from primary`
nhưng `the database system is not yet accepting connections`. `pg_controldata` của `pg-2` ghi `Minimum recovery ending
location: 0/A1000028`, còn primary `pg-1` mới ghi tới `0/A1000000` (`kubectl cnpg status`). Replica chỉ mở cho đọc khi
đã chạy WAL tới điểm đó (điểm "nhất quán"), mà primary **không có ai ghi** (Odoo, Fineract scale 0) nên WAL không tiến →
chờ mãi. Sửa: bắt primary sinh thêm WAL:
```bash
kubectl cnpg psql pg -n databases -- -c 'CHECKPOINT' -c 'SELECT pg_switch_wal()'
kubectl -n databases get pods -w          # pg-2 thành 1/1 rồi Ctrl+C
```
- `kubectl cnpg psql pg`: mở `psql` vào **primary** của cluster `pg` (plugin tự tìm pod), bằng user `postgres`.
  Sau `--` là tham số cho `psql`; mỗi `-c` chạy 1 câu.
- `CHECKPOINT`: ghi 1 bản ghi checkpoint vào WAL. `pg_switch_wal()`: đóng file WAL hiện tại, sang file mới → LSN vượt
  `0/A1000028`.

**Bài học 2f:**
- Mất 1 node làm **cả cluster** chập chờn ~45 s dù app không nằm trên đó: 1 trong 2 pod CoreDNS ở node chết, Service DNS
  vẫn gửi ~1/2 câu hỏi vào nó tới khi node `NotReady` (~45 s) → tra tên `mariadb-primary`, `openemr.openemr.svc` treo.
- Pod chết thì series của nó **biến mất**, rule `x == 0` không bắn; rule đếm `(count(...) or vector(0)) < N` bắt được.
- `for` lọc được sự cố tự lành (failover Postgres 75 s) → không làm phiền ai, nhưng dashboard vẫn ghi lại.

### Gỡ (nếu cần)

```bash
kubectl delete -k monitoring/dashboards/
```
Sidecar thấy ConfigMap mất → xoá file → dashboard biến khỏi Grafana.

### Commit

```bash
cd ~/hospital-platform
git add monitoring/dashboards/ README.md docs/02-monitoring.md
git commit -m "Add Grafana dashboard as code"
git push
```
