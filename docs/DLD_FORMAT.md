# SmartSolo DLD file format (reverse-engineered)

---

Notes from IGU-16HR 3C files written by firmware V1.0.5.6kp, V1.0.8.1be, and
V1.1.2.0be at 250, 500, and 1000 samples/s. See also [FINDINGS.md](FINDINGS.md).

This description was worked out only by inspecting data files recorded by our
own nodes and comparing them with the nodes' log files and with public
information. No vendor software was decompiled or disassembled, and no vendor
code or confidential documents were used ([CLEAN_ROOM.md](CLEAN_ROOM.md)).
Nothing here comes from DTCC format documentation, so treat it as a working
hypothesis and check it against a SoloLite export
(`smartsolo_dld.compare_with_export`) when one is available.

Implemented in [`lib/smartsolo_dld.py`](../lib/smartsolo_dld.py).

## Files

One file per component and recording: `seis000X.DLD`, `seis000Y.DLD`,
`seis000Z.DLD`, then `seis001?.DLD` after the next power-up, etc. The file
number matches the `Start Acquisition FileName = "Seis000.DLD"` notices in
`DigiSolo.LOG`. File sizes are multiples of 512 bytes.

```
offset        size   content
0x000          512   file header
0x200         3000   block 0: 1000 samples, int24 little-endian, two's complement
0x200+3000      72   time tag 0
                     block 1 (3000 bytes) + tag 1 (72 bytes)
                     ...
                     block n-1 + tag n-1   (ends exactly at end of file)
```

Period: 3072 bytes = 1000 samples + one tag. Samples are continuous across
tags (verified by checking that the signal shows no extra jumps at the
block boundaries).

## File header (512 bytes, little-endian)

| offset | type | example | meaning |
|---|---|---|---|
| 0x000 | char[16] | `DTCCSZ-TEC-FTS-0` | magic |
| 0x010 | int32 | 2 | format version? |
| 0x020 | char[16] | `453038428` | node serial |
| 0x030 | char[16] | `80004000001` | hardware id? (same on all nodes) |
| 0x040 | char[32] | `IGU-16HR 3C 5Hz`, `DML` | project name from the script |
| 0x060 | int32[2] | 1, 1 | ? |
| 0x070 | char[16] | `V1.0.1.8` | bootloader version |
| 0x080 | char[16] | `V1.1.2.0be` | firmware version |
| 0x090 | char[16] | `022523.00` | start time UTC (HHMMSS.ss) = first tag |
| 0x0A0 | char[16] | `20241008` | start date |
| 0x0B0 | char[16] | `023455.00` | end time = last tag |
| 0x0C0 | char[16] | `20241008` | end date |
| 0x0D0 | int64 | | start tick (ms) |
| 0x0D8 | int64 | | end tick (ms); end − start = duration in ms |
| 0x100 | int32 | 0 | ? |
| 0x104 | int32 | 0 or 18 | GPS−UTC leap seconds known to the receiver (0 = not yet: labels 1 s late; 18: labels 1 s early) |
| 0x108 | int32[5] | 171, 87, 0 … | ? |
| 0x11C | float32 | 1642.0 | altitude (m) at file close |
| 0x120 | int32[4] | 1, 2, 3, 0 | ? |
| 0x140 | char[80] | `dmlparameterscript` | script name |
| 0x190 | float64 | 11.118683 | longitude at file close (not at installation!) |
| 0x198 | float64 | −71.5494405 | latitude at file close |
| 0x1A0–0x1FF | | zeros | |

Header bytes are identical in the X, Y, and Z files of one recording.

## Time tag (72 bytes, after every 1000 samples)

