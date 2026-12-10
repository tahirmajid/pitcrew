import type { ClassicHookInputs, On } from 'claude-code'
import { expect, mock, test } from 'claude-code/testing'

const HOME = '/pitstop-test-home'
const CWD = '/pitstop-project'
const SESSION = 'test-session'
const ROOT = `${HOME}/.claude/pitstop`
const QUESTIONS = [{
  question: 'Which one?', header: 'Choice', multiSelect: false,
  options: [{ label: 'A', description: 'First' }, { label: 'B', description: 'Second' }],
}]

function fixture(on: On, reply?: (item: Record<string, unknown>) => Record<string, unknown> | undefined) {
  const files = new Map<string, string>()
  const published: Record<string, unknown>[] = []
  let launched = 0
  mock.env(on, { HOME })
  mock.clock(on, { now: Date.UTC(2026, 11, 10) })
  on('session.cwd', () => ({ value: CWD }))
  on('session.id', () => ({ value: SESSION }))
  on('session.surfaces', () => ({ value: ['terminal'] }))
  on('session.messages', () => ({ value: [{ role: 'assistant', text: 'Pick an option.', toolUses: [] }] }))
  on('ui.log', () => ({ value: undefined }))
  on('tool.register', (_, e) => {
    expect(e.name).toBe('alert')
    expect(e.inputSchema?.required).toEqual(['message'])
    return { value: { tool: 'mcp__pitstop__alert' } }
  })
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.end', (_, e) => ({ sessionId: e.sessionId }))
  on('classic.Stop', () => ({}))
  on('classic.Notification', () => ({}))
  on('fs.exists', (_, e) => ({ value: files.has(e.path) || [...files.keys()].some(path => path.startsWith(`${e.path}/`)) }))
  on('fs.read', (_, e) => ({ value: files.get(e.path) ?? '' }))
  on('fs.list', (_, e) => ({ value: [...files.keys()].filter(path => path.startsWith(`${e.path}/`)).map(path => ({
    name: path.slice(e.path.length + 1), kind: 'file', mtimeMs: 0, size: 0, isLink: false,
  })) }))
  on('process.run', (_, e) => {
    const [command, , script, , root, id] = e.argv
    const ok = (stdout = '') => ({ value: { stdout, stderr: '', exitCode: 0, isStdoutTruncated: false, isStderrTruncated: false } })
    if (command === 'git') return ok(e.argv.includes('rev-parse') ? CWD : 'my-branch')
    if (command === 'rm') {
      for (const path of e.argv.slice(2)) files.delete(path)
      return ok()
    }
    if (script?.startsWith('printf')) return ok('123')
    if (script?.startsWith('pgrep')) {
      launched++
      return ok()
    }
    if (script?.startsWith('umask') && root === ROOT && id) {
      const body = e.init?.stdin ?? ''
      const item = JSON.parse(body)
      published.push(item)
      files.set(`${ROOT}/items/${id}.json`, body)
      const answer = reply?.(item)
      if (answer) files.set(`${ROOT}/answers/${id}.json`, JSON.stringify({ v: 1, id, ...answer }))
      return ok()
    }
    throw new Error('Unexpected process call')
  })
  return { files, published, launched: () => launched }
}

test('an app answer returns the native question shape and aborts the pending dialog', async ($, on) => {
  const fx = fixture(on, () => ({ answers: { 'Which one?': 'A' } }))
  fx.files.set(`${HOME}/.claude/mesh/sessions/123.json`, JSON.stringify({
    id: SESSION, project: 'demo', role: 'implementer', n: 2,
  }))
  let terminalOpened = false
  let terminalAborted = false
  on('tool.call', { tool: 'AskUserQuestion' }, async (_, __, next) => {
    terminalOpened = true
    return new Promise(resolve => next.signal.addEventListener('abort', () => {
      terminalAborted = true
      resolve({ deny: 'Dialog cancelled' })
    }, { once: true }))
  })
  const result = await $.tool.call({ tool: 'AskUserQuestion', questions: QUESTIONS })
  expect(result.result).toEqual({ questions: QUESTIONS, answers: { 'Which one?': 'A' } })
  expect(terminalOpened).toBe(true)
  expect(terminalAborted).toBe(true)
  expect(fx.published).toEqual([expect.objectContaining({
    v: 1, kind: 'question', questions: QUESTIONS, cwd: CWD, pid: 123, project: 'pitstop-project',
    sessionId: SESSION, branch: 'my-branch', context: 'Pick an option.', mesh: 'demo-implementer-2',
  })])
  expect([...fx.files.keys()]).toEqual([`${HOME}/.claude/mesh/sessions/123.json`])
  expect(fx.launched()).toBe(1)
})

