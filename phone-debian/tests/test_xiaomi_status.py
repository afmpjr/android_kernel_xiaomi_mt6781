#!/usr/bin/env python3
"""Tests for phone-debian/10-xiaomi-status.

Run from the repo root with:
python3 -I -m unittest discover -s phone-debian/tests -p test_xiaomi_status.py
"""

import datetime as dt
import importlib.machinery
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT_PATH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), os.pardir, "10-xiaomi-status"
)
loader = importlib.machinery.SourceFileLoader("xiaomi_status", SCRIPT_PATH)
spec = importlib.util.spec_from_loader("xiaomi_status", loader)
motd = importlib.util.module_from_spec(spec)
loader.exec_module(motd)


class BackupsTest(unittest.TestCase):
    def test_rent_backup_sorted_by_mtime_not_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            bdir = Path(tmp)
            predeploy = bdir / "rent-predeploy-hc432-20261210T063036Z.sql.gz"
            daily = bdir / "rent-20261214T134802Z.sql.gz"
            predeploy.write_bytes(b"old" * 400)
            daily.write_bytes(b"new" * 500)

            t_old = dt.datetime(2026, 12, 10, 6, 30, tzinfo=dt.timezone.utc).timestamp()
            t_new = dt.datetime(2026, 12, 14, 13, 48, tzinfo=dt.timezone.utc).timestamp()
            os.utime(predeploy, (t_old, t_old))
            os.utime(daily, (t_new, t_new))

            stamp = bdir / ".last-backup"
            stamp.write_text("20261215T084829Z 4.7M\n", encoding="utf-8")

            with (
                mock.patch.object(motd, "RENT_BACKUP_GLOB", str(bdir / "*.sql.gz")),
                mock.patch.object(motd, "KANEO_BACKUP_STAMP", str(stamp)),
            ):
                backups = motd.get_backups()

            self.assertEqual(backups[0][0], True)
            self.assertEqual(backups[0][1], "rent")
            self.assertIn("14/12 13:48", backups[0][2])
            self.assertNotIn("10/12 06:30", backups[0][2])


class BackupRaceTest(unittest.TestCase):
    """ST-537: a backup removed between glob and stat must not break the MOTD."""

    def test_backup_removed_during_sort_is_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            bdir = Path(tmp)
            kept = bdir / "rent-20261214T134802Z.sql.gz"
            kept.write_bytes(b"new" * 500)
            t_new = dt.datetime(2026, 12, 14, 13, 48, tzinfo=dt.timezone.utc).timestamp()
            os.utime(kept, (t_new, t_new))
            gone = str(bdir / "rent-20261213T000000Z.sql.gz")  # listed by glob, removed before stat
            stamp = bdir / ".last-backup"
            stamp.write_text("20261215T084829Z 4.7M\n", encoding="utf-8")

            with (
                mock.patch.object(motd.glob, "glob", return_value=[gone, str(kept)]),
                mock.patch.object(motd, "KANEO_BACKUP_STAMP", str(stamp)),
            ):
                backups = motd.get_backups()

            self.assertEqual(backups[0][0], True)
            self.assertEqual(backups[0][1], "rent")
            self.assertIn("14/12 13:48", backups[0][2])

    def test_all_backups_removed_reports_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            bdir = Path(tmp)
            gone = str(bdir / "rent-20261213T000000Z.sql.gz")
            stamp = bdir / ".last-backup"
            stamp.write_text("", encoding="utf-8")

            with (
                mock.patch.object(motd.glob, "glob", return_value=[gone]),
                mock.patch.object(motd, "KANEO_BACKUP_STAMP", str(stamp)),
            ):
                backups = motd.get_backups()

            self.assertEqual(backups[0], (False, "rent", "sem backup local"))


class BatteryDisplayTest(unittest.TestCase):
    def test_usb_present_with_battery_guard_pause_is_green(self):
        self.assertEqual(
            motd.battery_display("Discharging", 68, True, True, True),
            (motd.GREEN, "USB (guard)", None),
        )
        self.assertEqual(
            motd.battery_display("Discharging", 50, True, False, True),
            (motd.GREEN, "USB (guard)", None),
        )
        self.assertEqual(
            motd.battery_display("Not charging", 80, True, True, False),
            (motd.GREEN, "USB (guard)", None),
        )

    def test_disconnected_or_below_guard_floor_warns(self):
        # Truly unplugged even if charging_enabled remained 0
        self.assertEqual(
            motd.battery_display("Discharging", 68, False, True, True),
            (motd.YELLOW, "Discharging", None),
        )
        # USB connected and paused, but dropped below 50% hysteresis floor
        self.assertEqual(
            motd.battery_display("Discharging", 49, True, True, True),
            (motd.YELLOW, "Discharging", None),
        )
        # USB connected without guard pause, yet discharging
        self.assertEqual(
            motd.battery_display("Discharging", 68, True, False, False),
            (motd.YELLOW, "Discharging", None),
        )

    def test_low_battery_is_red_with_alert(self):
        self.assertEqual(
            motd.battery_display("Discharging", 29, False, False, False),
            (motd.RED, "Discharging", "Bateria em 29%"),
        )
        self.assertEqual(
            motd.battery_display("Discharging", 25, True, True, True),
            (motd.RED, "Discharging", "Bateria em 25%"),
        )

    def test_charging_and_full_remain_green(self):
        self.assertEqual(
            motd.battery_display("Charging", 62, True, False, False),
            (motd.GREEN, "Charging", None),
        )
        self.assertEqual(
            motd.battery_display("Full", 100, True, False, False),
            (motd.GREEN, "Full", None),
        )


if __name__ == "__main__":
    unittest.main()
