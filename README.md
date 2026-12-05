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

## License

GPL-3.0-or-later. Free to use and modify; see `LICENSE`.

## Support

[GitHub Sponsors](https://github.com/sponsors/Der-Tino) · [Ko-fi](https://ko-fi.com/dertino)
