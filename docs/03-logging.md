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
| **3a** | Lý thuyết + xem log thật trên node, đo lượng log để tính dung lượng |
| 3b | Cài Loki (SingleBinary) + thêm datasource Loki vào Grafana |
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
