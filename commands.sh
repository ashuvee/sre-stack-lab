#!/usr/bin/env bash
set -euo pipefail

# Check cluster pods & tempo service ports
kubectl get pods -n sre-lab
kubectl get svc,endpoints -n sre-lab tempo

# Grafana admin password
kubectl get secret -n sre-lab grafana -o jsonpath="{.data.admin-password}" | base64 -d; echo

# Port-forwarding (run locally for labctl, or on dev-machine for kubectl)
# labctl port-forward -L 3000:3000
# kubectl port-forward -n sre-lab svc/grafana 3000:80

# Verify Loki labels from inside sre-lab
kubectl run -n sre-lab --rm -i --restart=Never curl-loki --image=curlimages/curl -- \
  -s http://loki:3100/loki/api/v1/labels; echo

# Send a test OTLP/HTTP trace to otel-collector -> Tempo
kubectl run -n sre-lab --rm -i --restart=Never send-trace --image=curlimages/curl -- \
  -s -X POST http://otel-collector-opentelemetry-collector:4318/v1/traces \
  -H "Content-Type: application/json" \
  -d '{
    "resourceSpans": [{
      "resource": {
        "attributes": [{
          "key": "service.name",
          "value": { "stringValue": "sre-lab-trace-test" }
        }]
      },
      "scopeSpans": [{
        "spans": [{
          "traceId": "0102030405060708090a0b0c0d0e0f10",
          "spanId": "0102030405060708",
          "name": "verify-trace-pipeline",
          "kind": 1,
          "startTimeUnixNano": "1734156800000000000",
          "endTimeUnixNano": "1734156800050000000"
        }]
      }]
    }]
  }'; echo
