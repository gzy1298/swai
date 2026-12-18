"""High-level App-agnostic UI actions, event-driven waits, and System One fast judgment."""
from __future__ import annotations

import os
import re
import time
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional, Tuple, Union

from .config import get_config
from .core import (
    AssertFailedError,
    ConfirmRequiredError,
    ScreenState,
    StepTimeoutError,
    UiError,
    UiNode,
    apply_pacing,
    capture_screenshot,
    check_user_abort,
    emit_capsule_event,
    get_last_state,
    get_transport,
    observe,
    shell_quote,
)
from .locators import (
    INPUT_TYPES,
    Match,
    RegionSpec,
    describe_region,
    locate,
    prune_interactive_nodes,
)


@dataclass
class DecisionResult:
    ok: bool
    choice: str = ""
    confidence: float = 0.0
    probability: float = 0.0
    score: float = 0.0
    box: Optional[Dict[str, float]] = None
    probabilities: Optional[Dict[str, float]] = None
    reason: str = ""


@dataclass
class ActStep:
    step: int
    action: str
    target: str
    confidence: float
    coords: Optional[Tuple[int, int]] = None
    changed: bool = True


@dataclass
class ActResult:
    ok: bool
    status: str  # "DONE" | "BLOCKED" | "LOW_CONFIDENCE" | "MAX_STEPS" | "STUCK" | "JEV_UNAVAILABLE"
    steps: List[ActStep] = field(default_factory=list)
    last_state: Optional[ScreenState] = None
    reason: str = ""


def launch(bundle: str, clone_index: int = 0, auto_select_clone: bool = True) -> Dict[str, Any]:
    """Launches a HarmonyOS app via host UiTool (preserves Thinking Capsule & clone handling)."""
    res = get_transport().bridge_tool(
        "ui",
        {
            "action": "launch_app",
            "bundle_name": bundle,
            "clone_index": clone_index,
            "auto_select_clone": auto_select_clone,
        },
        timeout_sec=20.0,
    )
    if not res.get("ok"):
        raise UiError(f"launch({bundle}) failed: {res.get('error') or res.get('output')}")
    return res


def tap(x: int, y: int, mode: str = "click", bundle: Optional[str] = None) -> None:
    check_user_abort()
    apply_pacing(bundle)
    rx, ry = int(round(x)), int(round(y))
    if mode == "double":
        cmd = f"uitest uiInput doubleClick {rx} {ry} >/dev/null 2>&1"
    elif mode == "long":
        cmd = f"uitest uiInput longClick {rx} {ry} >/dev/null 2>&1"
    else:
        cmd = f"uinput -T -c {rx} {ry} >/dev/null 2>&1 || uitest uiInput click {rx} {ry} >/dev/null 2>&1"
    ok, _out, err = get_transport().shell(cmd, timeout_sec=8.0)
    if not ok:
        raise UiError(f"tap({rx},{ry}) failed: {err}")


def swipe(
    direction: str = "up",
    *,
    coords: Optional[Tuple[int, int, int, int]] = None,
    duration_ms: int = 320,
    bundle: Optional[str] = None,
) -> None:
    apply_pacing(bundle)
    st = get_last_state()
    w = st.screen_w if st else 1256
    h = st.screen_h if st else 2760
    if coords:
        x1, y1, x2, y2 = coords
    else:
        d = direction.lower().strip()
        if d == "down":
            x1, y1, x2, y2 = round(w * 0.5), round(h * 0.25), round(w * 0.5), round(h * 0.78)
        elif d == "left":
            x1, y1, x2, y2 = round(w * 0.85), round(h * 0.5), round(w * 0.15), round(h * 0.5)
        elif d == "right":
            x1, y1, x2, y2 = round(w * 0.15), round(h * 0.5), round(w * 0.85), round(h * 0.5)
        else:
            x1, y1, x2, y2 = round(w * 0.5), round(h * 0.78), round(w * 0.5), round(h * 0.25)
    ok, _out, err = get_transport().shell(f"uinput -T -m {x1} {y1} {x2} {y2} {int(duration_ms)}", timeout_sec=8.0)
    if not ok:
        raise UiError(f"swipe failed: {err}")


def back() -> None:
    ok, _out, err = get_transport().shell(
        "uinput -K -d 2 -u 2 >/dev/null 2>&1 || uitest uiInput keyEvent Back >/dev/null 2>&1",
        timeout_sec=6.0,
    )
    if not ok:
        raise UiError(f"back() failed: {err}")


