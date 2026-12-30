# hospital-platform

Hạ tầng để chạy một **hệ thống quản lý bệnh viện mã nguồn mở** ([OpenEMR](https://github.com/openemr/openemr))
trên Kubernetes (RKE2), và các phase DevOps xoay quanh nó.

> Repo này **không chứa code của OpenEMR**. OpenEMR do cộng đồng của họ viết (GPL-3.0). Ở đây chỉ có phần
> "xung quanh app": cấu hình database, Helm chart, pipeline, bảo mật, giám sát, log.
> Nói ví von: OpenEMR là chiếc xe, repo này là gara + đường + trạm bảo dưỡng.

## Lộ trình

| Phase | Nội dung | Tài liệu | Trạng thái |
|---|---|---|---|
| 1. Deploy | Cluster MariaDB (operator, 2 pod replication) + OpenEMR bằng Helm chart tự viết, PVC Longhorn, test HA | [docs/01-deploy.md](docs/01-deploy.md) | đang làm |
| 2. CI/CD | Fork source OpenEMR, tự build image, đẩy lên registry, deploy tự động | – | chưa làm |
| 3. DevSecOps | Quét code, thư viện, secret, image; siết quyền DB và pod | – | chưa làm |
| 4. Monitoring | Prometheus + Grafana | – | chưa làm |
| 5. Logging | Tập trung log (Loki) | – | chưa làm |

## Cấu trúc thư mục

```
hospital-platform/
├── README.md              # file này: tổng quan + lộ trình
├── docs/
│   ├── 01-deploy.md       # phase 1, từng bước (1a-1e)
│   ├── 02-monitoring.md   # phase 2, monitoring (2a-2f)
│   └── 03-logging.md      # phase 3, logging: Loki và ELK (3a-3h)
├── database/              # mariadb-operator + cluster MariaDB (bước 1b, 1c)
├── helm/openemr/          # Helm chart tự viết cho OpenEMR (bước 1d)
├── tests/watcher.yaml     # pod theo dõi khi test HA (bước 1e)
├── monitoring/            # phase 2: Prometheus + Grafana
│   ├── rke2/              # file drop-in RKE2: mở metrics (2a), giảm CPU request control plane (2b)
│   ├── kps-values.yaml    # values chart kube-prometheus-stack (bước 2b)
│   ├── blackbox-values.yaml  # values chart blackbox exporter, kiểm tra OpenEMR từ bên ngoài (bước 2d)
│   ├── targets/           # ServiceMonitor/PodMonitor/Probe: Longhorn, PostgreSQL, OpenEMR (bước 2d)
│   ├── alerting/          # PrometheusRule (17 alert) + AlertmanagerConfig gửi Slack (bước 2e)
│   └── dashboards/        # Dashboard Grafana dạng JSON + kustomization tạo ConfigMap (bước 2f)
└── logging/               # phase 3: Loki và ELK
    ├── loki-values.yaml   # values chart grafana/loki (bước 3b)
    └── alloy/             # Grafana Alloy: DaemonSet thu log pod + journald, Deployment thu Events (bước 3c)
```
Các phase sau sẽ thêm `.github/workflows/`, `security/`.

## Môi trường

- Cluster RKE2 3 node (1 master + 2 worker, EC2 `m7i-flex.large`: 2 vCPU, 8 GB), Longhorn làm storage.
- Cluster được dựng ở repo bài tập trước (Terraform + RKE2 + Longhorn). Trên cluster còn có PostgreSQL (CloudNativePG),
  MongoDB (Percona), Odoo, Fineract.
- Lệnh chạy từ một máy bastion có `kubectl` + `helm` trỏ vào cluster.
