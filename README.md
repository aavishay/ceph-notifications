# ceph-notifications

A self‑contained reference implementation and lab environment for testing **Ceph RGW (S3) bucket notifications** using:

- Minikube (single-node Kubernetes)
- Rook‑Ceph (embedded Ceph cluster)
- A Go HTTP receiver service (collects and logs notifications)
- Helper automation script for full end‑to‑end setup

> This is a development / learning setup. Not hardened for production use.

---

## Contents

| Area | Description |
|------|-------------|
| Receiver | Go service exposing `/notify`, `/healthz`, `/metrics` |
| Deployment | Kubernetes manifests for the receiver |
| Script | `scripts/test.sh` orchestrates everything (deploy Ceph, build image, configure notifications, test uploads) |
| Dockerfile | Multi-stage build producing a small distroless image |
| README | Full instructions (this file) |

---

## Repository Structure

```
.
├── Dockerfile
├── cmd
│   └── receiver
│       └── main.go
├── deploy
│   └── receiver.yaml
├── go.mod
├── scripts
│   └── test.sh
└── README.md
```

---

## Prerequisites

Install locally:

- `kubectl`
- `minikube`
- `docker` (or another OCI build tool compatible with `docker build`)
- `git`
- `aws` CLI v2 (for S3 operations)
- `bash` (script uses bash features)
- `Go` 1.21+ (only needed if you want to build locally outside the Dockerfile)

Recommended machine resources (for smooth Ceph operation):

| Resource | Minimum | Preferred |
|----------|---------|-----------|
| CPU      | 4 vCPU  | 6 vCPU |
| RAM      | 8 GiB   | 12 GiB |
| Disk     | 40 GiB  | 60 GiB |

---

## Quick Start (One Command)

Clone the project then run the all‑in‑one script:

```bash
git clone <your-fork-or-path>/ceph-notifications.git
cd ceph-notifications

# Start (or ensure) minikube before running:
minikube start --cpus=6 --memory=12288 --disk-size=60g

# Run full workflow:
./scripts/test.sh all
```

What `all` does:

1. (Optionally) deploys Rook‑Ceph (operator + cluster + RGW + user + toolbox)
2. Sets up a port‑forward for the RGW service (S3 endpoint)
3. Extracts S3 credentials; configures an isolated AWS CLI profile
4. Builds the receiver container image
5. Deploys the receiver Deployment/Service
6. Creates an S3 bucket
7. Creates topic + bucket notification binding for OBJECT_CREATE & OBJECT_REMOVE
8. Uploads and deletes a test object
9. Shows recent receiver logs with parsed events

Expected receiver log lines include event names like:
```
s3:ObjectCreated:Put
s3:ObjectRemoved:Delete
```

---

## Manual Detailed Steps (Alternative to the Script)

If you prefer to execute everything manually for learning:

### 1. Start Minikube

```bash
minikube start --cpus=6 --memory=12288 --disk-size=60g --kubernetes-version=v1.29.0
```

### 2. Deploy Rook‑Ceph

```bash
git clone https://github.com/rook/rook.git
cd rook/deploy/examples
kubectl apply -f crds.yaml -f common.yaml -f operator.yaml
kubectl apply -f cluster-test.yaml
```

Wait for cluster health:

```bash
kubectl -n rook-ceph get cephcluster
# Wait until phase=Ready and health=HEALTH_OK
```

### 3. Create Object Store + User

```bash
kubectl apply -f object-store.yaml
kubectl apply -f object-store-user.yaml
kubectl apply -f toolbox.yaml
```

Extract keys:

```bash
ACCESS_KEY=$(kubectl -n rook-ceph get secret rook-ceph-object-user-my-store-my-user -o jsonpath='{.data.AccessKey}' | base64 -d)
SECRET_KEY=$(kubectl -n rook-ceph get secret rook-ceph-object-user-my-store-my-user -o jsonpath='{.data.SecretKey}' | base64 -d)
```

### 4. Expose RGW (Port‑Forward)

```bash
kubectl -n rook-ceph port-forward svc/rook-ceph-rgw-my-store 8080:80
# Leave running in a terminal
```

Endpoint is now: `http://127.0.0.1:8080`

### 5. Configure AWS CLI Profile

```bash
aws configure --profile rooktest
# Enter ACCESS_KEY / SECRET_KEY
# Region: us-east-1 (arbitrary)
```

