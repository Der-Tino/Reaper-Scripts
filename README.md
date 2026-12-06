# Der-Tino Reaper Scripts

REAPER scripts, distributed as a [ReaPack](https://reapack.com) repository.

**Just want the file?** Download the latest script from the
[**Releases page**](https://github.com/Der-Tino/Reaper-Scripts/releases) — every release has the `.lua` file attached
and short install notes. Installing via ReaPack (below) is recommended because it updates automatically.

## Install

1. Install **ReaPack**: download the file for your system from [reapack.com](https://reapack.com),
   put it into REAPER's `UserPlugins` folder (*Options → Show REAPER resource path…*) and restart REAPER.
2. In REAPER: *Extensions → ReaPack → Import repositories…* and paste:

   ```
   https://github.com/Der-Tino/Reaper-Scripts/raw/main/index.xml
   ```
3. *Extensions → ReaPack → Browse packages*, search **Der-Tino**, right-click → *Install*, then *Apply*.
4. Also install **ReaImGui** the same way (search "ReaImGui", it is in the default ReaTeam repository) and restart REAPER.

Updates arrive automatically with *Extensions → ReaPack → Synchronize packages*.

## Scripts

### MIDI Editor / MIDI Velocity Ramp

Builds quantized velocity ramps (fades) as stepped MIDI notes, with a GUI.
Made for light shows with [MIDI-ArtNet-Bridge](https://github.com/Der-Tino/MIDI-ArtNet-Bridge-Plugin)
(velocity = brightness / DMX level), also useful for drum rolls and other repeated-note crescendos.

**Usage:** open a MIDI item in the MIDI editor, select note(s), run *Script: DerTino_MIDI Velocity Ramp.lua*
(Actions list, MIDI Editor section — assign a shortcut or toolbar button), set the ramp, click **APPLY**.

- **Velocity:** start and end value (or start = velocity of the selected note); *Invert* swaps up/down
- **Length:** selected notes, time selection, beats or seconds; *Edit notes individually* fades each note on its own,
  otherwise selected notes on the same key are joined into one ramp
- **Curve:** linear, slow start, fast start, S-curve, with slope; step grid (editor grid, 1/8 … 1/64, triplets)
- **Allow 0:** steps at 0 stay empty instead of velocity 1
- **Preview:** XY chart with the ideal curve, the steps, and a beat / seconds scale

Every change can be undone with a single *Undo*.

### Main / Setlist Manager (beta)

A setlist manager for live playback projects with one region per song. Reorder songs by drag & drop and
press **Apply**: items (audio, MIDI, multichannel stems), markers, other region lanes, automation and the tempo map
are rebuilt in the new order, and every song starts on a full bar so a continuous click never jumps.

**Usage:** run *Script: DerTino_Setlist Manager.lua* from the Actions list (Main section). On first start pick the
ruler lane that holds your songs.

- **Setlist:** include / not played, pauses (bars or seconds; keep, next-song or custom tempo), overlaps,
  groups that always move together, placeholder songs, swap, shift song content by beats / bars / ms
- **Presets:** one setlist per gig, shareable as `.setlist` file or text; loading shows a preview that matches
  songs by region, then by name + length + tempo, and warns about presets from another project
- **Blocks:** the planned show as a zoomable timeline with start times and overlaps
- **Fix:** items running past or outside their song region, region starts, grid drift – shown before fixing
- **Markers:** marker / region list with lane filter, rename, colour, loop; ruler lane editor in Settings

Every Apply is a single *Undo*; list edits have their own undo (Ctrl/Cmd+Z in the window).
Uses REAPER 7 ruler lanes, no SWS needed. Beta – try it on a copy of your show project first.

## License

GPL-3.0-or-later. Free to use and modify; see `LICENSE`.

## Support

[GitHub Sponsors](https://github.com/sponsors/Der-Tino) · [Ko-fi](https://ko-fi.com/dertino)
