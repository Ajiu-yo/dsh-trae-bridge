import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const execFileAsync = promisify(execFile)

export const name = '@local/external-agent'
export const inject = ['tools']

const SCRIPT_PATH = fileURLToPath(new URL('./scripts/trae-uia.ps1', import.meta.url))
const SKILL_DIR = fileURLToPath(new URL('./skills/external-agent-delegate', import.meta.url))
const SKILL_PATH = fileURLToPath(new URL('./skills/external-agent-delegate/SKILL.md', import.meta.url))
const TOOL_RENDER_LIMIT = 16000

// Visual layout of a docked AI chat panel, as ratios of the window rectangle. These are
// the only numbers a different IDE is likely to need: everything else (click, paste
// verification, editor guard, idle detection) works on pixels.
const DEFAULT_LAYOUT = {
  panel: { x0: 0.63, y0: 0.12, x1: 0.99, y1: 0.8, litRatio: 0.01, lum: 60 },
  composer: { x0: 0.62, y0: 0.85, x1: 0.995, y1: 0.995 },
  editor: { x0: 0.15, y0: 0.08, x1: 0.615, y1: 0.84 },
}

// Built-in presets. `agent` may be a preset key or an inline object; an inline object
// only has to override what differs (e.g. another IDE's window title and shortcut).
const PRESETS = {
  trae: { id: 'trae', label: 'Trae CN', titlePattern: 'TRAE CN', windowClass: 'Chrome_WidgetWin_1', openChatKeys: '^u' },
  cursor: { id: 'cursor', label: 'Cursor', titlePattern: 'Cursor', windowClass: 'Chrome_WidgetWin_1', openChatKeys: '^l' },
  windsurf: { id: 'windsurf', label: 'Windsurf', titlePattern: 'Windsurf', windowClass: 'Chrome_WidgetWin_1', openChatKeys: '^l' },
}

const DEFAULTS = {
  agent: 'trae',
  enabled: true,
  projectPaths: {},
  powershell: 'powershell.exe',
  stateDir: null,
  // One submit can include self-calibration (a few paste probes), so allow more time
  // than a plain paste.
  submitTimeoutMs: 120000,
  // `wait` runs the whole polling loop inside PowerShell: one process for the entire
  // task instead of one per poll.
  waitTimeoutMs: 200000,
  waitStableMs: 8000,
  pollIntervalMs: 1500,
  pasteSettleMs: 700,
  focusSettleMs: 400,
}

const ERROR_CODES = {
  'target-not-found': ['EA_TARGET_NOT_FOUND', "The target window is not open (or its title does not match). Open the AI IDE and retry."],
  'chat-panel-closed': ['EA_CHAT_PANEL_CLOSED', 'The AI chat panel is not visible. Open it in the IDE, then retry.'],
  'focus-failed': ['EA_FOCUS_FAILED', 'The window could not be brought to the foreground. Close any system dialog and retry.'],
  'window-minimized': ['EA_WINDOW_MINIMIZED', 'The window was minimized while submitting. Keep it restored.'],
  'input-target-mismatch': ['EA_INPUT_TARGET_MISMATCH', 'The paste changed the code editor; it was undone with Ctrl+Z. The click point missed the composer — the panel layout likely changed.'],
  'paste-unverified': ['EA_PASTE_UNVERIFIED', 'The paste could not be verified in the chat composer.'],
  'capture-failed': ['EA_CAPTURE_FAILED', 'The window could not be captured.'],
  'empty-text': ['EA_EMPTY_TEXT', 'The prompt is empty.'],
  'window-has-no-drawable-rect': ['EA_WINDOW_GONE', 'The window has no drawable rectangle (closed or minimized).'],
}

function fail(code, message, hint) {
  const error = new Error(message || code)
  error.code = code
  if (hint) error.hint = hint
  return error
}

function clamp(value, min, max) {
  return Math.min(Math.max(value, min), max)
}

const AGENT_ALIASES = { 'trae-cn': 'trae', trae: 'trae', cursor: 'cursor', windsurf: 'windsurf' }

