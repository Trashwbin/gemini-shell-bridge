#!/usr/bin/env python3
"""Write Finder DMG window layout (.DS_Store) without invoking Finder/AppleScript."""
import os
import sys
from ds_store import DSStore
from mac_alias import Alias


def main() -> int:
    if len(sys.argv) != 3:
        print(f"usage: {sys.argv[0]} <mount_point> <bg_rel_path>", file=sys.stderr)
        return 2

    mount_point = os.path.abspath(sys.argv[1])
    bg_rel = sys.argv[2]
    bg_path = os.path.join(mount_point, bg_rel)
    ds_path = os.path.join(mount_point, ".DS_Store")

    if not os.path.isfile(bg_path):
        print(f"error: background image not found: {bg_path}", file=sys.stderr)
        return 1

    bg_alias = Alias.for_file(bg_path).to_bytes()

    with DSStore.open(ds_path, "w+") as d:
        d["."]["vSrn"] = ("long", 1)
        d["."]["icvl"] = ("type", b"icnv")
        d["."]["bwsp"] = {
            "ShowStatusBar": False,
            "ShowToolbar": False,
            "ShowTabView": False,
            "ShowSidebar": False,
            "ContainerShowSidebar": False,
            "WindowBounds": "{{200, 120}, {660, 400}}",
        }
        d["."]["icvp"] = {
            "viewOptionsVersion": 1,
            "backgroundType": 2,
            "backgroundColorRed": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorBlue": 1.0,
            "backgroundImageAlias": bg_alias,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "arrangeBy": "none",
            "showIconPreview": True,
            "showItemInfo": False,
            "labelOnBottom": True,
            "textSize": 13.0,
            "iconSize": 112.0,
        }
        d["GeminiShellBridge.app"]["Iloc"] = (180, 175)
        d["Applications"]["Iloc"] = (480, 175)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
