# Makefile for ceph-notifications
# Provides build, image, deploy, and test automation for the Ceph RGW HTTP webhook receiver.
#
# Common targets (see: make help):
#   make build            - Build local binary
#   make run              - Run binary locally (no k8s)
#   make image            - Build container image
#   make image-load       - Load image into Minikube cache
#   make deploy           - Deploy receiver to Kubernetes
#   make redeploy         - Rebuild image and re-apply deployment
#   make logs             - Follow receiver logs
#   make pf-rgw           - Port-forward RGW to localhost:8080
#   make bucket           - Create S3 bucket in Ceph RGW
#   make topic            - Create topic + notification binding
#   make test-events      - Upload & delete test object to trigger notifications
#   make e2e              - Full (image + deploy + bucket + topic + test events)
#   make clean            - Remove receiver resources
#
# NOTE: For the Rook/Ceph cluster setup you can either:
#   - Run scripts/test.sh all
#   - Or manually deploy Rook (not handled by this Makefile)
#
# Requirements:
#   - Go 1.21+
#   - docker (or compatible)
#   - kubectl, aws cli
#   - envsubst (optional, enhances image substitution)
#
# Override variables at invocation time:
#   make IMAGE=ghcr.io/you/ceph-notifications:dev deploy
#
SHELL := /bin/bash

# ------------------------------------------------------------------------------
# Configurable Variables
# ------------------------------------------------------------------------------
APP_NAME        ?= ceph-notifications
BIN_DIR         ?= bin
CMD_DIR         ?= cmd/receiver
BIN             ?= $(BIN_DIR)/receiver
IMAGE           ?= $(APP_NAME):local
REGISTRY        ?=
NAMESPACE       ?= default
ROOK_NAMESPACE  ?= rook-ceph
AWS_PROFILE     ?= rooktest
AWS_REGION      ?= us-east-1
BUCKET          ?= notif-bucket
RGW_SERVICE     ?= rook-ceph-rgw-my-store
RECEIVER_DEPLOY ?= ceph-notify-receiver
RECEIVER_SVC    ?= ceph-notify-receiver
PORT            ?= 8080
S3_ENDPOINT     ?= http://127.0.0.1:8080
TEST_OBJECT     ?= test-object.txt

KUBECTL ?= kubectl
MINIKUBE ?= minikube
DOCKER ?= docker
AWS ?= aws

GO        ?= go
GOFLAGS   ?=
LDFLAGS   ?= -s -w
BUILD_DATE:= $(shell date -u +"%Y-%m-%dT%H:%M:%SZ")
GIT_COMMIT:= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
VERSION   ?= dev

# ------------------------------------------------------------------------------
# Derived / Helpers
# ------------------------------------------------------------------------------
IMAGE_FULL := $(if $(REGISTRY),$(REGISTRY)/,)$(_IGNORE)$(IMAGE)
# (We keep IMAGE as primary tag; REGISTRY usage optional.)

# Pass environment to envsubst
export IMAGE

# ------------------------------------------------------------------------------
# Phony Targets
# ------------------------------------------------------------------------------
.PHONY: help build run image image-push image-load ensure-namespace deploy redeploy \
        logs pf-rgw pf-receiver bucket topic test-events e2e clean clean-bucket \
        print-vars port-forward status

# ------------------------------------------------------------------------------
# Help
# ------------------------------------------------------------------------------
help:
	@echo "Available targets:"
	@echo "  build          Build the Go binary"
	@echo "  run            Run the binary locally (no Kubernetes)"
	@echo "  image          Build container image ($(IMAGE))"
	@echo "  image-load     Load image into Minikube cache"
	@echo "  deploy         Deploy receiver into cluster (namespace: $(NAMESPACE))"
	@echo "  redeploy       Rebuild image, load (if Minikube), and re-apply deployment"
	@echo "  logs           Follow receiver logs"
	@echo "  pf-rgw         Port-forward RGW service to localhost:8080"
	@echo "  pf-receiver    Port-forward receiver to localhost:18080"
	@echo "  bucket         Create S3 bucket ($(BUCKET))"
	@echo "  topic          Create RGW topic + notification"
	@echo "  test-events    Upload & delete a test object to trigger notifications"
	@echo "  e2e            Build, image, deploy, bucket, topic, test"
	@echo "  clean          Delete receiver K8s resources"
	@echo "  print-vars     Show important variable values"
	@echo
	@echo "Variables (override with VAR=value):"
	@echo "  IMAGE=$(IMAGE)  NAMESPACE=$(NAMESPACE)  BUCKET=$(BUCKET)  AWS_PROFILE=$(AWS_PROFILE)"
	@echo "  ROOK_NAMESPACE=$(ROOK_NAMESPACE)  S3_ENDPOINT=$(S3_ENDPOINT)"

