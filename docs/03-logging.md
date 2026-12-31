# Phase 3: Logging với Loki và ELK

Mục tiêu: khi có sự cố, ta **tìm được log của mọi pod ở một chỗ**, kể cả pod đã bị xoá hay node đã chết. Khi một
dòng log nguy hiểm xuất hiện, ta **nhận cảnh báo trên Slack**. Phase này dựng **2 stack song song** trên cùng dữ
liệu rồi so sánh bằng số đo thật:

- **Loki**: Grafana Alloy (thu log) → Loki (lưu) → Grafana đã có từ phase 2 (xem).
- **ELK**: Filebeat (thu) → Logstash (xử lý) → Elasticsearch (lưu) → Kibana (xem). Cài bằng **ECK** (Elastic Cloud on
  Kubernetes), operator chính thức của Elastic.

Metrics ở [phase 2](02-monitoring.md) cho biết **cái gì** hỏng và **lúc nào**: primary MariaDB mất, OpenEMR trả lỗi.
Log cho biết **vì sao**. Ở phase 1, lỗi split-brain chỉ hiểu được nhờ đọc log MariaDB. Pod `pg-2` kẹt ở 2f cũng
chỉ hiểu được nhờ dòng `minimum recovery ending location` trong log Postgres. Cả hai lần đều đọc bằng
`kubectl logs`, và cách đó có 3 giới hạn mà 3a sẽ cho bạn thấy tận mắt.

## Kiến trúc

```mermaid
flowchart LR
  subgraph node[Mỗi node: cả 3 node]
    F[/var/log/pods<br/>file log container/]
    J[/journald<br/>rke2-server, rke2-agent/]
    A[Alloy<br/>DaemonSet]
    FB[Filebeat<br/>DaemonSet]
  end
  API[kube-apiserver<br/>Events]
  subgraph loki[namespace logging: stack Loki]
    L[(Loki<br/>PVC, master)]
  end
  subgraph elk[namespace elastic: stack ELK, worker]
    LS[Logstash]
    ES[(Elasticsearch<br/>PVC)]
    K[Kibana]
  end
  G[Grafana<br/>phase 2]
  AM[Alertmanager<br/>phase 2] --> S[Slack]
  F & J --> A
  API --> A
  A -- push --> L
  F & J --> FB -- beats --> LS -- bulk --> ES
  G -- LogQL --> L
  K -- KQL --> ES
  L -- ruler: alert từ log --> AM
```

- **Collector** (Alloy, Filebeat) chạy 1 pod trên mỗi node, đọc file log của mọi container trên node đó rồi
  **đẩy (push)** đi. Ngược với Prometheus **kéo (pull)** metrics.
- **Loki chỉ đánh chỉ mục (index) các nhãn**: `namespace`, `pod`, `container`... Nội dung dòng log được nén thành
  khối và chỉ quét khi truy vấn. Vì vậy Loki rẻ về đĩa và RAM, nhưng tìm chữ tự do trên khoảng thời gian dài thì chậm.
- **Elasticsearch đánh chỉ mục toàn văn (full-text)** từng từ trong từng dòng. Tìm cực nhanh, phân tích được nhiều
  kiểu, nhưng tốn đĩa và RAM hơn hẳn (Java, heap).
- Hai stack đọc **cùng một nguồn** trên node, nên so sánh được công bằng.

## Lộ trình

| Bước | Nội dung |
|---|---|
| 3a | Lý thuyết + xem log thật trên node, đo lượng log để tính dung lượng |
| 3b | Cài Loki (SingleBinary) + thêm datasource Loki vào Grafana |
| 3c | Cài Alloy: thu log pod, journald, Events; gắn nhãn, lọc nhiễu, che mật khẩu |
| **3d** | LogQL trên Grafana; thêm ô log vào dashboard 2f; sửa 3 vấn đề tìm thấy khi dùng thật |
| 3e | Cài ECK operator, Elasticsearch 1 node + Kibana |
| 3f | Filebeat → Logstash → Elasticsearch; Kibana: data view, KQL |
| 3g | Alert từ log: Loki ruler → Alertmanager → Slack; thử phía Kibana |
| 3h | Test xoá pod, tắt node; đo và so sánh 2 stack |

## Phiên bản

| Thành phần | Phiên bản |
|---|---|
| Chart `grafana/loki` | 7.8.0 (Loki 3.6.21) |
| Chart `grafana/alloy` | 1.17.0 (Alloy v1.23.0) |
| Chart `elastic/eck-operator` | 3.6.0 (ECK 3.6.0) |
| Elasticsearch, Kibana, Logstash, Filebeat | 9.6.1 (khai báo bằng CRD của ECK, không cần chart riêng) |
| containerd (trong RKE2 v1.36.6) | v2.3.7-k3s1 |

---

## 3a. Log trong Kubernetes nằm ở đâu, nhiều bao nhiêu?

Trước khi cài gì, ta cần biết 4 điều. Collector sẽ đọc log **ở đâu**, log có **định dạng** gì, log **mất đi khi
nào**, và **mỗi ngày bao nhiêu**. Bước này chỉ đọc, không sửa cluster. Riêng phần 1 có tạo 1 pod thử, sẽ xoá ở cuối.

### Lý thuyết: 4 nguồn log của cluster

| Nguồn | Ai ghi | Nằm ở đâu | Xem bằng |
|---|---|---|---|
| **Log container** | app in ra stdout/stderr | file trên node: `/var/log/pods/...` | `kubectl logs` |
| **Log dịch vụ node** | systemd service `rke2-server`, `rke2-agent` | journald của node | `journalctl -u rke2-server` |
| **Log file riêng của RKE2** | kubelet, containerd | `/var/lib/rancher/rke2/agent/logs/kubelet.log`, `.../containerd/containerd.log` | `ssh` + `tail` |
| **Events** | các controller K8s ("Scheduled", "Killing", "FailedAttachVolume"...) | object `Event` trong etcd | `kubectl get events` |

Phase này thu **log container + journald `rke2-*` + Events**. Hai file kubelet/containerd hiếm khi cần, khi cần thì
`ssh` vào node đọc. Log control plane (apiserver, etcd, scheduler...) là static pod nên đã nằm trong log container,
namespace `kube-system`.

**Quy ước của K8s: app chỉ cần in ra stdout/stderr**, không tự ghi file, không tự gửi log đi đâu. Đó là lý do mọi
image chính thức (MariaDB, Postgres, OpenEMR/Apache) đều chuyển log ra stdout/stderr. Ví dụ, access log Apache của OpenEMR hiện ngay trong `kubectl logs`.

### Đường đi của 1 dòng log container

```mermaid
flowchart LR
  APP[App trong container<br/>echo ... ra stdout] --> CT[containerd<br/>thêm timestamp + stream]
  CT --> FILE[/var/log/pods/NS_POD_UID/CONTAINER/0.log/]
  FILE -. symlink .- LINK[/var/log/containers/POD_NS_CONTAINER-ID.log/]
  KL[kubelet<br/>xoay vòng file] --> FILE
  U[kubectl logs] --> API[kube-apiserver] --> KL2[kubelet trên node chứa pod] --> FILE
  COL[Alloy / Filebeat<br/>trên cùng node] --> FILE
```

- **containerd** (runtime) bắt stdout/stderr của container và ghi vào file theo **định dạng CRI**.
- Thư mục: `/var/log/pods/<namespace>_<pod>_<uid>/<container>/<số lần restart>.log`. `/var/log/containers/`
  chỉ chứa symlink trỏ vào đó, tên file gộp cả pod, namespace, container nên collector đọc tên file là biết nguồn.
- **`kubectl logs` không đọc từ etcd**. Lệnh này đi apiserver → kubelet của node chứa pod → kubelet đọc file. Vì
  vậy (đã gặp ở tuần 2) node chết thì `kubectl logs` lỗi 502.

### Định dạng CRI

Mỗi dòng trong file có dạng:
```
2026-12-29T04:30:21.264014864Z stdout F 10.42.0.66 - - [29/Dec/2026:04:30:21 +0000] "GET /meta/health/readyz HTTP/1.1" 200 ...
└──────── timestamp ────────┘ └stream┘ │ └──────────────────── nội dung app in ra ─────────────────────
                                       └ cờ: F = full (dòng trọn vẹn), P = partial (mảnh của dòng dài)
```
- **stream** là `stdout` hoặc `stderr`. Nhiều app (MariaDB, Postgres) in **mọi thứ** ra stderr, kể cả log bình
  thường. Vì vậy **không thể coi stderr = lỗi**.
- **P / F**: dòng dài hơn **16 KiB** (mặc định của containerd, RKE2 không đổi) bị cắt thành nhiều mảnh `P`, mảnh
  cuối là `F`. Collector phải ghép lại. Alloy (`stage.cri`) và Filebeat (`parsers: container`) đều làm được việc này.

### Xoay vòng và lúc nào log biến mất

kubelet xoay vòng (rotate) file log của từng container theo 2 tham số. RKE2 **không** đặt chúng
(`/var/lib/rancher/rke2/agent/etc/kubelet.conf.d/00-rke2-defaults.conf` không có dòng `containerLog...`), nên
dùng mặc định của kubelet:

```yaml
containerLogMaxSize: 10Mi   # default: file 0.log quá 10Mi thì đổi tên và mở file mới
containerLogMaxFiles: 5     # default: giữ tối đa 5 file / container (file cũ nén .gz), cũ hơn thì xoá
```

Ví dụ thật trên `rke2-worker`, container `mongod` ghi rất nhiều log:
```
-rw-r----- 1 root root  3969901 Dec 29 04:30 0.log                          ← đang ghi
-rw-r----- 1 root root 10521409 Dec 29 04:11 0.log.20261229-041156          ← vừa xoay, chưa nén
-rw-r----- 1 root root   668745 Dec 29 04:11 0.log.20261229-032246.gz
-rw-r----- 1 root root   676597 Dec 29 03:22 0.log.20261229-023335.gz
```
Mỗi file khoảng 50 phút log, nên trên node chỉ còn **khoảng 3–4 giờ** log MongoDB.

**3 giới hạn của `kubectl logs`**, cũng là lý do cần logging tập trung:

1. **Xoay vòng**: log cũ hơn 5 file bị xoá. App ghi nhiều thì chỉ còn vài giờ.
2. **Xoá pod là mất log**: kubelet xoá cả thư mục `/var/log/pods/<ns>_<pod>_<uid>/`. Deployment tạo pod mới (tên
   mới, uid mới) thì log của pod cũ cũng mất. `kubectl logs --previous` chỉ xem được **lần chạy trước của cùng
   container trong cùng pod** (sau restart), không xem được pod đã xoá.
3. **Node chết là không đọc được**: file vẫn nằm trên đĩa node chết, nhưng không ai đọc hộ.

Collector đọc file **ngay khi dòng log được ghi** (vài giây) và đẩy về chỗ lưu tập trung, nên cả 3 giới hạn biến mất.
Riêng log ghi trong vài giây cuối trước khi node chết thì có thể mất. 3h sẽ đo điều này.

**Events còn ngắn hơn**: apiserver xoá Event sau **1 giờ** (`--event-ttl`, mặc định `1h`, RKE2 không đổi). Sự cố lúc
nửa đêm, sáng ra `kubectl get events` không còn gì. Collector phải "xem" (watch) Events liên tục và lưu lại như log.

### 1. Thực hành: tạo 1 pod in log, tìm file của nó trên node

Tạo pod `log-demo` cứ 5 giây in 1 dòng ra stdout và 1 dòng ra stderr:
```bash
kubectl run log-demo --image=busybox:1.37 --restart=Never -- \
  sh -c 'i=0; while true; do i=$((i+1)); echo "info: dong $i"; echo "error: loi gia $i" >&2; sleep 5; done'
kubectl get pod log-demo -o wide
```
- `kubectl run`: tạo nhanh 1 pod đơn lẻ (không Deployment), ở namespace `default`. `--restart=Never` để là pod
  thường, không tự chạy lại.
- `>&2`: chuyển dòng `echo` sang stderr.

