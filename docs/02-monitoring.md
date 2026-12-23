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
| **2c** | Khám phá: trang Targets, PromQL cơ bản, dashboard có sẵn |
| 2d | Giám sát app: MariaDB, CNPG, Longhorn, OpenEMR (blackbox `Probe`) |
| 2e | Cảnh báo: `PrometheusRule` + Alertmanager gửi Slack |
| 2f | Dashboard as code + chạy lại bài 4 của 1e, xem đồ thị và cảnh báo |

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

**Kiểm tra:** chờ ~10 phút, chạy lại câu PromQL đo throttle ở trên: `grafana-sc-dashboard` về gần 0. Alert chuyển
`inactive` (sau tối đa ~15 phút) và biến khỏi Alertmanager.

### Kết quả

| Hạng mục | Kết quả |
|---|---|
| Đã xem Target health / Service discovery / TSDB status | |
| Câu PromQL tự viết thêm (ghi lại 1-2 câu) | |
| Dashboard thấy hữu ích nhất | |
| Throttle sidecar trước → sau | 0.5 → |
| `CPUThrottlingHigh` hết firing lúc | |

### Commit

```bash
cd ~/hospital-platform
git add monitoring/kps-values.yaml docs/02-monitoring.md
git commit -m "Explore Prometheus and fix sidecar throttling"
git push
```
