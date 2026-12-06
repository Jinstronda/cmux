# Decisions

## 2026-12-06, agy/pi restore v2

- agy hook events that resolve to a subagent id are dropped (session id ""), not mapped to the parent conversation, because a subagent SessionEnd would otherwise end or retire the parent's binding. Alternative: map child to root. Risk: subagent turns still drive the tab's status but not its identity. Evidence: 7b7e795e, Packages/macOS/CMUXAgentLaunch/Sources/CMUXAgentLaunch/AntigravitySessionResolver.swift. [uncertain, two-way]
- The subagent check scans every brain folder on each hook (37 ms measured on 791 folders), with no index. Risk: hooks slow down as the brain folder grows. Evidence: resolver harness output in this session; ponytail comment in the resolver. [assumed, two-way]
- The surface-UUID fallback is removed for agy only, like hermes; other agents keep it. Risk: another agent may store its tab id as a session the same way. Evidence: CLI/cmux.swift resolvedAgentHookSessionId. [assumed, two-way]
- No pi code change: both pi tabs had real ids and correct `pi --session` commands. Evidence: docs/agent-restore.md, the 05:45 snapshot. [certain, two-way]
- No upstream merge: none of the 42 new commits on manaflow-ai main touches agy/pi capture. Evidence: `git log ff0596a2..origin/main`. [certain, two-way]
- Revived nothing immediately because 11 agents already run against the Assistant's cap of 8; queued 3 cut-mid-work conversations behind `agy_tabs.py drain` (pid 21408). Evidence: ~/.local/state/cmux-assistant/agy-revive-queue-2026-12-06.jsonl. [assumed, two-way]
- Conversation c457fff9 (registry title "Tribe design plan") is queued as Personal because its last open work is the stoicism note and therapist pick. Evidence: its transcript USER_INPUT entries. [assumed, two-way]
- agy_tabs.py `drain` and the `open` poll live in the HomoDeus skill, not in the fork. Evidence: ~/.claude/skills/agy-tabs/scripts/agy_tabs.py --test prints ok. [certain, two-way]
- CI build not done: GitHub returns "Actions has been disabled for this repository" (HTTP 422) for push and dispatch while repo settings say enabled; no local Xcode and 10 GiB free disk. Left to João (billing). Evidence: gh workflow run output. [uncertain, one-way]