Xem qua kubectl (`--timestamps` in kèm timestamp do containerd ghi):
```bash
kubectl logs log-demo --tail=4 --timestamps
```

Tìm file trên node chứa pod. `status.hostIP` là IP của node đó:
```bash
NODE_IP=$(kubectl get pod log-demo -o jsonpath='{.status.hostIP}'); echo $NODE_IP
ssh -i ~/.ssh/devops-rke2 ubuntu@$NODE_IP 'sudo sh -c "ls -l /var/log/pods/default_log-demo_*/log-demo/; tail -n 4 /var/log/pods/default_log-demo_*/log-demo/0.log"'
ssh -i ~/.ssh/devops-rke2 ubuntu@$NODE_IP 'ls -l /var/log/containers/ | grep log-demo'
```
- `sudo sh -c "..."`: thư mục `/var/log/pods` chỉ root đọc được (quyền `drwxr-x--- root root`). Dấu `*` phải
  được mở rộng **bởi shell chạy bằng root**, nên bọc cả lệnh trong `sh -c`. Viết `sudo ls /var/log/pods/default_*`
  thì shell của user `ubuntu` mở rộng `*` trước, không thấy gì và báo lỗi.
- Kỳ vọng: dòng `info:` có `stdout F`, dòng `error:` có `stderr F`. File tên `0.log` (container chưa restart lần nào).

Thử 1 dòng dài 20 000 ký tự để thấy cờ `P`. Lệnh này ghi thẳng vào stdout của tiến trình số 1 trong container:
```bash
kubectl exec log-demo -- sh -c 'printf "%020000d\n" 0 > /proc/1/fd/1'
ssh -i ~/.ssh/devops-rke2 ubuntu@$NODE_IP 'sudo sh -c "tail -n 6 /var/log/pods/default_log-demo_*/log-demo/0.log"' | awk '{print $1, $2, $3, length($0)}'
```
- `printf "%020000d\n" 0`: in số 0, độn đủ 20 000 chữ số `0`, rồi xuống dòng.
- `awk '{print $1, $2, $3, length($0)}'`: chỉ in timestamp, stream, cờ và độ dài dòng, đỡ tràn màn hình.
- Kỳ vọng: 1 dòng `P` dài ~16 400 và 1 dòng `F` dài ~3 700 (16 384 + 3 616 = 20 000 ký tự nội dung).
  `kubectl logs log-demo --tail=3 | awk '{print length($0)}'` thì in **20000**, vì kubelet đã ghép lại.

Xem Events của pod (Scheduled, Pulling, Created, Started):
```bash
kubectl get events --field-selector involvedObject.name=log-demo
```

Bây giờ **xoá pod** và kiểm tra lại cả 3:
```bash
kubectl delete pod log-demo
kubectl logs log-demo
ssh -i ~/.ssh/devops-rke2 ubuntu@$NODE_IP 'sudo sh -c "ls -d /var/log/pods/default_log-demo_* 2>&1"'
kubectl get events --field-selector involvedObject.name=log-demo
```
Kỳ vọng:
- `kubectl logs` báo `NotFound`.
- Thư mục log trên node đã bị xoá (`No such file or directory`).
- Events **vẫn còn**, thêm dòng `Killing`. Chúng tự mất sau 1 giờ.

### 2. Log dịch vụ node: journald

RKE2 chạy bằng systemd service (`rke2-server` trên master, `rke2-agent` trên worker), log nằm trong journald:
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo journalctl -u rke2-server --since "-1 hour" --no-pager | tail -n 5'
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.0.20 'sudo journalctl --disk-usage'
```
- `journalctl -u <service>`: chỉ log của 1 service. `--since "-1 hour"`: 1 giờ gần nhất. `--no-pager`: in thẳng,
  không mở `less`.
- `--disk-usage`: journald chiếm bao nhiêu đĩa. File `/etc/systemd/journald.conf` để trống, nên dùng mặc định:
  tối đa 10% dung lượng filesystem, trần 4G. Đo 29/12: 115–184M mỗi node.
- Khi cluster khoẻ, `rke2-server` chỉ ghi khoảng 10 dòng/giờ. Lúc restart hoặc lỗi join node thì ghi nhiều, và đó
  chính là log cần xem.

### 3. Định dạng log của các app trong cluster

Collector cần biết từng app viết log kiểu gì thì mới tách được trường (field) như mức độ (level), mã HTTP...
```bash
kubectl -n openemr logs deploy/openemr --tail=3
kubectl -n databases logs pg-1 -c postgres --tail=1
kubectl -n mariadb logs mariadb-0 -c mariadb --tail=3
kubectl -n kube-system logs kube-scheduler-rke2-master --tail=2
```

| App | Định dạng | Ví dụ (rút gọn) | Mức độ nằm ở |
|---|---|---|---|
| OpenEMR (Apache) | text, "combined log" | `10.42.0.66 - - [29/Dec/2026:04:30:21 +0000] "GET /meta/health/readyz HTTP/1.1" 200 126 "-" "Blackbox-Exporter/0.30.0"` | không có; dùng mã HTTP (5xx) và dòng `PHP Fatal error` |
| PostgreSQL (CNPG) | **JSON**, 1 object/dòng | `{"level":"info","logger":"postgres","logging_pod":"pg-1","record":{"error_severity":"LOG","message":"..."}}` | `level`, `record.error_severity` |
| MariaDB | text | `2026-12-29  1:45:42 74 [Note] Slave I/O thread: connected to master ...` | `[Note]` / `[Warning]` / `[ERROR]` |
| MongoDB | **JSON** | `{"t":{...},"s":"I","c":"NETWORK","msg":"Ingress TLS handshake complete",...}` | `s` (I/W/E/F) |
| Thành phần K8s (Go, klog) | text | `I1229 01:42:39.653006 1 leaderelection.go:272] "Successfully acquired lease" lock="kube-system/kube-scheduler"` | chữ đầu: `I`/`W`/`E`/`F` |
| Operator (CNPG, mariadb-operator, Longhorn) | JSON hoặc logfmt | `{"level":"info","ts":...,"msg":"..."}` | `level` |

Rút ra: log **JSON** thì tách trường dễ (Loki `| json`, Logstash filter `json`). Log **text** phải dùng regex/grok
(3d, 3f). Không có định dạng chung cho mọi app, và đây là việc tốn công nhất của logging.

### 4. Đo lượng log mỗi giờ theo namespace

Chạy trên bastion. Lệnh ssh vào từng node, đọc **mọi file log container kể cả file đã xoay và đã nén**, chỉ đếm các
dòng có timestamp trong 1 giờ gần nhất, rồi cộng theo namespace:
```bash
for ip in 172.31.0.20 172.31.8.210 172.31.30.115; do
  ssh -i ~/.ssh/devops-rke2 ubuntu@$ip 'sudo bash -s' <<'EOF'
since=$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%S)
for d in /var/log/pods/*/; do
  ns=$(basename "$d" | cut -d_ -f1)
  zcat -f "$d"*/*.log* 2>/dev/null | LC_ALL=C awk -v s="$since" -v ns="$ns" '$1 >= s {b += length($0) + 1; n++} END {print ns, b+0, n+0}'
done
EOF
done | awk '{b[$1]+=$2; n[$1]+=$3; tb+=$2; tn+=$3}
  END {for (k in b) if (n[k] > 0) printf "%-16s %9.1f KiB %8d dòng\n", k, b[k]/1024, n[k];
       printf "%-16s %9.1f KiB %8d dòng\n", "TỔNG", tb/1024, tn}' | sort -k2 -rn
```
- `ssh ... 'sudo bash -s' <<'EOF' ... EOF`: gửi cả đoạn script qua stdin cho `bash` (chạy bằng root) trên node.
  `'EOF'` có dấu nháy nên shell bastion **không** thay `$...` trong đoạn script. Nhờ vậy không phải escape dấu nháy
  lồng nhau.
- `date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%S`: mốc 1 giờ trước, cùng dạng với timestamp CRI. So sánh **chuỗi** là
  đủ (`$1 >= s`) vì định dạng ISO sắp theo thứ tự thời gian.
- `zcat -f`: đọc được cả file `.gz` lẫn file thường.
- `LC_ALL=C awk ... length($0)`: đếm **byte** (không đếm ký tự UTF-8). `+1` cho ký tự xuống dòng.
- awk cuối: cộng 3 node theo namespace, in KiB và số dòng, sắp giảm dần.

Kết quả đo 29/12, 04:30 UTC (cluster bật từ 01:45, không ai dùng app):
```
TỔNG               31290.2 KiB   112791 dòng
mongodb            30848.6 KiB   110777 dòng
kube-system          201.2 KiB      540 dòng
openemr              150.3 KiB     1020 dòng
monitoring            70.5 KiB      366 dòng
mariadb-system        10.2 KiB       36 dòng
longhorn-system        9.2 KiB       51 dòng
cnpg-system            0.2 KiB        1 dòng
```

**MongoDB chiếm 98,6%**: ~30 MiB/giờ, tức **~720 MiB/ngày**. Xem nó ghi gì:
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 'sudo sh -c "tail -n 20000 /var/log/pods/mongodb_*/mongod/0.log"' \
  | grep -o '"msg":"[^"]*"' | sort | uniq -c | sort -rn | head -5
```
(`172.31.8.210` là `rke2-worker`. Pod Mongo nào cũng được, mỗi node có 1 pod.)
```
   3255 "msg":"Ingress TLS handshake complete"
   3255 "msg":"Client connecting with server's own TLS certificate"
   2165 "msg":"Connection not authenticating"
   1124 "msg":"Successfully authenticated"
   1090 "msg":"Received first command on ingress connection since session start or auth handshake"
```
Toàn là log **mở kết nối**: các member replica set và operator Percona liên tục kết nối kiểm tra nhau qua TLS.
Đây là log nhiễu, không có lỗi nào.

**OpenEMR: 100% là health check**. Đếm theo User-Agent (trường thứ 6 khi cắt dòng theo dấu `"`):
```bash
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 'sudo sh -c "cat /var/log/pods/openemr_*/openemr/0.log"' \
  | awk -F'"' '/\/meta\/health\// {print $6}' | sort | uniq -c
```
(Đổi IP sang node đang chạy OpenEMR: `kubectl -n openemr get pod -o wide`.)

| User-Agent | Dòng/giờ | Từ đâu |
|---|---|---|
| `Blackbox-Exporter/0.30.0` | 481 | 2 `Probe` của 2d, mỗi cái 15 s |
| `curl/8.23.0` | 360 | readiness probe exec `curl readyz` của chart, mỗi 10 s |
| `kube-probe/1.36` | 180 | liveness probe `GET /livez`, mỗi 20 s |

### 5. Quyết định rút ra cho các bước sau

| # | Quyết định | Lý do |
|---|---|---|
| 1 | **Không thu namespace `mongodb`** ở cả 2 stack | 720 MiB/ngày log kết nối, không app nào dùng MongoDB (bài tập tuần 2). Nếu cần thì thu lại, chỉ giữ `s` = W/E/F |
| 2 | **Bỏ dòng health check của OpenEMR** (`GET /meta/health/`) ngay ở collector, cả 2 stack | 1020 dòng/giờ vô ích; giữ lại thì che mất request thật. Cả 2 stack lọc giống nhau để so sánh công bằng |
| 3 | Sau lọc còn **~300 KiB/giờ ≈ 7 MiB/ngày ≈ 50 MiB/7 ngày** | Loki: PVC 5Gi là thừa (Loki nén ~5–10 lần). Elasticsearch: **giảm PVC từ 10Gi (plan) xuống 5Gi** (ES lưu ~1–1,5 lần dữ liệu thô vì có index) |
| 4 | Thu: log container + journald `rke2-server`/`rke2-agent` + Events | Events chỉ sống 1 giờ; journald giúp xem lỗi RKE2 khi node lỗi |
| 5 | Không thu `kubelet.log`, `containerd.log` | Hiếm cần; khi cần thì `ssh` vào node đọc |
| 6 | Không coi `stderr` là lỗi; mức độ lấy từ nội dung (`level`, `[ERROR]`, `s`, mã HTTP) | MariaDB, Postgres in cả log bình thường ra stderr |

