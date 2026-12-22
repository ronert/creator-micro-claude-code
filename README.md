# creator-micro for Claude Code

Use a Work Louder **Creator Micro 2** (or the OpenAI **Codex Micro**) with Claude
Code the way the ChatGPT app uses it for Codex: the agent keys light up with each
session's status, the dial sets effort, and the command keys approve, reject,
send, switch models and dictate.

> Unofficial. Not affiliated with or endorsed by Work Louder, OpenAI or
> Anthropic. The device protocol was worked out for interoperability; it is not
> documented by Work Louder and may change with a firmware update.

## What it does

| Control | Action |
| --- | --- |
| 6 agent keys (the two keys between dial and joystick, then the row below) | Show six Claude Code sessions (those waiting or working first, then the most recently active; archived ones are left out): **blue breathing** working, **orange** waiting for you (permission, question, plan), **green** done and not looked at yet, **red** error, **white** idle (brighter for the session the dial acts on). Press one to open that session in the Claude app. |
| Ring | Blue snake while a session works, orange pulse while one waits for you. |
| Dial | Effort of the session the app shows: right for more, left for less (`low` → `max`). Keys 1–5 show the level while you turn. Click to show the current level. |
| ✓ / ✕ (row 3, keys 2 and 3) | Allow or refuse the permission question of the session the app shows. If another session is asking (its key is orange), press its agent key first to open it; a press never answers a question you cannot see. With nothing pending, ✕ stops the running turn. |
| ↵ (row 4, right) | Send what is in the prompt box. |
| ⚡ (row 3, left) | Short press: switch the session between two models (Opus ↔ Sonnet by default). Hold for 0.6 s: fast mode on or off. Both click the Claude app's own model picker while Claude is in front; elsewhere a short press runs `/model` and a long press does nothing. |
| Wide mic key (row 4, left) | Push to talk: holds your Claude dictation shortcut while held (off until configured). |
| Projects key (row 3, right) | Opens the current Claude Projects project (its project chat) in the app: the one the device opened last or that of the project thread the app shows, whichever came later; else the newest project thread's. |
| Joystick | Left / right: the session on the previous / next lit agent key, as if you pressed it. Up / down: the previous / next Claude Projects project, in name order. The firmware's names for the four directions are not known yet: map them in the configuration (see `joystick`). |
| Fn on the Mac keyboard (optional) | Hold Fn alone to dictate, the same way. |

The dial and command keys act on the session the Claude app shows. If the app
shows a session that runs without this plugin, they do nothing and the ring
flashes red.

### Claude Projects threads

When a thread in Claude Projects works on your Mac (Remote Control), the Claude
app runs a Claude Code session here, and the plugin runs in it like in any
other session. Such a session is treated a little differently:

- Its key turns blue while it works and orange while it waits for you, but
  not green when a turn ends: the thread in Claude Projects tells you what
  needs you, and its Mac session finishing a turn is not news.
- While idle it gets a key only after all your other idle sessions.
- Pressing its key opens the thread in the Claude app. The dial, ✓ and ✕
  then act on that session, so ✓ / ✕ answer its permission question.
- Its plugin reads the project from the session's transcript (the system
  prompt the app gave it) once the daemon or a message from the project says
  it is a project thread's session; other sessions never read it.

### Project chats (experimental)

A project's chat runs in the cloud, so nothing on the Mac reports it. Where a
session on the Mac can see your cloud sessions (Claude Code's ListAgents tool
lists them while Remote Control is connected, as it is in a project thread's
session), the daemon has one session list them every 30 s and gives a project
chat a key of its own while it works (blue), waits for you (orange; the ring
too) or has just answered (green, for 30 minutes or until you open it).
Pressing that key, or the projects key for that project, opens the project
chat; the dial and ✓ / ✕ stay with the session they were on. A working project
chat never takes a key from a session that is waiting or working.

Whether ListAgents shows the project chats, and with which status words, has
not been checked on a Mac yet: the daemon log says what the listing showed
("project chats: …"). Without such a session nothing changes. `projectChats`
turns it off.

