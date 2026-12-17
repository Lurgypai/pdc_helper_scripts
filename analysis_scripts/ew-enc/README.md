# Plot ew_enc scaling

Use a current Python environment with Matplotlib installed. The scripts
accept the TSV files produced by
[`summarize.py`](../../ew-enc-benchmarks/summarize.py) and can run without
Slurm or access to the benchmark data files.

Keep `repeat-summary.tsv` and `controls-summary.tsv` together locally.
Pass their directory to plot all available write measurements for
plaintext, AES-256-GCM, and ChaCha20-Poly1305. Either summary can be
used on its own.

From the `pdc_helper_scripts` checkout, with the summaries in the
current directory:

```bash
python3 -m pip install matplotlib
python3 analysis_scripts/ew-enc/plot_strong_scaling.py .
python3 analysis_scripts/ew-enc/plot_weak_scaling.py .
```

- **Strong scaling** plots aggregate GiB/s against node count. Each
  panel holds the exact total payload fixed. Add `--speedup` to divide
  each curve by its throughput at the smallest node count shared by
  the series in that panel and display ideal linear speedup.
- **Weak scaling** uses the 32 GiB-per-node diagonal for exact-size runs
  and the 31.9921875 GiB-per-node diagonal for the earlier layout. It plots
  GiB/s per node and elapsed seconds implied by median throughput.
  Dashed lines show each algorithm's first measured point.

Points show medians and whiskers show the observed minimum and maximum.
Missing configurations appear as gaps. Use `--phase native-complete`
for write throughput through the final PDC wait, or `--phase api-return`
for throughput through the final PDC start. Both phases exclude MPI
setup and teardown. The default `--phase write` uses the client step
timing and works with older summaries. `--phase write-to-shutdown`
plots median throughput through server exit. Figures default to SVG.
Use `--output figure.pdf` for PDF.

You can also list individual TSV files. Smoke readback rows are
excluded, and the weak-scaling figure only uses points on its fixed
payload-per-node diagonal. An algorithm appears in the legend when the
figure has a measurement for it.

```bash
python3 analysis_scripts/ew-enc/plot_weak_scaling.py repeat-summary.tsv controls-summary.tsv \
  --output weak-scaling-comparison.pdf
```

Use the same build, stripe setting, and rank layout across inputs. Select
one exact build with `--build-id` and the four-server layout with
`--servers-per-node 4` when a summary contains earlier runs. Each
algorithm, node count, and payload combination needs a single summary
row. The plotter rejects duplicates because pooled trial medians cannot
be recovered from separate summary rows.
