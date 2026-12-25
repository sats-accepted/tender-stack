# Spec 10: the services' unit health and a few facts from each, read-only.
import json
import os
import subprocess
import sys
import time
import urllib.request
from dataclasses import dataclass

# The build replaces this with the manifest's store path.
MANIFEST = "@manifest@"
TIMEOUT = 5


@dataclass(frozen=True)
class Ok:
    value: object


@dataclass(frozen=True)
class Err:
    message: str


def parse_show(text):
    return dict(line.split("=", 1) for line in text.splitlines() if "=" in line)


def unit_path(unit):
    """systemd's D-Bus object path: every byte outside [A-Za-z0-9], and a leading digit, as _xx."""
    label = "".join(
        c if c.isascii() and (c.isalpha() or (c.isdigit() and i > 0)) else
        "".join(f"_{b:02x}" for b in c.encode())
        for i, c in enumerate(unit)
    )
    return f"/org/freedesktop/systemd1/unit/{label}"


def parse_trigger(text):
    """busctl's {"type": "t", "data": <microseconds>}."""
    try:
        reply = json.loads(text)
        data = reply["data"]
        if reply["type"] != "t" or type(data) is not int:
            return Err(f"unexpected busctl reply: {text.strip()[:200]}")
        return Ok(data)
    except (ValueError, KeyError, TypeError):
        return Err(f"unexpected busctl reply: {text.strip()[:200]}")


def daemon_reason(show):
    """None when healthy, else why not. `show` is Ok(properties) or Err."""
    if isinstance(show, Err):
        return "systemctl_error"
    if show.value.get("LoadState") != "loaded":
        return "not_loaded"
    if show.value.get("ActiveState") != "active":
        return "not_active"
    return None


def check_reason(timer, trigger, service):
    """A oneshot and its timer: None when healthy, else why not."""
    if isinstance(timer, Err) or isinstance(service, Err):
        return "systemctl_error"
    if timer.value.get("LoadState") != "loaded":
        return "timer_not_loaded"
    if timer.value.get("ActiveState") != "active":
        return "timer_not_active"
    if isinstance(trigger, Err):
        return "busctl_error"
    props = service.value
    if props.get("LoadState") != "loaded":
        return "not_loaded"
    if props.get("ActiveState") == "failed":
        return "failed"
    if props.get("Result") not in ("success", ""):
        return "bad_result"
    if props.get("ActiveState") == "inactive" and props.get("Job", "") in ("", "0"):
        entered = props.get("InactiveEnterTimestampMonotonic", "")
        if not entered.isdigit():
            return "systemctl_error"
        # A trigger whose job failed on a dependency leaves the service as it was.
        if trigger.value > 0 and trigger.value > int(entered):
            return "dependency_failed_trigger"
    return None


def run(argv):
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=TIMEOUT, check=False)
    except subprocess.TimeoutExpired:
        return Err(f"{os.path.basename(argv[0])}: no answer in {TIMEOUT} s")
    except (OSError, UnicodeError) as error:
        return Err(f"{os.path.basename(argv[0])}: {error}")
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        first = lines[0][:200] if lines else "no error output"
        return Err(f"{os.path.basename(argv[0])}: exit {done.returncode}: {first}")
    return Ok(done.stdout)


def run_json(argv):
    out = run(argv)
    if isinstance(out, Err):
        return out
    try:
        return Ok(json.loads(out.value))
    except ValueError:
        return Err(f"{os.path.basename(argv[0])}: output is not JSON")


def show(tools, unit, properties):
    out = run([tools["systemctl"], "show", unit] + [f"--property={p}" for p in properties])
    if isinstance(out, Err):
        return out
    return Ok(parse_show(out.value))


def unit_fields(shown):
    if isinstance(shown, Err):
        return {"error": shown.message}
    keys = {"LoadState": "load_state", "ActiveState": "active_state", "SubState": "sub_state", "Result": "result"}
    return {name: shown.value.get(key) for key, name in keys.items()}


def daemon_status(tools, unit):
    shown = show(tools, unit, ["LoadState", "ActiveState", "SubState", "Result"])
    reason = daemon_reason(shown)
    return {"unit": unit, "healthy": reason is None, "reason": reason, **unit_fields(shown)}


def check_status(tools, service, timer):
    # The timer first: a trigger between the two reads must not look like a failed one.
    timer_shown = show(tools, timer, ["LoadState", "ActiveState"])
    reply = run([
        tools["busctl"], "--json=short", "get-property", "org.freedesktop.systemd1",
        unit_path(timer), "org.freedesktop.systemd1.Timer", "LastTriggerUSecMonotonic",
    ])
    trigger = reply if isinstance(reply, Err) else parse_trigger(reply.value)
    shown = show(tools, service, [
        "LoadState", "ActiveState", "SubState", "Job", "Result", "InactiveEnterTimestampMonotonic",
    ])
    reason = check_reason(timer_shown, trigger, shown)
    return {
        "unit": service,
        "timer": timer,
        "healthy": reason is None,
        "reason": reason,
        "last_trigger_monotonic": None if isinstance(trigger, Err) else trigger.value,
        **unit_fields(shown),
    }


