"""Focused static and shell-level checks for installer safety decisions."""
import os
from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[1]
INSTALLER = ROOT / "xray-installer.sh"
MANAGER = ROOT / "xray-manager.sh"


class InstallerSafety(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = INSTALLER.read_text()
        cls.manager_source = MANAGER.read_text()

    def test_shell_syntax(self):
        for script in (INSTALLER, MANAGER):
            result = subprocess.run(["sh", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_default_and_candidates(self):
        self.assertIn('SERVER_NAME="${SERVER_NAME:-www.nvidia.com}"', self.source)
        sources = (self.source, self.manager_source)
        candidate_lines = [next(line for line in source.splitlines() if "for host in" in line) for source in sources]
        candidate_lists = [line.split("for host in ", 1)[1].split("; do", 1)[0].split() for line in candidate_lines]
        expected = [
            "www.amazon.com", "www.yahoo.com", "www.samsung.com", "www.nvidia.com",
            "www.mozilla.org", "www.wikipedia.org",
        ]
        self.assertEqual(candidate_lists[0], expected)
        self.assertEqual(candidate_lists[1], expected)
        for host in ("cloudflare.com", "apple.com", "icloud.com", "microsoft.com", "bing.com", "google.com"):
            self.assertNotIn(host, candidate_lines[0])

    def test_sni_rules(self):
        prefix = self.source.rsplit('main "$@"', 1)[0]
        valid = subprocess.run(
            ["dash"], input=prefix + "SERVER_NAME=speed.cloudflare.com\nvalidate_reality_server_name\n",
            text=True, capture_output=True, env=dict(os.environ),
        )
        self.assertEqual(valid.returncode, 0, valid.stderr)
        for value in ("foo.cloudflare.com", "not a domain"):
            invalid = subprocess.run(
                ["dash"], input=prefix + f"SERVER_NAME='{value}'\nvalidate_reality_server_name\n",
                text=True, capture_output=True, env=dict(os.environ),
            )
            self.assertNotEqual(invalid.returncode, 0, value)

    def test_manager_checks_sni_before_commit(self):
        self.assertIn("probe_sni \"$value\" || die", self.manager_source)
        self.assertIn("未应用修改", self.manager_source)
        self.assertIn("-tls1_3 -groups X25519 -alpn h2", self.manager_source)
        for source in (self.source, self.manager_source):
            self.assertIn("-alpn h2 -status -verify_hostname", source)
            self.assertIn('[ "$cert_bytes" -le 16384 ]', source)

    def test_reality_fallback_is_fail_closed(self):
        for source in (self.source, self.manager_source):
            self.assertIn('domain:($names|map("full:"+.))', source)
            self.assertIn('port:"443"', source)
            self.assertIn('outboundTag:"reality-filter-block"', source)
            self.assertIn('followRedirect:false', source)
            self.assertIn('domainStrategy = (.routing.domainStrategy // "AsIs")', source)

    def test_first_install_failure_cleanup_is_present(self):
        self.assertIn('rm -f "$XRAY_DIR/config.json"', self.source)
        self.assertIn('rm -f "$XRAY_DIR/manager-state.json"', self.source)
        self.assertIn('rm -f "$SERVICE_FILE"', self.source)
        self.assertIn('[ "$XRAY_WAS_PRESENT" -eq 1 ] || rm -f "$XRAY_BIN"', self.source)


if __name__ == "__main__":
    unittest.main()
