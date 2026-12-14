# Kubernetes Observability Lab (`sre-lab`)

## 1. Overview

This document describes the architecture, deployment procedure, troubleshooting steps, and verification results for the `sre-lab` observability stack. The lab runs on an ephemeral iximiuz Kubernetes cluster (`cplane-01`, `node-01`, `node-02`) from `dev-machine` with Helm `v4.3.3`.

Each telemetry signal uses a dedicated pipeline in the `sre-lab` namespace:
- **Metrics**: Prometheus scrapes the `demo-python` application and node exporters.
- **Logs**: Grafana Alloy collects pod logs and sends them to Loki.
- **Traces**: OpenTelemetry Collector receives OTLP traces and exports them to Tempo.
- **Visualization**: Grafana queries Prometheus, Loki, and Tempo from one interface.

All components disable `PersistentVolumeClaim` storage and use `emptyDir` volumes so pods schedule without a `StorageClass`.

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

## 4. Issues Resolved During Setup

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

## 5. Verification & Proof Screenshots

### 5.1 Grafana Data Sources Configuration

Grafana displays the three configured data sources (`Loki`, `Prometheus`, and `Tempo`) under **Connections -> Data sources** before updating the Tempo URL port to `3200`:

![Grafana Data Sources Configuration](screenshots/01-grafana-datasources.png)

### 5.2 Metrics Verification (Prometheus)

Querying `up` in **Explore -> Prometheus** confirms active scrape targets in the cluster:

![Prometheus Metrics Verification](screenshots/02-prometheus-explore.png)

### 5.3 Logs Verification (Loki + Grafana Alloy)

Querying `{namespace="sre-lab"}` in **Explore -> Loki** displays log volume metrics and pod log streams collected by Grafana Alloy:

![Loki Logs Verification](screenshots/03-loki-explore.png)

### 5.4 Traces Verification (OTel Collector + Tempo)

Sending a test OTLP HTTP span to `otel-collector-opentelemetry-collector:4318/v1/traces` exports the trace to Tempo. Querying trace ID `0102030405060708090a0b0c0d0e0f10` in **Explore -> Tempo** displays the `sre-lab-trace-test: verify-trace-pipeline` span (`50ms` duration):

![Tempo Trace Verification](screenshots/04-tempo-trace-explore.png)

---

## 6. Repository Structure

- `README.md`: Architecture diagram, setup notes, and verification proof.
- `commands.sh`: Verification and port-forwarding commands (`kubectl port-forward` and `labctl port-forward`).
- `configs/prom-values.yaml`: Prometheus Helm values (`emptyDir`, `demo-python` scrape config).
- `configs/loki-values.yaml`: Loki `SingleBinary` Helm values (`emptyDir` at `/var/loki`).
- `configs/alloy-values.yaml`: Grafana Alloy Helm values (logs-only pipeline with Kubernetes label relabeling).
- `configs/otel-values.yaml`: OpenTelemetry Collector Helm values (`traces`-only pipeline to `tempo:4317`).
- `configs/grafana-values.yaml`: Grafana Helm values with pre-configured Prometheus, Loki, and Tempo (`:3200`) data sources.
- `screenshots/`: Verification screenshots referenced in Section 5.
