import type { BuiltinToolInputs, EngineInterface, Register, ToolCallResult } from 'claude-code'

import { debug, publish, readObject, remove, spool, validId, waitForAnswer } from './spool'

type Question = BuiltinToolInputs['AskUserQuestion']['questions'][number]
type Style = 'info' | 'success' | 'error'

function questionAnswers(value: unknown, questions: Question[]) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return
  const entries = Object.entries(value)
  if (!entries.length || entries.some(([key, answer]) =>
    typeof answer !== 'string' || !questions.some(q => q.question === key)
  )) return
  return Object.fromEntries(entries) as Record<string, string>
}

function permissionSummary(tool: string, input: unknown) {
  if (!input || typeof input !== 'object') return tool
  const args = input as Record<string, unknown>
  const summary = [args.command, args.file_path, args.url, args.path, args.description].find(value => typeof value === 'string')
  return typeof summary === 'string' ? summary.replace(/[\r\n]+/g, ' ').trim() || tool : tool
}

async function pill($: EngineInterface, style: Style, message: string, signal: AbortSignal) {
  try {
    await publish($, await spool($), {
      id: crypto.randomUUID(), kind: 'pill', style, message: [...message.replace(/\s+/g, ' ').trim()].slice(0, 140).join(''),
    }, await $.session.cwd(), await $.session.id(), signal)
    return true
  } catch (error) {
    debug($, 'publish pill', error)
    return false
  }
}

export const register: Register = on => {
  on('tool.call', async ($, e, next) => {
    let root: string | undefined
    let terminal: Promise<ToolCallResult> | undefined
    const stop = new AbortController()
    const abort = () => stop.abort()
    next.signal.addEventListener('abort', abort, { once: true })
    const id = e.tool_use_id
    try {
      next.signal.throwIfAborted()
      let item
      let parse
      if (e.tool === 'AskUserQuestion') {
        const questions = e.questions
        item = { id, kind: 'question', questions }
        parse = ({ answers: value }: Record<string, unknown>) => {
          const answers = questionAnswers(value, questions)
          if (answers) return { result: { questions, answers } }
        }
      } else {
        if (!(await $.session.surfaces()).includes('terminal')) return next(e)
        const { tool, tool_use_id, agentId, requestMeta, ...input } = e
        const permissions = await $.settings.read({ key: 'permissions' }) as { defaultMode?: string } | undefined
        if (['auto', 'bypassPermissions', 'dontAsk'].includes(permissions?.defaultMode ?? '')) return next(e)
        if ((await $.tool.check({ tool, input })).decision !== 'ask') return next(e)
        item = { id, kind: 'permission', tool, summary: permissionSummary(tool, input), canAllow: false }
        parse = ({ decision }: Record<string, unknown>) => {
          if (decision === 'deny') return { deny: 'Denied in Pitstop.' }
        }
      }

      root = await spool($)
      await publish($, root, item, await $.session.cwd(), await $.session.id(), stop.signal, e.agentId)
      terminal = next(e)
      const app = waitForAnswer<ToolCallResult>($, root, id, stop.signal, parse)
      return await Promise.race([terminal, app])
    } catch (error) {
      if (!next.signal.aborted) debug($, 'prompt', error)
      return terminal ?? next(e)
    } finally {
      stop.abort()
      next.signal.removeEventListener('abort', abort)
      if (root && validId.test(id)) await remove($, root, id).catch(error => debug($, 'remove prompt', error))
    }
  })

  on('session.start', async ($, e, next) => {
    try {
      await $.tool.register({
        name: 'alert',
        description: 'Show the user a one-line alert in the MacBook notch, with a sound. Use only when something needs them while they may be looking away: a long build, CI run or device walk finished, or you are blocked on something only they can do. For a question, use AskUserQuestion instead; Pitstop shows it in the notch already. One alert per event, never for progress or the end of a reply.',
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
