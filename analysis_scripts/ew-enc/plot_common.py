"""Read ew_enc summaries and share styles for the scaling figures."""

import argparse
import csv
from dataclasses import dataclass
from math import isfinite, nan
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
from matplotlib import pyplot as plt
from matplotlib.lines import Line2D


NODES = (8, 16, 32, 64)
SUMMARY_NAMES = ("repeat-summary.tsv", "controls-summary.tsv")
STYLES = {
    "none": ("Plaintext", "#595959", "s"),
    "aes256": ("AES-256-GCM", "#0072B2", "o"),
    "chacha20": ("ChaCha20-Poly1305", "#D55E00", "^"),
}
PHASE_LABELS = {
    "write": "Write",
    "api-return": "Write API return",
    "native-complete": "Write I/O completion",
    "write-to-shutdown": "Write through shutdown",
}


@dataclass(frozen=True)
class Measurement:
    algorithm: str
    nodes: int
    payload: float
    rate: float
    low: float
    high: float

    @property
    def rates(self):
        return self.rate, self.low, self.high


def arguments(description, default_output):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("inputs", nargs="+", type=Path, metavar="SUMMARY_OR_DIRECTORY",
                        help="summary TSVs, or a directory containing the repeat and control TSVs")
    parser.add_argument("--build-id", help="select one exact build ID from mixed inputs")
    parser.add_argument("--servers-per-node", type=int, help="select one server layout from mixed inputs")
    parser.add_argument("--phase", choices=PHASE_LABELS, default="write")
    parser.add_argument("--output", type=Path, help=f"output figure (default: {default_output}.svg)")
    return parser


def summary_paths(inputs):
    paths = {}
    for path in inputs:
        summaries = [path]
        if path.is_dir():
            summaries = [path / name for name in SUMMARY_NAMES if (path / name).is_file()]
            if not summaries:
                names = " or ".join(SUMMARY_NAMES)
                raise ValueError(f"{path}: expected {names}")
        for summary in summaries:
            paths.setdefault(summary.resolve(), summary)
    return paths.values()


def read_measurements(args):
    measurements = {}
    settings = set()
    rate_prefix = args.phase.replace("-", "_") + "_gib_s_"
    for path in summary_paths(args.inputs):
        with path.open(newline="") as stream:
            for row in csv.DictReader(stream, delimiter="\t"):
                if row["mode"] != "write" or (args.build_id and row["build_id"] != args.build_id):
                    continue
                servers = int(row.get("servers_per_node", "1"))
                clients = int(row.get("clients_per_node", "63"))
                if args.servers_per_node is not None and servers != args.servers_per_node:
                    continue
                median_rate = row.get(rate_prefix + "median", "NA")
                if median_rate == "NA":
                    continue
                rate = float(median_rate)
                low, high = rate, rate
                if args.phase != "write-to-shutdown":
                    low = float(row[rate_prefix + "min"])
                    high = float(row[rate_prefix + "max"])
                point = Measurement(row["algorithm"], int(row["nodes"]),
                                    float(row["payload_gib"]), rate, low, high)
                if (point.algorithm not in STYLES or point.nodes not in NODES
                        or not isfinite(point.payload) or point.payload <= 0
                        or not (0 < low <= rate <= high and isfinite(high))):
                    raise ValueError(f"{path}: invalid scaling measurement {point}")
                key = (point.algorithm, point.nodes, point.payload)
                settings.add((row["build_id"], row["stripe_setting"], servers, clients))
                if key in measurements:
                    raise ValueError(f"{path}: duplicate algorithm, node count, and payload {key}. "
                                     "Select one build and layout, and use one summary per configuration.")
                measurements[key] = point
    if not measurements:
        raise ValueError(f"No matching {args.phase} measurements in the supplied summaries.")
    if len(settings) != 1:
        raise ValueError("Summaries contain different builds, stripe settings, or rank layouts. "
                         "Use --build-id and --servers-per-node to select a matching series.")
    return list(measurements.values())


def select_series(measurements):
    series = {}
    for algorithm in STYLES:
        points = {point.nodes: point for point in measurements if point.algorithm == algorithm}
        if points:
            series[algorithm] = points
    return series


def draw_series(axis, algorithm, points, values, show_range):
    _, color, marker = STYLES[algorithm]
    center, lower, upper = zip(*(values(points[node]) if node in points else (nan, nan, nan)
                                for node in NODES))
    errors = None
    if show_range:
        errors = ([value - low for value, low in zip(center, lower)],
                  [high - value for value, high in zip(center, upper)])
    axis.errorbar(NODES, center, yerr=errors, color=color, fmt=f"{marker}-",
                  linewidth=1.6, markersize=5, capsize=3)


def format_axis(axis):
    axis.set_xscale("log", base=2)
    axis.set_xticks(NODES, [str(node) for node in NODES])
    axis.set_xlim(NODES[0] / 1.12, NODES[-1] * 1.12)
    axis.set_xlabel("CPU nodes")
    axis.grid(axis="y", alpha=0.25)


def save_figure(figure, measurements, title, output, reference=None):
    for axis in figure.axes:
        if axis.get_visible():
            axis.set_ylim(bottom=0)
    handles = [
        Line2D([], [], color=color, marker=marker, label=label)
        for algorithm, (label, color, marker) in STYLES.items()
        if any(point.algorithm == algorithm for point in measurements)
    ]
    if reference:
        handles.append(Line2D([], [], color="#595959", linestyle="--", label=reference))
    figure.suptitle(title, x=0.98, ha="right", y=0.99)
    figure.legend(handles=handles, loc="upper right", bbox_to_anchor=(0.98, 0.94),
                  ncol=len(handles), frameon=False)
    figure.tight_layout(rect=(0, 0, 1, 0.87))
    figure.savefig(output, bbox_inches="tight")
    plt.close(figure)