function normalizeAgent(raw) {
  if (typeof raw === 'string') {
    const key = AGENT_ALIASES[raw.toLowerCase()] || raw.toLowerCase()
    return PRESETS[key] ? { ...PRESETS[key] } : { ...PRESETS.trae, titlePattern: raw }
  }
  const base = PRESETS[raw && raw.id] ? PRESETS[raw.id] : PRESETS.trae
  if (raw && typeof raw === 'object') return { ...base, ...raw }
  return { ...base }
}

function normalizeLayout(raw) {
  const out = {}
  for (const key of Object.keys(DEFAULT_LAYOUT)) {
    out[key] = { ...DEFAULT_LAYOUT[key], ...((raw && raw[key]) || {}) }
  }
  return out
}

function resolveConfig(config) {
  const cfg = { ...DEFAULTS, ...(config && typeof config === 'object' ? config : {}) }
  cfg.agent = normalizeAgent(config && config.agent)
  cfg.layout = normalizeLayout(config && config.layout)
  cfg.projectPaths = { ...(config && config.projectPaths) || {} }
  if (!cfg.stateDir) {
    const home = process.env.DSH_PROFILE_DIR || process.env.USERPROFILE || tmpdir()
    cfg.stateDir = path.join(home, '.dsh', 'external-agent')
  }
  return cfg
}

function briefWindow(t) {
  if (!t || typeof t !== 'object') return null
  return {
    hwnd: t.hwnd,
    id: t.id,
    title: t.title,
    project: t.project || null,
    minimized: Boolean(t.iconic),
    foreground: Boolean(t.foreground),
  }
}

class Bridge {
  constructor(cfg) {
    this.cfg = cfg
    mkdirSync(this.cfg.stateDir, { recursive: true })
  }

  get stateFile() { return path.join(this.cfg.stateDir, 'state.json') }
  get inputPointFile() { return path.join(this.cfg.stateDir, 'input-point.json') }
  get capturesDir() { return path.join(this.cfg.stateDir, 'captures') }

  readEnabled() {
    try {
      if (existsSync(this.stateFile)) {
        const raw = JSON.parse(readFileSync(this.stateFile, 'utf8'))
        if (typeof raw.enabled === 'boolean') return raw.enabled
      }
    } catch { /* corrupt state falls back to config */ }
    return this.cfg.enabled !== false
  }

  writeEnabled(enabled) {
    writeFileSync(this.stateFile, JSON.stringify({ enabled: Boolean(enabled) }, null, 2))
  }

  readInputPoint() {
    try {
      if (!existsSync(this.inputPointFile)) return null
      const raw = JSON.parse(readFileSync(this.inputPointFile, 'utf8'))
      if (typeof raw.xRatio === 'number' && typeof raw.yRatio === 'number' && raw.xRatio > 0 && raw.xRatio < 1 && raw.yRatio > 0 && raw.yRatio < 1) {
        return { xRatio: raw.xRatio, yRatio: raw.yRatio }
      }
    } catch { /* ignore and recalibrate */ }
    return null
  }

  saveInputPoint(point) {
    if (!point) return
    writeFileSync(this.inputPointFile, JSON.stringify({
      xRatio: Number(point.xRatio),
      yRatio: Number(point.yRatio),
      titlePattern: this.cfg.agent.titlePattern,
      savedAt: new Date().toISOString(),
    }, null, 2))
  }

  async runPs(action, payload, timeoutMs) {
    const argsFile = path.join(tmpdir(), `external-agent-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}.json`)
    const body = { outDir: this.capturesDir, ...payload }
    writeFileSync(argsFile, JSON.stringify(body))
    try {
      const { stdout, stderr } = await execFileAsync(
        this.cfg.powershell,
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', SCRIPT_PATH, '-Action', action, '-ArgsFile', argsFile],
        { timeout: timeoutMs, windowsHide: true, maxBuffer: 8 * 1024 * 1024, encoding: 'utf8' },
      )
      const line = String(stdout || '').split(/\r?\n/).reverse().find((l) => l.startsWith('@@EA@@'))
      if (!line) {
        const detail = String(stderr || '').trim().slice(-400)
        throw fail('EA_PS_UNPARSABLE', `PowerShell returned no result for "${action}".${detail ? ` ${detail}` : ''}`)
      }
      let data
      try {
        data = JSON.parse(line.slice('@@EA@@'.length))
      } catch (error) {
        throw fail('EA_PS_UNPARSABLE', `Could not parse the PowerShell result: ${error.message}`)
      }
      if (data && data.ok === false) {
        const mapped = ERROR_CODES[data.error] || null
        const hint = data.hint || mapped?.[1]
        throw fail(mapped ? mapped[0] : (String(data.error || '').startsWith('EA_') ? data.error : 'EA_PS_FAILED'), data.error || 'PowerShell action failed', hint)
      }
      return data
    } catch (error) {
      if (error.code === 'ETIMEDOUT') {
        throw fail('EA_TIMEOUT', `PowerShell action "${action}" timed out after ${Math.round(timeoutMs / 1000)}s.`)
      }
      if (error.code && String(error.code).startsWith('EA_')) throw error
      if (error.killed) throw fail('EA_TIMEOUT', `PowerShell action "${action}" was terminated.`)
      throw fail('EA_PS_FAILED', `PowerShell failed: ${String(error.stderr || error.message).trim().slice(-400)}`)
    } finally {
      await rm(argsFile, { force: true })
    }
  }