Lưu lượng này rất nhỏ so với hệ thống thật. 3h sẽ tạo thêm tải (đăng nhập OpenEMR, tắt node) để có số liệu so sánh.

### 6. Tự kiểm tra

1. App trong container cần làm gì để log của nó được thu? Có cần cài agent vào image không?
2. `kubectl logs` lấy log từ đâu? Vì sao node chết thì lệnh này lỗi?
3. Pod OpenEMR (Deployment) bị xoá và tạo lại: `kubectl logs --previous` có xem được log pod cũ không?
4. Cờ `P` trong file CRI là gì? Nếu collector không xử lý thì trên Loki/Kibana trông thế nào?
5. Sự cố xảy ra lúc 2 giờ sáng, 9 giờ mới xem. Events của lúc đó còn không? Log `mongod` của lúc đó còn trên node không?
6. Vì sao không thể dùng "stream = stderr" để tìm log lỗi của MariaDB?

<details>
<summary>Đáp án</summary>

1. Chỉ in ra stdout/stderr. Không cần agent trong image: collector đọc file trên node.
2. apiserver → kubelet của node chứa pod → file `/var/log/pods/...`. Node chết thì không có kubelet trả lời (502).
3. Không. `--previous` chỉ cho lần chạy trước của **cùng container trong cùng pod**. Pod mới có uid mới, thư mục cũ đã bị xoá.
4. Mảnh của dòng dài hơn 16 KiB. Không ghép thì 1 dòng log hiện thành nhiều dòng, JSON bị cắt đôi và không parse được.
5. Events: không (TTL 1 giờ). Log `mongod`: không, mỗi file 10Mi chỉ chứa ~50 phút log, 5 file ≈ 3–4 giờ.
6. MariaDB in cả `[Note]` bình thường ra stderr. Phải lọc theo `[ERROR]`/`[Warning]` trong nội dung.
</details>

### Kết quả

| Kiểm tra | Kỳ vọng | Thực tế |
|---|---|---|
| Đường dẫn file log của `log-demo` | `/var/log/pods/default_log-demo_<uid>/log-demo/0.log` | |
| Stream của dòng `info:` / `error:` | `stdout F` / `stderr F` | |
| Dòng 20 000 ký tự trong file CRI | 1 dòng `P` + 1 dòng `F` | |
| Độ dài dòng đó qua `kubectl logs` | 20000 | |
| Sau `kubectl delete pod`: `kubectl logs` / thư mục trên node / Events | NotFound / mất / còn (thêm `Killing`) | |
| `journalctl --disk-usage` trên master | ~100–200M | |
| Tổng log 1 giờ / không tính `mongodb` | ~30 MiB / ~0,4 MiB | |

### Dọn dẹp

`log-demo` đã xoá ở phần 1. Nếu chưa xoá:
```bash
kubectl delete pod log-demo --ignore-not-found
```
Events của nó tự mất sau 1 giờ.

### Commit

```bash
cd ~/hospital-platform
git add docs/03-logging.md README.md
git commit -m "Add logging plan and log basics"
git push
```

---

## 3b. Cài Loki và nối vào Grafana

Mục tiêu: có 1 pod Loki chạy trên master, lưu log vào PVC Longhorn, giữ 7 ngày. Grafana (phase 2) đọc được Loki.
Chưa có collector (3c), nên ta tự **đẩy tay** vài dòng log bằng `curl` để hiểu Loki nhận và trả log thế nào.

### Loki lưu log thế nào

- **Stream** (luồng log) = một **bộ nhãn** duy nhất, ví dụ `{namespace="openemr", pod="openemr-...", container="openemr"}`.
  Mọi dòng log cùng bộ nhãn nằm trong 1 stream, xếp theo thời gian.
- **Index** chỉ chứa nhãn → stream nào có trong khoảng thời gian nào. **Nội dung dòng log không được index**.
- **Chunk**: các dòng của 1 stream được gom và nén thành khối (~1,5 MB), ghi xuống đĩa (ở đây: PVC, thư mục
  `/var/loki/chunks`). Trước khi ghi, chúng nằm trong RAM của **ingester**, kèm **WAL** (write-ahead log) trên đĩa
  để không mất khi pod restart.
- Truy vấn LogQL `{namespace="openemr"} |= "error"`: bước 1 dùng index tìm stream khớp **nhãn**, bước 2 giải nén
  chunk của các stream đó và **quét** từng dòng tìm chữ `error`.
- **Compactor** gộp index theo ngày và **xoá chunk quá hạn** (retention 7 ngày).

```mermaid
flowchart LR
  C[Collector / curl] -- "POST /loki/api/v1/push<br/>nhãn + dòng log" --> D[distributor<br/>kiểm tra, giới hạn]
  D --> I[ingester<br/>RAM + WAL]
  I -- flush chunk --> FS[(PVC /var/loki<br/>chunks + index TSDB)]
  CP[compactor<br/>xoá log > 7 ngày] --> FS
  G[Grafana] -- "GET /loki/api/v1/query_range<br/>LogQL" --> Q[querier]
  Q --> I & FS
```
Ở chế độ **SingleBinary**, tất cả các khối trên chạy trong **1 tiến trình, 1 pod**.

**Quy tắc vàng của Loki: ít nhãn, giá trị nhãn ít thay đổi.** Mỗi tổ hợp giá trị nhãn là 1 stream riêng, có index và
chunk riêng. Nhãn có hàng nghìn giá trị (IP client, user id, request id) tạo hàng nghìn stream nhỏ, index phình to
và Loki chậm hẳn. Lỗi này gọi là **high cardinality**, giống bài toán series của Prometheus ở 2c. Thông tin chi tiết
để trong **nội dung** dòng log, lúc truy vấn mới tách ra (`| json`, `| logfmt`, `| regexp`).

### Đọc chart trước khi cài

```bash
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update grafana
helm search repo grafana/loki --versions | head -3
helm show values grafana/loki --version 7.8.0 > /tmp/loki-values-default.yaml
wc -l /tmp/loki-values-default.yaml
```
- `helm repo add`: chart Grafana nằm trên repo HTTP (không phải OCI như kube-prometheus-stack).
- File values mặc định dài **~4 400 dòng**, vì 1 chart phục vụ cả 3 chế độ:

| `deploymentMode` | Pod | Lưu trữ | Dùng khi |
|---|---|---|---|
| `SingleBinary` | 1 pod chạy mọi thứ | filesystem (PVC) hoặc S3 | vài GB/ngày trở xuống: **ta chọn** |
| `SimpleScalable` (mặc định) | 3 nhóm read / write / backend, mỗi nhóm 3 pod | **bắt buộc** object storage (S3, MinIO) | tới ~1 TB/ngày |
| `Distributed` | mỗi thành phần 1 Deployment/StatefulSet riêng | object storage | lớn hơn nữa |

Chart **mặc định bật** nhiều thứ quá nặng cho cluster 8 GB/node. Xem bằng:
```bash
grep -n -A4 '^chunksCache:\|^resultsCache:\|^gateway:\|^lokiCanary:' /tmp/loki-values-default.yaml | grep -E '^[0-9]+:[a-z]|  enabled:'
grep -n 'allocatedMemory:' /tmp/loki-values-default.yaml
```

| Mặc định | Là gì | Ta làm |
|---|---|---|
| `chunksCache.enabled: true`, `allocatedMemory: 8192` | memcached cache chunk, xin **8 GiB RAM** | tắt |
| `resultsCache.enabled: true` (1 GiB) | memcached cache kết quả truy vấn | tắt |
| `gateway.enabled: true` | nginx đứng trước Loki, định tuyến tới read/write | tắt: 1 pod thì gọi thẳng `loki:3100` |
| `lokiCanary.enabled: true` | DaemonSet ghi log mẫu để đo độ trễ Loki | tắt |
| `test.enabled: true` | pod `helm test`, cần canary | tắt |
| `loki.auth_enabled: true` | đa tenant: mọi request phải có header `X-Scope-OrgID` | tắt: 1 tenant (tên nội bộ `fake`) |
| `commonConfig.replication_factor: 3` | ghi mỗi dòng vào 3 ingester | 1 |
| `storage.type: s3` | lưu chunk lên S3 | `filesystem` (PVC). Phase Backup sẽ cân nhắc S3 |
| `loki.image.tag: 3.6.11` | tag image ghi cứng, **cũ hơn** appVersion 3.6.21 | ghi rõ `3.6.21` |
| `persistence.whenDeleted: Delete` | `helm uninstall` xoá luôn PVC | `Retain` |
| `analytics.reporting_enabled: true` (mặc định của Loki) | gửi thống kê sử dụng ẩn danh về grafana.com | tắt |

### Các quyết định

File [`logging/loki-values.yaml`](../logging/loki-values.yaml), mỗi dòng có comment `# default ...`:

| # | Quyết định | Lý do |
|---|---|---|
| 1 | `SingleBinary`, 1 pod, **master** | Lượng log ~7 MiB/ngày (3a). Master sống qua các bài tắt worker, giống Prometheus |
| 2 | PVC **5Gi** `longhorn-db` (1 bản sao) | 7 ngày × 7 MiB rất nhỏ; log mất khi đĩa master hỏng thì chấp nhận được (giống Prometheus) |
| 3 | Retention **7 ngày**: `limits_config.retention_period: 168h` + `compactor.retention_enabled: true` | Chỉ đặt `retention_period` thì **không xoá gì**: compactor mới là thành phần xoá |
| 4 | Schema `tsdb` + `v13`, `period: 24h`, `from: "2026-12-01"` | Cấu hình khuyến nghị của Loki 3. `from` phải trước dòng log đầu tiên. Đổi schema sau này = thêm 1 mục mới có `from` mới, không sửa mục cũ |
| 5 | 100m / 384Mi, limit 1 CPU / 1Gi, `GOMEMLIMIT=900MiB` | Master còn ~600m CPU và ~2,4Gi RAM request. `GOMEMLIMIT` bảo Go dọn rác mạnh hơn khi gần 900MiB, đỡ bị OOMKilled |
| 6 | Ruler: `storage.local.directory: /rules` | Ruler dùng ở 3g. Chart chỉ ghi `type: local` mà thiếu thư mục. `/rules` là nơi sidecar `loki-sc-rules` ghi file rule |
| 7 | `serviceMonitor.enabled: true` | Prometheus (kps) thu metrics của Loki: dòng nhận/giây, lỗi, RAM. Dùng ở 3h để so sánh |
| 8 | Datasource Loki khai báo trong `monitoring/kps-values.yaml` (`grafana.additionalDataSources`, `uid: loki`) | Giống Prometheus: cấu hình nằm trong git, không bấm tay trên UI |

### 0. Chuẩn bị

```bash
cd ~/hospital-platform
kubectl get nodes
kubectl describe node rke2-master | grep -A6 'Allocated resources'
kubectl create namespace logging
```
- Kỳ vọng 3 node `Ready`. Master: CPU request ~1395m (69%), RAM ~5176Mi (66%) → sau khi cài còn đủ chỗ.

### 1. Xem trước chart sẽ tạo gì

```bash
helm template loki grafana/loki --version 7.8.0 -n logging -f logging/loki-values.yaml \
  --api-versions monitoring.coreos.com/v1/ServiceMonitor | grep '^kind:' | sort | uniq -c
```
- `--api-versions ...`: `helm template` chạy offline, không biết cluster có CRD `ServiceMonitor`, nên chart bỏ
  qua object đó. Cờ này "giả vờ" cluster có CRD.

Kỳ vọng:
```
      1 kind: ClusterRole
      1 kind: ClusterRoleBinding
      2 kind: ConfigMap
      3 kind: Service
      1 kind: ServiceAccount
      1 kind: ServiceMonitor
      1 kind: StatefulSet
```
- `StatefulSet loki`: 1 pod `loki-0`, 2 container: `loki` và sidecar `loki-sc-rules`.
- 2 ConfigMap: `loki` (file cấu hình `config.yaml`), `loki-runtime` (giới hạn có thể đổi khi đang chạy).
- 3 Service: `loki` (3100 HTTP, 9095 gRPC), `loki-headless`, `loki-memberlist` (7946; các thành phần tìm nhau
  qua giao thức memberlist, ở đây chỉ 1 pod).