def home() -> None:
    ok, _out, err = get_transport().shell(
        "uinput -K -d 1 -u 1 >/dev/null 2>&1 || uitest uiInput keyEvent Home >/dev/null 2>&1",
        timeout_sec=6.0,
    )
    if not ok:
        raise UiError(f"home() failed: {err}")


def wait_for(
    *,
    id: Optional[str] = None,
    text: Optional[str] = None,
    contains: Optional[str] = None,
    node_type: Optional[str] = None,
    ocr: Optional[str] = None,
    ocr_re: Optional[str] = None,
    region: RegionSpec = None,
    clickable_only: bool = False,
    skip_inputs: bool = True,
    index: Optional[int] = None,
    strict: Optional[bool] = None,
    rel_pos: Optional[Tuple[float, float]] = None,
    intent: Optional[str] = None,
    semantic_fallback: Optional[bool] = None,
    use_box: Optional[bool] = None,
    auto_dismiss_popup: bool = False,
    bundle: Optional[str] = None,
    timeout: Optional[float] = None,
    poll: Optional[float] = None,
) -> Match:
    """Event-driven wait: polls until locator matches, with optional Jev disambiguation, popup sweep, and semantic/box self-healing."""
    cfg = get_config()
    timing = cfg.get("timing", {})
    guard = cfg.get("guard", {})
    perc = cfg.get("perception", {})
    deadline = time.time() + float(timeout if timeout is not None else timing.get("default_timeout_sec", 6.0))
    poll_sec = max(0.15, float(poll if poll is not None else timing.get("poll_sec", 0.35)))
    need_ocr = bool(ocr or ocr_re)
    allow_disambiguate = bool(guard.get("jev_disambiguate", True)) and bool(intent)
    allow_semantic = bool(guard.get("jev_semantic_fallback", False) if semantic_fallback is None else semantic_fallback)
    allow_box = bool(perc.get("jev_box", False) if use_box is None else use_box)

    polls = 0
    popup_checked = False
    while True:
        check_user_abort()
        polls += 1
        st = observe(bundle=bundle, need_ocr=need_ocr)
        disambiguator = (
            (lambda cands, desc: _jev_disambiguate_matches(cands, desc, st))
            if allow_disambiguate
            else None
        )
        hit = locate(
            st,
            id=id,
            text=text,
            contains=contains,
            node_type=node_type,
            ocr=ocr,
            ocr_re=ocr_re,
            region=region,
            clickable_only=clickable_only,
            skip_inputs=skip_inputs,
            index=index,
            strict=strict,
            rel_pos=rel_pos if time.time() >= deadline else None,
            intent=intent,
            disambiguator=disambiguator,
        )
        if hit is not None:
            return hit

        if auto_dismiss_popup and not popup_checked and polls >= 2:
            popup_checked = True
            if dismiss_if_present(bundle=bundle, use_jev=True):
                continue

        if time.time() >= deadline:
            target_desc = intent or text or contains or ocr or id or node_type or ""
            if allow_semantic and target_desc:
                healed = _jev_semantic_locate(st, target_desc, region=region, skip_inputs=skip_inputs)
                if healed is not None:
                    return healed
            if allow_box and target_desc:
                boxed = locate_box(target_desc, state=st, bundle=bundle)
                if boxed is not None:
                    return boxed
            if rel_pos:
                fallback = locate(st, rel_pos=rel_pos)
                if fallback is not None:
                    return fallback
            desc = ", ".join(
                f"{k}={v!r}"
                for k, v in (
                    ("id", id),
                    ("text", text),
                    ("contains", contains),
                    ("ocr", ocr or ocr_re),
                    ("type", node_type),
                    ("intent", intent),
                )
                if v
            )
            raise StepTimeoutError(f"Timeout waiting for ({desc or 'target'}) on {st.app}/{st.page}")
        time.sleep(poll_sec)