  async status() {
    const data = await this.runPs('detect', {
      titleMatch: this.cfg.agent.titlePattern,
      windowClass: this.cfg.agent.windowClass,
    }, 30000)
    return {
      enabled: this.readEnabled(),
      agent: { label: this.cfg.agent.label, titlePattern: this.cfg.agent.titlePattern },
      inputPoint: this.readInputPoint(),
      windows: (data.targets || []).map(briefWindow),
    }
  }

  async submit({ prompt, dryRun, clearComposer, target }) {
    if (!this.readEnabled()) {
      throw fail('EA_NOT_ARMED', 'The external-agent switch is OFF.', 'Turn it on in the DSH composer, or run /external-agent on.')
    }
    const text = String(prompt || '').trim()
    if (!text) throw fail('EA_EMPTY_TEXT', 'The prompt is empty.')
    const point = this.readInputPoint()
    const data = await this.runPs('submit', {
      text,
      dryRun: Boolean(dryRun),
      clearComposer: Boolean(clearComposer),
      target: target || '',
      titleMatch: this.cfg.agent.titlePattern,
      windowClass: this.cfg.agent.windowClass,
      openChatKeys: this.cfg.agent.openChatKeys,
      layout: this.cfg.layout,
      inputPointX: point ? point.xRatio : null,
      inputPointY: point ? point.yRatio : null,
      pasteSettleMs: this.cfg.pasteSettleMs,
      focusSettleMs: this.cfg.focusSettleMs,
    }, this.cfg.submitTimeoutMs)
    const inputPoint = data.inputPoint || null
    if (inputPoint) this.saveInputPoint(inputPoint)
    return {
      ok: true,
      dryRun: Boolean(dryRun),
      window: briefWindow(data.target),
      inputPoint,
      adapted: Boolean(data.adapted),
      evidence: data.evidence?.path ? data.evidence.path : null,
    }
  }

  async wait({ timeoutMs, target }) {
    const total = clamp(Number(timeoutMs) || this.cfg.waitTimeoutMs, 5000, 600000)
    const data = await this.runPs('wait', {
      target: target || '',
      titleMatch: this.cfg.agent.titlePattern,
      windowClass: this.cfg.agent.windowClass,
      timeoutMs: total,
      stableMs: this.cfg.waitStableMs,
      pollIntervalMs: this.cfg.pollIntervalMs,
    }, total + 30000)
    return {
      ok: true,
      reached: data.reached,
      elapsedMs: data.elapsedMs,
      stableMs: data.stableMs,
      changes: data.changes,
      window: briefWindow(data.target),
    }
  }

  projectPathFor(project) {
    if (!project) return null
    const entries = Object.entries(this.cfg.projectPaths || {})
    const hit = entries.find(([key]) => key.toLowerCase() === String(project).toLowerCase())
    return hit ? hit[1] : null
  }

