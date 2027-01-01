"""Offline AX tree scanning regression tests using real Gemini Mac App snapshots.

Fixtures:
- tests/fixtures/ax_tree_gsb_code_review.json: completed conversation snapshot with sidebar pruned.
- tests/fixtures/ax_tree_remote_consent_cards.json: trimmed turn containing real
  Gemini Shell Bridge Remote consent cards (tab_stop_不允许 / tab_stop_允许一次 / tab_stop_始终允许).
"""

from __future__ import annotations

import copy
import json
import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURE_PATH = REPO_ROOT / "tests" / "fixtures" / "ax_tree_gsb_code_review.json"
REMOTE_CONSENT_FIXTURE_PATH = REPO_ROOT / "tests" / "fixtures" / "ax_tree_remote_consent_cards.json"

PRUNED_ROLES = {
    "AXOutline",
    "AXMenuBar",
    "AXToolbar",
    "AXScrollBar",
    "AXSplitter",
    "AXMenu",
}

ALWAYS_ALLOW_LABELS = {"始终允许", "always allow", "allow always"}
ALLOW_LABELS = {"允许", "允许一次", "仅允许一次", "allow", "allow once"} | ALWAYS_ALLOW_LABELS
CANCEL_LABELS = {"取消", "拒绝", "不允许", "cancel", "deny", "don't allow", "do not allow"}
SKIP_LABELS = {"跳过", "skip"}
SUBMIT_LABELS = {"提交", "确认", "submit", "confirm"}
HUMAN_INPUT_TERMS = ("正在等待输入", "需要输入内容", "需要您的输入", "waiting for input", "waiting for your input")
LOADING_TERMS = ("正在加载", "加载中", "loading", "connecting")


def _node_texts(node: dict, include_value: bool = False) -> list[str]:
    out: list[str] = []
    fields = ("description", "title", "value") if include_value else ("description", "title")
    for key in fields:
        val = node.get(key) or ""
        if val and val not in out:
            out.append(val)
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
    norm = text.strip().replace("’", "'").lower()
    if not norm or len(norm) > 80:
        return False
    for candidate in targets:
        if norm == candidate:
            return True
        if norm.startswith(candidate):
            rest = norm[len(candidate):]
            if rest.startswith((",", "，", "、", "(", " (")):
                return True
    return False


def _is_always_allow_label(text: str) -> bool:
    return _matches_label(text, ALWAYS_ALLOW_LABELS)


def _has_shortcut_hint(text: str) -> bool:
    low = text.lower()
    return (
        "键盘快捷键" in text
        or "，" in text
        or "、" in text
        or "keyboard shortcut" in low
        or "," in low
    )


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