def pick(result, project):
    """`project` of a command's JSON, or the error."""
    if isinstance(result, Err):
        return {"error": result.message}
    try:
        return project(result.value)
    except (KeyError, IndexError, TypeError, AttributeError):
        return {"error": "output lacks an expected field"}


def bitcoind_details(entry):
    return pick(run_json([entry["cli"], "getblockchaininfo"]), lambda info: {
        "chain": info["chain"],
        "blocks": info["blocks"],
        "headers": info["headers"],
        "initial_block_download": info["initialblockdownload"],
    })


def esplora_details(entry):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(f"{entry['url']}/blocks/tip/height", timeout=TIMEOUT) as response:
            return {"tip_height": int(response.read(32))}
    except (OSError, ValueError) as error:
        return {"error": str(error)[:200]}


def rgs_details(entry):
    try:
        with open(entry["update_time"], encoding="ascii") as file:
            updated = int(file.read(32))
    except (OSError, ValueError) as error:
        return {"error": str(error)[:200]}
    return {"update_time": updated, "age_seconds": int(time.time()) - updated}


def last_backup(info):
    cluster = info[0]
    backups = cluster["backup"]
    latest = backups[-1] if backups else None
    return {
        "status_code": cluster["status"]["code"],
        "status": cluster["status"]["message"],
        "last": None if latest is None else {
            "label": latest["label"],
            "type": latest["type"],
            "stopped": latest["timestamp"]["stop"],
        },
    }


def vss_details(entry):
    if entry["pgbackrest"] is None:
        return {"backup": None}
    return {"backup": pick(run_json([entry["pgbackrest"], "info", "--output=json"]), last_backup)}


def ldk_details(entry):
    def call(command, project):
        return pick(run_json([entry["cli"], command]), project)

    return {
        "node": call("get-node-info", lambda r: {
            "node_id": r["node_id"],
            "best_block_height": r["current_best_block"]["height"],
        }),
        "channels": call("list-channels", lambda r: {"count": len(r["channels"])}),
        "balances": call("get-balances", lambda r: {
            key: r[key] for key in (
                "total_onchain_balance_sats",
                "spendable_onchain_balance_sats",
                "total_anchor_channels_reserve_sats",
                "total_lightning_balance_sats",
            )
        }),
    }


DETAILS = {
    "bitcoind": bitcoind_details,
    "esplora": esplora_details,
    "rgs": rgs_details,
    "vss-server": vss_details,
    "ldk-server": ldk_details,
}


def collect(manifest):
    tools = manifest["tools"]
    units = [daemon_status(tools, d["unit"]) for d in manifest["daemons"]]
    checks = [check_status(tools, c["service"], c["timer"]) for c in manifest["checks"]]
    services = {}
    for daemon, status in zip(manifest["daemons"], units):
        kind = daemon.get("kind")
        if kind is None:
            continue
        # A stopped service is not asked: its unit state already says so.
        details = DETAILS[kind](daemon) if kind in DETAILS and status["healthy"] else {}
        if kind == "rgs":
            freshness = f"rgs-{daemon['network']}-freshness-check.service"
            details["freshness_result"] = next(
                (c.get("result") for c in checks if c["unit"] == freshness), None
            )
        services.setdefault(kind, {})[daemon["network"]] = details
    healthy = all(entry["healthy"] for entry in units + checks)
    return {"healthy": healthy, "units": units, "checks": checks, "services": services}


def table(report):
    rows = [("UNIT", "STATE", "HEALTH")]
    for entry in report["units"] + report["checks"]:
        state = entry.get("active_state") or "unknown"
        rows.append((entry["unit"], state, "ok" if entry["healthy"] else entry["reason"]))
    widths = [max(len(row[i]) for row in rows) for i in range(2)]
    lines = [f"{unit:<{widths[0]}}  {state:<{widths[1]}}  {health}" for unit, state, health in rows]
    for kind, networks in report["services"].items():
        for network, details in networks.items():
            if details:
                lines.append(f"{kind} {network}: {json.dumps(details, separators=(', ', ': '))}")
    return "\n".join(lines)


def main(argv):
    flags = set(argv)
    if not flags <= {"--json", "--check"}:
        print("usage: lsp-status [--json] [--check]", file=sys.stderr)
        return 2
    with open(MANIFEST, encoding="utf-8") as file:
        report = collect(json.load(file))
    print(json.dumps(report, indent=2) if "--json" in flags else table(report))
    return 1 if "--check" in flags and not report["healthy"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
