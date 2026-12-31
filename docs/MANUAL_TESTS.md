# Manual device tests

Checklists for 📱 items in `docs/history/PLAN.md`. The maintainer runs them on the iPhone and reports the result per step (✅ / ❌ + what happened). An item stays `[~]` until confirmed.

---

## M0 — Hello world on device

One-time toolchain setup, then the first install. Commands run in the repo root unless noted.

1. **Install missing packages.**
   ```sh
   sudo dnf -y install libcurl-devel libedit-devel libicu-devel sqlite-devel libuuid-devel libxml2-devel libstdc++-static libimobiledevice-utils
   ```
   Expected: dnf finishes without errors. `usbmuxd --help` prints usage (usbmuxd comes in as a dependency).

2. **Download Xcode 27.1.** In a browser, open <https://developer.apple.com/download/all/?q=Xcode>, sign in with the **throwaway Apple ID**, accept the license, and download **Xcode 27.1** (`.xip`, several GB).
   Expected: a file like `~/Downloads/Xcode_27.1.xip`.

3. **Run `xtool setup`.**
   ```sh
   . ~/.local/share/swiftly/env.sh
   xtool setup
   ```
   - Login mode: choose `1` (**Password**).
   - Enter the throwaway Apple ID email and password, then the 2FA code.
   - At `Path to Xcode.xip:` enter the path from step 2.

   Expected: xtool extracts the XIP and installs an iOS Swift SDK, ending without errors (this takes a while).

4. **Verify the SDK.**
   ```sh
   swift sdk list
   ```
   Expected: the output includes `darwin`.

5. **Connect the iPhone.** Plug it in by USB, unlock it, tap **Trust** on "Trust This Computer?" and enter the passcode. Then:
   ```sh
   idevice_id -l
   ideviceinfo -k ProductVersion
   ```
   Expected: one UDID is listed; the version is 27.x.

6. **Enable Developer Mode.** On the iPhone: Settings › Privacy & Security › Developer Mode › On. The phone restarts; after unlocking, confirm **Turn On**.
   Expected: Developer Mode is on.
   If the Developer Mode entry is missing, do step 7 once (the install attempt makes it appear), then come back to this step and repeat step 7.

7. **Build and install.**
   ```sh
   . ~/.local/share/swiftly/env.sh
   xtool dev
   ```
   Expected: xtool builds `MoshammerApp`, registers the device and signs with the throwaway Apple ID, and installs the app without errors. A "Moshammer" icon (generic, no artwork yet) appears on the Home Screen.

8. **Trust the developer certificate.** Tap the icon once; iOS shows "Untrusted Developer". Go to Settings › General › VPN & Device Management, open the developer app entry for the throwaway Apple ID, tap **Trust** and confirm.
   Expected: the entry shows as trusted.

9. **Launch the app.** Tap the Moshammer icon.
   Expected: the app opens without a crash and shows **"Moshammer"** in large bold text with **"Version 0.1.0 (1)"** below it.

10. **Rotate.** Turn the phone to landscape left and landscape right, then back to portrait.
    Expected: the text stays centered and follows each orientation. Upside-down portrait is not supported (the UI stays put).

Report back: steps 1–10 ✅/❌, plus the iOS version from step 5.

> **7-day re-sign.** With a free Apple ID the signing profile expires after 7 days; the app then refuses to launch. Re-run `xtool dev` with the phone connected to re-sign and reinstall (app data is kept). Free accounts are also limited to 3 sideloaded apps per device.

---

## M1 — Renderer and SSH spike evaluation

Goal: judge libghostty-vt + the CoreText renderer on the real phone, with Claude Code inside Zellij. Report ✅/❌ per step plus the HUD numbers where a step says **HUD**.

**The app.** Connect screen → terminal. In the terminal: tap = keyboard; key bar above the keyboard (esc, tab, ctrl, alt, arrows, `/`, `:`, hide keyboard); **⋯** (top right) = Debug HUD, scroll mode, font, text size, Reconnect, Disconnect. A three-finger tap also toggles the HUD.

**HUD lines** (updated once a second): `fps` = frames actually redrawn · `ticks/s … late` = display-link callbacks and missed refreshes (late > 0 means the main thread did not keep up) · `ms/frame avg/max` = CoreText drawing time · `dirty rows/frame … drawn` = rows the engine changed / rows that had to be drawn (the rest came from the row cache) · `rx/tx` = bytes per second · `holds` = synchronized-output frames (mode 2026) · grid, cell size, font.

### A. Preparation (dev box)

1. **Install the app.** Phone connected by USB and unlocked:
   ```sh
   . ~/.local/share/swiftly/env.sh && xtool dev
   ```
   Expected: installs and launches; the connect screen "Moshammer" appears with sections Server, Authentication, Docker test server, Known hosts.

2. **Start the test server and find the LAN address.**
   ```sh
   podman-compose -f docker/compose.yml up -d
   hostname -I | awk '{print $1}'
   ```
   Expected: container `moshammer-testserver` is up; note the address (phone and dev box must be on the same Wi-Fi; if the firewall blocks it: `sudo firewall-cmd --add-port=2222/tcp`).

3. **Put the test card on the test server** (password `tester`). Paste the whole block:
   ```sh
   ssh -p 2222 -o StrictHostKeyChecking=accept-new tester@localhost 'cat > m1.sh' <<'CARD'
   printf 'ruler  |0123456789|\n'
   printf 'wide   |漢字かな形|  5 wide = 10 cells\n'
   printf 'emoji  |😀👨‍👩‍👧🇩🇪👍🏽✅|  5 emoji = 10 cells\n'
   printf 'comb   |éñüö̈ äöüßÄ|  10 cells\n'
   printf 'attrs  \033[1mbold\033[0m \033[2mfaint\033[0m \033[3mitalic\033[0m \033[4munder\033[0m \033[4:3mcurly\033[0m \033[21mdouble\033[0m \033[9mstrike\033[0m \033[7minverse\033[0m |\033[8mhidden\033[0m|\n'
   printf 'box    ┌──┬──┐ ╭──╮ ╔══╦══╗ ┏━━┳━━┓\n'
   printf '       │  │  │ │  │ ║  ║  ║ ┃  ┃  ┃\n'
   printf '       ├──┼──┤ │  │ ╠══╬══╣ ┣━━╋━━┫\n'
   printf '       └──┴──┘ ╰──╯ ╚══╩══╝ ┗━━┻━━┛\n'
   printf 'blocks ▁▂▃▄▅▆▇█ ▏▎▍▌▋▊▉█ ░▒▓█ ▖▗▘▙▚▛▜▝▞▟ ██\n'
   printf '       ████████ ████████ ████ (must join the row above without a gap)\n'
   printf 'color  '; i=0; while [ $i -lt 64 ]; do printf '\033[48;2;%d;%d;%dm \033[0m' $((255-i*4)) $((i<32?i*8:(63-i)*8)) $((i*4)); i=$((i+1)); done; echo
   CARD
   ```
   Expected: no error. (For part C, run the same block with your real server instead of `-p 2222 … tester@localhost`.)

### B. Docker test server (password login)

4. **Fill the form.** In "Docker test server" type the address from step 2 and tap **Use Docker test server**.
   Expected: host = that address, port 2222, user tester, method Password, password filled. Leave the startup command empty.

5. **Connect.** Tap **Connect**.
   Expected: iOS asks once for **local network** access → Allow. (If the first attempt then fails or times out, tap **Reconnect**.) Banner "Connecting…", then the **Unknown host** prompt.

6. **Host key prompt.**
   Expected: key type `ssh-ed25519`, fingerprint `SHA256:dU4aJhLX5XGCG7h9mlPTgrj4k2QGfCIq747AytYSnFA` (if the type is `ecdsa-sha2-nistp256`: `SHA256:VuyYj/zLzLzYc66G6Lz/+/8ofIVYcV3IglLU+C/55q0`). **Cancel** → banner "The host key was not trusted." with Reconnect. **Reconnect** → prompt again → **Trust**.

7. **Session.**
   Expected: banner disappears, a shell prompt appears, the keyboard comes up with the key bar on top. The last terminal row is fully visible **above the key bar** (not hidden behind it), and the first row is below the Dynamic Island.

8. **Typing.** Type `echo Hällo "quotes" -- it's ok` and Return. Then type `ls` followed by two spaces and Return.
   Expected: exactly what you typed: no autocorrect, no capital first letter, straight quotes, two hyphens stay two hyphens, umlaut works, two spaces do **not** become ". ".

9. **Test card.** `sh m1.sh`
   Expected: every line ending in `|` has its last `|` in the same column as the ruler's. Emoji are in colour and 2 cells wide, the family is one glyph, the flag is a flag. Attributes look right (curly/double underline may differ slightly; `hidden` is invisible between the bars). Box lines join without gaps, both sideways and between rows; rounded corners meet the lines. Blocks: even steps, no seams between the two block rows, three distinct shades. `color` is a smooth gradient without banding into few colours.

10. **Second connect.** ⋯ → Disconnect, then Connect again.
    Expected: no host key prompt this time (the key is remembered).

