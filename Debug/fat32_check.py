#!/usr/bin/env python3
"""Инвариант-чекер FAT32 для проверки фиксов драйвера CORE32+ (E1/E2/E3).

Работает на ЛЮБОМ образе FAT32 (не запускает Z80): достаточно прогнать
create/delete в WC на реальной карте (или в эмуляторе), снять дамп образа и
натравить чекер. Проверяет 4 инварианта:

  C1 (E1) Зеркало FAT: FAT0 == FAT1 == ... побайтно по всем валидным записям.
          Расхождение = драйвер писал не во все копии (на удалении -> Lost units).
  C2 (E1/dir) Нет потерянных кластеров: в каждой копии FAT все занятые кластеры
          достижимы от корня по цепочкам каталогов/файлов.
  C3 (E2) Нет осиротевших LFN: каждый «живой» прогон записей #0F сразу
          сопровождается живой 8.3-записью с совпадающей контрольной суммой.
  C4 (E3) Нет ссылок за пределы тома: значение каждой записи FAT — это 0,
          валидный кластер (2..max), bad (#0FFFFFF7) или EOC (>=#0FFFFFF8).

Использование:
    python fat32_check.py [образ]
    CHKDSK_IMG=...\\wc.img python fat32_check.py
Код возврата 0 — все инварианты целы, 1 — есть нарушения.
"""
from __future__ import annotations
import os
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import importlib.util as _iu
_sp = _iu.spec_from_file_location("inj", HERE.parent / "inject_chkdsk_to_wc_img.py")
inj = _iu.module_from_spec(_sp); _sp.loader.exec_module(inj)
Fat32Image = inj.Fat32Image
short_checksum = inj.short_checksum

BAD = 0x0FFFFFF7
EOC_MIN = 0x0FFFFFF8


def max_cluster(fi: Fat32Image) -> int:
    """Максимальный валидный номер кластера данных."""
    count = (fi.total_sectors - fi.first_data_sector) // fi.spc
    return count + 1                       # кластеры 2..count+1


def raw_fat(fi: Fat32Image, c: int, fat: int) -> int:
    """Сырое 32-битное значение записи FAT (без маски) из копии `fat`."""
    return struct.unpack_from("<I", fi.data, fi.fat_offset(c, fat))[0]


def all_dir_clusters(fi: Fat32Image):
    """Все кластеры каталогов (корень + подкаталоги), обход в ширину."""
    out, q, seen = [], [fi.root_cluster], set()
    while q:
        dc = q.pop(0)
        if dc in seen or dc < 2:
            continue
        seen.add(dc)
        chain = fi.cluster_chain(dc)
        out.extend(chain)
        for e in fi.parse_dir(dc):
            a = e["attr"]
            if a == 0x0F or (a & 0x08):     # LFN / volume label
                continue
            if a & 0x10:                    # каталог
                if fi.short_to_name(e["short"]) in (".", ".."):
                    continue
                q.append(e["cluster"])
    return out, seen                        # seen = множество кластеров каталогов


def reachable_clusters(fi: Fat32Image) -> set:
    """Все кластеры, достижимые от корня (цепочки каталогов и файлов)."""
    reach, q, seen = set(), [fi.root_cluster], set()
    while q:
        dc = q.pop(0)
        if dc in seen or dc < 2:
            continue
        seen.add(dc)
        reach.update(fi.cluster_chain(dc))
        for e in fi.parse_dir(dc):
            a = e["attr"]
            if a == 0x0F or (a & 0x08):
                continue
            if a & 0x10:
                if fi.short_to_name(e["short"]) in (".", ".."):
                    continue
                q.append(e["cluster"])
            elif e["cluster"] >= 2:
                reach.update(fi.cluster_chain(e["cluster"]))
    return reach


# --- C1: зеркало FAT --------------------------------------------------------
def check_fat_mirror(fi: Fat32Image):
    if fi.fats < 2:
        return True, ["(одна копия FAT — зеркалить нечего)"]
    mx = max_cluster(fi)
    bad = []
    for c in range(0, mx + 1):
        v0 = raw_fat(fi, c, 0)
        for f in range(1, fi.fats):
            vf = raw_fat(fi, c, f)
            if vf != v0:
                bad.append((c, v0, vf, f))
                if len(bad) >= 12:
                    return False, [f"FAT0[{c}]=#{v0:08X} != FAT{f}[{c}]=#{vf:08X}"
                                   for c, v0, vf, f in bad] + ["...(оборвано)"]
    if bad:
        return False, [f"FAT0[{c}]=#{v0:08X} != FAT{f}[{c}]=#{vf:08X}"
                       for c, v0, vf, f in bad]
    return True, []


