"""Stub-device test suite for the scribe ESC/POS print bridge.

Runs the bridge (modules/escpos-bridge.py) against a fake credentials
directory and a plain file standing in for the printer character device, and
exercises it over real HTTP on an ephemeral loopback (::1) port. Stdlib only.

Run directly:

    python3 modules/escpos-bridge-test.py

Or point ESCPOS_BRIDGE_SOURCE at a specific copy of the bridge (used by the
`nix flake check` wiring in outputs/checks.nix, where the bridge is a
read-only store path rather than a sibling file):

    ESCPOS_BRIDGE_SOURCE=/path/to/escpos-bridge.py python3 modules/escpos-bridge-test.py
"""

import http.client
import importlib.util
import json
import os
import tempfile
import threading
import unittest

TOKEN = b"correct-horse-battery-staple-16"
WRONG_TOKEN = b"wrong-horse-battery-staple-9999"


def _load_bridge():
    creds_dir = tempfile.mkdtemp(prefix="escpos-test-creds-")
    with open(os.path.join(creds_dir, "token"), "wb") as fh:
        fh.write(TOKEN)

    device_fd, device_path = tempfile.mkstemp(prefix="escpos-test-device-")
    os.close(device_fd)

    os.environ["CREDENTIALS_DIRECTORY"] = creds_dir
    os.environ["ESCPOS_DEVICE"] = device_path
    os.environ["ESCPOS_HOST"] = "::1"
    os.environ["ESCPOS_MAX_BODY"] = "1024"

    source = os.environ.get(
        "ESCPOS_BRIDGE_SOURCE",
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "escpos-bridge.py"),
    )
    spec = importlib.util.spec_from_file_location("escpos_bridge", source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module, device_path


BRIDGE, DEVICE_PATH = _load_bridge()


class EscposBridgeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = BRIDGE.Server(("::1", 0), BRIDGE.Handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=5)

    def setUp(self):
        # Truncate the stub device between tests so each test starts clean.
        with open(DEVICE_PATH, "wb"):
            pass
        self.conn = http.client.HTTPConnection("::1", self.port, timeout=5)

    def tearDown(self):
        self.conn.close()

    def device_bytes(self):
        with open(DEVICE_PATH, "rb") as fh:
            return fh.read()

    def request(self, method, path, body=None, headers=None):
        self.conn.request(method, path, body=body, headers=headers or {})
        resp = self.conn.getresponse()
        data = resp.read()
        return resp, data

    def test_health_with_device_present(self):
        resp, data = self.request("GET", "/health")
        self.assertEqual(resp.status, 200)
        payload = json.loads(data)
        self.assertTrue(payload["printer_present"])

    def test_unknown_get_path_404(self):
        resp, _data = self.request("GET", "/nonexistent")
        self.assertEqual(resp.status, 404)

    def test_print_raw_without_auth_401(self):
        resp, _data = self.request(
            "POST",
            "/print/raw",
            body=b"\x1b@hello",
            headers={"Content-Length": "7"},
        )
        self.assertEqual(resp.status, 401)
        self.assertEqual(self.device_bytes(), b"")

    def test_print_raw_wrong_token_401(self):
        resp, _data = self.request(
            "POST",
            "/print/raw",
            body=b"\x1b@hello",
            headers={
                "Content-Length": "7",
                "Authorization": "Bearer " + WRONG_TOKEN.decode(),
            },
        )
        self.assertEqual(resp.status, 401)
        self.assertEqual(self.device_bytes(), b"")

    def test_print_raw_correct_token_writes_device(self):
        body = b"\x1b@hello"
        resp, data = self.request(
            "POST",
            "/print/raw",
            body=body,
            headers={
                "Content-Length": str(len(body)),
                "Authorization": "Bearer " + TOKEN.decode(),
            },
        )
        self.assertEqual(resp.status, 200)
        payload = json.loads(data)
        self.assertEqual(payload["status"], "printed")
        self.assertEqual(self.device_bytes(), body)

    def test_print_text_encodes_and_wraps(self):
        text = "héllo"
        body = text.encode("utf-8")
        resp, _data = self.request(
            "POST",
            "/print/text",
            body=body,
            headers={
                "Content-Length": str(len(body)),
                "Authorization": "Bearer " + TOKEN.decode(),
            },
        )
        self.assertEqual(resp.status, 200)
        device = self.device_bytes()
        self.assertTrue(device.startswith(b"\x1b@"))
        self.assertTrue(device.endswith(b"\x1dVB\x00"))
        self.assertIn(text.encode("cp437"), device)

    def test_print_raw_body_too_large_400(self):
        body = b"x" * 2048  # ESCPOS_MAX_BODY is set to 1024 for this test run
        resp, _data = self.request(
            "POST",
            "/print/raw",
            body=body,
            headers={
                "Content-Length": str(len(body)),
                "Authorization": "Bearer " + TOKEN.decode(),
            },
        )
        self.assertEqual(resp.status, 400)

    def test_print_raw_chunked_rejected_400(self):
        body = b"\x1b@hello"
        resp, _data = self.request(
            "POST",
            "/print/raw",
            body=body,
            headers={
                "Transfer-Encoding": "chunked",
                "Authorization": "Bearer " + TOKEN.decode(),
            },
        )
        self.assertEqual(resp.status, 400)

    def test_print_test_route(self):
        resp, data = self.request(
            "POST",
            "/print/test",
            body=b"",
            headers={
                "Content-Length": "0",
                "Authorization": "Bearer " + TOKEN.decode(),
            },
        )
        self.assertEqual(resp.status, 200)
        payload = json.loads(data)
        self.assertEqual(payload["status"], "printed")
        self.assertGreater(len(self.device_bytes()), 0)


if __name__ == "__main__":
    unittest.main()
