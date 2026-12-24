<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./dist/dev.rockorager.monstar-wordmark.svg">
    <source media="(prefers-color-scheme: light)" srcset="./dist/dev.rockorager.monstar-wordmark-light.svg">
    <img alt="Monstar" src="./dist/dev.rockorager.monstar-wordmark-light.svg" width="360">
  </picture>
</h1>

Monstar is a Wayland terminal emulator built on libghostty.

## Features

- Native Wayland with fractional scaling, IME (text-input-v3), activation, and background blur.
- Kitty graphics, clipboard/paste, and drag-and-drop protocols; OSC 8 hyperlinks;
  automatic URI detection; and synchronized output.
- Deep Linux integration: XDG desktop portals, D-Bus notifications, and optional systemd cgroups.
- Non-blocking scrollback search and rectangular block selection.
- Inertial touchpad scrolling with distinct precision/discrete wheel tuning.
- Automatic desktop light/dark theme tracking, bundled color schemes, and live config reload.

## Install

We maintain source-built [`monstar`](https://aur.archlinux.org/packages/monstar)
and prebuilt [`monstar-bin`](https://aur.archlinux.org/packages/monstar-bin) AUR
packages. Both are automatically updated after we tag a release.

We also attach binaries to GH Releases: https://github.com/rockorager/monstar/releases

Install the current development version on Arch Linux from the
[`monstar-git` AUR package](https://aur.archlinux.org/packages/monstar-git):

Build and install Monstar from source into `~/.local`:

```sh
zig build -Doptimize=fast install --prefix "$HOME/.local"
```

The command installs the executable, desktop entry, app icon, manual pages,
and bundled themes. Add `$HOME/.local/bin` to `PATH`, then launch Monstar:

```sh
monstar
```

See [Development](#development) for build requirements.

## Usage

Run Monstar without arguments to start `$SHELL`. Monstar falls back to
`/bin/sh` when `SHELL` is unset. Pass `-e` to run a command directly:

```sh
monstar -e fish --login
```

Pass `--` to run a shell expression:

```sh
monstar -- 'git log --oneline | less'
```

Set the working directory, initial size, title, app ID, font, and one-off
configuration overrides with command-line options:

```sh
monstar --working-directory ~/src \
  --title scratch \
  --window-size-chars 100x32 \
  --font Iosevka \
  -o background-opacity=0.95
```

Pass `--rex` to open a new shell on a [Rex](https://www.superlogical.com/rex)
server instead of a local command. The target is `local`, a host with a Rex
tailnet listener (`--extra-listen tailnet://:7297`), `http://host:port`, or
`unix:///path`. Each window is one shell in the server's `monstar` session,
and closing the window closes the shell. Super+D closes the window but leaves
the shell running, and `--rex-block` opens a window on it again:

```sh
monstar --rex xps
monstar --rex xps --rex-block block:01a20d64-cc52-7054-973c-4555d07099a5
```

Run `monstar --help`, `man monstar`, or `man 5 monstar` for the complete
command and configuration reference.

## Configuration

Write configuration to `$XDG_CONFIG_HOME/monstar/config`. Use
`~/.config/monstar/config` when `XDG_CONFIG_HOME` is unset. Start with:

```conf
font-family = Iosevka
font-size = 12.5
theme = light:Rose Pine Dawn,dark:Rose Pine
background-opacity = 0.95
window-padding-x = 8
window-padding-y = 6
mouse-scroll-multiplier = precision:1,discrete:3
smooth-scrolling = true
```

Set `font-family` to choose the primary font; the default is Fontconfig's
standard `monospace` family. Fontconfig normally selects matching bold and
italic faces and supplies language and emoji fallbacks automatically. Monstar
also embeds Nerd Font symbols by default for deterministic icons. Build with
`-Dembed-nerd-font=false` to reduce the executable size and rely solely on
external fonts instead.

For explicit control over separate bold, italic, bold-italic, or ordered
fallback families, define a virtual family such as `Monstar Custom` in
`$XDG_CONFIG_HOME/fontconfig/conf.d/50-monstar.conf` (normally
`~/.config/fontconfig/conf.d/50-monstar.conf`), then set
`font-family = Monstar Custom`. An annotated template is installed at
`<prefix>/share/doc/monstar/examples/50-monstar.conf` and lives at
[`dist/50-monstar.conf`](dist/50-monstar.conf) in the source tree.

By default, `background-opacity` affects only the default terminal background
and padding. Set `background-opacity-cells = true` to apply it to explicit cell
background colors too. Monstar requests compositor-provided blur whenever the
background is translucent; set `background-blur = false` to keep it clear, or
`background-blur = always` to request blur even when the background is opaque,
for compositors that make whole windows translucent with their own opacity
rules.

Leave `theme` unset to follow the desktop light/dark preference with Monstar's
built-in Fluent 2 color schemes. Load bundled iTerm2 color schemes by name. Put
custom themes in `$XDG_CONFIG_HOME/monstar/themes` or
`~/.config/monstar/themes`.

Set the default command for new windows. Commands run through `/bin/sh -c`
unless prefixed with `direct:`:

```conf
command = fish --login
# command = direct:fish --no-config
```

Command-completion notifications are disabled by default, matching Ghostty:
`notify-on-command-finish = never`, `notify-on-command-finish-action = bell`,
and `notify-on-command-finish-after = 5s`. To show desktop notifications for
commands that finish after more than five seconds while the window is unfocused:

```conf
notify-on-command-finish = unfocused
notify-on-command-finish-action = no-bell,notify
```

Your shell must emit OSC 133 command-start/end markers; Monstar does not inject
shell integration. Focus is checked at completion, and alternate-screen use
does not cancel timing. These settings do not affect explicit OSC 9/777
notifications. See `man 5 monstar` for action flags and duration syntax.

Other settings:

- **app-id** — Wayland app-id and desktop-entry hint for desktop integration
  (default `dev.rockorager.monstar`).
- **window-padding-balance** — Where the pixels left over after fitting whole
  cells go, as in Ghostty: `false` leaves them on the right and bottom, `equal`
  splits them evenly between opposing edges, and `true` does the same but
  caps the top padding (default `false`).
- **window-width / window-height** — Initial terminal grid size in cells.
  Both must be set; values below 10 columns or 4 rows are raised to that
  minimum. `--window-size-chars` sets both; `--window-size-pixels` takes
  precedence.
- **working-directory** — Starting directory for the child: an absolute path,
  `~`, or `~/path`. Unusable directories are ignored with a warning.
  `--working-directory` overrides it, and `Ctrl+Shift+N` windows start in the
  current terminal directory.
- **term** — `TERM` for the child (default `monstar`). Set
  `term = xterm-256color` when remote hosts lack Monstar's terminfo; see
  [Terminfo](#terminfo).
- **pipe-command-output** — Shell command that receives the last command's
  output on stdin when `Ctrl+Shift+G` is pressed. For other keys or text, see
  the `pipe_*` actions in [Keybindings](#keybindings).
- **scrollback-limit** — Terminal page storage in bytes, including the active
  screen (default `50000000`).
- **image-storage-limit** — Kitty graphics image storage in bytes per screen;
  `0` disables the protocol (default `320000000`).
- **inertial-scrolling** — Whether finger scrolling continues with inertial
  motion after release (default `true`).
- **smooth-scrolling** — Pixel-level scrollback movement: touchpad scrolling
  and inertial motion move by pixels, and mouse wheel steps (including
  high-resolution wheels) are eased over a short animation (default `true`).
  Set to `false` for whole-row scrolling. Scrolling sent to applications stays
  discrete.
- **middle-click-paste** — Whether a quick middle click pastes the primary
  selection (default `true`). Holding and dragging the middle button
  autoscrolls the viewport, alternate screen, or mouse-reporting applications
  regardless of this setting.
- **copy-highlight-duration** — Post-copy selection flash in milliseconds;
  `0` disables the flash (default `200`). Unless the desktop requests reduced
  motion, corner brackets in the `copy-highlight` color also snap around the
  copied selection.
- **copy-on-select** — Where a finished mouse selection is copied: `true`
  copies it to the primary selection, `clipboard` copies it to both the
  primary selection and the clipboard, and `false` copies nothing (default
  `true`).
- **clipboard-read** — Whether applications, including ones on SSH hosts,
  may read the clipboard and primary selection with OSC 52: `ask`, `allow`,
  or `deny` (default `ask`). `ask` shows a dialog for each read. `deny`
  answers reads as if the clipboard were empty and keeps OSC 52 copying
  working.
- **keybind** — Repeatable Ghostty-style `trigger=action` bindings for
  scrolling, new windows, clipboard, sending text, and piping text to
  commands. See
  [Keybindings](#keybindings) below.
- **background / foreground / cursor-color / cursor-text** — Terminal colors
  as `#RRGGBB` or `RRGGBB`; explicit colors override the theme.
  `cursor-color` and `cursor-text` also accept `cell-foreground` and
  `cell-background` to match the cursor cell at runtime.
- **selection-background / selection-foreground** — Selection colors.
- **copy-highlight / copy-highlight-foreground** — Post-copy flash colors.
- **palette** — Override one palette entry by index `0`–`255`; repeat the key
  for more entries.

Load more files with repeatable `config-file` entries. As in Ghostty, each
named file loads after the whole file that names it, so it overrides that file
wherever the entry appears. A leading `?` ignores a missing file, `~/` is
relative to `HOME`, and other relative paths are relative to the including
file:

```conf
config-file = ?"~/.local/state/omarchy/current/theme/monstar.conf"
config-file = local.conf
```

Press `Ctrl+Shift+,` or send `SIGUSR1` to reload the configuration, including
every included file:

```sh
pkill -USR1 monstar
```

Visual and interaction settings apply immediately. Process and storage
settings apply to new windows.

## Keybindings

Configure shortcuts with repeatable `keybind` entries:

```conf
# Default line-scrolling bindings:
keybind = shift+up=scroll_page_lines:-1
keybind = shift+down=scroll_page_lines:1
# Additional shortcuts, with independent line counts:
keybind = ctrl+shift+k=scroll_page_lines:-5
keybind = alt+j=scroll_page_lines:5
# Remove a default shortcut:
keybind = shift+up=unbind
# Move new windows from the default Ctrl+Shift+N:
keybind = ctrl+shift+enter=new_window
keybind = ctrl+shift+n=unbind
# Conventional Insert clipboard keys:
keybind = ctrl+insert=copy_to_clipboard
keybind = shift+insert=paste_from_clipboard
# Send Shift+Enter and Alt+Shift+Enter as CSI u so TUIs can tell them apart:
keybind = shift+enter=csi:13;2u
keybind = alt+shift+enter=text:\x1b[13;4u
# Pick a URL on screen, or open all scrollback in an editor:
keybind = ctrl+shift+o=pipe_viewport:xurls | fuzzel --dmenu | xargs -r xdg-open
keybind = ctrl+shift+e=pipe_screen:f=$(mktemp) && cat > "$f" && zed "$f"
```

`new_window` opens an independent window in the current directory.
`copy_to_clipboard` and `paste_from_clipboard` act like `Ctrl+Shift+C` and
`Ctrl+Shift+V`. `text:` sends its value with Zig string literal escapes such as
`\x1b`, `\n`, and `\u{2028}` decoded; `csi:` sends `ESC [` followed by its
value. Text actions replace the key's own encoding on press and repeat.
`pipe_viewport:`, `pipe_screen:`, `pipe_selection:`, and `pipe_command_output:`
run their value verbatim with `/bin/sh -c` in the current directory and write
to its stdin the rows on screen, all scrollback and the screen, the selection,
or the last OSC 133 command output. Nothing runs when there is no such text.
`Ctrl+Shift+G` pipes the last command output to `pipe-command-output`.
For `scroll_page_lines`, negative counts scroll up; positive counts scroll down. Counts range from
`-32768` to `32767`. Multiple triggers can invoke the same action; repeating a
trigger replaces its previous binding. Invalid entries leave previous bindings
unchanged. Bindings reload with the configuration.

Triggers combine lowercase `shift`, `ctrl` (`control`), `alt` (`opt`, `option`),
or `super` (`cmd`, `command`) with one key. A single Unicode character such as
`k` or `ö` follows the keyboard layout; names such as `KeyK`, `arrow_up`,
`PageUp`, or `equal` select physical keys. `up`, `down`, `left`, and `right`
are also accepted. Modifiers match exactly (ignoring Caps Lock and Num Lock).
Include Shift when it is held to produce punctuation, for example
`keybind = ctrl+shift++=scroll_page_lines:-5` on a US keyboard.

Configured bindings take precedence over fixed shortcuts below; `unbind`
passes the key to the application instead. Only the actions above are
currently supported; the `pipe_*` actions are Monstar's own. Ghostty sequences, binding flags, and other actions are
not yet supported. Search mode retains its own controls.

| Shortcut | Action |
| --- | --- |
| `Ctrl+Shift+C` / `Ctrl+Shift+V` | Copy / paste |
| `Ctrl+Shift+F` | Search scrollback |
| `Ctrl+Shift+N` | Open a new window in the current directory |
| `Ctrl+Shift+,` | Reload configuration |
| `Shift+Up` / `Shift+Down` | Scroll up / down one line |
| `Shift+PageUp` / `Shift+PageDown` | Scroll back / forward one page |
| `Shift+Home` / `Shift+End` | Scroll to the top / bottom of scrollback |
| `Ctrl++` / `Ctrl+=` / `Ctrl+-` | Adjust the font size |
| `Ctrl+0` | Reset the font size |
| `Ctrl` + left click | Open a hyperlink or detected URI |
| `Ctrl` + right click | Copy a hyperlink or detected URI |
| `Ctrl` + drag | Make a rectangular selection |

Writing-key shortcuts follow the active XKB keyboard layout.

Scrollback search updates as you type. Press `Ctrl+N` and `Ctrl+P` to move
between matches. Press `Enter` to copy a match to the primary selection. Press
`Escape` to restore the previous viewport.

Scrollback keybindings pass through to applications using the alternate screen.

Hold `Shift` while dragging to select text after an application captures the
mouse. Hold `Ctrl+Shift` instead of `Ctrl` to open or copy a link in this
state. Middle-click to paste the primary selection.

While `Ctrl` is held over a link, its target shows in the bottom-left corner.
An OSC 8 hyperlink's text can differ from its target, so monstar asks before
opening one that is not `http`, `https`, or `mailto`: `O` opens, `C` copies,
`Escape` cancels.

## Linux integration

- XDG desktop portals open links, local files, and directories. Portal
  settings provide desktop light/dark and reduced-motion preferences. Link
  opening uses Wayland activation tokens.
- D-Bus session services provide desktop notifications and launcher progress.
  Notification actions can activate the terminal window.
- Under systemd, Monstar launches new windows opened with `Ctrl+Shift+N`
  through the systemd user manager; elsewhere it launches them directly.
  Optional transient scopes place each shell process tree in a separate scope.
- Wayland protocols provide fractional scaling, text-input-v3 IME, cursor
  shapes, clipboard and primary selection, server-side decorations, named app
  icons, activation, system bell, and translucent background blur support.

Enable a transient systemd scope for each newly spawned shell with:

```conf
linux-cgroup = always
```

If the session bus or systemd scope is unavailable, Monstar leaves the shell
in its inherited cgroup. Link opening falls back to `xdg-open` when the portal
is unavailable. Monstar disables optional Wayland protocols when the
compositor does not support them.

Monstar speaks the required subset of the D-Bus wire protocol directly, so
D-Bus is not a build or library dependency. Pass `-Ddbus=false` to compile the
client out entirely, at the cost of desktop notifications, launcher progress,
portal-based link/file opening (falls back to `xdg-open`), portal appearance
detection, and systemd cgroup isolation. Nothing else is affected. `systemd`
itself is never a build dependency; it is only used at runtime, over the
session bus, when `linux-cgroup = always` is configured and a systemd user
session is detected.

## Terminfo

Monstar uses `TERM=monstar` by default. Set `term = xterm-256color` to use a
definition that remote hosts already have, at the cost of Monstar-specific
capabilities.

If a remote server does not recognize `monstar` over SSH, send it the installed
definition from your local machine:

```
infocmp -x monstar | ssh YOUR-SERVER tic -x -
```

Alternatively, send the definition from the latest commit:

```
curl -fsSL https://raw.githubusercontent.com/rockorager/monstar/main/dist/monstar.terminfo \
  | ssh YOUR-SERVER tic -x -
```

See [Ghostty's Terminfo](https://ghostty.org/docs/help/terminfo) docs for
details.

## Performance

Reference distributions recorded on an Intel Core Ultra 7 258V. Lower is
better. Results vary by workload.

### Startup

Launch-and-exit time over 100 fresh runs of `true`:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./dist/benchmark-startup.svg">
  <source media="(prefers-color-scheme: light)" srcset="./dist/benchmark-startup-light.svg">
  <img alt="Box plots of terminal startup times. Monstar has the lowest median at 12.3 milliseconds." src="./dist/benchmark-startup-light.svg">
</picture>

### Keystroke latency

Key event to echoed-frame commit over 200 injected keys:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./dist/benchmark-latency.svg">
  <source media="(prefers-color-scheme: light)" srcset="./dist/benchmark-latency-light.svg">
  <img alt="Box plots of terminal keystroke latency. Monstar has the lowest median at 0.26 milliseconds." src="./dist/benchmark-latency-light.svg">
</picture>

### PTY throughput

Sample-time distributions from eight vtebench workloads:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./dist/benchmark-vtebench.svg">
  <source media="(prefers-color-scheme: light)" srcset="./dist/benchmark-vtebench-light.svg">
  <img alt="Grouped box plots comparing Monstar, foot, Ghostty, kitty, and Alacritty across eight vtebench workloads." src="./dist/benchmark-vtebench-light.svg">
</picture>

vtebench measures producer blocking and PTY read throughput, not frame
presentation or input latency.

<details>
<summary>Benchmark methodology</summary>

- Date: July 15, 2026.
- Session: hardware-accelerated, headless Sway 1.12 at 2560×1440.
- Renderer: GLES2 on the Intel GPU through `/dev/dri/renderD128`.
- Process setup: empty configuration and a fresh process for each terminal.
- Startup: measured with hyperfine 1.20.0 after 10 warmups. Commands were
  `monstar -e true`, `foot true`, `ghostty -e true`, `kitty true`, and
  `alacritty -e true`. The result covers the complete process lifetime, not
  time to the first visible frame.
- Keystroke latency: measured in 120×40 terminals under
  `WAYLAND_DEBUG=client`. The test injected 200 keys with `wtype` at intervals
  from 50 to 100 ms. A marked 20 ms raw-PTY echo delay was subtracted from each
  sample to separate output commits from toolkit-only redraws. The result
  includes client key handling, the PTY round trip, rendering, and buffer
  commit. It excludes physical input, compositor presentation, and display
  latency.
- PTY throughput: measured with the default
  [vtebench](https://github.com/alacritty/vtebench) suite at 120×40 cells. The
  test used the standard 1 MiB minimum sample size and 10-second workload
  limit. The result covers PTY reads, not frame rate, display latency, or
  final-frame presentation.
- Versions: Monstar 0.1.0 (`5b350e2`, `ReleaseFast`), foot 1.27.0,
  Ghostty 1.3.2 tip (`c5a21ed`), kitty 0.47.4, and Alacritty 0.17.0.

</details>

## Development

Building requires:

- Zig 0.17
- ncurses (`tic`)
- Wayland 1.25 core schema
- `wayland-protocols` 1.49
- Dev libs for wayland, fontconfig, freeType, harfbuzz, and xkbcommon
- Monstar negotiates protocol versions at runtime to support older compositors

[mise](https://mise.jdx.dev) installs the development toolchain that
`mise.toml` pins: Zig 0.17.1, [bs](https://github.com/baskingspot/bs) (a fast
Debug-mode Zig compiler), just, shellcheck, and shfmt. `just setup` fetches the
pinned Wayland schemas for distributions that ship older ones. The justfile
builds with bs when it is installed, and upstream Zig otherwise:

```sh
mise install
just setup
just build
just test
just lint
just ci          # build, test, and lint
just zig=zig ci  # the same with upstream Zig, as CI runs it
```

`just --list` shows every recipe.

Development builds can include the headless rendering benchmarks with
`-Dbenchmarks=true`, which enables `monstar --bench`.

Rendering uses exact-sRGB linear-light blending with 8-bit framebuffers and
fractional grayscale text with light hinting and native Adobe CFF stem darkening.
Text coverage is corrected so glyph weight matches encoded-space blending.
No rendering build switch or compositor color management is needed. See
[linear-light blending](docs/linear-light-blending.md) for precision, memory,
and benchmark tradeoffs.

To smoke-test Kitty graphics animation in a running Monstar window:

```sh
python3 scripts/kitty-animation.py
```

The checkerboard image should change colors four times per second for eight
seconds, including while no terminal output or input occurs.
