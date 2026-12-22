// creator-micro: drives a Work Louder Creator Micro 2 / Codex Micro from Claude
// Code, like the ChatGPT app's Codex integration does.
//
// One daemon (daemon/cmicrod, started on demand) owns the device and the six
// agent keys; every session runs this module as a thin client over a local
// Unix socket:
//   - it reports the session's status (working, awaiting you, done, error,
//     idle) and current effort, and the daemon lights the session's key;
//   - it long-polls the daemon for what the person did on the device: the dial
//     sets this session's effort through the built-in /effort command, the
//     command keys run the actions in KEY_ACTIONS.
// Nothing here may slow down or fail a turn: every daemon call is
// fire-and-forget and every hook hands the event on unchanged.

import type { EngineInterface, Register } from 'claude-code'

type $T = EngineInterface
type Status = 'idle' | 'working' | 'awaiting' | 'unread' | 'error'
type DeviceEvent = {
  type: string; level?: string; key?: string; act?: number; slot?: number
  models?: { id: string; label: string }[]
}

const VERSION = '1.3.0'
// Prompts that arrive without the person typing them.
const AUTOMATED = new Set([
  'scheduled-trigger', 'task-notification', 'peer', 'peer-send-message', 'projects-relay',
  'coordinator', 'observer', 'observer-activity', 'plugin', 'channel', 'auto-continuation',
])
const LEVELS = ['low', 'medium', 'high', 'xhigh', 'max']

// Claude Projects: the app runs a thread's Remote Control session on this Mac.
// The system prompt the app gives it names the project and links the thread
// (a thread id begins with its project's); the daemon opens the thread when
// its agent key is pressed and switches between projects. The prompt is read
// from the transcript's prompt snapshot (a JSON line of its own), once the
// daemon says the session is a project thread's or the project relays to it.
const PROJECT_LINK = /\/code\/project\/(chan_[A-Za-z0-9]+)\?thread=(cmsg_[A-Za-z0-9]+)/
const PROJECT_NAME = /Project: \\?"([^"\\\n]{1,80})\\?" \(id: `?(chan_[A-Za-z0-9]+)`?\)/
const SNAPSHOT = '"prompt_snapshot"'

// Command keys (physical names as the device reports them; see the README).
// A string starting with "/" runs that slash command; the others are built in.
// Defaults follow the Codex Micro's keycaps. ⚡ (ACT06) is the daemon's own:
// short press switches the model, a long press fast mode, both through the
// Claude app's model picker; see the README.
const KEY_ACTIONS: Record<string, string> = {
  ACT07: 'approve',     // ✓ allow the pending permission question
  ACT08: 'reject',      // ✕ refuse it; with none pending, stop the running turn
  ACT12: 'submit',      // ↵ send what is in the prompt box
}


let sessionId: string | undefined
let label = ''
let hostSession: string | undefined   // the app's id for this session (local_…)
let startedAt: number | undefined
let activityAt: number | undefined   // last activity: transcript written, prompt, turn
let status: Status = 'idle'
let effort: string | undefined
let socketPath: string | undefined
let binPath: string | undefined
let buildPath: string | undefined
let polling = false
let mainTurn: string | undefined
let effortOverride: string | undefined
let askToken = 0   // the newest permission question this session waits on
let project: { id: string; thread?: string; name?: string } | undefined
let projectWanted = false   // a project thread's session: read until the project is known
let projectScans = 0

const wait = ($: $T, ms: number) => new Promise<void>(resolve => { $.clock.after(ms, () => resolve()) })

