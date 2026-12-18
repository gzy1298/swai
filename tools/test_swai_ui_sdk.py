#!/usr/bin/env python3
"""Unit and integration tests for the configurable App-agnostic swai_ui Python SDK."""
from __future__ import annotations

import http.server
import io
import json
import os
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stdout
from typing import Any, Dict, List, Tuple

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SDK_ROOT = os.path.join(REPO_ROOT, "entry/src/main/resources/rawfile/python_sdk")
sys.path.insert(0, SDK_ROOT)

import swai_ui as ui  # noqa: E402


SAMPLE_FULL_TREE = json.dumps(
    {
        "attributes": {
            "bundleName": "com.example.newapp",
            "pagePath": "pages/SearchResultPage",
            "hostWindowId": "42",
            "bounds": "[0,0][1256,2760]",
            "type": "root",
            "visible": "true",
        },
        "children": [
            {
                "attributes": {
                    "type": "TextInput",
                    "id": "search_input",
                    "text": "周杰伦",
                    "bounds": "[120,140][1060,240]",
                    "clickable": "true",
                    "enabled": "true",
                }
            },
            {
                "attributes": {
                    "type": "Row",
                    "id": "result_row_0",
                    "bounds": "[40,360][1216,520]",
                    "clickable": "true",
                    "enabled": "true",
                },
                "children": [
                    {
                        "attributes": {
                            "type": "Text",
                            "text": "周杰伦",
                            "bounds": "[80,390][360,460]",
                            "clickable": "false",
                        }
                    }
                ],
            },
            {
                "attributes": {
                    "type": "Button",
                    "id": "confirm_top",
                    "text": "确认",
                    "bounds": "[900,140][1200,240]",
                    "clickable": "true",
                    "enabled": "true",
                }
            },
            {
                "attributes": {
                    "type": "Button",
                    "id": "confirm_bottom",
                    "text": "确认",
                    "bounds": "[400,2400][860,2540]",
                    "clickable": "true",
                    "enabled": "true",
                }
            },
            {
                "attributes": {
                    "type": "RichEditor",
                    "id": "chat_editor",
                    "hint": "发消息",
                    "bounds": "[160,2560][1020,2680]",
                    "clickable": "true",
                    "enabled": "true",
                }
            },
        ],
    }
)

SAMPLE_SPARSE_TREE = json.dumps(
    {
        "attributes": {
            "bundleName": "com.example.canvasapp",
            "pagePath": "pages/CanvasAd",
            "bounds": "[0,0][1256,2760]",
            "type": "Canvas",
            "visible": "true",
        },
        "children": [],
    }
)


class MockTransport(ui.Transport):
    def __init__(self, tree_json: str = SAMPLE_FULL_TREE, ocr_output: str = "") -> None:
        self.tree_json = tree_json
        self.ocr_output = ocr_output
        self.shell_cmds: List[str] = []
        self.bridge_calls: List[Tuple[str, Dict[str, Any]]] = []
        self.jev_calls: List[Dict[str, Any]] = []
        self.capsule_events: List[Dict[str, Any]] = []
        self.jev_response: Dict[str, Any] = {"ok": False, "reason": "jev_disabled"}

    def shell(self, cmd: str, timeout_sec: float = 12.0) -> Tuple[bool, str, str]:
        self.shell_cmds.append(cmd)
        if "uitest dumpLayout" in cmd:
            return True, self.tree_json, ""
        if "snapshot_display" in cmd:
            return True, "", ""
        return True, "", ""

    def bridge_tool(self, tool: str, args: Dict[str, Any], timeout_sec: float = 25.0) -> Dict[str, Any]:
        self.bridge_calls.append((tool, args))
        if tool == "ui" and args.get("action") == "ocr":
            return {"ok": True, "output": self.ocr_output}
        return {"ok": True, "output": "ok"}

    def jev_decide(self, payload: Dict[str, Any], timeout_sec: float = 12.0) -> Dict[str, Any]:
        self.jev_calls.append(payload)
        return self.jev_response

    def emit_capsule_event(self, payload: Dict[str, Any]) -> None:
        self.capsule_events.append(payload)


