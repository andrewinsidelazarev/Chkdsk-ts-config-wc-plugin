#!/usr/bin/env python3
"""Искусственная проверка расширенной BFS-очереди каталогов ChkDsk.

Тест вызывает настоящие Z80-процедуры enqueue/dequeue из собранного CHKDSK.WMF.
Он не подменяет алгоритм очереди Python-кодом и проверяет четыре свойства:

1. 400 ожидающих каталогов проходят без старого переполнения на 255 элементах.
2. Порядок FIFO сохраняется.
3. 16-битные head/tail правильно заворачиваются через границу 1024.
4. На 1024-м ожидающем каталоге элемент безопасно отвергается и ставится
   q_overflow; первые 1023 элемента остаются неповреждёнными.
"""

from __future__ import annotations

import struct
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sim_chkdsk as S  # noqa: E402


ROOT = HERE.parent
SYM = S.parse_sym(ROOT / "src" / "dbg.sym")
WMF = ROOT / "CHKDSK.WMF"


def put32(sim: S.Sim, name: str, value: int) -> None:
    sim.wr(SYM[name], struct.pack("<I", value & 0xFFFFFFFF))


def get16(sim: S.Sim, name: str) -> int:
    a = SYM[name]
    return sim.mem[a] | (sim.mem[a + 1] << 8)


def reset_queue(sim: S.Sim) -> None:
    sim.w16(SYM["q_head"], 0)
    sim.w16(SYM["q_tail"], 0)
    sim.mem[SYM["q_overflow"]] = 0
    put32(sim, "v_allocunits", 100_000)


def enqueue(sim: S.Sim, cluster: int) -> None:
    put32(sim, "v_tmp", cluster)
    sim.call(SYM["enqueue"], max_steps=20_000)


def dequeue(sim: S.Sim) -> int:
    sim.call(SYM["dequeue"], max_steps=20_000)
    return sim.u32(SYM["v_curdir"])


def check(label: str, condition: bool) -> None:
    if not condition:
        raise AssertionError(label)
    print(f"  [OK] {label}")