11. **Rotate** to landscape and back, with the keyboard visible, then with the keyboard hidden (keyboard-hide key on the key bar; tap the terminal to bring it back).
    Expected: text reflows to the new width each time, nothing is cut off at the notch side or under the keyboard, `stty size` shows plausible rows/columns after each change (compare with the HUD's grid line).

12. **Local scrollback.** ⋯ → Scroll → **Local scrollback**. Run `seq 1 500`, then drag a finger down and up on the terminal.
    Expected: older lines scroll into view following the finger; typing a key jumps back to the bottom. With ⋯ → Scroll → Wheel events, dragging in the plain shell shows a hint that the remote program does not report the mouse.

13. **Throughput (plain shell). HUD on.** Run `seq 1 200000`, then `base64 /dev/urandom | head -c 5000000`.
    Expected: output streams without the UI freezing; the keyboard stays responsive (Ctrl-C via **ctrl** then `c` stops it at once). **HUD:** fps, ticks/s + late, ms/frame avg/max, rx — for each of the two commands.

14. **Background.** Go to the Home Screen, wait 5 s, return.
    Expected: banner "The connection was closed because the app went to the background." with **Reconnect**; Reconnect gives a new shell.

15. **Host key mismatch** (optional, dev box):
    ```sh
    podman exec moshammer-testserver sh -c 'for t in ed25519 ecdsa; do rm -f /tmp/k /tmp/k.pub; ssh-keygen -q -t $t -N "" -f /tmp/k && cp /tmp/k /etc/ssh/ssh_host_${t}_key && cp /tmp/k.pub /etc/ssh/ssh_host_${t}_key.pub; done; pkill -HUP -x sshd'
    ```
    Connect again from the phone.
    Expected: a red **Host key mismatch** screen with the presented and the stored fingerprint and only a **Back** button — no way to connect anyway. Afterwards restore the server's fixed keys: `podman-compose -f docker/compose.yml down && podman-compose -f docker/compose.yml up -d`.

### C. Real server (app key, Zellij, Claude Code)

16. **Public key.** Connect screen → method **App key** → **Copy public key**. Get the line onto the server (e.g. paste it into a note or message you can open on the dev box) and append it to `~/.ssh/authorized_keys` there. Also put the test card on the server (step 3 with your server).
    Expected: the line starts with `ssh-ed25519 AAAA…` and ends with `moshammer-iphone`. If the screen shows "The app key is unavailable…" instead, report the message (Keychain problem) and use Password for the rest.

17. **Connect** with host, port, user of your server and startup command `zellij attach -c main`.
    Expected: host key prompt with your server's fingerprint (compare: `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server) → Trust → Zellij appears full-screen, no password asked.

18. **Zellij frames.** Look at pane frames, the tab bar and the status bar; open a second pane (`Ctrl-p` `n` via **ctrl** then `p`, then `n`).
    Expected: frames are continuous lines with clean corners, no gaps or doubled pixels between cells; tab/status bar separators (arrow shapes) fill the row height without seams. Run `sh m1.sh` inside a pane: same result as step 9.

19. **Scrolling in Zellij.** ⋯ → Scroll → Wheel events. Run `seq 1 500` in a pane, drag a finger down/up over it.
    Expected: the pane scrolls its own history, in the natural direction, without sending stray characters.

20. **Sticky modifiers.** Start `sleep 100`; tap **ctrl** (highlighted), then `c`.
    Expected: `^C`, sleep ends, **ctrl** is off again. Double-tap **ctrl**: it locks (solid, bordered) and stays on for several keys; one more tap turns it off. **alt** then `b` / `f` on a command line moves by words.

21. **Arrows in full-screen programs.** `seq 1 300 | less`: arrows ↓ ↑ on the key bar scroll; `q` quits. `vim` (or `vi`): arrows move the cursor in normal mode, **esc** leaves insert mode, `:q!` via the `:` key.
    Expected: arrows never insert letters like `A`/`B` (application cursor mode works). The block cursor shows the character under it in inverse.

22. **Keyboard show/hide in Zellij.** Hide the keyboard with the key bar's rightmost key, tap the terminal to show it again; repeat twice.
    Expected: Zellij redraws to the new height each time within a moment, no leftover rows or stale frame lines.

23. **Claude Code — streaming.** In a Zellij pane start `claude` and ask for a long answer (e.g. "Explain the SSH protocol in 60 lines with a code example"). **HUD on.**
    Expected: text streams smoothly; no flicker, no half-drawn frames, no tearing between the answer and the input box. The spinner/status line animates steadily without the screen jumping. **HUD while streaming:** fps, ticks/s + late, ms/frame avg/max, dirty rows/frame + drawn, rx, holds (does `holds` count up while Claude Code draws? That shows synchronized output is in use).

24. **Claude Code — UI details.** Look at the input box (rounded frame), the `⏺`/`⎿` markers, bold/dim text, diff colours (ask it to show a small diff), and any emoji it prints.
    Expected: symbols are present (no boxes with question marks — list any missing ones), the frame is closed at all four corners, colours look right (compare with your desktop terminal).

25. **Throughput in Zellij. HUD on.** In a shell pane: `seq 1 200000`, then `cat` a big text file (e.g. `find / -xdev 2>/dev/null | head -200000 > /tmp/big.txt; cat /tmp/big.txt`).
    Expected: stays responsive, Ctrl-C works immediately. **HUD:** fps, ticks/s + late, ms/frame avg/max, rx — for each command.

26. **Font comparison.** ⋯ → Font → Menlo, then back to SF Mono; ⋯ → Larger text / Smaller text.
    Expected: the grid re-fits each time (Zellij redraws), no leftover artefacts. Say which font and size reads best, and whether text looks sharp (not blurry or too thin/bold).

27. **Idle behaviour. HUD on.** Leave a shell prompt alone for 10 s.
    Expected: the HUD shows `fps 0 (idle)` (the display link sleeps). Typing wakes it instantly, with no visible lag on the first character.

28. **Ten minutes of normal use** with Claude Code in Zellij (the screen stays on while the terminal is open).
    Expected: no crash, no hangs, input never lags behind. Note the battery percentage before and after, and whether the phone gets noticeably warm.

**Report back:** ✅/❌ per step; HUD numbers for steps 13, 23, 25, 27; missing glyphs from step 24; preferred font/size from step 26; battery drop and heat from step 28; anything that flickered, tore, or misaligned (a screenshot helps).

---

## M2 — Profiles, keys, host keys, lock

Goal: host profiles from `config.toml`, the Keys screen with both key types, password sign-in, host key screens, and the app lock. Report ✅/❌ per step. Dev box = `192.0.2.10` (also the address of the docker test server, port 2222).

**The app now.** Home = list of hosts (tap = connect; swipe left = Edit / Duplicate / Delete). Top left: ⚙ Settings and 🔑 Keys; top right: **+**. The terminal screen is the one from M1 (⋯ menu, HUD, key bar).

### A. Install, first launch, migration

1. **Start the test server and install.** Phone on USB, unlocked:
   ```sh
   podman-compose -f docker/compose.yml up -d
   . ~/.local/share/swiftly/env.sh && xtool dev
   ```
   Expected: the app installs over the M1 build (do not delete the old app first: the Keychain key and the known hosts must survive).

2. **Lock on launch.** Open the app.
   Expected: a plain cover ("Moshammer", lock symbol, **Unlock**) and at once the Face ID prompt (the first time iOS asks whether Moshammer may use Face ID → Allow). After Face ID the home screen appears. Nothing of the app is visible before that.

3. **Migrated profile.**
   Expected: one host is listed, named after the host you last used in the M1 spike, with the right `user@host:port`, badge **SSH**, and "Key: moshammer-iphone" (or "Password" if the spike was in password mode). If the list is empty instead, note that and add the dev box by hand in step 6.

4. **The spike key survived.** 🔑 Keys.
   Expected: `moshammer-iphone`, Ed25519, with the same fingerprint as before (compare with the line in the server's `~/.ssh/authorized_keys`: `ssh-keygen -lf ~/.ssh/authorized_keys` on the dev box lists it) and its original creation date.

5. **It still logs in.** Back, tap the migrated host (if it is the dev box; otherwise do this after step 6).
   Expected: no host key prompt (known since M1), no password prompt, the session opens as in M1. ⋯ → Disconnect.

### B. Profiles

6. **Dev box profile.** **+** → Name `Dev box`, Host `192.0.2.10`, Port `22`, User `alice`. Watch the Id field while typing the name.
   Expected: Id becomes `dev-box`; the startup command shows `zellij attach -c dev-box`. Sign in with: `moshammer-iphone`. **Save** → back on the list with the new row. (If step 3 already made a dev box profile, still create this one, or edit that one instead.)

7. **Validation.** **+** → leave Host and User empty, Port `99999` → **Save**.
   Expected: not saved; red messages under Host ("must not be empty"), Port ("99999 is not a valid port; use 1–65535") and User. Go back without saving.

8. **Docker profile.** **+** → Name `Docker`, Host `192.0.2.10`, Port `2222`, User `tester`, Sign in with **Password**, startup command: tap **Clear (plain shell)**. Save.
   Expected: listed with "Password".

9. **Duplicate, edit, delete.** Swipe left on `Docker` → **Duplicate**. Swipe left on `Docker copy` → **Edit** → change the name to `Docker 2` → Save. Swipe left on `Docker 2` → **Delete** → confirm.
   Expected: `Docker copy` appears with id `docker-copy` (visible in the editor, not editable); the rename shows in the list; after the delete it is gone.

10. **Mosh is announced, not broken.** Edit `Docker` → Transport **Mosh** → Save, tap the host.
    Expected: the editor shows "Mosh arrives in a later build"; tapping the host shows an alert with the same message and does not open a terminal. Set the transport back to SSH.

11. **Zellij default.** Tap `Dev box`.
    Expected: Zellij opens (session `dev-box`, created if new) without typing anything. Detach (`Ctrl-o` `d` via **ctrl**): the banner says the remote session ended. Close.

### C. Password sign-in

12. **Without saving.** Tap `Docker`.
    Expected: host key prompt only if this host:port is new (see step 20), then a **Password** prompt for `tester@192.0.2.10:2222` with "Save in Keychain" off. Enter `tester` → Sign in → shell. ⋯ → Reconnect: connects again **without** asking (remembered for this screen only). ⋯ → Disconnect, tap `Docker` again: it asks again.

13. **Wrong password.** At the prompt enter `wrong`.
    Expected: banner "Authentication failed." with Reconnect; Reconnect asks again.

14. **Saving.** At the prompt enter `tester`, switch **Save in Keychain** on, Sign in. Disconnect, tap `Docker` again.
    Expected: connects without a prompt. Swipe → Edit: the Connection section says a password is saved and offers **Forget saved password**; tap it → the button disappears; the next connect asks again.

15. **Cancel.** At the prompt tap **Cancel**.
    Expected: banner "Authentication failed.", no crash, Close returns home.

### D. Keys

16. **Secure Enclave key.** 🔑 → **Generate Secure Enclave key (P-256)** → name `moshammer-enclave` → Generate. Open it.
    Expected: type "ECDSA P-256 · Secure Enclave", a public key line starting with `ecdsa-sha2-nistp256 AAAA…` and ending with the name. (If the button is greyed out with "no Secure Enclave", report it.)

17. **Authorize it.** **Copy public key** / **Share public key…** and get the line to the dev box (a note or message you can open there). On the dev box, with the line in place of `<line>`:
    ```sh
    echo '<line>' >> ~/.ssh/authorized_keys                                          # dev box itself
    echo '<line>' | ssh -p 2222 tester@localhost 'cat >> ~/.ssh/authorized_keys'      # docker (password tester)
    ```
    Expected: no errors. (The docker entry is lost on `podman-compose down`.)

18. **Log in with the enclave key.** Edit `Docker` → Sign in with `moshammer-enclave` → Save → tap it. Then the same for `Dev box`.
    Expected: both connect without a password prompt and without any extra Face ID prompt (the key has no per-use biometric check). Afterwards set `Dev box` back to whichever key you prefer.

19. **Key refused → password fallback.** 🔑 → **Generate Ed25519 key** → name `unknown-key`. Edit `Docker` → Sign in with `unknown-key` → Save → connect.
    Expected: a Password prompt saying the server did not accept the SSH key; `tester` signs in.

20. **Import with passphrase.** On the dev box:
    ```sh
    ssh-keygen -t ed25519 -N 'm2-passphrase' -C m2-import -f /tmp/m2_import
    ssh -p 2222 tester@localhost 'cat >> ~/.ssh/authorized_keys' < /tmp/m2_import.pub
    mkdir -p /tmp/m2key && cp /tmp/m2_import /tmp/m2key/m2_import.txt && (cd /tmp/m2key && python3 -m http.server 8765)
    ```
    On the phone open `http://192.0.2.10:8765/m2_import.txt` in Safari. Either select all + copy, or Share → **Save to Files**. In the app: 🔑 → **Import OpenSSH private key…** → **Paste from clipboard** or **Choose file…**.
    Expected: "OpenSSH key, passphrase protected" and a Passphrase field. Wrong passphrase → "Wrong passphrase." Right passphrase (`m2-passphrase`) → the sheet closes and `m2-import` (Ed25519) is listed. Set `Docker` to this key → connects without a password. Then stop the web server (Ctrl-C) and `rm -r /tmp/m2key /tmp/m2_import*`.

21. **Import errors.** Import again with the clipboard holding (a) some ordinary text, (b) an RSA key: `ssh-keygen -t rsa -N '' -f /tmp/m2_rsa` and serve/copy it the same way.
    Expected: (a) "This is not an OpenSSH private key…", Import disabled. (b) "RSA keys are not supported…". Nothing is added.

22. **Rename and delete.** Open `unknown-key` → **Rename…** → `temp-key` → then **Delete key…** → confirm. Make sure `Docker` uses `m2-import`, open `m2-import` → **Delete key…**.
    Expected: the rename shows in the list and the first delete just removes the key. The second confirmation names `Docker` ("Used by: Docker. These hosts switch to password sign-in."); after deleting, `Docker` shows "Password".

### E. Host keys

23. **Trust on first use.** Settings → **Known hosts**: swipe left on `192.0.2.10:2222` → Delete → confirm. Connect to `Docker`.
    Expected: before deleting, the list shows host:port, key type, SHA256 fingerprint and "First seen …" (hosts trusted by the M1 build show "not recorded"). On connect: **Unknown host** with `ssh-ed25519` and `SHA256:dU4aJhLX5XGCG7h9mlPTgrj4k2QGfCIq747AytYSnFA`. Cancel → "The host key was not trusted." Reconnect → Trust → connects; Known hosts lists it again with today's date.

24. **Mismatch.** On the dev box swap the container's host keys:
    ```sh
    podman exec moshammer-testserver sh -c 'for t in ed25519 ecdsa; do rm -f /tmp/k /tmp/k.pub; ssh-keygen -q -t $t -N "" -f /tmp/k && cp /tmp/k /etc/ssh/ssh_host_${t}_key && cp /tmp/k.pub /etc/ssh/ssh_host_${t}_key.pub; done; pkill -HUP -x sshd'
    ```
    Connect to `Docker`.
    Expected: a full red **Host key mismatch** screen: the expected (stored) fingerprint, the presented one, an explanation, and only **Close**. No password prompt appeared before it. There is no way to connect from this screen.

25. **Deliberate accept.** Close → Settings → Known hosts → delete `192.0.2.10:2222` → connect.
    Expected: the Unknown host prompt with the new fingerprint; Trust connects. Afterwards restore the fixed keys (`podman-compose -f docker/compose.yml down && podman-compose -f docker/compose.yml up -d`), delete the entry once more and trust the original fingerprint from step 23. (Re-authorize the phone keys in the container if you still need them: step 17.)

### F. App lock

26. **Timeout.** Settings → App lock: **Lock the app** on, **After 1 minute**. Go to the Home Screen, return within 30 s; then leave for more than a minute and return.
    Expected: first return: no prompt. Second return: cover + Face ID prompt; after Face ID you are where you left off.

27. **Immediately, cancel, passcode.** Set **Immediately**. Leave and return; cancel the Face ID prompt (or look away until it fails).
    Expected: the cover stays with **Unlock**; no prompt loop. Unlock → prompt again; failing Face ID twice offers the passcode, which also unlocks.

28. **App switcher snapshot.** Open a terminal with visible text, swipe up to the app switcher and look at Moshammer's card; also pull down Notification Centre over the app and come back.
    Expected: the card shows the plain cover, never terminal text. Returning from the switcher or Notification Centre **without** having left the app does not ask for Face ID (only a real trip to the background counts).

29. **Lock and terminal.** With **Immediately** set and a terminal open, go Home and return.
    Expected: cover + Face ID; no keyboard is usable over the cover. After unlocking, the terminal shows the M1 banner "closed because the app went to the background" (that is still the M1 lifecycle, not the lock) → Reconnect works. Tap the terminal to bring the keyboard back.

30. **Sheets are covered.** Open 🔑 → Import… (the sheet), go Home and return with **Immediately** set.
    Expected: the cover hides the sheet too; after unlocking, the sheet is still there.

31. **Off.** Settings → **Lock the app** off. Leave and return; force-quit and relaunch.
    Expected: no prompts; the switcher card is still the plain cover. Turn the lock on again afterwards.

### G. Config file

32. **Visible in Files.** Settings → **Reveal in Files** (or open the Files app → On My iPhone → Moshammer).
    Expected: the Files app opens in the app's folder, with `config.toml` (and `config.toml.bak` after the saves above). If iOS refuses the link, an alert "Files did not open" names the way by hand; report that. With the TestFlight app and an `xtool dev` build both installed, Files shows two Moshammer folders, one per app.

33. **Hand edit.** In Files, long-press `config.toml` → open/edit it (e.g. with a text editor app, or copy it to the dev box, edit, copy back). Change `name = "Docker"` to `name = "Docker (edited)"` and add a comment line `# my comment` somewhere. Return to Moshammer.
    Expected: the list shows "Docker (edited)" (after returning to the app, or after relaunch).

34. **Comment warning.** Edit any profile and Save.
    Expected: an alert "Comments will be lost" with Save / Cancel. Cancel → nothing changes, the editor stays open. Save again → Save → written; `config.toml.bak` holds the version with the comment, and the next save does not warn.

35. **Broken file.** Edit `config.toml` again: change a port to `port = "abc"` and add a line `[[[x]]`. Relaunch the app (or return to it).
    Expected: after unlocking, "The config file could not be loaded" with line and column of the syntax error. Remove the `[[[x]]` line, **Retry**: now a list of issues, one of them `profiles[N].port` "must be an integer, found string". **Open defaults (file untouched)** → empty host list with an orange note; adding a host there shows "Not saved". Check in Files that `config.toml` is still your broken file. Fix the port, then **Retry loading config.toml** → your hosts are back.

**Report back:** ✅/❌ per step; for ❌ what you saw. Especially: step 3 (migration), 4–5 (old key), 16–18 (Secure Enclave), 28–30 (cover behaviour), 32 (Files).

---

## M3/M4 — Key bar, gestures, scrolling, links

Goal: the configurable key bar (always visible), gestures and scroll modes from the profile, tappable links, paste. Report ✅/❌ per step; for ❌ what you saw. Hosts as in M2: `Docker` (test container, `192.0.2.10:2222`) and `Dev box` (Zellij + Claude Code). Design notes: `docs/decisions/0009-m3-m4-input-choices.md`.

**What changed on the terminal screen.** The key bar is no longer part of the keyboard: it is its own strip that sits on top of the keyboard, and at the bottom of the screen when the keyboard is hidden. Keys now fire when you lift the finger (so the bar can be scrolled sideways). At its right edge: a page button (`1/2`) and a keyboard show/hide button. The terminal uses the profile's theme colours (Dracula by default, so the background is a little lighter than before).

### A. Install and prepare

1. **Install.** Phone on USB, unlocked:
   ```sh
   podman-compose -f docker/compose.yml up -d
   . ~/.local/share/swiftly/env.sh && xtool dev
   ```
   Expected: installs over the M2 build; hosts, keys and known hosts are still there.

2. **Two test profiles.** Make sure `Docker` has **Startup command** empty (plain shell). Duplicate it as `Docker Zellij` with startup command `zellij attach -c m34`. Leave `Dev box` as it is (Zellij).
   Expected: three hosts in the list.

### B. Key bar: always visible, never overlapping

3. **Keyboard up, portrait.** Connect to `Docker`.
   Expected: the keyboard comes up; directly above it a dark strip with `Esc Tab Ctrl Alt : / ← ↑ …`, at its right end `1/2` and a keyboard symbol. About 8 keys are visible; the rest is reached by dragging the strip sideways. The shell prompt's last row is fully visible directly above the strip: no gap of background colour taller than one text row, nothing hidden behind the strip.

4. **Keyboard down.** Tap the keyboard symbol at the right end of the strip.
   Expected: the keyboard slides away and the strip moves with it to the bottom of the screen, just above the home indicator; the strip's dark background continues down to the screen edge. The terminal grows (run `stty size` before and after: more rows after). The symbol changes to a plain keyboard. Tap it again: the keyboard returns and the strip rides up with it. The strip never disappears or jumps during the animation (report any flicker).

5. **Fill the screen.** With the keyboard down run `seq 1 200`, then bring the keyboard up.
   Expected: both times the last line (`200` and the prompt) is completely visible just above the strip.

6. **Landscape.** Rotate the phone, keyboard up, then keyboard down; rotate back.
   Expected: the strip is a little lower (44 pt), spans the width but its keys stay clear of the notch/Dynamic Island side; the terminal re-fits (`stty size`), the last row is never covered; no leftover gap after rotating back. In landscape with the keyboard up only a few rows remain: that is expected.

7. **Keys work with the keyboard hidden.** Keyboard down, type `ls` first (keyboard up), hide it, then press `↑` on the strip.
   Expected: the previous command appears although no keyboard is showing. A tap on the terminal brings the keyboard back.

### C. Preset keys ("Claude Code + Zellij")

8. **Esc.** `vi` → `i` → type `abc` → **Esc** → `:q!` + Return (the `:` from the strip).
   Expected: Esc leaves insert mode (`:q!` appears in the command line, not in the text), vi quits.

9. **Tab.** Type `ec` then **Tab**.
   Expected: the shell completes (`echo`) or lists candidates.

10. **Ctrl one-shot.** Run `sleep 100`. Tap **Ctrl** once, then type `c`.
    Expected: Ctrl turns translucent blue after the tap; `sleep` is interrupted; Ctrl goes back to grey by itself. Then tap **Ctrl**, wait a second, tap it again: it turns off without sending anything.

11. **Ctrl lock.** Double-tap **Ctrl** quickly.
    Expected: solid blue with a white border. Run `cat`, type `c` → interrupted; run `cat` again, type `d` → ends (EOF). Ctrl is still solid. Tap it once → off (grey). (Careful: while locked every letter is a control character.)

12. **Alt.** At the prompt type `one two three`, tap **Alt**, then press the keyboard's ⌫.
    Expected: the whole word `three` is deleted (Alt+Backspace); Alt turns off again.

13. **Arrows and repeat.** Type a long line, then tap `←` a few times; then hold `←`.
    Expected: each tap moves one character. Holding: after about half a second the cursor runs left steadily and stops the moment you lift. `↑`/`↓` walk the history. While a key repeats, a slightly drifting finger does not scroll the strip.

14. **Scrolling the strip does not type.** Put a finger on `:` and drag the strip sideways.
    Expected: the strip scrolls, no `:` is typed. A plain tap on `:` or `/` types it.

15. **Haptics.** Tap a few keys.
    Expected: a light tick per key (needs System Haptics on, Silent mode may mute it: say what you feel).

16. **Paste, single line.** Copy `echo pasted` somewhere (Notes), then tap the paste key on the strip (a clipboard symbol, or the text `Paste` if your `config.toml` is from the M2 build).
    Expected: iOS may ask "Allow Paste" once; then `echo pasted` appears at the prompt, not executed.

17. **Paste, several lines.** Copy three lines, e.g. `echo a` / `echo b` / `echo c`. Tap paste.
    Expected: an alert "Paste 3 lines?" with the size but not the text. **Cancel** → nothing arrives. Again → **Paste** → the three commands run in the plain shell. In `vi` insert mode (bracketed paste) the same paste inserts three lines without running anything. With an empty clipboard: a toast "The clipboard has no text."

18. **Mic and second page.** Tap the microphone key; then tap `1/2`.
    Expected: mic → a toast "Voice input arrives in a later build." `1/2` → the strip shows `Scroll PgUp PgDn New tab Sessions ^C DE/EN` stretched across the width and the button reads `2/2`. **^C** interrupts a `sleep 100`. **Sessions** and **DE/EN** show "later build" toasts. `2/2` → back to page 1.

19. **Zellij keys.** Connect to `Docker Zellij`. Page 2 → **New tab** twice. Page 1 → **◀ Tab** and **Tab ▶**.
    Expected: Zellij's tab bar shows three tabs; ◀/▶ move the highlighted tab left/right, and Zellij is back in normal mode afterwards (typing reaches the shell). Page 2: **Scroll** enters Zellij's scroll mode (status bar changes), **PgUp**/**PgDn** page, **Scroll** again leaves.

20. **/clear⏎ in Claude Code.** Connect to `Dev box`, start `claude`, send a short prompt, then tap **/clear⏎**.
    Expected: `/clear` is entered and executed in one tap; the conversation is cleared.

21. **Umlauts and no "clever" keyboard.** Type `echo "Grüße -- ok" 'x'`.
    Expected: exactly that arrives: straight quotes, two hyphens, no capitalised first letter, no autocorrect bar suggestions being applied.

22. **Add a button by hand.** Files app → On My iPhone → Moshammer → edit `config.toml`: in the first `buttons = [` list of `[[keybars]]` add a line
    ```toml
      { label = "Top", symbol = "chart.bar", action = { text = "top", enter = true } },
    ```
    Save, force-quit Moshammer, relaunch, connect to `Docker`.
    Expected: a new key with a bar-chart symbol at that position; tapping it runs `top` (quit with `q`). With `symbol = "no.such.symbol"` instead, the key shows the text `Top`. With a typo such as `action = { key = "escape" }` the app shows the config error screen naming `keybars[0].pages[0].buttons[N].action.key` (fix the file, Retry).

23. **📱 PLAN M3: a whole Claude Code session.** On `Dev box`, work with Claude Code for a few minutes using only the soft keyboard and the strip: write a prompt, answer a permission question with the arrows + Return, interrupt with **Esc**, `/clear⏎`, switch Zellij tabs, paste a snippet.
    Expected: nothing needed that the strip or keyboard could not do. Report what was awkward or missing (a key you wanted, keys too narrow, order).

### D. Gestures and scrolling

24. **Wheel scrolling in Zellij.** `Docker Zellij`: run `seq 1 500`. Drag down slowly, then flick.
    Expected: Zellij scrolls its own scrollback, following the finger; after a flick it keeps going and slows down; touching the screen stops it at once. ⋯ menu shows Scroll › Wheel events.

25. **Local scrollback + indicator.** `Docker` (plain shell): ⋯ → Scroll → **Local scrollback**. `seq 1 500`, drag down.
    Expected: older lines scroll in, the text follows the finger row by row, momentum after a flick. While scrolled up a blue chip "↓ n lines" sits at the bottom right. Tap the chip → back at the prompt, chip gone. Scroll up again and type a letter (or tap a strip key) → jumps to the bottom by itself. Scroll up, then let output arrive (start `sleep 3; echo done` before scrolling) → the view stays where it is (say if it jumps), the chip's number may grow.

26. **Wheel unavailable.** `Docker` plain shell, ⋯ → Scroll → Wheel events, drag vertically.
    Expected: nothing scrolls and a toast says the remote program does not report the mouse. No automatic mode switch.

27. **Scroll keys.** In `config.toml` add to the `Docker` profile:
    ```toml
    [profiles.scroll]
    mode = "keys"
    pixels_per_step = 80.0
    up = { key = "page_up" }
    down = { key = "page_down" }
    ```
    (replace an existing `[profiles.scroll]` block of that profile). Relaunch, connect, run `man bash`, drag down and up.
    Expected: `man` pages back/forward one page per ~80 pt of finger travel. The ⋯ › Scroll picker now also offers "Scroll keys (profile)" and has it selected. Remove the block again afterwards if you like.

28. **Swipe = Zellij tabs.** `Docker Zellij` with three tabs: swipe left, then right, in the middle of the terminal; also a short quick flick.
    Expected: swipe left → next tab, swipe right → previous tab, once per swipe. A slow drag of less than about 60 pt that is not a flick does nothing. Dragging sideways and back to the start before lifting does nothing.

29. **Direction lock.** In Zellij with scrollback: start a vertical drag and then wander sideways while still down; then start a horizontal drag and wander up/down; then drag diagonally (45°) a few times.
    Expected: a drag that started vertically only ever scrolls (no tab switch at the end); one that started horizontally never scrolls; a diagonal one picks one of the two after ~30 pt and sticks to it. Report accidental tab switches while scrolling, or scrolling while swiping.

30. **Two-finger swipe / tap, three-finger tap.** Swipe left with two fingers; scroll with two fingers; tap with three fingers.
    Expected: two-finger horizontal swipe → toast "Switching between live connections arrives in a later build." Two-finger vertical drag scrolls like one finger. Three-finger tap toggles the debug HUD (and nothing else happens).

31. **Tap, long press, double tap per map.** Hide the keyboard, tap the terminal → keyboard returns. Then in `config.toml`, in `[[gesture_maps]]` `default`, add
    ```toml
    long_press = "paste"
    double_tap = { key = "esc" }
    two_finger_tap = { text = "two\n" }
    ```
    relaunch and connect to `Docker`. Long-press an empty area (about half a second, finger still down; since 2026-11-11 a long press on *text* selects the word instead, see "Text selection and copy"); double-tap in `vi` insert mode; tap with two fingers.
    Expected: long press → a short buzz and the paste flow of steps 16/17 starts while the finger is still down. Double tap → Esc (vi leaves insert mode). Two-finger tap → `two` + new line. With `double_tap` configured a single tap still shows the keyboard, about a third of a second later than before.

32. **Edges.** Portrait: scroll starting near the top of the terminal; go home with the bottom swipe. Landscape: pull down from the very top edge.
    Expected: portrait behaves as in any app (Notification/Control Centre from the status bar, home with one swipe). Landscape: the first pull from the top edge only shows a small grabber and the terminal scrolls instead; a second pull opens it.

### E. Links

33. **Plain URL.** `Docker`: `echo https://example.com` and tap the URL.
    Expected: an in-app Safari sheet opens example.com directly, no question. **Done/✕** returns to the terminal with the session alive and the keyboard back. Tapping next to the URL (on `echo`) only focuses the keyboard. A tap slightly above or below the text row still hits the link (say if it is too generous or too strict).

34. **Wrapped URL.** `echo https://example.com/a/very/long/path/that/keeps/going/and/going/until/it/wraps/around/the/line?x=1` and tap the part on the *second* row.
    Expected: Safari opens the complete URL (check the address).

35. **OSC 8, text = target.** `printf '\e]8;;https://example.com\e\\https://example.com\e]8;;\e\\\n'` and tap.
    Expected: opens directly.

36. **OSC 8, different text (phishing guard).** `printf '\e]8;;https://example.org/login\e\\https://example.com\e]8;;\e\\\n'` and tap; also `printf '\e]8;;https://example.org\e\\click here\e]8;;\e\\\n'`.
    Expected: an alert "Open this link?" showing the text on screen and, separately, the real target `https://example.org/…`, with **Cancel / Copy URL / Open**. Open → Safari with example.org. Cancel → nothing.

37. **Refused schemes.** `printf '\e]8;;javascript:alert(1)\e\\tap me\e]8;;\e\\\n'` and tap; `echo file:///etc/passwd` and tap; `echo ssh://example.com` and tap.
    Expected: each time an alert "Link not opened" with the reason and the URL, offering only **Copy URL** and **Close**. Nothing is ever opened.

38. **Long-press menu.** Long-press the URL of step 33; then the `javascript:` link of step 37.
    Expected: a sheet with the full URL and **Open / Copy / Cancel**; Copy → toast "Link copied" (paste it somewhere to check). For the `javascript:` link the sheet has no Open.

39. **Other open modes.** In `config.toml` set `link_open_mode = "copy"` under `[app]`, relaunch, tap a URL; then `"system"`.
    Expected: `copy` → toast "Link copied", nothing opens. `system` → Safari (the app) opens; on returning, the terminal shows the "closed because the app went to the background" banner (M1 lifecycle until M5) → Reconnect. Set it back to `"in_app"`.

40. **mailto.** `echo mailto:someone@example.com` and tap.
    Expected: Mail (or the default mail app) opens with a draft; same background note as step 39.

### F. Feel (subjective; names are the tunables)

Please say for each whether it should be shorter/longer, lower/higher:

| What | Now | Tunable |
|---|---|---|
| Finger travel before anything is decided | 10 pt | `GestureThresholds.movementSlop` |
| Swipe distance for a tab switch | 60 pt | `GestureThresholds.swipeMinDistance` |
| Quick flick counts from | 30 pt at 500 pt/s | `flickMinDistance`, `flickMinVelocity` |
| Angles: horizontal up to / vertical from | 30° / 50° | `horizontalMaxAngle`, `verticalMinAngle` |
| Ambiguous diagonal decided after | 30 pt | `forcedLockDistance` |
| Long press | 0.5 s | `GestureThresholds.longPressDuration` |
| Double tap window (= single-tap delay when `double_tap` is set) | 0.35 s | `GestureThresholds.doubleTapInterval` |
| Momentum length | rate 0.998/ms, starts above 120 pt/s, stops below 25 pt/s | `MomentumScroller.Configuration.decelerationRate`, `startVelocity`, `stopVelocity` |
| Scroll step in wheel/keys mode | 20 pt per step (profile) | `pixels_per_step`, `acceleration` in `[profiles.scroll]` |
| Key repeat | starts after 0.4 s, every 0.06 s | `KeyBarView.repeatDelay`, `repeatInterval` |
| Sticky modifier double tap | 0.35 s | `InputController.defaultModifierDoubleTapInterval` |
| Key size | row 48 pt (44 landscape), min width 32 pt, 6 pt side padding | `KeyBarView.contentHeight`, `KeyBarLayout` |

**Report back:** ✅/❌ per step. Most uncertain without a device, so please look closely: steps 3–6 (strip position with keyboard up/down/rotation, no gap, no overlap), 4 (animation), 14 (keys firing on release feels right?), 25 (scrollback stays put on output), 28–29 (accidental swipes), 32 (edges), 33 (Safari sheet and keyboard coming back).

## M5/M7 — Sessions, lifecycle, clipboard

Goal: several live sessions with a switcher, sessions that survive the app being in the background, Zellij session picker, OSC 52 copy. Report ✅/❌ per step; for ❌ what you saw. **📱 gate** marks the steps docs/history/PLAN.md waits for. Hosts as before: `Docker` (plain shell, password), `Docker Zellij` (`zellij attach -c m34`), `Dev box` (Zellij). Design notes: `docs/decisions/0010-sessions-lifecycle.md`.

**What changed.** Connections are no longer closed when the app goes to the background. Sessions stay open until you close them (⋯ › **Close session**); **Hosts** in the ⋯ menu goes back to the host list with the sessions still running, where they appear under **Live sessions**. Instead of the banner there is a small **state chip** at the top of the terminal ("Reconnecting…", "Offline — retry in 5 s", …) and the last screen stays visible, dimmed. ⋯ › **Sessions…** opens the session drawer.

### A. Install

1. **Install.** `podman-compose -f docker/compose.yml up -d`, then `. ~/.local/share/swiftly/env.sh && xtool dev`.
   Expected: installs over the M3/M4 build; hosts, keys and known hosts are still there.

### B. Three sessions and switching

2. **First session.** Tap `Dev box`.
   Expected: chip "Connecting…", then Zellij, keyboard up, no chip.

3. **Second session, another profile.** ⋯ › **Hosts** → tap `Docker` (enter `tester`, do not save).
   Expected: the host list shows **Live sessions** with `1. Dev box` (green dot, "Connected · …"). After the tap: the Docker shell. `Dev box` keeps running.

4. **Third session via the Zellij picker.** ⋯ › **Sessions…** → under **New session**, tap the grid symbol next to `Dev box` → the list shows your Zellij sessions on the dev box with "created … ago" → type `m5 test` under **New Zellij session** → **Create and attach**.
   Expected: a third session, a fresh Zellij session. In it, `zellij list-sessions` (or the Zellij session manager) shows `m5 test`. The drawer listed three entries before you left it: `1. Dev box`, `2. Docker`, `3. Dev box · m5 test`.

5. **Switch via the drawer and the menu.** ⋯ › **Sessions…** → tap `1. Dev box`. Then ⋯ → tap `Docker` directly in the menu.
   Expected: the switch is instant, the screen is complete at once (no half-drawn frame, no leftovers of the other session), key bar and colours are those of the session's profile, the keyboard stays as it was (up stays up, hidden stays hidden).

6. **Key bar and gestures.** Key bar page 2 → **Sessions** → the drawer opens; close it (Done or swipe down). Two-finger swipe left, three times; then right.
   Expected: after the drawer closes the keyboard is back if it was up. Each swipe goes to the next / previous session, wrapping around, with a toast like "2/3 · Docker".

7. **State kept per session.** In `Docker` run `seq 1 300`, ⋯ › Scroll › Local scrollback, scroll up a page. Tap Ctrl on the key bar (one-shot highlighted). Switch to another session and back.
   Expected: `Docker` is still scrolled up with the "↓ n lines" chip, Ctrl still highlighted; the other session had neither.

8. **Activity badge.** In `Docker`: `sleep 5; echo done` then switch to `Dev box` at once. Wait 6 s. Then in `Docker`: `sleep 5; printf '\a'` and switch away again.
   Expected: after about 5 s an orange dot appears on the ⋯ button; the drawer shows an orange dot on `Docker` (first case) and a bell symbol (second case). No sound. Opening `Docker` clears it.

9. **Same profile twice.** ⋯ › Hosts → tap `Dev box`.
   Expected: a dialog "“Dev box” has a live session": **Switch to it** / **Open another** / Cancel. Switch to it → session 1. Repeat with Open another → a fourth session that shows the same Zellij session as session 1 (type in one, see it in the other). Close the fourth (⋯ › Close session).

10. **Close.** In the drawer or on the host list, swipe a session left → Close. Close the active one with ⋯ › Close session.
    Expected: the neighbour comes on screen; after the last one the host list. Open the three sessions of steps 2–4 again for the next part (step 4: pick `m5 test` under **Attach** this time).

### C. Zellij session picker

11. **From the host list.** Swipe `Dev box` to the right (or long-press) → **Zellij sessions…**.
    Expected: "Asking …", then the list. Tap **Cancel**.

12. **Names.** In the picker try to create `a/b`, `-x`, and a name with a space and an apostrophe, e.g. `it's mine`.
    Expected: the first two are refused with a reason under the field. The third opens; `zellij list-sessions` on the dev box shows exactly `it's mine`. Clean up on the dev box: `zellij delete-session --force "it's mine"` and `zellij delete-session --force "m5 test"` when you are done with this checklist.

13. **No sessions / no zellij.** Picker for `Docker` (enter the password when asked) while the container has no Zellij session; then on the dev box `podman exec moshammer-testserver mv /usr/bin/zellij /usr/bin/zellij.off`, refresh (↻), and move it back.
    Expected: "No Zellij sessions on this host yet." with the create field; then "zellij was not found on …". (Adjust the path if `which zellij` in the container says otherwise.)

### D. Background and return

14. **30 seconds.** Three sessions open, `Dev box` on screen. Go to the home screen of the phone for 30 s, come back (Face ID if your lock timeout asks for it).
    Expected: all three usable. Either nothing visible happened (connections survived) or a short "Reconnecting…" chip with the old screen dimmed, then Zellij repainted.

15. **2 minutes.** Same, 2 minutes, phone locked meanwhile.
    Expected: as 14. Please note what the chip showed and for how long.

16. **📱 gate — 10 minutes.** Same, 10 minutes with the phone locked. Come back, unlock.
    Expected: the session on screen is usable **within a few seconds** (chip "Reconnecting…", then gone; Zellij shows what was there). Switch to the other two: both connected or reconnecting and usable within seconds; `Docker` (plain shell) shows the chip "New shell — the previous one ended" once. No password prompt for `Docker` (the typed password is remembered until the app ends). Report the time from unlock to usable.

17. **Lock ordering.** With `lock_timeout_seconds` at its default, repeat step 15 and watch closely when coming back.
    Expected: the lock cover with Face ID comes first; nothing of the terminal and no prompt is visible above it; after unlocking the sessions are already connected or just finishing.

18. **Killed by iOS (if it happens).** If after a long pause the app starts from its launch screen instead of resuming:
    Expected: after unlocking, the same sessions are there again and connect by themselves (`Docker` shows "Authentication needed" → tap → password prompt, because the typed password was only in memory). To force this: swipe the app away in the app switcher and start it again.

### E. Network

19. **Airplane mode.** Session on screen, turn on airplane mode (Wi-Fi off too) for 20 s, type something, turn it off.
    Expected: within some seconds the chip shows "Offline — waiting for network" (possibly "Reconnecting…" first), the screen is dimmed, and nothing is retried in a loop. After the network is back: "Reconnecting…" and the session returns by itself; no tap needed.

20. **Wi-Fi off/on.** Control Centre: Wi-Fi off for 5 s, on again. (The dev box and the container are LAN addresses, so over cellular they are unreachable; that is the "offline" case.)
    Expected: as 19. If you have a profile that reaches the dev box through **Tailscale**: open it, switch Wi-Fi off so the phone moves to cellular → the session is probed and, if it died, reconnects within a few seconds without waiting for a timeout; say whether it noticed at all.

21. **Kill the connection on the server.** `Docker Zellij` open with something on screen. On the dev box: `podman exec moshammer-testserver pkill -f 'sshd-session: tester@'`.
    Expected: "Reconnecting…" almost at once, then Zellij is back with the same content. (This closes all `tester` terminal connections, so `Docker` reconnects too, with a new shell.)

22. **Server away for a while.** `podman stop moshammer-testserver`; watch the chip for a minute; `podman start moshammer-testserver`.
    Expected: "Reconnecting…", then "Offline — retry in N s" counting down with growing pauses (1, 2, 5, 10, 20, 30 s). A tap on the chip retries at once. After the start the session comes back at the next attempt.

23. **📱 gate — remote exit is not reconnected.** In `Docker`: `exit`. In a Zellij session: detach (Ctrl+o, d).
    Expected: chip "Session ended" and a card "The remote program ended." with **Close** / **Reopen**; it stays like that (no automatic reconnect), also after backgrounding the app. Reopen connects again.

### F. Authentication and host keys on reconnect

24. **Password not available.** `Docker` open with a typed, unsaved password. Swipe the app away in the app switcher and start it again (the typed password was only in memory).
    Expected: the sessions come back; `Docker` shows the chip "Authentication needed" and a card with **Sign in**; no prompt appeared by itself. Sign in → password prompt → connected.

25. **Wrong saved password.** Save the `Docker` password in the Keychain (tick the box), then on the dev box `podman exec moshammer-testserver sh -c 'echo tester:other | chpasswd'`, then step 21's kill.
    Expected: "Authentication needed", card "The saved password was not accepted. Tap Sign in to enter the current one." → `other` works. Afterwards set it back: `podman exec moshammer-testserver sh -c 'echo tester:tester | chpasswd'`.

26. **Host key mismatch on reconnect.** With `Docker` connected, swap the container's host keys with the command of M2 step 24, then kill the connection as in step 21.
    Expected: the session does **not** reconnect: the red **Host key mismatch** screen with both fingerprints and only **Close** (which closes this session). Other sessions are untouched. Restore the keys as in M2 step 25.

### G. Clipboard (OSC 52)

Set `clipboard_osc52` per profile in `config.toml` (default `ask`); close and reopen the session after a change. One-liner used below:
```sh
printf '\e]52;c;%s\a' "$(printf 'hello from osc52' | base64)"
```

27. **ask → Allow once.** `Docker` (policy `ask`): run the one-liner.
    Expected: a card over the terminal: "192.0.2.10 wants to copy 16 characters to the clipboard." with **Deny / Always for this host / Allow once**. The keyboard stays up and the terminal keeps working behind it. Allow once → toast "Copied 16 characters". Key bar **Paste** → `hello from osc52` appears at the prompt.

28. **ask → Deny, and no stacking.** Run the one-liner → Deny. Then: `for i in 1 2 3 4 5; do printf '\e]52;c;%s\a' "$(printf "copy $i" | base64)"; sleep 0.3; done`.
    Expected: Deny → nothing copied (Paste still gives the old text). The loop shows **one** card whose count stays at 6 characters; Allow once → Paste gives `copy 5`.

29. **📱 gate — Always for this host.** One-liner → **Always for this host**.
    Expected: copied. Run it again: no card, just the toast. Files app → Moshammer → `config.toml`: the `Docker` profile now has `clipboard_osc52 = "allow"`. (If the file had comments, the "Comments will be lost" question appears first.)

30. **deny.** Set `clipboard_osc52 = "deny"` for `Docker`, reopen, run the one-liner twice.
    Expected: nothing copied; one toast "This host may not set the clipboard (profile setting)." the first time only.

31. **Limits and reads.** With `allow`: `printf '\e]52;c;?\a'` (a read request), then `printf '\e]52;c;%s\a' "$(head -c 1200000 /dev/zero | tr '\0' x | base64 -w0)"`.
    Expected: the read request does nothing at all: no card, no toast, nothing typed into the shell. The 1.2 MB write is ignored with a toast "Clipboard request ignored: larger than 1 MiB."; the clipboard is unchanged.

32. **📱 gate — Zellij.** `Dev box` (Zellij, policy `ask` or `allow`): run the one-liner inside a Zellij pane.
    Expected: same as outside Zellij (Zellij 0.45 passes a program's OSC 52 on). Optional, if your shell marks prompts (OSC 133): Ctrl+s then `c` ("copy last command output") copies the last command's output the same way. Zellij's mouse selection cannot be tried: the app does not send mouse drags.

33. **📱 gate — Neovim.** In Neovim ≥ 0.10 on the dev box: `:lua vim.g.clipboard = 'osc52'`, then `"+yy` on a line; repeat a few `"+yy` quickly.
    Expected: card (or toast with `allow`) with the line's length; with `ask`, quick repeats show one card for the latest yank. Paste it back with the key bar's **Paste** button. Do not use `"+p`: Neovim then asks the terminal for the clipboard, which this app never answers, and waits for its timeout.

34. **Background session.** Policy `ask` for `Docker`. In `Docker`: `sleep 5; printf '\e]52;c;%s\a' "$(printf 'from the background' | base64)"`, switch to `Dev box` at once and wait 6 s.
    Expected: no card over `Dev box`; an orange dot on ⋯ and a clipboard symbol on `Docker` in the drawer. Switch to `Docker`: the card appears now ("… 19 characters …"). Allow once → Paste gives `from the background`.

35. **Under the lock.** Policy `ask`: `sleep 8; ` + the one-liner, then lock the phone at once and unlock after 15 s.
    Expected: nothing above the lock cover; after unlocking the card is there.

**Report back:** ✅/❌ per step, and for 14–16 the seconds until usable. Most uncertain without a device, so please look closely: 5–6 (keyboard staying put across switches and after the drawer closes), 7, 14–17 (what iOS does to the connections; whether the probe finds dead ones fast), 19–20 (path changes, especially with Tailscale), 27 (card placement with the keyboard up), and whether opening a Zellij session from the host list's picker (step 11 → attach) switches to the terminal cleanly.

## M8 — Voice input

Goal: dictate into the terminal on the device (PLAN M8, ADR 0012). Nothing of this has run before: the Speech and audio code was only compiled against the iOS SDK. Report ✅/❌ per step and, where asked, what you saw. Profiles: `Docker` (plain shell) and `Dev box` (Zellij), as in M2. The **Mic** key is on the first key bar page, **DE/EN** on the second ("More"). If something fails with an alert, please copy its text (it contains the system's error code, never dictated text).

Where the settings are: host list → swipe left on a profile → **Edit** → section **Voice input** (Language, After dictation), or `config.toml` → `[profiles.voice]` `language = "de" | "en"`, `mode = "review" | "auto_send" | "auto_send_enter"`. Both are read when a dictation starts, so a change applies to open sessions too.

### A. First use, review mode (English)

1. **Start state.** Fresh install or iOS Settings → Moshammer → Microphone not yet decided. `Docker` profile: Voice input → Language **English**, After dictation **Review before sending**. Open `Docker`.
   Expected: the second key bar page shows **EN** where the config says `DE/EN`.

2. **Permission prompt.** Tap **Mic**.
   Expected: the iOS microphone prompt with the text "Moshammer uses the microphone to dictate text into the terminal. …". **No** separate speech-recognition prompt (if one appears, say so; it is harmless). Allow.

3. **English model.** After allowing (tap **Mic** again if nothing follows).
   Expected: a small panel above the key bar "Preparing voice input…", then either listening starts (model already on the phone) or an alert **Download the English speech model?** → **Download** → panel "Downloading English speech model… n %" with a progress bar and **Cancel**; when done a toast "English speech model installed. Tap the mic to dictate." Tap **Mic** again.

4. **Listening.** Say: "List all files in the current directory."
   Expected: a short haptic tick at the start; the Mic key is tinted; the panel shows moving level bars, an **EN** button, "Listening…", **Cancel**, **Done**; the words appear while you speak, the newest ones grey, then turning white. The terminal above stays visible; the keyboard (if it was up) stays up. Please note the delay between speaking and text.

5. **Review, edit, send.** Tap **Done** (or the **Mic** key again).
   Expected: a tick; "Finishing…" briefly; then the panel becomes a text field containing the sentence, cursor at the end, keyboard up, buttons **Cancel / Send / Send + ⏎**. Change one word with the keyboard (autocorrection is on here). Tap **Send**: the text appears at the shell prompt, nothing runs, the panel is gone, and the keyboard types into the terminal again. Press Enter yourself.

6. **Send + ⏎ and Cancel.** Dictate "echo hello" → Done → **Send + ⏎**. Then dictate anything → Done → **Cancel**.
   Expected: `echo hello` runs. After Cancel nothing was typed.

7. **Cancel while listening; nothing said.** Mic → say a few words → **Cancel**. Then Mic → stay silent → Done.
   Expected: nothing typed in either case; the second shows a toast "Nothing was recognised."

### B. German, language switch

8. **Switch in the panel.** Mic → say an English half sentence → tap the **EN** button in the panel → continue in German ("und zeige mir die Größe der Dateien") → Done.
   Expected: the button becomes **DE** (possibly after an alert **Download the German speech model?** → Download → progress → toast; then the English half sentence is waiting in the review field: Cancel it and repeat the step). Without a download: brief "Preparing voice input…", the English words stay, the German ones are appended, umlauts and ß correct. Nothing is translated.

9. **📱 gate — key bar DE/EN, remembered per profile.** With no dictation running, tap **DE** on the second key bar page a few times.
   Expected: the key alternates **DE** ↔ **EN** with a toast "Voice language: Deutsch" / "English". (If `config.toml` has comments: the "Comments will be lost" question appears once; Save.) Leave it on **DE**. Files app → Moshammer → `config.toml`: the `Docker` profile has `[profiles.voice]` `language = "de"`. Swipe the app away, start it again, open `Docker`: the key shows **DE** and Mic listens in German.

10. **Per profile.** Open `Dev box` as a second session.
    Expected: its key shows that profile's own language (EN unless you changed it); switching it does not change `Docker`'s.

### C. Modes

11. **auto_send.** `Docker` → Edit → After dictation **Send**. Back in the session: Mic → "git status" → Done.
    Expected: `git status ` (with one trailing space) is typed at the prompt at once, no review field, nothing runs.

12. **auto_send_enter.** After dictation **Send with Enter**. Mic → "git status" → Done.
    Expected: it is typed and runs. Set the mode back to **Review before sending** afterwards.

13. **Nothing executes by itself.** In `review` and in `auto_send`: dictate two sentences with a clear pause ("First sentence. … Second sentence.").
    Expected: one line of text at the prompt, nothing executed; the pause does not end the dictation (only Done does). In review mode, add a line break in the text field and Send into the plain shell: still nothing runs (in bash/zsh the two lines appear as one paste; the shell waits for Enter).

14. **Technical terms.** Dictate: "git rebase minus i main", "open the file package dot swift", "cd dot dot slash sources", and in German "führe swift test aus und zeig mir die Fehler".
    Expected: no pass/fail; please just report what was typed (what the recogniser makes of commands, file names, and English terms inside German).

### D. Claude Code (📱 gate)

15. **📱 gate — English prompt.** `Dev box` (Zellij) with Claude Code running, mode `review`. Mic → dictate a real prompt of two or three sentences → Done → check → **Send + ⏎**.
    Expected: the text arrives in Claude Code's input as one paste and is submitted. If the text arrives but is not submitted, say so (the Enter comes 40 ms after the paste).

16. **📱 gate — German prompt.** Switch to **DE**, dictate a German prompt with an English term or two ("Refactore die Funktion … und schreibe Tests dafür") → Send + ⏎. Then once with mode `auto_send_enter`.
    Expected: as 15; umlauts intact; in `auto_send_enter` it is submitted right after Done.

17. **Sticky Ctrl.** Tap **Ctrl** on the key bar (tinted), then dictate "cat readme" in `auto_send` mode. Repeat with Ctrl locked (double tap).
    Expected: the plain text `cat readme ` is typed, no control characters; Ctrl is still armed (or locked) afterwards. Tap it off.

### E. Permissions and availability

18. **Microphone denied.** iOS Settings → Moshammer → Microphone off. Back in the app (iOS may restart it): Mic.
    Expected: an alert **Microphone access is off** with **Open Settings** and **Not now**; Open Settings leads to the app's settings page. Switch it on again.

19. **Airplane mode.** Models installed. Use a session that survives (or accept "Offline"): the point is the panel. Airplane mode on → Mic → speak → Done.
    Expected: listening and the transcript work without any network (the review field shows the text). With the session offline, Send shows "The session is not connected. The text stays here."; after reconnecting, Send works.

### F. Interruptions

20. **Siri / phone call.** While listening with a few words on screen: trigger Siri (side button), or have someone call.
    Expected: listening stops; back in the app the words heard so far are in the review field (also in an auto-send mode: nothing was sent by itself); a toast "Voice input was interrupted." or "Voice input stopped." may show. No crash, and Mic works again afterwards.

21. **Background.** While listening: go to the home screen, wait 5 s, come back.
    Expected: the orange microphone indicator of iOS goes out when the app leaves; on return the partial text is in the review field. With nothing said: no panel.

22. **App lock.** With the app lock on: start listening, lock the phone, unlock.
    Expected: as 21 after unlocking.

23. **Session switch.** While listening in `Docker`, two-finger swipe to `Dev box`. Also: while the review field is open, switch sessions.
    Expected: the dictation and the review field are gone; nothing was typed into either session.

24. **AirPods (if at hand).** Listening with the iPhone's microphone → connect AirPods (open the case). And the other way round.
    Expected: listening stops, partial text in the review field, toast "The audio device changed; voice input stopped." Music from another app pauses while dictating and resumes after. With AirPods connected the iPhone's own microphone is used.

25. **Music.** Play music (Music app), then dictate.
    Expected: music pauses while the panel listens and resumes after Done/Cancel.

26. **Landscape and long text.** Landscape with the keyboard up: Mic, speak for 30 s, Done.
    Expected: the panel fits above the key bar (two text lines while listening, a small review field); nothing overlaps the key bar; the review field scrolls.

**Report back:** ✅/❌ per step; the typed text for 14; delays in 4. Most uncertain without a device, ranked: (1) step 3/8, the model check and download (`AssetInventory`; an alert "Voice input stopped … SFSpeechErrorDomain …" right after "Preparing" points at locale reservation); (2) step 4, whether any text appears at all (audio format conversion; whether the microphone-only permission suffices); (3) step 5, whether Done finishes within a moment or hangs on "Finishing…" for 4 s (the recogniser's result stream not ending); (4) the keyboard hand-over to the review field and back in 5; (5) recognition level/quality with the `.measurement` audio mode; (6) 20 and 24, which notifications iOS really sends; (7) 15, Enter right after a bracketed paste in Claude Code.

## M9 — Settings, fonts, themes, import/export

Needs a host with a plain shell (`Docker` from M2 will do) and one with Zellij + Claude Code
(`Dev box`). None of these screens has run on a device yet. Decisions: ADR 0013.

### A. Key bars

1. **Lists.** Settings (gear). There is a section **Keys, gestures, appearance** with Key bars, Gesture maps, Themes, Zellij actions (Import and export is in the section **Config file**). Open **Key bars**.
   Expected: "Claude Code + Zellij" with pages, keys and "n hosts". **+** offers New from preset (Claude Code + Zellij, Plain shell) and Empty key bar.

2. **New from preset, duplicate, rename, delete guard.** **+** → Plain shell. Swipe it left → Duplicate. Touch and hold the copy → Rename… → "Mine". Swipe "Claude Code + Zellij" left → Delete.
   Expected: "Plain shell" and "Plain shell copy" appear at once; the copy is renamed; the delete is refused with an alert naming the hosts that use the bar. Deleting "Mine" asks and works.

3. **Editor and live preview.** Open "Plain shell".
   Expected: on top the real key bar (dark, as in the terminal). Its `1/2` button switches the preview's page. Below: name, id, one section per page.

4. **Add a text button.** Page 1 → **Add button**: label `gs⏎`, action **Text**, text `git status`, **Press Enter after** on → Done.
   Expected: the button is last on page 1 and appears in the preview at once; its row reads `"git status" ⏎`.

5. **Symbol.** Tap the new button, SF Symbol name `arrow.up.circle`.
   Expected: "The key shows" switches to the symbol while typing. With `no.such.symbol` an orange note says the label is shown, and the key shows the label. Leave `arrow.up.circle`, Done: the preview shows the symbol.

6. **Reorder by drag.** Touch and hold the new button's row and drag it to the top of page 1. If that does not start a drag, tap **Edit** and use the handles. (Please report which of the two worked.)
   Expected: the order changes in the list and in the preview.

7. **Pages.** **Add page**; name it "Mine"; touch and hold a button on page 1 → **Move to Page 3: Mine**; page header **⋯** → Move page up.
   Expected: the button moves; the preview's page button now counts 3 pages; the page order follows.

8. **Sequence with a pause.** On page "Mine" add a button `y⏎ slow`: action **Sequence** → Add step → open step 1 → Does: Text, `y` → back; Add step → open step 2 → named key **Enter** → back; pause between steps 50 ms → Done.
   Expected: the row reads `2 steps: "y", Enter (50 ms apart)`.

9. **Validation.** Add a button with action Text and leave the text empty (Enter off) → Done → **Save**.
   Expected: not saved; a red "Not saved: fix these first" section names `keybars[n].pages[…].buttons[…].action.text`, and the button's row has a red triangle. Delete that button. Swipe back with unsaved changes: the Back button is "Cancel" and asks before discarding. **Save**.

10. **In a session.** Edit host `Docker` → Key bar: Plain shell (the row **Edit “Plain shell”…** below the picker opens the same editor). Save, connect.
    Expected: the bar has your buttons; `gs⏎` types `git status` and runs it; `y⏎ slow` types `y`, then Enter; the symbol button shows the symbol. A session that was already open gets the new bar too, without reconnecting (since 2026-11-11; "Live config refresh" at the end of this file).

### B. Zellij actions, gestures, scrolling, app settings

11. **Zellij actions.** Settings → Zellij actions → `tab_next` → rename to `next_tab` → Done.
    Expected: saved; the footer of the sheet had listed where it is used. In Key bars → Claude Code + Zellij the `Tab ▶` button now reads `Zellij: next_tab`. Deleting `next_tab` by swipe is refused (in use). **+** adds a new one; only Key, Text and Sequence are offered. Rename it back.

12. **Gesture map.** Settings → Gesture maps → Default → **Double tap** → Run an action → Key `Esc` → Done → Save. Return to an open session (a new one is no longer needed; "Live config refresh").
    Expected: a double tap sends Esc (in `cat -v`: `^[`); single taps now react a moment later. Set it back to no action (swipe the row → Clear, or the toggle).

13. **Scrolling.** Edit host `Docker` → Scrolling: **Apply preset…** → Page Up / Page Down.
    Expected: mode becomes Keys; "Scrolling up sends Page Up" / "…down sends Page Down" rows appear and open the action editor; finger travel shows 80 pt. Change travel and acceleration with the steppers, save, connect, run `less /etc/services`: a drag pages. Set the host back to Mouse wheel events.

14. **App settings.** Settings → General: Links open → Copy only; Key bar haptics off.
    Expected: in a session a tap on a link copies it; key bar presses no longer tick (the long-press haptic stays). `config.toml` has `link_open_mode = "copy"` and `keybar_haptics = false`. Set both back.

### C. Themes and fonts

15. **Theme list.** Settings → Themes. **+** → New from preset.
    Expected: eight presets (Dracula, Solarized Dark/Light, Gruvbox Dark, Nord, Tokyo Night, Catppuccin Mocha/Latte). Add Nord and Catppuccin Latte: they appear with a small swatch. Deleting a theme a host uses is refused.

16. **Theme editor preview.** Open Nord.
    Expected: on top a small terminal in Nord's colours: prompt with a block cursor, 16 colours as text and as blocks, normal/bold/italic/both/underline/curly, two rows of box drawing that join without gaps, shades, a Powerline triangle, 🙂 and 漢字 two cells wide.

17. **Colours.** Tap the Background swatch, pick another colour. Then type `#202020` in its hex field; then `zzz`.
    Expected: preview and hex field follow the picker; the typed colour applies as soon as it is complete; `zzz` turns red and the colour stays. **Take colours from…** → Gruvbox Dark replaces all colours but keeps name and font.

18. **Fonts.** Font → JetBrains Mono, then IBM Plex Mono, Source Code Pro, Menlo, System. Text size stepper to 15.5.
    Expected for each: the preview changes typeface and cell size at once; bold and italic are real faces (italic letters have their own shapes, not just a slant; for System the italic is slanted); box drawing stays joined; nothing overlaps. Save with JetBrains Mono.

19. **Live in a session.** Give `Dev box` the theme Nord (host editor), connect. In the terminal: **⋯ → Appearance…**, change the background and the font, **Save**.
    Expected: the sheet closes and the running terminal changes at once: colours (also behind the grid and at the edges), font, size; Zellij redraws for the new grid. Claude Code + Zellij look right: frames closed, status bar aligned. "Close" instead of Save changes nothing.

20. **Each bundled font in a session.** With each of the three bundled fonts, in a plain shell:
    `printf '\e[1mbold\e[0m \e[3mitalic\e[0m \e[1;3mboth\e[0m\n┌─┬─┐\n├─┼─┤\n└─┴─┘\n'` and
    `printf 'powerline  nerd   \n'`
    Expected: real bold/italic faces; the box is closed and aligned; the four Powerline shapes are drawn (solid and outlined triangles, full cell height). The three icons after "nerd" are **not** expected to show (blank or a missing-glyph box): the bundled fonts are not Nerd Font builds (ADR 0013, open licensing question). Please report what does show.

21. **Pinch.** In a session, pinch out and in with two fingers.
    Expected: the text grows/shrinks in half-point steps between 8 and 28 pt while the fingers move; shortly after, the program gets the new grid size (`stty size`; Zellij reflows). On release a toast "Text size … pt". **⋯** shows "Larger text (… pt)" with the new size and **Save size to theme “…”**; saving makes it the theme's size (theme editor shows it; other sessions with that theme follow). Without saving, a new session starts with the theme's size.

22. **Pinch does not disturb the rest.** Two-finger swipe left/right (switch session), two-finger tap (if mapped), one- and two-finger vertical scroll in `less` with momentum, a long two-finger scroll with the fingers drifting apart.
    Expected: all as before M9; no size change during any of them. During a pinch nothing scrolls and no swipe or tap fires.

### D. Import and export

23. **Export one key bar.** Settings → Import and export → One key bar → Plain shell.
    Expected: the share sheet with `moshammer-keybar-plain-shell.toml`. Save to Files (or AirDrop to a Mac and look at it): a small TOML file with `[[keybars]]`.

24. **Re-import with a collision.** Change the "Plain shell" bar in the app (delete a button, Save). Import → **Choose a file…** → the exported file.
    Expected: a preview: `plain-shell`, Key bar, "exists; added as plain-shell-2" in orange; "1 item has an id you already use". Switching the policy to Replace mine / Keep mine changes the line. With Keep both → **Import**: "plain-shell-2" is in the list. Importing the same file again: "already there (identical)", Import disabled.

25. **Paste.** Copy the text of an exported theme file (Files → the file → Share → Copy, or from Notes) → **Paste from clipboard**.
    Expected: the same preview. Text that is not TOML: "Cannot be imported" with line and column.

26. **Whole config, replace everything.** Export **Everything**, save to Files. In the Files app duplicate it and edit the copy: change a host's `port` to `99999` → import that copy with **Replace everything**.
    Expected: "Cannot be imported", `profiles[n].port`. Fix the port in the copy and delete one host from it → import → Replace everything → **Replace…** → confirm.
    Expected: an explicit confirmation first; afterwards the hosts are those of the file, and `config.toml.bak` in Files (On My iPhone › Moshammer) is the previous config. Merging the first export back brings the host back.

27. **Unknown keys survive the UI.** In Files, add `my_note = "keep"` under `[app]` and `my_flag = true` inside a `[[themes]]` table of `config.toml`. Back in the app (home screen): Settings shows two config warnings. Edit that theme in the app (any colour), save; change Links open.
    Expected: both keys are still in `config.toml`.

28. **Hand-edit errors still work.** In Files, set a theme's `foreground = "red"`. Return to the app's home screen.
    Expected: the error screen of M2 with `themes[n].foreground`; Retry after fixing it loads again. With comments in the file, the first save from any M9 editor asks "Comments will be lost".

### E. App icon

29. **Icon.** Home Screen and App Library.
    Expected: a dark icon with a light bold "M" and a green cursor block (not the blank placeholder). Also in Settings › Apps and the app switcher.

**Report back:** ✅/❌ per step, and for 6 which drag worked. Most uncertain without a device, ranked: (1) step 21/22, the pinch against scrolling and swipes (thresholds: 24 pt spread, 1.5 × the midpoint travel) and how smooth the live resize is; (2) step 18/20, font registration from loose bundle files (if the bundled fonts all look like the system font, registration failed) and cell metrics of each family; (3) step 19, whether the running engine repaints everything with a new palette at once or only as lines change; (4) step 6, drag reorder inside a form without Edit mode; (5) step 23/24, share sheet with a temporary file and the file picker letting `.toml` files be chosen; (6) step 9–10, alerts and sheets stacking (a save that needs the "Comments will be lost" question right after a sheet closes); (7) step 17, the colour picker inside a form row next to a text field; (8) step 29, a single 1024 px `CFBundleIconFile` being accepted for all icon sizes.

## M6 — Mosh

Goal: Mosh profiles that survive network changes, the app being suspended and the app being ended, and that fall back to SSH with a reason when UDP does not get through. Report ✅/❌ per step; for ❌ what you saw. **📱 gate** marks the steps docs/history/PLAN.md waits for. Design notes: `docs/decisions/0011-mosh-in-app.md`; what the server passes on: `docs/mosh.md`.

**What changed.** A host with Transport **Mosh** now connects. It signs in over SSH (same key/password, same host key rules), starts `mosh-server` and then talks UDP. While it is connected over Mosh the session is never "reconnected": after the background or a network change it just continues. The chip can say **"No contact for 12 s…"** (the session is still connected and takes input), after 15 s the screen dims, after 30 s a card offers **New session / Keep waiting**. If UDP does not get through, the session opens over SSH and the chip says why once; **Retry Mosh** is in the ⋯ menu and in the session list (swipe right or long-press).

### A. Setup

1. **Install.** `podman-compose -f docker/compose.yml up -d`, then `. ~/.local/share/swiftly/env.sh && xtool dev`.
   Expected: installs over the previous build; hosts, keys, known hosts are still there.

2. **Three Mosh hosts.** Hosts → **+** (or duplicate existing ones), each with Transport **Mosh**:
   - `Docker Mosh`: host `192.0.2.10`, port `2222`, user `tester`, password; startup command `zellij attach -c m6`. In the new **Mosh** section: **Fixed UDP port range** on, First port `61001`, Last port `61011` (the container only forwards these). In `config.toml` that is `[profiles.mosh]` `udp_port_range = [61001, 61011]`.
   - `Docker Mosh blocked`: the same, but ports `61020` / `61021` (not forwarded), startup command empty.
   - `Dev box Mosh`: host `192.0.2.10`, port `22`, your user and key, startup command `zellij attach -c m6dev`, **no** port range (the host's mosh-server picks UDP 60001+; Fedora's default zone on this box allows 1025–65535, so no firewall change is needed. Only if step 4 falls back to SSH: `sudo firewall-cmd --add-port=60000-61000/udp`).
   Expected: the editor shows the Mosh section only for Transport Mosh; no "arrives in a later build" text anywhere; the three hosts have a purple **Mosh** badge.

### B. Connect and feel

3. **📱 gate — Docker over Mosh.** Tap `Docker Mosh`, enter the password.
   Expected: "Connecting…", then Zellij, no chip. Colours as over SSH (truecolor). On the dev box `podman exec moshammer-testserver pgrep -a mosh-server` shows one server with `-p 61001:61011`.

4. **📱 gate — Dev box over Mosh.** Open `Dev box Mosh` as a second session.
   Expected: Zellij on the dev box; `pgrep -a mosh-server` on the dev box shows one. Face ID / key as over SSH.

5. **Typing feel.** In each, type a long line, hold a key, use the key bar (Esc, Tab, Ctrl-C, arrows), swipe Zellij tabs, scroll with the wheel mode.
   Expected: every key arrives once, in order. On the LAN nothing is shown ahead of the host (local echo prediction is for slow links, ADR 0020), so it should feel like SSH; report any stutter, doubled or lost keys. Scrolling inside Zellij works as over SSH.

6. **Wide and emoji lines.** In a plain pane: `printf '日本語|\n🙂|\n👨‍👩‍👧|\n❤️|\n👍🏽|\n1️⃣|\n🇩🇪|\n'` then type a few characters, Backspace over them, and run `clear; ls`.
   Expected: every `|` directly after its character(s), the cursor where the next character appears, no leftovers after Backspace. **Known:** after the flag 🇩🇪 the `|` may sit two cells to the right until the line is redrawn. Report any other misplacement (which line).

7. **Clipboard, bell, paste, resize.** `printf '\e]52;c;%s\a' "$(printf 'hello mosh' | base64)"` (clipboard policy as you have it); `printf '\a'` in a session that is not on screen; paste a multi-line text; rotate the phone.
   Expected: the copy works as over SSH (toast / ask card); the bell badge appears in the session list; paste asks and is bracketed in the shell; after rotating `stty size` matches and Zellij reflows.

8. **Scrollback hint.** ⋯ → Scroll → **Local scrollback** in a Mosh session.
   Expected: one toast per session: "Mosh keeps no scrollback: local scrollback is patchy…". The mode stays what you chose. Set it back to Wheel events.

### C. Survive (the point of Mosh)

9. **📱 gate — Background 30 s.** With both Mosh sessions open, go to the Home Screen for 30 s, return.
   Expected: the terminal is live **at once**: no "Reconnecting…", no dimming, no chip, the same scrollback; typing works immediately. (A chip "No contact for 2 s…" that disappears within a moment is acceptable; report if it stays.)

10. **📱 gate — Background 10 min.** Lock the phone or leave the app for 10 minutes, return.
    Expected: as step 9, for both sessions (switch between them). If the app was ended by iOS meanwhile, the sessions come back as in step 14 instead: also fine, say which happened.

11. **📱 gate — Airplane mode.** In a session turn Airplane mode on, wait 20 s, type `echo offline-typed` + Return, turn it off.
    Expected: on: after about 5 s the chip "No network — the session waits" (or "No contact for … s…"), after 15 s the screen dims; no "Reconnecting". Off: within a few seconds the chip goes, the screen is bright again and `offline-typed` has run (keystrokes typed meanwhile were queued).

12. **📱 gate — Wi-Fi → cellular.** Only if the dev box is reachable from cellular (Tailscale: use its Tailscale address in a copy of `Dev box Mosh`). In the session, switch Wi-Fi off.
    Expected: at most a short "No contact…" chip, then the session continues over cellular without a reconnect; Wi-Fi back on: the same. Without Tailscale: skip and say so.

13. **Long silence card.** Dev box: `pkill -STOP -x mosh-server` (freezes it). Wait 35 s in the session.
    Expected: chip counts "No contact for … s…", dim after 15 s, after 30 s a card "The Mosh server does not answer…" with **Keep waiting** / **New session**. Tap **Keep waiting**; then `pkill -CONT -x mosh-server` on the dev box: the session continues, chip and dimming go. (New session would have started a fresh Mosh session and closed the old one.)

14. **📱 gate — Kill the app.** With `Docker Mosh` and `Dev box Mosh` open and something recognisable on screen, swipe Moshammer away in the app switcher. Check on the dev box that both `mosh-server` processes are still there. Launch the app again.
    Expected: both sessions are back and **the same** (same Zellij state, and for proof: the `mosh-server` process ids are the same as before, no additional ones). The screen is repainted completely within a second or two; no password prompt (the resume needs no sign-in). Typing works.

15. **Kill the app, plain shell.** Make a fourth host `Docker Mosh shell` (as `Docker Mosh`, startup command empty). In it run `X=still-here`, swipe the app away, relaunch, `echo $X`.
    Expected: `still-here`: the very same shell, no "New shell" chip.

16. **📱 gate — Kill the server (Zellij).** In `Dev box Mosh`, on the dev box: `pkill -x mosh-server` (this ends the dev box's Mosh sessions only).
    Expected: within a second or two (the host answers "port unreachable") "Reconnecting…" and then a **new** Mosh session with Zellij re-attached, by itself. For `Docker Mosh` (`podman exec moshammer-testserver pkill mosh-server`) the container's port forwarder hides the dead port: expect "No contact…" and after 30 s the card; **New session** brings Zellij back.

17. **Kill the server (plain shell).** Copy `Dev box Mosh` to a host with an empty startup command, open it, then on the dev box: `pkill -x mosh-server`.
    Expected: chip "Session ended on the server", a card with **Reopen** / Close; nothing reconnects by itself. Reopen is a new shell. (In `Docker Mosh shell` the forwarder hides the dead port: "No contact…", then the card of step 13.)

18. **Close.** ⋯ → Close session on a Mosh session.
    Expected: its `mosh-server` on the host is gone within about 3 s.

### D. UDP blocked → SSH

19. **📱 gate — Fallback.** Open `Docker Mosh blocked`.
    Expected: "Connecting…" for a few seconds longer than usual (at most about 8 s), then a working shell and the chip **"Mosh unreachable (UDP blocked?) — using SSH"** for 8 s. The session list says "Connected over SSH (Mosh unavailable)". On the dev box no `mosh-server … -p 61020:61021` is left after a few seconds.

20. **Retry Mosh.** ⋯ → **Retry Mosh** (also: swipe right on the session in the list).
    Expected: reconnects, falls back again with the chip again (the ports are still blocked). Background/foreground now behaves like an SSH session (probe, "Reconnecting…" if it died) and reconnects go straight to SSH.

21. **Other reasons.** Edit `Docker Mosh blocked`: Mosh → server command `/nonexistent/mosh-server`. Connect.
    Expected: chip "mosh-server not found on the host — using SSH", at once (no UDP wait). A wrong password instead shows "Authentication needed" and no SSH fallback. Remove the server command again.

22. **Zellij picker with a Mosh host.** Session drawer → grid symbol next to `Docker Mosh` → pick or create a session.
    Expected: the list loads as for SSH hosts; the opened session runs over Mosh with that Zellij session; it survives step 14 as its own session (name in the switcher).

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) steps 9–10, what iOS does to the UDP socket across suspension and whether the first answer after `rebind()` comes fast enough that nothing is visible; (2) step 14, the Keychain snapshot (written on the way to the background, read at launch) and the repaint into the new engine at the right size; (3) steps 11–12, `NWPathMonitor` events → rebind, especially with Tailscale, and an IPv4 ↔ IPv6-only (NAT64) switch, which is expected **not** to roam (the server address is fixed per session); (4) step 19, how long the fallback takes on real networks that drop UDP silently, and whether "Connecting…" that long feels broken; (5) step 6, glyph placement next to the flag and any font fallback effects with clustering off; (6) step 13/16, the timing of chip, dim and card; (7) step 5, typing feel without prediction over cellular.

---

## M10 — Hardening checks

Goal: confirm on the device what the M10 pass could only build on Linux: VoiceOver on the home screen, the key bar and the terminal; the largest text size; the Licenses screen; the app-switcher cover; and that the system log stays free of anything sensitive. Report ✅/❌ per step; for ❌ what you heard or saw. What was audited and decided: `docs/security-audit.md`. **📱 gate** marks the steps docs/history/PLAN.md waits for.

Setup: the `Docker` host from M2 (password `tester`) and one host with a key. Install with `. ~/.local/share/swiftly/env.sh && xtool dev`. VoiceOver: Settings › Accessibility › VoiceOver (or set the Accessibility Shortcut to VoiceOver and triple-click the side button). With VoiceOver on: swipe right/left moves, double tap activates, three-finger swipe scrolls.

### A. VoiceOver

1. **📱 gate — Home.** VoiceOver on, open the app, swipe through the home screen.
   Expected: "Settings", "Keys", "Add host" are spoken as buttons. Each host is one element: name, `user@host:port`, "Key: …" or "Password", "SSH" or "Mosh", hint "Connects". A live session row says its position and name, the endpoint and its state in words ("Connected · 2 min ago"), never just a colour.

2. **📱 gate — Key bar.** Connect to `Docker`. Touch the key bar and swipe through it.
   Expected: every key has a spoken name that says what it does, not its glyph: "Escape", "Tab", "Control, sticky modifier, off", "Left arrow", "Types /clear and presses Enter" (or the like for your macros), "Paste", "Dictate". The page button says "Next key page, Page 1 of 2"; activating it announces the new page. The last button says "Show keyboard" or "Hide keyboard". Note any key that is spoken as a symbol name, as nothing, or wrongly.

3. **Sticky modifier.** Double tap "Control" once, then double tap a key such as "c" on the system keyboard or a key bar key.
   Expected: after the first activation "Control on for the next key" is announced and the key's value says so; after the next key "Control off". Activating Control twice quickly: "Control locked"; once more: "Control off".

4. **📱 gate — Terminal.** Run `echo hello-voiceover`. Touch the terminal area.
   Expected: "Terminal, Docker", then the last lines of the screen including `hello-voiceover` and the prompt, then the hint about the keyboard and three-finger scrolling. Double tap: the keyboard appears (if it was down). Type `ls` + Return with the keyboard, touch the terminal again: the new output is read. With ⋯ › Scroll › Local scrollback and more than a screen of output (`seq 200`): a three-finger swipe down scrolls back one screen and says "… lines above the end"; the actions rotor (swipe up/down on the terminal) offers "Jump to the latest output".
   Not expected: VoiceOver reading new output by itself, or moving through the screen cell by cell. That is out of scope.

5. **Prompts and state.** Close the session, connect to a host whose key is not known yet (delete `Docker` under Settings › Known hosts first), then to a password host.
   Expected: "Unknown host…" is announced when the prompt appears, and VoiceOver stays inside the prompt (the terminal and the key bar behind it are not reachable); Cancel and Trust are buttons. The password prompt is announced; the field is a secure text field. State changes of the session on screen are announced ("Connecting", "Connected"); with Airplane mode on: "Offline" or "Reconnecting". A toast (for example "Link copied") is spoken.

### B. Text size, contrast

6. **📱 gate — Largest text.** Settings › Accessibility › Display & Text Size › Larger Text: on, slider to the right end. Open the home screen, a host's editor, Settings, Settings › Keys, a key's detail, Settings › About › Licenses, and the session picker.
   Expected: all text is large and readable; rows grow instead of cutting text off; nothing overlaps; buttons stay reachable (scrolling is fine). Monospaced one-line values (`user@host:port`, fingerprints in lists) may be shortened in the middle. In the terminal: the key bar and the terminal text do **not** change (by design), the toast and the "↓ n lines" chip are larger, and the "Copy to clipboard?" prompt (`printf '\033]52;c;aGVsbG8=\a'` on a host with clipboard policy *ask*) shows its three buttons stacked. Note every screen where text is cut off or a control cannot be reached. Set the text size back afterwards.

7. **Contrast.** In a session: lock a sticky modifier (activate Ctrl twice quickly), and scroll back in local scrollback mode.
   Expected: the locked key is a dark blue with a white border and its white label is clearly readable; an armed key is a lighter blue tint; the "↓ n lines" chip is readable. In light mode (Settings › Display & Brightness › Light) red and orange text is readable on the white background: red in Keys › Import OpenSSH private key… › Paste from clipboard with some ordinary text on the clipboard ("This is not an OpenSSH private key…"); orange in an import preview with a name collision (Settings › Import and export, import a key bar you exported earlier).

### C. Licences, cover, logs

8. **📱 gate — Licenses.** Settings › About › Licenses.
   Expected: a long, scrollable, selectable text that starts with "Moshammer: third-party notices" and has sections for libghostty-vt (with Highway, simdutf, Wuffs, translate_c, uucode), SwiftNIO SSH, SwiftNIO, Swift Crypto, BoringSSL, swift-toml, toml++, the three fonts and "Colour schemes". Scrolling is smooth. The About section's footer says that the app has no analytics and no crash reporting.

9. **📱 gate — App switcher cover.** In a session start a dictation in *review* mode, say a few words, tap Done so that the review field shows the text with the keyboard up. Swipe up to the app switcher and look at Moshammer's card; then go back. Repeat on the Keys detail screen (a public key on screen) and with the password prompt open.
   Expected: the card shows the Moshammer cover (name and symbol), not the terminal, not the review text, not the screen behind. Look at the bottom of the card: if the keyboard with its suggestion bar is visible in the card and shows dictated words, report it (the keyboard is not the app's window). Back in the app the review text is still there.

10. **📱 gate — System log.** On the Linux box, with the iPhone connected by cable and unlocked:
    ```sh
    idevicesyslog | grep -i moshammer
    ```
    Leave it running. On the phone: connect to the password host and type the password; connect to the key host; type a few commands with recognisable words (`echo canary-terminal-content`); copy something with OSC 52 (`printf '\033]52;c;Y2FuYXJ5LWNsaXBib2FyZA==\a'`, which is `canary-clipboard`); paste it back; dictate "canary dictation" and send it; open a Mosh session; send the app to the background and bring it back.
    Expected: lines from iOS about the app's life cycle, the keyboard, the network (connection states, possibly the server's IP address and port from Network.framework) and Face ID are normal. There must be **no** line containing the password, `canary-terminal-content`, `canary-clipboard`, "canary dictation", any text you typed or that the server printed, a private key (`-----BEGIN`), or a 22-character Mosh key after `MOSH CONNECT`. To search afterwards, run it into a file instead: `idevicesyslog > /tmp/moshammer-syslog.txt`, stop with Ctrl-C, then `grep -n -i -E 'canary|tester|MOSH CONNECT|BEGIN OPENSSH' /tmp/moshammer-syslog.txt` must print nothing. (The app itself writes no log lines at all; anything from the process `MoshammerApp` other than system frameworks' messages is worth reporting.)

11. **Passwords follow their hosts.** Settings › Import and export › export "Everything" and save it to Files. Then make a host named `Prune test` with password sign-in (the `Docker` address), connect, tick "Save in Keychain", sign in, close the session; connect once more to see that no password is asked. Now import the saved file and choose "Replace everything".
    Expected: the dialog says that saved passwords of hosts that are not in the new config are removed from the Keychain. `Prune test` is gone. Make a host with the same name again (it gets the same id, `prune-test`) and connect: the password is asked for again. The same after deleting a host on the home screen and making it again.

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) step 4, whether one accessibility element for the whole terminal gets in the way of anything with VoiceOver *off* (it should not: taps, scrolling, pinch and the keyboard must behave exactly as before; please use a session normally for a minute first) and whether the spoken lines are the useful ones in Zellij; (2) step 2, names of keys from your own config and the feel of activating keys with VoiceOver (keys fire on touch up); (3) step 9, the keyboard's suggestion bar in the snapshot; (4) step 6, layouts at the largest size, especially the host editor and the key bar editor; (5) step 3, whether the announcements talk over each other; (6) step 10, how much Network.framework itself logs about connections (host names would be iOS's doing, but worth knowing).

## Links — wrapped URLs under Mosh and Zellij

1. **📱 Tap the second row of a wrapped URL.** In a Zellij pane (over SSH), and again in a Mosh session (with and without Zellij), run `echo https://example.com/a/very/long/path/that/keeps/going/and/going/until/it/wraps/around/the/line?x=1` so that the URL wraps onto a second row. Tap the part of the URL on the second row.
   Expected: Safari opens the complete URL, ending in `?x=1` (not cut off at the end of the first row). Tapping the first row opens the same URL.

## Key bar — d-pad

One button for the four arrow keys (ADR 0015). A fresh install has it in the "Claude Code + Zellij" bar; an existing config keeps its four arrow buttons. To get it there: Settings › Key bars › your bar › add a button, choose "Does: Arrow pad (d-pad)" (label "Arrows" and symbol `dpad` are filled in), move it where the arrows are, delete the four arrow buttons, Save. Or in `config.toml`, in place of the four arrow lines: `{ label = "Arrows", symbol = "dpad", action = "dpad" },`. An open session shows the new bar when you return to it (since 2026-11-11).

1. **📱 Button and preview.** In the key bar editor.
   Expected: the live preview shows the d-pad symbol (a cross of four arrows) where the button is; tapping it in the preview does nothing. In the action picker of a gesture (Settings › Gesture maps) and of a sequence step, "Arrow pad (d-pad)" is not offered.

2. **📱 Tap opens and closes.** In a session, tap the d-pad button.
   Expected: a small pad appears just above the key bar, over the button: ↑ on top, ← ↓ → below, each key about as big as a fingertip. The d-pad button is tinted blue. Tap the button again: the pad goes away and the tint with it. If the button is near the left or right screen edge the pad stays fully on screen.

3. **📱 Arrows work, and the pad stays.** Open the pad. In a shell, press ↑ three times, ↓ once, then ← and → a few times.
   Expected: each press acts at once (on touch down) with a haptic tick (if key bar haptics are on): ↑/↓ walk the history, ←/→ move the cursor. The pad stays open the whole time. Then `vi` a file: all four arrows move the cursor (application cursor mode), also in insert mode.

4. **📱 Hold repeats.** Type a long line, hold ← on the pad.
   Expected: after a short pause the cursor runs left and stops when the finger lifts, as the old arrow buttons did.

5. **📱 Sticky modifiers.** Type `one two three`. Tap Alt (tinted), then ← on the pad.
   Expected: the cursor jumps one word left and Alt turns off; the next ← moves one character. Double-tap Ctrl (locked), press ← twice: two words left each time (in bash), Ctrl stays locked; tap Ctrl to turn it off.

6. **📱 Follows the keyboard and rotation.** With the pad open, hide the keyboard with the bar's keyboard button, show it again, then rotate to landscape and back.
   Expected: the pad stays open and moves with the bar, always directly above it; it never sits over the keyboard. In landscape with the keyboard up, where there is little room, the pad is one row: ← ↑ ↓ →. The terminal's size (rows and columns, e.g. `stty size`) is the same with the pad open and closed.

7. **📱 The terminal around the pad still works.** With the pad open: scroll the terminal with a vertical drag starting right beside the pad (and in the free corners left and right of ↑), tap a link, swipe left/right for the Zellij tabs, pinch.
   Expected: all as without the pad. Only touches on the pad itself are taken by it.

8. **📱 It closes when it should.** Open the pad, then: switch the key page (the `1/2` button); open it again and switch to another session (two-finger swipe); open it again and close the session.
   Expected: the pad is gone each time, and the d-pad button is not tinted when you come back.

9. **📱 Press-and-slide.** With the pad closed: put a finger on the d-pad button, slide straight up and let go over ↓ (the key directly above the button); again, sliding further up to ↑; again, sliding up and left to ←.
   Expected: the pad appears as soon as the finger moves up, the key under the finger dims, and on release that arrow is sent **once** and the pad closes. Sliding up and letting go beside the keys sends nothing and leaves the pad open. With Alt armed, slide to ←: one word left.

10. **📱 The bar still scrolls.** On a page with more keys than fit: drag sideways starting on the d-pad button, and starting on other keys.
    Expected: the page scrolls as before and no pad opens, no key fires. With the pad open, scrolling the page moves the pad along with its button (it stops at the screen edge).

11. **📱 VoiceOver.** Turn VoiceOver on, touch the d-pad button, double tap, then touch the pad's keys.
    Expected: "Arrow keys, hidden, button", hint "Shows or hides the arrow keys"; after the double tap "Arrow keys shown" is announced and the value is "shown". The pad's keys are "Up arrow", "Left arrow", "Down arrow", "Right arrow", each a button with the hint "Repeats while held"; a double tap sends the arrow once.

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) step 9 and 10 together: whether the upward slide is picked up reliably while sideways scrolling from the same button still works (if it is fragile, say which direction fails); (2) step 6: the pad's position during the keyboard animation and after rotation; (3) step 7: touches in the free corners beside ↑; (4) step 11: the double tap on the d-pad button; (5) whether the `dpad` symbol reads well at key size (otherwise change `symbol`, or remove it to show the label).

## Mosh — typing latency and size changes (2026-11-11)

What changed in MoshKit: a key leaves within 1–2 ms (was 8 ms, and up to one send interval after an acknowledgement); host states are acknowledged at once; a frame built on an earlier state is used when it continues what the terminal already got; size changes go to the server one at a time. Linux numbers: `docs/mosh.md`, "Latency" (LAN: Mosh echo about 12 ms behind SSH, all of it in mosh-server).

1. **📱 Typing feel on the LAN.** Same host, one Mosh profile and one SSH profile. In a plain shell type a sentence at normal speed in each, then hold a key so it repeats.
   Expected: no difference you can feel between the two; no stutter, no letters appearing in clumps.

2. **📱 Typing in Zellij and in Claude Code.** The same comparison inside Zellij, then in Claude Code's input box.
   Expected: as in step 1. If Mosh still feels slower here but not in the plain shell, say in which program.

3. **📱 Streaming output.** In each profile run `seq 1 20000`, then let Claude Code print a long answer.
   Expected: Mosh ends on the right screen at the same moment as SSH. On the LAN the scrolling looks alike; over a slow link (mobile data, VPN) Mosh shows fewer intermediate frames than SSH, without lag at the end.

4. **📱 Mobile data.** Switch Wi-Fi off and repeat step 1 over mobile data (or a VPN).
   Expected: each letter appears about one round trip after the key, steadily. Before the change letters often came one or two round trips late and in clumps while typing fast.

5. **📱 Size changes under Mosh.** In Zellij with a full screen (for example `htop` in a pane): show and hide the keyboard several times quickly, pinch the font size smaller and back in one gesture, rotate and rotate back.
   Expected: after each the screen is complete and at the right place within about half a second: no rows shifted up, nothing cut off. (A displaced screen that also appears over SSH is a separate, known problem of the app's own resize path, not of Mosh.)

**Report back:** ✅/❌ per step; for step 1 and 2 "same", "slightly slower" or "clearly slower" is enough. Most uncertain without a device: (1) whether timers and UDP receive on iOS add delay that Linux does not show (step 1 would then still feel slow although the Linux numbers are equal); (2) step 4 on a real mobile link with jitter.

## Voice — send immediately and push to talk

Changes of 2026-11-11 (ADR 0012, "Changes"). After the update the app changes every host whose "After dictation" was **Review before sending** to **Send**, once (the old default cannot be told from a choice). To get review back for a host: host › Edit › Voice input › After dictation › Review before sending.

### A. Send immediately

1. **📱 The default.** Open a session on a host you had not changed (After dictation shows **Send** in its editor). Tap Mic, say "git status", tap Mic again (or Done).
   Expected: `git status ` (one trailing space) appears at the prompt at once; no review field; nothing runs.

2. **📱 New host.** Make a new host. Expected: Voice input shows Mic key **Tap to start and stop**, After dictation **Send**.

3. **📱 Review is still there.** Set After dictation to **Review before sending**, save, dictate. Expected: the review field as before. Close and reopen the app: the host still says Review before sending (the one-time change does not come back). Set it to **Send** again.

4. **📱 Interruption still goes to review.** With **Send**: tap Mic, say a few words, and while it listens swipe up to the app switcher and come back.
   Expected: the words are in the review field with a toast; nothing was sent.

### B. Push to talk

Host › Edit › Voice input › Mic key › **Hold to talk**, After dictation **Send**. Save. (Applies to open sessions too.)

5. **📱 Hold, speak, release.** Rest a finger on the Mic key and keep it there. After the haptic tick say "list the files in this directory", then lift the finger.
   Expected: a moment after the finger is down the panel appears ("Preparing…" at most briefly, then the level meter and "Release to send, slide away to cancel"), the Mic key is tinted, the words appear while you speak. On release: a second tick, "Finishing…" for a moment, then the text is at the prompt with one trailing space, without Enter. The panel is gone.

6. **📱 First words.** Repeat step 5 five times, starting to speak (a) right at the tick and (b) as soon as the finger is down, before the tick.
   Expected: (a) nothing is missing. (b) please report how much of the first word is lost, if any, and roughly how long after touch-down the tick comes.

7. **📱 Send with Enter.** After dictation **Send with Enter**. In Claude Code: hold Mic, say a short prompt, release.
   Expected: the prompt is typed and submitted. In a shell: hold, "echo hello", release: it runs.

8. **📱 Review with a hold.** After dictation **Review before sending**: hold, speak, release.
   Expected: the review field with the text. Set it back to **Send**.

9. **📱 A sideways drag scrolls and does not record.** On a key page that scrolls: put a finger on the Mic key and drag sideways at once; also drag slowly; also flick.
   Expected: the page scrolls each time; no panel, no tick, the Mic key is never tinted, and the orange microphone dot in the status bar never appears.

10. **📱 A tap does nothing.** Tap the Mic key briefly.
    Expected: a toast "Hold to talk"; no panel, no microphone dot.

11. **📱 Holding does not scroll.** Hold Mic until it listens, then move the finger a little left and right while speaking (less than a thumb's width).
    Expected: the page does not scroll, listening goes on, release sends.

12. **📱 Slide to cancel.** Hold Mic, say something, slide the finger up onto the terminal (a good thumb's width or more).
    Expected: the panel says "Release to cancel" in red. Slide back onto the key: it says "Release to send…" again. Slide away again and lift: the panel disappears, nothing is typed. The same by sliding sideways along the bar.

13. **📱 Short hold.** Hold Mic just until the tick and lift without speaking; then lift even earlier, right when the panel appears.
    Expected: "Nothing was recognised." in the first case at most; in the second the panel just goes away. Nothing is typed either time.

14. **📱 Either page, and the d-pad.** Put a Mic button on the second key page (or use a bar that has one there) and repeat step 5 from it. Open the arrow pad, then hold Mic and dictate.
    Expected: the same behaviour; the arrow pad stays open and works afterwards.

15. **📱 Interruption while holding.** Hold Mic, speak, and with another finger swipe up from the bottom edge to the app switcher (or have a call come in).
    Expected: listening stops; back in the app the words are in the review field; nothing was sent.

16. **First use (if you can reset it).** Settings › Privacy & Security › Microphone: there is no way to reset one app, so only on a fresh install: hold Mic.
    Expected: the microphone question appears; after Allow nothing is recorded and no panel stays. Hold again: it listens. With a language whose model is missing: the hold shows the download question; after the download a toast says the model is installed; hold again to dictate.

17. **VoiceOver.** With VoiceOver on, touch the Mic key and double tap; speak; double tap again.
    Expected: "Dictate, button", hint "Hold to talk, release to send. With VoiceOver: double tap to start, double tap again to stop." It starts on the first double tap and ends (and sends) on the second.

18. **📱 Back to tapping.** Mic key › **Tap to start and stop**. Tap Mic, speak, tap Mic.
    Expected: as in step 1; holding the key does nothing special any more.

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) steps 9 and 11: the hand-over between the scrolling strip and the held key (if a slow drag starts the microphone, or a hold is cut off by a scroll, say which); (2) step 6: clipped first words, and whether the 0.15 s rest feels too long or too short; (3) step 5: that the release always ends the dictation (if the panel ever stays in "Listening…" after the finger is up, tap Cancel and report); (4) step 12: the cancel distance; (5) step 16.

## Text selection and copy

Selecting text in the terminal and copying it (ADR 0016). Nothing here has run on a device. Hosts: `Docker` (plain shell, scroll mode local scrollback: ⋯ › Scroll › Local scrollback) and `Dev box` (Zellij + Claude Code). Have Notes (or any text field) at hand to paste into.

1. **📱 Word, handles, menu, Copy.** In `Docker` run `echo hello brave world /home/tester/file.txt foo-bar_baz`. Long-press `brave` (about half a second) and lift the finger.
   Expected: a short buzz; `brave` is highlighted in blue with a handle at each end (knob above the start, below the end); a menu appears at the word: **Copy · Select line · Select all on screen**. Tap **Copy**: toast "Copied 5 characters", highlight and handles are gone. Paste into Notes: `brave`.

2. **Paths and identifiers.** Long-press inside `/home/tester/file.txt`, then inside `foo-bar_baz`.
   Expected: the whole path and the whole identifier are selected (each is one word).

3. **📱 Extend with the same finger.** Long-press `brave` and, without lifting, drag right and down over other lines, then back left before the word.
   Expected: the selection grows from the word to the finger, cell by cell, and across rows; coming back, `brave` always stays selected. No menu while the finger is down; it appears on lifting.

4. **📱 Handles.** With a selection, drag the end handle right and down; drag the start handle left; drag the start handle past the end handle.
   Expected: each end follows its handle. Past the other handle the two swap and the finger keeps dragging what is now the end. The handle does not jump when grabbed by its knob. A drag that starts on the text between the handles (not on a handle) scrolls instead.

5. **📱 Wrapped line vs. real line ends.** Run `echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; echo second; echo third` (the `a`s must wrap). Select from the first `a` to `third` and Copy. Paste into Notes.
   Expected: the `a`s are **one** line (no line break where the terminal wrapped), then `second` and `third` on lines of their own. No trailing spaces.

6. **Menu: Select line, Select all on screen, Open link.** Long-press a word of a wrapped line → **Select line**. Then **Select all on screen**. Then `echo https://example.com/path`, long-press the URL → sheet → **Select text**.
   Expected: Select line takes the whole wrapped line without leading/trailing blanks and the menu comes back. Select all on screen highlights the whole screen. The link sheet has **Open / Copy / Select text / Cancel**; Select text highlights the URL and the menu now also has **Open link**, which opens it like a tap would.

7. **📱 Zellij + Claude Code while it streams.** On `Dev box`, ask Claude Code something with a long answer. While it is streaming (spinner running), long-press a word in an earlier part of the answer, adjust a handle, Copy.
   Expected: the selection is usable while the screen updates: handles and highlight do not flicker or vanish because of the spinner; the pasted text is what was highlighted. (If the answer scrolls the selected rows away, the highlight stays on the same screen cells and Copy takes what those cells show then. That is the documented behaviour; say if it is confusing.) Zellij's pane borders are selected like any character.

8. **Wheel scrolling under Zellij still works.** With a selection in Zellij, drag vertically outside the handles.
   Expected: the pane scrolls (wheel events) as without a selection; the highlight stays where it is on screen. Swiping left/right does **not** switch the Zellij tab while a selection exists; after ending it, it does again.

9. **📱 Local scrollback and auto-scroll.** In `Docker` (local scrollback) run `seq 1 300`. Long-press a number near the top and drag the finger to the top edge and hold it there; then drag an end handle to the bottom edge and hold.
   Expected: near an edge the scrollback scrolls by itself (about 16 rows per second) and the selection grows with it; it stops at either end and when the finger leaves the edge. With a selection, a normal vertical drag scrolls and the highlight moves with its text; scrolled out of view and back, it is still there. Copy gives all the selected numbers, one per line.

10. **New output on a plain shell.** Select a word, then let output arrive (e.g. start `sleep 2; seq 1 5` before selecting).
    Expected: the highlight moves up with its text; the copied text is the word.

11. **📱 ⋯ › Select text.** ⋯ → **Select text**. Toast "Drag over the text to select it…". Drag across some text. Again ⋯ → Select text, then just tap.
    Expected: the drag selects from where it began to the finger, then handles and menu as usual. The tap cancels (nothing selected, taps work normally again).

12. **Leaving.** With a selection: (a) tap outside it; (b) tap inside it; (c) type a letter; (d) press a key bar key; (e) tap Ctrl on the key bar; (f) switch to another session and back; (g) rotate the phone.
    Expected: (a) selection gone, nothing else happens (keyboard unchanged, no link opens); (b) the menu comes back; (c), (d) the key is sent as always and the selection is gone; (e) Ctrl arms, the selection stays; (f), (g) the selection is gone.

13. **Colours.** Select text with a dark theme (Dracula) and a light one (Solarized Light or Catppuccin Latte). Then theme editor → **Own selection colour** on, pick a colour, Save.
    Expected: the highlight is clearly visible on both and the text under it stays readable; handles are blue. With an own colour the highlight has that colour (translucent) in the open session at once; `config.toml` has `selection = "#…"` for the theme. Switching it off removes the key.

14. **📱 `long_press = "paste"`.** Settings → Gesture maps → Default → Long press → Paste → Save (or the line in `config.toml`). In the session: long-press an empty area; long-press a word.
    Expected: empty area → buzz and the paste flow; word → selection. While a selection exists, a long press on an empty area does nothing. Set it back.

15. **Mosh.** Repeat steps 1 and 4 in a Mosh session.
    Expected: identical.

16. **Hardware keyboard (if at hand).** With a selection, ⌘C.
    Expected: copied, toast, selection gone.

17. **VoiceOver.** VoiceOver on, focus the terminal, swipe up/down to the actions.
    Expected: **Copy visible text** and **Copy last line** (plus "Jump to the latest output" when scrolled back). Each copies and announces "Copied N characters". Copy last line at a shell prompt gives the prompt line; after a command's output with the cursor on an empty prompt, the prompt.

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) step 12a: whether the tap that closes the menu also ends the selection, or a second tap is needed; (2) steps 3–4: the long-press drag and the handle targets next to scrolling (a handle that cannot be grabbed, or a scroll that grabs one); (3) the menu: that it appears at all, where it sits, and that it follows or hides sensibly while the text scrolls (steps 8–10); (4) step 7 under a streaming Claude Code; (5) step 9's auto-scroll speed; (6) step 13's colours, especially Solarized.

## Live config refresh

Open sessions follow `config.toml` (ADR 0013, change of 2026-11-11). Nothing here has run on a device. Open a session to `Docker` and one to `Dev box` first.

1. **📱 Key bar edit reaches the open session.** In the `Dev box` session: ⋯ › Hosts → Settings → Key bars → Claude Code + Zellij → add a button (label `^D`, key `d` with Ctrl), move it to the front → Save → back to the session (Live sessions on the home screen).
   Expected: the bar shows `^D` first, without a reconnect (no chip, the screen did not repaint); it sends Ctrl+D. The other session that uses this bar has it too.

2. **Page, arrow pad, modifiers.** Show key page 2 and open the arrow pad on page 1 first (two tries). Lock Ctrl (double tap). Then edit the bar as in step 1 (move a button) and return.
   Expected: the bar is still on page 2 (if you were there); the arrow pad is closed; Ctrl is still locked (highlighted). Now remove the Ctrl button from the bar and save: back in the session Ctrl is off (type a letter: no control character).

3. **📱 Gesture map and scroll preset.** Settings → Gesture maps → Default → Double tap → Key `Esc` → Save. Edit host `Docker` → Scrolling → Apply preset… → Local scrollback → Save. Return to the `Docker` session.
   Expected: a double tap sends Esc (`cat -v`: `^[`); a vertical drag now scrolls the local scrollback, and ⋯ › Scroll shows Local scrollback. Undo both.

4. **Theme, paste rule, clipboard, links.** Point host `Docker` at another theme and save; switch **Ask before pasting several lines** off; set OSC 52 to Deny; Settings → General → Links open → Copy only.
   Expected: back in the session: the new colours and font; a multi-line paste goes out without asking; the OSC 52 one-liner of M5/M7 gives "ignored" once; a tap on a link copies it.

5. **📱 Hand edit with a session open.** With the `Docker` session on screen, switch to the Files app → On My iPhone › Moshammer › `config.toml`, change a button label of the session's key bar, save, switch back to Moshammer.
   Expected: the bar shows the new label a moment after the app is active again; no reconnect.

6. **📱 Broken file with a session open.** Same, but break the file (e.g. delete a closing quote) and switch back.
   Expected: the session is untouched (bar, gestures, colours as before; it keeps working); a toast "config.toml has errors and was not loaded. Open sessions keep their settings." ⋯ › Hosts: the screen shows the config problems with Retry / Open defaults, and **Back to the open sessions** returns to the terminal. Tapping **Always for this host** on a clipboard card (or toggling DE/EN) in this state says "Not saved: config.toml has errors…" and does not overwrite the file. Fix the file, return: the session follows it again.

7. **Host edited or deleted under a session.** Edit host `Docker`: change the port to a wrong one, save; return to its session. Then set it right again. Then delete the host `Docker` while its session is open.
   Expected: the session stays connected after the port change (nothing reconnects); only a later reconnect would use the new port (try: break the connection, e.g. `kill -9 $$` on a plain shell reconnects to the wrong port and fails; fix the port, Retry works). After deleting the host: the session keeps running; ⋯ › Sessions… shows "host no longer in config" under it; nothing crashes; closing it works. Changing a host's Transport (SSH ↔ Mosh) does not change its open sessions; a new session uses it.

8. **Renamed host.** Rename `Dev box` (the display name, not the id) and save.
   Expected: the session list and the switch toast ("2/3 · …") show the new name.

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) steps 5–6: that the file is re-read when the app becomes active with the terminal on screen (and that the toast is seen after Face ID); (2) step 2: page, arrow pad and locked modifier across the rebuild; (3) step 3: the scroll mode switching under a session that has a mode picked in ⋯; (4) step 7's reconnect with changed fields.

## Config backup and host sync

ADR 0017. Nothing here has run on a device. You need a host with a key bar you can recognise, the dev box (`192.0.2.10`, user `alice`) as a host in the app with a session opened to it once (so its host key is known), and a coding agent on the dev box (Claude Code) for step 9.

1. **📱 A backup exists.** Change any setting (e.g. Settings → Key bar haptics off and on). Settings → Import and export → **Backup in Keychain**.
   Expected: "Last backup" shows the current time; "Contains" matches your hosts, key bars and themes; "Known hosts" shows a number.

2. **📱 Reinstall → restore prompt.** Note your hosts and one custom key bar button. Delete Moshammer from the iPhone (long-press the icon → Remove App → Delete App). Install it again (`xtool dev`) and open it.
   Expected: after Face ID (or at once, see the report line), a screen "Restore your Moshammer settings?" with the backup's date, the number of hosts, key bars, themes and known hosts. No `config.toml` exists yet in Files.

3. **📱 Restore.** Tap **Restore**.
   Expected: the home screen with all hosts; key bars, gesture maps and themes as before (open a session: the custom button is there). Keys (the key symbol) are all still present. Settings → Known hosts lists the hosts you had confirmed, and connecting to the dev box does **not** ask for its host key again. A saved password still works. Files › On My iPhone › Moshammer has `config.toml`.

4. **Start fresh keeps the backup.** Delete and reinstall again; this time tap **Start fresh**.
   Expected: the defaults (no hosts). Settings → Import and export → Backup in Keychain still shows the **old** date and counts. Close and reopen the app: still the old backup. **Restore backup…** → the confirmation names the date and counts → **Replace everything** → the hosts are back and `config.toml.bak` holds the defaults. (Had you changed a setting first, the backup would have been replaced by the fresh config: try that last, if at all.)

5. **Delete backup.** Backup in Keychain → **Delete backup** → confirm.
   Expected: "No backup yet…". Change a setting: a new backup with the current time appears.

6. **📱 Turn on the sync and push.** Settings → **Config sync** → switch on → Host: the dev box → path stays `~/.config/moshammer/config.toml` → **Use this host and path** → **Push current config to the host**.
   Expected: the status line says "Valid — the phone's changes were sent to the host"; "Last in sync" shows the time. On the dev box: `ls -ld ~/.config/moshammer ~/.config/moshammer/config.toml` shows `drwx------` (if the folder was new) and `-rw-------`, and no `config.toml.tmp.*` beside it. `diff` against an export of the phone's config shows no difference.

7. **Check now.** Tap **Check now**.
   Expected: a spinner for a moment, then "Valid — no changes". **Copy path** puts `~/.config/moshammer/config.toml` on the clipboard.

8. **📱 A hand edit on the host → review → Apply, live.** Keep a session to the dev box open in the app. On the dev box add one line to the `buttons = [` list of the first `[[keybars.pages]]` in `~/.config/moshammer/config.toml`: `{ label = "gs", action = { text = "git status", enter = true } },` and a `# comment` line anywhere. Bring Moshammer to the foreground (wait more than five minutes, or go to Settings → Config sync → **Check now**).
   Expected: "Valid — 1 change to review"; the home screen shows a "Config sync" row and the Settings gear has a dot. The sync screen lists under "Changes from the host" › Key bars: `… page 1 "Main": added button "gs": types "git status" + Enter`. Nothing has changed in the open session yet. **Copy change summary** → paste somewhere: the same text. Tap **Apply** → status "Valid — no changes"; switch to the open session: the `gs` button is on its key bar without a reconnect and types `git status⏎`. On the dev box the file still has the comment (nothing was written back).

9. **📱 The same through an agent.** Config sync → **Copy agent instructions**. On the dev box paste them into Claude Code and add: "Add a key bar button labelled `ll` that types `ls -la` and presses Enter." When it says it is done, return to the app → **Check now** → review → **Apply**.
   Expected: the pasted text names the path and contains the reference (tables, keys, actions, examples); the agent edits the file without asking for a tool; the review shows `added button "ll": types "ls -la" + Enter`; after Apply the button works in the open session.

10. **📱 An invalid edit.** On the dev box break the file: change a host's `port = 22` to `port = 70000`, and in another try delete a closing quote. **Check now** each time.
    Expected: "Not valid — 1 problem; nothing was applied", the problem with its path (`profiles[0].port: 70000 is not a valid port; use 1–65535`), or for the quote "line N, column M". Your config and the open session are unchanged. **Copy issues** → paste: a message that names the file, lists the problem as `path: message` and ends with what to do. Fix the file on the host → Check now → "Valid — no changes" (or the review, if something else changed).

11. **A sensitive change is marked.** On the dev box change a host's `startup_command` (or `host`). Check now.
    Expected: the line is listed first under Hosts with a shield symbol; the footer says "… 1 of them sensitive". Discard it: **Discard: overwrite the host file with my config…** → confirm → "Valid — the phone's changes were sent to the host", and the host's file has the old value again.

12. **📱 A change on the phone is pushed by itself.** In the app add a key bar button and save. Wait a few seconds.
    Expected: Config sync shows "Valid — the phone's changes were sent to the host" and the file on the dev box has the button (and no comments any more: the app writes its own format).

13. **📱 Conflict.** Change something on the host (add a button `a`) **and**, before checking, something else in the app with the dev box unreachable (Wi-Fi off), then Wi-Fi on → Check now.
    Expected: "Valid, but the phone's config changed too — choose which version to keep"; the screen shows "Changed on the host" and "Changed on the iPhone" separately. Try each in turn (repeat the set-up): **Use host version** (your phone change is gone, `config.toml.bak` has it); **Use phone version (overwrite host)…** (the host's button is gone); **Keep both (merge)…** (the import preview opens with "Host version (config.host.toml)"; import → both changes are in the app; the status is still a conflict until you tap Use phone version; Files has `config.host.toml`).

14. **📱 Airplane mode → quiet "pending".** Airplane mode on. Change a setting in the app and save. Look at Config sync after a few seconds. Then airplane mode off and bring the app to the foreground again.
    Expected: no alert, no prompt anywhere; the status reads "Pending push — Host not reachable: …". After the network is back and the app returns to the foreground: "Valid — the phone's changes were sent to the host" by itself.

15. **No prompts under the lock.** With the sync on and a host whose password is not saved (or after restarting the app, when a typed password is forgotten), lock and unlock the app.
    Expected: no password prompt and no host key question appear from the sync; the status says "Needs sign-in: …". Opening a session to that host (which asks for the password) and then Check now works.

16. **The sync cannot be redirected by the file.** On the dev box add `[sync]` with `enabled = true` and `remote_path = "/tmp/x"` to the file; in another try change the dev box host's `host =` to another address. Check now, Apply.
    Expected: first: the review shows "unknown top-level keys changed: sync" and a warning; after Apply the sync screen still shows your host and path. Second: the review marks the host change as sensitive; after Apply the sync screen says "The sync host's address changed" with Was/Now and syncs nothing until you tap **Sync with the new address** (or change the host back).

17. **Turn the sync off.** Switch Config sync off.
    Expected: status "Off"; the file on the dev box and `config.toml` on the phone are both unchanged; edits on either side no longer reach the other. The home screen row and the dot are gone.

**Report back:** ✅/❌ per step. Most uncertain without a device, ranked: (1) step 2: that the Keychain backup is readable on the first launch after a reinstall and the prompt appears (Keychain items of a free-signed app surviving a delete, with the same access group after re-signing); (2) step 8/14: the automatic check after unlock and on return to the foreground (the lock cover's timing, the five-minute limit) and that it stays silent offline; (3) step 6: sign-in for the sync with your key type (Secure Enclave keys must sign without a prompt) and the modes on the host; (4) step 13: the conflict screen's three choices, especially the import preview sheet opening from this screen; (5) step 3: known hosts restored before the first connection; (6) layout of the long sync screen and the "Copied" feedback.

## Mosh — waking from sleep

Change of 2026-11-11 (ADR 0011 "Changes", `docs/mosh.md` "Waking up"). A profile with
`transport = "mosh"` (the dev box over Tailscale is the interesting one), a session on screen,
something on it that changes by itself helps (`watch -n1 date`, or a Zellij pane with a clock).

1. **📱 30 seconds.** Lock the phone, wait 30 s, unlock (and pass the app lock).
   Expected: the last screen is there at once and is current within a blink (the clock jumps to
   the present); **no chip**, nothing dimmed; the first key you type is echoed immediately.

2. **📱 10 minutes.** The same with 10 minutes.
   Expected: the same. This is the case that used to show a chip for 2–3 s.

3. **📱 1 hour.** The same with an hour (or over night).
   Expected: the same if iOS kept the app. If iOS ended it meanwhile, step 5's result.

4. **📱 Wi-Fi → cellular while locked.** Lock the phone, walk out of Wi-Fi range (or switch
   Wi-Fi off in Control Centre before unlocking), unlock.
   Expected: as step 1; at most a short pause before the clock catches up. If there is no
   network at all: after about 2 s the chip "No network — the session waits", and it goes away
   by itself when the network is back.

5. **📱 After iOS ended the app.** With the session open, swipe the app away in the app
   switcher. Open it again.
   Expected: the session comes back by itself with the chip **"Resuming…"** (not
   "Reconnecting…") and the screen is repainted within about a second; the shell or Zellij
   session is the same one (a command typed before is still on screen).

6. **Typing through it.** Repeat step 2 and start typing the moment the screen appears.
   Expected: every key arrives, in order, none twice.

**Report back:** ✅/❌ per step. If a chip does appear on return, please note: its **exact
text** ("No contact for N s…", "No network — the session waits", "Resuming…", "Reconnecting…",
"Mosh unreachable … — using SSH"), **how long the phone was asleep**, for how long the chip
stayed, whether the screen was dimmed, and what the session's row says in ⋯ › Sessions…
("Connected", "Connected over SSH (Mosh unavailable)", "No contact"). "Reconnecting…" on a
session that the list calls "Connected over SSH" is the SSH fallback at work (then **Retry
Mosh** in the ⋯ menu is the thing to try, and the earlier "using SSH" chip said why).
Not verifiable on Linux: what iOS does to the UDP socket of a suspended app, whether timers
that became due fire before `willEnterForeground`, and the order of that notification and
the unlock.

## Terminal menu (ADR 0018)

The ⋯ menu of the terminal screen is configurable: Settings › Menus, `[[menus]]` in
config.toml. None of this ran on a device. Have a host with a Zellij session open for most
steps, and a second host (or a second session) for steps 1 and 9.

1. **📱 Default menu unchanged after the update.** Update the app over an installation whose
   config.toml has no `[[menus]]`. Open a session, tap ⋯.
   Expected: the menu is the one from before: Sessions…, (other sessions), Hosts | Select text |
   Debug HUD, Scroll | Appearance…, Larger text (N pt), Smaller text | Close session; Reconnect
   now appears only while disconnected, Retry Mosh only on the SSH fallback, Save size to
   theme only after a pinch. Every entry does what it did. **The button is more translucent
   than before** (opacity 0.45 instead of 0.65) and should turn fully opaque while the menu
   is open; the right end of Zellij's tab bar should be readable under it. config.toml is
   unchanged (no `[[menus]]` appears until you add one). Settings › Menus says "Built-in"
   and the list is empty with a note about the built-in menu.

2. **📱 A custom entry that types `git status⏎`.** Settings › Menus › + › Default, open it,
   Add item › Entry of your own…: label `git status`, symbol `terminal`, action Text
   `git status` with Enter. Save. In a session, ⋯ › git status.
   Expected: the command is typed and run. In config.toml the menu has
   `{ action = { enter = true, text = "git status" }, label = "git status", symbol = "terminal" }`.
   While the session is disconnected the entry is greyed out.

3. **📱 Reorder.** In the editor drag "git status" to the top (touch and hold, or Edit). Save.
   Expected: it is the first entry of the ⋯ menu. The editor's preview showed the same before
   saving.

4. **📱 Remove an item.** Swipe "Debug HUD" away, save.
   Expected: gone from the menu; a three-finger tap still toggles the HUD. Add it back with
   Add item › Built-in item… (the picker lists every built-in with a description).

5. **📱 A submenu with Zellij actions.** Add item › Submenu, name it `Zellij`; in its section
   add entries: "New tab" (Zellij action `new_tab`), "Scroll mode" (`scroll_mode`). Save.
   Expected: ⋯ › Zellij › New tab opens a Zellij tab. Touch and hold an item in the editor:
   "Move to submenu “Zellij”" moves it there, "Move out of the submenu" back.

6. **📱 Button to the top left, translucent.** Button: Position Top left, Opacity 20 %, Style
   Minimal. Save.
   Expected: three small dots at the top left without a disc, barely visible, fully visible
   while the menu is open, easy enough to hit. Try Bottom right too: the button sits just
   above the key bar, also with the keyboard up and in landscape.

7. **📱 Hidden, with `open_menu` on a key bar button and on a gesture.** Key bar editor: add a
   button, label `Menu`, symbol `ellipsis`, action "Open terminal menu". Gesture map: Two-finger
   tap = "Open terminal menu". Then menu editor: Position Hidden. Save.
   Expected: no ⋯ button. The key and the two-finger tap each bring the menu up as a sheet
   with the same entries (groups, the Zellij submenu as a disclosure row, the scroll picker,
   the HUD switch). Choosing Sessions… closes the sheet and opens the session picker; the HUD
   switch works with the sheet open; after the sheet the keyboard is as it was. VoiceOver
   reads the key as "Terminal options".

8. **📱 Hidden WITHOUT any `open_menu`.** Remove the key and the gesture again (menu still
   hidden).
   Expected: the menu editor's Button section warns in orange and names the host; the ⋯
   button is back at the top right in the terminal. A hand-edited file in that state loads
   with a warning on `profiles[N].menu`, not an error.

9. **📱 Live refresh in an open session.** With a session on screen, edit config.toml in the
   Files app (add `"paste"` to the menu's `items`, or change `button_position`), return to
   the app. Also: change the menu in Settings and go back to the session.
   Expected: the open session shows the new menu and button at once, without reconnecting;
   a second open session of another host with its own menu is untouched.

10. **📱 Edit by an agent via config sync.** With config sync on: paste the agent instructions
    to the agent on the host and ask "add a menu entry that types `git pull` and presses
    Enter". Settings › Config sync › Check now.
    Expected: "Valid", and the review lists under **Menus** a line such as
    `Default (default): added "git pull": types "git pull" + Enter` (for a file without
    `[[menus]]`: `added Default (default): …` with the entry). Apply: the open session's menu
    has the entry. A wrong built-in name gives an issue that lists the allowed names.

**Report back:** ✅/❌ per step, and for step 1 and 6 whether the button really turns opaque
while the menu is open and returns to translucent afterwards (if it stays opaque: for how
long), and for step 6 whether the bottom positions clear the key bar.

## SSH — waking from sleep

Change of 2026-11-11 (ADR 0010 "Changes"). Three SSH sessions (`transport = "ssh"`), each with
Zellij as the startup command (or opened through the Zellij picker), ideally to the dev box
over Tailscale **and** to a host reached without a VPN (home router / cellular NAT). Session 2
on screen. Something that changes by itself helps (a Zellij pane with `watch -n1 date`).

1. **📱 30 seconds.** Lock the phone, wait 30 s, unlock (and pass the app lock).
   Expected: the last screen is there at once. If the connection survived: nothing happens at
   all (no chip, no dimming, the clock just carries on). If it did not: within about a second
   the screen is replaced by Zellij's repaint of the same session (the clock jumps), with no
   blank or black frame in between; a "Reconnecting…" chip appears only if that takes longer
   than about half a second, and never flashes up for a moment before nothing happens.

2. **📱 2 minutes.** The same with 2 minutes.
   Expected: as step 1. Note how long until the session on screen reacts to a key.

3. **📱 10 minutes.** The same with 10 minutes (the case that used to show "Reconnecting…"
   for 3–4 s).
   Expected: usable within about 1 s on Wi-Fi, 1–2 s on cellular; no blank frame at the swap.

4. **📱 The other sessions.** After step 3, open ⋯ › Sessions… right away and switch to
   session 1 and 3.
   Expected: both are already back (or come back within a second), each showing its own
   Zellij session; no prompt of any kind.

5. **📱 Typing in the first second.** Repeat step 3; the moment the screen appears, type
   `echo hi` (without Enter) quickly, then wait.
   Expected: the characters appear in the shell line of the same pane, once each and in
   order, also when the session reconnected (they arrive together with the repaint). If you
   type *after* "Reconnecting…" appeared, those keys are dropped (by design); the earlier ones
   still arrive. A session **without** a startup command (plain shell) never gets keys typed
   before the reconnect.

6. **📱 Short switch.** Switch to another app for 5 s and back.
   Expected: nothing visible at all; the first key is echoed at once.

**Report back:** ✅/❌ per step, and per lock duration (30 s / 2 min / 10 min) and per host
(Tailscale / no VPN): the **time until the visible session is usable** (a typed key echoes),
**whether a chip appeared** (its exact text and for how long), **whether the screen flashed,
went blank or black during the swap**, and **what happened to characters typed during the
first second** (arrived / missing / doubled). If a session ended up in "Offline — retry in
N s" or "Authentication needed" after unlocking, which one and after how long.
Not verifiable on Linux: what iOS does to the TCP socket of a suspended app, Keychain and
Secure Enclave time per reconnect, the order of `willEnterForeground` and the first network
events, and everything visual.

## Mosh — continuous output (ADR 0019)

Before: while a remote program printed without pause, a Mosh session over a link slower
than a LAN showed about every second frame the server sent (45 ms between updates at 20 ms
one-way delay, 124 ms at 60 ms; the stock client 22 and 62 ms). Now every frame is shown
(`docs/mosh.md`, "Continuous output"). On Linux the frames are counted; how it looks is only
visible on the phone. Use a **Mosh profile over cellular or Tailscale** (round trip above
40 ms; on the home Wi-Fi nothing was ever dropped), the same host once with the previous
build if you want to compare.

1. **📱 Scrolling output.** In a plain shell (no Zellij): `seq 1 100000`.
   Expected: the numbers run evenly, without a visible stutter of two different rhythms;
   when it stops, the last number is 100000 and the prompt is below it. Scroll up: the
   local scrollback holds some of the numbers, with gaps (Mosh sends the screen, not the
   stream: as before).

2. **📱 A streaming answer.** In Zellij, ask Claude Code something with a long answer.
   Expected: the text grows in small steps, like over SSH with a little delay; no steps of
   several lines at once where the previous build made them. Nothing garbled when it is
   done: colors, the box around the prompt, the status line are as over SSH (compare with
   `clear` + redraw, or detach and attach, if in doubt: nothing may change).

3. **📱 `top` in a Zellij pane.** `top -d 0.5`, a second pane beside it with a shell; type
   in the shell while `top` updates.
   Expected: `top` refreshes twice a second without tearing; typing echoes as before; pane
   borders and the tab bar stay intact; `q`, then `clear`: clean screen.

4. **📱 Selection while output streams.** `for i in $(seq 1 600); do echo line $i; sleep 0.05; done`,
   and while it runs: long-press a word, extend the selection, Copy; paste somewhere.
   Expected: the selection behaves as over SSH (it follows its text while the screen
   scrolls, and ends when its text is overwritten); the pasted text is what was selected.

5. **📱 Bell and clipboard once.** With output running (step 4's loop in one pane), in
   another pane: `printf '\a'`, then `printf '\033]52;c;%s\007' "$(printf 'from mosh' | base64)"`.
   Expected: one bell (haptic or sound, as configured), not two or three; the clipboard
   notice appears once and the clipboard holds `from mosh`.

6. **📱 Rotation and keyboard during output.** While `seq 1 100000` runs, rotate the phone
   and back, show and hide the keyboard.
   Expected: after each change the screen is whole within a moment (no leftovers of the
   old size, no doubled rows), and output goes on.

7. **📱 Emoji and CJK.** `printf 'ab🇩🇪cd 漢字 é 👍🏽 done\n'`, then let output scroll
   past it (`seq 1 30`).
   Expected: the line stays as it was drawn while it scrolls up (no characters shifting
   by a cell when the row moves).

**Report back:** ✅/❌ per step; for step 1 and 2 whether it is **smoother than before** on
that link (and which link: cellular / Tailscale, with the round trip if you know it); any
**garbled cell, wrong color or leftover text** with what was running; and for step 5 **how
many bells and clipboard notices**.
Not verifiable on Linux: how the cadence looks on the phone's display and renderer, CPU and
battery on the phone (measured here: tens of microseconds per frame, `docs/mosh.md`
"Cost"), and remote programs other than the ones tested (a sequence the screen model does
not know costs smoothness until the next size change, not correctness).

## Output frame rate (ADR 0021)

1. 📱 Open a session, three-finger tap for the HUD, run `seq 1 200000`.
   Expected: the HUD's `fps` is about 30 while the numbers run; the output looks fluid.
2. 📱 While `seq` runs (or in a Claude Code stream), type.
   Expected: the characters appear as promptly as before.
3. 📱 Scroll back with the finger and let it coast, during output and without.
   Expected: scrolling is as smooth as before (the HUD shows more than 30 fps while it moves).
4. 📱 Settings › General › Output frame rate › No limit, back to the open session, `seq 1 200000`.
   Expected: `fps` is back at the display's rate, without reconnecting. `config.toml` has `output_fps = 120`.
5. 📱 Set it to 15 per second, repeat step 1.
   Expected: about 15 fps, visibly coarser. Set it back to 30: the key disappears from `config.toml`.
6. 📱 Compare warmth/battery after a few minutes of streaming output at 30 and at No limit, if curious.

## Mosh — predictive local echo (ADR 0020)

A host with `transport = "mosh"`, on a slow link: cellular, or Tailscale over cellular
(round trip 100 ms or more: guesses are then underlined until the host confirms them).
Have the same host on Wi-Fi in the LAN for the last steps.
"At once" below means: with the key press, not noticeably after it.

1. **📱 Typing at a shell prompt, slow link.** Plain shell (no Zellij). Type `echo hello world`
   at a normal pace, do not press Enter yet.
   Expected: the first character appears after the usual delay; from the second or third
   on, every character appears at once, underlined for a moment (until the host has
   confirmed it). No character appears twice, none vanishes.
   Press Enter: `hello world` is printed, the next prompt is clean.

2. **📱 Backspace and cursor keys.** Type `git statsu`, backspace twice, type `us`. Then
   cursor left four times (arrow pad), type `X`, backspace.
   Expected: backspace removes the last character at once; with the cursor inside the word
   the rest of the word moves with what is typed; after a moment (one round trip) nothing
   changes any more, and the line reads `git status`.

3. **📱 A password prompt.** `sudo -k; sudo true` (or `read -s x`), type a few characters.
   Expected: **nothing** appears, not even for a moment, and the cursor does not move.
   Enter, then type at the next prompt: the first character waits for the host again,
   the following ones appear at once.

4. **📱 In Zellij, a shell pane.** Type a command in a pane with a frame; type a long line
   up to the pane's right edge and past it.
   Expected: characters appear at once; the pane's frame is never overwritten, not even
   briefly; at the edge the line wraps as it does over SSH (the characters around the
   wrap may come with the usual delay).

5. **📱 Claude Code in Zellij.** Type a prompt of two or three lines, with corrections.
   Expected: typing feels immediate after the first characters; where the input box wraps
   a word, at most one character shows briefly at the old place and is put right; the box's
   border stays intact. Report if characters flicker on every line break.

6. **📱 An editor.** `vim` (or `nano`): move around in command mode (`j`, `k`, `x`, `dd`),
   then `i` and type text, Escape, `:q!`.
   Expected: no command letter is ever shown as text; in insert mode typing appears at
   once after the first character or two; after Escape again nothing is shown as text.

7. **📱 `less` and a search.** `seq 1 500 | less`, then `j`, space, `/250`, Enter, `q`.
   Expected: no stray `j` on screen; the search pattern is echoed in the last row; the
   screen after the search is the one over SSH.

8. **📱 A very slow or failing link.** Turn on airplane mode for 5 s while typing a word
   (or walk into a dead spot).
   Expected: what was typed stays visible and underlined;
   when the link is back the underline goes and the line is as typed. Nothing typed is
   lost or doubled.

9. **📱 Fast link.** Same host on Wi-Fi in the LAN (round trip below 25 ms). Type at the prompt.
   Expected: exactly as before this feature: characters come from the host, no underline,
   no flicker.

10. **📱 The setting.** Hosts › the host › Mosh › Local echo. With a session open on the slow
    link: set *Never*, go back to the session and type; set *Always*; set *On slow connections*.
    Expected: *Never*: every character comes with the link's delay (as in the previous
    build). *Always*: characters appear at once, also on Wi-Fi. No reconnect in between.
    `config.toml` has `prediction = "never"` / `"always"` under `[profiles.mosh]`, and no such key for
    *On slow connections*.

11. **📱 Rotation and keyboard while typing.** Type half a command, rotate the phone, type on.
    Expected: after the rotation the line is whole; typing continues to appear at once
    after a character or two.

**Report back:** ✅/❌ per step, the link (cellular / Tailscale, round trip if known), and
for any ❌: what was typed, what appeared and for how long. Most interesting: step 3
(anything visible at a password prompt is a bug to report at once), step 5 (how often a
character flickers in Claude Code's input), and whether typing on the slow link feels
like a local terminal.
Not verifiable on Linux: how a guess that is taken back looks on the phone's display at
its frame rate (here it is one chunk of output per frame of the server), remote programs
other than bash, `less`, Zellij and a modal test editor, and real cellular jitter.

## Walking mode (ADR 0023, 0024)

A host with Zellij 0.44 or newer (`zellij --version`), reachable over SSH (also for a Mosh
profile: the side channel is SSH). In one Zellij session, here `work`, two tabs named
`backend` and `frontend`, each with Claude Code running and idle, and a third tab with a
plain shell. In the app: a session opened through the grid symbol › `work` (or a profile
whose startup command is `zellij attach -c work`). Headphones with a button (AirPods or a
wired headset). Sample login in the steps: `alice@192.0.2.10`.

### A. Setting and start screen

1. 📱 Settings: look for a section "Walking mode". Home screen and session drawer.
   Expected: the toggle is off; neither the home screen nor the drawer has a "Walking mode"
   entry; "Read back before sending" is not shown.
2. 📱 Turn "Walking mode" on.
   Expected: "Read back before sending" appears (off). `config.toml` has `walking_mode = true`
   under `[app]`. With a session open, the home screen (below the live sessions) and the
   session drawer (⋯ › Sessions) both show "Walking mode". The toggle and both entries
   carry an orange "BETA" badge after the name, and the Settings footer begins "Beta:
   walking mode is still changing". VoiceOver reads "Walking mode, Beta".
3. 📱 Tap "Walking mode" in the session drawer.
   Expected: the drawer closes and the start screen comes up over the terminal. The first
   time, iOS asks for the microphone; after "Allow", if the English speech model is
   missing, the screen offers "Download the English speech model" and shows the progress
   after a tap. "Start" stays disabled until that is done. The title reads "Walking mode"
   with the "BETA" badge.
4. 📱 Look at the list.
   Expected: one section "<host name> · work" with the two Claude Code panes, each with
   tab name and title, neither ticked ("Start" is greyed out until one is); the shell pane is not listed. Each shows "Spoken name"
   (`backend`, `frontend`), a voice picker and a play button. (A Zellij session without a
   Claude Code: "No Claude Code is running in the Zellij session …".)
5. 📱 Untick both agents.
   Expected: "Start" is disabled. Tick them again; change one spoken name to `Server`.
6. 📱 A session that is not a Zellij session (a profile with an empty startup command), open
   at the same time.
   Expected: it is listed under "Not offered" with the reason below.
7. 📱 If available: a host with Zellij older than 0.44, a host without zellij, and a profile
   with password sign-in whose password is not saved.
   Expected: "Walking mode needs Zellij 0.44 or newer on …"; "zellij was not found on …"; a
   password field with "Sign in", and the panes after the right password.

### B. Voices

8. 📱 In the row of `backend`, open the voice picker.
   Expected: "Default" first, then the installed English voices as "Name (Region, Quality)",
   the better qualities first.
9. 📱 Choose one voice for `backend` and a clearly different one for `frontend`. Tap the play
   button in each row.
   Expected: "This is backend." and "This is frontend." (or the changed name), each in
   the chosen voice, also with the ring switch on silent (report if silent). `config.toml`
   has `[app.walking_voices]` with `"work/backend"` and `"work/frontend"`.
10. 📱 Cancel, quit the app from the app switcher, open it again, open the start screen.
    Expected: both pickers show the voices chosen in step 9.
11. 📱 Set `backend` back to "Default".
    Expected: the key `"work/backend"` is gone from `config.toml`; the sample is in the
    default voice. Choose the voice of step 9 again for the next steps.

### C. Read-outs and replies

12. 📱 Headphones on. "Start".
    Expected: the walking screen: both agents with "Idle", "Waiting", one large "Talk"
    button, "End walk". Music from another app stops. The lock screen shows "Walking mode ·
    Moshammer" as Now Playing. Nothing the agents said before is read out.
13. 📱 Press the headphone button once.
    Expected: after a moment a short high tone; the screen says "Listening…" and the status
    bar shows the orange microphone dot. (Report how long the tone takes after the press.)
14. 📱 After the tone say "backend, what is two plus two".
    Expected: about 1.5 s after the last word, two rising notes. On the host, the `backend`
    pane has the message "what is two plus two" followed by the walking-mode hint in
    brackets, and Claude answers. The `frontend` pane got nothing.
15. 📱 Wait for the answer.
    Expected: "backend: …" with the whole answer, in backend's voice, within about two
    seconds of it appearing in the pane; the screen shows "Speaking" and the text. About
    two seconds after the agent finished and the voice ended: the high tone and
    "Listening…" for about 5 s.
16. 📱 In that window say "and times three".
    Expected: two rising notes; the message arrives in the `backend` pane (the agent that
    just spoke) without saying its name, again with the hint appended.
17. 📱 Let the next read-out end and say nothing.
    Expected: after about 5 s two falling notes; nothing is sent; "Waiting".
18. 📱 Button, then "frontend, say hello".
    Expected: the message goes to `frontend`; its answer is read as "frontend: …" in
    frontend's voice, audibly different from backend's.
19. 📱 Button, "repeat".
    Expected: the last read-out is spoken again. Nothing is typed into a pane.
20. 📱 Button, "status".
    Expected: "backend is idle. frontend is idle." (or "working") in the default voice.
21. 📱 Button, "backend, explain how a shell loop works, with an example in a code block and a
    small table".
    Expected: the explanation is read paragraph by paragraph; the code is left out; the
    table is read row by row; no "star", "hash" or "backtick" is spoken.
21a. 📱 Give `backend` a task by voice in which it works in several steps and says something
    between them ("look at the last three commits, one after the other, and tell me about
    each before you look at the next").
    Expected: each remark is read shortly after it appears, the name only before the
    first; the microphone opens only after the last one, when the agent is idle.
21b. 📱 The same; while it is read, press the headphone button (or "Skip" on screen).
    Expected: the speech stops at once; the tone follows and the microphone opens for
    `backend`. Say "skip": nothing is sent. Nothing more of that turn is read; when the
    agent is done: "backend finished." and the tone.
22. 📱 Ask `backend` by voice for something that needs a permission (for example "create a
    file called walk dot txt in the temp folder").
    Expected: "backend is waiting for you." is spoken once; the screen shows "Needs
    permission" for it; the microphone does not open. Answer the question on the host or
    in the terminal later.
22a. 📱 While `backend` still shows its question, press the headphone button and say "yes go
    ahead" (with two agents: "backend, yes go ahead").
    Expected: the falling tones, then "backend is waiting for you. Nothing was sent."; the
    screen shows "Not sent: …"; nothing is typed into the pane and the question is still
    open. Answer it in the terminal; when `backend` works again, a message by voice is
    sent as usual.
23. 📱 Type a message into an agent's pane by hand, with a walk on.
    Expected: its answer is read like any other. An answer that is only a code block, or a
    turn without words: "… finished." about 2 s after it ended.
23a. 📱 In an agent's pane run `/clear`, then give it a message by voice.
    Expected: the answer is read (the agent's new conversation is followed).
    Then end the walk, start a new one with the same pane and give it another message.
    Expected: that answer is read too, not just "… finished.".
23aa. 📱 Ask an agent by voice to start "sleep 120" in the background and tell you when it
    has started.
    Expected: the answer is read and the microphone opens; the app does not wait for the
    command to end.

23b. 📱 On the walking screen tap "Copy log" and paste it into a note.
    Expected: one line per event with seconds since the start: the audio route, "button",
    "mic · open after … s", "mic · partial “…”" lines with what you said, "heard “…”",
    "send to backend", "typed into backend (terminal_…)", "backend said … characters".
    Nothing an agent said is in it. After "End walk", the start screen offers "Copy the
    last walk's log" with the same content; after quitting the app it does not.
23c. 📱 Press the button, say three words ("what's the status") and press the button again
    at once, without waiting.
    Expected: within about 2 s the message is sent ("Sent to …: “what's the status”"), not
    "Nothing heard.". The log has "mic · … buffers from the microphone, loudest level …"
    with a level above 0.3, then "mic · final “…”".
23d. 📱 After a read-out, explain something for about 15 s, with a breath of a second
    between two sentences.
    Expected: the whole of it is sent, in one message; the microphone closes about 2 s
    after you stop, not while you speak. A one-word reply ("Fine.") is sent about 2 s
    after it, without a 5 s wait. In silence the window still ends after 5 s with
    "No reply.". The log has "mic · levels in hundredths …" for each listening.
23f. 📱 With headphones: while an agent reads a long answer, say "stop", once, at a normal
    volume. (ADR 0027; replaces the talk-over checks of ADR 0025.)
    Expected: the read-out stops within about 1 to 2 s, then the "listening" tone; the
    rest of that answer is not read. Say "No, do it the other way round" after the tone:
    it is sent to that agent. Say nothing instead: "No reply.", and the next agent's
    words (if any) follow. Log: "stop word · heard 0.x s after it was asked". Please
    report that number, and the walk's log if "stop" was not heard.
23g. 📱 With headphones: while an agent reads, talk for a few seconds without the word
    ("so what I wanted to say is this"), and say a sentence that ends in it ("I think he
    should stop").
    Expected: the read-out goes on through both. Log: "stop word · N other words …".
23h. 📱 With headphones, outdoors: let an agent read a long answer in wind, while
    walking; clap once, cough.
    Expected: the read-out goes on without a break and never starts again from its
    beginning. Then say "stop" in the wind: it stops (report if it takes two tries).
23i. 📱 Without headphones (speaker): saying "stop" does not end a read-out (setting "With
    headphones"). Then Settings → Walking mode → “Stop” ends a read-out: "Always", a new
    walk, and let an agent read a long answer without saying anything; then say "stop".
    Expected: the read-out is not stopped by its own sound, and "stop" ends it.
    (Unknown: this is the check whether "Always" is usable on the speaker.) "Never":
    only the button stops a read-out.
23j. 📱 With headphones and Settings → Walking mode → Read back on: send a message, and
    say "stop" while it is repeated.
    Expected: the "dropped" tone; the message is not sent.
23e. 📱 Settings → Walking mode → Speaking speed: choose "1.5 ×", start a new walk.
    Expected: read-outs and the app's own words are clearly faster and still easy to
    follow; "Normal" is the pace of before. `walking_speech_rate = 1.5` is in config.toml.

### D. Read back

24. 📱 End the walk, Settings › "Read back before sending" on, start a walk again. Button,
    "backend, list the files".
    Expected: "To backend: list the files" is spoken, then the microphone opens for about
    2 s without a tone. Say nothing: two rising notes, the message is in the pane.
25. 📱 The same, and say "cancel" after the read-back.
    Expected: two falling notes; nothing arrives in the pane.
26. 📱 The same, and press the headphone button during the read-back.
    Expected: the speech stops, two falling notes, nothing is sent. Turn read back off.

### E. Locked, in a pocket

27. 📱 Start a walk, give `backend` a task by voice that takes a few minutes or, simpler:
    lock the phone, put it in a pocket, and after 15 minutes have someone (or a `sleep 900`
    followed by a prompt typed beforehand) make an agent finish a turn.
    Expected: its answer is read through the headphones with the phone still locked; the
    reply in the listen window reaches the pane. Report the time if nothing was read.
28. 📱 With the phone locked, press the headphone button and speak a message.
    Expected: as in steps 13 and 14, without touching the phone.
28a. 📱 With the phone locked for the whole time, have three exchanges in a row: the agent
    reads, you reply in the listen window, it answers.
    Expected: every reply is heard and sent; the log has no "recogniser failed" line. The
    microphone indicator (orange dot) is on for the whole walk and goes out at "End walk".
28b. 📱 With the phone locked, take the headphones out during a walk and put them back in.
    Expected: listening still works after each change (the log shows the route and
    "audio · route or format changed").
29. 📱 Unlock the phone after the app lock's timeout.
    Expected: the app asks for Face ID as always; behind it the walking screen with the
    current state. The walk never stopped.
30. 📱 Battery: note the level before and after an hour's walk.

### F. Interruptions

31. 📱 During a read-out, call the phone from another one; decline or take and end the call.
    Expected: the speech stops for the call. After it, the read-out starts again from its
    beginning and the walk goes on. (If it does not, open the app: it should go on then.
    Report which.)
32. 📱 During "Listening…", the same.
    Expected: two falling notes at most, nothing is sent; after the call the walk goes on
    and the button works.
33. 📱 Disconnect the headphones (AirPods into the case, or unplug) while "Waiting", then
    make an agent finish a turn.
    Expected: no crash; the answer is read from the phone's speaker and the walk goes on.
    Connect the headphones again: the next read-out is in the headphones and the button
    works. Then repeat with the headphones taken off during a read-out and during
    "Listening…": the walk is never stuck (the button always gets it going).
34. 📱 Airplane mode on (Wi-Fi off too) during a walk.
    Expected: within about a minute "Connection to <host name> lost." is spoken; the
    screen says "No connection to …". Airplane mode off: "Connection to <host name> is back."
    within about half a minute; what the agents said meanwhile is not read out; what they
    say next is.
35. 📱 End Claude Code in an agent's pane on the host (`/exit`) during a walk.
    Expected: "<name> has ended." within a few seconds; the screen shows "Closed" for it.
    Start `claude` in the pane again: the screen shows "Idle" and its answers are read.

### G. Ending

36. 📱 "End walk" › "End walk".
    Expected: back where the walk was started. The orange microphone dot is gone, the lock
    screen shows no Now Playing entry of Moshammer, and music can be resumed in the other
    app. The terminal sessions work as before.
37. On the host, right after step 36:
    ```sh
    ps -eo pid,args | grep '[Z]ELLIJ_SESSION_NAME'
    ```
    Expected: no output. (During a walk the same command shows one `sh -c …` follower per
    Zellij session.)
38. 📱 Start a walk and swipe the app away in the app switcher. Run the `ps` line again.
    Expected: no follower is left a few seconds later.
39. 📱 After a walk: dictate with the key bar's mic key in the terminal.
    Expected: dictation works exactly as before walking mode existed.

**Report back:** ✅/❌ per step and the headphones used. Most interesting: step 13 (does the
headphone button reach the app at all with these headphones, and the delay to the tone),
step 27 (is the app still alive after 15 silent minutes), steps 31–33, and how the voice
and your own speech sound through the headphones during a walk.
Not verifiable on Linux: everything in this section except the pane list, the following
of Claude Code's files, what is read and the routing of messages (`swift test --filter "Walking|Claude"`); the app code was only compiled.

## First run on a host without Zellij (2026-11-29)

For someone who installs the app and adds a host that has no Zellij. Setup: the `Docker`
host has Zellij, so make the default command fail there: a new host `Plain` with the
`Docker` address, password sign-in, and the startup command `zellij-missing attach -c plain`.
Delete `Docker`'s entry under Settings › Known hosts first, so that the host key is asked for.

1. 📱 Connect to `Plain`.
   Expected: the "Unknown host" prompt shows the key type and fingerprint and, below them,
   "On the server, this prints it" with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`
   (or `…_ecdsa_key.pub` for an ECDSA key). The command can be selected. Run it in the
   container (`docker exec moshammer-testserver ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`):
   the fingerprints are the same. Trust.
2. 📱 Sign in with the password.
   Expected: the terminal shows the shell's "command not found" line, the chip says "Session
   ended", and the card says "The startup command was not found on the host (exit status
   127). Install it there, or clear the startup command in the host's settings to get a plain
   shell." with a "Reopen" button.
3. 📱 Edit `Plain` and tap "Clear (plain shell)". Scroll to "Key bar, gestures, theme, menu".
   Expected: under the section, in the warning colour and readable in light and dark mode:
   "This host does not start Zellij, but its key bar “Claude Code + Zellij” and gestures
   “Default” send Zellij's keys, which a shell takes as typed keys. …". A host with the
   default startup command shows no such line.
4. 📱 Settings › Key bars › New from preset › "Plain shell"; Settings › Gesture maps › New from
   preset › "Sessions only". Edit `Plain` again and choose both; set scrolling to "Local
   scrollback". Save and connect.
   Expected: the line of step 3 is gone once both are chosen. In the session: a shell prompt,
   the key bar with arrows and no Zellij keys, a one-finger swipe types nothing, and
   scrolling with the finger moves through the scrollback (`seq 200`).

**Report back:** ✅/❌ per step; whether the texts of steps 1–3 fit their places at the
default and at the largest text size.
Not verifiable on Linux: the screens. The texts and their conditions are tested
(`swift test --filter "ReconnectMachineTests|HostKeyFingerprintCommandTests|ConfigEditingTests"`).

## First launch: choose a setup (ADR 0029)

A fresh install. Use the TestFlight app, whose data is separate from the `xtool dev` build:
delete it from the phone and install it again from TestFlight. iOS keeps the Keychain, so the
app offers the config backup first; that is expected. The `Docker` test host for steps 4 and 8.

1. 📱 Open the app. On the restore screen, tap "Start fresh".
   Expected: "How will you use Moshammer?" with three choices: "Coding agents in Zellij",
   "Plain shell", "Build my own", each with a line or two below. No home screen behind it.
2. 📱 Close the app from the app switcher and open it again.
   Expected: the same question (it stays until it is answered).
3. 📱 Tap "Plain shell".
   Expected: the home screen with "No hosts yet" and an "Add host" button. In the Files app,
   `config.toml` has a `[new_hosts]` table with `startup_command = ""`, `keybar = "plain-shell"`,
   `gestures = "sessions-only"` and `mode = "scrollback"` under `[new_hosts.scroll]`, and two
   `[[keybars]]` and two `[[gesture_maps]]` entries.
4. 📱 Tap "Add host". Fill in `Docker` (password sign-in) and look at the form before saving.
   Expected: the startup command is empty (placeholder "Plain shell"), key bar "Plain shell",
   gestures "Sessions only", scrolling "Local scrollback"; no Zellij warning. Save and connect:
   a shell prompt, arrows on the key bar, a one-finger swipe types nothing, a drag moves
   through the scrollback after `seq 200`.
5. 📱 Settings › "New hosts" (the row says "Plain shell"). Choose "Zellij".
   Expected: key bar "Claude Code + Zellij", swipes "Default", scrolling "Mouse wheel" are
   ticked by themselves; the key bar preview below the bars changes. Save. Add another host:
   its startup command is `zellij attach -c <its id>`. `Docker` from step 4 is unchanged.
6. 📱 Settings › New hosts › "Another command".
   Expected: a command field with `tmux new -A -s main`, key bar "Plain shell", scrolling
   "Mouse wheel". Leave without saving: nothing changes.
7. 📱 Fresh again (step 1), then "Build my own".
   Expected: a title with "After login" and "Step 1 of 5" below it; "Plain shell" is ticked;
   Next/Back at the bottom. Step 2 "Key bar" shows a preview of the ticked bar, whose page
   button works; step 4 "Scrolling" has the five presets; step 5 "Look" has a theme picker
   with a preview and a menu picker, and "Done" instead of "Next". Choose Zellij in step 1,
   Nord and Compact in step 5, Done: the home screen; a new host has Zellij, the Zellij key
   bar, theme Nord, menu Compact.
8. 📱 Walking mode's Beta badge (since 2026-12-12): Settings › Walking mode on.
   Expected: the toggle, the home screen entry and the session drawer entry show an orange
   "BETA" after "Walking mode"; so does the start screen's title.
9. 📱 With VoiceOver: the three choices of step 1, and the steps of "Build my own".
   Expected: each choice is one button that reads its title and its lines; the wizard's
   title reads the step name and "Step n of 5"; a ticked row says "Selected".

**Report back:** ✅/❌ per step; how the first screen and the steps look at the default and at
the largest text size, in light and dark mode.
Not verifiable on Linux: the screens. `[new_hosts]`, the setups, "Add host"'s defaults and
the fresh-install config are tested (`swift test --filter NewHostsTests`).

## Export a private key (ADR 0030)

Any build from 2026-12-13 on. One Ed25519 key in the app (generate one: Settings › Keys ›
Generate Ed25519 key), and a computer with `ssh-keygen` for step 5.

1. 📱 **The button.** Settings › Keys › the Ed25519 key.
   Expected: a section "Private key" with **Export private key…** and a footer that it is
   protected by a passphrase and asks for Face ID first. On a Secure Enclave key there is no
   button; the footer says it can never be exported.
2. 📱 **The owner first.** Tap **Export private key…**.
   Expected: Face ID (or the passcode) with "Export the private key “…”", also with the app
   lock off. The app's cover does not flash behind it. Cancel it: nothing opens. Tap again
   and confirm: the sheet "Export private key" opens with the cursor in the first field.
3. 📱 **The passphrase.** Type `short`, move to the second field.
   Expected: "At least 8 characters." in orange, **Export** greyed out. Type a passphrase of
   8 or more characters twice, once with a typo in the second: "The two entries differ."
   Correct it: Export is enabled. The fields show dots, no suggestions above the keyboard.
4. 📱 **The file.** Tap **Export**.
   Expected: after about half a second the share sheet with one file named
   `id_ed25519_<key name>`. Choose **Save to Files** and save it, for example to iCloud
   Drive. The share sheet and the export sheet close; you are back on the key.
5. **On a computer.** Copy the file over (AirDrop or iCloud Drive), then
   `chmod 600 id_ed25519_<name>; ssh-keygen -y -f id_ed25519_<name>`.
   Expected: it asks for the passphrase and prints the same public key line as the key's
   screen in the app (the comment is the key's name). A wrong passphrase: "incorrect
   passphrase supplied to decrypt private key".
6. 📱 **Back into the app.** Delete the key in the app (or use another device), then
   Settings › Keys › Import OpenSSH private key… › choose the saved file, enter the
   passphrase.
   Expected: the key is back with the same fingerprint.
7. 📱 **Nothing left behind.** Files › On My iPhone › Moshammer.
   Expected: no `id_*` file there (the export lives in the app's temporary folder and is
   removed when the share sheet closes).

**Report back:** ✅/❌ per step; how long step 4 took.
Not verifiable on Linux: the screens and Face ID. The file format is tested against
ssh-keygen's own files and opened by ssh-keygen (`swift test --filter KeyExportTests`).

## Saving a host while another host's key is missing (2026-12-13)

Reported by the maintainer: a host whose SSH key was not in the key store kept every other
host from being saved.

1. 📱 Two hosts with keys. Delete the key of host A in Files › config.toml by changing its
   `ssh_key` to `gone`, or by importing a config from another iPhone. Back in the app,
   edit host B (change its name) and tap Save.
   Expected: B is saved, and B's editor says nothing about host A.
2. 📱 Open host A and tap Save without changing the key.
   Expected: "refers to key "gone", which is not in the key store" under its key; choose a
   key (or password sign-in) and it saves.
