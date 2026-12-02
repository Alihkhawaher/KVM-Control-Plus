# KVM-Control Plus

A **laptop-as-KVM** tool for Windows: plug a USB HDMI capture dongle into the
target machine and a CH9329 serial HID bridge into your own, and drive the target
from this app — its screen in the preview, your keyboard and mouse forwarded over
the serial link.

This is a rewrite of the C#/WinUI3 `Control3`, rebuilt in Rust around a hard
constraint: **two dependencies, total.**

## Screenshots

![The Devices tab, showing the measured USB link report](docs/screenshots/main-dark.png)

*The **Devices** tab. The "Link & formats" report is measured from the USB hub rather
than guessed — this dongle negotiated **USB 3.x SuperSpeed**, so uncompressed formats
are actually viable here. Both values change if you move it to another port.*

![The controls pane hidden, video filling the window](docs/screenshots/pane-hidden.png)

*"Hide pane" collapses the controls for a video-only view. The button stays in the top
bar ("Show pane" now) and the choice is remembered between runs.*

![The same window in the light theme](docs/screenshots/light-theme.png)

*The light theme. The log panel is the app's own ring buffer, not a console.*


## The picture, in the right colour

The app does its own NV12 → RGB conversion, and what decides whether the result
looks right is knowing what **range** and **matrix** the incoming samples are in.
Both are read off the media type the decoder actually produced, rather than
assumed:

| attribute | value | meaning |
|---|---|---|
| `MF_MT_VIDEO_NOMINAL_RANGE` | 1 / 2 | full 0–255 / studio swing 16–235 |
| `MF_MT_YUV_MATRIX` | 1 / 2 | BT.709 / BT.601 |

That matters because **the format you pick changes the answer**: MJPG is JPEG,
and JPEG is full-range, while the uncompressed formats a UVC dongle offers
natively are studio-swing. Reading full-range data as studio-swing stretches
contrast by ~16% and clips every luma level from 235 upward to flat white — 8% of
the tonal range, and a picture that looks washed out and too bright. The decision
and its reason appear in the log and in the **LINK & FORMATS** panel.

### When the device is wrong: the picture knobs

The media type is the best answer available, and it is still an answer that can be
wrong — a cheap dongle can hand over studio-swing video inside a format that claims
full range, and nothing in the stream contradicts it. So the decode is not the last
word. The **Options** tab has a **PICTURE** section that overrides **source range**
(auto / full 0–255 / limited 16–235) and **matrix** (auto / BT.601 / BT.709), and
adjusts **brightness**, **contrast**, **saturation** and **gamma**. Everything
applies live: the settings are resolved once per frame, so no frame can be half one
setting and half another. At neutral the maths is bit-exact with the unadjusted
decode, so a user who changes nothing sees exactly the picture they saw before the
knobs existed. The choices are remembered in `settings.conf` under `[picture]`.

Which way to move them is measured, not guessed. The luma plane is already being
walked for the 4:2:0 chroma, so the minimum, maximum, mean and the share of pixels
at or below 16 / at or above 235 come out of that same pass, and the window prints
them next to the picture:

```
Source luma   source luma 2…254 (mean 118); 0.3% at or below 16, 61.2% at or above 235
```

A source that never goes below ~16 or above ~235 is the washed-out signature, and
the panel says so and names the fix. A source that reaches both ends is telling you
the transfer function is right, and that what you are looking at is the compression
and the scaling of a 1080p frame into a smaller pane — no range override helps with
that, and the panel says that too.

The same knobs exist headlessly, so two decodes can be compared without the GUI:

```
KVM-Control-Plus.exe --picture range=limited,contrast=1.2,gamma=1.4 --snapshot out/b.bmp
```

**Latency is measured, not guessed.** Every frame carries the instant it was
sampled, and the window shows `N ms now / N ms worst — N fps` (also overlaid on
the video and logged once a second). Capture requests `MF_LOW_LATENCY`, the UI
redraws when a frame arrives instead of at the display's refresh rate, and chroma
is read once per 4:2:0 pair rather than per pixel.


## Why the frame queue holds exactly one frame

