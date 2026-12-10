import type { On } from 'claude-code'
import { expect, mock, test } from 'claude-code/testing'

const HOME = '/pitstop-test-home'
const CWD = '/pitstop-project'
const SESSION = 'test-session'
const ROOT = `${HOME}/.claude/pitstop`
const QUESTIONS = [{
  question: 'Which one?', header: 'Choice', multiSelect: false,
  options: [{ label: 'A', description: 'First' }, { label: 'B', description: 'Second' }],
}]

function fixture(on: On, reply?: (item: Record<string, unknown>) => Record<string, unknown> | undefined, defaultMode = 'default') {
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
  on('settings.read', () => ({ value: { permissions: { defaultMode } } }))
  on('turn.complete', (_, e) => ({ text: e.answer }))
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
const BASH_RESULT = { result: { stdout: 'ran', stderr: '', interrupted: false } }

test('a terminal permission answer runs the original call and clears the spool', async ($, on) => {
  const fx = fixture(on)
  let runs = 0
  on('tool.check', { tool: 'Bash' }, (_, e) => ({ decision: e.tool_use_id ? 'allow' : 'ask' }))
  on('tool.call', { tool: 'Bash' }, () => {
    runs++
    return BASH_RESULT
  })

  expect(await $.tool.call({ tool: 'Bash', command: COMMAND })).toEqual(BASH_RESULT)
  expect(runs).toBe(1)
  expect(fx.published).toEqual([expect.objectContaining({
    kind: 'permission', tool: 'Bash', summary: COMMAND, canAllow: false,
  })])
  expect(fx.published[0]?.rule).toBe(undefined)
  expect(fx.files.size).toBe(0)
})

test('Deny in Pitstop aborts the terminal permission dialog without running the tool', async ($, on) => {
  const fx = fixture(on, () => ({ decision: 'deny' }))
  let dialogAborted = false
  on('tool.check', { tool: 'Bash' }, (_, e) => ({ decision: e.tool_use_id ? 'allow' : 'ask' }))
  on('tool.call', { tool: 'Bash' }, (_, __, next) => {
    return new Promise(resolve => next.signal.addEventListener('abort', () => {
      dialogAborted = true
      resolve({ deny: 'Dialog cancelled' })
    }, { once: true }))
  })

  const result = await $.tool.call({ tool: 'Bash', command: COMMAND })
  expect(result.deny ?? result.text).toContain('Denied in Pitstop.')
  expect(dialogAborted).toBe(true)
  expect(fx.published).toHaveLength(1)
  expect(fx.files.size).toBe(0)
})

for (const [mode, decision] of [['default', 'allow'], ['auto', 'ask'], ['bypassPermissions', 'ask'], ['dontAsk', 'ask']] as const) {
  test(`publishes no permission item in ${mode} mode with verdict ${decision}`, async ($, on) => {
    const fx = fixture(on, undefined, mode)
    on('tool.check', { tool: 'Bash' }, (_, e) => ({ decision: e.tool_use_id ? 'allow' : decision }))
    on('tool.call', { tool: 'Bash' }, () => BASH_RESULT)
    expect(await $.tool.call({ tool: 'Bash', command: COMMAND })).toEqual(BASH_RESULT)
    expect(fx.published).toEqual([])
  })
}

test('session end removes only items and answers belonging to that session', async ($, on) => {
  const fx = fixture(on)
  for (const [id, sessionId] of [['own', SESSION], ['other', 'other-session']]) {
    fx.files.set(`${ROOT}/items/${id}.json`, JSON.stringify({ sessionId }))
    fx.files.set(`${ROOT}/answers/${id}.json`, '{}')
  }
  await $.session.end({ sessionId: SESSION, reason: 'clear', resume: { id: SESSION } })
  expect([...fx.files.keys()]).toEqual([`${ROOT}/items/other.json`, `${ROOT}/answers/other.json`])
})

test('the alert tool and main-agent completion publish pills', async ($, on) => {
  const fx = fixture(on)
  await $.session.start({ cwd: CWD, surface: 'terminal', isInteractive: true })
  const result = await $.tool.call({ tool: 'mcp__pitstop__alert', kind: 'success', message: 'CI\npassed' })
  const turn = { turnId: 'turn', answer: 'Finished', reason: 'answer', durationMs: 100, isAborted: false } as const
  await $.turn.complete({ ...turn, agentId: 'subagent' })
  expect(fx.published).toHaveLength(1)
  await $.turn.complete(turn)
  expect(result.result).toBe('Alert shown.')
  expect(fx.published).toEqual([
    expect.objectContaining({ kind: 'pill', style: 'success', message: 'CI passed' }),
    expect.objectContaining({ kind: 'pill', style: 'done', message: 'Done — your turn' }),
  ])
  expect(fx.launched()).toBe(0)
})
