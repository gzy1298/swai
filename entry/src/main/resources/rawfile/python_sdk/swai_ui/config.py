"""Configurable & trimmable runtime policy for swai_ui (Minimal Profile by default)."""
from __future__ import annotations

import copy
import json
import os
from typing import Any, Dict

DEFAULT_CONFIG: Dict[str, Any] = {
    "perception": {
        "tree": True,
        "ocr": "auto",        # "off" | "auto" (lazy when tree != full) | "always"
        "jev_judge": True,    # Enable ui.judge() / ui.decide() / ui.check() / ui.act() via local swai-jev proxy
        "jev_with_screen": "auto",  # "auto" (only when tree_quality != full) | "always" | "off"
        "jev_box": False,     # Enable System One `box` visual grounding fallback when endpoint supports it
    },
    "layout": {
        "merge_windows": False,       # Pass `-m false` to uitest dumpLayout (prevents PiP occlusion culling)
        "filter_self_overlay": True,  # Strip Swai host & PiP capsule windows from parsed ScreenState
        "bundle_flag": "auto",        # "off" | "auto" (fallback when -m false unsupported) | "always"
    },
    "guard": {
        "strict_ambiguity": True,
        "fail_fast": True,
        "confirm_on_commit": True,
        "jev_disambiguate": True,      # Auto-resolve AmbiguousMatchError via Jev when `intent` is provided
        "jev_semantic_fallback": False,  # Semantic self-healing before StepTimeoutError (opt-in or per-call)
        "jev_min_confidence": 0.72,    # Confidence escalation threshold for System One actions
        "jev_max_candidates": 40,      # Max pruned interactive nodes sent to System One choice
        "pacing_overrides": {},  # Optional {"bundle.name": 0.35} seconds; zero hardcoded app names
    },
    "timing": {
        "poll_sec": 0.20,
        "default_timeout_sec": 6.0,
        "post_action_settle_sec": 0.15,
    },
}

_ACTIVE_CONFIG: Dict[str, Any] = copy.deepcopy(DEFAULT_CONFIG)
_LOADED_FROM_DISK: bool = False


def _deep_merge(base: Dict[str, Any], patch: Dict[str, Any]) -> Dict[str, Any]:
    for k, v in patch.items():
        if isinstance(v, dict) and isinstance(base.get(k), dict):
            _deep_merge(base[k], v)
        else:
            base[k] = copy.deepcopy(v)
    return base


def _resolve_config_path() -> str:
    dsh_home = (os.environ.get("DSH_HOME") or "").strip()
    if dsh_home:
        return os.path.join(dsh_home, "ui-config.json")
    home = (os.environ.get("HOME") or "").strip()
    if home:
        return os.path.join(home, ".dsh", "ui-config.json")
    return "/data/storage/el2/base/haps/entry/files/workspace/.dsh/ui-config.json"


def load_config(force: bool = False) -> Dict[str, Any]:
    global _ACTIVE_CONFIG, _LOADED_FROM_DISK
    if _LOADED_FROM_DISK and not force:
        return _ACTIVE_CONFIG
    _ACTIVE_CONFIG = copy.deepcopy(DEFAULT_CONFIG)
    cfg_path = _resolve_config_path()
    try:
        if os.path.isfile(cfg_path):
            with open(cfg_path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                _deep_merge(_ACTIVE_CONFIG, data)
    except Exception:
        pass
    _LOADED_FROM_DISK = True
    return _ACTIVE_CONFIG


def get_config() -> Dict[str, Any]:
    return load_config(force=False)


def configure(overrides: Dict[str, Any] | None = None, **kwargs: Any) -> Dict[str, Any]:
    """Runtime feature toggle / trimming (e.g. ui.configure(perception={'ocr': 'off'}))."""
    cfg = load_config(force=False)
    if isinstance(overrides, dict):
        _deep_merge(cfg, overrides)
    if kwargs:
        _deep_merge(cfg, kwargs)
    return cfg


def reset_config() -> Dict[str, Any]:
    global _ACTIVE_CONFIG, _LOADED_FROM_DISK
    _ACTIVE_CONFIG = copy.deepcopy(DEFAULT_CONFIG)
    _LOADED_FROM_DISK = True
    return _ACTIVE_CONFIG
