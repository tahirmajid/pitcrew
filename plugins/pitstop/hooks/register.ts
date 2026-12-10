import type { BuiltinToolInputs, EngineInterface, Register } from 'claude-code'

import { debug, publish, readObject, remove, spool, validId, waitForAnswer } from './spool'

type Question = BuiltinToolInputs['AskUserQuestion']['questions'][number]
type Style = 'done' | 'info' | 'success' | 'error'

function questionAnswers(value: unknown, questions: Question[]) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return
  const entries = Object.entries(value)
  if (!entries.length || entries.some(([key, answer]) =>
    typeof answer !== 'string' || !questions.some(q => q.question === key)
  )) return
  return Object.fromEntries(entries) as Record<string, string>
}

function sameInput(a: unknown, b: unknown): boolean {
  if (a === b) return true
  if (!a || !b || typeof a !== 'object' || typeof b !== 'object' || Array.isArray(a) !== Array.isArray(b)) return false
  const entries = Object.entries(a)
  return entries.length === Object.keys(b).length && entries.every(([key, value]) =>
    Object.hasOwn(b, key) && sameInput(value, (b as Record<string, unknown>)[key])
  )
}

function permissionSummary(tool: string, input: unknown) {
  if (!input || typeof input !== 'object') return tool
  const args = input as Record<string, unknown>
  const summary = [args.command, args.file_path, args.url, args.path, args.description].find(value => typeof value === 'string')
  return typeof summary === 'string' ? summary.replace(/[\r\n]+/g, ' ').trim() || tool : tool
}

async function pill($: EngineInterface, style: Style, message: string, signal: AbortSignal, cwd?: string) {
  try {
    await publish($, await spool($), {
      id: crypto.randomUUID(), kind: 'pill', style, message: [...message.replace(/\s+/g, ' ').trim()].slice(0, 140).join(''),
    }, cwd ?? await $.session.cwd(), await $.session.id(), signal)
    return true
  } catch (error) {
    debug($, 'publish pill', error)
    return false
  }
}