test('a terminal answer wins and clears a stale app answer', async ($, on) => {
  const fx = fixture(on)
  const terminal = { result: { questions: QUESTIONS, answers: { 'Which one?': 'B' } } }
  on('tool.call', { tool: 'AskUserQuestion' }, (_, e) => {
    const id = e.tool_use_id
    fx.files.set(`${ROOT}/answers/${id}.json`, JSON.stringify({ v: 1, id, answers: { 'Which one?': 'A' } }))
    return terminal
  })
  expect(await $.tool.call({ tool: 'AskUserQuestion', questions: QUESTIONS })).toEqual(terminal)
  expect(fx.files.size).toBe(0)
})

const COMMAND = 'npm run fixture'
const SUGGESTIONS = [{
  type: 'addRules', destination: 'localSettings', behavior: 'allow',
  rules: [{ toolName: 'Bash', ruleContent: 'npm run *' }],
}] satisfies NonNullable<ClassicHookInputs['PermissionRequest']['permission_suggestions']>

for (const decision of ['deny', 'allow_once', 'allow_always'] as const) {
  test(`a permission answer of ${decision} settles the original call`, async ($, on) => {
    const fx = fixture(on, () => ({ decision }))
    let runs = 0
    on('tool.check', { tool: 'Bash' }, () => ({ decision: 'ask' }))
    on('tool.call', { tool: 'Bash' }, async () => {
      // The kit checks permissions for this dispatch but simulates the tool and its host.
      runs++
      return { result: { stdout: 'ran', stderr: '', interrupted: false } }
    })
    on('classic.PermissionRequest', async (_, e) => {
      if (decision !== 'allow_always' || e.permission_suggestions) return {}
      // The kit has no settings writer. Supply the host's suggestion and inspect the native update.
      const answer = await $.classic.PermissionRequest({ ...e, permission_suggestions: SUGGESTIONS })
      expect(answer?.decision).toEqual({ behavior: 'allow', updatedPermissions: SUGGESTIONS })
      return answer
    })
    const result = await $.tool.call({ tool: 'Bash', command: COMMAND })
    if (decision === 'deny') {
      expect(result.deny ?? result.text).toContain('Denied in Pitstop.')
      expect(runs).toBe(0)
    } else {
      expect(result.result).toEqual({ stdout: 'ran', stderr: '', interrupted: false })
      expect(runs).toBe(1)
    }
    expect(fx.published).toEqual([expect.objectContaining({
      kind: 'permission', canAllow: true, tool: 'Bash', summary: COMMAND,
    })])
    expect(fx.files.size).toBe(0)
  })
}

test('a call allowed by the engine publishes nothing', async ($, on) => {
  const fx = fixture(on)
  on('tool.check', { tool: 'Bash' }, () => ({ decision: 'allow' }))
  on('tool.call', { tool: 'Bash' }, () => ({ result: { stdout: 'ran', stderr: '', interrupted: false } }))
  await $.tool.call({ tool: 'Bash', command: COMMAND })
  expect(fx.published).toEqual([])
})

test('session end removes only items and answers belonging to that session', async ($, on) => {
  const fx = fixture(on)
  for (const [id, sessionId] of [['own', SESSION], ['other', 'other-session']]) {
    fx.files.set(`${ROOT}/items/${id}.json`, JSON.stringify({ sessionId }))
    fx.files.set(`${ROOT}/answers/${id}.json`, '{}')
  }
  await $.session.end({ sessionId: SESSION, reason: 'clear', resume: { id: SESSION } })
  expect([...fx.files.keys()]).toEqual([`${ROOT}/items/other.json`, `${ROOT}/answers/other.json`])
})

test('the alert tool, Stop and ordinary notifications publish pills', async ($, on) => {
  const fx = fixture(on)
  await $.session.start({ cwd: CWD, surface: 'terminal', isInteractive: true })
  const result = await $.tool.call({ tool: 'mcp__pitstop__alert', kind: 'success', message: 'CI\npassed' })
  await $.classic.Stop({ cwd: CWD, stop_hook_active: false })
  await $.classic.Stop({ cwd: CWD, stop_hook_active: true })
  await $.classic.Notification({ cwd: CWD, message: 'Waiting', notification_type: 'idle_prompt' })
  await $.classic.Notification({ cwd: CWD, message: 'Needs permission', notification_type: 'permission_prompt' })
  await $.classic.Notification({ cwd: CWD, message: 'Hello', notification_type: 'auth_success' })
  expect(result.result).toBe('Alert shown.')
  expect(fx.published).toEqual([
    expect.objectContaining({ kind: 'pill', style: 'success', message: 'CI passed' }),
    expect.objectContaining({ kind: 'pill', style: 'done', message: 'Done — your turn' }),
    expect.objectContaining({ kind: 'pill', style: 'info', message: 'Hello' }),
  ])
  expect(fx.launched()).toBe(0)
})
