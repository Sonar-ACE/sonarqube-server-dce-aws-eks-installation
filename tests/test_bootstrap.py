from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]


class SandboxRegistration(unittest.TestCase):
    def test_containerd_versions_and_repeated_starts(self):
        source = (ROOT / "templates/runtime-bootstrap.sh").read_text()
        registration = source.split("cat > /usr/local/bin/register-gvisor <<'EOF'\n", 1)[1].split("\nEOF\n", 1)[0]
        registration = registration.replace("config=/etc/containerd/config.toml", 'config="$1"')
        with tempfile.TemporaryDirectory() as directory:
            script = Path(directory) / "register"
            script.write_text(registration)
            for version, plugin in (
                (2, "io.containerd.grpc.v1.cri"),
                (3, "io.containerd.cri.v1.runtime"),
            ):
                with self.subTest(version=version):
                    config = Path(directory) / f"config-{version}.toml"
                    config.write_text(f'version = {version}\n[plugins."{plugin}"]\n')
                    for _ in range(2):
                        subprocess.run(["bash", str(script), str(config)], check=True)
                    runtime = tomllib.loads(config.read_text())["plugins"][plugin]["containerd"]["runtimes"]["runsc"]
                    self.assertEqual(runtime["runtime_type"], "io.containerd.runsc.v1")
                    self.assertEqual(runtime["options"]["ConfigPath"], "/etc/containerd/runsc.toml")

    def test_unsupported_config_fails_closed(self):
        source = (ROOT / "templates/runtime-bootstrap.sh").read_text()
        registration = source.split("cat > /usr/local/bin/register-gvisor <<'EOF'\n", 1)[1].split("\nEOF\n", 1)[0]
        registration = registration.replace("config=/etc/containerd/config.toml", 'config="$1"')
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.toml"
            config.write_text("version = 4\n")
            result = subprocess.run(
                ["bash", "-c", registration, "--", str(config)],
                capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("refusing to start without the sandbox", result.stderr)
            self.assertEqual(config.read_text(), "version = 4\n")


if __name__ == "__main__":
    unittest.main()
