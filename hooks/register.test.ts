// Runs with `claude plugin test .` (no device, no daemon: the socket, the
// transcript and ListAgents are answered here).
import { expect, mock, test } from 'claude-code/testing'

const SNAPSHOT = JSON.stringify({
  type: 'attachment',
  attachment: {
    type: 'prompt_snapshot',
    systemPrompt: 'Project: "Garden Plans" (id: `chan_ABC123`)\n'
      + 'thread link: https://claude.ai/code/project/chan_ABC123?thread=cmsg_ABC123xyz',
  },
})
// A row that only mentions a snapshot (1.2.0 took its project) must not count.
const QUOTE = JSON.stringify({
  type: 'user',
  note: 'prompt_snapshot',
  message: { content: 'Project: "Other" (id: `chan_ZZZ`) /code/project/chan_ZZZ?thread=cmsg_ZZZ1' },
})

type Post = { path: string; body: Record<string, unknown> }

test('a project thread reports its project and the project chats ListAgents shows', async ($, on) => {
  const clock = mock.clock(on, { now: 1_000_000 })
  mock.env(on, { HOME: '/Users/t' })
  const posts: Post[] = []
  let polls = 0
  on('http.fetch', (_, e) => {
    const path = e.url.replace('http://cmicrod', '')
    if (path.startsWith('/events')) {
      polls++
      const events = polls === 1 ? [{ type: 'scan-project' }, { type: 'agents' }] : []
      // After the first answer the daemon is "gone": the loop waits on the clock.
      return polls === 1
        ? { value: { status: 200, ok: true, headers: {}, text: JSON.stringify({ events }) } }
        : { value: { status: 500, ok: false, headers: {}, text: '' } }
    }
    posts.push({ path, body: JSON.parse(String(e.init?.body ?? '{}')) })
    return { value: { status: 200, ok: true, headers: {}, text: '{"ok":true}' } }
  })
  // What the engine answers in a session. (Hooks are registered here, in
  // the test's body: the kit does not take them from a helper.)
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.id', () => ({ value: 'sess-1' }))
  on('session.cwd', () => ({ value: '/Users/t/project' }))
  on('session.usage', () => ({ value: { startedAt: 1 } as never }))
  on('session.surfaces', () => ({ value: [] }))
  on('fs.exists', () => ({ value: true }))
  on('fs.stat', () => ({ deny: 'no transcript in the test' }))
  on('process.run', () => ({ value: { exitCode: 0, stdout: '', stderr: '' } as never }))
  on('session.info', () => ({ value: { transcriptPath: '/t/session.jsonl' } as never }))
  on('fs.read', () => ({ value: `${QUOTE}\n${SNAPSHOT}\n` }))
  on('tool.call', { tool: 'ListAgents' }, () => ({
    result: {
      listing: 'Cloud sessions: 2',
      sections: [{
        kind: 'cloud', total: 2,
        rows: [
          { name: 'Project coordinator ("Garden Plans")', id: 'session_1', status: 'running' },
          { name: 'Fix Safari export button', id: 'session_2', status: 'idle' },
        ],
      }],
    } as never,
  }))

  await $.session.start({ cwd: '/Users/t/project', surface: 'desktop', isInteractive: true })
  await clock.settle()

  const project = posts.filter(p => p.path === '/session').map(p => p.body.project).filter(Boolean).pop()
  expect(project).toEqual({ id: 'chan_ABC123', thread: 'cmsg_ABC123xyz', name: 'Garden Plans' })
  const agents = posts.find(p => p.path === '/agents')
  expect(agents?.body.sections).toEqual([{
    kind: 'cloud',
    rows: [
      { name: 'Project coordinator ("Garden Plans")', id: 'session_1', status: 'running' },
      { name: 'Fix Safari export button', id: 'session_2', status: 'idle' },
    ],
  }])
})

test('a refused ListAgents call is reported, not retried', async ($, on) => {
  const clock = mock.clock(on, { now: 1_000_000 })
  mock.env(on, { HOME: '/Users/t' })
  const posts: Post[] = []
  let polls = 0
  on('http.fetch', (_, e) => {
    const path = e.url.replace('http://cmicrod', '')
    if (path.startsWith('/events')) {
      polls++
      return polls === 1
        ? { value: { status: 200, ok: true, headers: {}, text: JSON.stringify({ events: [{ type: 'agents' }] }) } }
        : { value: { status: 500, ok: false, headers: {}, text: '' } }
    }
    posts.push({ path, body: JSON.parse(String(e.init?.body ?? '{}')) })
    return { value: { status: 200, ok: true, headers: {}, text: '{"ok":true}' } }
  })
  // What the engine answers in a session. (Hooks are registered here, in
  // the test's body: the kit does not take them from a helper.)
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.id', () => ({ value: 'sess-1' }))
  on('session.cwd', () => ({ value: '/Users/t/project' }))
  on('session.usage', () => ({ value: { startedAt: 1 } as never }))
  on('session.surfaces', () => ({ value: [] }))
  on('fs.exists', () => ({ value: true }))
  on('fs.stat', () => ({ deny: 'no transcript in the test' }))
  on('process.run', () => ({ value: { exitCode: 0, stdout: '', stderr: '' } as never }))
  on('tool.call', { tool: 'ListAgents' }, () => ({ deny: 'not here' }))

  await $.session.start({ cwd: '/Users/t/project', surface: 'desktop', isInteractive: true })
  await clock.settle()

  const agents = posts.filter(p => p.path === '/agents')
  expect(agents.length).toBe(1)
  expect(String(agents[0]?.body.error)).toContain('not here')
  // A session that is no project thread's never reads its transcript.
  expect(posts.filter(p => p.path === '/session').every(p => p.body.project === undefined)).toBe(true)
})
