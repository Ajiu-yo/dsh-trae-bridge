// Offline smoke test for the minimal plugin.
//
// Exercises the parts that do not need a live IDE window: tool/command registration,
// the arm gate, the command handler, and the git-backed diff tool. UI automation itself
// is verified by running `external_agent_status` against the real IDE.
//
//   node scripts/smoke.mjs
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, readFileSync, existsSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { apply } from '../index.js'

const root = mkdtempSync(path.join(tmpdir(), 'ea-smoke-'))
const stateDir = path.join(root, 'state')
const repo = path.join(root, 'repo')
mkdirSync(stateDir, { recursive: true })
mkdirSync(repo, { recursive: true })
writeFileSync(path.join(repo, 'a.txt'), 'hello\n')
execFileSync('git', ['-C', repo, 'init', '-q'], { windowsHide: true })

const tools = new Map()
const commands = new Map()
const disposers = []

function scopeFor(services) {
  return {
    get: (name) => services[name],
    effect(fn) {
      const dispose = fn()
      if (typeof dispose === 'function') disposers.push(dispose)
    },
  }
}

const skillsService = {
  register(definition) {
    if (!definition || !definition.name) throw new Error('skill without name')
    return () => {}
  },
}
const commandsService = {
  register(definition) {
    if (!definition || !definition.name) throw new Error('command without name')
    commands.set(definition.name, definition)
    return () => commands.delete(definition.name)
  },
}

const ctx = {
  tools: {
    register(definition) {
      tools.set(definition.name, definition)
      return () => tools.delete(definition.name)
    },
  },
  effect(fn) {
    const dispose = fn()
    if (typeof dispose === 'function') disposers.push(dispose)
  },
  inject(names, callback) {
    if (names.includes('commands')) callback(scopeFor({ commands: commandsService }))
    if (names.includes('skills')) callback(scopeFor({ skills: skillsService }))
  },
  logger: { info() {}, warn() {} },
}

apply(ctx, { stateDir, powershell: 'ea-smoke-no-such-powershell.exe' })

const expect = (ok, label) => {
  if (!ok) throw new Error(`FAILED: ${label}`)
  console.log(`ok  ${label}`)
}

expect(tools.size === 4, `4 tools registered (${[...tools.keys()].join(', ')})`)
expect(commands.has('external-agent'), 'command external-agent registered')
expect(readFileSync(new URL('../skills/external-agent-delegate/SKILL.md', import.meta.url), 'utf8').length > 500, 'skill body exists')

const command = commands.get('external-agent')
const call = async (line) => command.handler({ rawInput: line })

let result = await call('off')
expect(result.kind === 'success' && result.text.endsWith('OFF'), 'command off')
let status = await tools.get('external_agent_status').execute({}, {})
expect(status.ok === false && status.error.code === 'EA_PS_FAILED', 'status with missing PS binary fails explicitly')

// Arm gate uses the same state file the command writes: submit must refuse before any
// PowerShell call is attempted.
const submit = tools.get('external_agent_submit')
const gated = await submit.execute({ prompt: 'hello' }, {})
expect(gated.ok === false && gated.error.code === 'EA_NOT_ARMED', 'submit refuses while switch is OFF')

result = await call('on')
expect(result.kind === 'success' && result.text.endsWith('ON'), 'command on')

const diff = tools.get('external_agent_diff')
const diffResult = await diff.execute({ repoPath: repo }, {})
expect(diffResult.ok === true && diffResult.repo === repo, 'diff resolves the repo')
expect(Array.isArray(diffResult.status) && diffResult.status.some((line) => line.startsWith('?? a.txt')), 'diff lists untracked file')
expect(diffResult.untracked === 1, 'diff counts untracked files')

const missing = await diff.execute({ repoPath: path.join(root, 'nope') }, {})
expect(missing.ok === false && missing.error.code === 'EA_REPO_NOT_FOUND', 'diff reports a missing repo')

const unknown = await call('banana')
expect(unknown.kind === 'error', 'unknown command argument is an error')

expect(existsSync(path.join(stateDir, 'state.json')), 'state.json persisted')
for (const dispose of disposers.reverse()) dispose()
rmSync(root, { recursive: true, force: true })
console.log('smoke: OK')
process.exit(0)