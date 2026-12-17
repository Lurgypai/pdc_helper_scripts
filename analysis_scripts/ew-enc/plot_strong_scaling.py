#!/usr/bin/env python3
"""Plot ew_enc strong scaling, holding total payload fixed within each panel."""

from plot_common import (
    PHASE_LABELS, arguments, draw_series, format_axis, plt, read_measurements,
    save_figure, select_series,
)


def main():
    parser = arguments(__doc__, "strong-scaling")
    parser.add_argument("--speedup", action="store_true",
                        help="normalize throughput to the smallest node count shared by each panel's series")
    args = parser.parse_args()
    try:
        measurements = read_measurements(args)
    except (KeyError, OSError, ValueError) as error:
        parser.error(str(error))

    payloads = sorted({point.payload for point in measurements})
    columns = min(3, len(payloads))
    rows = (len(payloads) + columns - 1) // columns
    figure, axes = plt.subplots(rows, columns, squeeze=False, sharey=True,
                                figsize=(4.0 * columns, 3.1 * rows + 0.6))
    for index, (axis, payload) in enumerate(zip(axes.flat, payloads)):
        series = select_series([point for point in measurements if point.payload == payload])
        axis.set_title(f"{payload:.10g} GiB total")
        format_axis(axis)
        if index % columns == 0:
            axis.set_ylabel("Speedup" if args.speedup else "Aggregate throughput (GiB/s)")

        baseline = None
        if args.speedup:
            shared_nodes = set.intersection(*(set(points) for points in series.values()))
            if not shared_nodes:
                axis.text(0.5, 0.5, "No common node count", transform=axis.transAxes,
                          ha="center", va="center")
                continue
            baseline = min(shared_nodes)
            axis.set_title(f"{payload:.10g} GiB total ({baseline}-node baseline)")
            nodes = sorted({node for points in series.values() for node in points})
            axis.plot(nodes, [node / baseline for node in nodes], "--", color="#595959")

        for algorithm, points in series.items():
            factor = points[baseline].rate if baseline is not None else 1
            draw_series(axis, algorithm, points,
                        lambda point: tuple(rate / factor for rate in point.rates),
                        args.phase != "write-to-shutdown")

    for axis in list(axes.flat)[len(payloads):]:
        axis.set_visible(False)
    suffix = "-speedup" if args.speedup else ""
    if args.phase != "write":
        suffix += "-" + args.phase
    output = args.output or f"strong-scaling{suffix}.svg"
    save_figure(figure, measurements, f"Strong scaling · {PHASE_LABELS[args.phase]}",
                output, reference="Ideal speedup" if args.speedup else None)


if __name__ == "__main__":
    main()
