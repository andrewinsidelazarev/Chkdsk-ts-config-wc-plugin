#!/usr/bin/env python3
"""Add one wide FAT32 directory tree to an existing image in-place.

The generated layout is intentionally broad so ChkDsk must hold all child
directories in its BFS queue at once::

    /Q6740/D0000001 ... /Q6740/D0006740

No image copy or backup is created.  All capacity/name/root-slot checks are
completed before the first write to the image.
"""
from __future__ import annotations

import argparse
import importlib.util
import math
import struct
from pathlib import Path


HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location(
    "chkdsk_image", HERE.parent / "inject_chkdsk_to_wc_img.py"
)
IMAGE_MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(IMAGE_MODULE)

ATTR_DIRECTORY = IMAGE_MODULE.ATTR_DIRECTORY
EOC = IMAGE_MODULE.EOC


def short_name(name: str) -> bytes:
    if "." in name or not (1 <= len(name) <= 8):
        raise RuntimeError(f"directory name is not a plain 8.3 stem: {name!r}")
    result = IMAGE_MODULE.sanitize_short(name)
    if IMAGE_MODULE.Fat32Image.short_to_name(result) != name.upper():
        raise RuntimeError(f"directory name is not a plain 8.3 stem: {name!r}")
    return result


def existing_free_slot(image, directory_cluster: int) -> int | None:
    raw = image.read_chain(directory_cluster)
    for offset in range(0, len(raw), 32):
        if raw[offset] in (0x00, 0xE5):
            return offset // 32
    return None


def fsinfo_free_count(image) -> int:
    max_cluster = (image.total_sectors - image.first_data_sector) // image.spc + 2
    return sum(1 for cluster in range(2, max_cluster) if image.get_fat(cluster) == 0)


def update_fsinfo(image, free_count: int, next_free: int) -> None:
    """Update valid primary/backup FSInfo copies, if the image has them."""
    fsinfo_sector = struct.unpack_from("<H", image.data, 48)[0]
    backup_boot = struct.unpack_from("<H", image.data, 50)[0]
    sectors = [fsinfo_sector]
    if backup_boot not in (0, 0xFFFF):
        sectors.append(backup_boot + fsinfo_sector)

    for sector in sectors:
        offset = sector * image.bps
        if offset + image.bps > len(image.data):
            continue
        lead = struct.unpack_from("<I", image.data, offset)[0]
        signature = struct.unpack_from("<I", image.data, offset + 484)[0]
        trail = struct.unpack_from("<I", image.data, offset + 508)[0]
        if lead == 0x41615252 and signature == 0x61417272 and trail == 0xAA550000:
            struct.pack_into("<I", image.data, offset + 488, free_count)
            struct.pack_into("<I", image.data, offset + 492, next_free)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--img", type=Path, required=True)
    parser.add_argument("--parent", default="Q6740")
    parser.add_argument("--count", type=int, default=6740)
    args = parser.parse_args()

    if args.count < 1 or args.count > 9_999_999:
        raise RuntimeError("count must be in range 1..9999999")
    parent_short = short_name(args.parent)

    image = IMAGE_MODULE.Fat32Image(args.img)
    saved = False
    try:
        if image.find_entry(image.root_cluster, args.parent):
            raise RuntimeError(f"/{args.parent} already exists; refusing to modify it")

        root_slot = existing_free_slot(image, image.root_cluster)
        if root_slot is None:
            raise RuntimeError("root directory has no existing free slot")

        entries_per_cluster = image.cluster_size // 32
        # dot, dot-dot, children, plus one zero entry marking end-of-directory.
        parent_clusters_needed = math.ceil((args.count + 3) / entries_per_cluster)
        clusters_needed = parent_clusters_needed + args.count
        free_before = fsinfo_free_count(image)
        if free_before < clusters_needed:
            raise RuntimeError(
                f"not enough free clusters: need {clusters_needed}, have {free_before}"
            )

        print(
            f"preflight: free={free_before}, need={clusters_needed} "
            f"(parent={parent_clusters_needed}, children={args.count}), "
            f"root_slot={root_slot}",
            flush=True,
        )

        allocated = image.allocate_clusters(clusters_needed)
        parent_chain = allocated[:parent_clusters_needed]
        child_clusters = allocated[parent_clusters_needed:]

        # allocate_clusters made one chain.  Keep only the parent part chained;
        # every child directory is a separate one-cluster chain.
        image.set_fat(parent_chain[-1], EOC)
        for cluster in child_clusters:
            image.set_fat(cluster, EOC)

        dot = image.make_short_entry(b".          ", ATTR_DIRECTORY, parent_chain[0], 0)
        dotdot = image.make_short_entry(
            b"..         ", ATTR_DIRECTORY, image.root_cluster, 0
        )
        parent_entries = [dot, dotdot]
        for index, cluster in enumerate(child_clusters, 1):
            child = f"D{index:07d}".encode("ascii") + b"   "
            parent_entries.append(
                image.make_short_entry(child, ATTR_DIRECTORY, cluster, 0)
            )
        image.write_dir_entries(parent_chain[0], 0, parent_entries)

        for cluster in child_clusters:
            offset = image.cluster_offset(cluster)
            image.data[offset:offset + 32] = image.make_short_entry(
                b".          ", ATTR_DIRECTORY, cluster, 0
            )
            image.data[offset + 32:offset + 64] = image.make_short_entry(
                b"..         ", ATTR_DIRECTORY, parent_chain[0], 0
            )

        root_entry = image.make_short_entry(
            parent_short, ATTR_DIRECTORY, parent_chain[0], 0
        )
        image.write_dir_entries(image.root_cluster, root_slot, [root_entry])

        free_after = free_before - clusters_needed
        max_cluster = (
            (image.total_sectors - image.first_data_sector) // image.spc + 2
        )
        next_free = next(
            (cluster for cluster in range(2, max_cluster) if image.get_fat(cluster) == 0),
            0xFFFFFFFF,
        )
        update_fsinfo(image, free_after, next_free)
        image.save()
        saved = True

        print(
            f"created /{args.parent} with {args.count} immediate subdirectories; "
            f"allocated={clusters_needed}, free_after={free_after}",
            flush=True,
        )
        return 0
    finally:
        if not saved:
            image.data.close()
            image._file.close()


if __name__ == "__main__":
    raise SystemExit(main())