def wait_click(
    *,
    id: Optional[str] = None,
    text: Optional[str] = None,
    contains: Optional[str] = None,
    node_type: Optional[str] = None,
    ocr: Optional[str] = None,
    ocr_re: Optional[str] = None,
    region: RegionSpec = None,
    clickable_only: bool = False,
    skip_inputs: bool = True,
    index: Optional[int] = None,
    strict: Optional[bool] = None,
    rel_pos: Optional[Tuple[float, float]] = None,
    intent: Optional[str] = None,
    semantic_fallback: Optional[bool] = None,
    use_box: Optional[bool] = None,
    auto_dismiss_popup: bool = False,
    bundle: Optional[str] = None,
    timeout: Optional[float] = None,
    click_mode: str = "click",
    verify_change: bool = False,
) -> Match:
    """Waits for a semantic element, taps it, and optionally verifies screen transition."""
    hit = wait_for(
        id=id,
        text=text,
        contains=contains,
        node_type=node_type,
        ocr=ocr,
        ocr_re=ocr_re,
        region=region,
        clickable_only=clickable_only,
        skip_inputs=skip_inputs,
        index=index,
        strict=strict,
        rel_pos=rel_pos,
        intent=intent,
        semantic_fallback=semantic_fallback,
        use_box=use_box,
        auto_dismiss_popup=auto_dismiss_popup,
        bundle=bundle,
        timeout=timeout,
    )
    before_sig = get_last_state().signature() if (verify_change and get_last_state()) else ""
    tap(hit.x, hit.y, mode=click_mode, bundle=bundle)
    settle = float(get_config().get("timing", {}).get("post_action_settle_sec", 0.15))
    if settle > 0:
        time.sleep(settle)
    if verify_change:
        after = observe(bundle=bundle, need_ocr=bool(ocr or ocr_re))
        if after.signature() == before_sig:
            raise AssertFailedError(f"Screen did not change after tapping {hit.label}@({hit.x},{hit.y})")
    return hit


def type_text(
    value: str,
    *,
    id: Optional[str] = None,
    text: Optional[str] = None,
    contains: Optional[str] = None,
    coords: Optional[Tuple[int, int]] = None,
    clear: bool = True,
    enter: bool = False,
    bundle: Optional[str] = None,
) -> None:
    """UTF-8/Chinese-safe input supporting TextInput, SearchField, TextArea, and RichEditor."""
    apply_pacing(bundle)
    tx: Optional[int] = None
    ty: Optional[int] = None
    if coords:
        tx, ty = int(coords[0]), int(coords[1])
    else:
        st = observe(bundle=bundle, need_ocr=False)
        if id or text or contains:
            hit = locate(st, id=id, text=text, contains=contains, skip_inputs=False)
            if hit:
                tx, ty = hit.x, hit.y
        if tx is None:
            editable = next(
                (n for n in st.nodes if n.node_type in INPUT_TYPES or "editor" in n.node_id.lower() or n.hint),
                None,
            )
            if editable:
                tx, ty = editable.cx, editable.cy

    sanitized = str(value).replace("\r\n", " ").replace("\n", " ")
    quoted = shell_quote(sanitized)
    cmds: List[str] = []
    if clear and tx is not None and ty is not None:
        cmds.append(f"uinput -T -c {tx} {ty} >/dev/null 2>&1")
        cmds.append("uitest uiInput keyEvent 2072 2017 >/dev/null 2>&1 && uitest uiInput keyEvent 2055 >/dev/null 2>&1")
    if tx is not None and ty is not None:
        cmds.append(f"uitest uiInput inputText {tx} {ty} {quoted}")
    else:
        cmds.append(f"uitest uiInput text {quoted}")
    if enter:
        cmds.append("uitest uiInput keyEvent 2054 >/dev/null 2>&1")

    ok, _out, err = get_transport().shell(" && ".join(cmds), timeout_sec=15.0)
    if not ok:
        raise UiError(f"type_text failed: {err}")


def wait_until(
    *,
    text_re: Optional[str] = None,
    ocr_re: Optional[str] = None,
    predicate: Optional[Callable[[ScreenState], bool]] = None,
    settled: bool = False,
    timeout: float = 30.0,
    poll: float = 0.9,
    bundle: Optional[str] = None,
) -> ScreenState:
    """Zero-token local wait loop for loading screens, countdowns, or custom state predicates."""
    deadline = time.time() + float(timeout)
    t_pat = re.compile(text_re, re.I) if text_re else None
    o_pat = re.compile(ocr_re, re.I) if ocr_re else None
    last_sig = ""
    stable_hits = 0

    while True:
        st = observe(bundle=bundle, need_ocr=bool(o_pat or settled))
        if predicate and predicate(st):
            return st
        if t_pat and any(t_pat.search(f"{n.text} {n.desc}") for n in st.nodes):
            return st
        if o_pat and any(o_pat.search(l.text) for l in st.ocr_lines):
            return st
        if settled and not (predicate or t_pat or o_pat):
            sig = st.signature()
            if sig and sig == last_sig:
                stable_hits += 1
                if stable_hits >= 2:
                    return st
            else:
                last_sig = sig
                stable_hits = 0
        if time.time() >= deadline:
            raise StepTimeoutError(f"wait_until timed out after {timeout}s on {st.app}/{st.page}")
        time.sleep(max(0.25, float(poll)))


