"""Microkernel transport, ScreenState parser, lazy perception, and Fail-Fast checkpoint runner."""
from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, Iterator, List, Optional, Tuple

from .config import get_config

LAYOUT_DUMP_PATH = "/data/local/tmp/sw_ui_layout.json"
DEFAULT_PIP_STATE_FILE = "/data/storage/el2/base/haps/entry/files/.swai_pip_state.json"
_M_FALSE_MARKER = "__SWAI_M_FALSE_OK__"
_BOUNDS_RE = re.compile(r"\[\s*(-?\d+)\s*,\s*(-?\d+)\s*\]\s*\[\s*(-?\d+)\s*,\s*(-?\d+)\s*\]")
_OCR_LINE_RE = re.compile(
    r'^@ocr\d+\s+"(.*)"\s+center=\((-?\d+),(-?\d+)\)\s+bounds=\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]$'
)
_SYSTEM_DIALOG_RE = re.compile(r"选择打开方式|允许|禁止|始终允许|仅使用期间允许|取消|确定|权限|授予|不再询问")
_SELF_CAPSULE_RE = re.compile(
    r"后台保活运行中|点击返回\s*Swai|Swai\s*思考胶囊|正在分析界面并规划下一步|正在理解任务需求"
)


class UiError(RuntimeError):
    """Base error for swai_ui automation."""


class StepTimeoutError(UiError):
    """Raised when an expected UI element or condition does not appear before timeout."""


class AmbiguousMatchError(UiError):
    """Raised when strict locator matching finds multiple distinct interactive candidates."""


class AssertFailedError(UiError):
    """Raised when a post-condition assertion does not hold."""


class ConfirmRequiredError(UiError):
    """Raised to pause execution before an irreversible/high-risk commit action."""

    def __init__(self, summary: str, screenshot: str = "") -> None:
        super().__init__(summary)
        self.summary = summary
        self.screenshot = screenshot


class UserStoppedError(UiError):
    """Raised immediately when the user taps the Stop/Pause control on the floating capsule."""


@dataclass
class UiNode:
    index: int
    text: str
    hint: str
    desc: str
    node_id: str
    node_type: str
    bundle: str
    page: str
    left: int
    top: int
    right: int
    bottom: int
    clickable: bool
    scrollable: bool
    enabled: bool
    focused: bool
    selected: bool
    checked: bool
    screen_w: int = 1256
    screen_h: int = 2760
    host_win_id: str = ""

    @property
    def cx(self) -> int:
        return round((self.left + self.right) / 2)

    @property
    def cy(self) -> int:
        return round((self.top + self.bottom) / 2)

    @property
    def rel_x(self) -> float:
        return self.cx / max(1, self.screen_w)

    @property
    def rel_y(self) -> float:
        return self.cy / max(1, self.screen_h)

    @property
    def label(self) -> str:
        return self.text or self.desc or self.hint or self.node_id or self.node_type

    def to_line(self) -> str:
        parts = [f"@{self.index}", f"[{self.node_type}]"]
        if self.text:
            parts.append(f'text="{self.text}"')
        if self.desc:
            parts.append(f'desc="{self.desc}"')
        if self.hint:
            parts.append(f'hint="{self.hint}"')
        if self.node_id:
            parts.append(f'id="{self.node_id}"')
        parts.append(f"center=({self.cx},{self.cy})")
        flags = [
            f
            for f, ok in (
                ("clickable", self.clickable),
                ("scrollable", self.scrollable),
                ("focused", self.focused),
                ("selected", self.selected),
                ("checked", self.checked),
                ("disabled", not self.enabled),
            )
            if ok
        ]
        if flags:
            parts.append(",".join(flags))
        return " ".join(parts)


@dataclass
class OcrLine:
    text: str
    cx: int
    cy: int
    left: int
    top: int
    right: int
    bottom: int
    screen_w: int = 1256
    screen_h: int = 2760

    @property
    def rel_x(self) -> float:
        return self.cx / max(1, self.screen_w)

    @property
    def rel_y(self) -> float:
        return self.cy / max(1, self.screen_h)


