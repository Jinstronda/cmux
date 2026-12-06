# Why agy and pi tabs did not come back after a cmux restart

I traced this on 6 Dec 2026 from the snapshot cmux wrote before the 05:45 restart
(`session-history/session-com.cmuxterm.app-1796572943553-w10-p18.json`) and the hook
stores in `~/.cmuxterm/`.

## How a tab tells cmux which conversation it holds

Claude, agy and pi all report through hooks. The agent runs `cmux hooks <agent> <event>`
with a JSON payload. The CLI resolves a session id, upserts it into
`~/.cmuxterm/<agent>-hook-sessions.json` and publishes a surface resume binding
(`kind`, `checkpointId`, `command`). On restart cmux runs that binding's command in
the tab. For agy the command is `agy --conversation <checkpointId> ...`; for pi it is
`pi --session <checkpointId>`.

## agy: the binding held the wrong id

Six of the seven agy tabs in the snapshot had `checkpointId` equal to the tab's own
surface UUID, for example `GTM: LinkedIn health (agy)` stored `09DF0B4F-...`, so
restore ran `agy --conversation 09DF0B4F-...` and left a bare shell. Older snapshots
show the second form of the same bug: a tab opened with `--conversation=f2eb1302`
stored `93e7a33b`, a subagent of that conversation.

Two causes, both in `resolvedAgentHookSessionId` in `CLI/cmux.swift`:

1. When a hook payload carried no session id, the CLI used `CMUX_SURFACE_ID` as the
   session id. agy sends some prompt-submit events without one, so the surface UUID
   was stored and published as the conversation. Hermes had the same bug and was
   already exempt; agy was not.
2. agy subagents run their hooks with the parent's environment, so their events land
   on the parent's tab. The latest event wins the binding, so a subagent id replaced
   the tab's conversation. agy records each child at
   `~/.gemini/antigravity-cli/brain/<parent>/.system_generated/subagents/<child>.json`.

Because the stored id matched no restorable session, cmux also marked these bindings
stale and set `autoResume` to false.

Fix: `AntigravitySessionResolver` (in `CMUXAgentLaunch`) returns no id for a missing
id or a subagent id, and the CLI never falls back to the surface UUID for agy. The tab
keeps the id of its top-level conversation, and restore resumes it.

`agy_tabs.py open` (the HomoDeus helper in `~/.claude/skills/agy-tabs`) had its own
bug: it read the conversation once, before agy wrote the first prompt to
`history.jsonl`, so registry rows got `None`. It now polls until the tab's process
holds a top-level conversation. `revive` skipped every `None` row as "already
running", because `None` was also in the set of held conversations.

## pi: capture works

Both pi tabs in the snapshot carried their real session ids
(`01a247cf-...`, `01a24956-...`) with `pi --session <id>` and `autoResume` true, and
both session files exist under `~/.pi/coding/sessions`. `01a24956` came back running.
`01a247cf` had finished at 04:44 ("Everything is already deployed and healthy"), and
its tab was closed by hand at 16:06. No pi change is needed.
