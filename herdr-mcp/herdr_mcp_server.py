#!/usr/bin/env python3
"""Minimal MCP server that lets Hermes dispatch executing agents in herdr.

Stdlib only. Speaks MCP over stdio (newline-delimited JSON-RPC).
Every dispatch runs in a visible herdr tab so the owner can attach and
take over. Submission is verified through `herdr agent prompt --wait`,
which settles on real agent state/turn events rather than screen scraping.
Every tool call is appended to an audit log (HERDR_MCP_AUDIT_LOG).
"""

import json
import os
import re
import subprocess
import sys
import time

HERDR = os.environ.get("HERDR_BIN", "herdr")
AUDIT_LOG = os.environ.get(
    "HERDR_MCP_AUDIT_LOG",
    os.path.expanduser("~/hermes-trial/audit.log"),
)
ALLOWED_KINDS = {"freebuff", "opencode"}
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")


def audit(event, **fields):
    try:
        os.makedirs(os.path.dirname(AUDIT_LOG), exist_ok=True)
        with open(AUDIT_LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"ts": time.time(), "event": event, **fields}) + "\n")
    except OSError:
        pass


def run_herdr(args, timeout=120):
    proc = subprocess.run(
        [HERDR, *args], capture_output=True, text=True, timeout=timeout
    )
    out = proc.stdout.strip()
    parsed = None
    if out:
        try:
            parsed = json.loads(out.splitlines()[-1])
        except (ValueError, IndexError):
            parsed = None
    if proc.returncode != 0:
        raise RuntimeError(
            f"herdr {' '.join(args[:3])} failed ({proc.returncode}): "
            f"{(proc.stderr or out).strip()[:2000]}"
        )
    return parsed if parsed is not None else {"raw": out}