On 2026-10-11 this app committed **478 GB** and took the desktop's compositor down
with it — twice. The full post-mortem is in
[`docs/CRASH_2026-10-11.md`](docs/CRASH_2026-10-11.md); the short version is that
frames went to the UI through an **unbounded channel**, and a queue with no bound is
only safe as long as its consumer keeps consuming. A UI does not: on Windows a
minimised or invisible window never receives `RedrawRequested`, so the UI stops
draining while capture keeps producing 6 MB per frame. The arithmetic names the
contents exactly — 478,142,341,120 ÷ 6,220,800 = 76,861.9 frames.

Frames now wait in a **single slot**: a newer frame replaces the waiting one. The
queue is one frame long, always, whatever the UI does. That is also what live video
wants — the newest frame, never a backlog.

Two more defences sit behind it:

- **Backpressure.** If nothing has been collected for two seconds, the capture loop
  keeps reading samples (so the picture is current the moment the window returns)
  but stops converting them. A stalled UI costs no CPU.
- **A commitment ceiling.** Committed memory is checked once a second; past 4 GiB
  (override with `KVM_MAX_COMMIT_MB`), capture stops and says so, instead of growing
  until the machine's memory runs out. A bug should be able to damage this app, never
  the machine it runs on.

**A GUI run now always leaves a log** at `%APPDATA%\KVM-Control Plus\last-run.log`.
Before this, the message that would have named the failing allocation went to a
console the GUI had given back to Windows, so nothing survived the crash.

`--soak <seconds>` reproduces the condition that was fatal — a producer with nobody
collecting — and prints the committed memory while it runs:

```
$ KVM-Control-Plus.exe --soak 20
produced 61, collected 0, peak commit 18.8 MB, ceiling 4096 MB
PASS — 61 frames produced with nobody collecting, memory stayed flat
```


## Why it is lean, on purpose

```toml
eframe  = "0.35"   # GUI
windows = "0.62"   # every bit of platform plumbing
```

That is the entire dependency list. Everything the original pulled in — a serial
crate, a capture crate, an image crate, serde, anyhow, a channel crate — has been
replaced by a few hundred lines of code on top of the `windows` crate:

| Normally you'd use | What this project does instead |
|---|---|
| `serialport` | `CreateFileW` + `BuildCommDCBW` + `PurgeComm` + `ReadFile`/`WriteFile` |
| `nokhwa` / `capture` | MediaFoundation source reader (`MFCreateSourceReaderFromMediaSource`) |
| `image` | a BMP writer, and MediaFoundation's own MJPG decoder |
| `serde` / `serde_json` | a hand-rolled `key = value` settings file |
| `anyhow` | the `windows` crate already returns `Result` with rich codes |

`eframe` links statically through OpenGL, so the result is one `.exe` with no
runtime, no DLL folder, and no installer.

### What actually ships

**One file: `KVM-Control-Plus.exe`, 7.9 MB.** No DLLs, no assets folder, no config to
install, no runtime to download.

Verified against the PE import table: the binary imports **23 libraries, every
one of them a Windows system DLL** (`kernel32`, `user32`, `gdi32`, `opengl32`,
`mf`/`mfplat`/`mfreadwrite` for MediaFoundation, `setupapi`, `ole32`, …). The C
runtime is linked statically — see `.cargo/config.toml` — so there is *no*
dependency on `VCRUNTIME140.dll` or the VC++ redistributable. That matters: with
the default dynamic CRT, "one file" would only be true on a machine that already
happened to have the redistributable installed. Static CRT costs ~170 KB.

Build with plain `cargo build --release`; the flags come from `.cargo/config.toml`
and apply automatically. For a build you publish, run `tools/build-release.ps1` instead:
it adds the same flags plus `--remap-path-prefix`, so the .exe doesn't carry the build
PC's user folder or project path, and it checks the result.

## The icon

The mark is a bolted porthole — a window into another machine, with light coming
through it. The window is the product's whole idea, whatever it ends up called. It is **generated, not drawn**: `tools/make_icon.py` renders it with
pure stdlib math (no Pillow, no SVG tooling) and writes the whole set.

