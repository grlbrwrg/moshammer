# Screenshots

Taken on an iPhone in portrait and saved here under these names; the README and the App
Store listing use them. Use the demo host below: no real host names, user names or project
content.

| File | Shows | Taken |
|---|---|---|
| `01-session.png` | A coding agent in Zellij with the key bar visible | for now the `tests` tab |
| `02-keybar.png` | The key bar's second page or the arrow pad in use | |
| `03-sessions.png` | The session switcher with several live sessions | |
| `04-settings.png` | Settings: hosts and the key bar editor | yes |
| `05-menu.png` | The terminal menu open | |
| `06-voice.png` | Voice input while dictating | |
| `07-setup.png` | The first launch: "How will you use Moshammer?" | yes |

The ones here are from an iPhone 15 (1179 × 2556), with their metadata removed. App Store
Connect wants iPhone screenshots of the 6.9" (1320 × 2868 or 1290 × 2796) or 6.5" (1284 ×
2778 or 1242 × 2688) size; a smaller iPhone's screenshots are not accepted there, but serve
the README.

## The demo host

The test server (`docker/`) with invented content: a toy project `tidewatch` in
`~/src/tidewatch`, and a Zellij layout with the tabs `agent` (a prompt), `tests` (a test
run and a tide chart) and `git` (the log of two branches). On the dev box:

```sh
docker compose -f docker/compose.yml up -d --build
docker/screenshots.sh      # again at any time: starts from scratch
```

The server takes the password `tester` and binds on all interfaces: only on a trusted
network, and `docker compose -f docker/compose.yml down` afterwards.

The phone reaches it at the dev box's LAN address, port 2222, user `tester`. That address
shows in the session list, so a private one (`192.168.…`) is best.

## Taking them

With a fresh install (delete the app and install it again; on the restore screen choose
"Start fresh"), dark mode, and the text size at the default:

1. **07-setup:** the first screen. Then "Coding agents in Zellij".
2. Add three hosts, all at the demo host with the password `tester` (saved): `tidewatch`,
   `blog`, and `pi` (for `pi`, "Clear (plain shell)"). Ids follow the names, so the Zellij
   sessions are `tidewatch` and `blog`.
3. **01-session:** connect to `tidewatch`, tab `agent`. With an agent: run it here on a
   small task in `tidewatch` ("add a --days option"), and take the shot while it works.
   Without one: tab `tests` (swipe left). The keyboard is down, the key bar visible.
4. **02-keybar:** the key bar's page button (second page), or hold "Arrows" for the pad.
5. **03-sessions:** connect to `blog` and `pi` as well, then ⋯ › Sessions.
6. **05-menu:** in `tidewatch`, the ⋯ menu open.
7. **06-voice:** in `tidewatch`, tab `agent`, tap Mic and dictate a prompt ("write a test
   for the extremes at spring tide"); take the shot while the words appear.
8. **04-settings:** home › Settings, or the key bar editor (Settings › Key bars › Claude
   Code + Zellij).

Before an agent runs in the container: it holds the agent's sign-in, and anyone on the
network who knows the password can log in. Sign the agent out and take the container down
when the shots are done.