@dataclass
class ScreenState:
    app: str = "unknown"
    page: str = "unknown"
    screen_w: int = 1256
    screen_h: int = 2760
    tree_quality: str = "empty"  # "full" | "sparse" | "empty"
    nodes: List[UiNode] = field(default_factory=list)
    ocr_lines: List[OcrLine] = field(default_factory=list)
    overlay_bounds: List[Tuple[int, int, int, int]] = field(default_factory=list)
    timestamp: float = field(default_factory=time.time)

    def preview(self, max_nodes: int = 28) -> str:
        header = (
            f"Screen: {self.screen_w}x{self.screen_h} | App: {self.app} | "
            f"Page: {self.page} | TreeQuality: {self.tree_quality} | Nodes: {len(self.nodes)}"
        )
        interactive = [n for n in self.nodes if n.clickable or n.text or n.desc]
        shown = (interactive or self.nodes)[:max_nodes]
        lines = [header] + [n.to_line() for n in shown]
        if self.ocr_lines:
            ocr_joined = " | ".join(f'"{l.text}"@({l.cx},{l.cy})' for l in self.ocr_lines[:20])
            lines.append(f"[OCR]: {ocr_joined}")
        return "\n".join(lines)

    def signature(self) -> str:
        tokens = [self.app, self.page, str(len(self.nodes))]
        for n in self.nodes[:24]:
            if n.text or n.desc or n.node_id:
                tokens.append(f"{n.node_id}:{n.text or n.desc}")
        if not self.nodes and self.ocr_lines:
            tokens.extend(l.text for l in self.ocr_lines[:16])
        return "|".join(tokens)


def shell_quote(value: str) -> str:
    return "'" + str(value).replace("'", "'\\''") + "'"