```sh
python tools/make_icon.py     # assets/icon.ico, icon.rgba, previews
```

- `assets/icon.ico` — 16/24/32/48/64/128/256, 32-bit entries. Sizes **below 48px
  are rendered without the bolts**: eight bolt heads average into grey noise at
  that scale, so the small sizes get a simpler mark rather than a smudge.
- `assets/icon.rgba` — flat 256×256 RGBA for the window and taskbar icon, handed
  straight to `eframe::IconData`. Raw bytes rather than a PNG, because decoding a
  PNG would mean adding an image crate for one file.
- `assets/icon_preview.png` — every size on a dark and a light band, so the set
  can be judged the way Windows will actually draw it.

The `.ico` is compiled into the exe by `build.rs` driving the SDK's `rc.exe`
directly — no `winres`/`embed-resource` build dependency — along with version
info, so `KVM-Control-Plus.exe` reports a real product name and version in Explorer's
Properties. If `rc.exe` is absent the build warns and continues; cosmetics must
never break the build.

## Build

```sh
cargo build --release      # target/release/KVM-Control-Plus.exe
cargo test                 # 90 tests
```

Requires the MSVC toolchain (Rust 1.93 + VS 2022 verified). The `windows` crate
features are listed in `Cargo.toml`; add none you do not need.

## Use

Run it with no arguments for the GUI. The **Devices** tab carries a
*"Link & formats — why the picture looks like it does"* report that answers the
two questions that actually matter when the preview is black:

- **Which USB mode is the dongle running in?** Measured from the hub, not
  guessed — SuperSpeed (5 Gbit/s) or High Speed (480 Mbit/s).
- **Which formats can this link physically carry?** Every format the device
  offers, with the bandwidth each one costs and whether it fits.

Uncompressed 1080p needs 155–207 MB/s. A USB 2.0 link carries about 40 MB/s. On
a USB 2.0 link **only MJPEG can work** — an uncompressed selection will "stream"
fine and show you filler frames forever. The app says so instead of leaving you
to work it out.

**When the KVM cable isn't found**, the app says why instead of showing an empty
list. The cable has two different ends: the CH340 serial end goes into *this* PC
and the CH9329 end (it shows up as a keyboard and mouse, "WCH UART TO KB-MS")
goes into the computer being controlled. If the CH9329 end is the one in this PC,
the top bar shows an amber **"No KVM cable — why?"** badge whose tooltip, the note
under the port picker and `--list-ports` all say the cable is plugged in
backwards. A serial end with no driver (no COM port) and nothing plugged in at all
are told apart the same way.

**One button starts the whole session, and nothing is grabbed.** With a KVM cable
connected, the Devices tab's button reads **▶ Start video + KVM**. It works like a
remote-desktop app (RustDesk and the like): your cursor stays free, and over the
picture it moves the other computer's pointer to the same spot — absolute
positions, so the two cursors agree. A click or the wheel inside the picture goes
to the other computer; a drag that starts in the picture keeps going there until
you let go. The keyboard follows the picture's focus: after Start, or a click in
the picture, typing goes to the other computer; a click anywhere else in the
window, or switching to another window, brings it back here (and releases every
key on the other side, so none stays held). A banner on the picture says which
way input is going, and another says when the other computer's screen is
entirely black. **■ Stop** hands everything back before it stops the video.

**Grabbing is optional.** *Input → Grab mouse & keyboard* switches to the old
behaviour for games and full-screen apps: Start then captures the keyboard and a
relative mouse, your own cursor freezes, and a banner names the way back
(middle-click by default, or Ctrl+Shift+Alt+Backspace). **▶ Grab KVM** or a click
on the picture grabs again after leaving.

**Several KVM cables.** The cable list sits right under Start and names each
cable's USB socket ("USB-SERIAL CH340 (COM8) — USB port 2, hub 7"), so two
identical cables can be told apart; the connected one is marked. Picking a cable
connects to it straight away, switching from the current one. At startup the app
reconnects the cable used last time, or the only one there; with several and none
used before it asks rather than guessing, since a guess would put your keyboard on
the wrong computer. A cable plugged in while another is connected never takes over.

