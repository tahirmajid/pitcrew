# Pitstop spool protocol

The session hook (one per Claude Code session) and the Pitstop Mac app talk only through files under `~/.claude/pitstop/`. Every write is atomic: write `<name>.tmp`, then rename.

```
~/.claude/pitstop/
  items/<id>.json     written by the hook, read by the app
  answers/<id>.json   written by the app, read and deleted by the hook
```

## Item lifecycle

1. The hook writes `items/<id>.json` when a question, a permission prompt or a pill appears.
2. The app shows it. For a question or permission it writes `answers/<id>.json` when the user answers.
3. The hook reads the answer, deletes it, resolves the call, then deletes `items/<id>.json`.
4. If the terminal answers first, the hook deletes `items/<id>.json` (and any stale `answers/<id>.json`). The app drops any item whose file is gone.
5. On session end the hook deletes every item with its `sessionId`. The app also deletes items whose `pid` is no longer running.
6. Pills have no answer. The app shows them, then deletes the item file itself.

## Item

Common fields:

| Field | Type | Notes |
|---|---|---|
| `v` | `1` | protocol version |
| `id` | string | `tool_use_id` for questions and permissions; a random id for pills |
| `kind` | `"question"` \| `"permission"` \| `"pill"` | |
| `sessionId` | string | |
| `pid` | number | the `claude` process that owns the session |
| `createdAt` | string | ISO 8601 |
| `cwd` | string | |
| `project` | string | last path part of the repo or worktree root |
| `branch` | string? | current git branch |
| `title` | string? | session title: the `/rename` title, else the auto title |
| `mesh` | string? | session-mesh address (e.g. `lending-v3-implementer`) when joined |
| `context` | string? | last assistant text before the prompt, at most 300 chars |
| `tabTitle` | string? | text the app matches against Warp tab titles to focus the tab |

`kind: "question"` adds `questions`: the AskUserQuestion tool input's `questions` array, unchanged (`question`, `header`, `options[{label, description, preview?}]`, `multiSelect`).

`kind: "permission"` adds:

| Field | Type | Notes |
|---|---|---|
| `tool` | string | e.g. `Bash` |
| `summary` | string | one line: the command, file path or URL |
| `rule` | string? | the rule "Always allow" would write, e.g. `Bash(git push:*)` |
| `canAllow` | boolean | false when Allow from the app is unsupported; the app then offers Deny and Jump only |

`kind: "pill"` adds `style` (`"done"` \| `"info"` \| `"success"` \| `"error"`) and `message`.

## Answer

Question:

```json
{ "v": 1, "id": "toolu_…", "answers": { "<question text>": "<label, labels joined by \", \", or free text>" } }
```

Permission:

```json
{ "v": 1, "id": "toolu_…", "decision": "allow_once" | "allow_always" | "deny" }
```

`allow_always` writes `rule` into `<repo root>/.claude/settings.local.json` under `permissions.allow`. The hook does that write, not the app.