### 6. Create Bucket

```bash
aws --profile rooktest --endpoint-url http://127.0.0.1:8080 s3 mb s3://notif-bucket
```

### 7. Build & Deploy Receiver

If using Minikube’s Docker daemon:

```bash
eval $(minikube docker-env)
docker build -t ceph-notifications:local .
kubectl apply -f deploy/receiver.yaml
```

Check:

```bash
kubectl get pods
kubectl logs deploy/ceph-notify-receiver
```

Service DNS inside cluster:
```
http://ceph-notify-receiver.default.svc.cluster.local:8080/notify
```

### 8. Create Topic & Notification

Enter toolbox:

```bash
kubectl -n rook-ceph exec -it deploy/rook-ceph-tools -- bash
```

Inside:

```bash
radosgw-admin topic create \
  --uid=my-user \
  --topic=notif-topic \
  --endpoint=http://ceph-notify-receiver.default.svc.cluster.local:8080/notify \
  --verify-ssl=false \
  --persistent=true

radosgw-admin notification create \
  --uid=my-user \
  --topic=notif-topic \
  --bucket=notif-bucket \
  --events=OBJECT_CREATE,OBJECT_REMOVE
```

### 9. Trigger Events

```bash
echo "hello world" > file1.txt
aws --profile rooktest --endpoint-url http://127.0.0.1:8080 s3 cp file1.txt s3://notif-bucket/
aws --profile rooktest --endpoint-url http://127.0.0.1:8080 s3 rm s3://notif-bucket/file1.txt
```

Check receiver logs:

```bash
kubectl logs deploy/ceph-notify-receiver -f
```

---

## The Receiver Service

Endpoints:

| Path | Method | Purpose |
|------|--------|---------|
| `/healthz` | GET | Liveness/readiness |
| `/metrics` | GET | Prometheus plaintext metrics |
| `/notify` | POST | Ceph RGW HTTP topic target |

Environment variables (all optional):

| Variable | Default | Description |
|----------|---------|-------------|
| `PORT` | 8080 | Listen port |
| `HEALTH_PATH` | /healthz | Health endpoint path |
| `NOTIFY_PATH` | /notify | Notification endpoint path |
| `METRICS_PATH` | /metrics | Metrics path |
| `LOG_JSON` | false | JSON vs key/value logs |
| `LOG_HEADERS` | (empty) | Comma list of headers to log |
| `MAX_BODY_BYTES` | 1048576 | Size limit for incoming payload |
| `SHUTDOWN_TIMEOUT` | 10s | Graceful shutdown window |
| `LOG_EVENT_BODY` | false | Log raw payload on success |
| `LOG_REMOTE_ADDR` | true | Include remote address |
| `REQUIRE_AUTH_TOKEN` | (unset) | If set, POST must have `X-Auth-Token` matching |

Sample metrics (excerpt):

```
# HELP receiver_notifications_total Parsed notifications
# TYPE receiver_notifications_total counter
receiver_notifications_total 2

# HELP receiver_parse_failures_total JSON parse failures
# TYPE receiver_parse_failures_total counter
receiver_parse_failures_total 0
```

---

## Script Reference (`scripts/test.sh`)

Run `./scripts/test.sh help` to see commands.

Core commands:

| Command | Action |
|---------|--------|
| `all` | Full workflow |
| `deploy-rook` | Install Rook + Ceph cluster |
| `build-image` | Build receiver container |
| `deploy-receiver` | Deploy manifests |
| `create-bucket` | Create S3 bucket |
| `create-topic` | Create topic + notification |
| `test-events` | Upload + delete object |
| `logs` | Tail receiver logs |
| `cleanup` | Remove receiver resources |

Environment overrides:

| Var | Meaning |
|-----|---------|
| `ROOK_VERSION` | Rook release tag |
| `ROOK_NS` | Namespace for Rook (`rook-ceph`) |
| `RECEIVER_NS` | Namespace for receiver |
| `RECEIVER_IMAGE` | Image tag to deploy |
| `BUCKET_NAME` | Bucket under test |
| `AWS_PROFILE` | AWS CLI profile name |
| `S3_ENDPOINT` | Custom S3 endpoint (skip port-forward) |
| `SKIP_ROOK` | 1 = Skip Rook deploy |
| `SKIP_BUILD` | 1 = Skip image build |

Example:

