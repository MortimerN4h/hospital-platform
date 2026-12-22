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
| **2a** | Chuẩn bị cluster: mở metrics của control plane RKE2 (file này) |
| 2b | Đọc chart, viết `monitoring/kps-values.yaml`, cài kube-prometheus-stack |
| 2c | Khám phá: trang Targets, PromQL cơ bản, dashboard có sẵn |
| 2d | Giám sát app: MariaDB, CNPG, Longhorn, OpenEMR (blackbox `Probe`) |
| 2e | Cảnh báo: `PrometheusRule` + Alertmanager gửi Slack |
| 2f | Dashboard as code + chạy lại bài 4 của 1e, xem đồ thị và cảnh báo |

## Phiên bản

| Thành phần | Phiên bản |
|---|---|
| Chart `kube-prometheus-stack` | 96.9.1 |
| Prometheus Operator | v0.96.0 (appVersion của chart) |
| RKE2 | v1.36.6+rke2r1 |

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