def build_many_dirs_image(ndirs: int) -> bytes:
    """Создать FAT32 superfloppy с ndirs дочерними каталогами в цепочке корня."""
    sec, spc, resv, nfats, fatsz, data_clusters = 512, 1, 32, 2, 16, 1500
    total_sectors = resv + nfats * fatsz + data_clusters
    first_data = resv + nfats * fatsz
    image = bytearray(total_sectors * sec)
    image[0:3] = b"\xEB\xFE\x90"
    image[3:11] = b"MSDOS5.0"
    struct.pack_into("<H", image, 11, sec)
    image[13] = spc
    struct.pack_into("<H", image, 14, resv)
    image[16] = nfats
    image[21] = 0xF8
    struct.pack_into("<I", image, 32, total_sectors)
    struct.pack_into("<I", image, 36, fatsz)
    struct.pack_into("<I", image, 44, 2)
    image[82:90] = b"FAT32   "
    image[510:512] = b"\x55\xAA"

    def set_fat(cluster: int, value: int) -> None:
        for fat in range(nfats):
            off = (resv + fat * fatsz) * sec + cluster * 4
            struct.pack_into("<I", image, off, value)

    def cluster_off(cluster: int) -> int:
        return (first_data + (cluster - 2) * spc) * sec

    def put_dirent(off: int, name11: bytes, cluster: int) -> None:
        image[off:off + 11] = name11
        image[off + 11] = 0x10
        struct.pack_into("<H", image, off + 20, (cluster >> 16) & 0xFFFF)
        struct.pack_into("<H", image, off + 26, cluster & 0xFFFF)

    set_fat(0, 0x0FFFFFF8)
    set_fat(1, 0x0FFFFFFF)
    root_clusters = list(range(2, 2 + (ndirs + 15) // 16))
    for current, following in zip(root_clusters, root_clusters[1:]):
        set_fat(current, following)
    set_fat(root_clusters[-1], 0x0FFFFFFF)

    first_child = root_clusters[-1] + 1
    for i in range(ndirs):
        child = first_child + i
        set_fat(child, 0x0FFFFFFF)
        root_entry = cluster_off(root_clusters[i // 16]) + (i % 16) * 32
        put_dirent(root_entry, f"D{i + 1:07d}".encode("ascii") + b"   ", child)
        child_data = cluster_off(child)
        put_dirent(child_data, b".          ", child)
        put_dirent(child_data + 32, b"..         ", 2)
        image[child_data + 64] = 0

    if ndirs % 16:
        end = cluster_off(root_clusters[ndirs // 16]) + (ndirs % 16) * 32
        image[end] = 0
    return bytes(image)


def main() -> int:
    sim = S.Sim(WMF)
    capacity = SYM["MAXDIRS"]
    print(f"MAXDIRS={capacity}, usable={capacity - 1}")
    check("очередь на 1024 слота собрана", capacity == 1024)
    check("буфер очереди не пересекает sector_buf",
          SYM["queue_buf"] + capacity * 4 <= SYM["sector_buf"])

    print("=== A. 400 каталогов: превышение старого лимита 255 ===")
    reset_queue(sim)
    expected = list(range(2, 402))
    for cluster in expected:
        enqueue(sim, cluster)
    check("400 каталогов приняты без q_overflow", sim.mem[SYM["q_overflow"]] == 0)
    check("tail содержит полный 16-битный индекс 400", get16(sim, "q_tail") == 400)
    actual = [dequeue(sim) for _ in expected]
    check("после 255-го элемента данные не повреждены", actual == expected)
    check("очередь опустела", get16(sim, "q_head") == get16(sim, "q_tail"))

    print("=== B. заворот head/tail через 1024 ===")
    reset_queue(sim)
    first = list(range(2, 802))
    for cluster in first:
        enqueue(sim, cluster)
    removed = [dequeue(sim) for _ in range(600)]
    check("первая часть извлечена в порядке FIFO", removed == first[:600])
    second = list(range(802, 1402))
    for cluster in second:
        enqueue(sim, cluster)
    check("tail завернулся и равен 376", get16(sim, "q_tail") == 376)
    remaining = [dequeue(sim) for _ in range(800)]
    check("FIFO сохранился после заворота", remaining == first[600:] + second)
    check("завёрнутая очередь опустела без q_overflow",
          get16(sim, "q_head") == get16(sim, "q_tail")
          and sim.mem[SYM["q_overflow"]] == 0)

    print("=== C. точная граница безопасности 1023/1024 ===")
    reset_queue(sim)
    full = list(range(2, 2 + capacity - 1))
    for cluster in full:
        enqueue(sim, cluster)
    check("1023 ожидающих каталога помещаются", sim.mem[SYM["q_overflow"]] == 0)
    tail_before = get16(sim, "q_tail")
    enqueue(sim, 50_000)
    check("1024-й ожидающий каталог ставит q_overflow",
          sim.mem[SYM["q_overflow"]] == 1)
    check("переполнение не сдвигает tail", get16(sim, "q_tail") == tail_before)
    check("переполнение не повредило ранее записанные 1023 элемента",
          [dequeue(sim) for _ in full] == full)

    print("=== D. полный dir_walk по искусственному FAT32 с 300 каталогами ===")
    with tempfile.TemporaryDirectory() as temp_dir:
        image_path = Path(temp_dir) / "many-dirs.img"
        image_path.write_bytes(build_many_dirs_image(300))
        disk_sim = S.Sim(WMF, image_path)
        disk_sim.reg.PC = SYM["PLUGIN"]
        disk_sim.run_until_pc(SYM["PLUGIN.wait"], max_steps=100_000_000)
        check("полный плагин дошёл до отчёта и насчитал все 300 каталогов",
              disk_sim.u32(SYM["v_dircnt"]) == 300)
        check("dir_walk не поставил q_overflow выше старого лимита 255",
              disk_sim.mem[SYM["q_overflow"]] == 0)
        check("после обхода head и tail совпали",
              get16(disk_sim, "q_head") == get16(disk_sim, "q_tail") == 301)
        disk_sim.sdf.close()

    print("RESULT: ALL OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
