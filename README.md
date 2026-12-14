# Kubernetes Observability Lab (`sre-lab`)

## 1. Overview

This document describes the architecture, deployment procedure, troubleshooting steps, and verification results for the `sre-lab` observability stack. The lab runs on an ephemeral iximiuz Kubernetes cluster (`cplane-01`, `node-01`, `node-02`) from `dev-machine` with Helm `v4.3.3`.

Each telemetry signal uses a dedicated pipeline in the `sre-lab` namespace:
- **Metrics**: Prometheus scrapes the `demo-python` application and node exporters.
- **Logs**: Grafana Alloy collects pod logs and sends them to Loki.
- **Traces**: OpenTelemetry Collector receives OTLP traces and exports them to Tempo.
- **Visualization**: Grafana queries Prometheus, Loki, and Tempo from one interface.

All components disable `PersistentVolumeClaim` storage and use `emptyDir` volumes so pods schedule without a `StorageClass`.

### Prerequisites

- A Kubernetes cluster (tested on an ephemeral 3-node iximiuz cluster with `kubectl` and Helm `v4.3.3`)
- `kubectl` configured for your target cluster
- `helm` v3+ / v4+

---

## 2. System Architecture

```mermaid
flowchart LR
    subgraph Cluster["Kubernetes Cluster (namespace: sre-lab)"]
        App["demo-python Pod<br/>(Port 8000 /metrics)"]
        Nodes["Cluster Nodes<br/>(cplane-01, node-01, node-02)"]
        OTLPTest["OTLP Trace Client<br/>(HTTP :4318 / gRPC :4317)"]

        subgraph Metrics["Metrics Pipeline"]
            Prom["Prometheus Server<br/>(Port 80 | emptyDir)"]
        end

        subgraph Logs["Logs Pipeline"]
            Alloy["Grafana Alloy DaemonSet<br/>(discovery.relabel: namespace, pod, container)"]
            Loki["Loki SingleBinary<br/>(Port 3100 | emptyDir /var/loki)"]
        end

        subgraph Traces["Traces Pipeline"]
            OTel["OTel Collector<br/>(traces-only pipeline)"]
            Tempo["Tempo StatefulSet<br/>(OTLP :4317 | HTTP API :3200 | emptyDir)"]
        end

        Grafana["Grafana UI<br/>(Port 80 -> localhost:3000)"]
    end

    App -->|"/metrics scrape"| Prom
    Nodes -->|"node-exporter"| Prom
    App -->|"pod stdout/stderr"| Alloy
    Alloy -->|"HTTP push :3100"| Loki
    OTLPTest -->|"OTLP :4318 / :4317"| OTel
    OTel -->|"OTLP gRPC :4317"| Tempo

    Prom -->|"http://prometheus-server:80"| Grafana
    Loki -->|"http://loki:3100"| Grafana
    Tempo -->|"http://tempo:3200"| Grafana
```

---

## 3. Deployment Summary

| Component | Helm Chart | Mode / Workload | Storage | Service Port |
| :--- | :--- | :--- | :--- | :--- |
| `demo-python` | Kubernetes Manifest | `Deployment` + `ConfigMap` | Ephemeral | `8000/TCP` |
| `prometheus` | `prometheus-community/prometheus` | `Deployment` (`server`) + `DaemonSet` (`node-exporter`) | `emptyDir` (`6h` retention) | `80/TCP` |
| `loki` | `grafana/loki` | `SingleBinary` `StatefulSet` (`loki-0`) | `emptyDir` at `/var/loki` | `3100/TCP` |
| `alloy` | `grafana/alloy` | `DaemonSet` (logs-only) | Ephemeral | `12345/TCP` |
| `tempo` | `grafana/tempo` | `StatefulSet` (`tempo-0`) | `emptyDir` (`/tmp/tempo`) | `4317/TCP`, `3200/TCP` |
| `otel-collector` | `open-telemetry/opentelemetry-collector` | `Deployment` (traces-only) | Ephemeral | `4317/TCP`, `4318/TCP` |
| `grafana` | `grafana/grafana` | `Deployment` | `emptyDir` | `80/TCP` |

---

## 4. Deployment & Quickstart

### 4.1 Add Helm Repositories

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update
```

### 4.2 Create Namespace and Deploy the Stack

```bash
kubectl create namespace sre-lab

# Demo application (metrics on :8000/metrics, JSON logs on stdout)
kubectl apply -f configs/demo-python-app.yaml

# Metrics
helm upgrade --install prometheus prometheus-community/prometheus \
  -n sre-lab -f configs/prom-values.yaml

# Logs
helm upgrade --install loki grafana/loki \
  -n sre-lab -f configs/loki-values.yaml
helm upgrade --install alloy grafana/alloy \
  -n sre-lab -f configs/alloy-values.yaml

# Traces
helm upgrade --install tempo grafana/tempo \
  -n sre-lab -f configs/tempo-values.yaml
helm upgrade --install otel-collector open-telemetry/opentelemetry-collector \
  -n sre-lab -f configs/otel-values.yaml

# Visualization
helm upgrade --install grafana grafana/grafana \
  -n sre-lab -f configs/grafana-values.yaml
