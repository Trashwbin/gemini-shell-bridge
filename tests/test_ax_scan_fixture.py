"""Offline AX tree scanning regression tests using a real Gemini Mac App snapshot.

Fixture: tests/fixtures/ax_tree_gsb_code_review.json
Captured from conversation "Gemini Shell Bridge 代码核查" with sidebar pruned.
"""

from __future__ import annotations

import copy
import json
import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURE_PATH = REPO_ROOT / "tests" / "fixtures" / "ax_tree_gsb_code_review.json"

PRUNED_ROLES = {
    "AXOutline",
    "AXMenuBar",
    "AXToolbar",
    "AXScrollBar",
    "AXSplitter",
    "AXMenu",
}

ALLOW_LABELS = {"允许", "始终允许", "allow", "always allow", "allow once"}
CANCEL_LABELS = {"取消", "拒绝", "cancel", "deny"}


def _node_texts(node: dict) -> list[str]:
    out: list[str] = []
    desc = node.get("description") or ""
    title = node.get("title") or ""
    if desc:
        out.append(desc)
    if title and title != desc:
        out.append(title)
    return out


def _should_prune(node: dict) -> bool:
    ident = node.get("identifier") or ""
    desc = node.get("description") or ""
    role = node.get("role") or ""
    if ident.startswith("sidebar."):
        return True
    if desc.startswith("对话轮次导航") or desc == "边栏":
        return True
    return role in PRUNED_ROLES


def _matches_label(text: str, targets: set[str]) -> bool:
    low = text.strip().lower()
    if not low or len(low) > 80:
        return False
    for sep in ("，", "、", ","):
        if sep in low:
            low = low.split(sep, 1)[0].strip()
    return low in targets


def _is_consent_prompt(text: str) -> bool:
    if not text or len(text) > 260 or " · " in text:
        return False
    low = text.lower()
    return (
        text.endswith("?")
        or text.endswith("？")
        or low.startswith(("run ", "allow ", "use ", "execute "))
        or "on your machine" in low
        or any(tok in text for tok in ("运行", "执行", "允许", "权限"))
    )


def _is_composer_desc(desc: str) -> bool:
    low = desc.lower()
    return (
        "接下来做什么" in desc
        or "分配任务" in desc
        or "问问" in desc
        or "what's next" in low
        or "assign" in low
        or "ask" in low
    )


def simulate_approver_scan(root: dict, node_budget: int = 120, max_depth: int = 28) -> dict:
    """Mirror ApproverEngine.scanAndApproveWindow traversal order and pruning."""
    visited = 0
    pruned_hits: list[str] = []
    composers: list[dict] = []
    model_selectors: list[dict] = []
    allow_hits: list[tuple[dict, dict | None]] = []
    visible_text_count = 0
    has_failed_turn_error = False

    def walk(node: dict, parent: dict | None, depth: int) -> None:
        nonlocal visited, visible_text_count, has_failed_turn_error
        if visited >= node_budget or depth > max_depth:
            return
        visited += 1
        if depth > 0 and _should_prune(node):
            pruned_hits.append(node.get("role") or "")
            return

        role = node.get("role") or ""
        ident = node.get("identifier") or ""
        desc = node.get("description") or ""
        enabled = bool(node.get("enabled", True))
        texts = _node_texts(node)

        if ident == "tab_stop_model_selector":
            model_selectors.append(node)
        if ident == "chat.failedTurnErrorView":
            has_failed_turn_error = True
        if role == "AXTextArea" and _is_composer_desc(desc):
            composers.append(node)
        if texts and role != "AXTextArea":
            visible_text_count += 1

        if enabled and role == "AXButton" and any(_matches_label(t, ALLOW_LABELS) for t in texts):
            allow_hits.append((node, parent))
            return

        if visited >= node_budget or role in ("AXStaticText", "AXImage"):
            return
        for child in reversed(node.get("children") or []):
            if visited >= node_budget:
                return
            walk(child, node, depth + 1)

    walk(root, None, 0)

    matched_cards: list[dict] = []
    for btn, parent in allow_hits:
        if not parent:
            continue
        siblings = parent.get("children") or []
        has_cancel = any(
            (s.get("role") == "AXButton")
            and any(_matches_label(t, CANCEL_LABELS) for t in _node_texts(s))
            for s in siblings
        )
        prompts = [
            t
            for s in siblings
            for t in _node_texts(s)
            if _is_consent_prompt(t)
        ]
        if has_cancel or prompts:
            matched_cards.append({"button": btn, "has_cancel": has_cancel, "prompts": prompts})

    classification = (
        "approved"
        if matched_cards
        else ("hydratingOrEmpty" if visible_text_count < 3 and not composers else "renderedNoConsent")
    )
    return {
        "visited": visited,
        "pruned_hits": pruned_hits,
        "composers": composers,
        "model_selectors": model_selectors,
        "allow_hits": allow_hits,
        "matched_cards": matched_cards,
        "has_failed_turn_error": has_failed_turn_error,
        "classification": classification,
    }


class TestAxScanFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fixture = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))

    def test_fixture_metadata_and_sidebar_pruned(self) -> None:
        self.assertEqual(self.fixture["schemaVersion"], 1)
        self.assertEqual(self.fixture["convId"], "sidebar.conversation.c_0000000000000001")
        self.assertTrue(self.fixture["pruneSidebar"])
        self.assertFalse(self.fixture["truncated"])
        self.assertGreaterEqual(self.fixture["nodeCount"], 40)

        # Verify no sidebar conversation rows or real local home paths leaked into the fixture.
        root_text = json.dumps(self.fixture["root"], ensure_ascii=False)
        self.assertNotIn("sidebar.conversation.", root_text)
        raw_text = FIXTURE_PATH.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"/Users/(?!demo\b)[^/\s\"']+", raw_text))

    def test_scan_real_completed_conversation_no_false_positive(self) -> None:
        res = simulate_approver_scan(self.fixture["root"], node_budget=120)

        # Fits well within ApproverEngine's 120-node budget and prunes sidebar/toolbar/scrollbar/splitter.
        self.assertLess(res["visited"], 120)
        for expected_pruned in ("AXToolbar", "AXScrollBar", "AXSplitter", "AXOutline"):
            self.assertIn(expected_pruned, res["pruned_hits"])

        # Finds the live composer ("接下来做什么？") and model selector ("tab_stop_model_selector").
        self.assertEqual(len(res["composers"]), 1)
        self.assertEqual(res["composers"][0].get("description"), "接下来做什么？")
        self.assertEqual(len(res["model_selectors"]), 1)
        self.assertIn("Neon", res["model_selectors"][0].get("description", ""))

        # Zero false-positive Allow clicks on a completed code-review conversation.
        self.assertEqual(res["allow_hits"], [])
        self.assertEqual(res["matched_cards"], [])
        self.assertFalse(res["has_failed_turn_error"])
        self.assertEqual(res["classification"], "renderedNoConsent")

    def test_scan_real_tree_with_injected_consent_card_hits_within_budget(self) -> None:
        tree = copy.deepcopy(self.fixture["root"])
        # Inject a realistic tool-consent card into the chat AXScrollArea's content AXGroup
        # (the exact container where Gemini renders live message & consent rows).
        split_group = tree["children"][0]["children"][0]
        chat_hosting_group = split_group["children"][2]
        chat_scroll_area = chat_hosting_group["children"][-1]
        chat_rows_group = chat_scroll_area["children"][0]

        consent_row = {
            "role": "AXRow",
            "subrole": "AXTableRow",
            "enabled": True,
            "children": [
                {
                    "role": "AXCell",
                    "enabled": True,
                    "children": [
                        {
                            "role": "AXGroup",
                            "enabled": True,
                            "children": [
                                {
                                    "role": "AXStaticText",
                                    "description": "允许运行 shell.exec？",
                                    "enabled": True,
                                },
                                {
                                    "role": "AXButton",
                                    "description": "取消",
                                    "enabled": True,
                                    "actions": ["AXPress"],
                                },
                                {
                                    "role": "AXButton",
                                    "description": "始终允许，键盘快捷键 ⌘↩",
                                    "enabled": True,
                                    "actions": ["AXPress"],
                                },
                            ],
                        }
                    ],
                }
            ],
        }
        chat_rows_group["children"].append(consent_row)

        res = simulate_approver_scan(tree, node_budget=120)
        self.assertLess(res["visited"], 120)
        self.assertEqual(len(res["matched_cards"]), 1)
        card = res["matched_cards"][0]
        self.assertTrue(card["has_cancel"])
        self.assertIn("允许运行 shell.exec？", card["prompts"])
        self.assertEqual(card["button"]["description"], "始终允许，键盘快捷键 ⌘↩")
        self.assertEqual(res["classification"], "approved")


if __name__ == "__main__":
    unittest.main()
