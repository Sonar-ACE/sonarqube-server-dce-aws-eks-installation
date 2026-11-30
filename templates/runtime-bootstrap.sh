#!/bin/bash
set -euo pipefail
install -d /etc/systemd/system/kubelet.service.d
cat > /etc/systemd/system/kubelet.service.d/10-gvisor-ready.conf <<'EOF'
[Service]
ExecStartPre=/usr/bin/test -f /var/lib/sonarqube-gvisor-ready
EOF
systemctl daemon-reload
version=20260706
arch=$(uname -m)
test "$arch" = x86_64
url="https://storage.googleapis.com/gvisor/releases/release/$version/$arch"
download=$(mktemp -d)
trap 'rm -f "$download/runsc" "$download/runsc.sha512" "$download/containerd-shim-runsc-v1" "$download/containerd-shim-runsc-v1.sha512"; rmdir "$download"' EXIT
for binary in runsc containerd-shim-runsc-v1; do
  curl --fail --show-error --location --retry 5 -o "$download/$binary" "$url/$binary"
  curl --fail --show-error --location --retry 5 -o "$download/$binary.sha512" "$url/$binary.sha512"
  (cd "$download" && sha512sum -c "$binary.sha512")
  install -m 0755 "$download/$binary" "/usr/local/bin/$binary"
done
install -d /etc/containerd
cat > /etc/containerd/runsc.toml <<'EOF'
[runsc_config]
  network = "host"
  overlay2 = "root:self,size=50g"
EOF

# nodeadm regenerates config.toml. Register the runtime after that, on every start.
cat > /usr/local/bin/register-gvisor <<'EOF'
#!/bin/bash
set -euo pipefail
config=/etc/containerd/config.toml
test -s "$config"
if grep -q 'containerd.runtimes.runsc]' "$config"; then exit 0; fi
if grep -Eq '^version *= *3' "$config"; then
  plugin=io.containerd.cri.v1.runtime
elif grep -Eq '^version *= *2' "$config"; then
  plugin=io.containerd.grpc.v1.cri
else
  echo "Unsupported containerd config version; refusing to start without the sandbox" >&2
  exit 1
fi
cat >> "$config" <<RUNTIME

[plugins."$plugin".containerd.runtimes.runsc]
  runtime_type = "io.containerd.runsc.v1"
[plugins."$plugin".containerd.runtimes.runsc.options]
  TypeUrl = "io.containerd.runsc.v1.options"
  ConfigPath = "/etc/containerd/runsc.toml"
RUNTIME
EOF
chmod 0755 /usr/local/bin/register-gvisor
install -d /etc/systemd/system/containerd.service.d
cat > /etc/systemd/system/containerd.service.d/20-gvisor.conf <<'EOF'
[Service]
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"
ExecStartPre=/usr/local/bin/register-gvisor
EOF
systemctl daemon-reload
touch /var/lib/sonarqube-gvisor-ready
