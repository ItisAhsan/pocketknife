# rgbforce

Force **RGB** pixel encoding on an external display on Apple Silicon Macs, and keep it
that way across reconnects.

Fixes the **pink / magenta tint** that appears when macOS negotiates YCbCr over HDMI and
the monitor decodes the signal as RGB.

```
$ rgbforce list
NAME               VENDOR   PRODUCT  SERIAL         ADVERTISES                 RULE
VX2452 Series      23139    56878    ABC123456789   RGB + YCbCr 4:4:4          yes

$ rgbforce apply
  VX2452 Series [23139:56878:ABC123456789]: RGB forced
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

### NTFS

The **NTFS** section lists NTFS partitions whether or not they are mounted — an unmounted
one is invisible to `statfs`, and that is exactly the case worth surfacing. Each shows its
state, why it is read-only if it is, and a Mount / Unmount action. Mounting goes through
Disk Arbitration (`diskutil`), the only route both third-party drivers document as working
on a physical disk; `mount -F` fails with `EACCES` on `/dev/rdiskN`.

macOS ships only a **read-only** NTFS driver. Writing needs a third-party one, and
Pocketknife deliberately does not install or bundle any. As of December 2026:

| | ttntfs | ntfs4mac |
|---|---|---|
| Built on | FSKit + Linux `fs/ntfs` port | FSKit + libntfs-3g |
| Latest stable | 0.4.2 | 0.1.1 (preview) |
| Licence | GPL-2.0 | GPL-2.0-or-later |
| Scriptable mount | not documented | yes |

Both are young, and the current releases carry real risks:

- **ttntfs 0.4.2**, the latest *stable*, has three data-integrity bugs the project documents
  in its own 0.5.0-beta.1 notes: a sparse-file hole write can leave a deleted file's data
  readable; the compressed writer can overwrite clusters owned by another file; and a failed
  compressed rewrite can lose a 64 KiB block. The fixes are only in the beta.
- **ntfs4mac 0.1.1** is labelled a preview, and its own README says it has not been tested
  on Apple Silicon or on Windows-formatted disks.

So Pocketknife reports and mounts, and leaves the choice of driver — and the risk — to you.
If a drive is yours to reformat and you only need it to work on macOS and Windows,
**exFAT is read-write on both natively** and avoids this problem entirely.

Pocketknife detects a driver if one is installed and will say so in the menu. It also
detects `hiberfil.sys`, since a Windows fast-shutdown leaves the volume unsafe to write
and is a far more common cause of read-only mounts than people expect.

#### How volumes are found, and what is actually tested

`diskutil list` reports a partition's `Content` from the **partition scheme**, not from the
filesystem on it. Built with `mkntfs` and attached as raw disk images, all three layouts are
genuinely NTFS but report differently:

| Layout | `Content` |
|---|---|
| MBR, partition type `0x07` | `Windows_NTFS` |
| GPT, Microsoft basic data | `Microsoft Basic Data` |
| Partitionless whole disk | `""` (empty) |

Matching only `Windows_NTFS` — the Content Hint in Apple's own
`/System/Library/Filesystems/ntfs.fs/Contents/Info.plist` — therefore finds MBR-formatted USB
sticks and **silently misses every GPT-formatted drive**. Pocketknife did exactly that until
this was measured. `Content` is now only a cheap pre-filter, and the filesystem itself is
confirmed with `diskutil info`, whose `FilesystemType` is `ntfs` for all three.

**Verified** against real `mkntfs` filesystems (not hand-crafted boot sectors) attached as raw
disk images on macOS 27.3, Apple Silicon:

- detection of all three layouts above, both mounted and unmounted
- volume name, size and mount point
- read-only detection — `statfs` when mounted, `diskutil` when not
- `hiberfil.sys` detection and the hibernation warning
- Mount / Unmount round trip through `diskutil`

**Not verified**, and not honestly verifiable without the hardware:

- **Anything involving an actual write.** No third-party driver is installed here, so the
  read-write path has never run and `WritableVolume` has only ever been observed `false`.
- Behaviour on a physical external disk rather than a disk image — bus, hot-removal and
  Disk Arbitration timing all differ.
- The menu rendering itself. Every function behind it is tested; the `NSMenu` layout is not.

If you have a real NTFS drive, **Copy NTFS Diagnostics** in the menu — or
`Pocketknife.app/Contents/MacOS/Pocketknife --diagnose` — dumps the raw `Content` strings, the
classification result, the driver detection and the `statfs` flags. Pasting that into an issue
is worth far more than a description of it.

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
23139:56878:ABC123456789    # ViewSonic VX2452 — pink tint over HDMI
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