  async diff({ repoPath, project }) {
    let repo = repoPath ? path.resolve(repoPath) : this.projectPathFor(project)
    if (!repo && !project) {
      const status = await this.status()
      const window = status.windows.find((w) => w.project)
      if (window) repo = this.projectPathFor(window.project)
      if (!repo && window) {
        throw fail('EA_REPO_UNKNOWN', `The open project "${window.project}" has no path configured.`, 'Add it to the plugin config: projectPaths: { "<project>": "<absolute path>" }.')
      }
    }
    if (!repo) throw fail('EA_REPO_UNKNOWN', 'No repository is known for this window.', 'Pass repoPath, or configure projectPaths in the plugin config.')
    if (!existsSync(repo)) throw fail('EA_REPO_NOT_FOUND', `Repository path does not exist: ${repo}`)
    try {
      const { stdout } = await execFileAsync('git', ['-C', repo, 'rev-parse', '--is-inside-work-tree'], { timeout: 15000, windowsHide: true })
      if (!String(stdout).trim().startsWith('true')) throw new Error('not a work tree')
    } catch {
      throw fail('EA_GIT_FAILED', `Not a git repository (or git is unavailable): ${repo}`)
    }
    const { stdout: statusOut } = await execFileAsync('git', ['-C', repo, 'status', '--short'], { timeout: 20000, windowsHide: true })
    const { stdout: statOut } = await execFileAsync('git', ['-C', repo, 'diff', '--stat'], { timeout: 20000, windowsHide: true })
    const statusLines = String(statusOut).trim().split(/\r?\n/).filter(Boolean).slice(0, 120)
    const statLines = String(statOut).trim().split(/\r?\n/).filter(Boolean).slice(0, 60)
    return {
      ok: true,
      repo,
      clean: statusLines.length === 0,
      untracked: statusLines.filter((line) => line.startsWith('??')).length,
      status: statusLines,
      diffStat: statLines,
    }
  }
}

function render(value) {
  let text
  try {
    text = JSON.stringify(value, null, 2)
  } catch {
    text = String(value)
  }
  if (text.length > TOOL_RENDER_LIMIT) text = `${text.slice(0, TOOL_RENDER_LIMIT)}\n...truncated`
  return [{ type: 'text', text }]
}

function defineTool(bridge, spec) {
  return {
    name: spec.name,
    description: spec.description,
    parameters: spec.parameters,
    timeoutMs: spec.timeoutMs ?? 120000,
    isConcurrencySafe: spec.isConcurrencySafe ?? (() => true),
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, value) => render(value),
    },
    async execute(args, exec) {
      try {
        return await spec.run(bridge, args && typeof args === 'object' ? args : {}, exec)
      } catch (error) {
        return {
          ok: false,
          error: {
            code: error?.code || 'EA_FAILED',
            message: error?.message || String(error),
            ...(error?.hint ? { hint: error.hint } : {}),
          },
        }
      }
    },
  }
}