# ------------------------------------------------------------------------------
# Build & Run
# ------------------------------------------------------------------------------
build: $(BIN)

$(BIN):
	@echo ">> Building $(BIN)"
	@mkdir -p $(BIN_DIR)
	$(GO) build $(GOFLAGS) -trimpath -ldflags "$(LDFLAGS) \
		-X main.buildVersion=$(VERSION) \
		-X main.buildCommit=$(GIT_COMMIT) \
		-X main.buildDate=$(BUILD_DATE)" \
		-o $(BIN) ./$(CMD_DIR)

run: build
	@echo ">> Running locally on :$(PORT)"
	@PORT=$(PORT) $(BIN)

# ------------------------------------------------------------------------------
# Container Image
# ------------------------------------------------------------------------------
image: build
	@echo ">> Building image $(IMAGE)"
	$(DOCKER) build --build-arg VERSION=$(VERSION) \
	                --build-arg COMMIT=$(GIT_COMMIT) \
	                --build-arg BUILD_DATE=$(BUILD_DATE) \
	                -t $(IMAGE) .

image-push:
	@if [ -z "$(REGISTRY)" ]; then \
		echo "REGISTRY not set; set REGISTRY to push (e.g. REGISTRY=ghcr.io/you)"; exit 1; \
	fi
	@echo ">> Tag & push"
	$(DOCKER) tag $(IMAGE) $(REGISTRY)/$(IMAGE)
	$(DOCKER) push $(REGISTRY)/$(IMAGE)

# Load into Minikube (if using external docker outside its daemon)
image-load:
	@echo ">> Loading image into Minikube cache: $(IMAGE)"
	$(MINIKUBE) image load $(IMAGE)

# ------------------------------------------------------------------------------
# Kubernetes Deployment
# ------------------------------------------------------------------------------
ensure-namespace:
	@$(KUBECTL) get ns $(NAMESPACE) >/dev/null 2>&1 || $(KUBECTL) create ns $(NAMESPACE)

# Uses envsubst if available for IMAGE substitution. The manifest already uses ${IMAGE:-...}
deploy: ensure-namespace
	@echo ">> Deploying receiver (IMAGE=$(IMAGE)) into namespace $(NAMESPACE)"
	@if command -v envsubst >/dev/null 2>&1; then \
		IMAGE=$(IMAGE) envsubst < deploy/receiver.yaml | $(KUBECTL) -n $(NAMESPACE) apply -f - ; \
	else \
		echo "envsubst not found; applying manifest directly (ensure image ref inside file is correct)"; \
		$(KUBECTL) -n $(NAMESPACE) apply -f deploy/receiver.yaml ; \
	fi
	@$(KUBECTL) -n $(NAMESPACE) rollout status deploy/$(RECEIVER_DEPLOY) --timeout=180s

redeploy: image image-load deploy

logs:
	@echo ">> Following logs (Ctrl-C to quit)"
	@$(KUBECTL) -n $(NAMESPACE) logs -f deploy/$(RECEIVER_DEPLOY)

status:
	@$(KUBECTL) -n $(NAMESPACE) get deploy,po,svc -l app=$(RECEIVER_DEPLOY)

pf-receiver:
	@echo ">> Port-forward receiver to localhost:18080"
	@$(KUBECTL) -n $(NAMESPACE) port-forward deploy/$(RECEIVER_DEPLOY) 18080:8080

# ------------------------------------------------------------------------------
# Ceph RGW (Port Forward + Bucket + Topic + Events)
# ------------------------------------------------------------------------------
pf-rgw:
	@echo ">> Port-forward RGW service $(RGW_SERVICE) in $(ROOK_NAMESPACE) to localhost:8080"
	@$(KUBECTL) -n $(ROOK_NAMESPACE) port-forward svc/$(RGW_SERVICE) 8080:80

