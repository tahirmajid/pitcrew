import type { EngineInterface as Engine } from 'claude-code'

export const validId = /^[a-zA-Z0-9_-]+$/

export function debug($: Engine, action: string, error: unknown) {
  $.ui.log(`pitstop: ${action}: ${error instanceof Error ? error.name : 'error'}`, { to: 'debug' })
}

export async function spool($: Engine) {
  const home = await $.env.get('HOME')
  if (!home?.startsWith('/')) throw new Error('HOME is unavailable')
  return `${home}/.claude/pitstop`
}

export async function run($: Engine, argv: string[], stdin?: string) {
  const result = await $.process.run(argv, { timeoutMs: 2000, stdin })
  if (result.exitCode !== 0) throw new Error(`${argv[0]} exited ${result.exitCode}`)
  return result.stdout.trim()
}

export async function readObject($: Engine, path: string): Promise<Record<string, unknown> | undefined> {
  if (!(await $.fs.exists(path))) return
  let value: unknown
  try {
    value = JSON.parse(await $.fs.read(path))
  } catch (error) {
    if (error instanceof SyntaxError || !(await $.fs.exists(path))) return
    throw error
  }
  if (value && typeof value === 'object' && !Array.isArray(value)) return value as Record<string, unknown>
}

async function meshAddress($: Engine, root: string, pid: number, sessionId: string) {
  const claudeDir = root.slice(0, root.lastIndexOf('/'))
  const row = await readObject($, `${claudeDir}/mesh/sessions/${pid}.json`)
  if (row?.id !== sessionId || typeof row.project !== 'string') return
  if (typeof row.role === 'string') {
    return `${row.project}-${row.role}${typeof row.n === 'number' && row.n > 1 ? `-${row.n}` : ''}`
  }
  if (typeof row.level === 'number' && typeof row.n === 'number') return `${row.project}-L${row.level}-s${row.n}`
}

// The /rename title wins over the auto title; the mod API exposes neither, so read the transcript.
async function sessionTitle($: Engine, root: string, sessionId: string) {
  const out = await run($, ['sh', '-c', [
    'f=$(ls "$1"/projects/*/"$2".jsonl 2>/dev/null | head -n 1); [ -n "$f" ] || exit 0',
    't=$(grep -oE \'"customTitle":"([^"\\\\]|\\\\.)*"\' "$f" | tail -n 1)',
    '[ -n "$t" ] || t=$(grep -oE \'"aiTitle":"([^"\\\\]|\\\\.)*"\' "$f" | tail -n 1)',
    'printf %s "${t#*:}"',
  ].join('\n'), 'sh', root.slice(0, root.lastIndexOf('/')), sessionId])
  if (!out) return
  const title = JSON.parse(out)
  return typeof title === 'string' && title.trim() ? title.trim() : undefined
}

async function itemFields($: Engine, root: string, cwd: string, sessionId: string, agentId?: string) {
  const [pidText, gitRoot, branch, messages, now] = await Promise.all([
    run($, ['sh', '-c', 'printf %s "$PPID"']),
    run($, ['git', '-C', cwd, 'rev-parse', '--show-toplevel']).catch(() => undefined),
    run($, ['git', '-C', cwd, 'symbolic-ref', '--quiet', '--short', 'HEAD']).catch(() => undefined),
    $.session.messages({ agentId }).catch(() => undefined),
    $.clock.now(),
  ])
  const pid = Number(pidText)
  if (!Number.isSafeInteger(pid) || pid < 1) throw new Error('Claude PID is unavailable')
  const [mesh, title] = await Promise.all([
    meshAddress($, root, pid, sessionId).catch(() => undefined),
    validId.test(sessionId) ? sessionTitle($, root, sessionId).catch(() => undefined) : undefined,
  ])
  const lastText = Array.isArray(messages)
    ? messages.findLast(m => m.role === 'assistant' && m.text.trim())?.text.trim()
    : undefined
  const context = lastText ? [...lastText].slice(0, 300).join('') : undefined
  return {
    v: 1, sessionId, pid, cwd, project: (gitRoot || cwd).split('/').filter(Boolean).at(-1) ?? '/',
    createdAt: new Date(now).toISOString(), branch: branch || undefined, title, mesh, context,
  }
}

export async function publish<T extends { id: string; kind: string }>(
  $: Engine, root: string, item: T, cwd: string, sessionId: string, signal: AbortSignal,
  agentId?: string,
) {
  if (!validId.test(item.id)) throw new Error('Invalid spool id')
  const fields = await itemFields($, root, cwd, sessionId, agentId)
  signal.throwIfAborted()
  await run($, ['sh', '-c', [
    'umask 077',
    'mkdir -p "$1/items" "$1/answers" || exit',
    'item="$1/items/$2.json"',
    '(set -C; cat > "$item.tmp") && mv -f "$item.tmp" "$item"',
  ].join('\n'), 'sh', root, item.id], JSON.stringify({ ...fields, ...item }))
  if (item.kind !== 'pill') {
    void run($, ['sh', '-c', 'pgrep -x Pitstop >/dev/null || open -g -b dev.tahirmajid.pitstop'])
      .catch(error => debug($, 'launch app', error))
  }
}

export async function remove($: Engine, root: string, id: string) {
  await run($, ['rm', '-f', `${root}/items/${id}.json`, `${root}/answers/${id}.json`])
}

export async function waitForAnswer<T>(
  $: Engine, root: string, id: string, signal: AbortSignal, parse: (answer: Record<string, unknown>) => T | undefined,
): Promise<T> {
  const path = `${root}/answers/${id}.json`
  for (;;) {
    signal.throwIfAborted()
    const envelope = await readObject($, path)
    if (envelope?.v === 1 && envelope.id === id) {
      const answer = parse(envelope)
      if (answer !== undefined) {
        signal.throwIfAborted()
        await run($, ['rm', '-f', path])
        signal.throwIfAborted()
        return answer
      }
    }
    await $.clock.sleep(300, { signal })
  }
}