- ClusterRole: cho sidecar đọc ConfigMap/Secret có nhãn `loki_rule`.

Xem file cấu hình Loki mà chart sinh ra, đối chiếu với bảng quyết định:
```bash
helm template loki grafana/loki --version 7.8.0 -n logging -f logging/loki-values.yaml \
  | awk '/^kind: ConfigMap/{f=1} f && /config.yaml: \|/{p=1; next} p && /^---/{exit} p' \
  | grep -E -A4 '^    (auth_enabled|common|compactor|limits_config|ruler|schema_config):'
```
(awk in phần sau dòng `config.yaml: |` của ConfigMap đầu tiên, tới dấu `---`.)

### 2. Cài

```bash
helm install loki grafana/loki --version 7.8.0 -n logging -f logging/loki-values.yaml
kubectl -n logging get pod -o wide -w
```
- Kỳ vọng: `loki-0` lên `2/2 Running` trên `rke2-master` sau ~1 phút (kéo image + chờ readiness `/ready`).
  Ctrl+C để thoát `-w`.

```bash
kubectl -n logging get pvc,svc,servicemonitor
kubectl -n logging logs loki-0 -c loki --tail=20
```
- PVC `storage-loki-0` 5Gi `Bound`, StorageClass `longhorn-db`.
- Log Loki dạng **logfmt** (`level=info ts=... caller=... msg=...`). Tìm dòng `Loki started` và không có `level=error`.

### 3. Nói chuyện trực tiếp với Loki bằng API

Mở port-forward ở **terminal thứ 2** (để nguyên cho tới hết 3b):
```bash
kubectl -n logging port-forward svc/loki 13100:3100
```

Trạng thái và phiên bản:
```bash
curl -s localhost:13100/ready; echo
curl -s localhost:13100/loki/api/v1/status/buildinfo | jq -r .version
curl -s localhost:13100/config | grep -A3 '^compactor:'
```
- `/ready` trả `ready`. Mới khởi động có thể trả `Ingester not ready: waiting for 15s after being ready`, chờ thêm.
- `/config`: **toàn bộ** cấu hình đang chạy, cả giá trị mặc định ta không khai báo. Đây là chỗ để kiểm tra "Loki
  có thật sự dùng giá trị mình đặt không".

**Đẩy log tay.** Loki nhận JSON gồm danh sách stream, mỗi stream có bộ nhãn và danh sách cặp
`[timestamp nano giây, dòng log]`:
```bash
curl -s -o /dev/null -w '%{http_code}\n' -H 'Content-Type: application/json' \
  -X POST localhost:13100/loki/api/v1/push --data-raw \
  "{\"streams\":[{\"stream\":{\"job\":\"manual\",\"level\":\"info\"},\"values\":[[\"$(date +%s%N)\",\"xin chao loki\"]]}]}"
curl -s -o /dev/null -w '%{http_code}\n' -H 'Content-Type: application/json' \
  -X POST localhost:13100/loki/api/v1/push --data-raw \
  "{\"streams\":[{\"stream\":{\"job\":\"manual\",\"level\":\"error\"},\"values\":[[\"$(date +%s%N)\",\"loi gia: ket noi DB that bai\"]]}]}"
```
- `-w '%{http_code}\n'`: chỉ in mã HTTP. Kỳ vọng **204** (thành công, không có nội dung trả về).
- `$(date +%s%N)`: thời điểm hiện tại tính bằng nano giây. Loki từ chối dòng cũ hơn 7 ngày
  (`reject_old_samples_max_age`).
- 2 lệnh có `level` khác nhau → **2 stream**.

**Đọc lại bằng LogQL:**
```bash
curl -s localhost:13100/loki/api/v1/labels | jq -c .data
curl -s localhost:13100/loki/api/v1/label/level/values | jq -c .data
curl -s -G localhost:13100/loki/api/v1/query_range --data-urlencode 'query={job="manual"}' --data-urlencode 'since=1h' \
  | jq -c '.data.result[] | [.stream, .values]'
curl -s -G localhost:13100/loki/api/v1/query_range --data-urlencode 'query={job="manual"} |= "DB"' --data-urlencode 'since=1h' \
  | jq -c '.data.result[] | [.stream, .values]'
```
- `curl -G --data-urlencode`: gửi tham số trên URL (GET) và tự mã hoá ký tự đặc biệt (`{`, `"`, `|`).
- `{job="manual"}`: **bộ chọn stream** (bắt buộc, ít nhất 1 nhãn). Kỳ vọng 2 stream.
- `|= "DB"`: **lọc dòng** chứa chữ `DB`. Kỳ vọng chỉ còn stream `level="error"`.
- `since=1h`: khoảng thời gian 1 giờ gần nhất (mặc định của `query_range`).

### 4. Prometheus thu metrics của Loki

```bash
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=up%7Bnamespace%3D%22logging%22%7D' \
  | jq -c '.data.result[] | [.metric.job, .metric.pod, .value[1]]'
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=loki_ingester_memory_streams' \
  | jq -c '.data.result[] | [.metric.pod, .value[1]]'
```
- Câu 1 là PromQL `up{namespace="logging"}` đã mã hoá URL (`%7B` = `{`, `%3D` = `=`, `%22` = `"`, `%7D` = `}`).
  Kỳ vọng `["logging/loki","loki-0","1"]`. Target mới có thể mất ~30 s mới xuất hiện.
- Câu 2: số stream đang nằm trong RAM ingester. Kỳ vọng `2` (2 stream `job="manual"`).

### 5. Thêm datasource Loki vào Grafana

`monitoring/kps-values.yaml` đã thêm `grafana.additionalDataSources` (mục Loki, `uid: loki`). Xem trước những gì
thay đổi trên cluster, rồi upgrade:
```bash
helm template kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 -n monitoring \
  -f monitoring/kps-values.yaml | grep -B3 -A12 'name: Loki'
helm upgrade kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack --version 96.9.1 -n monitoring \
  -f monitoring/kps-values.yaml
helm history kps -n monitoring | tail -2
```
- Chỉ ConfigMap `kps-grafana-datasource` đổi. Pod Grafana **không restart**: sidecar `grafana-sc-datasources` thấy
  ConfigMap đổi, ghi file mới rồi gọi API reload của Grafana (giống sidecar dashboard ở 2f).
- Kỳ vọng `helm history`: revision **4** `deployed`.

Kiểm tra sidecar đã reload:
```bash
kubectl -n monitoring logs deploy/kps-grafana -c grafana-sc-datasources --tail=5
kubectl -n monitoring get pod -l app.kubernetes.io/name=grafana
```
- Log có dòng ghi file `datasource.yaml` và dòng gọi reload trả `200`. Pod Grafana vẫn là pod cũ (cột AGE).

Mở Grafana (port-forward như 2c, terminal thứ 3):
```bash
kubectl -n monitoring port-forward svc/kps-grafana 13000:80
```
1. http://localhost:13000 → **Connections → Data sources → Loki** → kéo xuống bấm **Test**. Kỳ vọng
   "Data source successfully connected". Không có nút Save vì datasource được provision (`editable: false`).
2. **Explore** → chọn datasource **Loki** → chế độ **Code** → gõ `{job="manual"}` → **Run query**. Thấy 2 dòng vừa đẩy,
   kèm biểu đồ số dòng theo thời gian ở trên.
3. Thử `{job="manual", level="error"}` và `{job="manual"} != "loi"` (`!=` = **không** chứa).

### 6. Tài nguyên

```bash
kubectl -n logging top pod --containers
kubectl describe node rke2-master | grep -A6 'Allocated resources'
```
- Kỳ vọng `loki` ~100–200Mi RAM khi chưa có log thật, sidecar ~30–60Mi.
- Master: CPU request +100m (~1495m), RAM request +384Mi (~5560Mi, ~71%).

### Kết quả

| Kiểm tra | Kỳ vọng | Thực tế |
|---|---|---|
| `loki-0` | `2/2 Running` trên `rke2-master` | `2/2 Running` trên `rke2-master`, restart 0 |
| PVC `storage-loki-0` | 5Gi, `longhorn-db`, `Bound` | đúng |
| `/ready`, version | `ready`, `3.6.21` | `ready`, `3.6.21`. Trang gốc `/` trả 404: Loki không có UI, xem log qua Grafana |
| Push 2 dòng | 204, 204 | 204, 204 (`loki_distributor_lines_received_total` = 2) |
| `{job="manual"}` / `\|= "DB"` | 2 stream / 1 stream | 2 / 1 |
| `up{namespace="logging"}` | 1 | 1 (job `logging/loki`) |
| `loki_ingester_memory_streams` | 2 | 2 (`tenant="fake"`) |
| kps revision, Grafana pod | 4, không restart | 4 (30/12 04:31 UTC), pod Grafana giữ nguyên |
| Datasource Loki Test + Explore | OK, thấy 2 dòng | OK |
| RAM `loki` / sidecar | | 69Mi / 71Mi (CPU 4m / 1m) |
| Master request CPU / RAM | ~1495m / ~5560Mi | 1495m (74%) / 5560Mi (71%) |

Tắt các port-forward (Ctrl+C) khi xong. Hai dòng `job="manual"` để nguyên, 7 ngày sau tự bị xoá (thử retention).

### Gỡ (nếu cần)

```bash
helm uninstall loki -n logging
kubectl -n logging delete pvc storage-loki-0       # Retain: helm không xoá PVC, phải xoá tay (mất hết log)
```
Bỏ mục Loki trong `grafana.additionalDataSources` của `monitoring/kps-values.yaml` rồi `helm upgrade kps` như bước 5.

### Commit

```bash
cd ~/hospital-platform
git add logging/loki-values.yaml monitoring/kps-values.yaml docs/03-logging.md README.md
git commit -m "Add Loki and Grafana datasource"
git push
```

---

## 3c. Thu log bằng Grafana Alloy

Mục tiêu: mọi log container (trừ MongoDB), log `rke2-server`/`rke2-agent` trong journald và mọi Event của K8s
**tự chảy vào Loki** vài giây sau khi được ghi. Health check của OpenEMR bị bỏ, mật khẩu bị che **trước khi**
rời node. Cuối bước này, xoá pod thì log vẫn còn: giới hạn số 2 của `kubectl logs` ở 3a không còn nữa.

### Alloy là gì

- **Grafana Alloy** là collector của Grafana. Nó thay **Promtail** (agent log cũ của Loki, đã dừng phát triển) và
  Grafana Agent. Cùng 1 binary thu được log, metrics, trace (OpenTelemetry). Ở đây chỉ dùng phần log.
- Cấu hình viết bằng **cú pháp Alloy** (file `.alloy`), gồm các **component** nối thành đồ thị:
  ```alloy
  loki.source.file "pods" {                      // <loại component> "<tên tự đặt>" {
    targets    = local.file_match.pods.targets    //   tham số = giá trị, hoặc THAM CHIẾU tới output component khác
    forward_to = [loki.process.pods.receiver]     //   đẩy log sang component kế tiếp
  }
  ```
  Tham chiếu `local.file_match.pods.targets` nghĩa là "dùng output `targets` của component `local.file_match`
  tên `pods`". Output đổi (ví dụ có pod mới) thì component phía sau tự cập nhật. Giống ý tưởng operator: khai báo
  trạng thái mong muốn, Alloy tự giữ cho đúng.
- Có **giao diện web** (cổng 12345) vẽ đồ thị component, xem từng component đang làm gì. Rất tiện để học và gỡ lỗi.

### Kiến trúc

```mermaid
flowchart LR
  subgraph each[Mỗi node: DaemonSet alloy]
    DK[discovery.kubernetes<br/>pod trên node này] --> DR[discovery.relabel<br/>nhãn + đường dẫn file]
    DR --> FM[local.file_match] --> SF[loki.source.file<br/>tail file]
    SF --> PR[loki.process<br/>cri, bỏ health check,<br/>che mật khẩu]
    SJ[loki.source.journal<br/>rke2-server/agent] --> W1[loki.write]
    PR --> W1
  end
  subgraph one[Deployment alloy-events: 1 pod]
    EV[loki.source.kubernetes_events] --> PE[loki.process<br/>nhãn type, kind] --> W2[loki.write]
  end
  API[kube-apiserver] --> DK & EV
  W1 & W2 --> L[(Loki)]
```

