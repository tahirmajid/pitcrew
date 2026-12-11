# Pitstop

Pitstop sends Claude Code questions, tool permission prompts and alerts to the Pitstop Mac app. You can answer questions in the app or in the terminal. Claude Code uses the first answer it receives.

Install the hook with `/plugin install pitstop@pitcrew`. The hook writes to `~/.claude/pitstop/` and tries to open the Mac app in the background when a prompt arrives. Pills come only from the `alert` tool.

When a tool asks for permission, use **Deny** in Pitstop to refuse it or **Jump** to open the terminal. Approve tool calls and save allow rules in the terminal. Sessions whose configured permission mode is `auto`, `dontAsk` or `bypassPermissions` send no permission items. In auto mode the classifier approves most calls silently, and a hook can't tell a dialog waiting on you from a command that is still running.

The hook includes the branch, last assistant text and session-mesh address when it can read them. The mod API does not expose the session title, so the hook reads it from the transcript: the `/rename` title, else the auto title. Warp’s tab title is omitted.

## The Mac app

In the notch, Hide folds the popup for that item; it stays in the menu-bar list until it is answered or the session moves on. Build and install it with `app/build.sh` and then `app/install.sh`, which copies `Pitstop.app` to `~/Applications` and opens it. It registers itself as a login item on first launch.

Jump needs Accessibility (System Settings › Privacy & Security › Accessibility). Warp shows no tabs to Accessibility, so Jump writes a marker title to the session's TTY and steps through tabs with Warp's own "Switch to Next Tab" until the window title matches. Expect a short flicker. Claude Code sets its own title again on its next update.

macOS ties the Accessibility grant to the app's signature. An ad-hoc signature changes on every build, so `build.sh` re-signs with a self-signed "Pitstop Local Signing" certificate from the login keychain when there is one. Without it, you have to grant Accessibility again after each rebuild.
