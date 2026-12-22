#!/usr/bin/env python3
"""
Compiles EasyList/EasyPrivacy-syntax filter rules into Chrome MV3 declarativeNetRequest JSON
and prints a compatibility report (total, converted, cosmetic, unsupported, invalid, duplicates, size).
"""
import json
import os
import re
from pathlib import Path

MAX_STATIC_RULES = 30000
DEFAULT_RESOURCE_TYPES = [
    "script", "image", "stylesheet", "xmlhttprequest", "sub_frame", "other", "media", "font"
]

def main():
    here = Path(__file__).resolve().parent
    src_path = here / "source_filters.txt"
    out_path = here / "easylist_dnr.json"

    lines = src_path.read_text(encoding="utf-8").splitlines()
    stats = {
        "total_source": 0,
        "converted": 0,
        "cosmetic_skipped": 0,
        "unsupported": 0,
        "invalid": 0,
        "duplicates": 0,
    }
    seen_keys = set()
    rules = []

    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("!") or line.startswith("["):
            continue
        stats["total_source"] += 1

        if "##" in line or "#@#" in line or "#?#" in line:
            stats["cosmetic_skipped"] += 1
            continue

        if line.startswith("@@"):
            stats["unsupported"] += 1
            continue

        if line.startswith("/") and line.endswith("/") and any(ch in line for ch in ("*", "[", "(", "\\", "^", "$")):
            stats["unsupported"] += 1  # regex rules are separate
            continue

        pattern = line
        domain_type = None
        if "$" in line:
            parts = line.split("$", 1)
            pattern, opts_raw = parts[0], parts[1]
            opts = [o.strip().lower() for o in opts_raw.split(",") if o.strip()]
            unsupported_opt = False
            for o in opts:
                if o == "third-party":
                    domain_type = "thirdParty"
                elif o == "first-party":
                    domain_type = "firstParty"
                else:
                    unsupported_opt = True
            if unsupported_opt:
                stats["unsupported"] += 1
                continue

        if not pattern or len(pattern) < 3 or any(c.isspace() for c in pattern):
            stats["invalid"] += 1
            continue

        dedup_key = (pattern, domain_type)
        if dedup_key in seen_keys:
            stats["duplicates"] += 1
            continue
        seen_keys.add(dedup_key)

        if len(rules) >= MAX_STATIC_RULES:
            stats["unsupported"] += 1
            continue

        condition = {
            "urlFilter": pattern,
            "resourceTypes": DEFAULT_RESOURCE_TYPES,
        }
        if domain_type:
            condition["domainType"] = domain_type

        rules.append({
            "id": len(rules) + 1,
            "priority": 1,
            "action": {"type": "block"},
            "condition": condition,
        })
        stats["converted"] += 1

    out_json = json.dumps(rules, indent=2)
    out_path.write_text(out_json + "\n", encoding="utf-8")
    size_bytes = out_path.stat().st_size

    report = {
        **stats,
        "ruleset_bytes": size_bytes,
        "max_static_budget": MAX_STATIC_RULES,
    }
    print(json.dumps(report, indent=2))

if __name__ == "__main__":
    main()