def dismiss_if_present(
    labels: Optional[List[str]] = None,
    bundle: Optional[str] = None,
    *,
    use_jev: bool = False,
    min_conf: float = 0.72,
) -> bool:
    """Popup sweeper: 0ms keyword fast-path + optional System One parallel popup & close-button detection."""
    check_user_abort()
    targets = labels or ["跳过", "暂不更新", "以后再说", "知道了", "关闭"]
    st = observe(bundle=bundle, need_ocr=False)
    for lbl in targets:
        hit = locate(st, text=lbl, clickable_only=False, strict=False)
        if hit:
            tap(hit.x, hit.y, bundle=bundle)
            settle = float(get_config().get("timing", {}).get("post_action_settle_sec", 0.15))
            if settle > 0:
                time.sleep(settle)
            return True

    if not use_jev or not get_config().get("perception", {}).get("jev_judge", True):
        return False

    cands = prune_interactive_nodes(st, max_candidates=24, skip_inputs=True)
    if not cands:
        return False
    criteria: Dict[str, str] = {"__NONE__": "当前没有需要关闭的干扰弹窗、广告或升级提示"}
    node_by_key: Dict[str, UiNode] = {}
    for idx, n in enumerate(cands):
        key = f"n{idx}"
        node_by_key[key] = n
        criteria[key] = _format_candidate_desc(n)

    results = judge(
        {
            "has_popup": {
                "type": "noul",
                "instructions": "当前界面是否被广告、更新提示、青少年模式或临时弹窗遮挡？",
                "criteria": {"true": "有弹窗遮挡", "false": "无弹窗遮挡"},
            },
            "close_target": {
                "type": "choice",
                "instructions": "如果存在干扰弹窗，选出最适合关闭/跳过/拒绝它的按钮；否则选 __NONE__。",
                "criteria": criteria,
            },
        },
        state=st,
        with_screen="auto",
        min_conf=min_conf,
        threshold=min_conf,
        summary="弹窗检测",
        bundle=bundle,
    )
    has_popup = results.get("has_popup")
    close_target = results.get("close_target")
    if (
        has_popup
        and has_popup.ok
        and has_popup.choice == "true"
        and close_target
        and close_target.ok
        and close_target.choice in node_by_key
    ):
        node = node_by_key[close_target.choice]
        tap(node.cx, node.cy, bundle=bundle)
        settle = float(get_config().get("timing", {}).get("post_action_settle_sec", 0.15))
        if settle > 0:
            time.sleep(settle)
        return True
    return False


def assert_state(
    *,
    page: Optional[str] = None,
    text: Optional[str] = None,
    ocr: Optional[str] = None,
    timeout: float = 5.0,
    bundle: Optional[str] = None,
) -> ScreenState:
    """Deterministic post-condition verification (raises AssertFailedError if unmet)."""
    deadline = time.time() + float(timeout)
    while True:
        st = observe(bundle=bundle, need_ocr=bool(ocr))
        page_ok = (not page) or (page.lower() in st.page.lower())
        text_ok = (not text) or any(
            text.lower() in n.text.lower() or text.lower() in n.desc.lower() for n in st.nodes
        )
        ocr_ok = (not ocr) or any(ocr.lower() in l.text.lower() for l in st.ocr_lines)
        if page_ok and text_ok and ocr_ok:
            return st
        if time.time() >= deadline:
            raise AssertFailedError(
                f"assert_state failed (expected page={page!r}, text={text!r}, ocr={ocr!r}; got {st.app}/{st.page})"
            )
        time.sleep(0.35)


def confirm_required(summary: str, capture: bool = True) -> None:
    """Stops script cleanly and hands off to Main Agent / user before irreversible commits."""
    emit_capsule_event({"event": "confirm_required", "summary": summary})
    shot = capture_screenshot("confirm") if capture else ""
    raise ConfirmRequiredError(summary, screenshot=shot)


def _should_attach_screen(with_screen: Union[bool, str], state: ScreenState) -> bool:
    if isinstance(with_screen, bool):
        return with_screen
    mode = str(with_screen or get_config().get("perception", {}).get("jev_with_screen", "auto")).strip().lower()
    if mode in ("always", "true", "on"):
        return True
    if mode in ("off", "false", "never"):
        return False
    # "auto": Tree-First — skip screenshot overhead when accessibility tree is full
    return state.tree_quality != "full"