**Each cable remembers its picture.** A target is a KVM cable plus a capture dongle,
plugged into this PC separately, so nothing in the USB tree says which dongle
belongs to which cable. The app learns it instead: whenever video runs with a cable
connected, that pair is saved (`pair_COM8 = …` under `[pairs]` in
`settings.conf`). From then on, picking the cable switches the picture to its
dongle — restarting a running picture on it — and picking the dongle connects its
cable, so one pick chooses the whole target. The video list names each source's
cable ("Hagibis — with COM8") and numbers dongles that share a name. A dongle
plugged in while the app is open is picked up with the next device change.

**Are my keys arriving?** *Test keys* in the cable's status card (or `--key-test`)
taps Caps Lock twice on the other computer and reads its Caps Lock LED back
through the chip. The LED is set by the other computer's own OS, so a change
proves the whole key path without needing a picture.

**Plugging the cable in or out needs no button.** Windows tells the app when a
device comes or goes; half a second after the last such message it rescans the
ports. A KVM cable that has just appeared is connected (with *Auto-connect* on,
by the same rule as at startup), and a connected one that has been pulled out is
released — which also hands your keyboard and mouse back, since they would
otherwise still be captured for a remote that can no longer receive them.

**Hide pane** in the top bar collapses the controls for a video-only window, which is
what you want once a session is running; the choice is remembered in the settings file
and the button stays reachable either way. The pane scrolls — its content is roughly
twice the height of a normal window — so its scroll bar is drawn *solid* rather than
egui's default, which fades the handle to invisible while idle and makes a long pane
look like it was simply cut off.

### The window, and the console

The exe is built as a **console** application on purpose: the headless modes below have
to behave like ordinary command-line tools — output on the terminal, the shell waits for
them, the exit status means something.

The cost is that a double-click would also open a console showing the same log the GUI
panel already carries. So the app gives that console back to Windows *before it draws
anything* — but only when it is the **sole owner** of it. If `cmd.exe` or PowerShell is
sharing the console, detaching would close your terminal and swallow the output you ran
the command for, so it is left strictly alone.

| How you start it | Console |
|---|---|
| Double-click, no flags | none ever appears |
| Double-click with `--trace` / `--level …` | none — that is still the GUI |
| `--list-devices`, `--usb`, `--snapshot …` from a terminal | kept: output, waiting and exit code as normal |

Nothing is lost or silenced by this. Verbose logging is a first-class feature of the
project (see *Project policy*): every line still goes to the in-memory ring buffer that
feeds the panel, and the first line the panel shows says the console was detached.

### Headless modes

Everything the GUI knows is reachable from the command line, which is how the
capture problem was diagnosed in the first place:

| Flag | Does |
|---|---|
| `--version` / `-V` | version + build timestamp |
| `--list-devices` | video capture devices |
| `--list-formats <n>` | every native format of device *n* |
| `--list-ports` | serial ports, with reasons when empty |
| `--key-test [COM]` | Caps Lock twice on the target, LED read back: do keys arrive? |
| `--probe <n>` | open device *n* through MediaFoundation |
| `--usb` | **measured** USB link speed + the bandwidth arithmetic |
| `--snapshot <out.bmp> [n]` | save a frame (waits for a non-black one) |
| `--raw-probe <count> <n>` | walk all native formats, classify varying vs uniform |
| `--grab-native <index> <n>` | dump one raw, undecoded sample to disk |
| `--level <lvl>` `-v` `--trace` `-q` | log verbosity |

## Documentation

- [`docs/TODO.md`](docs/TODO.md) — living status: what is done, verified, and next.
- [`docs/CODE_MAP.md`](docs/CODE_MAP.md) — every module, the data flow, and the
  rules that keep the codebase lean.
- [`docs/CAPTURE_DIAGNOSIS.md`](docs/CAPTURE_DIAGNOSIS.md) — the full measured
  investigation into why a black picture happens, and what each cause looks like.

## Project policy

**Verbose logging is permanent.** Log lines are never removed to tidy up — if a
quieter view is wanted, add a level filter. The same applies to the UI: when the
app knows why something is wrong, it explains it on screen rather than showing a
bare error.