class Transport:
    """Pluggable host transport: direct C++ `hdc.shell` + loopback `127.0.0.1:38081` + Jev proxy."""

    def shell(self, cmd: str, timeout_sec: float = 12.0) -> Tuple[bool, str, str]:
        try:
            import hdc  # type: ignore
        except ImportError as exc:
            return False, "", f"hdc module unavailable: {exc}"
        res = hdc.shell(cmd)
        return bool(getattr(res, "ok", False)), str(getattr(res, "output", "") or ""), str(getattr(res, "error", "") or "")

    def bridge_tool(self, tool: str, args: Dict[str, Any], timeout_sec: float = 25.0) -> Dict[str, Any]:
        port = int(os.environ.get("SWAI_TOOL_BRIDGE_PORT") or os.environ.get("PIHA_TOOL_BRIDGE_PORT") or "38081")
        url = f"http://127.0.0.1:{port}/v1/tool/execute"
        payload = json.dumps(
            {
                "requestId": f"py-{tool}-{int(time.time() * 1000)}",
                "tool": tool,
                "args": args,
                "deadlineMs": int((time.time() + timeout_sec) * 1000),
            }
        ).encode("utf-8")
        req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"}, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except Exception as exc:
            return {"ok": False, "output": "", "error": f"Bridge call ({tool}) failed: {exc}"}

    def jev_decide(self, payload: Dict[str, Any], timeout_sec: float = 12.0) -> Dict[str, Any]:
        url = (os.environ.get("SWAI_JEV_LOCAL_URL") or "").strip()
        token = (os.environ.get("SWAI_JEV_LOCAL_TOKEN") or "").strip()
        if not url:
            return {"ok": False, "reason": "jev_proxy_unavailable"}
        body = json.dumps(payload).encode("utf-8")
        headers = {"Content-Type": "application/json"}
        if token:
            headers["X-Swai-Token"] = token
        req = urllib.request.Request(url, data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")[:200]
            return {"ok": False, "reason": f"http_{exc.code}", "error": detail}
        except Exception as exc:
            return {"ok": False, "reason": "request_error", "error": str(exc)}

    def emit_capsule_event(self, payload: Dict[str, Any]) -> None:
        """Fire-and-forget live telemetry update to the HarmonyOS Thinking Capsule (<2ms)."""
        def _send() -> None:
            try:
                self.bridge_tool("swai_capsule_event", payload, timeout_sec=0.8)
            except Exception:
                pass

        try:
            t = threading.Thread(target=_send, daemon=True)
            t.start()
        except Exception:
            pass


_TRANSPORT: Transport = Transport()
_LAST_STATE: Optional[ScreenState] = None
_RUN_CTX: Dict[str, Any] = {"completed": [], "current_step": "", "last_action_by_bundle": {}}
_SUPPORTS_MERGE_FALSE: Optional[bool] = None


def set_transport(transport: Transport) -> None:
    global _TRANSPORT, _SUPPORTS_MERGE_FALSE
    _TRANSPORT = transport
    _SUPPORTS_MERGE_FALSE = None


def _read_pip_state_raw() -> Dict[str, Any]:
    path = (os.environ.get("SWAI_PIP_STATE_FILE") or DEFAULT_PIP_STATE_FILE).strip()
    try:
        if path and os.path.isfile(path):
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                return data
    except Exception:
        pass
    return {}


def _read_pip_state_hint() -> Tuple[bool, str, List[Tuple[int, int, int, int]]]:
    data = _read_pip_state_raw()
    if data:
        active = bool(data.get("active", False))
        win_id = str(data.get("windowId") or "").strip() if active else ""
        raw_bounds = data.get("excludeBounds") if active else []
        bounds: List[Tuple[int, int, int, int]] = []
        if isinstance(raw_bounds, list):
            for item in raw_bounds:
                if isinstance(item, list) and len(item) == 4:
                    bounds.append((int(item[0]), int(item[1]), int(item[2]), int(item[3])))
        return active, win_id, bounds
    return False, "", []


def check_user_abort() -> None:
    """Raises UserStoppedError immediately if the user tapped Stop on the floating capsule."""
    data = _read_pip_state_raw()
    if bool(data.get("abortRequested", False)):
        raise UserStoppedError("用户已通过悬浮窗紧急中止任务")


def emit_capsule_event(payload: Dict[str, Any]) -> None:
    try:
        _TRANSPORT.emit_capsule_event(payload)
    except Exception:
        pass


def get_transport() -> Transport:
    return _TRANSPORT


def get_last_state() -> Optional[ScreenState]:
    return _LAST_STATE


def _read_bool(attrs: Dict[str, Any], key: str, default: bool) -> bool:
    v = attrs.get(key, default)
    if isinstance(v, bool):
        return v
    if isinstance(v, str):
        low = v.strip().lower()
        if low in ("true", "1"):
            return True
        if low in ("false", "0"):
            return False
    return default


def _is_status_bar_win(w: Dict[str, Any]) -> bool:
    return w["bundle"] == "com.ohos.sceneboard" and (
        (w["bottom"] - w["top"]) <= 200 or w["bottom"] <= 220
    )


def _is_self_overlay_win(
    w: Dict[str, Any],
    all_nodes: List[UiNode],
    all_windows: Dict[str, Dict[str, Any]],
    screen_w: int,
    screen_h: int,
    capsule_visible: bool,
    pip_window_id: str,
    req_bundle: str,
) -> bool:
    if req_bundle == "com.shuwei.shellbridge":
        return False
    win_id = str(w.get("win") or "")
    bundle = str(w.get("bundle") or "")
    width = max(0, int(w.get("right", 0)) - int(w.get("left", 0)))
    height = max(0, int(w.get("bottom", 0)) - int(w.get("top", 0)))

    if pip_window_id and win_id == pip_window_id:
        return True
    if bundle == "com.shuwei.shellbridge":
        is_compact = width <= screen_w * 0.62 and height <= screen_h * 0.38
        if is_compact or capsule_visible:
            return True
        has_other_app = any(
            ow["bundle"] not in ("com.shuwei.shellbridge", "com.ohos.sceneboard")
            for ow in all_windows.values()
        )
        return has_other_app
    if bundle == "com.ohos.sceneboard" and not _is_status_bar_win(w):
        win_nodes = [
            n for n in all_nodes
            if n.bundle == "com.ohos.sceneboard" and (not win_id or n.host_win_id == win_id)
        ]
        if any(_SYSTEM_DIALOG_RE.search(f"{n.text} {n.desc}") for n in win_nodes):
            return False
        if any(_SELF_CAPSULE_RE.search(f"{n.text} {n.desc}") for n in win_nodes):
            return True
        if capsule_visible and 120 <= width <= screen_w * 0.58 and 80 <= height <= screen_h * 0.30:
            return True
    return False


def parse_layout_tree(
    raw_json: str,
    bundle: Optional[str] = None,
    *,
    filter_self_overlay: bool = True,
    capsule_visible: Optional[bool] = None,
    pip_window_id: Optional[str] = None,
) -> ScreenState:
    data = json.loads(raw_json)
    all_nodes: List[UiNode] = []
    windows: Dict[str, Dict[str, Any]] = {}
    screen_w = 0
    screen_h = 0

    def visit(item: Any, inh_bundle: str, inh_page: str, inh_win: str, inh_focused: bool) -> List[str]:
        nonlocal screen_w, screen_h
        if not isinstance(item, dict):
            return []
        attrs = item.get("attributes") if isinstance(item.get("attributes"), dict) else item
        raw_bundle = str(attrs.get("bundleName") or item.get("bundleName") or "").strip()
        raw_page = str(attrs.get("pagePath") or item.get("pagePath") or "").strip()
        raw_win = str(attrs.get("hostWindowId") or item.get("hostWindowId") or "").strip()

        cur_bundle = raw_bundle or inh_bundle
        cur_page = raw_page or ("" if raw_bundle and raw_bundle != inh_bundle else inh_page)
        cur_win = raw_win or inh_win
        focused = _read_bool(attrs, "focused", False)
        win_focused = focused or inh_focused

        m = _BOUNDS_RE.search(str(attrs.get("bounds") or item.get("bounds") or ""))
        pushed: Optional[UiNode] = None
        own_labels: List[str] = []

        if m:
            l, t, r, b = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))
            if r > l and b > t:
                screen_w = max(screen_w, r)
                screen_h = max(screen_h, b)
                visible = _read_bool(attrs, "visible", True)
                enabled = _read_bool(attrs, "enabled", True)
                clickable = _read_bool(attrs, "clickable", False)
                scrollable = _read_bool(attrs, "scrollable", False)
                selected = _read_bool(attrs, "selected", False)
                checked = _read_bool(attrs, "checked", False)
                text = str(attrs.get("text") or "").strip()
                hint = str(attrs.get("hint") or "").strip()
                desc = str(attrs.get("description") or attrs.get("accessibilityText") or "").strip()
                node_id = str(attrs.get("id") or "").strip()
                node_type = str(attrs.get("type") or "Component").strip()

                if cur_bundle and visible:
                    wkey = f"{cur_win}|{cur_bundle}"
                    winfo = windows.get(wkey)
                    if not winfo:
                        winfo = {
                            "bundle": cur_bundle,
                            "page": cur_page,
                            "win": cur_win,
                            "focused": win_focused,
                            "interactive": 0,
                            "left": l,
                            "top": t,
                            "right": r,
                            "bottom": b,
                        }
                        windows[wkey] = winfo
                    else:
                        if not winfo["page"] and cur_page:
                            winfo["page"] = cur_page
                        if focused:
                            winfo["focused"] = True
                        if (r - l) * (b - t) > (winfo["right"] - winfo["left"]) * (winfo["bottom"] - winfo["top"]):
                            winfo["left"], winfo["top"], winfo["right"], winfo["bottom"] = l, t, r, b
                    if clickable or scrollable or text or desc:
                        winfo["interactive"] += 1

                primary = text or desc or hint
                if primary:
                    own_labels.append(primary)

                if visible and (clickable or scrollable or text or hint or desc or node_id):
                    pushed = UiNode(
                        index=len(all_nodes),
                        text=text,
                        hint=hint,
                        desc=desc,
                        node_id=node_id,
                        node_type=node_type,
                        bundle=cur_bundle,
                        page=cur_page,
                        left=l,
                        top=t,
                        right=r,
                        bottom=b,
                        clickable=clickable,
                        scrollable=scrollable,
                        enabled=enabled,
                        focused=focused,
                        selected=selected,
                        checked=checked,
                        host_win_id=cur_win,
                    )
                    all_nodes.append(pushed)

        desc_labels: List[str] = []
        children = item.get("children")
        if isinstance(children, list):
            for ch in children:
                for lbl in visit(ch, cur_bundle, cur_page, cur_win, win_focused):
                    if lbl and lbl not in desc_labels and len(desc_labels) < 6:
                        desc_labels.append(lbl)

        if pushed and pushed.clickable and not (pushed.text or pushed.desc or pushed.hint) and desc_labels:
            joined = " | ".join(desc_labels[:3])
            pushed.desc = joined[:57] + "..." if len(joined) > 60 else joined

        return own_labels or desc_labels

    if isinstance(data, list):
        for root in data:
            visit(root, "", "", "", False)
    else:
        visit(data, "", "", "", False)

    final_w = screen_w or 1256
    final_h = screen_h or 2760
    for n in all_nodes:
        n.screen_w = final_w
        n.screen_h = final_h

    req_bundle = (bundle or "").strip()
    overlay_bounds: List[Tuple[int, int, int, int]] = []
    clean_windows = windows
    clean_nodes = all_nodes

    if filter_self_overlay and req_bundle != "com.shuwei.shellbridge":
        if capsule_visible is None or pip_window_id is None:
            hint_active, hint_win_id, _ = _read_pip_state_hint()
            cap_vis = hint_active if capsule_visible is None else bool(capsule_visible)
            pip_wid = hint_win_id if pip_window_id is None else str(pip_window_id).strip()
        else:
            cap_vis = bool(capsule_visible)
            pip_wid = str(pip_window_id).strip()

        excluded_keys = set()
        excluded_win_ids = {pip_wid} if pip_wid else set()
        clean_windows = {}
        for wkey, winfo in windows.items():
            if _is_self_overlay_win(winfo, all_nodes, windows, final_w, final_h, cap_vis, pip_wid, req_bundle):
                excluded_keys.add(wkey)
                if winfo.get("win"):
                    excluded_win_ids.add(str(winfo["win"]))
                overlay_bounds.append((winfo["left"], winfo["top"], winfo["right"], winfo["bottom"]))
            else:
                clean_windows[wkey] = winfo

        clean_nodes = []
        for n in all_nodes:
            if n.host_win_id and n.host_win_id in excluded_win_ids:
                continue
            if f"{n.host_win_id}|{n.bundle}" in excluded_keys:
                continue
            if n.bundle in ("com.shuwei.shellbridge", "com.ohos.sceneboard") and _SELF_CAPSULE_RE.search(
                f"{n.text} {n.desc}"
            ):
                continue
            clean_nodes.append(n)

    selected_nodes = clean_nodes
    active_bundle = "unknown"
    active_page = "unknown"

    if req_bundle:
        matched = [n for n in clean_nodes if n.bundle == req_bundle or req_bundle in n.bundle]
        if matched:
            selected_nodes = matched
            active_bundle = matched[0].bundle
            active_page = next((n.page for n in matched if n.page), "unknown")

    if active_bundle == "unknown":
        non_sys = [
            w for w in clean_windows.values() if w["bundle"] not in ("com.shuwei.shellbridge", "com.ohos.sceneboard")
        ]
        target_win = None
        if non_sys:
            target_win = next((w for w in non_sys if w["focused"]), None) or max(
                non_sys, key=lambda w: w["interactive"]
            )
        elif clean_windows:
            scene_sheets = [
                w for w in clean_windows.values()
                if w["bundle"] == "com.ohos.sceneboard" and not _is_status_bar_win(w)
            ]
            pool = scene_sheets or list(clean_windows.values())
            target_win = max(pool, key=lambda w: (w["focused"], w["interactive"]))
        if target_win:
            active_bundle = target_win["bundle"]
            active_page = target_win["page"] or "unknown"
            win_nodes = [
                n for n in clean_nodes
                if n.bundle == active_bundle
                and (active_bundle != "com.ohos.sceneboard" or not target_win["win"] or n.host_win_id == target_win["win"])
            ]
            if win_nodes:
                selected_nodes = win_nodes

    labeled = sum(1 for n in selected_nodes if n.text or n.hint or n.desc or n.clickable or n.scrollable)
    quality = "empty" if labeled == 0 else ("sparse" if labeled < 3 else "full")
    return ScreenState(
        app=active_bundle,
        page=active_page,
        screen_w=final_w,
        screen_h=final_h,
        tree_quality=quality,
        nodes=selected_nodes,
        overlay_bounds=overlay_bounds,
    )