bucket:
	@echo ">> Creating bucket $(BUCKET) (idempotent)"
	@$(AWS) --profile $(AWS_PROFILE) --endpoint-url $(S3_ENDPOINT) s3 ls "s3://$(BUCKET)" >/dev/null 2>&1 \
		&& echo "Bucket exists" \
		|| $(AWS) --profile $(AWS_PROFILE) --endpoint-url $(S3_ENDPOINT) s3 mb "s3://$(BUCKET)"

topic:
	@echo ">> Creating topic & notification in RGW (bucket=$(BUCKET))"
	@$(KUBECTL) -n $(ROOK_NAMESPACE) exec deploy/rook-ceph-tools -- \
	  radosgw-admin topic create \
	    --uid=my-user \
	    --topic=notif-topic \
	    --endpoint=http://$(RECEIVER_SVC).$(NAMESPACE).svc.cluster.local:8080/notify \
	    --verify-ssl=false \
	    --persistent=true || true
	@$(KUBECTL) -n $(ROOK_NAMESPACE) exec deploy/rook-ceph-tools -- \
	  radosgw-admin notification create \
	    --uid=my-user \
	    --topic=notif-topic \
	    --bucket=$(BUCKET) \
	    --events=OBJECT_CREATE,OBJECT_REMOVE || true
	@$(KUBECTL) -n $(ROOK_NAMESPACE) exec deploy/rook-ceph-tools -- radosgw-admin topic list --uid=my-user

test-events:
	@echo ">> Uploading test object"
	@echo "test $(shell date -u +%Y-%m-%dT%H:%M:%SZ)" > /tmp/$(TEST_OBJECT)
	@$(AWS) --profile $(AWS_PROFILE) --endpoint-url $(S3_ENDPOINT) s3 cp /tmp/$(TEST_OBJECT) s3://$(BUCKET)/$(TEST_OBJECT)
	@sleep 2
	@echo ">> Deleting test object"
	@$(AWS) --profile $(AWS_PROFILE) --endpoint-url $(S3_ENDPOINT) s3 rm s3://$(BUCKET)/$(TEST_OBJECT)
	@echo ">> Last 50 receiver log lines:"
	@$(KUBECTL) -n $(NAMESPACE) logs deploy/$(RECEIVER_DEPLOY) --tail=50

# ------------------------------------------------------------------------------
# End-to-End (Assumes Rook/Ceph + user already exist)
# ------------------------------------------------------------------------------
e2e: image image-load deploy bucket topic test-events

# ------------------------------------------------------------------------------
# Cleanup
# ------------------------------------------------------------------------------
clean:
	@echo ">> Deleting receiver resources (namespace=$(NAMESPACE))"
	@$(KUBECTL) -n $(NAMESPACE) delete deploy/$(RECEIVER_DEPLOY) svc/$(RECEIVER_SVC) 2>/dev/null || true
	@$(KUBECTL) -n $(NAMESPACE) delete configmap/ceph-notify-receiver-config serviceaccount/ceph-notify-receiver 2>/dev/null || true
	@echo ">> Done."

# (Optional) remove bucket objects then bucket - CAUTION
clean-bucket:
	@echo ">> Removing all objects and deleting bucket $(BUCKET)"
	@$(AWS) --profile $(AWS_PROFILE) --endpoint-url $(S3_ENDPOINT) s3 rm s3://$(BUCKET) --recursive || true
	@$(AWS) --profile $(AWS_PROFILE) --endpoint-url $(S3_ENDPOINT) s3 rb s3://$(BUCKET) || true

# ------------------------------------------------------------------------------
# Diagnostics / Info
# ------------------------------------------------------------------------------
print-vars:
	@echo "APP_NAME=$(APP_NAME)"
	@echo "IMAGE=$(IMAGE)"
	@echo "NAMESPACE=$(NAMESPACE)"
	@echo "ROOK_NAMESPACE=$(ROOK_NAMESPACE)"
	@echo "AWS_PROFILE=$(AWS_PROFILE)"
	@echo "BUCKET=$(BUCKET)"
	@echo "S3_ENDPOINT=$(S3_ENDPOINT)"
	@echo "VERSION=$(VERSION)"
	@echo "GIT_COMMIT=$(GIT_COMMIT)"
	@echo "BUILD_DATE=$(BUILD_DATE)"

# Default target
.DEFAULT_GOAL := help