- **2 release của cùng 1 chart** `grafana/alloy`, mỗi release 1 file values + 1 file config:

| Release | Kiểu | Đọc | File |
|---|---|---|---|
| `alloy` | **DaemonSet** (1 pod/node, cả 3 node) | file log của node mình + journald | [`logs-values.yaml`](../logging/alloy/logs-values.yaml), [`logs.alloy`](../logging/alloy/logs.alloy) |
| `alloy-events` | **Deployment** 1 pod (worker) | Events qua API | [`events-values.yaml`](../logging/alloy/events-values.yaml), [`events.alloy`](../logging/alloy/events.alloy) |

- Vì sao Events không đặt trong DaemonSet? Event đến từ API server, không gắn với node. 3 pod cùng đọc thì mỗi Event
  bị lưu **3 lần**. Pod log thì ngược lại: file chỉ nằm trên node chạy pod, nên **mỗi node phải có 1 Alloy**.

### Đọc config `logs.alloy`

File có comment từng khối. Các điểm chính:

**1. Chỉ nhìn pod trên node mình.** `discovery.kubernetes` hỏi API danh sách pod, lọc
`spec.nodeName=<node>`. Chart đặt biến môi trường `HOSTNAME` = tên node (`fieldRef: spec.nodeName`).

**2. Relabel: từ metadata của pod ra nhãn Loki.** Discovery trả về mỗi container 1 "target" với hàng chục nhãn tạm
`__meta_kubernetes_...`. Rule `discovery.relabel` chọn ra nhãn giữ lại (nhãn bắt đầu bằng `__` bị bỏ ở cuối):

| Nhãn | Lấy từ | Ví dụ |
|---|---|---|
| `namespace` | namespace của pod | `openemr` |
| `pod` | tên pod | `openemr-546d8b8774-8qn76` |
| `container` | tên container | `openemr` |
| `node` | node chạy pod | `rke2-worker` |
| `app` | nhãn pod `app.kubernetes.io/name`, không có thì `app` | `openemr`, `loki` |
| `stream` | do `stage.cri` thêm | `stdout` / `stderr` |
| `job="journal"`, `unit`, `node` | journald | `unit="rke2-agent.service"` |
| `job`, `namespace`, `type`, `kind`, `instance` | Events | `type="Warning"`, `kind="Pod"` |

Rule `action = "drop"` cho `namespace="mongodb"` bỏ hẳn target đó: Alloy không mở file của MongoDB.

**3. Đường dẫn file, và bẫy static pod.** Từ uid + tên container, rule ghép ra
`__path__ = /var/log/pods/*<uid>/<container>/*.log`. Nhưng **static pod** (etcd, kube-apiserver, kube-proxy... do
RKE2 tạo từ file manifest trên node) có 2 id khác nhau:
```bash
kubectl -n kube-system get pod kube-proxy-rke2-worker \
  -o jsonpath='uid:  {.metadata.uid}{"\n"}hash: {.metadata.annotations.kubernetes\.io/config\.hash}{"\n"}'
ssh -i ~/.ssh/devops-rke2 ubuntu@172.31.8.210 'sudo ls /var/log/pods | grep kube-proxy'
```
Kết quả 30/12:
```
uid:  4daebf38-0a29-4363-8a52-ce6f63970e2f
hash: 89d8d9a035664f044222020bd5d32421
kube-system_kube-proxy-rke2-worker_89d8d9a035664f044222020bd5d32421
```
Pod ta thấy qua API chỉ là **mirror pod** (bản sao để hiển thị). Thư mục log dùng **hash** của file manifest. Rule thứ
hai ghi đè `__path__` bằng annotation `kubernetes.io/config.hash` khi annotation có mặt. Thiếu rule này thì toàn bộ
log control plane bị bỏ sót mà không báo lỗi gì.

**4. `loki.process`: xử lý từng dòng, theo thứ tự.**
- `stage.cri`: tách định dạng CRI (3a). Giữ nội dung, lấy timestamp của containerd làm thời gian của dòng, thêm nhãn
  `stream`, ghép các mảnh `P` thành 1 dòng.
- `stage.label_drop "filename"`: `loki.source.file` tự thêm nhãn `filename` (đường dẫn đầy đủ, đổi theo từng pod).
  Bỏ đi cho đỡ thừa.
- `stage.match` + `action = "drop"`: bỏ dòng khớp selector LogQL `{namespace="openemr", container="openemr"} |= "GET /meta/health/"`.
  Đếm vào metric `loki_process_dropped_lines_total{reason="healthcheck"}`.
- `stage.replace`: regex có **nhóm bắt** `(...)`. Chỉ phần nằm trong nhóm bị thay bằng `****`, nên tên trường vẫn
  còn, dễ đọc. Hai regex: `password=`, `"password":`, `pwd`, `token`, `secret`, và `IDENTIFIED BY '...'` (câu SQL
  đã làm lộ mật khẩu ở phase 1).

**5. Vị trí đọc (positions).** Alloy ghi lại "đã đọc tới byte thứ mấy của file nào" vào `--storage.path`. Chart mặc
định để ở `/tmp/alloy` trong container, pod restart là mất, và Alloy **gửi lại cả file** (log trùng). Ta mount
hostPath `/var/lib/alloy` của node vào đó.

**6. journald.** `loki.source.journal` để `path` mặc định, tức đọc journal của máy đang chạy:
`/var/log/journal/<machine-id>/`. Container phải thấy `/etc/machine-id` của node mới biết thư mục nào, nên ta mount
thêm file này. Rule `keep` chỉ giữ 2 unit `rke2-server.service`, `rke2-agent.service`.

**Đã kiểm chứng trước** (trên bastion, binary Alloy v1.23.0):
- `alloy validate` cả 2 file: OK.
- Chạy thử đoạn `loki.process` trên 1 file CRI mẫu 7 dòng, đẩy ra `loki.echo` (in ra màn hình): còn 5 dòng.
  Dòng health check bị bỏ; `password=****`, `"password":"****"`, `"token": "****"`, `IDENTIFIED BY '****'`; mảnh
  `P` 16 384 ký tự + `F` ghép thành 1 dòng 16 388 ký tự; nhãn `filename` đã bỏ, có `stream`.

### Các quyết định

| # | Quyết định | Lý do |
|---|---|---|
| 1 | Đọc **file** `/var/log/pods` (`loki.source.file`), không dùng `loki.source.kubernetes` | Cách kia kéo log qua API server → kubelet, giống `kubectl logs`: tốn tải API, và node chết là hết. Đọc file là cách chuẩn, Filebeat ở 3f cũng làm vậy |
| 2 | Nhãn: `namespace, pod, container, node, app, stream` | Đủ để chọn stream, ít giá trị (3b: cardinality). IP, user, mã lỗi để trong nội dung |
| 3 | Bỏ `mongodb`, bỏ health check OpenEMR, che mật khẩu **ở collector** | Quyết định 3a. Lọc ở nguồn thì không tốn băng thông, không tốn đĩa Loki, mật khẩu không bao giờ tới Loki |
| 4 | Positions trên hostPath `/var/lib/alloy` | Restart Alloy không gửi trùng |
| 5 | Events: Deployment 1 pod riêng, trên worker | Không trùng lặp. Worker chết thì pod sang worker kia và đọc lại Events còn trong API (TTL 1h): mất tối đa vài phút, có thể trùng vài dòng. Không đặt master vì RAM master đã 71% |
| 6 | Image chạy **root**, `/var/log` mount read-only | `/var/log/pods` chỉ root đọc được (3a). Read-only: Alloy không sửa/xoá được log của node |
| 7 | `serviceMonitor.enabled: true` | Metrics Alloy (dòng đã đọc, đã gửi, đã bỏ, lỗi gửi) vào Prometheus, dùng ở 3h |
| 8 | 20m/128Mi (DaemonSet), 10m/96Mi (events), + config-reloader 10m/50Mi | Lưu lượng nhỏ (~7 MiB/ngày). Master tăng ~30m CPU, ~178Mi RAM request |

### 0. Chuẩn bị

```bash
cd ~/hospital-platform
kubectl -n logging get pod
helm search repo grafana/alloy --versions | head -3
```
- `loki-0` phải `2/2 Running` (3b). Repo `grafana` đã thêm ở 3b, chart `alloy` 1.17.0 nằm cùng repo.

### 1. Xem trước

```bash
helm template alloy grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/logs-values.yaml --set-file alloy.configMap.content=logging/alloy/logs.alloy \
  --api-versions monitoring.coreos.com/v1/ServiceMonitor | grep '^kind:' | sort | uniq -c
helm template alloy grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/logs-values.yaml --set-file alloy.configMap.content=logging/alloy/logs.alloy \
  | grep -A12 'volumeMounts:' | head -14
```
- `--set-file alloy.configMap.content=<file>`: đọc **nội dung file** làm giá trị của key `alloy.configMap.content`.
  Chart đặt nội dung đó vào ConfigMap `alloy`, mount vào `/etc/alloy/config.alloy`.
- Kỳ vọng: ClusterRole, ClusterRoleBinding, ConfigMap, **DaemonSet**, Service, ServiceAccount, ServiceMonitor.
- Mount: `config` (`/etc/alloy`), `varlog` (`/var/log`, `readOnly: true`), `machine-id`, `alloy-data` (`/var/lib/alloy`).

### 2. Cài DaemonSet `alloy`

```bash
helm install alloy grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/logs-values.yaml --set-file alloy.configMap.content=logging/alloy/logs.alloy
kubectl -n logging get pod -l app.kubernetes.io/instance=alloy -o wide -w
```
- Kỳ vọng: 3 pod `alloy-xxxxx`, **mỗi node 1 pod**, `2/2 Running` (container `alloy` + `config-reloader`). Ctrl+C.

```bash
kubectl -n logging logs ds/alloy -c alloy --tail=30 | grep -i -E 'level=(warn|error)'
```
- `logs ds/alloy`: kubectl chọn 1 pod bất kỳ của DaemonSet. Kỳ vọng không có dòng nào (hoặc chỉ vài `warn` lúc mới
  khởi động khi Loki chưa nhận kịp).
- **Lỗi `400 ... entry too far behind` / `greater_than_max_sample_age` trong ~1 phút đầu là bình thường, chỉ xảy ra
  lần đầu:**
  - Lần chạy đầu Alloy đọc mọi file log **từ đầu** (`tail_from_end = false`).
  - Loki chỉ nhận dòng **cũ hơn dòng mới nhất của cùng stream tối đa 1 giờ** (out-of-order window = `max_chunk_age`
    2h / 2), và từ chối dòng cũ hơn 7 ngày (`reject_old_samples_max_age` 168h).
  - Container từng restart có `0.log` (cũ) và `1.log` (mới). Ta đã bỏ nhãn `filename` nên 2 file **chung 1 stream**;
    Alloy đọc song song, file mới đẩy trước → dòng của file cũ bị từ chối.
  - Hậu quả: mất một phần log **lịch sử trước khi cài**. Log mới không ảnh hưởng. Vị trí đọc đã lưu ở `/var/lib/alloy`
    nên restart Alloy không đọc lại từ đầu, lỗi không lặp lại.
  - Kiểm tra lỗi đã hết và đếm số dòng bị từ chối:
    ```bash
    for p in $(kubectl -n logging get pod -l app.kubernetes.io/instance=alloy -o name); do
      kubectl -n logging logs $p -c alloy --since=5m | grep -c 'too far behind'
    done
    ```
    Kỳ vọng in `0` cho cả 3 pod (sau vài phút). Số dòng bị từ chối xem ở Prometheus:
    `sum by (reason) (loki_discarded_samples_total)`.

### 3. Xem đồ thị component trên Alloy UI

