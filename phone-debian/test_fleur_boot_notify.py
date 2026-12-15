#!/usr/bin/env python3
"""Run with: python3 -B test_fleur_boot_notify.py"""

import contextlib
import importlib.util
import io
import os
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "notify", os.path.join(os.path.dirname(__file__), "fleur-boot-notify.py")
)
notify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notify)


def container(name, status="running", health=None, policy="unless-stopped"):
    state = {"Status": status}
    if health:
        state["Health"] = {"Status": health}
    return {"Name": "/" + name, "State": state, "HostConfig": {"RestartPolicy": {"Name": policy}}}


class ReportTest(unittest.TestCase):
    def test_ignores_one_shot_jobs_and_lists_problems(self):
        report = notify.container_report([
            container("web", health="healthy"),
            container("db", health="unhealthy"),
            container("worker", status="restarting"),
            container("migrate", status="exited", policy="no"),
        ])
        self.assertEqual(report, (2, 3, ["db (unhealthy)", "worker (restarting)"]))

    def test_message_flags_failures(self):
        self.assertTrue(notify.build_message(True, (1, 1, []), 0, 0).startswith("✅"))
        for args in ((False, (1, 1, []), 0, 0), (True, None, 0, 0), (True, (1, 1, []), 0, 1)):
            self.assertTrue(notify.build_message(*args).startswith("⚠️"), args)

    def test_boot_time_is_dublin_time(self):
        for epoch, expected in (
            (1768478400, "Boot: 15/01/2026 12:00 (GMT)"),
            (1784113200, "Boot: 15/07/2026 12:00 (IST)"),
        ):
            message = notify.build_message(True, (1, 1, []), epoch, 0)
            self.assertIn(expected, message.splitlines())


class MainTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for name, value in (("STATE_FILE", tmp.name + "/state/boot_id"), ("LOCK_FILE", tmp.name + "/lock")):
            self.patch(name, value)
        self.patch("load_credentials", lambda: ("token-value", "1"))
        self.patch("wait_for_services", lambda: (True, (1, 1, [])))
        os.environ["FLEUR_BOOT_ID"] = "boot-a"
        self.addCleanup(os.environ.pop, "FLEUR_BOOT_ID", None)

    def patch(self, name, value):
        patcher = mock.patch.object(notify, name, value)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_main(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            return notify.main([]), out.getvalue()

    def test_sends_once_per_boot(self):
        send = mock.Mock(return_value=True)
        self.patch("send_once", send)
        self.run_main()
        self.run_main()
        self.assertEqual(send.call_count, 1)
        os.environ["FLEUR_BOOT_ID"] = "boot-b"
        self.run_main()
        self.assertEqual(send.call_count, 2)

    def test_retries_until_delivered(self):
        send = mock.Mock(side_effect=[False, False, True])
        self.patch("send_once", send)
        with mock.patch.object(notify.time, "sleep"):
            self.assertEqual(self.run_main()[0], 0)
        self.assertEqual(send.call_count, 3)

    def test_errors_do_not_leak_the_token(self):
        error = OSError("https://api.telegram.org/bottoken-value/sendMessage")
        with mock.patch.object(notify.urllib.request, "urlopen", side_effect=error):
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertFalse(notify.send_once("token-value", "1", "x"))
        self.assertNotIn("token-value", out.getvalue())


if __name__ == "__main__":
    unittest.main()
