#!/bin/bash
set -euo pipefail
cat > /etc/sysctl.d/99-sonarqube.conf <<'EOF'
vm.max_map_count=524288
fs.file-max=131072
EOF
sysctl --system
cat > /etc/security/limits.d/99-sonarqube.conf <<'EOF'
* soft nofile 131072
* hard nofile 131072
* soft nproc 8192
* hard nproc 8192
EOF
install -d /etc/systemd/system/containerd.service.d
cat > /etc/systemd/system/containerd.service.d/10-sonarqube-limits.conf <<'EOF'
[Service]
LimitNOFILE=131072
LimitNPROC=8192
EOF
systemctl daemon-reload