class SwaiUiSdkTest(unittest.TestCase):
    def setUp(self) -> None:
        ui.reset_config()
        ui.configure(timing={"poll_sec": 0.02, "default_timeout_sec": 0.15, "post_action_settle_sec": 0.0})

    def test_tree_first_skips_ocr_on_full_tree_and_skips_input_boxes(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr)

        st = ui.observe("com.example.newapp")
        self.assertEqual(st.app, "com.example.newapp")
        self.assertEqual(st.page, "pages/SearchResultPage")
        self.assertEqual(st.tree_quality, "full")
        # Tree is full => lazy OCR MUST NOT be called!
        self.assertEqual(len(tr.bridge_calls), 0)

        # Clicking "周杰伦" must pick the aggregated result row, NOT the TextInput search box!
        hit = ui.wait_click(text="周杰伦", bundle="com.example.newapp")
        self.assertEqual(hit.node.node_id, "result_row_0")
        self.assertTrue(any("uinput -T -c 628 440" in c for c in tr.shell_cmds))

    def test_strict_ambiguity_guard_and_region_disambiguation(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr)

        # Two distinct "确认" buttons exist -> strict mode MUST refuse to guess!
        with self.assertRaises(ui.AmbiguousMatchError):
            ui.wait_click(text="确认")

        # Disambiguating by region="bottom" clicks the exact bottom button cleanly
        hit = ui.wait_click(text="确认", region="bottom")
        self.assertEqual(hit.node.node_id, "confirm_bottom")

    def test_lazy_ocr_on_sparse_tree_and_config_trimming(self) -> None:
        ocr_text = '[OCR] 1256x2760 | 1 lines (120ms):\n@ocr0 "领取成功" center=(920,180) bounds=[840,150][1000,210]'
        tr = MockTransport(tree_json=SAMPLE_SPARSE_TREE, ocr_output=ocr_text)
        ui.set_transport(tr)

        # Default Minimal Profile (ocr="auto"): sparse tree triggers NPU OCR automatically
        hit = ui.wait_click(ocr="领取成功")
        self.assertEqual(hit.source, "ocr")
        self.assertEqual((hit.x, hit.y), (920, 180))
        self.assertGreaterEqual(len(tr.bridge_calls), 1)

        # Trimming OCR via config ("off") disables bridge OCR calls completely
        tr2 = MockTransport(tree_json=SAMPLE_SPARSE_TREE, ocr_output=ocr_text)
        ui.set_transport(tr2)
        ui.configure(perception={"ocr": "off"})
        with self.assertRaises(ui.StepTimeoutError):
            ui.wait_for(ocr="领取成功", timeout=0.05)
        self.assertEqual(len(tr2.bridge_calls), 0)

    def test_rich_editor_chinese_input(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr)
        ui.type_text("你好世界", id="chat_editor", clear=True, enter=True)
        joined = "\n".join(tr.shell_cmds)
        self.assertIn("uitest uiInput inputText 590 2620 '你好世界'", joined)
        self.assertIn("keyEvent 2054", joined)

    def test_fail_fast_checkpoint_stops_immediately_and_emits_diagnostic(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr)
        ran_step3 = False

        def workflow(params: Dict[str, Any]) -> Dict[str, Any]:
            nonlocal ran_step3
            with ui.step("click_result"):
                ui.wait_click(id="result_row_0")
            with ui.step("missing_button"):
                ui.wait_click(text="不存在的按钮", timeout=0.06)
            with ui.step("never_reached"):
                ran_step3 = True
            return {"ok": True}

        buf = io.StringIO()
        with redirect_stdout(buf):
            out = ui.run_skill(workflow, params={})

        self.assertFalse(ran_step3, "Fail-Fast must prevent subsequent steps from executing")
        self.assertEqual(out["status"], "FAILED")
        self.assertEqual(out["failed_step"], "missing_button")
        self.assertEqual(len(out["completed_steps"]), 1)
        self.assertEqual(out["completed_steps"][0]["step"], "click_result")
        self.assertEqual(out["app"], "com.example.newapp")
        self.assertIn("result_row_0", out["tree_preview"])

    def test_confirm_required_guardrail(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr)

        def send_flow(params: Dict[str, Any]) -> None:
            with ui.step("confirm_send"):
                ui.confirm_required("即将向张三发送消息，请确认", capture=False)

        buf = io.StringIO()
        with redirect_stdout(buf):
            out = ui.run_skill(send_flow, params={})
        self.assertEqual(out["status"], "NEED_CONFIRM")
        self.assertEqual(out["step"], "confirm_send")

    def test_system_one_fast_judge_decide_and_check_over_real_loopback_http(self) -> None:
        received: List[Tuple[str, Dict[str, Any]]] = []
        secret_token = "test-ephemeral-token-123"

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: Any) -> None:
                pass

            def do_POST(self) -> None:
                tok = self.headers.get("X-Swai-Token", "")
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                received.append((tok, body))
                if tok != secret_token:
                    resp = json.dumps({"ok": False, "reason": "forbidden"}).encode("utf-8")
                    self.send_response(403)
                elif "decision" in (body.get("questions") or {}):
                    resp = json.dumps(
                        {"ok": True, "answers": {"decision": {"choice": {"popup": 0.91, "target": 0.09}}}}
                    ).encode("utf-8")
                    self.send_response(200)
                else:
                    resp = json.dumps({"ok": True, "answers": {"verdict": {"noul": 0.88}}}).encode("utf-8")
                    self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        t = threading.Thread(target=server.serve_forever, daemon=True)
        t.start()

        old_url = os.environ.get("SWAI_JEV_LOCAL_URL")
        old_tok = os.environ.get("SWAI_JEV_LOCAL_TOKEN")
        try:
            os.environ["SWAI_JEV_LOCAL_URL"] = f"http://127.0.0.1:{port}/decide"
            os.environ["SWAI_JEV_LOCAL_TOKEN"] = secret_token

            class RealJevMockShellTransport(MockTransport):
                def jev_decide(self, payload: Dict[str, Any], timeout_sec: float = 12.0) -> Dict[str, Any]:
                    return ui.Transport.jev_decide(self, payload, timeout_sec)

            ui.set_transport(RealJevMockShellTransport())
            ui.observe()

            dec = ui.decide(
                "判断当前页面状态",
                choices={"popup": "有弹窗遮挡", "target": "已到达目标页"},
                with_screen=False,
            )
            self.assertTrue(dec.ok)
            self.assertEqual(dec.choice, "popup")
            self.assertAlmostEqual(dec.confidence, 0.91, places=2)

            chk = ui.check("是否已经看到搜索结果？", with_screen=False)
            self.assertTrue(chk.ok)
            self.assertEqual(chk.choice, "true")
            self.assertAlmostEqual(chk.probability, 0.88, places=2)

            # Guard: System One allows up to 255 choices and rejects >255
            with self.assertRaises(ValueError):
                ui.decide("too many", choices={f"c{i}": str(i) for i in range(256)}, with_screen=False)

            # Config toggle: disabling jev_judge cleanly degrades without network call
            before_count = len(received)
            ui.configure(perception={"jev_judge": False})
            disabled_res = ui.check("test", with_screen=False)
            self.assertFalse(disabled_res.ok)
            self.assertEqual(disabled_res.reason, "jev_judge_disabled_by_config")
            self.assertEqual(len(received), before_count)
        finally:
            server.shutdown()
            server.server_close()
            if old_url is None:
                os.environ.pop("SWAI_JEV_LOCAL_URL", None)
            else:
                os.environ["SWAI_JEV_LOCAL_URL"] = old_url
            if old_tok is None:
                os.environ.pop("SWAI_JEV_LOCAL_TOKEN", None)
            else:
                os.environ["SWAI_JEV_LOCAL_TOKEN"] = old_tok

    def test_pip_overlay_hard_stripped_by_window_id_and_preserves_system_dialogs(self) -> None:
        multi_window_tree = json.dumps(
            [
                {
                    "attributes": {
                        "bundleName": "com.shuwei.shellbridge",
                        "hostWindowId": "9001",
                        "bounds": "[880,180][1230,420]",
                        "type": "Stack",
                        "visible": "true",
                    },
                    "children": [
                        {
                            "attributes": {
                                "type": "Text",
                                "text": "执行中",
                                "bounds": "[900,200][1000,250]",
                                "clickable": "false",
                            }
                        },
                        {
                            "attributes": {
                                "type": "Text",
                                "text": "后台保活运行中 · 点击返回 Swai",
                                "bounds": "[900,340][1210,390]",
                                "clickable": "true",
                            }
                        },
                    ],
                },
                {
                    "attributes": {
                        "bundleName": "com.ohos.sceneboard",
                        "hostWindowId": "9002",
                        "bounds": "[880,180][1230,420]",
                        "type": "PiPContainer",
                        "visible": "true",
                    },
                    "children": [
                        {
                            "attributes": {
                                "type": "Button",
                                "id": "pip_close_btn",
                                "description": "关闭画中画",
                                "bounds": "[1180,190][1220,230]",
                                "clickable": "true",
                            }
                        }
                    ],
                },
                {
                    "attributes": {
                        "bundleName": "com.ohos.sceneboard",
                        "hostWindowId": "9003",
                        "bounds": "[80,1500][1176,2400]",
                        "type": "Dialog",
                        "focused": "true",
                        "visible": "true",
                    },
                    "children": [
                        {
                            "attributes": {
                                "type": "Text",
                                "text": "选择打开方式",
                                "bounds": "[420,1560][820,1630]",
                                "clickable": "false",
                            }
                        },
                        {
                            "attributes": {
                                "type": "Button",
                                "text": "微信",
                                "bounds": "[160,1700][1080,1840]",
                                "clickable": "true",
                            }
                        },
                    ],
                },
            ]
        )

        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as tf:
            json.dump({"active": True, "windowId": "9002", "excludeBounds": [[880, 180, 1230, 420]]}, tf)
            state_path = tf.name

        old_hint = os.environ.get("SWAI_PIP_STATE_FILE")
        try:
            os.environ["SWAI_PIP_STATE_FILE"] = state_path
            tr = MockTransport(tree_json=multi_window_tree)
            ui.set_transport(tr)
            state = ui.observe()

            # Must choose the real system dialog (window 9003), never Swai (9001) or PiP chrome (9002)
            self.assertEqual(state.app, "com.ohos.sceneboard")
            texts = [n.text or n.desc for n in state.nodes]
            self.assertIn("选择打开方式", texts)
            self.assertIn("微信", texts)
            self.assertNotIn("执行中", texts)
            self.assertNotIn("关闭画中画", texts)
            self.assertTrue(len(state.overlay_bounds) >= 2)
        finally:
            if old_hint is None:
                os.environ.pop("SWAI_PIP_STATE_FILE", None)
            else:
                os.environ["SWAI_PIP_STATE_FILE"] = old_hint
            try:
                os.unlink(state_path)
            except OSError:
                pass
    def test_dump_layout_merge_false_probe_caching_and_fallback(self) -> None:
        # 1) When device supports `-m false` (returns marker), subsequent dumps use `-m false` directly
        class MergeFalseSupportedTransport(MockTransport):
            def shell(self, cmd: str, timeout_sec: float = 12.0) -> Tuple[bool, str, str]:
                self.shell_cmds.append(cmd)
                if "__SWAI_M_FALSE_OK__" in cmd:
                    return True, "__SWAI_M_FALSE_OK__\n" + self.tree_json, ""
                if "uitest dumpLayout -m false" in cmd:
                    return True, self.tree_json, ""
                return False, "", "unexpected fallback"

        tr_ok = MergeFalseSupportedTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr_ok)
        s1 = ui.observe()
        s2 = ui.observe()
        self.assertEqual(s1.app, "com.example.newapp")
        self.assertEqual(s2.app, "com.example.newapp")
        self.assertIn("__SWAI_M_FALSE_OK__", tr_ok.shell_cmds[0])
        self.assertIn("uitest dumpLayout -m false -p", tr_ok.shell_cmds[1])
        self.assertNotIn("__SWAI_M_FALSE_OK__", tr_ok.shell_cmds[1])

        # 2) When older ROM lacks `-m false` (no marker returned), caches False and falls back cleanly
        tr_legacy = MockTransport(tree_json=SAMPLE_FULL_TREE)
        ui.set_transport(tr_legacy)
        s3 = ui.observe(bundle="com.example.newapp")
        s4 = ui.observe(bundle="com.example.newapp")
        self.assertEqual(s3.app, "com.example.newapp")
        self.assertEqual(s4.app, "com.example.newapp")
        self.assertIn("__SWAI_M_FALSE_OK__", tr_legacy.shell_cmds[0])
        self.assertNotIn("-m false", tr_legacy.shell_cmds[1])
        self.assertIn("-b 'com.example.newapp'", tr_legacy.shell_cmds[1])

    def test_live_capsule_step_telemetry_and_emergency_user_stop(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        tr.jev_response = {"ok": True, "answers": {"verdict": {"noul": 0.9}}}
        ui.set_transport(tr)

        def flow(params: Dict[str, Any]) -> Dict[str, Any]:
            with ui.step("打开搜索结果"):
                ui.observe()
            with ui.step("校验页面并确认"):
                ui.check("结果是否已加载？", with_screen=False)
                ui.confirm_required("即将支付，请确认", capture=False)
            return {"ok": True}

        buf = io.StringIO()
        with redirect_stdout(buf):
            out = ui.run_skill(flow, params={})

        self.assertEqual(out["status"], "NEED_CONFIRM")
        events = [e.get("event") for e in tr.capsule_events]
        self.assertEqual(events, ["script_step", "script_step", "fast_judge", "confirm_required"])
        # Second step carries the previous step as micro-trail and detected app bundle
        self.assertEqual(tr.capsule_events[1]["step"], "校验页面并确认")
        self.assertEqual(tr.capsule_events[1]["prev"], "打开搜索结果")
        self.assertEqual(tr.capsule_events[1]["app"], "com.example.newapp")

        # Emergency stop from PiP control button halts script immediately with STOPPED status
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as tf:
            json.dump({"active": True, "windowId": "9002", "excludeBounds": [], "abortRequested": True}, tf)
            state_path = tf.name

        old_hint = os.environ.get("SWAI_PIP_STATE_FILE")
        ran_after_stop = False
        try:
            os.environ["SWAI_PIP_STATE_FILE"] = state_path

            def stopped_flow(params: Dict[str, Any]) -> None:
                nonlocal ran_after_stop
                with ui.step("不应执行"):
                    ran_after_stop = True

            buf2 = io.StringIO()
            with redirect_stdout(buf2):
                out2 = ui.run_skill(stopped_flow, params={})
            self.assertFalse(ran_after_stop)
            self.assertEqual(out2["status"], "STOPPED")
        finally:
            if old_hint is None:
                os.environ.pop("SWAI_PIP_STATE_FILE", None)
            else:
                os.environ["SWAI_PIP_STATE_FILE"] = old_hint
            try:
                os.unlink(state_path)
            except OSError:
                pass

    def test_parallel_judge_and_auto_screen_tree_first(self) -> None:
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        tr.jev_response = {
            "ok": True,
            "answers": {
                "has_popup": {"noul": 0.12},
                "relevance": {"score": 8.5, "confidence": 0.92},
                "next_btn": {"choice": {"confirm_bottom": 0.94, "confirm_top": 0.06}},
            },
        }
        ui.set_transport(tr)
        ui.observe()

        res = ui.judge(
            {
                "has_popup": {"type": "noul", "instructions": "有弹窗吗？"},
                "relevance": {"type": "score", "instructions": "页面匹配度 1-10"},
                "next_btn": {"type": "choice", "instructions": "选按钮", "criteria": {"confirm_bottom": "底部确认", "confirm_top": "顶部确认"}},
            },
            with_screen="auto",
        )
        self.assertEqual(len(tr.jev_calls), 1)
        # Tree-First: tree_quality == "full" => zero screenshot capture!
        self.assertIsNone(tr.jev_calls[0].get("image_path"))
        self.assertFalse(any("snapshot_display" in c for c in tr.shell_cmds))
        self.assertEqual(res["has_popup"].choice, "false")
        self.assertAlmostEqual(res["relevance"].score, 8.5, places=1)
        self.assertEqual(res["next_btn"].choice, "confirm_bottom")
        self.assertAlmostEqual(res["next_btn"].confidence, 0.94, places=2)

        # Sparse tree under with_screen="auto" automatically triggers screenshot capture
        tr_sparse = MockTransport(tree_json=SAMPLE_SPARSE_TREE)
        tr_sparse.jev_response = {"ok": True, "answers": {"verdict": {"noul": 0.85}}}
        ui.set_transport(tr_sparse)
        ui.configure(perception={"ocr": "off"})
        ui.observe()
        chk = ui.check("页面是否已加载？", with_screen="auto")
        self.assertTrue(chk.ok)
        self.assertTrue(any("snapshot_display" in c for c in tr_sparse.shell_cmds))

    def test_jev_disambiguation_semantic_self_healing_and_box_grounding(self) -> None:
        # 1) Ambiguous "确认" resolved automatically by Jev when `intent` is provided
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        tr.jev_response = {"ok": True, "answers": {"pick": {"choice": {"c1": 0.93, "c0": 0.07}}}}
        ui.set_transport(tr)
        hit = ui.wait_click(text="确认", intent="点击页面底部的确认按钮")
        self.assertEqual(hit.source, "jev_disambiguate")
        self.assertEqual(hit.node.node_id, "confirm_bottom")
        self.assertAlmostEqual(hit.confidence, 0.93, places=2)

        # Low confidence disambiguation must still raise AmbiguousMatchError
        tr.jev_response = {"ok": True, "answers": {"pick": {"choice": {"c1": 0.55, "c0": 0.45}}}}
        with self.assertRaises(ui.AmbiguousMatchError):
            ui.wait_click(text="确认", intent="点击底部确认")

        # 2) Semantic self-healing before StepTimeoutError when exact text changed
        tr2 = MockTransport(tree_json=SAMPLE_FULL_TREE)

        def dynamic_jev(payload: Dict[str, Any], timeout_sec: float = 12.0) -> Dict[str, Any]:
            tr2.jev_calls.append(payload)
            crit = payload["questions"]["semantic_pick"]["criteria"]
            target_key = next(k for k, v in crit.items() if "confirm_bottom" in v)
            return {"ok": True, "answers": {"semantic_pick": {"choice": {target_key: 0.91}}}}

        tr2.jev_decide = dynamic_jev  # type: ignore[method-assign]
        ui.set_transport(tr2)
        healed = ui.wait_click(text="提交订单", semantic_fallback=True, timeout=0.05)
        self.assertEqual(healed.source, "jev_semantic")
        self.assertEqual(healed.node.node_id, "confirm_bottom")

        # 3) Visual Box primitive grounding fallback on empty Canvas tree
        tr3 = MockTransport(tree_json=SAMPLE_SPARSE_TREE)
        tr3.jev_response = {
            "ok": True,
            "answers": {
                "target_box": {
                    "box": {"top": 0.10, "bottom": 0.20, "left": 0.80, "right": 0.90},
                    "confidence": 0.95,
                }
            },
        }
        ui.set_transport(tr3)
        ui.configure(perception={"ocr": "off"})
        boxed = ui.wait_click(intent="右上角红色关闭图标", use_box=True, timeout=0.05)
        self.assertEqual(boxed.source, "jev_box")
        self.assertEqual(boxed.x, round(0.85 * 1256))
        self.assertEqual(boxed.y, round(0.15 * 2760))
        self.assertTrue(any(f"uinput -T -c {boxed.x} {boxed.y}" in c for c in tr3.shell_cmds))

    def test_smart_dismiss_if_present_with_jev(self) -> None:
        popup_tree = json.dumps(
            {
                "attributes": {
                    "bundleName": "com.example.shop",
                    "pagePath": "pages/Home",
                    "bounds": "[0,0][1256,2760]",
                    "type": "root",
                    "visible": "true",
                },
                "children": [
                    {
                        "attributes": {
                            "type": "Button",
                            "id": "promo_reject",
                            "text": "残忍拒绝",
                            "bounds": "[420,1900][840,2020]",
                            "clickable": "true",
                            "enabled": "true",
                        }
                    }
                ],
            }
        )
        tr = MockTransport(tree_json=popup_tree)
        tr.jev_response = {
            "ok": True,
            "answers": {
                "has_popup": {"noul": 0.96},
                "close_target": {"choice": {"n0": 0.94, "__NONE__": 0.06}},
            },
        }
        ui.set_transport(tr)

        # Without use_jev: non-standard text "残忍拒绝" is not dismissed
        self.assertFalse(ui.dismiss_if_present(use_jev=False))
        self.assertEqual(len(tr.jev_calls), 0)

        # With use_jev=True: single parallel request detects popup and taps "残忍拒绝"
        self.assertTrue(ui.dismiss_if_present(use_jev=True))
        self.assertEqual(len(tr.jev_calls), 1)
        self.assertTrue(any("uinput -T -c 630 1960" in c for c in tr.shell_cmds))

    def test_ui_act_micro_loop_done_escalation_and_risk_guard(self) -> None:
        page_b_tree = json.dumps(
            {
                "attributes": {
                    "bundleName": "com.example.newapp",
                    "pagePath": "pages/DetailPage",
                    "bounds": "[0,0][1256,2760]",
                    "type": "root",
                    "visible": "true",
                },
                "children": [
                    {
                        "attributes": {
                            "type": "Text",
                            "text": "已开启深色模式",
                            "bounds": "[100,400][600,500]",
                            "clickable": "false",
                            "enabled": "true",
                        }
                    }
                ],
            }
        )

        # 1) Multi-step success: tap -> page transitions -> __DONE__
        tr = MockTransport(tree_json=SAMPLE_FULL_TREE)
        call_idx = 0

        def seq_jev(payload: Dict[str, Any], timeout_sec: float = 12.0) -> Dict[str, Any]:
            nonlocal call_idx
            tr.jev_calls.append(payload)
            call_idx += 1
            if call_idx == 1:
                crit = payload["questions"]["next_action"]["criteria"]
                key = next(k for k, v in crit.items() if "result_row_0" in v)
                tr.tree_json = page_b_tree
                return {
                    "ok": True,
                    "answers": {
                        "next_action": {"choice": {key: 0.92}},
                        "is_irreversible": {"noul": 0.05},
                    },
                }
            return {
                "ok": True,
                "answers": {
                    "next_action": {"choice": {"__DONE__": 0.97}},
                    "is_irreversible": {"noul": 0.02},
                },
            }

        tr.jev_decide = seq_jev  # type: ignore[method-assign]
        ui.set_transport(tr)
        res = ui.act("打开搜索结果并确认已进入详情页", max_steps=5)
        self.assertTrue(res.ok)
        self.assertEqual(res.status, "DONE")
        self.assertEqual([s.action for s in res.steps], ["tap", "done"])
        self.assertEqual(tr.jev_calls[0].get("image_path"), None)
        # Reuses post-action ScreenState across iterations (2 dumps total, not 3)
        dump_cmds = [c for c in tr.shell_cmds if "uitest dumpLayout" in c]
        self.assertEqual(len(dump_cmds), 2)

        # 2) Low confidence automatically escalates back to System 2
        tr_low = MockTransport(tree_json=SAMPLE_FULL_TREE)
        tr_low.jev_response = {
            "ok": True,
            "answers": {
                "next_action": {"choice": {"n0": 0.45, "__BLOCKED__": 0.35}},
                "is_irreversible": {"noul": 0.1},
            },
        }
        ui.set_transport(tr_low)
        low_res = ui.act("找一个模糊目标", max_steps=3, min_conf=0.75)
        self.assertFalse(low_res.ok)
        self.assertEqual(low_res.status, "LOW_CONFIDENCE")
        self.assertEqual(len(low_res.steps), 0)

        # 3) Irreversible risk guard triggers ConfirmRequiredError before tapping
        tr_risk = MockTransport(tree_json=SAMPLE_FULL_TREE)
        tr_risk.jev_response = {
            "ok": True,
            "answers": {
                "next_action": {"choice": {"n0": 0.95}},
                "is_irreversible": {"noul": 0.91},
            },
        }
        ui.set_transport(tr_risk)
        with self.assertRaises(ui.ConfirmRequiredError):
            ui.act("立即支付订单", max_steps=3)

        # 4) Two consecutive no-change taps trigger STUCK escalation
        tr_stuck = MockTransport(tree_json=SAMPLE_FULL_TREE)
        tr_stuck.jev_response = {
            "ok": True,
            "answers": {
                "next_action": {"choice": {"n0": 0.90}},
                "is_irreversible": {"noul": 0.05},
            },
        }
        ui.set_transport(tr_stuck)
        stuck_res = ui.act("点一个无效按钮", max_steps=5)
        self.assertFalse(stuck_res.ok)
        self.assertEqual(stuck_res.status, "STUCK")
        self.assertEqual(len(stuck_res.steps), 2)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SwaiUiSdkTest)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
