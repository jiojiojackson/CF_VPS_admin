# -*- coding: utf-8 -*-
from __future__ import annotations

DOCUMENTATION = r"""
    name: vps_stream
    type: stdout
    short_description: Real-time line-delimited JSON event stream for CF VPS Admin macOS GUI
    version_added: "1.0"
    description:
        - Emits flushed JSON events prefixed with @@VPS_EVENT@@ for real-time GUI rendering.
"""

import collections.abc
import datetime
import json
import sys
from ansible.plugins.callback import CallbackBase


EVENT_PREFIX = "@@VPS_EVENT@@"


def _now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def _sanitize(value):
    if value is None:
        return None
    if isinstance(value, bool):
        return bool(value)
    if isinstance(value, int):
        return int(value)
    if isinstance(value, float):
        return float(value)
    if isinstance(value, str):
        return str(value)
    if isinstance(value, collections.abc.Mapping):
        return {str(k): _sanitize(v) for k, v in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_sanitize(v) for v in value]
    return str(value)


def _to_str_list(value) -> list[str]:
    if value is None:
        return []
    if isinstance(value, str):
        return value.splitlines()
    if isinstance(value, (list, tuple, set)):
        lines: list[str] = []
        for item in value:
            if item is None:
                continue
            if isinstance(item, (list, tuple, set)):
                lines.extend(_to_str_list(item))
            else:
                lines.append(str(item))
        return lines
    return [str(value)]


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "stdout"
    CALLBACK_NAME = "vps_stream"

    def __init__(self, display=None):
        super().__init__(display=display)

    def _emit(self, payload: dict) -> None:
        payload["timestamp"] = _now_iso()
        line = EVENT_PREFIX + json.dumps(_sanitize(payload), ensure_ascii=False, separators=(",", ":"))
        sys.stdout.write(line + "\n")
        sys.stdout.flush()

    def v2_playbook_on_play_start(self, play):
        self._emit({
            "event": "play_start",
            "play": str(play.get_name()),
        })

    def v2_playbook_on_no_hosts_matched(self):
        self._emit({
            "event": "no_hosts",
        })

    def v2_playbook_on_task_start(self, task, is_conditional):
        self._emit({
            "event": "task_start",
            "task": str(task.get_name()),
        })

    def v2_runner_on_start(self, host, task):
        self._emit({
            "event": "runner_start",
            "host": str(host.get_name()),
            "task": str(task.get_name()),
        })

    def _extract_result_fields(self, result) -> dict:
        raw = result._result or {}
        data = {
            "host": str(result._host.get_name()),
            "task": str(result._task.get_name()),
            "changed": bool(raw.get("changed", False)),
            "msg": str(raw.get("msg", "")) if raw.get("msg") is not None else "",
            "stdout": str(raw.get("stdout", "")) if raw.get("stdout") is not None else "",
            "stderr": str(raw.get("stderr", "")) if raw.get("stderr") is not None else "",
            "stdout_lines": _to_str_list(raw.get("stdout_lines")),
            "stderr_lines": _to_str_list(raw.get("stderr_lines")),
        }
        if "elapsed" in raw and isinstance(raw.get("elapsed"), (int, float)):
            data["elapsed"] = int(raw["elapsed"])
        facts = raw.get("ansible_facts")
        if isinstance(facts, collections.abc.Mapping):
            dist = facts.get("ansible_distribution", "")
            dist_ver = facts.get("ansible_distribution_version", "")
            kernel = facts.get("ansible_kernel", "")
            os_summary = " ".join(part for part in [str(dist), str(dist_ver)] if part).strip()
            if os_summary or kernel:
                data["os_info"] = os_summary
                data["kernel"] = str(kernel)
        return data

    def v2_runner_on_ok(self, result):
        payload = self._extract_result_fields(result)
        payload["event"] = "runner_ok"
        self._emit(payload)

    def v2_runner_on_failed(self, result, ignore_errors=False):
        payload = self._extract_result_fields(result)
        payload["event"] = "runner_failed"
        payload["ignore_errors"] = bool(ignore_errors)
        self._emit(payload)

    def v2_runner_on_unreachable(self, result):
        raw = result._result or {}
        self._emit({
            "event": "runner_unreachable",
            "host": str(result._host.get_name()),
            "task": str(result._task.get_name()),
            "msg": str(raw.get("msg", "SSH 连接不可达")),
        })

    def v2_runner_on_skipped(self, result):
        self._emit({
            "event": "runner_skipped",
            "host": str(result._host.get_name()),
            "task": str(result._task.get_name()),
        })

    def v2_playbook_on_stats(self, stats):
        hosts = sorted(stats.processed.keys())
        summary = {str(h): _sanitize(stats.summarize(h)) for h in hosts}
        self._emit({
            "event": "stats",
            "stats": summary,
        })
