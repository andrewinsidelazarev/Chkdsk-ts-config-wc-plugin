#!/usr/bin/env python3
"""Самопроверка fat32_check: убеждаемся, что каждый инвариант ЛОВИТ своё нарушение
и что чистый образ проходит все 4. Базу делаем из test.img, освободив заведомо
потерянные кластеры 11..15.
"""
from __future__ import annotations
import shutil, struct, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fat32_check as fc
Fat32Image = fc.Fat32Image
short_checksum = fc.inj.short_checksum

TMP = HERE / "_selftest"
TMP.mkdir(exist_ok=True)


def poke_fat(fi, c, value, fat):
    struct.pack_into("<I", fi.data, fi.fat_offset(c, fat), value & 0xFFFFFFFF)


def make_clean() -> Path:
    p = TMP / "clean.img"
    shutil.copy(HERE / "test.img", p)
    fi = Fat32Image(p)
    for c in range(11, 16):                 # освободить «потерянные» во ВСЕХ копиях
        for f in range(fi.fats):
            poke_fat(fi, c, 0, f)
    p.write_bytes(fi.data)
    return p


def variant(name, mutate) -> Path:
    p = TMP / name
    shutil.copy(make_clean(), p)
    fi = Fat32Image(p)
    mutate(fi)
    p.write_bytes(fi.data)
    return p


def run(p):
    fi = Fat32Image(p)
    return {
        "C1": fc.check_fat_mirror(fi)[0],
        "C2": fc.check_lost(fi)[0],
        "C3": fc.check_orphan_lfn(fi)[0],
        "C4": fc.check_fat_range(fi)[0],
    }


def inj_mirror(fi):                          # C1: рассинхрон FAT1
    poke_fat(fi, 3, 0x0FFFFFFF, 1)           # FAT1[3] != FAT0[3]


def inj_lost(fi):                            # C2: занятый недостижимый кластер
    for f in range(fi.fats):
        poke_fat(fi, 30, 0x0FFFFFFF, f)


def inj_range(fi):                           # C4: ссылка за пределы тома
    mx = fc.max_cluster(fi)
    for f in range(fi.fats):
        poke_fat(fi, 40, mx + 50, f)         # указывает за том (и станет потерянным -> C2 тоже)


def inj_orphan_lfn(fi):                       # C3: висячая #0F-запись перед #E5
    raw = fi.read_chain(fi.root_cluster)
    slot = next(i for i in range(0, len(raw), 32) if raw[i] == 0x00) // 32
    off = fi.cluster_offset(fi.root_cluster) + slot * 32
    lfn = bytearray(32)
    lfn[0] = 0x41                            # seq=1|last, «живая» (не #E5)
    lfn[11] = 0x0F                           # attr LFN
    lfn[13] = 0xAB                           # произвольная конт.сумма
    struct.pack_into("<H", lfn, 1, ord("X"))
    fi.data[off:off + 32] = lfn
    fi.data[off + 32:off + 64] = b"\xE5" + b"\x00" * 31   # удалённая запись следом
    fi.data[off + 64:off + 96] = b"\x00" * 32             # терминатор


cases = [
    ("чистый образ", make_clean(), {"C1": True,  "C2": True,  "C3": True,  "C4": True}),
    ("C1 рассинхрон FAT", variant("m_mirror.img", inj_mirror),
        {"C1": False, "C2": True, "C3": True, "C4": True}),
    ("C2 потерянный кластер", variant("m_lost.img", inj_lost),
        {"C1": True, "C2": False, "C3": True, "C4": True}),
    ("C3 сирота-LFN", variant("m_orphan.img", inj_orphan_lfn),
        {"C1": True, "C2": True, "C3": False, "C4": True}),
    ("C4 ссылка вне тома", variant("m_range.img", inj_range),
        {"C1": True, "C2": False, "C3": True, "C4": False}),   # C2 тоже сработает
]

ok_all = True
print("%-26s %-8s %-8s %-8s %-8s %s" % ("случай", "C1", "C2", "C3", "C4", "вердикт"))
for name, p, exp in cases:
    got = run(p)
    good = got == exp
    ok_all &= good
    cells = " ".join("%-8s" % ("ok" if got[k] else "FAIL") for k in ("C1", "C2", "C3", "C4"))
    print("%-26s %s %s" % (name, cells, "✓ ожид." if good else "✗ НЕ совпало с ожиданием %s" % exp))
print("\nСАМОПРОВЕРКА:", "ПРОЙДЕНА — чекер ловит все 4 типа нарушений" if ok_all else "ПРОВАЛЕНА")
raise SystemExit(0 if ok_all else 1)