def _format_candidate_desc(node: UiNode) -> str:
    reg = describe_region(node.rel_x, node.rel_y)
    parts = [f"[{node.node_type}]", f"({reg})"]
    if node.text:
        parts.append(f'text="{node.text}"')
    if node.desc and node.desc != node.text:
        parts.append(f'desc="{node.desc}"')
    if node.hint:
        parts.append(f'hint="{node.hint}"')
    if node.node_id:
        parts.append(f'id="{node.node_id}"')
    if node.selected:
        parts.append("selected")
    if node.checked:
        parts.append("checked")
    return " ".join(parts)


def judge(
    questions: Dict[str, Dict[str, Any]],
    *,
    with_screen: Union[bool, str] = "auto",
    state: Optional[ScreenState] = None,
    state_prefix: str = "",
    min_conf: Optional[float] = None,
    threshold: float = 0.70,
    image_detail: Optional[str] = None,
    summary: str = "",
    bundle: Optional[str] = None,
) -> Dict[str, DecisionResult]:
    """Single-pass parallel System One evaluator supporting choice / noul / score / box primitives."""
    check_user_abort()
    cfg = get_config()
    if not cfg.get("perception", {}).get("jev_judge", True):
        return {k: DecisionResult(ok=False, reason="jev_judge_disabled_by_config") for k in questions}
    if not questions:
        return {}

    if summary:
        emit_capsule_event({"event": "fast_judge", "summary": summary[:28]})
    eff_min_conf = float(min_conf if min_conf is not None else cfg.get("guard", {}).get("jev_min_confidence", 0.65))
    st = state or get_last_state() or observe(bundle=bundle, need_ocr=False)
    has_box = any(str(q.get("type") or "").lower() == "box" for q in questions.values() if isinstance(q, dict))
    attach_img = True if has_box else _should_attach_screen(with_screen, st)
    shot = capture_screenshot("judge") if attach_img else ""

    prefix = f"{state_prefix.strip()}\n" if state_prefix.strip() else ""
    payload: Dict[str, Any] = {
        "state_text": f"{prefix}[当前界面]: App={st.app} Page={st.page}\n{st.preview(24)}",
        "image_path": shot or None,
        "questions": questions,
    }
    if image_detail in ("low", "high"):
        payload["image_detail"] = image_detail

    try:
        res = get_transport().jev_decide(payload)
    finally:
        if shot:
            try:
                os.unlink(shot)
            except Exception:
                pass

    if not res.get("ok"):
        reason = str(res.get("reason") or res.get("error") or "jev_failed")
        return {k: DecisionResult(ok=False, reason=reason) for k in questions}

    answers = res.get("answers")
    if not isinstance(answers, dict):
        answers = res

    parsed: Dict[str, DecisionResult] = {}
    for q_key, q_spec in questions.items():
        q_type = str((q_spec or {}).get("type") or "").lower()
        ans = answers.get(q_key) if isinstance(answers, dict) else {}
        if q_type == "noul":
            prob = _extract_noul(ans)
            is_true = prob >= float(threshold)
            parsed[q_key] = DecisionResult(
                ok=True,
                choice="true" if is_true else "false",
                confidence=prob if is_true else (1.0 - prob),
                probability=prob,
            )
        elif q_type == "score":
            sc, conf = _extract_score(ans)
            parsed[q_key] = DecisionResult(ok=True, score=sc, confidence=conf)
        elif q_type == "box":
            box, conf = _extract_box(ans)
            if not box or conf < eff_min_conf:
                parsed[q_key] = DecisionResult(
                    ok=False,
                    box=box,
                    confidence=conf,
                    reason=f"low_confidence({conf:.2f}<{eff_min_conf})" if box else "no_box",
                )
            else:
                parsed[q_key] = DecisionResult(ok=True, box=box, confidence=conf)
        else:
            best_key, best_prob, probs = _extract_choice(ans)
            if not best_key or best_prob < eff_min_conf:
                parsed[q_key] = DecisionResult(
                    ok=False,
                    choice=best_key,
                    confidence=best_prob,
                    probabilities=probs,
                    reason=f"low_confidence({best_prob:.2f}<{eff_min_conf})",
                )
            else:
                parsed[q_key] = DecisionResult(
                    ok=True,
                    choice=best_key,
                    confidence=best_prob,
                    probabilities=probs,
                )
    return parsed