```bash
kubectl -n logging get pod -l app.kubernetes.io/instance=alloy -o wide
kubectl -n logging port-forward pod/<tên pod alloy trên rke2-master> 12345:12345
```
Mở http://localhost:12345:
1. **Graph**: đồ thị đúng như sơ đồ kiến trúc, mũi tên là `forward_to` và các tham chiếu.
2. Bấm `discovery.relabel.pods` → **Exports** → `output`: danh sách target sau relabel. Tìm `etcd` hay
   `kube-apiserver`: `__path__` chứa **hash**, không phải uid.
3. Bấm `loki.source.file.pods`: danh sách file đang tail trên master.
4. Bấm `loki.process.pods` → **Live debugging**: xem từng dòng log chạy qua theo thời gian thực. Nếu nút bị tắt thì
   bỏ qua; tính năng này mặc định tắt.

Ctrl+C khi xong.

### 4. Log đã vào Loki chưa

Dùng port-forward Loki ở 3b (`kubectl -n logging port-forward svc/loki 13100:3100` ở terminal khác):
```bash
curl -s localhost:13100/loki/api/v1/label/namespace/values | jq -c .data
curl -s localhost:13100/loki/api/v1/label/node/values | jq -c .data
curl -s localhost:13100/loki/api/v1/label/job/values | jq -c .data
```
- `namespace`: có `kube-system`, `longhorn-system`, `openemr`, `mariadb`, `databases`, `monitoring`, `logging`...
  **Không có `mongodb`**.
- `node`: 3 node. `job`: có `journal` (và `manual` từ 3b).

Trên Grafana (pf 13000) → **Explore** → Loki → **Code**, thử từng câu:

| LogQL | Thấy gì |
|---|---|
| `{namespace="openemr"}` | log OpenEMR, **không còn** dòng `/meta/health/` (có thể trống nếu không ai dùng OpenEMR: đúng, vì 100% log là health check) |
| `{namespace="kube-system", container="etcd"}` | log etcd (static pod): kiểm tra rule hash |
| `{namespace="mariadb", container="mariadb"} \|= "[Warning]"` | cảnh báo MariaDB |
| `{namespace="databases"} \| json \| level="error"` | log CNPG dạng JSON, tách trường `level` |
| `{job="journal"}` | log `rke2-server` / `rke2-agent` |
| `sum by (namespace) (count_over_time({node=~".+"}[5m]))` | số dòng/5 phút theo namespace (bấm sang dạng **Time series**) |

- `| json`: tách mọi trường của dòng JSON thành nhãn tạm, rồi `| level="error"` lọc theo trường đó.
- `count_over_time(...[5m])`: đếm số dòng trong mỗi cửa sổ 5 phút. Giống `rate` của PromQL nhưng cho log.

### 5. Cài Deployment `alloy-events`

```bash
helm install alloy-events grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/events-values.yaml --set-file alloy.configMap.content=logging/alloy/events.alloy
kubectl -n logging get pod -l app.kubernetes.io/instance=alloy-events -o wide
```
- Kỳ vọng: 1 pod `alloy-events-...` `2/2 Running` trên 1 worker.

Trên Explore:
```
{job="integrations/kubernetes/eventhandler"}
{job="integrations/kubernetes/eventhandler", type="Warning"}
```
- Mỗi Event là 1 dòng logfmt: `name=... kind=Pod action=... reason=Scheduled type=Normal ... msg="..."`.
- Lúc mới cài, Alloy đọc lại các Event còn trong API (trong 1 giờ gần nhất).

### 6. Thử lại bài 3a: xoá pod mà log vẫn còn

Tạo lại `log-demo`, thêm 1 dòng chứa mật khẩu giả để thử che:
```bash
kubectl run log-demo --image=busybox:1.37 --restart=Never -- \
  sh -c 'echo "login user=demo password=abc123"; i=0; while true; do i=$((i+1)); echo "info: dong $i"; echo "error: loi gia $i" >&2; sleep 5; done'
sleep 40
kubectl delete pod log-demo
kubectl logs log-demo
```
- `kubectl logs` báo `NotFound` như 3a.

Hỏi Loki:
```bash
curl -s -G localhost:13100/loki/api/v1/query_range --data-urlencode 'query={namespace="default", pod="log-demo"}' \
  --data-urlencode 'since=10m' --data-urlencode 'limit=5' | jq -r '.data.result[] | .stream.stream as $s | .values[] | $s + "  " + .[1]'
curl -s -G localhost:13100/loki/api/v1/query_range --data-urlencode 'query={namespace="default"} |= "password"' \
  --data-urlencode 'since=10m' | jq -r '.data.result[].values[][1]'
curl -s -G localhost:13100/loki/api/v1/query_range \
  --data-urlencode 'query={job="integrations/kubernetes/eventhandler"} |= "log-demo"' \
  --data-urlencode 'since=10m' | jq -r '.data.result[].values[][1]' | grep -o 'reason=[A-Za-z]*' | sort | uniq -c
```
- Câu 1: log của pod đã xoá **vẫn còn**, có cả `stdout` và `stderr`.
- Câu 2: `login user=demo password=****`.
- Câu 3: Events của pod: `Scheduled`, `Pulled`, `Created`, `Started`, `Killing`. Sau 1 giờ `kubectl get events`
  không còn, nhưng Loki giữ 7 ngày.

### 7. Metrics của Alloy và Loki

```bash
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=up%7Bnamespace%3D%22logging%22%7D' \
  | jq -c '.data.result[] | [.metric.job, .metric.pod, .value[1]]'
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=sum%20by%20(reason)(loki_process_dropped_lines_total)' \
  | jq -c '.data.result[] | [.metric.reason, .value[1]]'
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=sum(rate(loki_distributor_bytes_received_total%5B30m%5D))*86400/1048576' \
  | jq -r '.data.result[0].value[1]'
kubectl get --raw '/api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/query?query=loki_ingester_memory_streams' \
  | jq -r '.data.result[0].value[1]'
```
- Câu 1 (`up{namespace="logging"}`): 5 target = 1. `logging/loki` + 3 pod `alloy` + 1 pod `alloy-events`.
- Câu 2 (`sum by (reason)(loki_process_dropped_lines_total)`): `healthcheck` tăng ~1000/giờ.
- Câu 3: tốc độ Loki nhận (byte/giây trung bình 30 phút) × 86400 giây / 1 MiB = **MiB/ngày**. So với dự đoán ~7 MiB
  ở 3a. Chạy sau khi Alloy đã chạy ≥ 30 phút. Lúc mới cài con số cao hơn vì Alloy gửi lại log cũ trong các file.
- Câu 4: số stream. Mỗi container đang chạy là ~1–2 stream (stdout/stderr), cộng journald và Events.

### 8. Tài nguyên

```bash
kubectl -n logging top pod --containers
kubectl describe node rke2-master | grep -A6 'Allocated resources'
```
- Kỳ vọng `alloy` ~60–120Mi mỗi pod, `loki` tăng lên ~100–200Mi.
- Master: CPU request ~1525m, RAM ~5738Mi (~73%).

### Kết quả

| Kiểm tra | Kỳ vọng | Thực tế |
|---|---|---|
| Pod `alloy` | 3 pod `2/2`, mỗi node 1 | 3 pod `2/2`, mỗi node 1, restart 0 (cài 08:51, rev 2 lúc 09:44) |
| Pod `alloy-events` | 1 pod `2/2` trên worker | 1 pod `2/2` trên `rke2-worker` |
| `namespace` trong Loki | không có `mongodb` | 10 namespace, không có `mongodb` |
| `{namespace="kube-system", container="etcd"}` | có log (rule hash static pod) | 58 dòng/giờ |
| `{namespace="openemr"}` | không có `/meta/health/` | 0 dòng health; 3 giờ qua OpenEMR chỉ in health check (3060 dòng) nên Loki không có dòng nào mới |
| `{job="journal"}` | có log `rke2-server`/`rke2-agent` | 12 giờ: master 366 (`rke2-server`), worker 65, worker-2 64 (`rke2-agent`; worker im lặng từ 01:41) |
| Events | có, nhãn `type`, `kind` | 44 event/giờ: Pod 39, DaemonSet 3, Deployment 1, ReplicaSet 1 (đều `Normal`) |
| `log-demo` sau khi xoá | log còn trong Loki, `password=****`, 5 reason Events | còn; `login user=demo password=****`; Scheduled, Pulled, Created, Started, Killing |
| `up{namespace="logging"}` | 5 target = 1 | 5/5 = 1 (loki, 3 alloy, alloy-events) |
| `dropped{reason="healthcheck"}` | tăng ~1000/giờ | ~1019/giờ (tổng 8196 sau ~55 phút) |
| Lượng log vào Loki | ~7 MiB/ngày | ~18 MiB/ngày (rate 30m). Phần lớn là log của chính Loki: mỗi query in 1 dòng `metrics.go` (350 KB/30 phút lúc đang thử Explore); `calico-node` ~108 KB/30 phút. Lúc không ai query sẽ thấp hơn |
| Dòng cũ bị Loki từ chối lúc cài | chỉ lúc khởi động | 28 581 `too_far_behind` + 2 785 `greater_than_max_sample_age`, chỉ 08:51:08–08:51:13, sau đó 0 |
| Số stream | | 32 |
| RAM `alloy` (3 pod) / `alloy-events` / `loki` | | 72–87Mi mỗi pod (+ reloader ~7Mi) / 43Mi / 93Mi + sidecar 75Mi; CPU alloy 9–15m |
| Master request CPU / RAM | ~1525m / ~5738Mi | 1525m / 5738Mi (khớp); worker 970m/2596Mi, worker-2 820m/2130Mi |

Tắt các port-forward khi xong.

### Sửa config sau này

Sửa `logging/alloy/logs.alloy` rồi:
```bash
helm upgrade alloy grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/logs-values.yaml --set-file alloy.configMap.content=logging/alloy/logs.alloy
```
ConfigMap đổi → sidecar `config-reloader` gọi `/-/reload` của Alloy → config mới chạy **không restart pod**. Config
sai thì Alloy giữ config cũ và ghi lỗi vào log. Kiểm tra bằng
`kubectl -n logging logs ds/alloy -c alloy --tail=20`.

### Gỡ (nếu cần)

```bash
helm uninstall alloy-events -n logging
helm uninstall alloy -n logging
```
Log đã gửi vẫn ở trong Loki. Thư mục `/var/lib/alloy` (positions) còn lại trên 3 node, cài lại sẽ đọc tiếp từ đó.

### Commit

```bash
cd ~/hospital-platform
git add logging/alloy/ docs/03-logging.md README.md
git commit -m "Collect logs with Grafana Alloy"
git push
```

---

## 3d. LogQL, ô log trên dashboard, và 3 vấn đề tìm thấy khi dùng thật

Mục tiêu:
- Viết được LogQL: lọc dòng, tách trường (JSON, logfmt, pattern), đếm thành số liệu như PromQL.
- Thêm hàng **Log (Loki)** vào dashboard `Hospital platform / Overview` của 2f, vẫn theo kiểu dashboard as code.
- Sửa 3 vấn đề tìm thấy khi soạn bài này trên dữ liệu thật (ở bước 1).
- Đo lại lượng log lúc cluster rảnh (3c đo lúc đang thử Explore nên bị đội lên).

### Lý thuyết: một câu LogQL gồm những gì

```mermaid
flowchart LR
  S["1. Stream selector<br/>{namespace=&quot;databases&quot;}<br/>(chọn stream theo nhãn, dùng index)"]
  F["2. Line filter<br/>|= &quot;ERROR&quot;  != &quot;x&quot;  |~ &quot;regex&quot;<br/>(quét chữ thô, nhanh)"]
  P["3. Parser<br/>| json  | logfmt  | pattern  | regexp<br/>(tách trường từ nội dung)"]
  LF["4. Label filter<br/>| status >= 500<br/>| detected_level=&quot;error&quot;"]
  FMT["5. line_format<br/>(viết lại dòng cho dễ đọc)"]
  S --> F --> P --> LF --> FMT
  FMT -- "bọc trong count_over_time / rate / sum by" --> M["Metric query<br/>(ra số theo thời gian, vẽ biểu đồ)"]
```