def parse_ocr_summary(output_text: str, screen_w: int = 1256, screen_h: int = 2760) -> List[OcrLine]:
    lines: List[OcrLine] = []
    for raw in (output_text or "").splitlines():
        m = _OCR_LINE_RE.match(raw.strip())
        if not m:
            continue
        lines.append(
            OcrLine(
                text=m.group(1),
                cx=int(m.group(2)),
                cy=int(m.group(3)),
                left=int(m.group(4)),
                top=int(m.group(5)),
                right=int(m.group(6)),
                bottom=int(m.group(7)),
                screen_w=screen_w,
                screen_h=screen_h,
            )
        )
    return lines


def _exec_dump_layout(bundle: Optional[str], layout_cfg: Dict[str, Any]) -> Tuple[bool, str]:
    global _SUPPORTS_MERGE_FALSE
    merge_windows = bool(layout_cfg.get("merge_windows", False))
    bundle_flag = str(layout_cfg.get("bundle_flag", "auto")).lower()
    req_bundle = (bundle or "").strip()
    can_use_b = bool(req_bundle) and req_bundle != "com.ohos.sceneboard" and "sceneboard" not in req_bundle

    if merge_windows:
        if bundle_flag == "always" and can_use_b:
            cmd = (
                f"rm -f {LAYOUT_DUMP_PATH} && "
                f"((uitest dumpLayout -b {shell_quote(req_bundle)} -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 "
                f"&& test -s {LAYOUT_DUMP_PATH}) || uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1) "
                f"&& cat {LAYOUT_DUMP_PATH}"
            )
        else:
            cmd = f"rm -f {LAYOUT_DUMP_PATH} && uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat {LAYOUT_DUMP_PATH}"
        ok, out, _ = _TRANSPORT.shell(cmd, timeout_sec=10.0)
        return ok, out

    if bundle_flag == "always" and can_use_b:
        cmd = (
            f"rm -f {LAYOUT_DUMP_PATH} && "
            f"((uitest dumpLayout -m false -b {shell_quote(req_bundle)} -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 "
            f"&& test -s {LAYOUT_DUMP_PATH}) || "
            f"(uitest dumpLayout -b {shell_quote(req_bundle)} -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 "
            f"&& test -s {LAYOUT_DUMP_PATH}) || "
            f"uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1) "
            f"&& cat {LAYOUT_DUMP_PATH}"
        )
        ok, out, _ = _TRANSPORT.shell(cmd, timeout_sec=10.0)
        return ok, out

    if _SUPPORTS_MERGE_FALSE is True:
        cmd = (
            f"rm -f {LAYOUT_DUMP_PATH} && "
            f"uitest dumpLayout -m false -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat {LAYOUT_DUMP_PATH}"
        )
        ok, out, _ = _TRANSPORT.shell(cmd, timeout_sec=10.0)
        if ok and out.strip():
            return ok, out
        fallback = f"rm -f {LAYOUT_DUMP_PATH} && uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat {LAYOUT_DUMP_PATH}"
        ok, out, _ = _TRANSPORT.shell(fallback, timeout_sec=10.0)
        return ok, out

    if _SUPPORTS_MERGE_FALSE is None:
        fallback_cmd = (
            f"(uitest dumpLayout -b {shell_quote(req_bundle)} -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 "
            f"&& test -s {LAYOUT_DUMP_PATH}) || uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1"
            if (bundle_flag == "auto" and can_use_b)
            else f"uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1"
        )
        probe_cmd = (
            f"rm -f {LAYOUT_DUMP_PATH}; "
            f"if uitest dumpLayout -m false -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 && test -s {LAYOUT_DUMP_PATH}; then "
            f"echo '{_M_FALSE_MARKER}'; cat {LAYOUT_DUMP_PATH}; "
            f"else {fallback_cmd}; cat {LAYOUT_DUMP_PATH}; fi"
        )
        ok, out, _ = _TRANSPORT.shell(probe_cmd, timeout_sec=10.0)
        if not ok:
            return False, ""
        stripped = out.lstrip()
        if stripped.startswith(_M_FALSE_MARKER):
            _SUPPORTS_MERGE_FALSE = True
            return True, stripped[len(_M_FALSE_MARKER):].lstrip()
        _SUPPORTS_MERGE_FALSE = False
        return True, out

    if bundle_flag == "auto" and can_use_b:
        legacy_cmd = (
            f"rm -f {LAYOUT_DUMP_PATH} && "
            f"((uitest dumpLayout -b {shell_quote(req_bundle)} -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 "
            f"&& test -s {LAYOUT_DUMP_PATH}) || uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1) "
            f"&& cat {LAYOUT_DUMP_PATH}"
        )
    else:
        legacy_cmd = f"rm -f {LAYOUT_DUMP_PATH} && uitest dumpLayout -p {LAYOUT_DUMP_PATH} >/dev/null 2>&1 && cat {LAYOUT_DUMP_PATH}"
    ok, out, _ = _TRANSPORT.shell(legacy_cmd, timeout_sec=10.0)
    return ok, out


