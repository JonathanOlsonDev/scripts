#!/usr/bin/env python3
"""
OVH Kimsufi/Eco server availability watcher for North American datacenters.

Modes:
  --list      Print known plan codes and exit (reference table).
  (default)   Poll availability for the configured PLAN_CODES and alert on
              new in-stock NA datacenters via Discord webhook.

Endpoint used:
  GET https://eu.api.ovh.com/v1/dedicated/server/datacenter/availabilities?planCode=<PLAN>

The availability response is an array of fqn variants. Each variant has a
`datacenters[]` list. `availability` is "unavailable" when out of stock, or
something like "1H-high" / "24H-low" / "240H" when in stock.

USAGE:
  1. python ovhServerPurchase_Watcher.py --list
     (see known plan codes for KS-LE-2 (i7-7700K), KS-A, etc.)
  2. Paste the plan codes you want into PLAN_CODES below.
  3. python ovhServerPurchase_Watcher.py
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timezone
from typing import Any, cast
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

# -----------------------------------------------------------------------------
# CONFIG
# -----------------------------------------------------------------------------

# Plan codes to watch. Run with --list to see known codes.
PLAN_CODES: list[str] = [
    # Examples — uncomment what you want to watch:
    # "25skle02",   # KS-LE-2 | i7-7700K (formerly KS-GAME)
    # "24sk40",     # KS-4    | Xeon-E3 1230 v6
    # "24ska01",    # KS-A    | i7-6700K
    "25skle02",
]

# North American datacenter codes used by OVH/Kimsufi/Eco.
# bhs = Beauharnois (Canada), vin = Vint Hill VA, hil = Hillsboro OR
NA_DATACENTERS: set[str] = {"bhs", "vin", "hil"}

# Poll interval in seconds. 60s is well under any rate limit.
POLL_INTERVAL: int = 60

# Optional Discord webhook alerting. Leave None to disable.
# Get a webhook URL from Discord: Server Settings -> Integrations -> Webhooks -> New Webhook
DISCORD_WEBHOOK_URL: str | None = None  # e.g. "https://discord.com/api/webhooks/123.../abc..."

# Optional: ping a user/role on alert. Set to a Discord ID like "<@123456789012345678>"
# for a user mention or "<@&987654321098765432>" for a role mention. None = no ping.
DISCORD_MENTION: str | None = None

# -----------------------------------------------------------------------------
# Internals
# -----------------------------------------------------------------------------

API_AVAIL: str = "https://eu.api.ovh.com/v1/dedicated/server/datacenter/availabilities"

USER_AGENT: str = "ovhServerPurchase-watcher/1.4 (+personal stock alerter)"
REQUEST_TIMEOUT: int = 30

# Type aliases for clarity at the API boundary.
# The OVH API returns arbitrary JSON; we narrow it manually after parsing.
JsonValue = Any
StockHit = tuple[str, str, str]  # (fqn, datacenter, availability)


def now_str() -> str:
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def log(msg: str) -> None:
    print(f"[{now_str()}] {msg}", flush=True)


def http_get_json(url: str, timeout: int = REQUEST_TIMEOUT) -> JsonValue:
    """GET a URL and parse the body as JSON. Returns Any (untyped JSON)."""
    req = Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with urlopen(req, timeout=timeout) as resp:
        body: bytes = resp.read()
    return json.loads(body.decode("utf-8"))


# -----------------------------------------------------------------------------
# Reference: known Eco/Kimsufi/SoYouStart plan codes
# -----------------------------------------------------------------------------
# OVH rotates these periodically; if a code stops returning data, check
# Note: KS-GAME has been rebranded to KS-LE-2 (still i7-7700K).

KNOWN_PLANS: list[tuple[str, str, str]] = [
    # (planCode, range, description)
    ("24ska01",   "Kimsufi",    "KS-A   | i7-6700K"),
    ("24sk10",    "Kimsufi",    "KS-1   | Xeon-D 1520"),
    ("24sk20",    "Kimsufi",    "KS-2   | Xeon-D 1540"),
    ("24sk30",    "Kimsufi",    "KS-3   | Xeon-E3 1245 v5"),
    ("24sk40",    "Kimsufi",    "KS-4   | Xeon-E3 1230 v6"),
    ("25skle01",  "Kimsufi-LE", "KS-LE-1"),
    ("25skle02",  "Kimsufi-LE", "KS-LE-2 | i7-7700K  (formerly KS-GAME)"),
    ("25sklea01", "Kimsufi-LE", "KS-LE-A"),
    ("25skleb01", "Kimsufi-LE", "KS-LE-B"),
    ("25sklec01", "Kimsufi-LE", "KS-LE-C"),
    ("25skled01", "Kimsufi-LE", "KS-LE-D"),
    ("25sklee01", "Kimsufi-LE", "KS-LE-E"),
]


def list_plans() -> None:
    """Print the known plan reference table."""
    print()
    print(f"{'planCode':<14} {'range':<14} description")
    print("-" * 70)
    for code, rng, desc in KNOWN_PLANS:
        print(f"{code:<14} {rng:<14} {desc}")
    print()
    print("Notes:")
    print("  - KS-GAME has been rebranded to KS-LE-2 (i7-7700K).")
    print("  - SYS-1 (Xeon E-2136) and other SoYouStart codes are not in this")
    print("    list yet. To find them, open the OVH order page in your browser,")
    print("    F12 -> Network tab, look for an availabilities request, and")
    print("    copy the planCode parameter.")
    print("  - Once you have planCodes you want, paste them into PLAN_CODES")
    print("    at the top of this file and run without --list.")
    print()


# -----------------------------------------------------------------------------
# Watcher
# -----------------------------------------------------------------------------

def fetch_availability(plan_code: str) -> JsonValue:
    return http_get_json(f"{API_AVAIL}?planCode={plan_code}")


def find_in_stock_na(payload: JsonValue) -> list[StockHit]:
    """Return list of (fqn, datacenter, availability) for in-stock NA configs."""
    hits: list[StockHit] = []
    if not isinstance(payload, list):
        return hits

    variants = cast(list[Any], payload)
    for variant in variants:
        if not isinstance(variant, dict):
            continue
        variant_dict = cast(dict[str, Any], variant)

        fqn_raw: Any = variant_dict.get("fqn", "<unknown>")
        fqn: str = fqn_raw if isinstance(fqn_raw, str) else "<unknown>"

        dcs_raw: Any = variant_dict.get("datacenters", [])
        if not isinstance(dcs_raw, list):
            continue
        dcs = cast(list[Any], dcs_raw)

        for dc in dcs:
            if not isinstance(dc, dict):
                continue
            dc_dict = cast(dict[str, Any], dc)

            dc_code_raw: Any = dc_dict.get("datacenter", "")
            dc_code: str = dc_code_raw if isinstance(dc_code_raw, str) else ""

            avail_raw: Any = dc_dict.get("availability", "unavailable")
            avail: str = avail_raw if isinstance(avail_raw, str) else "unavailable"

            if dc_code in NA_DATACENTERS and avail != "unavailable":
                hits.append((fqn, dc_code, avail))
    return hits


def send_discord(plan_code: str, hits: list[StockHit]) -> None:
    """Post a rich embed to a Discord channel via webhook."""
    if not DISCORD_WEBHOOK_URL:
        return

    # Build one field per (datacenter, fqn) hit. Discord caps embeds at 25 fields.
    fields: list[dict[str, Any]] = []
    for fqn, dc, avail in hits[:25]:
        fields.append({
            "name": f"{dc.upper()}  ({avail})",
            "value": f"`{fqn}`",
            "inline": False,
        })

    embed: dict[str, Any] = {
        "title": f"🟢 OVH stock found — {plan_code}",
        "description": f"Order: https://eco.us.ovhcloud.com/",
        "color": 3066993,  # Discord green
        "fields": fields,
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"),
    }

    payload: dict[str, Any] = {
        "username": "OVH Stock Watcher",
        "embeds": [embed],
    }

    # Optional mention. "content" is rendered above the embed.
    if DISCORD_MENTION:
        payload["content"] = DISCORD_MENTION
        # Allow user/role mentions but not @everyone, even if someone sets it.
        payload["allowed_mentions"] = {"parse": ["users", "roles"]}

    body: bytes = json.dumps(payload).encode("utf-8")
    req = Request(
        DISCORD_WEBHOOK_URL,
        data=body,
        headers={
            "User-Agent": USER_AGENT,
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urlopen(req, timeout=REQUEST_TIMEOUT) as resp:
            _ = resp.read()
    except HTTPError as e:
        log(f"Discord webhook HTTP {e.code}: {e.reason}")
    except URLError as e:
        log(f"Discord webhook network error: {e.reason}")
    except Exception as e:
        log(f"Discord webhook failed: {e}")


def alert(plan_code: str, hits: list[StockHit]) -> None:
    lines: list[str] = [f"🟢 OVH stock found ({plan_code})"]
    for fqn, dc, avail in hits:
        lines.append(f"  • {dc.upper()}  [{avail}]  {fqn}")
    log("\n".join(lines))
    send_discord(plan_code, hits)


def watch() -> None:
    if not PLAN_CODES:
        log("ERROR: PLAN_CODES is empty. Run with --list to see codes, then edit the script.")
        sys.exit(1)

    log(f"Watching plan codes: {PLAN_CODES}")
    log(f"Datacenters: {sorted(NA_DATACENTERS)}")
    log(f"Poll interval: {POLL_INTERVAL}s")

    # Per-plan set of (fqn, datacenter) that were in stock on the previous poll.
    # We only alert on transitions (out-of-stock -> in-stock).
    last_state: dict[str, set[tuple[str, str]]] = {pc: set() for pc in PLAN_CODES}

    while True:
        for plan_code in PLAN_CODES:
            try:
                payload: JsonValue = fetch_availability(plan_code)
            except HTTPError as e:
                if e.code == 429:
                    log(f"[{plan_code}] HTTP 429 rate-limited, backing off 5 min")
                    time.sleep(300)
                    continue
                log(f"[{plan_code}] HTTP {e.code}: {e.reason}")
                continue
            except URLError as e:
                log(f"[{plan_code}] network error: {e.reason}")
                continue
            except json.JSONDecodeError as e:
                log(f"[{plan_code}] bad JSON: {e}")
                continue

            hits: list[StockHit] = find_in_stock_na(payload)
            current_state: set[tuple[str, str]] = {(fqn, dc) for fqn, dc, _ in hits}
            new_hits: list[StockHit] = [
                h for h in hits if (h[0], h[1]) not in last_state[plan_code]
            ]

            if new_hits:
                alert(plan_code, new_hits)
            elif hits:
                log(f"[{plan_code}] still in stock: "
                    + ", ".join(f"{dc}={a}" for _, dc, a in hits))
            else:
                log(f"[{plan_code}] no NA stock")

            last_state[plan_code] = current_state

        time.sleep(POLL_INTERVAL)


# -----------------------------------------------------------------------------
# Entry point
# -----------------------------------------------------------------------------

def main() -> None:
    ap = argparse.ArgumentParser(description="OVH Eco availability watcher")
    _ = ap.add_argument(
        "--list",
        action="store_true",
        help="Print known plan codes (reference) and exit",
    )
    args = ap.parse_args()

    if bool(getattr(args, "list", False)):
        list_plans()
        return

    try:
        watch()
    except KeyboardInterrupt:
        log("Stopped by user")
        sys.exit(0)


if __name__ == "__main__":
    main()
