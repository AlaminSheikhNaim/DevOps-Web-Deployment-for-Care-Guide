#!/usr/bin/env bash
# deploy-app.sh <image-ref> - run on the EC2 host (installed by Terraform user data).
# Starts the new image, smoke-tests /health and rolls back to the previous image on failure.
set -euo pipefail

IMAGE=${1:?usage: deploy-app <image-ref>}
# shellcheck source=/dev/null
source /etc/deploy-app.env   # APP_ENV, AWS_REGION, LOG_GROUP, HOST_PORT, CONTAINER_NAME
STATE_DIR=/opt/devops-task
STATE_FILE=${STATE_DIR}/current_image
mkdir -p "$STATE_DIR"

previous=""
[[ -s $STATE_FILE ]] && previous=$(<"$STATE_FILE")

start_container() {
  local image=$1
  docker pull "$image"
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    --publish "${HOST_PORT}:8080" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.8 \
    --env ENVIRONMENT="$APP_ENV" --env LOG_LEVEL=INFO \
    --log-driver awslogs \
    --log-opt awslogs-region="$AWS_REGION" \
    --log-opt awslogs-group="$LOG_GROUP" \
    --log-opt awslogs-stream="${APP_ENV}/$(hostname)" \
    "$image" >/dev/null
}

smoke_test() {
  local i
  for i in $(seq 1 20); do
    if curl -fsS --max-time 3 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null; then
      echo "smoke test passed (attempt ${i})"
      return 0
    fi
    sleep 3
  done
  return 1
}

echo "deploying ${IMAGE} (previous: ${previous:-none})"
if start_container "$IMAGE" && smoke_test; then
  echo "$IMAGE" >"$STATE_FILE"
  [[ -n $previous ]] && echo "$previous" >"${STATE_FILE}.previous"
  docker image prune -f >/dev/null 2>&1 || true
  echo "deploy succeeded"
  exit 0
fi

echo "ERROR: new version failed its smoke test" >&2
docker logs --tail 30 "$CONTAINER_NAME" >&2 || true
if [[ -n $previous ]]; then
  echo "rolling back to ${previous}" >&2
  start_container "$previous"
  if smoke_test; then
    echo "rollback succeeded; service is running ${previous}" >&2
  else
    echo "CRITICAL: rollback also failed" >&2
  fi
else
  echo "no previous image recorded; nothing to roll back to" >&2
fi
exit 1