The daemon remembers each project such a session worked for in
`~/Library/Application Support/CreatorMicro/projects.json`
(`[{"id": "chan_…", "name": "…"}]`); the projects key and the joystick's up and
down switch between those. A project reached only from the cloud, never from
this Mac, is not in the list; add it there by hand if you like (the id is in
the project's URL).

## Requirements

- macOS with the Claude desktop app (Code tab) or Claude Code in a terminal.
  In a terminal the lights, dial, ✓ / ✕, ↵ and a short ⚡ press (`/model`) work;
  push to talk, Fn dictation, fast mode and opening a session from its agent
  key need the desktop app. A terminal session becomes the dial's target when
  you press its agent key, or when you type in it while no app window shows a
  session (and the app has not switched sessions in the last 10 minutes).
- Xcode command line tools (`xcode-select --install`): the daemon is built from
  source with `swiftc` the first time a session starts (about 30 s).
- A Creator Micro 2 on firmware 0.6 or later with the Codex layer active (Work
  Louder Input → add the ChatGPT/Codex preset), or a Codex Micro. Connected by
  USB or paired over Bluetooth.
- Quit the ChatGPT app, or turn off its Codex Micro integration, while you use
  this: both apps drive the same lights and both react to the keys.

Tested on a Creator Micro 2 (firmware 0.6.2) with the Claude desktop app, over
USB and Bluetooth. The Codex Micro uses the same protocol and product family but
was not tested.

## Install

At the prompt of Claude Code in a terminal:

```
/plugin install creator-micro --marketplace ronert/creator-micro-claude-code
```

Answer `y` to add the marketplace, then pick a scope (user is first).

From a shell:

```bash
claude plugin install creator-micro --marketplace ronert/creator-micro-claude-code
```

In the desktop app: click + next to the prompt box, then Plugins, Add
marketplace with `ronert/creator-micro-claude-code`, then Add plugin.

The plugin starts its daemon on demand; sessions that were open before the
install need `/reload-plugins` once. A session on a newer version of the plugin
replaces a running daemon of an older one.

### Permissions

The daemon gets its macOS permissions from the app whose session started it:
Claude for desktop sessions, your terminal app for terminal sessions. In System
Settings → Privacy & Security that app needs:

- Input Monitoring, for the device and for Fn dictation. macOS asks the first
  time; until then the log says "HID open not permitted".
- Accessibility, for ⚡ and push to talk. macOS does not ask: add the app with
  +. Without it ⚡ falls back to `/model` and push to talk does nothing.

After granting a permission, stop the daemon (see below); the next session
starts it again with the new permissions. The log is
`~/Library/Application Support/CreatorMicro/cmicrod.log`.

### Updating

```bash
claude plugin update creator-micro@creator-micro-claude-code
```

Then `/reload-plugins` in open sessions (or restart them). The first session on
the new version builds the new daemon and replaces the old one.

## Configuration

Optional, in `~/Library/Application Support/CreatorMicro/config.json`; the
daemon reads it when it starts, so stop it after a change (see below).

```json
{
  "pushToTalk": "cmd+d",
  "fnDictation": true,
  "models": [
    { "label": "Opus", "id": "opus" },
    { "label": "Fable", "id": "claude-fable-5-2" }
  ]
}
```

| Key | Default | Meaning |
| --- | --- | --- |
| `pushToTalk` | `"off"` | The shortcut the wide mic key holds: set it to your Claude dictation shortcut (Claude → Settings), e.g. `"cmd+d"`. Modifiers `cmd`, `ctrl`, `opt`, `shift`, `fn` plus a letter, `space` or `f5`–`f19`. Sent only while Claude is the frontmost app. |
| `pushToTalkMode` | `"hold"` | `"toggle"` taps the shortcut on press and on release instead. |
| `fnDictation` | `false` | Holding Fn alone also holds the shortcut. Set the globe key to "Do Nothing" in System Settings → Keyboard first. |
| `models` | Opus, Sonnet | The two models a short ⚡ press switches between: `label` as the app's model menu shows it, `id` for `/model` when the menu is not usable. An alias such as `"opus"` or `"sonnet"` follows the newest model of its family; a full id such as `"claude-opus-5-5"` stays on that model. |
| `pickerPrefixes`, `fastModeLabels` | English and German | How the app labels its model picker and fast mode switch, for other UI languages. |
| `dialInvert` | `false` | Turning right lowers effort. |
| `brightness` | `1` | Scales every light (0.05–1). |
| `reassert` | `true` | Re-apply the lights when another app writes them. |
| `idleExitMinutes` | `20` | The daemon exits this long after the last session ended. |
| `openProjectThreads` | `true` | The key of a Claude Projects thread's session opens the thread; `false` opens the app's local view of the session instead. |
| `projectKey` | `true` | ACT09 is the projects key; `false` hands it to the session like the other command keys (see Remapping keys). |
| `joystick` | none | Which device key name does what: `"left"`, `"right"`, `"up"`, `"down"` or `"off"`, e.g. `{"JOY_UP": "up"}`. The daemon logs a key it does not know once ("unmapped key …"): flick each direction and read the names there. |
| `projectChats` | `true` | Project chats on the agent keys (see Project chats); `false` turns it off. |

### Remapping keys

`KEY_ACTIONS` in `hooks/register.ts` maps the command keys ACT07 ✓, ACT08 ✕,
ACT09 (row 3, right; the projects key unless `projectKey` is `false`) and ACT12 ↵ to `approve`, `reject`,
`interrupt`, `submit` or a slash command such as `"/compact"`. The daemon log
shows each key's name when you press it ("key ACT09 act 1"). Fixed in the
daemon: ⚡ (ACT06), the mic key (ACT10/ACT11), the agent keys (AG00–AG05), the
dial (ENC_CW/ENC_CC), the joystick and ✓/✕ while a permission question is shown. A plugin
update replaces the file, so keep your changes in a fork.

## How it works

- `daemon/cmicrod` (Swift) owns the device over its vendor HID interface (usage
  page `0xFF00`): 64-byte reports `[6][channel 2][length][payload]` carrying
  JSON-RPC. `v.oai.thstatus` lights the six agent keys, `v.oai.rgbcfg` the ring,
  and the device sends `v.oai.hid` notifications for keys and the dial.
- Every Claude Code session loads `hooks/register.ts`, which reports the
  session's status over a Unix socket (`~/Library/Application
  Support/CreatorMicro/cmicrod.sock`) and long-polls it for what you did on the
  device: `/effort` for the dial, a `PermissionRequest` hook that answers ✓/✕
  while the app's dialog is shown (whichever answer comes first wins, so a call
  never runs twice), and the actions behind ↵ and push to talk.
- The daemon reads the Claude app's session records
  (`~/Library/Application Support/Claude/claude-code-sessions`, read only) for
  titles, the activity the sidebar sorts by, archived sessions and which
  sessions run for a Claude Projects thread. It opens a
  session with its `claude://` link and clicks the model picker for ⚡ while
  Claude is the frontmost app, putting the pointer back afterwards.

The daemon is in the installed plugin's folder:

```bash
CM=$(ls -td ~/.claude/plugins/cache/creator-micro-claude-code/creator-micro/*/daemon/cmicrod | head -1)
"$CM" status   # sessions, keys, device, battery
"$CM" demo     # a 6-second pattern of all status colours
"$CM" stop     # lights off, daemon exits (the next session starts it again)
```

## Limits

- ⚡ and parts of the key assignment depend on the Claude app's interface and
  its private session files; an app update can break them. ⚡ then falls back to
  `/model`, and the keys follow the plugin's own activity tracking.
- `/fast` is not available in desktop sessions; ⚡ uses the app's fast mode
  switch instead. Fast mode costs more usage.
- macOS refuses HID writes while the display is off or the Mac is locked; the
  lights catch up after unlocking.

## Turn it off

```bash
claude plugin disable creator-micro@creator-micro-claude-code
```

Then `"$CM" stop` (see "How it works"). The plugin runs in every session,
scheduled tasks included.

## Credits

[house-of-herdr](https://github.com/alasano/house-of-herdr) drives the Codex
Micro for Herdr and was a reference for the device protocol.
[FreeMicro](https://pypi.org/project/freemicro/) brings Codex Micro status lights
to Claude Code in the terminal.

## License

MIT