- **Log query** trả về các dòng log. **Metric query** bọc log query trong một hàm như `count_over_time(...[5m])`,
  `rate(...)` hoặc `bytes_over_time(...)`, rồi gom bằng `sum by (...)` giống PromQL. Kết quả là số theo thời gian.
- Bắt buộc có ít nhất 1 matcher trong `{}` không khớp chuỗi rỗng. `{namespace=~".+"}` được, `{}` thì không.
- Thứ tự viết cho nhanh: thu hẹp bằng **nhãn** trước, rồi **line filter**, rồi mới **parser**. Parser chạy trên
  mọi dòng còn lại nên đắt nhất.

Ba loại "trường" có thể lọc:

| Loại | Ví dụ | Từ đâu ra | Có index? |
|---|---|---|---|
| **Nhãn stream** | `namespace`, `pod`, `container`, `node`, `app`, `job`, `unit`, `stream`, `service_name` | Alloy gắn (3c); riêng `service_name` do Loki 3 tự thêm (lấy từ `app` hoặc `container`) | Có: dùng trong `{}` |
| **Structured metadata** | `detected_level`, `level` | Loki 3 tự đoán (`discover_log_levels: true`) hoặc Alloy gửi kèm | Không, nhưng lưu sẵn: lọc bằng `\| detected_level="error"` mà không cần parser |
| **Trường parse** | `status`, `method`, `record_error_severity` | Parser tạo ra lúc query | Không: mỗi lần query phải tách lại |

`detected_level` chỉ là **đoán** dựa trên nội dung như `level=error`, `"level":"error"`, `[ERROR]` hay `E1231`. Bước 1
cho thấy nó đoán sai ở 2 app.

### Đọc trước: 3 vấn đề tìm thấy khi soạn 3d (31/12)

**Vấn đề 1: `alloy-events` không gửi Event nào từ lúc bật cluster sáng nay.**
- Log pod lúc 01:27:51: `event watcher exited with error ... failed to configure informers: failed to get server
  groups: Get "https://10.43.0.1:443/api": dial tcp 10.43.0.1:443: i/o timeout`, rồi `stopping watcher for events`.
- Lúc node vừa khởi động, mạng pod chưa tới được IP Service của API server khoảng 30 giây. Component
  `loki.source.kubernetes_events` thử 1 lần, thất bại, dừng hẳn và **không thử lại**. Trong khi đó trang component
  của Alloy vẫn báo `healthy`, và `last_event_timestamp` là `1970-01-01`, tức chưa từng nhận Event nào.
- Hậu quả: panel Events trống, và `kubectl get events` vẫn thấy Warning (`FailedMount`, `Unhealthy`...) nhưng Loki
  không có. Restart pod cũng chỉ là chữa tạm, lần bật cluster sau sẽ lặp lại.
- Sửa: thêm **init container** `wait-apiserver` (busybox `nc -z`) vào `events-values.yaml`. Nó chờ tới khi API trả
  lời qua TCP rồi Alloy mới chạy. Init container chạy lại mỗi lần pod được tạo lại, kể cả sau khi node reboot.
- Bài học: "pod Running, component healthy" chưa chắc là dữ liệu đang chảy. Phải nhìn **dữ liệu ở đầu ra** (3g sẽ
  thêm alert khi lâu không có Event).

**Vấn đề 2: Loki tự ghi log về chính các query của nó.**
- Mỗi query Loki in 3–4 dòng info: `caller=metrics.go` (thống kê query), `table_manager.go` ("get or create table")
  và `engine.go`. Alloy thu các dòng này rồi gửi ngược vào Loki.
- Đo trong 30 phút có query (31/12): Loki chiếm 447 KB trên tổng ~580 KB. Riêng `metrics.go:237` là 201 KB,
  `metrics.go:409` 56 KB, `table_manager.go` 51 KB, `engine.go` 25 KB. Mở dashboard có 8 ô log, mỗi 30 s làm mới 1 lần,
  là Loki tự sinh vài trăm dòng mỗi phút.
- Sửa: thêm `stage.match` vào `logs.alloy` để bỏ các dòng `level=info` của 3 file đó, với lý do đếm là
  `loki_query_log`. Thời gian query đã có ở Prometheus (`loki_request_duration_seconds`); dòng warn/error vẫn giữ.

**Vấn đề 3: Loki đoán sai mức log của Postgres và OpenEMR.**

| App | Dòng log | Loki đoán | Thật |
|---|---|---|---|
| Postgres (CNPG) | `{"level":"info", ..., "record":{"error_severity":"ERROR","message":"cannot advance replication slot ..."}}` | `info` | `error` |
| Postgres (CNPG) | `... "error_severity":"FATAL","message":"the database system is starting up"` | `info` | `fatal` |
| OpenEMR (Apache) | `[Thu Dec 31 01:29:45 2026] [ssl:warn] [pid 1:tid 1] AH01906: ...` | `unknown` | `warn` |
| OpenEMR (Apache) | `[...] [php:error] [...] PHP Fatal error: ...` | `unknown` | `error` |
| OpenEMR (Apache) | `127.0.0.1 - - [...] "GET /x HTTP/1.1" 500 ...` | `unknown` | lỗi server |

- CNPG bọc mọi dòng của Postgres trong `"level":"info"`; mức thật nằm sâu trong `record.error_severity`. Apache dùng
  dạng `[module:level]` mà Loki không nhận ra. Vì vậy ô "dòng mức error" sẽ **bỏ sót lỗi của chính 2 app quan trọng
  nhất**.
- Sửa ở Alloy: tách mức thật (`stage.json` cho Postgres, `stage.regex` cho Apache), đổi sang tên của Loki
  (`debug/info/warn/error/fatal/critical`) bằng `stage.template`, rồi gửi kèm dòng log dưới dạng structured metadata
  `level` (`stage.structured_metadata`). Với access log: 5xx là `error`, 4xx là `warn`, còn lại `info`.
- Loki thấy có sẵn `level` thì **dùng nguyên giá trị đó** làm `detected_level`, không đoán nữa. Đã thử trên một Loki
  3.6.21 chạy tạm: gửi `level=crit` thì Loki ghi `crit` chứ không đổi thành `critical`, nên Alloy phải tự đổi tên.
- Đã kiểm trước bằng Alloy v1.23.0 + Loki 3.6.21 chạy trong Docker trên bastion, với 9 kiểu dòng Apache và 5 kiểu dòng
  CNPG: tất cả ra đúng mức. Dòng không khớp regex (vd `Generating a RSA private key`) không bị gắn gì, để Loki đoán
  như cũ.
- Chỉ áp dụng cho **dòng mới**; dòng cũ trong Loki giữ mức đã đoán.

### Các quyết định

| # | Quyết định | Lý do |
|---|---|---|
| 1 | Sửa `alloy-events` bằng init container chờ API, không dùng liveness probe | Component vẫn báo healthy nên probe không phát hiện được; nguyên nhân là chạy quá sớm |
| 2 | Bỏ log query của Loki ở Alloy, không hạ `log_level` của Loki xuống warn | Hạ level thì mất cả log info hữu ích (khởi động, compactor, flush) |
| 3 | Chuẩn hoá mức log ở **collector**, không viết regex riêng trong từng query | Viết 1 lần, mọi query/ô/alert sau này (3g) chỉ cần `detected_level`. 3f làm tương tự ở Logstash để so sánh công bằng |
| 4 | Không biến `level` thành **nhãn** stream | Nhãn mới nhân số stream lên (mỗi mức 1 stream); structured metadata lọc được mà không tăng stream |
| 5 | Ô log dùng `$__auto` cho cửa sổ thời gian | Grafana tự chọn theo khoảng thời gian đang xem, giống `$__rate_interval` bên Prometheus |
| 6 | Thêm hàng Log vào dashboard sẵn có, không tạo dashboard mới | Xem metrics và log cùng 1 màn hình, cùng trục thời gian: alert đỏ ở trên, log lỗi ở dưới |

### 0. Chuẩn bị

```bash
cd ~/hospital-platform
git pull
kubectl -n monitoring port-forward svc/kps-grafana 13000:80        # terminal 1
kubectl -n openemr port-forward svc/openemr 18081:80               # terminal 2 (dùng ở bài 2.6 và bước 4)
```
Mở Grafana `http://localhost:13000` → **Explore** → datasource **Loki** → chế độ **Code**.

### 1. Áp dụng 3 bản sửa

**1a. `alloy-events` chờ API server:**
```bash
helm upgrade alloy-events grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/events-values.yaml --set-file alloy.configMap.content=logging/alloy/events.alloy
kubectl -n logging get pod -l app.kubernetes.io/instance=alloy-events -o wide -w
```
- Pod mới hiện `Init:0/1` rồi `2/2 Running` sau vài giây (lúc này API đã sẵn sàng nên chờ rất ngắn). Ctrl+C.

```bash
kubectl -n logging logs deploy/alloy-events -c wait-apiserver
```
- `-c wait-apiserver`: xem log của init container. Kỳ vọng `API server reachable`.

Trên Explore:
```logql
{job="integrations/kubernetes/eventhandler"}
```
- Lúc khởi động, Alloy đọc toàn bộ Event K8s còn giữ (1 giờ gần nhất), nên thấy ngay vài chục dòng.

**1b + 1c. Bỏ log query của Loki, gắn mức log cho Postgres và OpenEMR:**
```bash
helm upgrade alloy grafana/alloy --version 1.17.0 -n logging \
  -f logging/alloy/logs-values.yaml --set-file alloy.configMap.content=logging/alloy/logs.alloy
```
- Chỉ ConfigMap thay đổi, pod **không restart**. Sidecar `config-reloader` thấy file mới và bảo Alloy nạp lại (3c).
  Chờ khoảng 1 phút (kubelet cập nhật file ConfigMap trong pod theo chu kỳ).

```bash
kubectl -n logging get pod -l app.kubernetes.io/instance=alloy
kubectl -n logging logs ds/alloy -c config-reloader --tail=3
```
- Cột RESTARTS không đổi. Log reloader có dòng `msg="Reload triggered"` mới (mỗi pod 1 lần).

Kiểm tra bằng PromQL (Grafana → Explore → datasource **Prometheus**), sau vài phút:
```promql
sum by (reason) (loki_process_dropped_lines_total)
```
- Có thêm `reason="loki_query_log"` và số đang tăng.

### 2. Bài tập LogQL trên dữ liệu thật

Chạy từng câu trên Explore (Loki, Code), khoảng thời gian **Last 6 hours** trừ khi ghi khác. Cột "Thấy gì" là kết quả
lúc soạn (31/12, sáng vừa bật cluster).

**2.1. Chọn stream bằng nhãn**

| Câu | Thấy gì |
|---|---|
| `{namespace="mariadb"}` | Log của 3 pod MariaDB (container `mariadb`, `agent`, `init`) và exporter metrics |
| `{namespace="mariadb", container="mariadb"}` | Chỉ log server MariaDB (`[Note]`, `[Warning]`, `[ERROR]`) |
| `{namespace="kube-system", pod=~"etcd-.*\|kube-apiserver-.*"}` | Log control plane: static pod, có được nhờ rule hash của 3c |
| `{job="journal", unit="rke2-agent.service"}` | Log dịch vụ RKE2 trên 2 worker |

- `=` bằng, `!=` khác, `=~` khớp regex, `!~` không khớp regex. Regex của Loki luôn khớp **cả chuỗi**: `pod=~"etcd"` sẽ
  không ra gì, phải viết `"etcd-.*"`.
- Nhìn biểu đồ **Logs volume** phía trên kết quả: số dòng theo thời gian, tô màu theo mức log. Lúc 01:27–01:30 (bật
  cluster) có một cột cao.

**2.2. Lọc theo nội dung (line filter)**

```logql
{namespace="mariadb", container="mariadb"} |= "[ERROR]"
```
- `|=` là "chứa chuỗi" (phân biệt hoa thường). Lúc soạn: 4 dòng `Slave I/O: error connecting to master
  'repl@mariadb-0...'` lúc 01:29 khi replica khởi động trước primary. Lỗi tạm thời, tự hết.

