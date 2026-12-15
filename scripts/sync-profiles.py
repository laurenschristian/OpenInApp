#!/usr/bin/env python3
"""Seed ~/.config/openin/profiles.json from a shell that can read browser data (OpenIn may be blocked by macOS)."""
import configparser, json, os

AS = os.path.expanduser("~/Library/Application Support")
CHROMIUM = ["BraveSoftware/Brave-Browser", "BraveSoftware/Brave-Browser-Beta", "BraveSoftware/Brave-Browser-Nightly",
            "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Dev", "Google/Chrome Canary", "Chromium",
            "Microsoft Edge", "Microsoft Edge Beta", "Microsoft Edge Dev", "Vivaldi", "net.imput.helium"]
out = {}
for sub in CHROMIUM:
    try:
        cache = json.load(open(os.path.join(AS, sub, "Local State")))["profile"]["info_cache"]
    except (OSError, KeyError, ValueError):
        continue
    rows = [[d, i.get("name", d)] for d, i in cache.items() if not i.get("is_ephemeral")]
    out[sub] = sorted(rows, key=lambda r: (len(r[0]), r[0]))
ini = configparser.ConfigParser(strict=False)
if ini.read(os.path.join(AS, "Firefox/profiles.ini")):
    out["Firefox"] = [[ini[s]["Name"]] * 2 for s in ini.sections() if "Name" in ini[s] and "Path" in ini[s]]
path = os.path.expanduser("~/.config/openin/profiles.json")
os.makedirs(os.path.dirname(path), exist_ok=True)
json.dump(out, open(path, "w"))
for k, v in out.items():
    print(f"{k}: {', '.join(n for _, n in v)}")