export function apply(ctx, config) {
  const bridge = new Bridge(resolveConfig(config))

  const runCommand = async ({ rawInput }) => {
    const input = String(rawInput || '').trim().toLowerCase()
    if (!input || input === 'status') {
      const enabled = bridge.readEnabled()
      const point = bridge.readInputPoint()
      return {
        kind: 'success',
        text: `external-agent: ${enabled ? 'ON' : 'OFF'} · ${bridge.cfg.agent.label} · ${point ? `input point ${point.xRatio.toFixed(3)},${point.yRatio.toFixed(3)}` : 'auto-calibrates on first submit'}`,
      }
    }
    if (input === 'on' || input === 'off') {
      bridge.writeEnabled(input === 'on')
      return { kind: 'success', text: `external-agent: ${input === 'on' ? 'ON' : 'OFF'}` }
    }
    return { kind: 'error', text: `unknown argument: ${rawInput}. Usage: /external-agent on|off|status` }
  }

  const tools = [
    defineTool(bridge, {
      name: 'external_agent_status',
      description: 'Show whether the external-agent switch is ON, which desktop window it will drive, and whether the composer click point was calibrated. Cheap: one window enumeration.',
      parameters: { type: 'object', properties: {}, additionalProperties: false },
      timeoutMs: 45000,
      run: async (b) => ({ ok: true, ...(await b.status()) }),
    }),
    defineTool(bridge, {
      name: 'external_agent_submit',
      description: 'Send a prompt to the external AI IDE (Trae CN by default) through its chat composer: focus the window, ensure the chat panel, click the composer, paste, verify the paste landed in the composer (never the editor), then press Enter. Omit no arguments needed beyond the prompt. Set dryRun to calibrate without sending; the first call may spend a few seconds self-calibrating the click point.',
      parameters: {
        type: 'object',
        properties: {
          prompt: { type: 'string', description: 'Self-contained task for the external agent. It does not see this conversation.' },
          dryRun: { type: 'boolean', description: 'Paste and verify, then clear the composer without sending.' },
          clearComposer: { type: 'boolean', description: 'Replace whatever the composer already contains (default: append when the composer is empty anyway).' },
          target: { type: 'string', description: 'Window id ("hwnd:123"), title fragment, or project name. Omit when only one matching window is open.' },
        },
        required: ['prompt'],
        additionalProperties: false,
      },
      timeoutMs: 150000,
      isConcurrencySafe: () => false,
      run: async (b, args) => await b.submit({
        prompt: args.prompt,
        dryRun: args.dryRun,
        clearComposer: args.clearComposer,
        target: args.target,
      }),
    }),
    defineTool(bridge, {
      name: 'external_agent_wait',
      description: 'Wait until the external IDE stops changing (the screenshot signature is stable for a few seconds), then return title/elapsed. The polling runs inside one PowerShell process, so a long task costs one call, not a poll loop.',
      parameters: {
        type: 'object',
        properties: {
          timeoutMs: { type: 'number', description: 'Give up after this many milliseconds (default 200000, max 600000).' },
          target: { type: 'string', description: 'Window id, title fragment or project name when several IDE windows are open.' },
        },
        additionalProperties: false,
      },
      timeoutMs: 620000,
      isConcurrencySafe: () => false,
      run: async (b, args) => await b.wait({ timeoutMs: args.timeoutMs, target: args.target }),
    }),
    defineTool(bridge, {
      name: 'external_agent_diff',
      description: 'Return git status --short, diff --stat and the untracked count for the project the IDE window has open. This is the acceptance evidence for a delegated task; prefer it over screenshots.',
      parameters: {
        type: 'object',
        properties: {
          repoPath: { type: 'string', description: 'Absolute path to the repository (overrides projectPaths).' },
          project: { type: 'string', description: 'Project name from the window title; resolved through the projectPaths config.' },
        },
        additionalProperties: false,
      },
      timeoutMs: 60000,
      run: async (b, args) => await b.diff({ repoPath: args.repoPath, project: args.project }),
    }),
  ]

  for (const tool of tools) {
    ctx.effect(() => ctx.tools.register(tool))
  }

  // The decision layer: tools alone are not enough, because the switch state is
  // invisible to the model. This runtime skill tells the model when delegation is
  // wanted and how to do it with the four tools.
  ctx.inject(['skills'], (scope) => {
    const skills = scope.get('skills')
    if (!skills || typeof skills.register !== 'function') return
    let content = ''
    try {
      content = readFileSync(SKILL_PATH, 'utf8')
        .replace(/^---[\s\S]*?---\s*/u, '')
        .replace(/^<!--[\s\S]*?-->\s*/u, '')
        .trim()
    } catch (error) {
      ctx.logger?.warn?.(`external-agent: could not read delegate skill: ${(error && error.message) || error}`)
      return
    }
    scope.effect(() =>
      skills.register({
        name: 'external-agent-delegate',
        description:
          'Delegate code work to the external desktop AI IDE (Trae CN, or a configured IDE) when the ' +
          'external-agent switch is ON. Use whenever the user asks to write, modify, refactor, or debug ' +
          'code and wants it done in their IDE instead of by DSH.',
        whenToUse:
          'The user asks for a non-trivial code change and external_agent_status reports enabled:true; or ' +
          'the user explicitly says to use / operate the external agent.',
        content,
        source: 'runtime',
        invocation: { modelInvocable: true, userInvocable: true },
        resourceBase: { kind: 'directory', path: SKILL_DIR },
      }),
    )
  })

  // The GUI button needs a Client->Host channel; session commands are the one stable
  // bridge (log-only, no model turn, no token cost).
  ctx.inject(['commands'], (scope) => {
    scope.effect(() => scope.get('commands').register({
      name: 'external-agent',
      description: 'Turn the external desktop-agent switch on/off, or show its state.',
      input: { hint: 'on | off | status' },
      recordInput: false,
      handler: runCommand,
    }))
  })

  ctx.logger?.info?.(`external-agent: ${tools.length} tools registered (state: ${bridge.cfg.stateDir})`)
}