async function call($: $T, method: string, path: string, body?: unknown): Promise<any> {
  if (socketPath === undefined) return undefined
  try {
    const r = await $.http.fetch(`http://cmicrod${path}`, {
      method,
      headers: { 'content-type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
      socketPath,
    })
    return r.ok ? JSON.parse(r.text) : undefined
  } catch {
    return undefined
  }
}

async function ensureDaemon($: $T): Promise<boolean> {
  if (binPath === undefined || buildPath === undefined) return false
  try {
    if (!(await $.fs.exists(binPath))) {
      $.ui.status('Creator Micro: building daemon…')
      await $.process.run(['/bin/sh', buildPath], { timeoutMs: 600_000 })
      $.ui.status(undefined)
    }
    const r = await $.process.run([binPath, 'ensure'], { timeoutMs: 10_000 })
    return r.exitCode === 0
  } catch {
    return false
  }
}

function report($: $T, extra: Record<string, unknown> = {}): void {
  if (sessionId === undefined) return
  void call($, 'POST', '/session', {
    id: sessionId, name: label, status, effort, v: VERSION, attached: viewers.size > 0,
    host: hostSession, startedAt: activityAt ?? startedAt, project, ...extra,
  })
}

function setStatus($: $T, next: Status, extra: Record<string, unknown> = {}): void {
  if (next === status && Object.keys(extra).length === 0) return
  status = next
  report($, extra)
}

function noteEffort($: $T, level: unknown): void {
  if (typeof level !== 'string' || !LEVELS.includes(level) || level === effort) return
  // While the dial's level waits for /effort to run, older levels are echoes.
  if (effortOverride !== undefined && level !== effortOverride) return
  effort = level
  report($)
}

// The dial's level goes out with the very next model request (turn.step
// below), even mid-turn; /effort makes it the session's own level, but a
// running turn only runs it once the turn ends, so it is never awaited here
// (that would stall the device's events for the whole turn), and a burst of
// ticks runs one command for the last level.
let pendingEffort: string | undefined
let effortCommandRunning = false

async function runEffortCommand($: $T): Promise<void> {
  if (effortCommandRunning) return
  effortCommandRunning = true
  try {
    while (pendingEffort !== undefined) {
      const level = pendingEffort
      pendingEffort = undefined
      try {
        await $.command.run({ command: 'effort', args: level })
      } catch (error) {
        $.ui.log(`creator-micro: /effort ${level} failed: ${String(error)}`, { to: 'debug' })
      }
    }
  } finally {
    effortCommandRunning = false
  }
}

function applyEffort($: $T, level: string): void {
  if (!LEVELS.includes(level)) return
  effort = level
  effortOverride = level
  pendingEffort = level
  void runEffortCommand($)
  $.ui.toast(`Effort: ${level}`, { timeoutMs: 2500 })
  $.ui.status(`Effort: ${level}`)
  $.clock.after(4000, () => $.ui.status(undefined))
}

async function runKey($: $T, key: string): Promise<void> {
  const action = KEY_ACTIONS[key]
  if (action === undefined) return
  try {
    if (action === 'approve' || action === 'reject') {
      // A pending permission question is answered by the PermissionRequest
      // hook (the daemon hands ✓/✕ to it); here nothing waits: ✕ stops the turn.
      if (action === 'reject' && mainTurn !== undefined) await $.turn.abort({ turnId: mainTurn })
      return
    }
    if (action.startsWith('/')) {
      const [name, ...rest] = action.slice(1).split(' ')
      const r = await $.command.run({ command: name!, args: rest.join(' ') })
      // Say what the command answered (/fast says when fast mode is unavailable).
      const said = (r.text ?? '').replace(/<[^>]+>/g, '').trim()
      $.ui.toast(said.length > 0 ? said.slice(0, 160) : `${action} done`, { timeoutMs: 4000 })
    } else if (action === 'interrupt') {
      if (mainTurn !== undefined) await $.turn.abort({ turnId: mainTurn })
    } else if (action === 'submit') {
      const box = await $.prompt.read()
      const text = box.text.trim()
      if (text.length > 0) {
        // Clear the box only once the prompt has entered, so nothing is lost.
        const sent = await $.prompt.submit({ text, asUser: true })
        if (sent.drop === undefined) await $.prompt.fill({ text: '', mode: 'replace' })
        else $.ui.toast(`Not sent: ${sent.drop.slice(0, 120)}`, { timeoutMs: 4000 })
      }
    }
  } catch (error) {
    $.ui.log(`creator-micro: ${key} → ${action} failed: ${String(error)}`, { to: 'debug' })
  }
}

// ⚡ fallback when the app's model picker is not usable: /model to the one
// of the two configured models this session is not on now.
async function switchToOther($: $T, models: { id: string; label: string }[]): Promise<void> {
  let current = ''
  try { current = (await $.session.model()).toLowerCase() } catch { /* unknown: take the second */ }
  const onSecond = current.length > 0 && current.includes(models[1]!.id.toLowerCase())
  const next = onSecond ? models[0]! : models[1]!
  await switchModel($, next.id, next.label)
}

async function switchModel($: $T, id: string, label: string): Promise<void> {
  try {
    const r = await $.command.run({ command: 'model', args: id })
    const said = (r.text ?? '').replace(/<[^>]+>/g, '').trim()
    $.ui.toast(said.length > 0 ? said.slice(0, 160) : `Model: ${label}`, { timeoutMs: 3000 })
  } catch (error) {
    $.ui.log(`creator-micro: /model ${id} failed: ${String(error)}`, { to: 'debug' })
  }
}

async function handle($: $T, event: DeviceEvent): Promise<void> {
  if (event.type === 'effort' && typeof event.level === 'string') applyEffort($, event.level)
  // Not awaited: /model or a submit queued behind a running turn must not hold
  // up the device's other events for this session.
  else if (event.type === 'key' && event.act === 1 && typeof event.key === 'string') void runKey($, event.key)
  else if (event.type === 'model' && Array.isArray(event.models) && event.models.length >= 2) void switchToOther($, event.models)
  else if (event.type === 'select') {
    if (status === 'unread' || status === 'error') status = 'idle'
    $.ui.toast(`Creator Micro: key ${(event.slot ?? 0) + 1} → this session`, { timeoutMs: 2000 })
  } else if (event.type === 'scan-project') {
    projectWanted = true
    void scanTranscript($)
  } else if (event.type === 'agents') void listAgents($)
}

// Notes the Claude Projects thread this session works for, from its system
// prompt, and tells the daemon when it changes.
function noteProject($: $T, text: string): void {
  const link = PROJECT_LINK.exec(text)
  const named = PROJECT_NAME.exec(text)
  const id = link?.[1] ?? named?.[2]
  if (id === undefined) return
  const same = project?.id === id
  const linked = link !== null && link[1] === id && link[2]!.startsWith(`cmsg_${id.slice(5)}`) ? link[2] : undefined
  const next = {
    id,
    thread: linked ?? (same ? project?.thread : undefined),
    name: (named !== null && named[2] === id ? named[1] : undefined) ?? (same ? project?.name : undefined),
  }
  if (same && next.thread === project?.thread && next.name === project?.name) return
  project = next
  report($)
}

const projectKnown = () => project?.thread !== undefined && project?.name !== undefined

// The transcript keeps the system prompt the session was given as a prompt
// snapshot near its start: read its first 4 MiB (when asked, then after each
// turn, six times at most) until the project is known. Only the snapshot
// itself counts, not a message that quotes one. Never awaited by a turn.
async function scanTranscript($: $T): Promise<void> {
  if (!projectWanted || projectKnown() || projectScans >= 6) return
  projectScans++
  try {
    const path = (await $.session.info()).transcriptPath
    if (path.length === 0) return
    const text = await $.fs.read(path, { as: 'text', length: 4 * 1024 * 1024 })
    for (const line of text.split('\n')) {
      if (!line.includes(SNAPSHOT)) continue
      let row: { type?: unknown; attachment?: { type?: unknown; systemPrompt?: unknown } }
      try { row = JSON.parse(line) } catch { continue }
      const a = row.attachment
      if (row.type !== 'attachment' || a?.type !== 'prompt_snapshot') continue
      noteProject($, typeof a.systemPrompt === 'string' ? a.systemPrompt : JSON.stringify(a.systemPrompt ?? a))
      if (projectKnown()) return
    }
  } catch {
    // no transcript yet, or not readable: try again after a turn
  }
}

// Project chats (the projects' coordinators run in the cloud): the daemon
// asks one session at a time to list the person's sessions with ListAgents,
// which shows cloud sessions where Remote Control is connected, and lights
// the coordinators it finds. A plugin's own tool call opens no permission
// dialog. Up to three pages; whatever went wrong is reported.
type ListedRow = { name?: string; id?: string; type?: string; status?: string }
let listing = false
async function listAgents($: $T): Promise<void> {
  if (listing || sessionId === undefined) return
  listing = true
  const sections: { kind: string; rows: ListedRow[] }[] = []
  let error: string | undefined
  try {
    let cursor: string | undefined
    for (let page = 0; page < 3; page++) {
      const pending = $.tool.call({ tool: 'ListAgents', ...(cursor === undefined ? {} : { cursor }) })
      const r = await Promise.race([pending, wait($, 15_000).then(() => undefined)])
      if (r === undefined) { error = 'no answer in 15 s'; break }
      if (r.deny !== undefined) { error = `refused: ${r.deny.slice(0, 160)}`; break }
      const res = r.result as { listing?: string; sections?: { kind?: string; rows?: ListedRow[] }[] } | undefined
      for (const sec of res?.sections ?? []) {
        sections.push({
          kind: String(sec.kind ?? '?'),
          rows: (sec.rows ?? []).slice(0, 200).map(x => ({ name: x.name, id: x.id, type: x.type, status: x.status })),
        })
      }
      // A long listing's last line gives the cursor of the next page.
      const last = (res?.listing ?? '').trim().split('\n').pop() ?? ''
      cursor = /cursor\W+([A-Za-z0-9+/=_.:-]{6,})/i.exec(last)?.[1]
      if (cursor === undefined) break
    }
  } catch (e) {
    error = String(e).slice(0, 160)
  } finally {
    listing = false
  }
  void call($, 'POST', '/agents', error === undefined ? { id: sessionId, sections } : { id: sessionId, error })
}

// The session id changes on /clear and /resume; follow it.
async function refreshSessionId($: $T): Promise<void> {
  try {
    const id = await $.session.id()
    if (id === sessionId) return
    sessionId = id
    report($)
    if (!polling) void pollLoop($)
  } catch {
    // keep the old id
  }
}

async function pollLoop($: $T): Promise<void> {
  if (polling) return
  polling = true
  let failures = 0
  while (sessionId !== undefined) {
    const r = await call($, 'GET', `/events?id=${encodeURIComponent(sessionId)}&timeout=20`)
    if (r === undefined) {
      failures++
      if (failures === 2 || failures % 10 === 0) await ensureDaemon($)
      report($, { heartbeat: true })
      await wait($, Math.min(30_000, 2_000 * failures))
      continue
    }
    failures = 0
    if (r.unknown === true) report($)
    for (const event of (r.events ?? []) as DeviceEvent[]) await handle($, event)
  }
  polling = false
}

// When the person has this session open in the app: a client attaching, or
// the app drawing the band above this session's prompt.
let lastViewReport = 0
const viewers = new Set<string>()   // desktop/terminal clients showing this session
async function noteViewed($: $T, how: string): Promise<void> {
  const now = await $.clock.now()
  if (now - lastViewReport < 1500) return
  lastViewReport = now
  report($, { viewed: how })
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    try {
      const home = await $.env.get('HOME')
      if (home === undefined) return started
      socketPath = `${home}/Library/Application Support/CreatorMicro/cmicrod.sock`
      binPath = `${$.plugin.root}/daemon/cmicrod`
      buildPath = `${$.plugin.root}/daemon/build.sh`
      sessionId = await $.session.id()
      hostSession = await $.env.get('CLAUDE_CODE_HOST_SESSION_ID')
      startedAt = (await $.session.usage()).startedAt
      // The transcript's last write is the session's last activity (what the
      // app's sidebar sorts by); its folder is the cwd with every other
      // character than a letter or digit as "-".
      try {
        const folder = (await $.session.cwd()).replace(/[^a-zA-Z0-9]/g, '-')
        activityAt = (await $.fs.stat(`${home}/.claude/projects/${folder}/${sessionId}.jsonl`)).mtimeMs
      } catch {
        activityAt = startedAt
      }
      const envEffort = await $.env.get('CLAUDE_EFFORT')
      if (envEffort !== undefined && LEVELS.includes(envEffort)) effort = envEffort
      const cwd = await $.session.cwd()
      label = cwd.split('/').filter(Boolean).pop() ?? cwd
      // After a reload, or when opening this session started it, no attach
      // comes for the client already showing it.
      const onScreen = (await $.session.surfaces()).includes('desktop')
      if (onScreen) viewers.add('desktop:existing')
      void (async () => {
        if (!(await ensureDaemon($))) $.ui.log('creator-micro: daemon did not start', { to: 'debug' })
        report($, onScreen ? { viewed: 'provisional' } : {})
        $.clock.every(15_000, () => report($, { heartbeat: true }))
        await pollLoop($)
      })()
    } catch {
      // never hold up the session over the keypad
    }
    return started
  })

  // The app shows this session (a desktop client attaches when the person
  // selects it): it becomes the dial's target, and "done" counts as seen.
  on('session.attach', async ($, e, next) => {
    if (e.surface !== 'mobile') {
      viewers.delete('desktop:existing')
      viewers.add(e.clientId)
      if (status === 'unread' || status === 'error') status = 'idle'
      lastViewReport = 0
      void noteViewed($, `attach:${e.surface}:${e.clientId}`)
    }
    return next(e)
  })

  on('session.detach', async ($, e, next) => {
    viewers.delete(e.clientId)
    viewers.delete('desktop:existing')
    if (viewers.size === 0) report($, { unviewed: `detach:${e.surface}:${e.clientId}` })
    return next(e)
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    if (e.surface !== 'mobile') void noteViewed($, `render:${e.surface}`)
    return next(e)
  })

  // /clear and /resume end this conversation but keep the process: the old id
  // leaves the device and the new one registers; any other end is the exit.
  on('session.end', async ($, e, next) => {
    const old = sessionId
    if (old !== undefined) await call($, 'POST', '/session/end', { id: old })
    if (e.reason === 'clear' || e.reason === 'resume') {
      status = 'idle'
      $.clock.after(1500, () => { void refreshSessionId($) })
    } else {
      sessionId = undefined
    }
    return next(e)
  })

  on('prompt.submit', async ($, e, next) => {
    // The person is here (typed in this app, the terminal or Remote Control,
    // not a scheduled task or another session): clear an unseen "done" and
    // make this the dial's target.
    const kind = (e as { origin?: { kind?: string } }).origin?.kind ?? 'none'
    if (kind === 'projects-relay' && !projectWanted) {
      projectWanted = true
      void scanTranscript($)
    }
    if (e.isMeta !== true && !AUTOMATED.has(kind)) {
      if (status === 'unread' || status === 'error') status = 'idle'
      report($, { active: true, origin: kind })
    } else {
      report($, { origin: kind })
    }
    return next(e)
  })

  on('turn.start', async ($, e, next) => {
    if (e.agentId === undefined) {
      void refreshSessionId($)
      activityAt = Date.now()
      mainTurn = e.turnId
      setStatus($, 'working')
    }
    return next(e)
  })

  on('turn.step', async function* ($, e, next) {
    if (e.agentId === undefined) {
      if (status === 'awaiting' || status === 'idle') setStatus($, 'working')
      // Once the session's own level is the dial's, the override is done.
      if (effortOverride !== undefined && e.effort === effortOverride) effortOverride = undefined
      if (effortOverride !== undefined) return yield* next({ ...e, effort: effortOverride as never })
      noteEffort($, e.effort)
    }
    return yield* next(e)
  })

  // The level in force, as classic hooks carry it (turn.step's may be absent).
  on('classic.Stop', async ($, e, next) => {
    if (e.agent_id === undefined) noteEffort($, e.effort?.level)
    return next(e)
  })

  on('classic.PostToolUse', async ($, e, next) => {
    if (e.agent_id === undefined) noteEffort($, e.effort?.level)
    return next(e)
  })

  on('turn.complete', async ($, e, next) => {
    if (e.agentId === undefined) {
      mainTurn = undefined
      setStatus($, e.reason === 'answer' ? 'unread' : e.reason === 'aborted' ? 'idle' : 'error')
      void scanTranscript($)
    }
    return next(e)
  })

  // ✓ / ✕ on the device answer the permission question here, as a
  // PermissionRequest hook may: the engine takes whichever answer comes first,
  // the device's or the person's in the app. The wait is $ calls (a short
  // long-poll on the daemon), which a hook's time budget does not count.
  on('classic.PermissionRequest', async ($, e, next) => {
    setStatus($, 'awaiting')
    const mine = ++askToken
    const until = Date.now() + 30 * 60_000   // a backstop only
    while (sessionId !== undefined && !next.signal.aborted && askToken === mine && Date.now() < until) {
      const r = await call($, 'GET', `/decision?id=${encodeURIComponent(sessionId)}&timeout=2`)
      if (r === undefined) break
      if (r.decision === 'approve') {
        setStatus($, 'working')
        $.ui.toast('Allowed on the Creator Micro', { timeoutMs: 2500 })
        return { decision: { behavior: 'allow' as const } }
      }
      if (r.decision === 'reject') {
        setStatus($, 'working')
        $.ui.toast('Rejected on the Creator Micro', { timeoutMs: 2500 })
        return { decision: { behavior: 'deny' as const, message: 'The person rejected this on their Creator Micro.' } }
      }
    }
    // Answered in the app (the engine abandoned this dispatch), or a newer
    // question took over: no longer waiting.
    report($, { permission: next.signal.aborted ? 'answered-in-app' : askToken !== mine ? 'superseded' : 'timeout' })
    if (next.signal.aborted && askToken === mine && status === 'awaiting') setStatus($, 'working')
    return next(e)
  })

  on('classic.Notification', async ($, e, next) => {
    if (e.notification_type === 'permission_prompt') setStatus($, 'awaiting')
    return next(e)
  })

  // Questions and plan approvals wait for the person while the tool runs.
  on('tool.call', async ($, e, next) => {
    const waitsForPerson = e.tool === 'AskUserQuestion' || e.tool === 'ExitPlanMode'
    if (waitsForPerson) setStatus($, 'awaiting')
    else if (status === 'awaiting' && e.agentId === undefined) setStatus($, 'working')
    const result = await next(e)
    if (waitsForPerson && mainTurn !== undefined) setStatus($, 'working')
    return result
  })
}
