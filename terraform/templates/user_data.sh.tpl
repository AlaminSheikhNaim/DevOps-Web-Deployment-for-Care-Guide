#!/bin/bash
set -euxo pipefail

dnf install -y docker
systemctl enable --now docker

# Per-environment settings read by deploy-app.
cat >/etc/deploy-app.env <<'ENVEOF'
APP_ENV=${environment}
AWS_REGION=${region}
LOG_GROUP=${log_group}
HOST_PORT=80
CONTAINER_NAME=app
ENVEOF

cat >/usr/local/bin/deploy-app <<'DEPLOYEOF'
${deploy_script}
DEPLOYEOF
chmod 0755 /usr/local/bin/deploy-app

cat >/usr/local/bin/system_health.sh <<'HEALTHEOF'
${health_script}
HEALTHEOF
chmod 0755 /usr/local/bin/system_health.sh

cat >/etc/systemd/system/system-health.service <<'SVCEOF'
${health_service}
SVCEOF
cat >/etc/systemd/system/system-health.timer <<'TMREOF'
${health_timer}
TMREOF
systemctl daemon-reload
systemctl enable --now system-health.timer

# First start; later releases are rolled out by the pipeline via SSM.
/usr/local/bin/deploy-app '${initial_image}' || echo "initial deploy failed; the pipeline will retry"
