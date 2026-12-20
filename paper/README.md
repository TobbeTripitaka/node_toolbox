A Software Report is being prepared for SEISMICA.


Figures: `cd paper && python make_figures.py` (all) or `python make_figures.py 2 5` (selected).
Fig. 1 (workflow) is drawn in TikZ in the manuscript; the script makes Figs. 2-6:

- `fig02_dld_format`: DLD file layout, samples across a tag, GPS sync and tag step
- `fig03_state_of_health`: temperature, battery, tilt and eCompass from DigiSolo.LOG
- `fig04_location`: GPS fixes and drift of the two Antarctic nodes
- `fig05_pulse_test`: pulse test and natural frequency from the pulse file vs the log
  (values in `fig05_pulse_vs_log.csv`)
- `fig06_timing`: leap-second change in the text time labels (not in the paper at present)

Figs. 2 and 6 need the raw DLD files (`git lfs pull`).
The look is set in one place, `paper/style.py`: thin grey left/bottom spines, no grid except faint
horizontal lines where values are read, panel letters at a fixed offset, and a muted palette and
colour maps from Crameri's perceptually uniform scientific colour maps (`pip install cmcrameri`).
Titles are left out; the captions in the manuscript explain the panels.
