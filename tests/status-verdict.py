# Spec 10: lsp-status's verdicts on what systemctl and busctl answer, the failures a VM does not produce included.
import importlib.util
import sys
import unittest

spec = importlib.util.spec_from_file_location("lsp_status", sys.argv.pop(1))
status = importlib.util.module_from_spec(spec)
spec.loader.exec_module(status)

Ok, Err = status.Ok, status.Err

TIMER = Ok({"LoadState": "loaded", "ActiveState": "active"})


def service(**changes):
    props = {
        "LoadState": "loaded",
        "ActiveState": "inactive",
        "Job": "",
        "Result": "success",
        "InactiveEnterTimestampMonotonic": "100",
    }
    return Ok({**props, **changes})


class Daemon(unittest.TestCase):
    def test_verdicts(self):
        cases = [
            (Ok({"LoadState": "loaded", "ActiveState": "active"}), None),
            (Ok({"LoadState": "not-found", "ActiveState": "inactive"}), "not_loaded"),
            (Ok({"LoadState": "loaded", "ActiveState": "activating"}), "not_active"),
            (Ok({}), "not_loaded"),
            (Err("timeout"), "systemctl_error"),
        ]
        for shown, reason in cases:
            self.assertEqual(status.daemon_reason(shown), reason, shown)


class Check(unittest.TestCase):
    def test_verdicts(self):
        cases = [
            (TIMER, Ok(0), service(), None),
            (TIMER, Ok(100), service(), None),
            (TIMER, Ok(101), service(), "dependency_failed_trigger"),
            (TIMER, Ok(101), service(Job="0"), "dependency_failed_trigger"),
            (TIMER, Ok(101), service(Job="7"), None),
            (TIMER, Ok(101), service(ActiveState="activating"), None),
            (TIMER, Ok(1), service(InactiveEnterTimestampMonotonic="0"), "dependency_failed_trigger"),
            (TIMER, Ok(1), service(InactiveEnterTimestampMonotonic=""), "systemctl_error"),
            (TIMER, Ok(0), service(ActiveState="failed", Result="exit-code"), "failed"),
            (TIMER, Ok(0), service(Result="exit-code"), "bad_result"),
            (TIMER, Ok(0), service(Result=""), None),
            (TIMER, Ok(0), service(LoadState="not-found"), "not_loaded"),
            (Ok({"LoadState": "not-found", "ActiveState": "inactive"}), Ok(0), service(), "timer_not_loaded"),
            (Ok({"LoadState": "loaded", "ActiveState": "inactive"}), Ok(0), service(), "timer_not_active"),
            (TIMER, Err("denied"), service(), "busctl_error"),
            (Err("timeout"), Ok(0), service(), "systemctl_error"),
            (TIMER, Ok(0), Err("timeout"), "systemctl_error"),
        ]
        for timer, trigger, shown, reason in cases:
            self.assertEqual(status.check_reason(timer, trigger, shown), reason, (timer, trigger, shown))


class Replies(unittest.TestCase):
    def test_trigger(self):
        self.assertEqual(status.parse_trigger('{"type":"t","data":18446744073709551615}'), Ok(2**64 - 1))
        for reply in ["", "[]", '{"type":"s","data":"1"}', '{"type":"t","data":"1min"}']:
            self.assertIsInstance(status.parse_trigger(reply), Err, reply)

    def test_unit_path(self):
        self.assertEqual(
            status.unit_path("vss-a_b.timer"),
            "/org/freedesktop/systemd1/unit/vss_2da_5fb_2etimer",
        )

    def test_failed_commands(self):
        self.assertEqual(status.run(["/nonexistent/tool"]).message.split(":")[0], "tool")
        self.assertEqual(status.run(["/bin/sh", "-c", "echo why >&2; exit 3"]), Err("sh: exit 3: why"))
        self.assertEqual(status.pick(Ok({}), lambda r: r["node_id"]), {"error": "output lacks an expected field"})


unittest.main()