def decide(
    prompt: str,
    choices: Dict[str, str],
    *,
    with_screen: Union[bool, str] = "auto",
    min_conf: float = 0.65,
    bundle: Optional[str] = None,
) -> DecisionResult:
    """Fast System One semantic choice (up to 255 options) via local `swai-jev` proxy."""
    if not choices or len(choices) > 255:
        raise ValueError("ui.decide() requires between 1 and 255 semantic choices.")
    out = judge(
        {
            "decision": {
                "type": "choice",
                "instructions": prompt,
                "criteria": choices,
            }
        },
        with_screen=with_screen,
        min_conf=min_conf,
        summary=prompt,
        bundle=bundle,
    )
    return out.get("decision", DecisionResult(ok=False, reason="missing_decision"))


def check(
    question: str,
    *,
    with_screen: Union[bool, str] = "auto",
    threshold: float = 0.70,
    bundle: Optional[str] = None,
) -> DecisionResult:
    """Fast boolean (`noul`) state verification via local `swai-jev` proxy."""
    out = judge(
        {
            "verdict": {
                "type": "noul",
                "instructions": question,
                "criteria": {"true": "符合/已达成", "false": "不符合/未达成"},
            }
        },
        with_screen=with_screen,
        threshold=threshold,
        summary=question,
        bundle=bundle,
    )
    return out.get("verdict", DecisionResult(ok=False, reason="missing_verdict"))


def locate_box(
    instruction: str,
    *,
    state: Optional[ScreenState] = None,
    min_conf: Optional[float] = None,
    image_detail: str = "low",
    bundle: Optional[str] = None,
) -> Optional[Match]:
    """Visual grounding fallback using System One `box` primitive (normalized 0..1 coordinates)."""
    st = state or get_last_state() or observe(bundle=bundle, need_ocr=False)
    out = judge(
        {
            "target_box": {
                "type": "box",
                "instructions": instruction,
            }
        },
        with_screen=True,
        state=st,
        min_conf=min_conf,
        image_detail=image_detail,
        summary=f"box:{instruction}",
        bundle=bundle,
    )
    res = out.get("target_box")
    if not res or not res.ok or not res.box:
        return None
    b = res.box
    cx = round(((b["left"] + b["right"]) / 2.0) * st.screen_w)
    cy = round(((b["top"] + b["bottom"]) / 2.0) * st.screen_h)
    cx = max(0, min(st.screen_w, cx))
    cy = max(0, min(st.screen_h, cy))
    return Match(cx, cy, f'BOX:"{instruction}"', "jev_box", confidence=res.confidence)


def _jev_disambiguate_matches(candidates: List[Match], intent: str, state: ScreenState) -> Optional[Match]:
    if not candidates or not get_config().get("perception", {}).get("jev_judge", True):
        return None
    pool = candidates[:20]
    criteria: Dict[str, str] = {}
    for i, m in enumerate(pool):
        if m.node is not None:
            criteria[f"c{i}"] = _format_candidate_desc(m.node)
        else:
            reg = describe_region(m.x / max(1, state.screen_w), m.y / max(1, state.screen_h))
            criteria[f"c{i}"] = f'({reg}) {m.label} center=({m.x},{m.y})'

    min_conf = float(get_config().get("guard", {}).get("jev_min_confidence", 0.72))
    out = judge(
        {
            "pick": {
                "type": "choice",
                "instructions": f"当前定位命中多个候选元素，请根据意图选出最匹配的一个：{intent}",
                "criteria": criteria,
            }
        },
        with_screen="auto",
        state=state,
        min_conf=min_conf,
        summary=f"消歧:{intent}",
    )
    res = out.get("pick")
    if res and res.ok and res.choice.startswith("c"):
        try:
            idx = int(res.choice[1:])
            if 0 <= idx < len(pool):
                chosen = pool[idx]
                return Match(
                    chosen.x,
                    chosen.y,
                    chosen.label,
                    "jev_disambiguate",
                    node=chosen.node,
                    ocr_line=chosen.ocr_line,
                    confidence=res.confidence,
                )
        except ValueError:
            pass
    return None


def _jev_semantic_locate(
    state: ScreenState,
    target_desc: str,
    *,
    region: RegionSpec = None,
    skip_inputs: bool = True,
    min_conf: Optional[float] = None,
) -> Optional[Match]:
    if not get_config().get("perception", {}).get("jev_judge", True):
        return None
    cands = prune_interactive_nodes(state, region=region, skip_inputs=skip_inputs)
    if not cands:
        return None
    criteria: Dict[str, str] = {"__NONE__": "当前界面不存在与目标语义匹配的控件"}
    node_map: Dict[str, UiNode] = {}
    for i, n in enumerate(cands):
        key = f"n{i}"
        node_map[key] = n
        criteria[key] = _format_candidate_desc(n)

    eff_conf = float(min_conf if min_conf is not None else get_config().get("guard", {}).get("jev_min_confidence", 0.72))
    out = judge(
        {
            "semantic_pick": {
                "type": "choice",
                "instructions": f"精确文本定位未命中，请从当前可见控件中选出语义最符合「{target_desc}」的控件；若无匹配选 __NONE__。",
                "criteria": criteria,
            }
        },
        with_screen="auto",
        state=state,
        min_conf=eff_conf,
        summary=f"自愈:{target_desc}",
    )
    res = out.get("semantic_pick")
    if res and res.ok and res.choice in node_map:
        n = node_map[res.choice]
        return Match(n.cx, n.cy, n.label, "jev_semantic", node=n, confidence=res.confidence)
    return None


