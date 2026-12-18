# rgbforce

Force **RGB** pixel encoding on an external display on Apple Silicon Macs, and keep it
that way across reconnects.

Fixes the **pink / magenta tint** that appears when macOS negotiates YCbCr over HDMI and
the monitor decodes the signal as RGB.

```
$ rgbforce list
NAME               VENDOR   PRODUCT  SERIAL         ADVERTISES                 RULE
VX2452 Series      23139    56878    TVT174882708   RGB + YCbCr 4:4:4          yes

$ rgbforce apply
  VX2452 Series [23139:56878:TVT174882708]: RGB forced
```

## The problem

Plug a Mac into some HDMI monitors — especially through a USB-C/DisplayPort → HDMI
adapter — and everything takes on a pink or magenta cast. It comes back every time you
reconnect.

The monitor's EDID advertises YCbCr support:

| EDID field | Meaning |
|---|---|
| base byte 24, bits 4:3 = `01` | RGB **+ YCbCr 4:4:4** |
| CTA ext byte 3, bit 5 | YCbCr 4:4:4 supported |
| CTA ext byte 3, bit 4 | YCbCr 4:2:2 supported |

macOS sees an HDMI sink that accepts YCbCr and picks it. The monitor then decodes those
chroma channels as if they were RGB, and you get the tint. It is a negotiation mismatch,
not a broken cable or a failing panel.

## Why the old fix does not work any more

On Intel Macs you could drop a patched EDID into
`/Library/Displays/Contents/Resources/Overrides/`. **On Apple Silicon those files are
ignored** — display communication goes through the Display CoProcessor (DCP), which reads
the EDID itself and never consults them.

## How rgbforce works

It does the same EDID patch, but at runtime, through the DCP:

1. `IOAVServiceCopyEDID` — read the EDID off the live link
2. Clear the three YCbCr capability bits and repair both checksums
3. `IOAVServiceSetVirtualEDIDMode` — hand the DCP the patched copy
4. `SLSDetectDisplays` — force the link to renegotiate

The DCP now believes the monitor cannot do YCbCr at all, so it falls back to RGB.

No root. No `sudo`. No SIP change. No kernel extension. No code-signing entitlement.

## Pocketknife (menu bar app)

If you would rather click than type, `app/` builds **Pocketknife** — a menu bar app that
wraps the same engine.

```sh
./app/build.sh && open app/Pocketknife.app
```

A wrench appears in the menu bar. The menu lists every external display with what it
advertises; click one to toggle **Force RGB**. The choice is remembered and reapplied
automatically whenever displays change, so reconnecting just works.

Each display also gets a **brightness** slider. Pocketknife prefers DDC/CI, which drives
the monitor's real backlight, and falls back to a gamma ramp when the link cannot carry
DDC — common with DisplayPort-to-HDMI adapters that do not bridge the I2C lines. The menu
says which method a display is using.

**Brightness Control** can be switched off per display. With it off, the slider is hidden,
the display is left at its native brightness, and Pocketknife sends no DDC traffic to it —
useful for a monitor you drive with its own buttons, or one that reacts badly to DDC.
The RGB fix is independent and keeps working.

Gamma dimming compresses the signal rather than reducing the backlight, so blacks do not
get deeper and low levels can band. Brightness is floored at 25% and restored on quit, so
a display is never left dark with nothing running to undo it.

Detecting DDC needs care: a link with no DDC still returns bytes, and always the *same*
bytes. Pocketknife asks for a real VCP code and a nonsense one and compares the replies —
identical answers mean nothing is listening.

It also has an **NTFS** section listing attached NTFS volumes and whether each is mounted
read-only or read-write. Note that macOS ships only a read-only NTFS driver: Pocketknife
reports status and points you at a write driver, but it cannot write to NTFS on its own.

`Launch at Login` is in the menu. No daemon or LaunchAgent needed if you use the app.

## Install

```sh
make
sudo make install        # /usr/local/bin/rgbforce
```

## Use

```sh
rgbforce list            # identify your displays
rgbforce apply           # apply rules from the config
rgbforce apply --all     # every external display
rgbforce reset           # clear all overrides
rgbforce watch           # apply, then reapply on hotplug
```

### Config

`~/.config/rgbforce/displays.conf` — one rule per line, `vendor:product:serial`:

```
23139:56878:TVT174882708    # ViewSonic VX2452 — pink tint over HDMI
1507:12802:*                # any unit of this model
```

**Displays are opt-in.** Anything without a rule is never touched, and the built-in
display is skipped unconditionally. Run `rgbforce list` to get the numbers.

Matching is done against the EDID the tool reads from each connection, so it does not
care which port you use or what order you plug things in.

### Persisting across reconnects

```sh
cp launchd/io.github.rgbforce.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/io.github.rgbforce.plist
```

`watch` registers a `CGDisplayRegisterReconfigurationCallback` and reapplies about 1.5 s
after a display change, ignoring the reconfiguration storm its own re-detect causes.

## Caveats

- **Private APIs.** `IOAVServiceSetVirtualEDIDMode` and friends are undocumented. Apple
  can change or remove them in any macOS release.
- **Volatile by design.** The override is lost on unplug, sleep, or reboot — which is why
  `watch` exists, and also why nothing here is risky. If something goes wrong, unplug the
  monitor or run `rgbforce reset`.
- **Not every tint is this bug.** If `rgbforce list` already shows `RGB 4:4:4 only` for
  your display, YCbCr is not your problem and this tool will not help.
- Tested on macOS 27.3, Apple Silicon. Intel Macs are not supported — use the old plist
  override there, which still works.

## Prior art

The runtime EDID injection technique comes from these projects, which use it to solve
KVM and resolution problems:

- [debakarr/edid-override](https://github.com/debakarr/edid-override)
- [desertdognl/force-edid](https://github.com/desertdognl/force-edid)
- [danii1's gist](https://gist.github.com/danii1/99fa5f849a4d42807418259abfbf03d5)

[BetterDisplay](https://betterdisplay.pro/) solves the same tint with the same API; its
paid tier is what makes the setting persist. rgbforce does only that one thing, for free.

Note: the three sources disagree on whether the mode argument is passed by value or by
pointer. **By value is correct** — passing `uint32_t` returns `kIOReturnSuccess` and the
override demonstrably takes effect.

## License

MIT