```bash
SKIP_ROOK=1 RECEIVER_IMAGE=ceph-notifications:local ./scripts/test.sh all
```

---

## Customizing the Receiver Deployment

Edit `deploy/receiver.yaml`:

- Change `image:` to your registry path (e.g., `ghcr.io/your-org/ceph-notifications:sha123`)
- Switch `LOG_JSON` to `true`
- Add resource limits or node selectors
- Optional NetworkPolicy (commented out in file)

---

## Notification Internals (RGW)

Ceph RGW HTTP notifications:

1. Topic points to a URL endpoint.
2. Notification binds bucket + topic + events set.
3. RGW POSTs JSON in S3 event style.

Common events: `OBJECT_CREATE`, `OBJECT_REMOVE` (subtypes like `s3:ObjectCreated:Put`)

If using S3 API (alternative):
- Some Ceph versions support `aws s3api put-bucket-notification-configuration`
- This example uses `radosgw-admin` for clarity.

---

## Securing the Channel

Hardening recommendations:

| Aspect | Recommendation |
|--------|---------------|
| Transport | Use HTTPS (Ingress + cert or service mesh) |
| Auth | Mutual TLS or shared secret header (reverse proxy injection) |
| Replay protection | Include request HMAC (custom reverse proxy) |
| Retention | Persist events to durable store (e.g., Kafka / NATS / DB) |
| Observability | Add structured logging + more metrics + tracing |
| Scaling | HorizontalPodAutoscaler on CPU or QPS metrics |

Note: RGW does not natively attach custom auth headers when delivering HTTP notifications. To enforce secrets:
- Deploy an Ingress with static header injection
- Use an intermediary sidecar proxy validating tokens
- Restrict allowed source IP (NetworkPolicy)

---

## Extending to Kafka / NATS (Outline)

Kafka:

```bash
# Topic create example (once Kafka is available):
radosgw-admin topic create \
  --uid=my-user \
  --topic=notif-kafka \
  --endpoint=kafka://kafka-broker.kafka:9092/ceph-events
```

Then write a Kafka consumer in Go (`segmentio/kafka-go` or `sarama`) to process messages.

NATS (if supported by your Ceph version):
```
radosgw-admin topic create \
  --uid=my-user \
  --topic=notif-nats \
  --endpoint=nats://nats.nats:4222/ceph.events
```

---

## Troubleshooting

| Symptom | Checks |
|---------|--------|
| No notifications received | Verify topic URL correctness; re-create topic after service name changes |
| Parse failures | Inspect raw payload logged on error; ensure JSON not truncated (adjust `MAX_BODY_BYTES`) |
| RGW errors | `kubectl -n rook-ceph logs deploy/rook-ceph-rgw-my-store | grep -i notify` |
| Ceph not healthy | `kubectl -n rook-ceph get cephcluster`; ensure minikube resources adequate |
| Port forward dropped | Restart `kubectl port-forward`; re-export `S3_ENDPOINT` |
| 401 from receiver | Check `REQUIRE_AUTH_TOKEN` match; if RGW can’t send header you need proxy injection |
| Image not found | Make sure image loaded into minikube: `minikube image load ceph-notifications:local` |

---

## Cleanup

To remove receiver components only:

```bash
./scripts/test.sh cleanup
```

To remove entire environment:
```
minikube delete
```
(or manually delete Rook resources / namespace.)

---

## Development Tips

Run receiver locally (without K8s):

```bash
go run ./cmd/receiver
# POST a mock payload
curl -X POST -H 'Content-Type: application/json' localhost:8080/notify -d '{"Records":[]}'
```

Change logging format:

```bash
LOG_JSON=true go run ./cmd/receiver
```

---

## Future Enhancements (Ideas)

- Helm chart packaging
- Integration test job validating expected log presence
- S3 API-based notification config mode
- Support for persistence (store event payloads in SQLite / Postgres)
- Structured OpenTelemetry tracing
- Optional dead-letter queue (DLQ) pattern

---

## License

Choose an appropriate open-source license (e.g., Apache-2.0 or MIT) and add a `LICENSE` file.

---

## Summary

You now have:

- A reproducible Minikube + Rook‑Ceph lab
- A configurable Go HTTP receiver with metrics
- Automated script to bring everything up and exercise bucket notifications
- Clear points to extend (Kafka, NATS, security hardening)

Feel free to request additional features or packaging instructions.

---

Happy hacking!