| offset | type | example | meaning |
|---|---|---|---|
| +0 | int32 | 0 | flag? |
| +4 | int64 | 10106305104488 | GPS time: upper 32 bits GPS week, lower 32 bits time of week in ms (= the TOW text at +56); +1000 per tag at 1000 sps, +4000 at 250 sps |
| +12 | char[11] | `203718.00` | UTC time as text, whole seconds – 1 s late until the leap seconds are known, 1 s early after |
| +23 | char[9] | `20250211` | UTC date |
| +32 | float64 | −66.282305 | latitude |
| +40 | int32 | 0, ±1 | probably clock phase error |
| +44 | int32 | 0 … 44800 | time since the last GPS synchronisation, 10 ms units (resets to 0 at each sync) |
| +48 | float64 | 110.530844 | longitude |
| +56 | char[16] | `247057000` | GPS time of week in ms of the *next* GPS pulse (whole seconds) |

- Sample rate = 1000 samples / (tick step / 1000 s). This matches the log:
  `Sample Rate` in `DigiSolo.LOG` / the script is the **sample interval in
  10 µs units** (100 → 1 ms → 1000 sps; 400 → 4 ms → 250 sps; 200 → 500 sps).
- The tick packs GPS week and TOW (`week << 32 | tow_ms`; recognised by
  R. Pickle, ANU). Checked on every tag of all files here (V1.0.5,
  V1.0.8, V1.1.2; 56 files, 121 476 tags): lower 32 bits = TOW text,
  weeks 2255/2256 (V1.0.5), 2346 (V1.0.8), 2335/2353 (V1.1.2) match the dates. Continuity is checked on week × 604 800 000 + TOW, so the weekly
  TOW rollover is not a gap.
- Files cut short (power-off) can end with up to one block of samples after
  the last tag; they are read with the timing of the last tag.
- **Block convention (unverified)**: `tag_marks="block_start"` (default)
  takes tag *k* as the time of the first sample of block *k* (the block
  before the tag). `"block_end"` shifts all samples one block earlier.
  Settle with a SoloLite export of the same file
  (`smartsolo_dld.compare_with_export`).

### Which time to use

Each tag carries a text time and a binary time of week (TOW). The text time is
1 s late while the header leap-second field is 0 and 1 s early once it is 18,
so files spanning the moment the receiver learns the leap seconds jump back
2 s. The TOW is continuous, so the reader defaults to `time_source="tow"` and
computes

$$
t_\mathrm{UTC} = t_0 + 604800\,W + \frac{\mathrm{TOW}}{1000} + \delta - \Delta t_\mathrm{LS},
$$

where $t_0$ is the GPS epoch (1980-01-06), $W$ is the GPS week, TOW is in ms,
$\Delta t_\mathrm{LS}$ is the leap-second offset (18 s since 2017; configurable,
with mismatch warnings), and $\delta$ (`smartsolo_dld.DEFAULTS["tow_offset_s"]`)
defaults to 0. An earlier version used $\delta = -1\text{ s}$ to match the text
labels once leap seconds are known, but comparison with co-located permanent
stations (S1.AUANU, M8.AUANU) showed node data 1 s early with that choice.

Reading $W$ per tag keeps times continuous across weekly rollovers.
`time_source="label"` selects the text time instead, and `read_dld_tags`
reports the difference for every tag. In `data/timing_example/` (also shown in
`notebooks/tutorials/dld_demo.ipynb`), two nodes 21 m apart have label jumps an
hour apart; under label times, `scan_dld` splits one file into overlapping
segments and the cross-correlation lag shifts from 2 s to 0, whereas under TOW
times the lag stays zero throughout.

## Sample values

- Raw ADC counts, int24, **including the preamp gain** (`Channel N Gain`
  in the log: 0–36 dB). SoloLite's "Remove Gain" divides by 10^(gain/20).
- Raw SmartSolo polarity (AusPass: multiply by −1 for the FDSN convention).
- Full scale ±8 388 608 counts; clipping shows up as runs of ±2^23.
- The Z file often starts with a few dozen zero samples.
- X = north–south axis, Y = east–west, Z = vertical (SmartSolo manual);
  the toolbox maps X → N, Y → E.