```

### 4.3 Access Grafana & Verify Pipelines

Forward Grafana to `localhost:3000` (configured in `configs/grafana-values.yaml` with username `admin` and password `admin123`, or decode it from the cluster Secret):

```bash
kubectl get secret -n sre-lab grafana -o jsonpath="{.data.admin-password}" | base64 -d; echo
kubectl port-forward -n sre-lab svc/grafana 3000:80
```

Run the verification script to check pods, Loki labels, and send a synthetic OTLP/HTTP trace through `otel-collector` to Tempo:

```bash
bash commands.sh
```

> **Note on `demo-python`**: `configs/demo-python-app.yaml` runs `python:3.12-slim` on port `8000` and exposes `/`, `/error`, `/healthz`, and `/metrics` (`demo_requests_total`, `demo_errors_total`, `demo_request_avg_latency_seconds`, `demo_uptime_seconds`) with JSON logs on stdout. It does not emit OTel traces directly; tracing is verified via the synthetic OTLP payload in `commands.sh`.

---

## 5. Issues Resolved During Setup

1. **Unbound PersistentVolumeClaims (`prometheus-server`, `loki-0`)**:
   - **Cause**: The playground cluster has no default `StorageClass` to bind `PersistentVolumeClaim` objects.
   - **Action**: Set `persistentVolume.enabled: false` in `prom-values.yaml` and `singleBinary.persistence.enabled: false` in `loki-values.yaml`. Uninstalled and reinstalled `loki` because `StatefulSet` `volumeClaimTemplates` cannot be edited in place.
2. **Read-Only Root Filesystem in Loki (`mkdir /var/loki: read-only file system`)**:
   - **Cause**: Disabling persistence removed the `/var/loki` mount while the container root filesystem remained read-only.
   - **Action**: Added an `emptyDir` volume mounted at `/var/loki` in `loki-values.yaml`.
3. **Missing Image Repository in OTel Collector Chart**:
   - **Cause**: The chart template requires an explicit `image.repository` value.
   - **Action**: Set `image.repository: "otel/opentelemetry-collector-contrib"` in `otel-values.yaml`.
4. **Tempo Connection Timeout in Grafana (`http://tempo:3100/api/echo`)**:
   - **Cause**: The `tempo` Kubernetes `Service` exposes Tempo's HTTP API on port `3200`, not `3100`.
   - **Action**: Updated the Tempo datasource URL in `grafana-values.yaml` and Grafana UI to `http://tempo:3200`.
5. **Missing `namespace` Label in Loki Log Queries**:
   - **Cause**: `loki.source.kubernetes` does not attach a `namespace` label unless relabeled.
   - **Action**: Added `discovery.relabel` rules in `alloy-values.yaml` to map `__meta_kubernetes_namespace`, `__meta_kubernetes_pod_name`, and `__meta_kubernetes_pod_container_name` to `namespace`, `pod`, and `container`.

---

## 6. Verification & Proof Screenshots

### 6.1 Grafana Data Sources Configuration

Grafana displays the three configured data sources (`Loki`, `Prometheus`, and `Tempo`) under **Connections -> Data sources** before updating the Tempo URL port to `3200`:

![Grafana Data Sources Configuration](screenshots/01-grafana-datasources.png)

### 6.2 Metrics Verification (Prometheus)

Querying `up` in **Explore -> Prometheus** confirms active scrape targets in the cluster:

![Prometheus Metrics Verification](screenshots/02-prometheus-explore.png)

### 6.3 Logs Verification (Loki + Grafana Alloy)

Querying `{namespace="sre-lab"}` in **Explore -> Loki** displays log volume metrics and pod log streams collected by Grafana Alloy:

![Loki Logs Verification](screenshots/03-loki-explore.png)

### 6.4 Traces Verification (OTel Collector + Tempo)

Sending a test OTLP HTTP span to `otel-collector-opentelemetry-collector:4318/v1/traces` exports the trace to Tempo. Querying trace ID `0102030405060708090a0b0c0d0e0f10` in **Explore -> Tempo** displays the `sre-lab-trace-test: verify-trace-pipeline` span (`50ms` duration):

![Tempo Trace Verification](screenshots/04-tempo-trace-explore.png)

---

## 7. Repository Structure

- `README.md`: Architecture diagram, deployment guide, setup notes, and verification proof.
- `commands.sh`: Verification and port-forwarding commands (`kubectl port-forward`, `labctl port-forward`, Loki label check, and OTLP trace test).
- `configs/demo-python-app.yaml`: Demo Python HTTP app (`ConfigMap` + `Deployment`) exposing `/metrics` and JSON logs.
- `configs/prom-values.yaml`: Prometheus Helm values (`emptyDir`, `demo-python` scrape config).
- `configs/loki-values.yaml`: Loki `SingleBinary` Helm values (`emptyDir` at `/var/loki`).
- `configs/alloy-values.yaml`: Grafana Alloy Helm values (logs-only pipeline with Kubernetes label relabeling).
- `configs/tempo-values.yaml`: Tempo Helm values (`emptyDir`, OTLP gRPC/HTTP enabled).
- `configs/otel-values.yaml`: OpenTelemetry Collector Helm values (`traces`-only pipeline to `tempo:4317`).
- `configs/grafana-values.yaml`: Grafana Helm values with pre-configured Prometheus, Loki, and Tempo (`:3200`) data sources.
- `screenshots/`: Verification screenshots referenced in Section 6.

---

## 8. Cleanup

```bash
kubectl delete namespace sre-lab
```
