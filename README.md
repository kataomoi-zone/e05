<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/e05logo-dark.svg">
    <img src=".github/assets/e05logo-light.svg" alt="e05 logo" width="120">
  </picture>
</p>

# e05

A single-window, scrollable-tiling environment for macOS. Rather than managing OS windows, e05 brings terminals (libghostty), browsers (WKWebView), and a native file browser inside as its own panes and tiles them in horizontally-scrolling columns (a.k.a. niri-style) across multiple workspaces — freeing those workflows from macOS's native window management.

Alpha. macOS 26+ only.

## Highlights

- Three pane kinds: terminal (libghostty), browser (WKWebView), and finder (native file browser at `e05://finder`).
- Horizontally-tiled columns with intra-column vertical splits, slide animations on insert / reorder / close.
- Multiple workspaces inside one window, plus ephemeral "private" workspaces with a non-persistent data store.
- Sidebar with Tabs (workspace + pane tree) and Extensions, hover-peek and pin; History, Bookmarks and Downloads are pages of their own (`e05://history`, `e05://bookmarks`, `e05://downloads`), opened as a column or focused where already open.
- Per-tab WKWebExtensions: install from the Chrome Web Store, or load an unpacked extension folder or ZIP archive, after a prompt that lists the sites and permissions it gets. Store extensions update themselves about once a day, asking first when a new version wants more access. Firefox `.xpi` and Safari `.appex` bundles are not supported.
- Built-in adblocker (declarative + procedural cosmetic + scriptlet injection runtime) with a catalog of filter lists — EasyList, EasyPrivacy, uBlock Origin, AdGuard regional lists, and more — fetched and cached at runtime, with a default-on subset plus optional and custom sources.
- Memory saver: idle browser panes auto-suspend after a configurable idle timeout (60 minutes by default) and on system memory pressure, restoring each pane's full back/forward history and scroll position on relaunch via the WKWebView interaction state.
- Web Notifications routed to native macOS banners with deep-link dispatch through the page's Service Worker.
- Per-host site permissions for camera / microphone / geolocation / notifications, and per-site mute.
- Finder pane (`e05://finder`) with inline rename, undo/redo across move / trash / new folder / duplicate / drag-drop, icon view with QuickLook thumbnails, and a rich right-click menu (Open, Show Package Contents, Open With, Get Info, Rename, Compress, Duplicate, Make Alias, Quick Look, Copy / Copy as Pathname, Paste, Share, Show in Finder, New Folder with Selection).
- URL bar suggestions that follow each keystroke, from bookmarks, a year of history and the search engine's own suggestions (DuckDuckGo, Google or Bing). What you type is sent to the engine only when it reads as a search, never from a private workspace, and not at all once Settings → General → Search Engine turns it off.
- Toast feedback overlay, command palette, per-pane find bar.
- Program status in the sidebar: a terminal program that reports what it is doing over [OSC 7501](https://www.superlogical.com/rex/docs/build/program-status) — Claude Code does — shows as working, waiting for you, done or failed on its pane's row, rolled up to its workspace, with a loading bar above the pane while it works. No plugin or hook needed.
- Clipboard prompts: a paste that looks like it would run commands, and a program reading or writing the clipboard (OSC 52, Kitty clipboard protocol), ask first, following Ghostty's `clipboard-paste-protection`, `clipboard-read` and `clipboard-write`.
- `e05` CLI for scripting and shell integration; bundled `open` shim that routes shell-typed `open <url>` / `open <dir>` inside terminal panes to new columns.

## Install

Requires **macOS 26 (Tahoe) or later** on Apple Silicon.

Download `e05-<version>.dmg` from the [latest release](https://github.com/kataomoi-zone/e05/releases/latest), open it, and drag `e05.app` onto `Applications`. The `.zip` next to it holds the same app; updates come from that one.

Builds are Developer ID-signed and notarised by Apple, so the app opens normally — no right-click-Open, no `xattr` incantation.

Once installed, e05 keeps itself up to date: it checks for new versions in the background and tells you when one is available, and you can check on demand from the **e05 menu → Check for Updates**. The first launch asks whether automatic checks are welcome.

To use the bundled `e05` command from your shell, see [CLI](#cli).

### Verifying a download

Every release `.dmg` and `.zip` carries a build-provenance attestation, signed evidence that this exact file came out of this repository's public CI at a specific commit rather than someone's laptop:

```bash
gh attestation verify e05-<version>.dmg --repo kataomoi-zone/e05
```

Nothing in the app requires this — it is there for anyone who would rather not take a binary on faith.

## Keybindings

The bindings below are the **defaults** — remap, clear, or reset any of them in Settings → Shortcuts (`⌘,`). Pane navigation uses **⌥⌃ (Opt+Ctrl) + vim-style** keys; browser / workspace shortcuts use **⌘**.

| Category | Keys | Action |
|---|---|---|
| Pane focus | `⌥⌃ H` / `L` / `J` / `K` | Move focus left / right / down / up |
| | `⌃ Tab` / `⌃⇧ Tab` | Next / previous pane (cycle) |
| | `⌘ 1`–`⌘ 8` / `⌘ 9` | Focus that column / the last column |
| Pane order | `⌥⌃⇧ H` / `L` | Move column left / right |
| | `⌥⌃⇧ J` / `K` | Move pane down / up within column |
| New pane | `⌘ T` | New column from the floating URL bar (`⌘ 1` terminal, `⌘ 2` finder, or type an address) |
| | `⌘⇧ D` | Vertical split within column |
| | (palette) | New Browser Column, New Terminal Column, New Finder Column |
| Close / restore | `⌘ W` | Close pane (with confirmation for live terminals) |
| | `⌘⇧ T` | Reopen last closed pane (within 10s) |
| Layout | `⌥⌃ /` | Cycle the focused column through 1 → 2/3 → 1/2 → 1/3 of the window (also `set_width_1` / `set_width_2_3` / `set_width_1_2` / `set_width_1_3`) |
| | (divider) | Right-click a column divider for the 1:1 / 1:1:1 / 1:2 / 2:1 layouts, sized from the column on its left; double-click for 1:1 (also `column_layout_1_1` / `column_layout_1_1_1` / `column_layout_1_2` / `column_layout_2_1`, from the focused column) |
| | (divider) | Right-click a divider between panes for the same layouts as heights, from the pane above it; double-click evens out the column (also `pane_layout_1_1` / `pane_layout_1_1_1` / `pane_layout_1_2` / `pane_layout_2_1`, from the focused pane) |
| | `⌥⌃ F` | Toggle column fold |
| | `⌥⌃ M` | Pane map — every workspace zoomed out at once (see below) |
| Browser | `⌘ L` | Type an address in the floating URL bar |
| | (palette) | Always Show / Auto-Hide / Turn Off URL Bar (also Settings → Appearance) |
| | `⌘ R` / `⌘⇧ R` | Reload / hard reload (bypass cache) |
| | `⌘ .` | Stop loading |
| | `⌘ [` / `⌘ ]` | Back / forward |
| | `⌘ +` / `⌘ -` / `⌘ 0` | Zoom in / out / reset |
| | `⌘ D` | Toggle bookmark |
| | `⌥⌘ I` | Toggle Web Inspector (inline) |
| Find | `⌘ F` | Find in page (or filter rows in finder pane) |
| | `⌘ G` / `⌘⇧ G` | Find next / previous |
| Workspace | `⌘ N` | New workspace |
| | `⌘⇧ N` | New private workspace (also New Folder when a finder pane is focused) |
| | `⌘⇧ W` | Close current workspace |
| | `⌘⇧ ]` / `⌘⇧ [` | Next / previous workspace |
| | `⌘⌥ 1`–`⌘⌥ 8` / `⌘⌥ 9` | Switch to that workspace / the last workspace |
| Finder pane | `⌘⌫` | Move selection to Trash |
| | `⌘⇧ .` | Toggle hidden files |
| | (right-click) | Open, Show Package Contents, Open With, Get Info, Rename, Compress, Duplicate, Make Alias, Quick Look, Copy, Copy as Pathname, Paste, Share, Show in Finder, New Folder with Selection |
| Pages | `⌘ Y` / `⌘⌥ B` / `⌘⌥ L` | Open History / Bookmarks / Downloads, or focus the one already open |
| Sidebar | `⌘⌥ T` / `E` | Open Tabs / Extensions |
| UI | `⌘⇧ P` | Command palette: the floating URL bar opened on `>` (typing `>` in any floating bar does the same) |
| | `⌘ B` | Toggle sidebar pin |
| | `⌘ ,` | Settings |

The command palette surfaces every action by id (e.g. `new_terminal_pane`, `browser_suspend`, `finder_view_as_icons`), so unbound actions are still reachable by typing.

Drag a divider between columns to resize the focused column from whichever of its sides is on screen, even while the column runs past the window — it follows the pointer and holds at 1, 2/3, 1/2 or 1/3 of the window when it comes close, and keeps its share of the window when the window resizes. Hold ⌥ while dragging to trade width between the two columns beside the divider instead: their outer edges hold still, and the split holds at 1:2, 1:1 or 2:1 when it comes close. Drag one between panes to trade height between them. Double-click a divider between panes to even out that column's heights — also available as the `equalize_pane_heights` action.

`⌥⌃ M` opens the **pane map**: every workspace shrinks into a row of its own — live, not a screenshot — with the whole workspace on show rather than the window-wide slice of it. Arrow keys or `h` / `j` / `k` / `l` move the selection, sideways within a workspace and up or down through the rows; `⏎` (or a click) goes to the selected pane, switching workspace if that is where it is; `esc` leaves everything as it was. Scrolling pans the map, and hovering picks out a pane when **Settings → General → Navigation → Focus the pane under the pointer** is on.

## Configuration

If `~/.config/e05/config.ghostty` exists it is loaded into ghostty's config parser at startup, so any ghostty config key (theme, font, keybindings, …) takes effect. The `.ghostty` extension follows the convention ghostty itself adopted in 1.3.0 so the same file can be fed to `ghostty --config-file=...`. Note that some ghostty options (window decoration, app-lifecycle flags) are app-only and have no effect inside libghostty. e05-specific preferences — including the app appearance (System / Light / Dark, following the macOS Appearance preference by default), keyboard shortcuts, and the idle-suspend threshold — live separately and are edited through Settings (`⌘,`).

## Data layout

Runtime data and caches live under macOS-native locations, keyed by bundle id so dev and release builds stay isolated:

```
~/Library/Application Support/<bundle-id>/
├── bookmarks.db              SQLite bookmarks
├── history.db                SQLite browsing history
├── downloads.db              SQLite downloads log
├── input-history.db          URL-bar input history
├── session.json              Workspace / pane state
├── preferences.json          e05 settings (edited via Settings)
├── permissions.json          Per-host camera / mic / location / notification grants
├── muted-sites.json          Per-host mute list
├── suspend-exempt.json       Per-host auto-suspend exemptions
├── adblocker-whitelist.json  Per-host adblocker whitelist
├── finder-modes.json         Per-directory finder view mode
├── stuck-load-report.txt     Last browser navigation that stopped making progress
├── resume/                   Per-pane download resume state
├── extensions/               Installed WKWebExtension bundles + state
└── control.sock              e05 CLI Unix domain socket
~/Library/Caches/<bundle-id>/
├── adblocker/                Compiled WKContentRuleList cache + filterlist sources
└── favicons/                 HTTP-fetched favicon cache
```

There is no automatic data migration between the dev and release bundle ids. Copy by hand if you want to carry a dev session over to release.

## CLI

`Contents/Resources/bin/e05` is a small CLI that talks to the running app over the Unix-domain socket above. The `.app` bundle is self-contained; symlink the binary onto your `PATH` to use it from any shell:

```bash
ln -s /Applications/e05.app/Contents/Resources/bin/e05 /usr/local/bin/e05
```

Subcommands:

```bash
e05 open <url-or-path>          # Open URL as a browser column, dir as a finder column
e05 action <action-id>          # Run any command-palette action by id
e05 switch-workspace <index>    # Switch to workspace at zero-based index
e05 notify <message>            # Surface a toast in the running app
e05 agent-hook <agent> <pid>    # Relay a coding agent's session hook (used by the agent hooks below)
```

Inside terminal panes the bundled `open` shim is prepended to `PATH`, so shell-typed `open .` / `open https://...` becomes a new finder / browser column. `open -a App` / `open file.pdf` etc. fall through to the system `/usr/bin/open` and keep their stock Launch Services behaviour.

### Shell support

**Scrollback replay after a restart needs zsh, bash or fish** — the shells e05 ships a snippet for. nushell and elvish do not have one, even though Ghostty supports them. A snippet is needed per shell because libghostty cannot write into a pane's screen: a restored pane's history has to be printed by the shell itself.

The `open` shim is prepended to `PATH` for every pane regardless of shell. The same three snippets re-prepend it before each prompt, which is what keeps it ahead of `/usr/bin` in a login shell, where macOS's `path_helper` reorders `PATH` after e05 has set it. In a shell that does not run `path_helper` the launch-time order simply survives.

A pane running any other shell still works as a terminal. It opens without its previous history, and reopens where it left off only if its shell reports the directory over OSC 7 — elvish does, nushell does not.

**zsh is the only one the author uses daily.** bash and fish are covered by the same suite in CI (`scripts/test-shell-integration.sh`, run on every push to `main` and every pull request), but see no day-to-day use here, so they are the likelier ones to have rough edges. Reports welcome.

Scrollback restore can be turned off in **Settings → General → Terminal**, and the saved screens deleted in **Settings → About → Reset**. Worth knowing before leaving it on: a saved screen is the pane verbatim, so anything that was displayed — a token you echoed, the output of `env` — is in the file. They live in `~/Library/Application Support/<bundle-id>/scrollback/`, in a `0700` directory, each file `0600` once written.

### Program status (OSC 7501)

A program can tell its terminal what it is doing through the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501): idle, working, blocked on the user, done, or failed, with an optional one-line reason. e05 shows it without any setup on the program's side beyond supporting the protocol — Claude Code 2.1.295 and later does.

| Reported | Shown |
|---|---|
| working | the loading ring around the pane's icon in the sidebar, and a bar above the pane (after half a second, so a moment's work never flashes it) that fills to the program's `progress` percentage, or shuttles when it gives none |
| blocked | an orange icon on the pane's row: a hand for permission, a question mark for a question, a key for a sign-in, an exclamation mark otherwise |
| failed | a red ✕ |
| done | a green ✓ |

Hovering the row shows the program's own reason. A column's and a workspace's row carry the most urgent icon among their panes, so a collapsed workspace still shows that something in it is waiting. Working and blocked clear when the program returns to the shell prompt (Ghostty's shell integration reports that; without it they stay until cleared or the pane closes); done and failed stay until you look at the pane.

