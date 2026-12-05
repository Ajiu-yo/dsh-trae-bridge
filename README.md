# external-agent

Drive the chat of a desktop AI IDE (Trae CN by default) from DeepSeek Harness — no IDE
API, no resident process, no browser automation.

You plan and verify; the IDE's own subscription does the codegen. The plugin types a
prompt into the IDE's chat composer, waits for the window to settle, and hands back git
evidence (`status` / `diff --stat`) as the acceptance check.

```
DSH ──submit──▶ Trae CN chat ──▶ code changes in the repo
    ◀──wait──── (window settles)
    ◀──diff──── git status + diff --stat
```

## Status

v1.0.1, usable but not battle-tested: the end-to-end loop has passed **1 of 5** planned
repeatability runs (including failure paths). Windows + Trae CN only for now; the
automation is UI-level, so an IDE redesign can break the layout. Measured costs and the
full failure catalogue are in the [postmortem](docs/2026-12-dsh-trae-postmortem.md).

## Why

- **Cost transfer**: code generation is billed to the IDE quota, not DSH tokens.
- **Small DSH context**: one self-contained prompt out, one diff back — DSH never reads
  the generated files, so a 10k-line change costs the same as a 10-line one.
- **Visible gate**: a switch below the composer arms/disarms the tools; while OFF they
  refuse to touch anything.

## Requirements

- Windows 10/11 (UI Automation + PowerShell 5.1).
- Trae CN open with the AI chat panel available (Cursor / Windsurf presets included).
- `git` on PATH for the diff tool.

## Install

The package is a local DSH bundle. From a profile that can see it:

```
plugin_manager install_bundle file:C:\path\to\external-agent
```

Or clone this repo and point at the clone:

```powershell
git clone https://github.com/Ajiu-yo/dsh-trae-bridge.git
# then: plugin_manager install_bundle file:<path>\dsh-trae-bridge
```

The bundle keeps its local package name (`@local/external-agent`) so the entry id stays
`external-agent`; this is unrelated to the repository name.

Then reload the plugin (or restart DSH) and refresh the Web page once, so the client
half (the switch) is loaded.

## Tools

| tool | does | returns |
| --- | --- | --- |
| `external_agent_status` | enumerate the IDE window(s) | `enabled`, window list, calibrated point |
| `external_agent_submit` | focus → ensure panel → click composer → paste → verify → Enter | window, input point, evidence path |
| `external_agent_wait` | poll the window until its content is stable | `reached: idle \| timeout \| capture-failed` |
| `external_agent_diff` | run git in the open project | `status`, `diffStat`, `untracked`, `clean` |

`submit` self-calibrates on the first call: it samples a few points inside the composer
rectangle and keeps the first one where the paste verifies. The point is stored as a
ratio of the window, so it survives resizes and DPI changes. Passing `dryRun: true`
pastes, verifies, then clears the composer without sending.

## Safety rails

- **Editor guard**: if the paste changed the code editor, the paste is undone with
  Ctrl+Z and the call fails with `EA_INPUT_TARGET_MISMATCH` — source files are never
  left modified by a mis-aimed click.
- **Paste verification** compares the composer region before/after; a swallowed paste
  fails with `EA_PASTE_UNVERIFIED`.
- **Panel guard**: the click only happens after the right-hand chat panel is detected;
  if it is closed, Ctrl+U is pressed once and a still-closed panel is an error.
- **Focus return**: the window that had focus before the operation gets it back after
  submit / calibration.
- **Explicit failures**: every failure is an `EA_*` code with a hint, and submit never
  falls back to typing blind.

## Configuration

The bundle ships defaults; machine-specific values go in the profile's
`cordis.patch.yml`:

```yaml
- id: external-agent
  name: '@local/external-agent'
  config:
    agent: trae            # trae | cursor | windsurf, or an inline object
    projectPaths:
      MyProject: 'D:/path/to/MyProject'
```

`agent` can also be an object to adapt another IDE:

```yaml
agent:
  id: cursor
  titlePattern: '[0-9a-f]{8} - Cursor'   # window title filter
  windowClass: Chrome_WidgetWin_1       # Win32 window class
  openChatKeys: '^l'                     # key that opens the AI panel
  layout:                                # ratios of the window rectangle
    panel:    { x0: 0.63, y0: 0.12, x1: 0.99, y1: 0.80, litRatio: 0.01 }
    composer: { x0: 0.62, y0: 0.85, x1: 0.995, y1: 0.995 }
    editor:   { x0: 0.15, y0: 0.08, x1: 0.615, y1: 0.84 }
```

## GUI switch

A small button in the composer dock: **开启对 Trae CN 的操作 / ✓ 已开启对 Trae CN 的操作**.
It calls the session command `/external-agent on|off|status` (log-only, no model turn).
The tools read the same state, so the button is the real gate, not a decoration.

## Skill

`skills/external-agent-delegate` is a runtime skill that tells the model when to
delegate: check `external_agent_status` first, keep small tasks local, one task per
submit, verify with `external_agent_diff`, never silently fall back to editing files.

## Limits

- Windows only; the automation is UI-level, so a major IDE redesign can break the
  layout. Recalibrate by deleting the stored point and submitting again.
- The IDE's chat reply is not readable from DSH (the web content is not exposed to UI
  Automation). Acceptance is the repo diff and any tests, not the chat prose.
- Approval dialogs are never clicked; they are surfaced to the user.
- The first submit of a new window spends a few seconds calibrating.

## Layout

```
index.js                    Host plugin: 4 tools + 1 command + config
client.js                   Web client: the composer switch (~100 lines)
scripts/trae-uia.ps1        Windows UI automation: detect / submit / wait
scripts/smoke.mjs           offline checks (registration, diff, arm gate)
skills/external-agent-delegate/SKILL.md   decision rule for delegation
cordis.patch.yml            bundle entry (defaults only)
docs/                       postmortem (data + failure catalogue)
CHANGELOG.md                version history
```

## License

MIT. See [LICENSE](LICENSE).