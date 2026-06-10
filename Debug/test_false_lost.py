#!/usr/bin/env python3
"""Проверка ЛОЖНЫХ срабатываний детекта lost-кластеров (false positives):
помечает ли плагин НОРМАЛЬНЫЕ (достижимые / служебные) кластеры как lost,
и — главное — освобождает ли их ремонт.

Сценарии (каждый на свежей записываемой копии test.img без настоящих lost):
  A. Чистый том                  -> отчёт lost=0; repair_lost ничего не трогает.
  B. Bad-кластер (0x0FFFFFF7)    -> отчёт lost=0 (bad учтён отдельно, v_badclus);
                                    ремонт его не освобождает.
  C. Цепочка файла ДЛИННЕЕ размера (хвост за ceil(size/cs))
                                 -> скан даёт оценку lost=1 (размерный метод),
                                    deep check уточняет до 0 (bitmap-метод) и
                                    находит bad-size=1; ремонт хвост сохраняет.
  D. Контроль: настоящий lost    -> отчёт lost=1, deep check подтверждает 1,
                                    ремонт освобождает ровно его.

Запуск: python test_false_lost.py
"""
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sim_chkdsk as S                                   # Sim, parse_sym

SEC = 512
EOC = 0x0FFFFFFF
BAD = 0x0FFFFFF7


def fat_geometry(data: bytes):
    resv = struct.unpack_from("<H", data, 14)[0]
    nfat = data[16]
    fatsz = struct.unpack_from("<I", data, 36)[0]
    return resv, nfat, fatsz


def fat_set(img: bytearray, clus: int, val: int):
    resv, nfat, fatsz = fat_geometry(img)
    for f in range(nfat):
        struct.pack_into("<I", img, (resv + f * fatsz) * SEC + clus * 4, val)


def fat_get(path: Path, clus: int) -> int:
    data = path.read_bytes()
    resv, _, _ = fat_geometry(data)
    return struct.unpack_from("<I", data, resv * SEC + clus * 4)[0] & 0x0FFFFFFF


def read_fat0(path: Path) -> bytes:
    data = path.read_bytes()
    resv, _, fatsz = fat_geometry(data)
    return data[resv * SEC:(resv + fatsz) * SEC]


def make_clean(dst: Path):
    """Копия test.img с обнулёнными посеянными lost-кластерами (11..15)."""
    img = bytearray((HERE / "test.img").read_bytes())
    for c in range(11, 16):
        fat_set(img, c, 0)
    dst.write_bytes(img)


def patch(path: Path, entries):
    img = bytearray(path.read_bytes())
    for clus, val in entries:
        fat_set(img, clus, val)
    path.write_bytes(img)


def boot(sym, wmf, img: Path):
    """PLUGIN до .wait (скан + отчёт). Возвращает живой Sim."""
    sim = S.Sim(wmf, img=img, writable=True)
    sim.reg.PC = sym["PLUGIN"]
    sim.reg.SP = 0xBF00
    sim.run_until_pc(sym["PLUGIN.wait"], max_steps=20_000_000)
    return sim


def main():
    sym = S.parse_sym(HERE.parent / "src" / "dbg.sym")
    wmf = HERE.parent / "src" / "CHKDSK.WMF"
    copy = HERE / "test_falselost.img"
    ok = True

    def check(name, good):
        nonlocal ok
        print(f"    [{'OK' if good else 'FAIL'}] {name}")
        if not good:
            ok = False

    # --- A. Чистый том: ни одного lost ---
    print("=== A. clean volume ===")
    make_clean(copy)
    fat_before = read_fat0(copy)
    sim = boot(sym, wmf, copy)
    lost = sim.u32(sym["v_lost"])
    sim.call(sym["repair_lost"], max_steps=60_000_000)
    rec = sim.u32(sym["v_recovered"])
    sim.sdf.flush(); sim.sdf.close()
    print(f"  report lost={lost}  recovered={rec}")
    check("report lost == 0 (нет ложных lost на чистом томе)", lost == 0)
    check("repair ничего не освободил", rec == 0)
    check("FAT не изменилась", read_fat0(copy) == fat_before)

    # --- B. Bad-кластер 0x0FFFFFF7 (не lost: служебная пометка) ---
    print("=== B. bad-cluster marker (0x0FFFFFF7) ===")
    make_clean(copy)
    patch(copy, [(100, BAD)])
    sim = boot(sym, wmf, copy)
    lost = sim.u32(sym["v_lost"])
    badc = sim.u32(sym["v_badclus"])
    sim.call(sym["repair_lost"], max_steps=60_000_000)
    rec = sim.u32(sym["v_recovered"])
    sim.sdf.flush(); sim.sdf.close()
    print(f"  report lost={lost}  v_badclus={badc}  recovered={rec}")
    check("report lost == 0 (bad-кластер не считается lost)", lost == 0)
    check("bad-кластер учтён отдельно (v_badclus==1)", badc == 1)
    check("repair НЕ освободил bad-кластер", fat_get(copy, 100) == BAD)
    check("repair ничего не освободил", rec == 0)

    # --- C. Цепочка длиннее размера: хвост достижим, не lost ---
    print("=== C. chain longer than dir size (reachable tail) ===")
    make_clean(copy)
    # HELLO.TXT: цепочка 3->4->5 (size 1100, ceil=3). Дорастить: 5->16, 16=EOC.
    patch(copy, [(5, 16), (16, EOC)])
    sim = boot(sym, wmf, copy)
    lost_scan = sim.u32(sym["v_lost"])
    sim.call(sym["detect_walk"], max_steps=60_000_000)      # deep check (SPACE)
    lost_deep = sim.u32(sym["v_lost"])
    sizemis = sim.u32(sym["v_sizemis"])
    sim.call(sym["repair_lost"], max_steps=60_000_000)
    rec = sim.u32(sym["v_recovered"])
    sim.sdf.flush(); sim.sdf.close()
    print(f"  scan lost={lost_scan} (размерная оценка)  deep lost={lost_deep}"
          f"  bad-size={sizemis}  recovered={rec}")
    check("скан: оценка lost == 1 (известный предел размерного метода)", lost_scan == 1)
    check("deep check уточнил lost до 0 (bitmap-метод)", lost_deep == 0)
    check("deep check нашёл bad-size == 1", sizemis == 1)
    check("repair НЕ освободил достижимый хвост (FAT[16]==EOC)", fat_get(copy, 16) == EOC)
    check("repair НЕ оборвал цепочку (FAT[5]==16)", fat_get(copy, 5) == 16)
    check("repair ничего не освободил", rec == 0)

    # --- D. Контроль: настоящий lost виден обоим методам и освобождается ---
    print("=== D. control: genuine lost cluster ===")
    make_clean(copy)
    patch(copy, [(200, EOC)])
    sim = boot(sym, wmf, copy)
    lost_scan = sim.u32(sym["v_lost"])
    sim.call(sym["detect_walk"], max_steps=60_000_000)
    lost_deep = sim.u32(sym["v_lost"])
    sim.call(sym["repair_lost"], max_steps=60_000_000)
    rec = sim.u32(sym["v_recovered"])
    sim.sdf.flush(); sim.sdf.close()
    print(f"  scan lost={lost_scan}  deep lost={lost_deep}  recovered={rec}")
    check("скан: lost == 1", lost_scan == 1)
    check("deep check не потерял настоящий lost (== 1)", lost_deep == 1)
    check("repair освободил ровно его", rec == 1 and fat_get(copy, 200) == 0)

    try:
        copy.unlink()
    except OSError:
        pass

    print("\nRESULT:", "ALL OK" if ok else "FAILURES")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