Try it from any pane — the record clears once the `sleep` returns to the prompt:

```sh
printf '\e]7501;state=blocked:msg=%s\e\\' "$(printf 'Apply 3 changes?' | base64)"; sleep 10
```

The same bar shows the older ConEmu progress report (OSC 9;4): red for an error, orange for a pause. It clears when the program removes it or returns to the prompt, and gives way to OSC 7501 while a program reports working or blocked.

Programs only report after the terminal has answered the protocol's support query, which upstream libghostty does not do inside an app yet; e05's build patches it in (`patches/ghostty-program-status.patch`).

### Claude Code

Claude Code's working / waiting / done state shows in the sidebar on its own — see [Program status](#program-status-osc-7501) above; nothing here is needed for that.

A pane that was running [Claude Code](https://code.claude.com) when e05 quit can reopen that conversation on the next launch: after the scrollback replay, e05 types a command that resumes it at the restored shell's first prompt. Claude Code reports which session runs in which pane through its own hooks, which ship as a plugin in this repository:

```
claude plugin marketplace add kataomoi-zone/e05
claude plugin install e05@e05
```

(or `/plugin marketplace add kataomoi-zone/e05` and `/plugin install e05@e05` inside Claude Code).

The hook does nothing outside an e05 terminal pane, and prints nothing. Only a session whose `claude` process is still running at quit is reopened; one you exited, or one Claude Code ran headless from inside another session, is not. The command is typed when the shell reports its directory over OSC 7 at its first prompt, so it needs a shell whose integration does that — zsh, bash, fish and elvish.

#### The command that is typed

In zsh, bash and fish, e05 takes the line you started the agent with and puts `--resume <session-id>` at its end, so a wrapper and flags come back too: `nono run -- claude --model opus` reopens as ` nono run -- claude --model opus --resume <session-id>`. The leading space keeps it out of a shell history that ignores such lines. The line is saved in e05's session file as plain text.

Only a plain command is reused, not one with a prompt (`claude "fix the tests"`), quotes, variables, `&&`, `;` or a pipe, or with a flag such as `--worktree` that starts something new. Nor is one e05 does not see:

- an agent started from a shell inside the pane's shell, or in its place (`exec fish` in `.zshrc`)
- an alias or function, except a zsh alias without `claude` in its name, which e05 sees expanded
- in bash, a line `HISTCONTROL` or `HISTIGNORE` keeps out of history, which with `ignoreboth` or `erasedups` includes a repeat of the last command, and any line while `cmdhist` is off

Those use the command in Settings → General → Terminal, with `{session}` standing for the session id. If you run Claude Code in a sandbox, put the sandbox there too (` nono run -- claude --resume {session}`).

While that setting starts with plain `claude`, as the default does, e05 types it only when it can tell that nothing was in front of `claude`. Otherwise the pane stays at its prompt, since the conversation could come back outside its sandbox. elvish does not report the line at all, and always gets the command from the setting: with a sandbox, set it there.

### freehand

[freehand](https://github.com/microsoft/FreeHand) conversations reopen the same way, from the line they were started with. freehand has no plugins, so add its hook to `~/.freehand/config.json` yourself:

```json
{
  "hooks": {
    "on_session_start": [
      "[ -n \"$E05_BIN_DIR\" ] && [ -n \"$E05_PANE_ID\" ] && \"$E05_BIN_DIR/e05\" agent-hook freehand \"$PPID\" >/dev/null 2>&1 || true"
    ]
  }
}
```

There is no setting to fall back on: when the line cannot be reused, the pane stays at its prompt.

## Building from source

For contributors, or anyone who would rather build than download. See [CONTRIBUTING.md](./CONTRIBUTING.md) for the full setup.

Requirements beyond a Swift 6.2 toolchain (Xcode 26 or later):

- `GhosttyKit.xcframework` at the repo root, built locally from a pinned ghostty commit — [CONTRIBUTING](./CONTRIBUTING.md#building-ghosttykit)
- Sparkle under `.sparkle/`, fetched with `./scripts/fetch_sparkle.sh` — [CONTRIBUTING](./CONTRIBUTING.md#fetching-sparkle)

e05 needs a real `.app` bundle at runtime: the bundle id drives data paths, permission prompts, and `UNUserNotificationCenter`. `swift run e05` does not work — build the binary, then assemble the bundle.

```bash
# Dev iteration (build → assemble dev bundle → exec, stderr attached):
./scripts/dev.sh

# Release bundle (ad-hoc signed + Hardened Runtime):
swift build -c release
./scripts/build_app.sh release
open build/release/e05.app

# Tests:
swift test --disable-sandbox    # see CONTRIBUTING.md for why --disable-sandbox is needed
```

Dev and release use separate bundle ids (`com.kawarimidoll.e05.debug` vs `com.kawarimidoll.e05`), so their data directories stay isolated and you can run them side by side.

A locally-built release is ad-hoc signed rather than notarised, so Gatekeeper blocks it on first launch: right-click the `.app` and choose Open, or run `xattr -d com.apple.quarantine build/release/e05.app`. To install it for everyday use, `ditto build/release/e05.app /Applications/e05.app` (quit any running instance first).

### Producing a signed, notarised build

Releases are cut by CI (`.github/workflows/release.yml`) — a manual dispatch tags a date-based CalVer version, builds everything from source including GhosttyKit, signs, notarises, and publishes the zip with its provenance attestation. The same path works locally with your own Apple credentials.

`scripts/build_app.sh release` upgrades from ad-hoc to a real Developer ID identity when `E05_SIGN_IDENTITY` is set (adding the secure timestamp notarisation requires), and `scripts/notarize.sh` submits the bundle to Apple and staples the ticket. Copy `.envrc.sample` to `.envrc`, fill in your Developer ID identity and App Store Connect API key, and `direnv allow` (`.envrc` is gitignored) — or export the variables yourself:

```bash
swift build -c release
./scripts/build_app.sh release    # Developer ID-signed + Hardened Runtime + secure timestamp
./scripts/notarize.sh             # notarise, staple, emit a distributable zip and dmg
```

See `scripts/notarize.sh --help` for the required `E05_NOTARY_*` variables.

## Related projects

e05's scrollable-tiling, panes-inside-one-window approach was most directly informed by two macOS apps that put terminals and browsers in horizontally-scrolling columns:

- [watchtower](https://github.com/markhuot/watchtower) — open source.
- [ribari](https://github.com/dalvlatko/ribari-releases) — closed source (releases only).

## License

e05 itself is [MIT](./LICENSE).

It also bundles, as separate aggregated scripts, the Ghostty shell integration (derived from Kitty), which is **GPL-3.0-or-later**. Its full license text ships inside the app at `Contents/Resources/licenses/GPL-3.0.txt` (source under [`Resources/licenses/`](./Resources/licenses)). This is mere aggregation — e05's own MIT-licensed code is unaffected.

## Contributing

See [CONTRIBUTING.md](./CONTRIBUTING.md) for build instructions, commit conventions, and architecture notes.
