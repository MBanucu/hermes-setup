---
name: freebuff-herdr
description: Dispatch implementation work to freebuff or opencode executing agents running visibly in herdr panes, using the herdr MCP tools. Use whenever a task is a bounded coding change that an executing agent should implement while Hermes orchestrates and reviews.
---

# Dispatching executing agents through herdr

Hermes receives the owner's instructions and orchestrates. Freebuff and
opencode sessions are executing agents: they receive bounded specifications
from Hermes, implement them in visible herdr panes, and return evidence.
The owner can attach to any pane and take over, so never run implementation
work in a hidden terminal when a herdr dispatch is possible.

## Workflow

1. Split the work into small chunks. Each chunk is one issue-sized task with
   its own git worktree, and each chunk is dispatched separately. Never tell
   one agent to do everything.
2. Write the specification in full sentences with enough context that the
   executing agent does not have to guess: the goal, the relevant files and
   constraints, what must not change, how to verify, and what evidence to
   report back. State explicitly that the agent must not restart the phone
   or take other consequential device actions.
3. Dispatch with the herdr MCP `dispatch_task` tool: a short name such as
   `issue-123-fix-parser`, kind `freebuff` by default, the worktree as `cwd`,
   and the specification as `prompt`. A dispatch counts as sent only when the
   tool returns `submitted_verified: true`; if it errors, report the error
   instead of claiming the task was dispatched.
4. Choose the model per task. Visual or image-reading work needs a model that
   supports image input. If a freebuff session reports that it has not enough
   hours, or that the free or paid session is used elsewhere, switch that
   session to another free or low-cost model instead of stopping; use
   `agent_prompt` for follow-ups inside the same session.
5. When the turn finishes, collect evidence with `agent_collect`, including
   the worktree `cwd` so git status, diff stat, and log come back with the
   terminal output.
6. Review the actual diff before merging anything. Green CI and the agent's
   own summary are not a review. Send fixes back through `agent_prompt` and
   re-collect until the change is right.
7. Close finished sessions with `agent_close`. Idle or finished freebuff
   sessions hold quota slots, so do not accumulate them; start a fresh
   session for the next task instead of reusing a finished one.

## Rules

- One worktree per issue, one session per worktree.
- Keep specifications self-contained; the executing agent cannot see this
  conversation or Hermes memory.
- Report progress with evidence: pane/tab identity, test output, diff stat,
  and pull-request link when one exists.
- If herdr or the MCP tool is unavailable, say so plainly and stop rather
  than silently falling back to a hidden terminal.