def _is_consent_detail(text: str) -> bool:
    if not text or len(text) > 400:
        return False
    return (
        "Command:" in text
        or "Args:" in text
        or text == "Details"
        or "详情" in text
        or "参数" in text
        or "命令" in text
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


def _is_human_input_waiting_text(text: str) -> bool:
    if not text or len(text) > 160:
        return False
    low = text.lower()
    return any(term in low for term in HUMAN_INPUT_TERMS)


def _is_hydration_loading_text(text: str) -> bool:
    if not text or len(text) > 120:
        return False
    norm = text.strip().lower().rstrip(".… \t")
    return norm in LOADING_TERMS


def _promote_outer_allow_button(btn: dict, ancestors: list[dict]) -> dict:
    """Mirror ConsentMatcher.promoteOuterAllowButton: walk up <=3 ancestors to outermost AXButton."""
    stop_roles = {"AXWindow", "AXApplication", "AXScrollArea"}
    target = btn
    for parent in reversed(ancestors[-3:]):
        role = parent.get("role") or ""
        if role in stop_roles:
            break
        if role == "AXButton":
            target = parent
    return target


def _match_consent_card(btn: dict, ancestors: list[dict]) -> dict | None:
    """Mirror ConsentMatcher.matchConsentCard: walk up <=4 ancestors and prefer 'Always allow'."""
    stop_roles = {"AXWindow", "AXApplication", "AXScrollArea", "AXSplitGroup"}
    for idx in range(len(ancestors) - 1, max(-1, len(ancestors) - 5), -1):
        parent = ancestors[idx]
        parent_ancestors = ancestors[:idx]
        if (parent.get("role") or "") in stop_roles:
            break
        has_cancel = False
        has_detail = False
        prompts: list[str] = []
        question_prompts: list[str] = []
        always_shortcut_btn: tuple[dict, list[dict]] | None = None
        always_bare_btn: tuple[dict, list[dict]] | None = None
        shortcut_allow_btn: tuple[dict, list[dict]] | None = None
        card_visited = 0

        def scan_card(el: dict, el_ancestors: list[dict], depth: int) -> None:
            nonlocal has_cancel, has_detail, always_shortcut_btn, always_bare_btn, shortcut_allow_btn, card_visited
            if card_visited >= 80 or depth > 8:
                return
            card_visited += 1
            role = el.get("role") or ""
            texts = _node_texts(el, include_value=True)
            enabled = bool(el.get("enabled", True))
            if texts:
                is_cancel = role == "AXButton" and any(_matches_label(t, CANCEL_LABELS) for t in texts)
                is_allow = role == "AXButton" and any(_matches_label(t, ALLOW_LABELS) for t in texts)
                if enabled and is_cancel:
                    has_cancel = True
                elif enabled and is_allow:
                    matched_txt = next(t for t in texts if _matches_label(t, ALLOW_LABELS))
                    if _is_always_allow_label(matched_txt):
                        if _has_shortcut_hint(matched_txt):
                            if always_shortcut_btn is None:
                                always_shortcut_btn = (el, list(el_ancestors))
                        elif always_bare_btn is None:
                            always_bare_btn = (el, list(el_ancestors))
                    elif shortcut_allow_btn is None and _has_shortcut_hint(matched_txt):
                        shortcut_allow_btn = (el, list(el_ancestors))
                elif not is_cancel and not is_allow:
                    for t in texts:
                        if not _matches_label(t, ALLOW_LABELS) and not _matches_label(t, CANCEL_LABELS) and _is_consent_prompt(t):
                            if t.endswith(("?", "？")):
                                if t not in question_prompts:
                                    question_prompts.append(t)
                            elif t not in prompts:
                                prompts.append(t)
                        if _is_consent_detail(t):
                            has_detail = True
            next_anc = el_ancestors + [el]
            for child in reversed(el.get("children") or []):
                if card_visited >= 80:
                    return
                scan_card(child, next_anc, depth + 1)

        scan_card(parent, parent_ancestors, 0)
        ordered_prompts = question_prompts + [p for p in prompts if p not in question_prompts]
        if (has_cancel and (ordered_prompts or has_detail)) or (ordered_prompts and has_detail):
            preferred = always_shortcut_btn or always_bare_btn or shortcut_allow_btn
            if preferred is not None:
                target = _promote_outer_allow_button(preferred[0], preferred[1])
            else:
                target = _promote_outer_allow_button(btn, ancestors)
            return {"button": target, "has_cancel": has_cancel, "has_detail": has_detail, "prompts": ordered_prompts}
    return None


def simulate_approver_scan(
    root: dict,
    node_budget: int = 120,
    max_depth: int = 28,
    allow_prefill: bool = True,
) -> dict:
    """Mirror ApproverEngine.scanAndApproveWindow traversal order, pruning, and classification."""
    visited = 0
    hit_visited: int | None = None
    pruned_hits: list[str] = []
    composers: list[dict] = []
    model_selectors: list[dict] = []
    allow_hits: list[tuple[dict, list[dict]]] = []
    matched_cards: list[dict] = []
    visible_text_count = 0
    has_progress_indicator = False
    human_input_text_hit: str | None = None
    has_radio_group = False
    choice_control_count = 0
    has_choice_skip_button = False
    has_choice_submit_button = False
    has_failed_turn_error = False

    def walk(node: dict, ancestors: list[dict], depth: int) -> None:
        nonlocal visited, hit_visited, visible_text_count, has_progress_indicator
        nonlocal human_input_text_hit, has_radio_group, choice_control_count
        nonlocal has_choice_skip_button, has_choice_submit_button, has_failed_turn_error
        if visited >= node_budget or depth > max_depth:
            return
        if matched_cards and (not allow_prefill or composers):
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

        if role == "AXProgressIndicator":
            has_progress_indicator = True
        elif role == "AXRadioGroup":
            has_radio_group = True
        elif role in ("AXRadioButton", "AXCheckBox"):
            choice_control_count += 1

        if texts:
            if role != "AXTextArea":
                visible_text_count += 1
            if role == "AXButton" and ident != "send_button":
                for t in texts:
                    if _matches_label(t, SKIP_LABELS):
                        has_choice_skip_button = True
                    if _matches_label(t, SUBMIT_LABELS):
                        has_choice_submit_button = True
            for t in texts:
                if human_input_text_hit is None and _is_human_input_waiting_text(t):
                    human_input_text_hit = t
                if not has_progress_indicator and _is_hydration_loading_text(t):
                    has_progress_indicator = True

        if enabled and not matched_cards and role == "AXButton" and any(_matches_label(t, ALLOW_LABELS) for t in texts):
            promoted = _promote_outer_allow_button(node, ancestors)
            promoted_anc = ancestors[: ancestors.index(promoted)] if promoted in ancestors else ancestors
            allow_hits.append((promoted, list(promoted_anc)))
            card = _match_consent_card(promoted, promoted_anc)
            if card is not None:
                matched_cards.append(card)
                hit_visited = visited
            return

        if visited >= node_budget or role in ("AXStaticText", "AXImage"):
            return
        next_ancestors = ancestors + [node]
        for child in reversed(node.get("children") or []):
            if visited >= node_budget or (matched_cards and (not allow_prefill or composers)):
                return
            walk(child, next_ancestors, depth + 1)

    walk(root, [], 0)

    if matched_cards:
        classification = "approved"
    elif (
        human_input_text_hit is not None
        or has_radio_group
        or choice_control_count >= 2
        or (has_choice_skip_button and has_choice_submit_button)
    ):
        classification = "humanInputRequired"
    elif has_progress_indicator or (visible_text_count < 3 and not composers):
        classification = "hydratingOrEmpty"
    else:
        classification = "renderedNoConsent"

    return {
        "visited": visited,
        "hit_visited": hit_visited,
        "pruned_hits": pruned_hits,
        "composers": composers,
        "model_selectors": model_selectors,
        "allow_hits": allow_hits,
        "matched_cards": matched_cards,
        "has_failed_turn_error": has_failed_turn_error,
        "classification": classification,
    }


def _find_remote_consent_cards(node: dict) -> list[dict]:
    found: list[dict] = []
    if node.get("role") == "AXGroup" and node.get("description") == "Gemini Shell Bridge Remote":
        found.append(node)
    for child in node.get("children") or []:
        found.extend(_find_remote_consent_cards(child))
    return found


def _chat_rows_group(tree: dict) -> dict:
    split_group = tree["children"][0]["children"][0]
    chat_hosting_group = split_group["children"][2]
    chat_scroll_area = chat_hosting_group["children"][-1]
    return chat_scroll_area["children"][0]


def _make_row(children: list[dict]) -> dict:
    return {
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
                        "children": children,
                    }
                ],
            }
        ],
    }


class TestAxScanFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fixture = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))
        cls.remote_fixture = json.loads(REMOTE_CONSENT_FIXTURE_PATH.read_text(encoding="utf-8"))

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
        consent_row = _make_row([
            {"role": "AXStaticText", "description": "允许运行 shell.exec？", "enabled": True},
            {"role": "AXButton", "description": "取消", "enabled": True, "actions": ["AXPress"]},
            {"role": "AXButton", "description": "始终允许，键盘快捷键 ⌘↩", "enabled": True, "actions": ["AXPress"]},
        ])
        _chat_rows_group(tree)["children"].append(consent_row)

        res = simulate_approver_scan(tree, node_budget=120)
        self.assertLess(res["visited"], 120)
        self.assertEqual(len(res["matched_cards"]), 1)
        card = res["matched_cards"][0]
        self.assertTrue(card["has_cancel"])
        self.assertIn("允许运行 shell.exec？", card["prompts"])
        self.assertEqual(card["button"]["description"], "始终允许，键盘快捷键 ⌘↩")
        self.assertEqual(res["classification"], "approved")

    def test_remote_consent_cards_settled_disabled_no_false_positive(self) -> None:
        self.assertEqual(self.remote_fixture["schemaVersion"], 1)
        self.assertEqual(self.remote_fixture["convId"], "sidebar.conversation.c_0000000000000002")
        self.assertTrue(self.remote_fixture["pruneSidebar"])
        self.assertFalse(self.remote_fixture["truncated"])

        # Sanitization check: no real user home path or sidebar conversation IDs leaked.
        raw_text = REMOTE_CONSENT_FIXTURE_PATH.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"/Users/(?!demo\b)[^/\s\"']+", raw_text))
        self.assertNotIn("sidebar.conversation.", json.dumps(self.remote_fixture["root"], ensure_ascii=False))

        cards = _find_remote_consent_cards(self.remote_fixture["root"])
        self.assertEqual(len(cards), 4)
        for card in cards:
            btns = {
                ch.get("identifier"): ch
                for ch in (card.get("children") or [])
                if ch.get("role") == "AXButton" and ch.get("identifier")
            }
            self.assertEqual(set(btns.keys()), {"tab_stop_不允许", "tab_stop_允许一次", "tab_stop_始终允许"})
            for btn in btns.values():
                self.assertFalse(btn.get("enabled"), "settled consent card buttons must remain disabled")

        # Already-clicked (enabled=False) Remote MCP cards must never trigger a click.
        res = simulate_approver_scan(self.remote_fixture["root"], node_budget=180)
        self.assertEqual(res["allow_hits"], [])
        self.assertEqual(res["matched_cards"], [])
        self.assertEqual(res["classification"], "renderedNoConsent")

    def test_remote_consent_card_active_prefers_always_allow(self) -> None:
        tree = copy.deepcopy(self.remote_fixture["root"])
        cards = _find_remote_consent_cards(tree)
        self.assertEqual(len(cards), 4)

        # Activate the latest Remote MCP consent card (leaving earlier settled cards disabled).
        latest_card = cards[-1]
        for ch in latest_card.get("children") or []:
            if ch.get("identifier") in {"tab_stop_不允许", "tab_stop_允许一次", "tab_stop_始终允许"}:
                ch["enabled"] = True

        res = simulate_approver_scan(tree, node_budget=120, allow_prefill=False)
        self.assertIsNotNone(res["hit_visited"])
        self.assertLess(res["hit_visited"], 120)
        self.assertLess(res["visited"], 120)
        self.assertEqual(len(res["matched_cards"]), 1)
        matched = res["matched_cards"][0]
        self.assertTrue(matched["has_cancel"])
        self.assertEqual(matched["button"]["identifier"], "tab_stop_始终允许")
        self.assertEqual(matched["button"]["description"], "始终允许")
        self.assertTrue(any("选择允许 Gemini 在此应用上执行操作" in p for p in matched["prompts"]))
        self.assertTrue(matched["prompts"][0].endswith("？"))
        self.assertEqual(res["classification"], "approved")

        # Disabled cancel + disabled always-allow: cancel must NOT count and disabled always-allow must NOT be selected.
        disabled_always = copy.deepcopy(tree)
        latest_dis = _find_remote_consent_cards(disabled_always)[-1]
        for ch in latest_dis.get("children") or []:
            if ch.get("identifier") in {"tab_stop_不允许", "tab_stop_始终允许"}:
                ch["enabled"] = False
            elif ch.get("identifier") == "tab_stop_允许一次":
                ch["enabled"] = True
        res_dis = simulate_approver_scan(disabled_always, node_budget=120, allow_prefill=False)
        self.assertEqual(len(res_dis["matched_cards"]), 1)
        self.assertFalse(res_dis["matched_cards"][0]["has_cancel"])
        self.assertEqual(res_dis["matched_cards"][0]["button"]["identifier"], "tab_stop_允许一次")
        self.assertNotIn("始终允许", res_dis["matched_cards"][0]["prompts"])
        self.assertNotIn("允许一次", res_dis["matched_cards"][0]["prompts"])

        # Bare Cancel + Allow buttons without any prompt or detail must NOT match as a consent card.
        bare_dialog = _make_row([
            {"role": "AXButton", "description": "取消", "enabled": True, "actions": ["AXPress"]},
            {"role": "AXButton", "description": "允许", "enabled": True, "actions": ["AXPress"]},
        ])
        bare_tree = copy.deepcopy(self.fixture["root"])
        _chat_rows_group(bare_tree)["children"] = [bare_dialog]
        res_bare = simulate_approver_scan(bare_tree, node_budget=120, allow_prefill=False)
        self.assertEqual(res_bare["matched_cards"], [])

        # English consent card with question prompt + Cancel + Allow still matches cleanly.
        en_row = _make_row([
            {"role": "AXStaticText", "description": "Let Gemini use shell.exec?", "enabled": True},
            {"role": "AXButton", "description": "Deny", "enabled": True, "actions": ["AXPress"]},
            {"role": "AXButton", "description": "Allow", "enabled": True, "actions": ["AXPress"]},
        ])
        en_tree = copy.deepcopy(self.fixture["root"])
        _chat_rows_group(en_tree)["children"] = [en_row]
        res_en = simulate_approver_scan(en_tree, node_budget=120, allow_prefill=False)
        self.assertEqual(len(res_en["matched_cards"]), 1)
        self.assertTrue(res_en["matched_cards"][0]["has_cancel"])
        self.assertEqual(res_en["matched_cards"][0]["button"]["description"], "Allow")

        # When cancel + allow-once are enabled while always-allow is disabled, fall back to allow-once.
        fallback_once = copy.deepcopy(tree)
        latest_once = _find_remote_consent_cards(fallback_once)[-1]
        for ch in latest_once.get("children") or []:
            if ch.get("identifier") in {"tab_stop_不允许", "tab_stop_允许一次"}:
                ch["enabled"] = True
            elif ch.get("identifier") == "tab_stop_始终允许":
                ch["enabled"] = False
        res_once = simulate_approver_scan(fallback_once, node_budget=120, allow_prefill=False)
        self.assertEqual(len(res_once["matched_cards"]), 1)
        self.assertEqual(res_once["matched_cards"][0]["button"]["identifier"], "tab_stop_允许一次")

        # Even if 'tab_stop_允许一次' is encountered before 'tab_stop_始终允许' during reversed traversal,
        # matchConsentCard must still promote and click 'tab_stop_始终允许'.
        reordered = copy.deepcopy(tree)
        latest_reordered = _find_remote_consent_cards(reordered)[-1]
        children = latest_reordered["children"]
        idx_once = next(i for i, c in enumerate(children) if c.get("identifier") == "tab_stop_允许一次")
        idx_always = next(i for i, c in enumerate(children) if c.get("identifier") == "tab_stop_始终允许")
        children[idx_once], children[idx_always] = children[idx_always], children[idx_once]

        res_reordered = simulate_approver_scan(reordered, node_budget=120, allow_prefill=False)
        self.assertEqual(len(res_reordered["matched_cards"]), 1)
        self.assertEqual(res_reordered["matched_cards"][0]["button"]["identifier"], "tab_stop_始终允许")
        self.assertEqual(res_reordered["matched_cards"][0]["button"]["description"], "始终允许")

    def test_long_conversation_reversed_scan_hits_tail_card_within_budget(self) -> None:
        tree = copy.deepcopy(self.fixture["root"])
        rows = _chat_rows_group(tree)["children"]

        # Prepend 30 historical rows (~180+ nodes) before the live tail consent card.
        history_rows = [
            _make_row([
                {"role": "AXHeading", "description": f"历史轮次 {i}", "enabled": True},
                {"role": "AXStaticText", "description": f"这是第 {i} 条较长的历史消息内容。", "enabled": True},
                {"role": "AXButton", "identifier": "copy-button", "description": "复制回答", "enabled": True},
            ])
            for i in range(30)
        ]
        tail_consent = _make_row([
            {"role": "AXStaticText", "description": "允许运行 shell.exec？", "enabled": True},
            {"role": "AXButton", "description": "取消", "enabled": True, "actions": ["AXPress"]},
            {"role": "AXButton", "description": "始终允许，键盘快捷键 ⌘↩", "enabled": True, "actions": ["AXPress"]},
        ])
        _chat_rows_group(tree)["children"] = history_rows + rows + [tail_consent]

        res = simulate_approver_scan(tree, node_budget=120, allow_prefill=False)
        self.assertIsNotNone(res["hit_visited"])
        self.assertLess(res["hit_visited"], 60)
        self.assertLess(res["visited"], 120)
        self.assertEqual(len(res["matched_cards"]), 1)
        self.assertEqual(res["matched_cards"][0]["button"]["description"], "始终允许，键盘快捷键 ⌘↩")
        self.assertEqual(res["classification"], "approved")

    def test_resolved_history_dot_prompt_ignored(self) -> None:
        self.assertFalse(_is_consent_prompt("Run shell.exec? · 允许"))
        self.assertFalse(_is_consent_prompt("允许运行 shell.exec？ · 始终允许"))

        tree = copy.deepcopy(self.fixture["root"])
        resolved_row = _make_row([
            {"role": "AXStaticText", "description": "Run shell.exec? · 允许", "enabled": True},
            # Even if an inert bare '允许' button sits in the same resolved row without a cancel button,
            # the ' · ' history summary must not qualify as a live consent prompt.
            {"role": "AXButton", "description": "允许", "enabled": True},
        ])
        _chat_rows_group(tree)["children"].append(resolved_row)

        res = simulate_approver_scan(tree, node_budget=120)
        self.assertEqual(res["matched_cards"], [])
        self.assertEqual(res["classification"], "renderedNoConsent")

    def test_button_priority_shortcut_and_nested_outer_button_promotion(self) -> None:
        tree = copy.deepcopy(self.fixture["root"])
        nested_shortcut_always = {
            "role": "AXButton",
            "identifier": "outer_always_shortcut_btn",
            "description": "始终允许，键盘快捷键 ⌘↩",
            "enabled": True,
            "actions": ["AXPress"],
            "children": [
                {
                    "role": "AXGroup",
                    "enabled": True,
                    "children": [
                        {
                            "role": "AXButton",
                            "identifier": "inner_always_shortcut_btn",
                            "description": "始终允许，键盘快捷键 ⌘↩",
                            "enabled": True,
                            "actions": ["AXPress"],
                        }
                    ],
                }
            ],
        }
        consent_row = _make_row([
            {"role": "AXStaticText", "description": "允许运行 shell.exec？", "enabled": True},
            {"role": "AXButton", "description": "取消", "enabled": True, "actions": ["AXPress"]},
            # Put nested shortcut Always-Allow BEFORE bare Always-Allow and Allow-Once
            # so reversed traversal visits Allow-Once first and must promote to outer_always_shortcut_btn.
            nested_shortcut_always,
            {"role": "AXButton", "identifier": "bare_always_btn", "description": "始终允许", "enabled": True},
            {"role": "AXButton", "identifier": "allow_once_btn", "description": "允许一次", "enabled": True},
        ])
        _chat_rows_group(tree)["children"].append(consent_row)

        res = simulate_approver_scan(tree, node_budget=120, allow_prefill=False)
        self.assertEqual(len(res["matched_cards"]), 1)
        picked = res["matched_cards"][0]["button"]
        self.assertEqual(picked["identifier"], "outer_always_shortcut_btn")
        self.assertEqual(picked["description"], "始终允许，键盘快捷键 ⌘↩")
        self.assertEqual(res["classification"], "approved")

    def test_attention_page_classifications_and_failed_turn_error(self) -> None:
        # 1. Multiple-choice questionnaire (AXRadioGroup) -> humanInputRequired.
        radio_tree = copy.deepcopy(self.fixture["root"])
        _chat_rows_group(radio_tree)["children"].append(
            _make_row([
                {"role": "AXStaticText", "description": "请选择部署环境", "enabled": True},
                {
                    "role": "AXRadioGroup",
                    "enabled": True,
                    "children": [
                        {"role": "AXRadioButton", "description": "Staging", "enabled": True},
                        {"role": "AXRadioButton", "description": "Production", "enabled": True},
                    ],
                },
            ])
        )
        res_radio = simulate_approver_scan(radio_tree, node_budget=120)
        self.assertEqual(res_radio["classification"], "humanInputRequired")

        # 2. Skip + Submit choice card -> humanInputRequired.
        choice_tree = copy.deepcopy(self.fixture["root"])
        _chat_rows_group(choice_tree)["children"].append(
            _make_row([
                {"role": "AXStaticText", "description": "是否继续下一步？", "enabled": True},
                {"role": "AXButton", "description": "跳过", "enabled": True},
                {"role": "AXButton", "description": "提交", "enabled": True},
            ])
        )
        res_choice = simulate_approver_scan(choice_tree, node_budget=120)
        self.assertEqual(res_choice["classification"], "humanInputRequired")

        # 3. Loading spinner (AXProgressIndicator) -> hydratingOrEmpty.
        loading_tree = copy.deepcopy(self.fixture["root"])
        _chat_rows_group(loading_tree)["children"].append(
            _make_row([{"role": "AXProgressIndicator", "description": "加载中", "enabled": True}])
        )
        res_loading = simulate_approver_scan(loading_tree, node_budget=120)
        self.assertEqual(res_loading["classification"], "hydratingOrEmpty")

        # 4. Failed turn error banner -> has_failed_turn_error=True.
        failed_tree = copy.deepcopy(self.fixture["root"])
        _chat_rows_group(failed_tree)["children"].append(
            _make_row([
                {
                    "role": "AXGroup",
                    "identifier": "chat.failedTurnErrorView",
                    "description": "出了点问题，请重试",
                    "enabled": True,
                }
            ])
        )
        res_failed = simulate_approver_scan(failed_tree, node_budget=120)
        self.assertTrue(res_failed["has_failed_turn_error"])
        self.assertEqual(res_failed["classification"], "renderedNoConsent")


if __name__ == "__main__":
    unittest.main()