```logql
{namespace="mariadb", container="mariadb"} |= "Slave" != "error"
```
- Nối nhiều filter: chứa `Slave` **và** không chứa `error`. Thấy các dòng replica nối lại thành công.

```logql
{namespace="kube-system"} |~ "(?i)leader ?election|acquired lease"
```
- `|~` là regex. `(?i)` bỏ phân biệt hoa thường. Thấy controller-manager và scheduler giành lại lease sau khi bật
  cluster.

**2.3. Mức log (`detected_level`)**

```logql
{namespace=~".+"} | detected_level=~"error|fatal|critical"
```
- Lọc theo structured metadata, không cần parser. Mở 1 dòng (bấm vào) để xem **Fields**: `detected_level`, và
  `level` nếu do Alloy gắn.
- Sau bước 1c, dòng FATAL mới của Postgres sẽ có `detected_level=fatal` thay vì `info`.

**2.4. Tách JSON: log Postgres (CNPG)**

```logql
{namespace="databases", container="postgres"} | json
```
- Bấm vào 1 dòng: thấy các trường `level`, `logger`, `logging_pod`, `record_error_severity`, `record_message`... Parser
  `json` làm phẳng object lồng nhau bằng dấu `_`, nên `record.error_severity` thành `record_error_severity`.

```logql
{namespace="databases", container="postgres"} |= "error_severity" | json
  | record_error_severity=~"WARNING|ERROR|FATAL|PANIC"
  | line_format "{{.logging_pod}} {{.record_error_severity}}: {{.record_message}}"
```
- `|= "error_severity"` lọc trước bằng chữ, nhanh hơn để parser chạy trên mọi dòng.
- `line_format` viết lại dòng theo template Go: `{{.tên_trường}}`.
- Lúc soạn thấy: `pg-3 FATAL: the database system is starting up` (client nối vào lúc Postgres đang khởi động) và
  `pg-1 ERROR: cannot advance replication slot to 0/A4079C78, minimum is 0/A5000110` (replica vừa bật, slot tạm
  chậm). Cả 2 là lỗi lúc khởi động, tự hết.

**2.5. Tách logfmt: Events K8s**

```logql
{job="integrations/kubernetes/eventhandler"} | logfmt | reason=~"Killing|Started|BackOff|FailedMount"
  | line_format "{{.kind}}/{{.name}}  {{.reason}}: {{.msg}}"
```
- Event được Alloy ghi dạng `key=value` (logfmt), nên `| logfmt` tách ra `name`, `reason`, `msg`, `count`...
- Nhãn `type` (Normal/Warning) và `kind` (Pod/Deployment...) đã là nhãn stream (3c), lọc trong `{}` cho nhanh:
  `{job="integrations/kubernetes/eventhandler", type="Warning"}`.

**2.6. Tách bằng pattern: access log của OpenEMR**

Tạo vài request thật trước: mở `http://localhost:18081`, đăng nhập `admin`, mở vài trang (Calendar, Patient), rồi gọi
1 URL không tồn tại:
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:18081/khong-co-trang-nay
```
- Kỳ vọng `404`.

```logql
{namespace="openemr", container="openemr"}
  | pattern `<_> - <_> [<_>] "<method> <path> <_>" <status> <size> <_>`
  | status >= 400
  | line_format "{{.method}} {{.path}} -> {{.status}}"
```
- `pattern` dễ hơn regex: `<tên>` lấy giá trị vào trường, `<_>` bỏ qua, còn chữ ở giữa (`- `, ` [`, `"`) phải khớp
  đúng. Dòng access log Apache có dạng
  `127.0.0.1 - - [31/Dec/2026:03:00:06 +0000] "GET /x HTTP/1.1" 404 196 "-" "curl/8.5.0"`.
- `status >= 400`: Loki tự hiểu giá trị là số khi so sánh với số.
- Thấy dòng `GET /khong-co-trang-nay -> 404`. Health check không hiện vì đã bị Alloy bỏ (3c).

**2.7. Metric query: từ log ra số** (khoảng thời gian Last 1 hour)

```logql
sum by (namespace) (rate({namespace=~".+"} [5m]))
```
- Dòng log/giây theo namespace.

```logql
topk(5, sum by (namespace, container) (bytes_over_time({namespace=~".+"} [1h])))
```
- 5 container ghi nhiều byte nhất trong 1 giờ. Đổi Explore sang kiểu **Instant** (Options → Type) để ra 1 bảng.

```logql
sum by (namespace) (count_over_time({namespace=~".+"} | detected_level=~"error|fatal|critical" [5m]))
```
- Số dòng lỗi mỗi 5 phút theo namespace.

```logql
sum by (status) (count_over_time({namespace="openemr", container="openemr"}
  | pattern `<_> - <_> [<_>] "<method> <_> <_>" <status> <_>` | status != "" [5m]))
```
- Request OpenEMR theo mã HTTP. `status != ""` bỏ các dòng không phải access log (error log Apache).

```logql
quantile_over_time(0.95, {namespace="openemr", container="openemr"}
  | pattern `<_> - <_> [<_>] "<_> <_> <_>" <_> <size> <_>` | size != "-" | unwrap size [15m])
```
- Kích thước phản hồi p95 (byte). `unwrap size` lấy giá trị của trường làm số; `size != "-"` bỏ phản hồi không có
  thân (Apache ghi `-`).

- Giống PromQL: `[5m]` là cửa sổ, `sum by` gom nhóm, `topk` lấy top. Khác PromQL: dữ liệu gốc là **dòng log**, Loki đếm
  lúc query. Khoảng thời gian dài trên nhiều stream thì chậm (3h so sánh với Elasticsearch).

**2.8. Các tính năng của Explore nên thử**

| Tính năng | Ở đâu | Dùng khi |
|---|---|---|
| **Live** | nút "Live" góc trên phải | Xem log chảy theo thời gian thực, như `kubectl logs -f` nhưng cho nhiều pod/node cùng lúc |
| **Show context** | rê chuột vào 1 dòng → biểu tượng context | Xem các dòng trước và sau dòng lỗi trong cùng stream |
| Lọc nhanh theo nhãn | bấm vào dòng → Fields → kính lúp `+` / `-` | Thêm `| pod="..."` vào query không cần gõ |
| **Split** | nút "Split" | Màn trái Prometheus (vd `mysql_up`), màn phải Loki (log MariaDB): cùng trục thời gian để đối chiếu |

### 3. Thêm hàng Log vào dashboard

File `monitoring/dashboards/hospital-overview.json` có thêm hàng **Log (Loki)** (id 30–38) ở cuối, datasource
`uid: loki` (đã khai báo ở 3b):

| Ô | Kiểu | Query (rút gọn) | Đọc thế nào |
|---|---|---|---|
| Log mỗi giây theo namespace | timeseries | `sum by (namespace)(rate({namespace=~".+"}[$__auto]))` | Tăng đột biến = app lỗi lặp lại hoặc ai đó bật debug |
| Dòng mức error theo namespace | cột | `count_over_time(... \| detected_level=~"error\|fatal\|critical")` | Nên gần 0; có cột là xem ô log bên dưới |
| OpenEMR: request theo mã HTTP | cột | `pattern` + `sum by (status)` | Trống = không ai dùng; 5xx = lỗi server |
| K8s Warning events theo reason | cột | `{..., type="Warning"} \| logfmt`, `sum by (reason)` | FailedScheduling, FailedMount, Unhealthy, BackOff |
| Log mức error gần nhất | logs | `{namespace=~".+"} \| detected_level=~"error\|..."` | Bấm 1 dòng xem pod/node |
| OpenEMR: warning và lỗi | logs | `{namespace="openemr", ...} \| detected_level=~"warn\|error\|..."` | Lỗi Apache/PHP, HTTP 4xx/5xx |
| K8s Warning events | logs | `\| logfmt \| line_format "{{.kind}}/{{.name}} {{.reason}} ..."` | Dòng gọn thay cho `kubectl get events` |
| RKE2 journald: warning/error | logs | `{job="journal"} \| detected_level=~"warn\|error\|..."` | Lỗi của rke2-server/agent trên node |

- File JSON được sinh bằng script Python (như 2f), rồi mọi query đã chạy thử trên Loki thật để chắc đúng cú pháp.

```bash
kubectl apply -k monitoring/dashboards/
kubectl -n monitoring logs deploy/kps-grafana -c grafana-sc-dashboard --tail=3
```
- Như 2f: sidecar thấy ConfigMap đổi, ghi file mới và bảo Grafana nạp lại.
- Mở dashboard **Hospital platform / Overview**, kéo xuống cuối: hàng **Log (Loki)** gồm 8 ô.

### 4. Tạo sự kiện để thấy trên dashboard

```bash
kubectl run bad-image --image=busybox:khong-co-tag-nay --restart=Never
kubectl run err-demo --image=busybox:1.37 --restart=Never -- \
  sh -c 'for i in 1 2 3 4 5; do echo "level=error msg=\"demo error $i\""; sleep 2; done; sleep 3600'
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:18081/khong-co-trang-nay
```
- `bad-image`: image không tồn tại → Event Warning `Failed` (`ErrImagePull`, rồi `ImagePullBackOff`). Event
  `BackOff` ("Back-off pulling image") của kubelet là loại **Normal** nên không nằm trong ô Warning.
- `err-demo`: in 5 dòng `level=error` (Loki tự đoán là error), rồi ngủ để pod còn sống.
- `curl`: 1 request 404 vào OpenEMR.

Sau khoảng 1 phút, trên dashboard (Last 15 minutes):
- **K8s Warning events theo reason**: cột `Failed`. Ô **K8s Warning events** có dòng
  `Pod/bad-image  Failed (x...): Failed to pull image "busybox:khong-co-tag-nay" ...`.
- **Dòng mức error theo namespace**: cột `default` = 5. Ô **Log mức error gần nhất** có 5 dòng `demo error`.
- **OpenEMR: request theo mã HTTP**: cột `404`. Ô **OpenEMR: warning và lỗi** có dòng access log 404 (mức `warn`).

Dọn:
```bash
kubectl delete pod bad-image err-demo
```

### 5. Đo lại lượng log lúc rảnh

Đóng Explore và dashboard (để không ai query), chờ **ít nhất 1 giờ**, rồi chạy:

```promql
sum(rate(loki_distributor_bytes_received_total[1h])) * 86400 / 1048576
```
- MiB/ngày Loki nhận, tính trên 1 giờ vừa qua. Kỳ vọng khoảng 5–10 MiB/ngày (3c: ~18 MiB/ngày lúc đang query).

```logql
topk(8, sum by (namespace, container) (bytes_over_time({namespace=~".+"} [1h])))
```
- Container nào ghi nhiều nhất. Lúc soạn: `calico-node` (log `felix/summary.go` mỗi phút trên từng node) và
  `longhorn-manager` là lớn nhất sau Loki.
- Chạy câu này **sau cùng**: mỗi query vẫn sinh vài dòng warn/flush ở Loki, nhưng không còn dòng `metrics.go`.

### Kết quả

| Kiểm tra | Kỳ vọng | Thực tế |
|---|---|---|
| Init container `wait-apiserver` | log `API server reachable`, pod `2/2` | |
| Events vào Loki sau khi sửa | có dòng `{job="integrations/kubernetes/eventhandler"}` | |
| Pod `alloy` sau `helm upgrade` | không restart, reloader `Reload triggered` | |
| `dropped{reason="loki_query_log"}` | có và tăng | |
| Dòng FATAL/ERROR Postgres **mới** | `detected_level` = `fatal`/`error` | |
| Dòng 404 OpenEMR | `detected_level=warn`, panel HTTP có cột 404 | |
| Bài 2.2–2.6 | chạy được, thấy dòng như mô tả | |
| Hàng Log trên dashboard | 8 ô, có dữ liệu sau bước 4 | |
| Lượng log lúc rảnh (1 giờ) | ~5–10 MiB/ngày | |
| Top container theo byte | | |

### Commit

```bash
cd ~/hospital-platform
git add logging/alloy/ monitoring/dashboards/hospital-overview.json docs/03-logging.md
git commit -m "Add LogQL practice and log panels"
git push
```