export const register: Register = on => {
  const pending = new Map<string, { input: unknown; tool: string; agentId?: string; root?: string }>()

  on('tool.call', async ($, e, next) => {
    if (e.tool === 'AskUserQuestion') {
      let root: string | undefined
      const stop = new AbortController()
      const abort = () => stop.abort()
      next.signal.addEventListener('abort', abort, { once: true })
      try {
        next.signal.throwIfAborted()
        root = await spool($)
        const id = e.tool_use_id
        const questions = e.questions
        await publish($, root, { id, kind: 'question', questions },
          await $.session.cwd(), await $.session.id(), stop.signal, e.agentId)
        const terminal = next(e)
        const app = waitForAnswer($, root, id, stop.signal, answer => questionAnswers(answer.answers, questions))
          .then(answers => ({ result: { questions, answers } }))
          .catch(async error => {
            if (!stop.signal.aborted) debug($, 'read question answer', error)
            return terminal
          })
        return await Promise.race([terminal, app])
      } catch (error) {
        if (!next.signal.aborted) debug($, 'question', error)
        return next(e)
      } finally {
        stop.abort()
        next.signal.removeEventListener('abort', abort)
        if (root && validId.test(e.tool_use_id)) {
          await remove($, root, e.tool_use_id).catch(error => debug($, 'remove question', error))
        }
      }
    }

    if (validId.test(e.tool_use_id)) pending.set(e.tool_use_id, { tool: e.tool, input: undefined, agentId: e.agentId })
    try {
      return await next(e)
    } finally {
      const prompt = pending.get(e.tool_use_id)
      pending.delete(e.tool_use_id)
      if (prompt?.root) await remove($, prompt.root, e.tool_use_id).catch(error => debug($, 'remove permission', error))
    }
  })

  on('tool.check', async ($, e, next) => {
    const verdict = await next(e)
    const prompt = e.tool_use_id ? pending.get(e.tool_use_id) : undefined
    if (prompt && !prompt.root && !next.signal.aborted) prompt.input = verdict.decision === 'ask' ? e.input : undefined
    return verdict
  })

  // The engine runs PermissionRequest alongside its terminal dialog and takes the first decision.
  on('classic.PermissionRequest', async ($, e, next) => {
    const below = await next(e)
    if (below?.decision || below?.block || below?.preventContinuation) return below
    const matches = [...pending].filter(([, prompt]) => prompt.tool === e.tool_name
      && prompt.input !== undefined && prompt.agentId === e.agent_id && sameInput(prompt.input, e.tool_input))
    if (matches.length !== 1) return below
    const [id, prompt] = matches[0]!
    if (prompt.root) return below

    try {
      if (!(await $.session.surfaces()).includes('terminal')) return below
      const root = await spool($)
      prompt.root = root
      const canAllow = e.tool_name !== 'ExitPlanMode'
      const suggested = e.permission_suggestions?.filter(update => update.type === 'addRules'
        && update.destination === 'localSettings' && update.behavior === 'allow'
        && update.rules.length === 1 && update.rules[0]?.toolName === e.tool_name)
      const update = suggested?.length === 1 && suggested[0]?.type === 'addRules' ? suggested[0] : undefined
      const localRule = update?.rules[0]
      const rule = canAllow && localRule
        ? localRule.ruleContent === undefined ? localRule.toolName : `${localRule.toolName}(${localRule.ruleContent})`
        : undefined

      await publish($, root, {
        id, kind: 'permission', tool: e.tool_name, summary: permissionSummary(e.tool_name, e.tool_input), rule, canAllow,
      }, e.cwd, e.session_id, next.signal, e.agent_id)
      const answer = await waitForAnswer($, root, id, next.signal, ({ decision }) => {
        if (decision === 'deny' || (canAllow && decision === 'allow_once') || (rule && decision === 'allow_always')) {
          return decision
        }
      })
      if (answer === 'deny') return { decision: { behavior: 'deny', message: 'Denied in Pitstop.' } }
      return { decision: { behavior: 'allow', ...(answer === 'allow_always' && update ? { updatedPermissions: [update] } : {}) } }
    } catch (error) {
      if (!next.signal.aborted) debug($, 'permission', error)
      return below
    } finally {
      if (prompt.root) await remove($, prompt.root, id).catch(error => debug($, 'remove permission', error))
    }
  })

  on('session.start', async ($, e, next) => {
    try {
      await $.tool.register({
        name: 'alert',
        description: 'Show the user a Dynamic-Island alert dropping from the MacBook notch. Use when something needs their attention while they may be looking away: CI finished, a long build or test run ended, you are blocked on a decision.',
        inputSchema: {
          type: 'object',
          properties: {
            message: { type: 'string', description: 'One short line.' },
            kind: { type: 'string', enum: ['info', 'success', 'error'], description: 'Colour and icon; default info.' },
          },
          required: ['message'],
        },
        isDeferred: false,
      })
    } catch (error) {
      debug($, 'register alert', error)
    }
    return next(e)
  })

  on('tool.call', { tool: 'mcp__pitstop__alert' }, async ($, e, next) => {
    const style = e.kind === 'success' || e.kind === 'error' ? e.kind : 'info'
    if (await pill($, style, String(e.message), next.signal)) return { result: 'Alert shown.' }
    return next(e)
  })

  on('classic.Notification', async ($, e, next) => {
    if (e.notification_type !== 'idle_prompt' && e.notification_type !== 'permission_prompt') {
      await pill($, 'info', e.message, next.signal, e.cwd)
    }
    return next(e)
  })

  on('classic.Stop', async ($, e, next) => {
    if (!e.stop_hook_active && !e.background_tasks?.length) {
      await pill($, 'done', 'Done — your turn', next.signal, e.cwd)
    }
    return next(e)
  })

  on('session.end', async ($, e, next) => {
    try {
      const root = await spool($)
      const dir = `${root}/items`
      if (await $.fs.exists(dir)) {
        const entries = await $.fs.list(dir)
        await Promise.all(entries.map(async entry => {
          const id = entry.name.slice(0, -5)
          if (entry.kind !== 'file' || !entry.name.endsWith('.json') || !validId.test(id)) return
          const item = await readObject($, `${dir}/${entry.name}`)
          if (item?.sessionId === e.sessionId) await remove($, root, id)
        }))
      }
    } catch (error) {
      debug($, 'clean up session', error)
    }
    return next(e)
  })
}