def act(
    subgoal: str,
    *,
    max_steps: int = 6,
    min_conf: Optional[float] = None,
    bundle: Optional[str] = None,
    with_screen: Union[bool, str] = "auto",
    check_irreversible: bool = True,
    max_candidates: Optional[int] = None,
) -> ActResult:
    """Jev-Mobile style System One local micro-loop for exploratory subgoals with confidence escalation."""
    check_user_abort()
    cfg = get_config()
    if not cfg.get("perception", {}).get("jev_judge", True):
        return ActResult(ok=False, status="JEV_UNAVAILABLE", reason="jev_judge_disabled_by_config")

    eff_conf = float(min_conf if min_conf is not None else cfg.get("guard", {}).get("jev_min_confidence", 0.72))
    settle = float(cfg.get("timing", {}).get("post_action_settle_sec", 0.15))
    confirm_on_commit = bool(cfg.get("guard", {}).get("confirm_on_commit", True))
    history: List[ActStep] = []
    no_change_streak = 0
    current_state: Optional[ScreenState] = None

    for step_idx in range(1, max(1, int(max_steps)) + 1):
        check_user_abort()
        st = current_state if current_state is not None else observe(bundle=bundle, need_ocr=False)
        current_state = None
        cands = prune_interactive_nodes(st, max_candidates=max_candidates, skip_inputs=False)

        criteria: Dict[str, str] = {
            "__DONE__": "子目标已经达成，无需继续操作",
            "__SCROLL_DOWN__": "目标元素不在当前屏，向下滚动查看更多内容",
            "__SCROLL_UP__": "向上滚动返回上方内容",
            "__BACK__": "当前页面走偏或需要返回上一级页面",
            "__BLOCKED__": "遇到需要登录/验证码/输入自由文本/无法判断的异常，需交回主模型",
        }
        node_map: Dict[str, UiNode] = {}
        for i, n in enumerate(cands):
            key = f"n{i}"
            node_map[key] = n
            criteria[key] = _format_candidate_desc(n)

        history_lines = "; ".join(f"#{s.step}:{s.action}({s.target})" for s in history[-4:]) or "无"
        questions: Dict[str, Dict[str, Any]] = {
            "next_action": {
                "type": "choice",
                "instructions": f"子目标：{subgoal}。请根据当前界面和历史步骤选择下一步动作或点击目标。",
                "criteria": criteria,
            }
        }
        if check_irreversible:
            questions["is_irreversible"] = {
                "type": "noul",
                "instructions": "即将执行的下一步操作是否涉及支付、转账、删除数据、发布公开内容或向他人发送消息等不可逆提交？",
                "criteria": {"true": "涉及不可逆高风险提交", "false": "普通导航/浏览/安全操作"},
            }

        results = judge(
            questions,
            with_screen=with_screen,
            state=st,
            state_prefix=f"[子目标]: {subgoal}\n[已执行步骤]: {history_lines}",
            min_conf=eff_conf,
            threshold=0.75,
            summary=f"act({step_idx}):{subgoal}",
            bundle=bundle,
        )
        action_res = results.get("next_action")
        if not action_res:
            return ActResult(ok=False, status="JEV_UNAVAILABLE", steps=history, last_state=st, reason="missing_next_action")
        if not action_res.ok:
            if action_res.reason.startswith("low_confidence"):
                return ActResult(
                    ok=False,
                    status="LOW_CONFIDENCE",
                    steps=history,
                    last_state=st,
                    reason=f"Escalating to System 2: {action_res.reason} (best={action_res.choice})",
                )
            return ActResult(ok=False, status="JEV_UNAVAILABLE", steps=history, last_state=st, reason=action_res.reason)

        choice = action_res.choice
        if choice == "__DONE__":
            history.append(ActStep(step_idx, "done", subgoal, action_res.confidence))
            return ActResult(ok=True, status="DONE", steps=history, last_state=st)

        if choice == "__BLOCKED__":
            history.append(ActStep(step_idx, "blocked", subgoal, action_res.confidence))
            return ActResult(
                ok=False,
                status="BLOCKED",
                steps=history,
                last_state=st,
                reason="System One flagged __BLOCKED__, handing off to System 2",
            )

        risk_res = results.get("is_irreversible")
        if check_irreversible and confirm_on_commit and risk_res and risk_res.ok and risk_res.choice == "true":
            target_label = node_map[choice].label if choice in node_map else choice
            confirm_required(f"ui.act({subgoal}) 即将触发高风险提交动作：{target_label}，请确认")

        before_sig = st.signature()
        if choice == "__SCROLL_DOWN__":
            swipe("up", bundle=bundle)
            action_name, target_label, coords = "scroll_down", "screen", None
        elif choice == "__SCROLL_UP__":
            swipe("down", bundle=bundle)
            action_name, target_label, coords = "scroll_up", "screen", None
        elif choice == "__BACK__":
            back()
            action_name, target_label, coords = "back", "system", None
        elif choice in node_map:
            node = node_map[choice]
            tap(node.cx, node.cy, bundle=bundle)
            action_name, target_label, coords = "tap", node.label, (node.cx, node.cy)
        else:
            return ActResult(
                ok=False,
                status="BLOCKED",
                steps=history,
                last_state=st,
                reason=f"Unknown choice key: {choice}",
            )

        if settle > 0:
            time.sleep(settle)
        after_st = observe(bundle=bundle, need_ocr=False)
        current_state = after_st
        changed = after_st.signature() != before_sig
        history.append(ActStep(step_idx, action_name, target_label, action_res.confidence, coords=coords, changed=changed))
        if changed:
            no_change_streak = 0
        else:
            no_change_streak += 1
            if no_change_streak >= 2:
                return ActResult(
                    ok=False,
                    status="STUCK",
                    steps=history,
                    last_state=after_st,
                    reason=f"No screen transition for {no_change_streak} consecutive actions; escalating to System 2",
                )

    return ActResult(
        ok=False,
        status="MAX_STEPS",
        steps=history,
        last_state=get_last_state(),
        reason=f"Reached max_steps={max_steps} without __DONE__",
    )


