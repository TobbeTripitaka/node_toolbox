# node_toolbox

node_toolbox is a Python toolbox for working with SmartSolo seismic nodes. It provides code for harvesting data from the nodes; selecting, reading, analysing, and locating the measurements; checking sensor health; and converting the data to community-standard formats, without the need for SoloLite. It was developed with remote field conditions in mind; it is built for flexibility where cold, remote sites and limited logistics constrain how nodes can be deployed and serviced.

---

## What it does

A SmartSolo node writes several kinds of files: a state-of-health log, the raw seismic data in `.DLD` files, the acquisition script and the results of a sensor test run every time the node starts. `node_toolbox` reads all of them.
With it you can:

- **Harvest the nodes.** Connect the nodes to a laptop with their USB cables
  and copy everything on them into a dated backup folder. The copy is then
  quality-controlled (QC): every copied file is checked against the original on the node, and each node
  gets a status of OK, FAIL or SKIP. This step is a bash script and needs no
  Python (see [Harvest](#harvest-copying-nodes-over-usb)).
- **Do the bench tasks between deployments:** check the settings on each node,
  archive a harvest, wipe nodes that are fully harvested, and program them
  with a new settings file.
- **Find where and when each node recorded,** from the GPS positions and times
  in the logs.
- **Select nodes by area and time,** for example all nodes within 2 km of a
  point during one week.
- **Cut and convert the data** to MiniSEED, SEG-Y or an SDS archive, with
  StationXML station metadata.
- **Check sensor health and orientation,** from the boot-time sensor tests, the
  electronic compass and the tilt sensor.

## Documentation

The guides in [`docs/`](docs/) explain the nodes and the toolbox in more depth:

| Guide | What it covers |
|---|---|
| [SmartSolo basics](docs/SMARTSOLO_BASICS.md) | Start here if you are new to SmartSolo data: the files on a node, the log records and why there are so many kinds, the boot self-test in `[DeviceInfo]`, and the timing, polarity, gain and firmware details that matter |
| [User guide](docs/USER_GUIDE.md) | How to use every module, with code examples |
| [DLD format](docs/DLD_FORMAT.md) | The byte-level layout of the raw `.DLD` data files |
| [Clean-room statement](docs/CLEAN_ROOM.md) | How the DLD reader was written without vendor software |
| [Findings](docs/FINDINGS.md) | Everything learned from the DLD files while building the toolbox |
| [Harvest README](harvest/README.md) | The harvest script and its bench tasks (check, archive, wipe, program): folder layout, options, troubleshooting and exit codes |

## node_toolbox software modules

The Python code is in the [`lib/`](lib/) folder, one module per task. Each module
can be used on its own; the [user guide](docs/USER_GUIDE.md) describes them in
detail.

| Module | What it does |
|---|---|
| `smartsolo_log` | `DigiSolo.LOG` → pandas (temperature, voltage, GPS, tilt … against time; boot records) |
| `smartsolo_locate` | Deployments (one per power-up, at the first stable GPS fix); selection by radius, polygon and time |
| `smartsolo_dld` | Raw `.DLD` files read directly ([format](docs/DLD_FORMAT.md), [how it was made](docs/CLEAN_ROOM.md)) |
| `smartsolo_waveforms` | Index MiniSEED / SEG-Y / DLD files, cut windows with SEED codes, write MiniSEED + StationXML |
| `smartsolo_batch` | Whole harvests → SDS archive + harvest database, in parallel |
| `smartsolo_node` | Script, `device.ini`, pulse test, boot-by-boot sensor QC |
| `smartsolo_response` | Instrument responses from `instrument_responses/` (StationXML): AusPass (default), DTCC, NRL, nominal; `inspect_instrument_response` |
| `smartsolo_orientation` | eCompass and tilt: circular statistics, rotation, IGRF declination, azimuths |
| `smartsolo_config` | All processing settings in one YAML/JSON file |

## Install

```bash
git clone https://github.com/TobbeTripitaka/node_toolbox.git
cd node_toolbox
git lfs install && git lfs pull      # raw DLD sample data (~45 MB, Git LFS)
pip install -r requirements.txt
pytest -q tests
```

Optional: `pip install ppigrf` for magnetic declination (compass headings to
true north). Everything else works without it, as explained in the
[user guide](docs/USER_GUIDE.md#compass-and-tilt).

No packaging is needed yet; put `lib/` on the Python path:

```python
import sys
sys.path.insert(0, "path/to/node_toolbox/lib")
import smartsolo_log as sl, smartsolo_locate as loc, smartsolo_waveforms as wf

df   = sl.read_log("data/nodes/453021267/DigiSolo.LOG")       # one row per log record
sl.plot_series(df, ["temperature", "voltage", "tilted_angle"])
deps = loc.build_deployments("data/nodes")                    # where and when each node recorded
sel  = loc.select_deployments(deps, point=(-71.549, 11.117), radius_km=2)
```

A whole drive of DLD files to MiniSEED and StationXML in one call:
`wf.convert_dld("/media/drive", out_dir="out", log_root="/media/drive")`.
A whole harvest to an SDS archive: `python lib/smartsolo_batch.py settings.yaml /media/harvest_01`.


## Using conda 

Example install using `conda`

```git clone https://github.com/TobbeTripitaka/node_toolbox.git
cd node_toolbox
git lfs install && git lfs pull
conda create -n your_env_name
conda activate your_env_name
pip install -r requirements.txt
pytest -q tests
conda env config vars set PYTHONPATH=$PWD:$PWD/data/:$PWD/docs/:$PWD/examples/:$PWD/harvest/:$PWD/instrument_responses/:$PWD/lib/:$PWD/notebooks/:$PWD/paper/:$PWD/scripts/:$PWD/tests/$
```


## Harvest: copying nodes over USB

[`harvest/smartsolo_copy.sh`](harvest/smartsolo_copy.sh) copies the data from SmartSolo nodes connected over USB into a backup folder and prints a QC summary. It is plain bash, runs on macOS (including the default bash 3.2) and Linux, and needs neither Python nor `sudo`. The rest of the toolbox reads its output directly.

```bash
cd harvest
cp smartsolo_copy.conf.example smartsolo_copy.conf     # once; set out_path
./smartsolo_copy.sh -n --expect 12                      # dry run: what is found, what is new
./smartsolo_copy.sh    --expect 12 --eject ask          # copy, then confirm before ejecting
./smartsolo_copy.sh    --expect 12 --check --no-copy    # settings of each node only
```

- **One dated folder per harvest:** `<out_path>/<serial>/<YYYYmmdd_HHMMSS>/`.
  A later harvest of the same node stores only files that are new or changed,
  so data files are not copied twice.
  - Nothing is overwritten: a log that grew is stored again, and the old
    version stays where it was.
  - Every harvest folder has a `_harvest_manifest.tsv` listing every file
    that was on the node and the folder that holds it.
  - Folders from older versions of the script are recognised as earlier
    harvests.
- **Safe by design:**
  - The nodes are only read, and nodes the script mounts are mounted read-only,
    unless you ask for `--wipe` or `--program` and confirm.
  - Each harvest is written to `<stamp>.incomplete/` and renamed only after
    every new file has been checked. Failed or interrupted copies stay
    `.incomplete` and are never treated as an earlier harvest.
  - A lock stops two runs writing to the same folder, every run is logged
    in `_harvest_logs/`, and free space is checked before copying.
- **Finds every node before starting:**
  - It mounts attached nodes the system missed, retrying for those that only
    mount after several attempts, and waits for file-system checks to finish.
  - If the number of nodes mounted does not match `--expect N`, it warns and
    copies nothing. Use `--interactive` to reseat nodes and rescan, or
    `--allow-missing` to copy what was found.
- **Ejecting:** `--eject auto` ejects straight away, `--eject ask` asks first,
  and `--eject no` (the default) never ejects. Only nodes whose copy passed QC
  are ever ejected.
- **QC:** a per-node status (OK, FAIL or SKIP), an optional QC CSV, and exit
  codes for use in other scripts.

See [harvest/README.md](harvest/README.md) for the folder layout, every
option, the config file, troubleshooting for nodes that do not mount, and
the exit codes.

### Bench tasks between deployments

The copy script also does the bench work between deployments. In one run the
order is check, copy and QC, archive, wipe, program, eject:

```bash
./smartsolo_copy.sh --expect 12 --check --archive --wipe --program next_survey.xml --eject auto
```

- `--check` shows the settings of each node and flags gains that differ from
  the log, channels with different gains, and nodes that differ from the rest
  (or from `--against FILE`).
- `--archive` packs the latest harvest of each node into a `.tar.gz` with
  SHA-256 checksums, and reads it back.
- `--wipe` deletes the data on a node only if every file on it is in the
  node's latest verified harvest.
- `--program FILE` checks the settings file, refuses nodes of another device
  type, backs up the old `sct_par.xml` and reads the new one back.

`--wipe` and `--program` show a plan and change nothing until you type `yes`.
See [harvest/README.md](harvest/README.md#bench-tasks).

The same tasks are in [`harvest/smartsolo_bench.py`](harvest/smartsolo_bench.py),
which needs only Python 3.8+ (standard library), for nodes given as paths:

```bash
python3 harvest/smartsolo_bench.py check   --volumes-root                       # settings on every node (read-only)
python3 harvest/smartsolo_bench.py archive -o /backup --all                     # verified harvests -> .tar.gz + SHA-256
python3 harvest/smartsolo_bench.py wipe    --volumes-root -o /backup -n         # what would be deleted
python3 harvest/smartsolo_bench.py program next_survey.xml --volumes-root -n    # check a settings file against the nodes
```

See [harvest/README.md](harvest/README.md#bench-tasks-smartsolo_benchpy).

## Notebooks

The functionality is best shown through the notebooks in
[`notebooks/`](notebooks/): six **tutorials**, in the order of a typical
workflow, and **case studies**. They use only the data in this repository and
are stored with their outputs, so they can be read on GitHub without running
them. To run them, start Jupyter in their folder after `git lfs pull` (the DLD,
batch and break-test notebooks read the raw DLD files).

### Tutorials

| Notebook | What it demonstrates | Data |
|---|---|---|
| [1. Reading logs](notebooks/tutorials/smartsolo_log_demo.ipynb) | Parsing `DigiSolo.LOG` into one wide, UTC-indexed DataFrame; checking the record counters in `df.attrs`; plotting temperature, battery voltage, GPS and tilt against time with pandas or `plot_series`; time windows and resampling; one record type at a time; expanding list fields (satellite IDs, signal strength); errors and notifications; several nodes at once; device metadata per boot (firmware, script, boot-time geophone test); export to CSV or Parquet | Antarctic logs (`data/nodes/`) |
| [2. Deployments, selection and extraction](notebooks/tutorials/select_and_extract_demo.ipynb) | Finding logs anywhere on a drive by their content; one deployment per power-up at the first stable GPS fix, and why cold-start fixes are skipped; position drift; selection by radius, polygon (shapely, GeoJSON, GeoPackage ...) and time; a cached waveform index; cutting windows with SEED codes from a mapping table; daily or hourly output without holding the data in memory; StationXML and station tables; the one-call `extract_region` | Antarctic logs + synthetic MiniSEED |
| [3. Raw DLD files](notebooks/tutorials/dld_demo.ipynb) | The DLD header (serial, firmware, start/end, position when the file was closed); the per-block time tags (GPS week and time of week, text time, position, time since GPS sync); why the text time is 1 s off and jumps 2 s while the GPS time of week does not, shown with the excerpts in `data/timing_example/`; reading samples and their continuity across tags; deployments from DLD positions; export to MiniSEED, SEG-Y and StationXML; `convert_dld` for a whole drive | break test, timing excerpts |
| [4. Batch conversion](notebooks/tutorials/batch_convert.ipynb) | The settings file (YAML/JSON) and a template of all settings; AusPass vs DTCC response constants and gain handling; a dry run; converting six nodes in parallel to an SDS archive; the harvest database (runs, source files, day files); reruns that skip converted files and redo files converted with other timing settings without duplicating samples; reading the archive with an ObsPy SDS client and removing the response; GPS sync diagnostics; window files (SEG-Y) instead of SDS; the command line | break test |
| [5. Node QC and orientation](notebooks/tutorials/node_qc_demo.ipynb) | What a node folder contains (`device.ini`, acquisition scripts, `PULSE_*.WAV`); test limits from the script; the pulse test read at its true 1000 sps, damped-oscillator fits of natural frequency and damping, and the noise floor in µV; polarity and channel naming (AusPass/ANSIR); boot-by-boot geophone QC, the effect of temperature on coil resistance, and noisy tests; eCompass and tilt with circular statistics, slow rotation and IGRF declination; azimuths in StationXML; instrument response options | Antarctic nodes (`data/nodes/`) |
| [6. Instrument responses](notebooks/tutorials/instrument_responses.ipynb) | The DT-SOLO geophone and its shunt; the response models in `instrument_responses/` (AusPass default, DTCC, NRL with FIR stages, nominal, and a joke) compared with `inspect_instrument_response`; preamp gain in dB or powers of two; linear- and minimum-phase anti-alias filters and their delay; temperature; the models applied to break-test data; adding a model | break test, `instrument_responses/` |

### Case studies

| Notebook | What it demonstrates | Data |
|---|---|---|
| [Break test](notebooks/case_studies/break_test.ipynb) | A complete analysis of six nodes read straight from their DLD files: positions and pick-up times from the GPS in the time tags; node health from logs and pulse tests; event detection on node pairs and apparent vehicle speeds; the ten strongest stops; record section, spectrogram and stacked spectrum; particle motion; engine speed from the firing tone; a search for a laughing baby; the signal as audio | break test (`data/break_test/`) |
| [Cold battery check](notebooks/case_studies/cold_battery_check.ipynb) | Every `DigiSolo.LOG` in a folder: does temperature change how fast the battery voltage drops? Overall discharge rates; the 6-h voltage gradient against temperature, controlled for the state of charge, with bootstrap uncertainties; whole-day windows; the delayed daily voltage response; two nodes side by side; days left to the low-battery threshold | all logs under `data/` |

## Repository layout

```
lib/                 the modules above
notebooks/           tutorials/ and case_studies/ (see above)
docs/                SMARTSOLO_BASICS, USER_GUIDE, DLD_FORMAT, FINDINGS, CLEAN_ROOM
examples/            example settings file for batch conversion
instrument_responses/ suggested responses as StationXML + response.yaml (auspass default, dtcc, nrl, nominal)
data/break_test/     6 nodes, raw DLD + logs + pulse tests (Git LFS), a Land Cruiser braking
data/nodes/          logs (and one node folder) from two nodes in Dronning Maud Land
data/timing_example/ two 3-min DLD excerpts showing the 2-s label jump (Git LFS)
harvest/             smartsolo_copy.sh (bash): copy nodes over USB into dated harvest folders, with QC and
                     bench tasks (check, archive, wipe, program); smartsolo_bench.py (same tasks, Python);
                     README, example config
scripts/             synthetic MiniSEED/SEG-Y test data
tests/               pytest tests and fixtures
paper/               figure script and figures for the software report
```

## Independence and trademarks

The DLD reader was written from scratch from a byte-level description ([docs/DLD_FORMAT.md](docs/DLD_FORMAT.md)). That description was worked out
only from our own data files and public information, without decompiling
or disassembling any vendor software ([docs/CLEAN_ROOM.md](docs/CLEAN_ROOM.md)).
It only reads `.DLD` files and never modifies them. SmartSolo, SoloLite and
DTCC are names and trademarks of their owners; this project is not
affiliated with or endorsed by them.
