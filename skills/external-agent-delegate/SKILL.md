<!--
  external-agent-delegate — runtime skill body.
  Registered by external-agent/index.js; the metadata (name / description / whenToUse)
  lives in code, this file is only the body.
-->

# Delegate code work to the external IDE agent

The user has an **external-agent switch** below the DSH chat composer. When it is ON,
they want code work performed **in their desktop AI IDE** (Trae CN by default) through
this plugin's tools, instead of DSH editing files itself.

The switch state is invisible to the model, so check it explicitly. Do not guess.

## Decide first (one cheap call)

Call `external_agent_status` when a coding task arrives and you have not checked in this
session:

- `enabled: true` → delegate (see the loop below), unless the user overrides.
- `enabled: false` → do the task yourself. Do not mention the plugin unless asked.
- `enabled: true` but `windows` is empty → ask the user to open the IDE. This plugin
  never launches or hunts for apps on its own.
- **Small task** (roughly one file, <100 lines / <10KB of new code) → just do it
  locally. Delegation costs a focus change and at least a submit+wait round trip.

## User overrides always win

- "你自己写 / 别用外部 Agent / don't use it" → write locally even if the switch is ON.
- "交给它 / 让 Trae 做 / use the agent" → delegate even for a small task.

## Delegation loop

1. **`external_agent_status`** — read the window list (`hwnd`, `title`, `project`,
   `minimized`). Don't pass `target` unless several windows match.
2. **`external_agent_submit({ prompt })`** — the external agent does not see this
   conversation. Include: goal, exact files/area, constraints ("do not touch unrelated
   files", "run the existing tests"), and acceptance criteria. One task per submit.
   - The first submit may self-calibrate the composer click (a few seconds). Later
     submits reuse the stored point.
   - `EA_INPUT_TARGET_MISMATCH` means the paste hit the editor and was undone with
     Ctrl+Z: stop, report, do not retry blindly.
3. **`external_agent_wait({ timeoutMs })`** — returns `reached: idle | timeout |
   capture-failed` plus the window title. On `timeout`, check
   `external_agent_status` and `external_agent_diff` before assuming failure.
4. **`external_agent_diff`** — the acceptance evidence: `status`, `diffStat`,
   `untracked`. Compare it with what was asked. If nothing changed, retry once with a
   sharper prompt; then stop and report.
5. **Report** what changed (files from the diff), where, and the evidence. Do not paste
   the IDE's chat prose as fact; the transcript is not readable from DSH.

## Boundaries

- Never edit the user's files yourself while the switch is ON, unless the user
  explicitly asks for that in this turn.
- Never modify DSH configuration, the repository's settings, or unrelated files.
- Never click approval dialogs; surface them to the user.
- Do not spam `status`; use `wait` and its evidence.
- Silent fallback is forbidden: if delegation fails, report the `EA_*` code and ask the
  user whether to continue locally.

## Failure codes

| code | meaning | action |
| --- | --- | --- |
| `EA_NOT_ARMED` | switch is OFF | tell the user to turn it on |
| `EA_TARGET_NOT_FOUND` | IDE not open / title mismatch | ask the user to open it |
| `EA_CHAT_PANEL_CLOSED` | AI panel not visible | ask the user to open the panel |
| `EA_FOCUS_FAILED` | window can't take focus | ask the user to click the window |
| `EA_PASTE_UNVERIFIED` | paste did not land in the composer | report; one retry with `dryRun:true` is allowed |
| `EA_INPUT_TARGET_MISMATCH` | paste hit the editor and was undone | stop, report |
| `EA_TIMEOUT` | wait ran out | check `status` + `diff` before reporting |