def _extract_noul(ans: Any) -> float:
    if not isinstance(ans, dict):
        return 0.0
    for key in ("noul", "probability", "value"):
        if isinstance(ans.get(key), (int, float)):
            return float(ans[key])
    probs = ans.get("probabilities")
    if isinstance(probs, dict) and isinstance(probs.get("true"), (int, float)):
        return float(probs["true"])
    return 0.0


def _extract_score(ans: Any) -> Tuple[float, float]:
    if not isinstance(ans, dict):
        return 0.0, 0.0
    sc = 0.0
    for key in ("score", "value"):
        if isinstance(ans.get(key), (int, float)):
            sc = float(ans[key])
            break
    conf = float(ans.get("confidence") or 1.0)
    return sc, conf


def _extract_box(ans: Any) -> Tuple[Optional[Dict[str, float]], float]:
    if not isinstance(ans, dict):
        return None, 0.0
    raw = ans.get("box") if isinstance(ans.get("box"), dict) else ans
    if all(isinstance(raw.get(k), (int, float)) for k in ("top", "bottom", "left", "right")):
        box = {k: float(raw[k]) for k in ("top", "bottom", "left", "right")}
        conf = float(ans.get("confidence") or raw.get("confidence") or 0.0)
        return box, conf
    return None, 0.0


def _extract_choice(ans: Any) -> Tuple[str, float, Dict[str, float]]:
    if not isinstance(ans, dict):
        return "", 0.0, {}
    raw_choice = ans.get("choice")
    if isinstance(raw_choice, dict):
        probs = {str(k): float(v) for k, v in raw_choice.items() if isinstance(v, (int, float))}
        if probs:
            best = max(probs.items(), key=lambda kv: kv[1])
            return best[0], best[1], probs
    probs_raw = ans.get("probabilities")
    probs = (
        {str(k): float(v) for k, v in probs_raw.items() if isinstance(v, (int, float))}
        if isinstance(probs_raw, dict)
        else {}
    )
    choice = str(raw_choice or ans.get("value") or "")
    conf = float(ans.get("confidence") or 0.0)
    if not choice and probs:
        choice, conf = max(probs.items(), key=lambda kv: kv[1])
    elif conf == 0.0 and choice in probs:
        conf = probs[choice]
    return choice, conf, probs
