# 0029: The first launch asks for a setup; new hosts start from `[new_hosts]`

## Context

Every new host was set up for one use: Zellij with a coding agent. Its startup command was
`zellij attach -c <id>`, its key bar and gestures sent Zellij's key bindings. On a host
without Zellij the first session ended with "command not found", and in a plain shell a
swipe typed Ctrl t, l, Ctrl t (issue #26). The way out was a detour through Settings: make
the "Plain shell" key bar and the "Sessions only" gesture map from presets, then change the
host. Every further host started from Zellij again.

Considered:

- **Ship the plain-shell presets in the default config only.** Saves one detour, not the
  others: every new host still starts from Zellij.
- **Apply the first launch's choice to the first host only.** The second host would start
  from Zellij again.
- **Defaults for new hosts in `[app]`** (`new_host_keybar`, …). Scroll settings with their
  actions do not fit flat keys.
- **A `[new_hosts]` table**, shaped like the part of `[[profiles]]` that is not about the
  connection.

## Decision

- **`[new_hosts]`** holds what "Add host" starts with: `startup_command`, `keybar`,
  `gestures`, `theme`, `menu` and a `scroll` table with the keys of `[profiles.scroll]`.
  Every key is optional; a missing one gives the old default, so a file without the table
  makes the hosts it always made. A reference to something the file does not have is a
  warning, not an error: no host uses it yet, and "Add host" takes the default. A
  `[[profiles]]` entry never takes anything from it, so editing it changes no host.
  It is a new, optional table: no schema version change, and an older build keeps it as an
  unknown key.
- **The first launch asks** before the home screen, when the app wrote a fresh config (also
  after "Start fresh" on the restore screen; not after a restore). Three answers:
  - *Coding agents in Zellij*: the hosts of every earlier build.
  - *Plain shell*: no startup command, the "Plain shell" key bar, "Sessions only", local
    scrollback.
  - *Build my own*: five steps (after login, key bar, swipes, scrolling, look), starting
    from Plain shell. Choosing what runs after login suggests the key bar, swipes and
    scrolling that go with it; another command (tmux) gets the plain-shell keys with wheel
    scrolling, since a multiplexer draws its own screen.
  The question stays until it is answered, also across launches.
- **Settings › New hosts** shows the same steps on one page.
- **A fresh install has both key bars and both gesture maps** (the open decision of #26),
  whichever setup is chosen, so any host can switch between Zellij and a plain shell
  without making presets first. Choosing a setup also adds the theme or menu preset it
  names when the file has none with that id; an existing entry with the id is kept as it is.

## Consequences

- `Presets.defaultConfiguration` (and its golden file) has two key bars and two gesture
  maps. Tests written against one of each use `baseConfiguration` (TestSupport).
- The change summary of config sync has a "New hosts" group; a different
  `startup_command` there is marked like a host's.
- A startup command in `[new_hosts]` is used as it is. `zellij attach -c <id>` is only the
  default when the key is left out; there is no `<id>` substitution.
- Existing installs see no question: their config exists. Settings › New hosts reads the
  defaults their file implies (Zellij).
