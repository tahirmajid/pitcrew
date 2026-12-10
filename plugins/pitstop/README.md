# Pitstop

Pitstop sends Claude Code questions, tool permission prompts and alerts to the Pitstop Mac app. You can answer a prompt in the app or in the terminal. Claude Code uses the first answer it receives.

Install the hook with `/plugin install pitstop@pitcrew`. The hook writes to `~/.claude/pitstop/` and tries to open the Mac app in the background when a prompt arrives. Pills come from the `alert` tool, Claude Code notifications and the end of a turn.

Always Allow appears when Claude Code supplies a single local allow rule for the tool. Claude Code saves it to `.claude/settings.local.json` at the repository root. Plan approval stays in the terminal, and simultaneous identical tool requests can also stay there if Claude Code supplies too little information to match them.

The hook includes the branch, last assistant text and session-mesh address when it can read them. This version of the mod API does not expose the session title or Warp’s tab title, so both fields are omitted.
