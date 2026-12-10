# Pitstop

Pitstop sends Claude Code questions, tool permission prompts and alerts to the Pitstop Mac app. You can answer a prompt in the app or in the terminal. Claude Code uses the first answer it receives.

Install the hook with `/plugin install pitstop@pitcrew`. The hook writes to `~/.claude/pitstop/` and tries to open the Mac app in the background when a prompt arrives. Pills come from the `alert` tool, Claude Code notifications and the end of a turn.

Always Allow appears when Claude Code supplies a single local allow rule for the tool. Claude Code saves it to `.claude/settings.local.json` at the repository root. Plan approval stays in the terminal, and simultaneous identical tool requests can also stay there if Claude Code supplies too little information to match them.

The hook includes the branch, last assistant text and session-mesh address when it can read them. This version of the mod API does not expose the session title or Warp’s tab title, so both fields are omitted.

## The Mac app

Build and install it with `app/build.sh` and then `app/install.sh`, which copies `Pitstop.app` to `~/Applications` and opens it. It registers itself as a login item on first launch.

Jump needs Accessibility (System Settings › Privacy & Security › Accessibility). Warp shows no tabs to Accessibility, so Jump writes a marker title to the session's TTY and steps through tabs with Warp's own "Switch to Next Tab" until the window title matches. Expect a short flicker. Claude Code sets its own title again on its next update.

macOS ties the Accessibility grant to the app's signature. An ad-hoc signature changes on every build, so `build.sh` re-signs with a self-signed "Pitstop Local Signing" certificate from the login keychain when there is one. Without it, you have to grant Accessibility again after each rebuild.
