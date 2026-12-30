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
| **3b** | Cài Loki (SingleBinary) + thêm datasource Loki vào Grafana |
| 3c | Cài Alloy: thu log pod, journald, Events; gắn nhãn, lọc nhiễu, che mật khẩu |
| 3d | LogQL trên Grafana; thêm ô log vào dashboard 2f |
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
| `loki-0` | `2/2 Running` trên `rke2-master` | |
| PVC `storage-loki-0` | 5Gi, `longhorn-db`, `Bound` | |
| `/ready`, version | `ready`, `3.6.21` | |
| Push 2 dòng | 204, 204 | |
| `{job="manual"}` / `\|= "DB"` | 2 stream / 1 stream | |
| `up{namespace="logging"}` | 1 | |
| `loki_ingester_memory_streams` | 2 | |
| kps revision, Grafana pod | 4, không restart | |
| Datasource Loki Test + Explore | OK, thấy 2 dòng | |
| RAM `loki` / sidecar | | |
| Master request CPU / RAM | ~1495m / ~5560Mi | |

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
