#!/usr/bin/env python3
"""Plot ew_enc weak scaling at a fixed payload per node."""

from plot_common import (
    PHASE_LABELS, STYLES, arguments, draw_series, format_axis, plt, read_measurements,
    save_figure, select_series,
)


GIB_PER_NODE = 32
LEGACY_GIB_PER_NODE = 31.9921875


def per_node_rates(point):
    return tuple(rate / point.nodes for rate in point.rates)


def elapsed(point):
    return point.payload / point.rate, point.payload / point.high, point.payload / point.low


def main():
    parser = arguments(__doc__, "weak-scaling")
    args = parser.parse_args()
    try:
        measurements = read_measurements(args)
    except (KeyError, OSError, ValueError) as error:
        parser.error(str(error))
    for gib_per_node in (GIB_PER_NODE, LEGACY_GIB_PER_NODE):
        diagonal = [point for point in measurements if point.payload == gib_per_node * point.nodes]
        if diagonal:
            break
    if not diagonal:
        parser.error("No measurements along the 32 GiB-per-node or legacy diagonal.")

    figure, (rate_axis, time_axis) = plt.subplots(1, 2, sharex=True, figsize=(9.5, 4.4))
    for axis, label, values in (
        (rate_axis, "Throughput per node (GiB/s)", per_node_rates),
        (time_axis, "Seconds at median throughput", elapsed),
    ):
        format_axis(axis)
        axis.set_ylabel(label)
        for algorithm, points in select_series(diagonal).items():
            _, color, _ = STYLES[algorithm]
            axis.axhline(values(points[min(points)])[0], linestyle="--", color=color, alpha=0.45)
            draw_series(axis, algorithm, points, values, args.phase != "write-to-shutdown")

    suffix = "" if args.phase == "write" else "-" + args.phase
    output = args.output or f"weak-scaling{suffix}.svg"
    save_figure(figure, diagonal,
                f"Weak scaling · {PHASE_LABELS[args.phase]} · {gib_per_node} GiB/node",
                output, reference="Ideal from first measured point")


if __name__ == "__main__":
    main()