def observe(bundle: Optional[str] = None, need_ocr: bool = False) -> ScreenState:
    """Tree-First observation with unmerged `-m false` dump, PiP overlay strip, and lazy CoreVision OCR."""
    global _LAST_STATE
    check_user_abort()
    cfg = get_config()
    perc = cfg.get("perception", {})
    layout_cfg = cfg.get("layout", {})
    state = ScreenState(
        screen_w=_LAST_STATE.screen_w if _LAST_STATE else 1256,
        screen_h=_LAST_STATE.screen_h if _LAST_STATE else 2760,
    )

    if perc.get("tree", True):
        ok, out = _exec_dump_layout(bundle, layout_cfg)
        if ok and out.strip():
            try:
                state = parse_layout_tree(
                    out,
                    bundle=bundle,
                    filter_self_overlay=bool(layout_cfg.get("filter_self_overlay", True)),
                )
            except Exception:
                pass

    ocr_mode = str(perc.get("ocr", "auto")).lower()
    should_ocr = ocr_mode == "always" or (
        ocr_mode != "off" and (need_ocr or state.tree_quality != "full")
    )
    if should_ocr:
        res = _TRANSPORT.bridge_tool(
            "ui",
            {"action": "ocr", "skip_dump": True, "bundle_name": bundle or ""},
            timeout_sec=15.0,
        )
        if res.get("ok") and res.get("output"):
            state.ocr_lines = parse_ocr_summary(res["output"], state.screen_w, state.screen_h)

    _LAST_STATE = state
    return state


