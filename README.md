# EDIDIt

Pronounced "E-did-it".

EDIDIt is a small macOS menu bar app for Apple Silicon Macs. It makes multi-monitor setups work when high-refresh monitors take up display capacity that the Mac needs for another screen.

1. **EDID overrides (main feature).** EDIDIt gives macOS an edited copy of a monitor's EDID with the fastest refresh rates removed. Then macOS reserves 1 display pipe for that monitor instead of 2, and the third (or fourth) screen turns on.
2. **Layout restore.** EDIDIt saves the arrangement, resolution, refresh rate, rotation and main display for each set of connected monitors. It puts them back when the same set connects again.

EDIDIt was called DisplayKeeper before. On first launch, it moves the old `DisplayKeeper` data folder to `EDIDIt`.

## Build and install

```bash
./build.sh --install
```

This builds `build/EDIDIt.app`, signs it for this Mac only, and copies it to `~/Applications`.

## Fix "only 2 of 3 displays work"

Apple Silicon Macs reserve display pipes for the fastest mode each monitor offers, not the mode in use. One high-refresh monitor (above about 144 Hz at 4K) can take 2 pipes, and then a third monitor stays dark.

1. Connect your monitors and open EDIDIt.
2. In the menu, select **Limit refresh rate on all displays → 144 Hz maximum…**.
3. Read the list of changes and select **Apply**.

EDIDIt backs up each monitor's own EDID to `EDID/Backups/`. It then writes a copy with no refresh rate above the limit and applies it. If 144 Hz is not enough, try 120 Hz or 60 Hz. To undo, turn off **Apply EDID overrides**, or select **Limit refresh rate on all displays → Remove all overrides…** to also move the override files away.

The limiter changes:

- Base block: detailed timings, standard timings, and the range limits.
- CTA-861 block: detailed timings, the FreeSync maximum, and the HDMI VRR maximum.
- DisplayID block: Type I and Type VII timings, and the range limits.

It does not change CTA video codes (VICs), or DisplayID Type II–VI timings.

To test the limiter on a file without touching a display:

```bash
~/Applications/EDIDIt.app/Contents/MacOS/EDIDIt --limit in.bin out.bin 144
```

## EDID overrides

Put override files in `~/Library/Application Support/EDIDIt/EDID/`. Name each file `<productKey>.bin`. The product key is the 4 bytes at offset 8 of the EDID, written as hex. To see the key of a monitor, hold the pointer over its line in the menu, or run `EDIDIt --status`.

The app applies an override when a monitor connects, after wake, and at launch. The override exists in macOS memory only. The app does not write to the monitor. When you quit the app, the override stays active until the monitor disconnects.

The app uses the private IOKit function `IOAVServiceSetVirtualEDIDMode`. A macOS update can remove or change it. If that happens, the menu says the API is not available.

## Profiles and layouts

A **profile** is one set of connected monitors. Clamshell mode, lid-open mode, and a setup with one monitor turned off are different profiles. EDIDIt selects the profile automatically from the monitors that are connected.

A profile holds one or more named **layouts**, for example "AW3926QW main" and "AW3821DW main". Auto-restore uses the active layout (the one with a check mark).

1. Arrange your displays in System Settings.
2. Select **Save current layout**. The first layout of a profile is called "Default".
3. To keep a second arrangement for the same monitors, arrange them and select **Save as new layout…**.
4. To change arrangements, select a layout in the menu. EDIDIt applies it at once.

Rename or delete profiles and layouts in **Profiles**. Profiles are in `~/Library/Application Support/EDIDIt/layouts.json`. Files from earlier versions are converted on launch.

Auto-restore runs only for 30 seconds after launch, after wake, after the set of connected monitors changes, and after an EDID override is applied. At other times, changes you make in System Settings stay as they are. Select **Save current layout** again to keep them.

Rotation uses the private MonitorPanel framework.

## Command line

```bash
~/Applications/EDIDIt.app/Contents/MacOS/EDIDIt --status
~/Applications/EDIDIt.app/Contents/MacOS/EDIDIt --save-layout
~/Applications/EDIDIt.app/Contents/MacOS/EDIDIt --restore-layout
```

## Logs

```bash
/usr/bin/log stream --level info --predicate 'subsystem == "local.edidit"'
```