def prompt_agent(name, prompt, wait, timeout_ms):
    """Submit a prompt, tolerating agent_prompt_stalled while working.

    On some hosts (NixOS lifecycle freebuff) the prompt is accepted and the
    agent is already working, but no turn event is observed inside herdr's
    5s window, so `agent prompt --wait` errors with agent_prompt_stalled.
    That still proves submission, so fall back to `agent wait`.
    """
    prompt_args = ["agent", "prompt", name, prompt]
    if wait:
        prompt_args += ["--wait", "--timeout", str(timeout_ms)]
    try:
        return result_of(run_herdr(prompt_args, timeout=timeout_ms // 1000 + 60))
    except RuntimeError as exc:
        if not wait or "agent_prompt_stalled" not in str(exc):
            raise
        audit("prompt_stalled_fallback_wait", name=name)
        # Poll status instead of `agent wait`: on NixOS the wait call did
        # not settle even after the agent reached done, while a fresh wait
        # after done returned immediately.
        deadline = time.time() + timeout_ms / 1000
        while True:
            status = result_of(run_herdr(["agent", "get", name]))
            agent = status.get("agent") or status
            if agent.get("agent_status") in ("done", "idle", "blocked"):
                return {"stalled_fallback": True, "wait_result": status}
            if time.time() >= deadline:
                raise RuntimeError(f"timed out waiting for agent {name}")
            time.sleep(2)


def result_of(payload):
    if isinstance(payload, dict) and isinstance(payload.get("result"), dict):
        return payload["result"]
    return payload


def find_pane_for_tab(tab_id):
    panes = result_of(run_herdr(["pane", "list"])).get("panes", [])
    for pane in panes:
        if pane.get("tab_id") == tab_id:
            return pane["pane_id"]
    raise RuntimeError(f"no pane found for tab {tab_id}")


def tool_dispatch_task(args):
    name = args["name"]
    kind = args.get("kind", "freebuff")
    cwd = os.path.expanduser(args["cwd"])
    prompt = args["prompt"]
    wait = args.get("wait", True)
    timeout_ms = int(args.get("timeout_ms", 1800000))
    if not NAME_RE.match(name):
        raise ValueError("name must be 1-64 chars of [A-Za-z0-9_.-]")
    if kind not in ALLOWED_KINDS:
        raise ValueError(f"kind must be one of {sorted(ALLOWED_KINDS)}")
    if not os.path.isdir(cwd):
        raise ValueError(f"cwd does not exist: {cwd}")
    audit("dispatch_start", name=name, kind=kind, cwd=cwd, prompt_chars=len(prompt))

    tab = result_of(
        run_herdr(
            ["tab", "create", "--cwd", cwd, "--label", name, "--no-focus"]
        )
    )
    tab_id = (tab.get("tab") or {}).get("tab_id") or tab.get("tab_id")
    pane_id = (tab.get("root_pane") or {}).get("pane_id") or (
        find_pane_for_tab(tab_id) if tab_id else None
    )
    if not pane_id:
        raise RuntimeError(f"could not determine pane from tab create: {tab}")

    start_args = ["agent", "start", name, "--kind", kind, "--pane", pane_id,
                  "--timeout", "120000"]
    agent_args = args.get("agent_args") or []
    if agent_args:
        start_args += ["--", *[str(a) for a in agent_args]]
    started = result_of(run_herdr(start_args, timeout=180))
    audit("agent_started", name=name, pane_id=pane_id, tab_id=tab_id)

    prompt_result = prompt_agent(name, prompt, wait, timeout_ms)
    audit("prompt_done", name=name, wait=wait)
    return {
        "name": name,
        "kind": kind,
        "cwd": cwd,
        "tab_id": tab_id,
        "pane_id": pane_id,
        "started": started,
        "prompt_result": prompt_result,
        "submitted_verified": True,
    }


def tool_agent_status(args):
    if args.get("name"):
        return result_of(run_herdr(["agent", "get", args["name"]]))
    return result_of(run_herdr(["agent", "list"]))


def tool_agent_prompt(args):
    name = args["name"]
    wait = args.get("wait", True)
    timeout_ms = int(args.get("timeout_ms", 1800000))
    audit("prompt_start", name=name, prompt_chars=len(args["prompt"]))
    out = prompt_agent(name, args["prompt"], wait, timeout_ms)
    audit("prompt_done", name=name, wait=wait)
    return {"name": name, "prompt_result": out, "submitted_verified": True}


def tool_agent_collect(args):
    name = args["name"]
    lines = str(int(args.get("lines", 200)))
    try:
        read = run_herdr(
            ["agent", "read", name, "--source", "recent-unwrapped",
             "--lines", lines, "--format", "text"]
        )
    except RuntimeError as exc:
        if "agent_not_idle" not in str(exc):
            raise
        read = run_herdr(
            ["agent", "read", name, "--source", "visible",
             "--lines", lines, "--format", "text"]
        )
    status = result_of(run_herdr(["agent", "get", name]))
    out = {"name": name, "status": status, "output": result_of(read)}
    cwd = args.get("cwd")
    if cwd and os.path.isdir(os.path.expanduser(cwd)):
        cwd = os.path.expanduser(cwd)
        for label, cmd in (
            ("git_status", ["git", "-C", cwd, "status", "--porcelain"]),
            ("git_diff_stat", ["git", "-C", cwd, "diff", "--stat"]),
            ("git_log", ["git", "-C", cwd, "log", "--oneline", "-5"]),
        ):
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
            out[label] = proc.stdout.strip()[:8000]
    audit("collect", name=name)
    return out


def tool_agent_close(args):
    name = args["name"]
    status = result_of(run_herdr(["agent", "get", name]))
    agent = status.get("agent") or status
    pane_id = agent.get("pane_id")
    if not pane_id:
        panes = result_of(run_herdr(["pane", "list"])).get("panes", [])
        for pane in panes:
            if pane.get("label") == name:
                pane_id = pane["pane_id"]
                break
    if not pane_id:
        raise RuntimeError(f"could not find pane for agent {name}")
    closed = result_of(run_herdr(["pane", "close", pane_id]))
    audit("close", name=name, pane_id=pane_id)
    return {"name": name, "pane_id": pane_id, "closed": closed}


TOOLS = [
    {
        "name": "dispatch_task",
        "description": (
            "Start a freebuff or opencode executing agent in a new visible "
            "herdr tab in the given working directory, submit the prompt, "
            "verify submission, and (by default) wait for the turn to finish. "
            "Use one small task and one git worktree per dispatch."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "Agent/tab name, e.g. issue-123-fix-parser"},
                "kind": {"type": "string", "enum": ["freebuff", "opencode"], "default": "freebuff"},
                "cwd": {"type": "string", "description": "Working directory (the task worktree)"},
                "prompt": {"type": "string", "description": "Full specification in complete sentences"},
                "wait": {"type": "boolean", "default": True},
                "timeout_ms": {"type": "integer", "default": 1800000},
                "agent_args": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["name", "cwd", "prompt"],
        },
        "handler": tool_dispatch_task,
    },
    {
        "name": "agent_status",
        "description": "List herdr agents, or show one agent by name.",
        "inputSchema": {
            "type": "object",
            "properties": {"name": {"type": "string"}},
        },
        "handler": tool_agent_status,
    },
    {
        "name": "agent_prompt",
        "description": "Send a follow-up prompt to a running herdr agent and wait for its turn.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "prompt": {"type": "string"},
                "wait": {"type": "boolean", "default": True},
                "timeout_ms": {"type": "integer", "default": 1800000},
            },
            "required": ["name", "prompt"],
        },
        "handler": tool_agent_prompt,
    },
    {
        "name": "agent_collect",
        "description": (
            "Collect an agent's status, recent terminal output, and (when cwd "
            "is given) git status/diff-stat/log evidence for review."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "cwd": {"type": "string"},
                "lines": {"type": "integer", "default": 200},
            },
            "required": ["name"],
        },
        "handler": tool_agent_collect,
    },
    {
        "name": "agent_close",
        "description": "Close a finished agent's herdr pane so it does not hold a session slot.",
        "inputSchema": {
            "type": "object",
            "properties": {"name": {"type": "string"}},
            "required": ["name"],
        },
        "handler": tool_agent_close,
    },
]


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def main():
    audit("server_start", herdr=HERDR)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        params = msg.get("params") or {}
        if method == "initialize":
            send({
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "herdr-mcp", "version": "0.1.0"},
                },
            })
        elif method in ("notifications/initialized", "notifications/cancelled"):
            continue
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": msg_id, "result": {}})
        elif method == "tools/list":
            send({
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "tools": [
                        {k: t[k] for k in ("name", "description", "inputSchema")}
                        for t in TOOLS
                    ]
                },
            })
        elif method == "tools/call":
            tool = next((t for t in TOOLS if t["name"] == params.get("name")), None)
            if tool is None:
                send({"jsonrpc": "2.0", "id": msg_id,
                      "error": {"code": -32602, "message": f"unknown tool {params.get('name')}"}})
                continue
            try:
                out = tool["handler"](params.get("arguments") or {})
                send({
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps(out, indent=2)}],
                        "isError": False,
                    },
                })
            except Exception as exc:  # report as tool error, keep serving
                audit("tool_error", tool=tool["name"], error=str(exc)[:500])
                send({
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "result": {
                        "content": [{"type": "text", "text": f"error: {exc}"}],
                        "isError": True,
                    },
                })
        elif msg_id is not None:
            send({"jsonrpc": "2.0", "id": msg_id,
                  "error": {"code": -32601, "message": f"unknown method {method}"}})


if __name__ == "__main__":
    main()