# --- C2: потерянные кластеры (по каждой копии FAT) --------------------------
def check_lost(fi: Fat32Image):
    mx = max_cluster(fi)
    reach = reachable_clusters(fi)
    probs, ok = [], True
    for f in range(fi.fats):
        lost = []
        for c in range(2, mx + 1):
            v = raw_fat(fi, c, f) & 0x0FFFFFFF
            if v == 0 or v == BAD:          # свободный / bad — не потеря
                continue
            if c not in reach:
                lost.append(c)
        if lost:
            ok = False
            probs.append(f"FAT{f}: потеряно {len(lost)} кластеров, напр. "
                         f"{lost[:10]}{'...' if len(lost) > 10 else ''}")
    return ok, probs


# --- C3: осиротевшие LFN ----------------------------------------------------
def check_orphan_lfn(fi: Fat32Image):
    _, dir_clusters = all_dir_clusters(fi)
    probs, ok = [], True
    # обходим каждый каталог по его цепочке, читаем сырые записи
    _, seen = all_dir_clusters(fi)
    for dc in sorted(seen):
        raw = fi.read_chain(dc)
        run = []                            # текущий прогон живых LFN-записей
        run_off = 0
        for idx in range(0, len(raw), 32):
            ent = raw[idx:idx + 32]
            first = ent[0]
            if first == 0x00:
                if run:
                    ok = False
                    probs.append(f"кат.клас {dc}: LFN-прогон @сектор-смещ {run_off} "
                                 f"({len(run)} зап.) обрывается концом каталога")
                break
            attr = ent[11]
            is_live_lfn = (attr == 0x0F and first != 0xE5)
            if is_live_lfn:
                if not run:
                    run_off = idx
                run.append(ent)
                continue
            if first == 0xE5:
                # удалённая запись прерывает живой LFN-прогон => сироты
                if run:
                    ok = False
                    probs.append(f"кат.клас {dc}: осиротевший LFN @{run_off} "
                                 f"({len(run)} зап.) перед удалённой (#E5) записью")
                    run = []
                continue
            # живая 8.3-запись: к ней должен относиться предшествующий LFN-прогон
            if run:
                cks = short_checksum(ent[:11])
                bad = [lp for lp in run if lp[13] != cks]
                if bad:
                    ok = False
                    probs.append(f"кат.клас {dc}: LFN @{run_off} конт.сумма "
                                 f"#{run[0][13]:02X} != #{cks:02X} у 8.3 "
                                 f"'{fi.short_to_name(ent[:11])}'")
                run = []
        # прогон, упёршийся в конец данных каталога без 0x00
        if run:
            ok = False
            probs.append(f"кат.клас {dc}: LFN-прогон @{run_off} не завершён 8.3-записью")
    return ok, (probs[:15] + (["...(оборвано)"] if len(probs) > 15 else []))


# --- C4: ссылки за пределы тома --------------------------------------------
def check_fat_range(fi: Fat32Image):
    mx = max_cluster(fi)
    probs, ok = [], True
    for f in range(fi.fats):
        bad = []
        for c in range(2, mx + 1):
            v = raw_fat(fi, c, f) & 0x0FFFFFFF
            if v == 0 or v == BAD or v >= EOC_MIN:
                continue
            if v < 2 or v > mx:             # 1 или указывает за пределы тома
                bad.append((c, v))
        if bad:
            ok = False
            probs.append(f"FAT{f}: {len(bad)} записей вне диапазона, напр. " +
                         ", ".join(f"[{c}]->#{v:07X}" for c, v in bad[:8]))
    return ok, probs


def main() -> int:
    img = Path(sys.argv[1]) if len(sys.argv) > 1 else \
        Path(os.environ.get("CHKDSK_IMG", str(HERE / "test.img")))
    if not img.exists():
        print(f"нет образа: {img}")
        return 2
    fi = Fat32Image(img)
    mx = max_cluster(fi)
    print(f"Образ: {img}")
    print(f"  bps={fi.bps} spc={fi.spc} FATs={fi.fats} fat_size={fi.fat_size} "
          f"кластеров данных=2..{mx} root_clus={fi.root_cluster}")
    checks = [
        ("C1 зеркало FAT (E1)", check_fat_mirror),
        ("C2 нет потерянных кластеров (E1/dir)", check_lost),
        ("C3 нет сирот-LFN (E2)", check_orphan_lfn),
        ("C4 нет ссылок за пределы тома (E3)", check_fat_range),
    ]
    all_ok = True
    for name, fn in checks:
        ok, msgs = fn(fi)
        all_ok &= ok
        print(f"[{'PASS' if ok else 'FAIL'}] {name}")
        for m in msgs:
            print(f"        {m}")
    print("ИТОГ:", "ВСЕ ИНВАРИАНТЫ ЦЕЛЫ" if all_ok else "ЕСТЬ НАРУШЕНИЯ")
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
