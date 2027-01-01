#!/usr/bin/env python3
"""Localization (zh-Hans / en) completeness and regression checks."""
from __future__ import annotations

import pathlib
import plistlib
import re
import subprocess
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
RESOURCES_DIR = REPO_ROOT / "app" / "Resources"
SOURCES_DIR = REPO_ROOT / "app" / "Sources"
SRC_DIR = REPO_ROOT / "src"

EN_STRINGS = RESOURCES_DIR / "en.lproj" / "Localizable.strings"
ZH_STRINGS = RESOURCES_DIR / "zh-Hans.lproj" / "Localizable.strings"

STRINGS_LINE_RE = re.compile(r'^\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;\s*$')
L10N_CALL_RE = re.compile(r'L10n\.(?:t|f)\(\s*"([^"]+)"')
FORMAT_SPEC_RE = re.compile(r"%(?:\d+\$)?[-+#0 ]*(?:\d+)?(?:\.\d+)?(?:ll|l|h|hh|z|t)?[@dDuUxXoOfeEgGcCsSp]")
STRING_LITERAL_RE = re.compile(r'"(?:\\.|[^"\\])*"')
CJK_RE = re.compile(r"[\u4e00-\u9fff]")

# Pure-UI Swift files that must never contain hardcoded CJK string literals.
# (Files containing B-class Gemini AX matching lexicons — ConsentMatcher.swift,
# AgentDispatcher.swift, AXSupport.swift, SessionManager.swift,
# RemoteMcpSyncer.swift, SafeTurnDispatcher.swift — intentionally retain bilingual
# AX match terms, and L10n.swift intentionally holds the "简体中文" autonym.)
PURE_UI_SWIFT_FILES = [
    "ApproverEngine.swift",
    "HooksPanel.swift",
    "HumanAttentionDrawer.swift",
    "McpPreregisterPanel.swift",
    "PermissionPrompt.swift",
    "PreferencesPanel.swift",
    "SessionManagerPanel.swift",
    "StatusBarController.swift",
    "SubagentPanel.swift",
    "TakeoverOverlayController.swift",
]


def parse_strings_file(path: pathlib.Path) -> tuple[dict[str, str], list[str]]:
    entries: dict[str, str] = {}
    duplicates: list[str] = []
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
            continue
        m = STRINGS_LINE_RE.match(raw_line)
        if not m:
            raise AssertionError(f"Unparseable line in {path.name}: {raw_line!r}")
        key, val = m.group(1), m.group(2)
        if key in entries:
            duplicates.append(key)
        entries[key] = val
    return entries, duplicates


def extract_format_specifiers(value: str) -> list[str]:
    # Strip escaped literal percent signs first.
    cleaned = value.replace("%%", "")
    return FORMAT_SPEC_RE.findall(cleaned)


class TestLocalization(unittest.TestCase):
    def test_strings_files_exist_and_lint_cleanly(self) -> None:
        self.assertTrue(EN_STRINGS.is_file(), f"Missing {EN_STRINGS}")
        self.assertTrue(ZH_STRINGS.is_file(), f"Missing {ZH_STRINGS}")
        for path in (EN_STRINGS, ZH_STRINGS):
            res = subprocess.run(
                ["/usr/bin/plutil", "-lint", str(path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, f"plutil -lint failed for {path}: {res.stdout} {res.stderr}")

    def test_en_and_zh_keys_and_format_specifiers_match(self) -> None:
        en_map, en_dups = parse_strings_file(EN_STRINGS)
        zh_map, zh_dups = parse_strings_file(ZH_STRINGS)
        self.assertEqual(en_dups, [], f"Duplicate keys in en.lproj: {en_dups}")
        self.assertEqual(zh_dups, [], f"Duplicate keys in zh-Hans.lproj: {zh_dups}")
        self.assertGreater(len(en_map), 250)

        only_en = sorted(set(en_map) - set(zh_map))
        only_zh = sorted(set(zh_map) - set(en_map))
        self.assertEqual(only_en, [], f"Keys missing from zh-Hans.lproj: {only_en}")
        self.assertEqual(only_zh, [], f"Keys missing from en.lproj: {only_zh}")

        spec_mismatches = []
        for key in sorted(en_map):
            en_specs = sorted(extract_format_specifiers(en_map[key]))
            zh_specs = sorted(extract_format_specifiers(zh_map[key]))
            if en_specs != zh_specs:
                spec_mismatches.append((key, en_specs, zh_specs))
        self.assertEqual(spec_mismatches, [], f"Format specifier mismatches: {spec_mismatches}")

    def test_all_swift_l10n_keys_exist_in_both_tables(self) -> None:
        en_map, _ = parse_strings_file(EN_STRINGS)
        zh_map, _ = parse_strings_file(ZH_STRINGS)
        used_keys: set[str] = set()
        for swift_file in sorted(SOURCES_DIR.glob("*.swift")):
            used_keys.update(L10N_CALL_RE.findall(swift_file.read_text(encoding="utf-8")))
        self.assertGreater(len(used_keys), 250)
        missing_en = sorted(used_keys - set(en_map))
        missing_zh = sorted(used_keys - set(zh_map))
        self.assertEqual(missing_en, [], f"Keys referenced in Swift missing from en.lproj: {missing_en}")
        self.assertEqual(missing_zh, [], f"Keys referenced in Swift missing from zh-Hans.lproj: {missing_zh}")

    def test_no_stray_cjk_literals_in_pure_ui_swift_files(self) -> None:
        stray: list[str] = []
        for filename in PURE_UI_SWIFT_FILES:
            path = SOURCES_DIR / filename
            self.assertTrue(path.is_file(), f"Missing {path}")
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                code = re.sub(r"(?<!:)//.*$", "", line)
                for m in STRING_LITERAL_RE.finditer(code):
                    if CJK_RE.search(m.group(0)):
                        stray.append(f"{filename}:{lineno}: {m.group(0)}")
        self.assertEqual(stray, [], f"Stray CJK string literals in pure-UI Swift files: {stray}")

    def test_no_stray_cjk_in_python_src(self) -> None:
        stray: list[str] = []
        for py_file in sorted(SRC_DIR.glob("*.py")):
            for lineno, line in enumerate(py_file.read_text(encoding="utf-8").splitlines(), 1):
                if CJK_RE.search(line):
                    stray.append(f"{py_file.name}:{lineno}: {line.strip()}")
        self.assertEqual(stray, [], f"Stray CJK in Python src/: {stray}")

    def test_info_plist_and_build_script_bundle_lproj(self) -> None:
        with (REPO_ROOT / "app" / "Info.plist").open("rb") as fp:
            plist = plistlib.load(fp)
        locs = plist.get("CFBundleLocalizations") or []
        self.assertIn("en", locs)
        self.assertIn("zh-Hans", locs)
        build_sh = (REPO_ROOT / "app" / "build.sh").read_text(encoding="utf-8")
        self.assertIn(".lproj", build_sh)


if __name__ == "__main__":
    unittest.main()