def capture_screenshot(tag: str = "fail") -> str:
    """Captures a clean JPEG screenshot directly into workspace/.tmp/ui_caps/ (zero base64)."""
    ws_tmp = os.environ.get("TMPDIR") or "/data/storage/el2/base/haps/entry/files/workspace/.tmp"
    cap_dir = os.path.join(ws_tmp, "ui_caps")
    try:
        os.makedirs(cap_dir, exist_ok=True)
    except Exception:
        pass
    stamp = f"{tag}_{int(time.time() * 1000)}"
    sandbox_path = os.path.join(cap_dir, f"{stamp}.jpeg")
    tmp_local = f"/data/local/tmp/_swai_{stamp}.jpeg"
    debug_dest = sandbox_path
    if sandbox_path.startswith("/data/storage"):
        debug_dest = f"/mnt/debug/100/debug_hap/com.shuwei.shellbridge{sandbox_path}"
    cmd = (
        f"rm -f {shell_quote(tmp_local)} {shell_quote(debug_dest)} && "
        f"((snapshot_display -f {shell_quote(tmp_local)} >/dev/null 2>&1 && [ -s {shell_quote(tmp_local)} ]) || "
        f"(uitest screenCap -p {shell_quote(tmp_local)} >/dev/null 2>&1 && [ -s {shell_quote(tmp_local)} ])) && "
        f"cp {shell_quote(tmp_local)} {shell_quote(debug_dest)} && chmod 666 {shell_quote(debug_dest)} 2>/dev/null; "
        f"rm -f {shell_quote(tmp_local)}; [ -s {shell_quote(debug_dest)} ]"
    )
    ok, _out, _err = _TRANSPORT.shell(cmd, timeout_sec=10.0)
    return sandbox_path if ok else ""


