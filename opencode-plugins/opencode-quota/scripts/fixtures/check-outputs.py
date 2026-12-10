#!/usr/bin/env python3
"""Assert the captured fixture CLI outputs (host-side, data-only checks).

Usage: check-outputs.py <out-dir> <fetch-log>
Covers: status text rows (AGY CLI + custom providers + settings), status
--json shape, and `show --json` Rune compatibility (the shape consumed by
opencode-plugins/opencode-quota-rune/init.js: providers[pid].status/entries
with numeric percentRemaining, name/id, window, and resetAt in unix seconds).
Also fails on any fetch-log URL that is not a fixture host.
"""
import json
import os
import re
import stat
import sys
from pathlib import Path

FAILURES = []


def check(name, cond, detail=""):
    if cond:
        print(f"CHECK-OK {name}")
    else:
        FAILURES.append(name)
        print(f"CHECK-FAIL {name}" + (f": {detail}" if detail else ""))


def load_json(path):
    try:
        return json.loads(Path(path).read_text())
    except Exception as exc:  # noqa: BLE001 - report as check failure
        check(f"parse-{Path(path).name}", False, str(exc))
        return {}


def section_after(text, header):
    idx = text.rfind(header)
    return text[idx:] if idx >= 0 else ""


def read_fetch_log(path):
    """Treat the sandbox-written log as untrusted, including its file type."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as log:
        if not stat.S_ISREG(os.fstat(log.fileno()).st_mode):
            raise ValueError("fetch log is not a regular file")
        limit = 1024 * 1024
        data = log.read(limit + 1)
        if len(data) > limit:
            raise ValueError("fetch log exceeds size limit")
        return data.decode(errors="replace")


def main():
    out_dir = Path(sys.argv[1])
    fetch_log = Path(sys.argv[2]) if len(sys.argv) > 2 else None

    status_text = (out_dir / "status.txt").read_text(errors="replace") if (out_dir / "status.txt").exists() else ""
    show_text = (out_dir / "show.txt").read_text(errors="replace") if (out_dir / "show.txt").exists() else ""
    status_json = load_json(out_dir / "status.json")
    show_json = load_json(out_dir / "show.json")

    # --- status text ---
    check("status-text-google-agy-available", "- google-agy: enabled available" in status_text)
    check("status-text-quota-providers-available", "- quota-providers: enabled available" in status_text)
    check("status-text-openrouter-listed", "- openrouter: enabled" in status_text)
    check("status-text-settings-exists", "settings.jsonc (exists)" in status_text)
    agy_section = section_after(status_text, "\ngoogle-agy:")
    check("status-text-agy-rows", "google-agy.gemini.weekly" in agy_section and "42% left" in agy_section, agy_section[:300])
    check("status-text-agy-claude-gpt-row", "google-agy.claude_gpt.weekly" in agy_section and "63% left" in agy_section)
    check("status-text-agy-five-hour-row", "google-agy.gemini.five_hour" in agy_section and "87% left" in agy_section)
    qp_section = section_after(status_text, "\nquota-providers:")
    check("status-text-custom-remote-row", "quota-providers.custom." in qp_section and "55% left" in qp_section, qp_section[:300])
    check("status-text-custom-local-row", "100% left" in qp_section, qp_section[:300])
    lower = status_text.lower()
    check("status-text-no-settings-load-failure", "failed to load settings" not in lower and "failed to generate quota status" not in lower)

    # --- status --json shape ---
    check("status-json-version-6", status_json.get("version") == "6", str(status_json.get("version")))
    cfg = status_json.get("config") or {}
    check("status-json-settings-exists", cfg.get("settingsFileExists") is True, str(cfg))
    check("status-json-pricing-bundled", cfg.get("pricingSnapshotSource") == "bundled", str(cfg))
    providers = {p.get("id"): p for p in status_json.get("providers") or [] if isinstance(p, dict)}
    check("status-json-google-agy-available", providers.get("google-agy", {}).get("available") is True, str(providers.get("google-agy")))
    check("status-json-quota-providers-available", providers.get("quota-providers", {}).get("available") is True, str(providers.get("quota-providers")))
    check("status-json-openrouter-listed", "openrouter" in providers, ",".join(sorted(providers)))
    probes = {p.get("id"): p.get("ok") for p in status_json.get("liveProbes") or [] if isinstance(p, dict)}
    check("status-json-liveprobe-google-agy", probes.get("google-agy") is True, str(probes))
    check("status-json-liveprobe-quota-providers", probes.get("quota-providers") is True, str(probes))

    # --- show --json (Rune compatibility) ---
    check("show-json-version-3", show_json.get("version") == 3, str(show_json.get("version")))
    check("show-json-from-cache", show_json.get("fromCache") is True)
    rune_providers = show_json.get("providers")
    check("show-json-providers-object", isinstance(rune_providers, dict), type(rune_providers).__name__)
    if not isinstance(rune_providers, dict):
        rune_providers = {}

    def rune_rows(data):
        rows = []
        for pid, prov in data.items():
            if not isinstance(prov, dict) or prov.get("status") != "ok" or not isinstance(prov.get("entries"), list):
                continue
            for entry in prov["entries"]:
                if isinstance(entry, dict) and isinstance(entry.get("percentRemaining"), (int, float)) and not isinstance(entry.get("percentRemaining"), bool):
                    rows.append((pid, entry))
        return rows

    rows = rune_rows(rune_providers)
    # Every ok-provider entry must satisfy Rune's field expectations.
    shape_ok = True
    shape_detail = ""
    for pid, prov in rune_providers.items():
        if not isinstance(prov, dict) or prov.get("status") != "ok":
            continue
        for entry in prov.get("entries") or []:
            if not isinstance(entry, dict):
                shape_ok, shape_detail = False, f"{pid}: entry not an object"
                continue
            if not (isinstance(entry.get("name") or entry.get("id"), str) and (entry.get("name") or entry.get("id"))):
                shape_ok, shape_detail = False, f"{pid}: entry without name/id: {entry!r:.120}"
            if "percentRemaining" in entry and not (isinstance(entry["percentRemaining"], (int, float)) and not isinstance(entry["percentRemaining"], bool)):
                shape_ok, shape_detail = False, f"{pid}: percentRemaining not numeric: {entry['percentRemaining']!r}"
            if "resetAt" in entry and not (isinstance(entry["resetAt"], (int, float)) and not isinstance(entry["resetAt"], bool)):
                shape_ok, shape_detail = False, f"{pid}: resetAt not numeric: {entry['resetAt']!r}"
            if "window" in entry and not isinstance(entry["window"], str):
                shape_ok, shape_detail = False, f"{pid}: window not a string"
    check("show-json-rune-entry-shape", shape_ok, shape_detail)

    agy = rune_providers.get("google-agy") or {}
    check("show-json-google-agy-ok", agy.get("status") == "ok", str(agy)[:200])
    agy_percents = sorted(e["percentRemaining"] for _, e in rows if _ == "google-agy")
    check("show-json-google-agy-percents", agy_percents == [42, 63, 87], str(agy_percents))
    weekly = [e for _, e in rows if _ == "google-agy" and e.get("window") == "Weekly" and "Gemini" in str(e.get("name", ""))]
    check(
        "show-json-google-agy-weekly-reset-seconds",
        bool(weekly) and all(isinstance(e.get("resetAt"), (int, float)) and e["resetAt"] >= 4070000000 for e in weekly),
        str(weekly)[:200],
    )
    qp = rune_providers.get("quota-providers") or {}
    check("show-json-quota-providers-ok", qp.get("status") == "ok", str(qp)[:200])
    qp_percents = sorted(e["percentRemaining"] for _, e in rows if _ == "quota-providers")
    check("show-json-quota-providers-percents", qp_percents == [55, 100], str(qp_percents))

    # --- show text ---
    check("show-text-google-agy", "Google AGY" in show_text and "42% left" in show_text, show_text[:200])
    check("show-text-custom-providers", "Custom providers" in show_text and "55% left" in show_text, show_text[:200])

    # --- no fixture secrets in outputs; no non-fixture network attempts ---
    blob = status_text + show_text + json.dumps(show_json) + json.dumps(status_json)
    check("outputs-contain-no-fixture-tokens", "fixture-access-token" not in blob and "fixture-refresh-token" not in blob and "fixture-custom-key" not in blob)
    try:
        fetch_text = read_fetch_log(fetch_log) if fetch_log is not None else ""
    except (OSError, ValueError) as exc:
        check("fetch-log-readable", False, str(exc))
        fetch_text = ""
    if fetch_text:
        lines = [ln for ln in fetch_text.splitlines() if ln.strip()]
        hosts = []
        for ln in lines:
            m = re.search(r"https?://([^/\s]+)", ln)
            hosts.append(m.group(1) if m else "")
        check("fetch-log-has-agy-quota-call", any(h == "daily-cloudcode-pa.googleapis.com" for h in hosts), str(hosts))
        check("fetch-log-has-custom-call", any(h == "fixture.invalid" for h in hosts), str(hosts))
        check("fetch-log-auth-present", all("auth:present" in ln for ln in lines if "daily-cloudcode" in ln or "fixture.invalid" in ln), "\n".join(lines[:5]))
        check(
            "fetch-log-only-fixture-hosts",
            all(h in ("daily-cloudcode-pa.googleapis.com", "fixture.invalid") for h in hosts),
            ",".join(sorted(set(hosts))),
        )
    else:
        check("fetch-log-present", False, str(fetch_log))

    print("CHECK-RESULT " + ("pass" if not FAILURES else f"fail ({len(FAILURES)}: {', '.join(FAILURES)})"))
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