def apply_pacing(bundle: Optional[str]) -> None:
    if not bundle:
        return
    overrides = get_config().get("guard", {}).get("pacing_overrides", {})
    gap = overrides.get(bundle)
    if not isinstance(gap, (int, float)) or gap <= 0:
        return
    now = time.time()
    last = _RUN_CTX["last_action_by_bundle"].get(bundle, 0.0)
    if last > 0 and (now - last) < gap:
        time.sleep(gap - (now - last))
    _RUN_CTX["last_action_by_bundle"][bundle] = time.time()


@contextmanager
def step(name: str) -> Iterator[None]:
    """Fail-Fast checkpoint wrapper: checks user abort, streams live step to capsule, records timings."""
    check_user_abort()
    _RUN_CTX["current_step"] = name
    prev_step = _RUN_CTX["completed"][-1]["step"] if _RUN_CTX["completed"] else ""
    app_name = _LAST_STATE.app if (_LAST_STATE and _LAST_STATE.app != "unknown") else ""
    emit_capsule_event({"event": "script_step", "step": name, "prev": prev_step, "app": app_name})
    t0 = time.time()
    yield
    _RUN_CTX["completed"].append({"step": name, "ms": int((time.time() - t0) * 1000)})


def run_skill(fn: Callable[[Dict[str, Any]], Any], params: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """Executes a dynamic or saved UI script with structured OK / NEED_CONFIRM / STOPPED / FAILED JSON output."""
    _RUN_CTX["completed"] = []
    _RUN_CTX["current_step"] = ""
    t0 = time.time()
    if params is None:
        import __main__

        raw_in = getattr(__main__, "__input__", {})
        params = raw_in if isinstance(raw_in, dict) else {}

    try:
        check_user_abort()
        result = fn(params)
        payload: Dict[str, Any] = {
            "status": "OK",
            "elapsed_ms": int((time.time() - t0) * 1000),
            "completed_steps": _RUN_CTX["completed"],
            "result": result,
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return payload
    except UserStoppedError as stop_err:
        st = _LAST_STATE or ScreenState()
        payload = {
            "status": "STOPPED",
            "step": _RUN_CTX["current_step"] or "main",
            "message": str(stop_err),
            "completed_steps": _RUN_CTX["completed"],
            "app": st.app,
            "page": st.page,
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return payload
    except ConfirmRequiredError as conf:
        st = _LAST_STATE or ScreenState()
        payload = {
            "status": "NEED_CONFIRM",
            "step": _RUN_CTX["current_step"] or "commit",
            "summary": conf.summary,
            "completed_steps": _RUN_CTX["completed"],
            "app": st.app,
            "page": st.page,
            "screenshot": conf.screenshot,
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return payload
    except Exception as exc:
        shot = capture_screenshot(f"fail_{_RUN_CTX['current_step'] or 'step'}")
        st = _LAST_STATE or ScreenState()
        payload = {
            "status": "FAILED",
            "failed_step": _RUN_CTX["current_step"] or "main",
            "completed_steps": _RUN_CTX["completed"],
            "error": f"{type(exc).__name__}: {exc}",
            "app": st.app,
            "page": st.page,
            "screenshot": shot,
            "tree_preview": st.preview(24),
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return payload
