#!/usr/bin/env python3
"""Регрессии BPB_ExtFlags и тома с одной FAT.

Проверяет два опасных случая:
  1. ExtFlags=0x81: активна FAT1, FAT0 легально отличается. Скан и ремонт должны
     работать только с FAT1 и не переписывать FAT0.
  2. NumFATs=1: запись по адресу active+FATSz уже попадает в data area. Ремонт
     обязан изменить единственную FAT и оставить данные побайтно нетронутыми.
"""
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sim_chkdsk as S

SEC = 512
EOC = 0x0FFFFFFF


def geometry(data: bytes):
    return (
        struct.unpack_from("<H", data, 14)[0],
        data[16],
        struct.unpack_from("<I", data, 36)[0],
    )


def fat_off(resv: int, fatsz: int, fat_index: int, cluster: int) -> int:
    return (resv + fat_index * fatsz) * SEC + cluster * 4


def set_fat(img: bytearray, resv: int, fatsz: int, fat_index: int, cluster: int, value: int):
    struct.pack_into("<I", img, fat_off(resv, fatsz, fat_index, cluster), value)


def get_fat(data: bytes, resv: int, fatsz: int, fat_index: int, cluster: int) -> int:
    return struct.unpack_from("<I", data, fat_off(resv, fatsz, fat_index, cluster))[0] & 0x0FFFFFFF


def clean_seeded_lost(img: bytearray):
    resv, nfats, fatsz = geometry(img)
    for cluster in range(11, 16):
        for fat_index in range(nfats):
            set_fat(img, resv, fatsz, fat_index, cluster, 0)


def boot(sym, wmf: Path, image: Path):
    sim = S.Sim(wmf, img=image, writable=True)
    sim.reg.PC = sym["PLUGIN"]
    sim.reg.SP = 0xBF00
    sim.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    return sim


def main():
    sym = S.parse_sym(HERE.parent / "src" / "dbg.sym")
    wmf = HERE.parent / "CHKDSK.WMF"
    base = bytearray((HERE / "test.img").read_bytes())
    ok = True

    def check(name, good):
        nonlocal ok
        print(f"    [{'OK' if good else 'FAIL'}] {name}")
        if not good:
            ok = False

    # --- A. Mirroring disabled, active FAT = 1 ---
    print("=== A. ExtFlags=0x81, active FAT1 ===")
    img = bytearray(base)
    clean_seeded_lost(img)
    resv, nfats, fatsz = geometry(img)
    assert nfats == 2
    struct.pack_into("<H", img, 40, 0x0081)
    set_fat(img, resv, fatsz, 0, 200, 0)
    set_fat(img, resv, fatsz, 1, 200, EOC)
    path = HERE / "_active_fat.img"
    path.write_bytes(img)
    fat0_before = bytes(img[resv * SEC:(resv + fatsz) * SEC])

    sim = boot(sym, wmf, path)
    lost = sim.u32(sym["v_lost"])
    active = sim.mem[sym["v_activefat"]]
    fatstart = sim.u32(sym["v_fatstart"])
    sim.call(sym["repair_lost"], max_steps=60_000_000)
    recovered = sim.u32(sym["v_recovered"])
    sim.sdf.flush()
    sim.sdf.close()
    after = path.read_bytes()
    fat0_after = after[resv * SEC:(resv + fatsz) * SEC]
    print(f"  active={active} fatstart={fatstart} lost={lost} recovered={recovered}")
    check("выбрана FAT1 из младшего ниббла ExtFlags", active == 1 and fatstart == resv + fatsz)
    check("lost найден по активной FAT1", lost == 1)
    check("lost освобождён только в FAT1", recovered == 1 and get_fat(after, resv, fatsz, 1, 200) == 0)
    check("неактивная FAT0 побайтно не изменена", fat0_after == fat0_before)

    # --- B. NumFATs=1: data area начинается сразу после FAT0 ---
    print("=== B. single FAT does not overwrite data area ===")
    src = bytearray(base)
    clean_seeded_lost(src)
    resv, _, fatsz = geometry(src)
    old_data0 = resv + 2 * fatsz
    data = bytes(src[old_data0 * SEC:])
    total = resv + fatsz + len(data) // SEC
    one = bytearray(total * SEC)
    one[:(resv + fatsz) * SEC] = src[:(resv + fatsz) * SEC]
    one[(resv + fatsz) * SEC:] = data
    one[16] = 1
    struct.pack_into("<I", one, 32, total)
    struct.pack_into("<H", one, 40, 0)
    set_fat(one, resv, fatsz, 0, 200, EOC)
    one_path = HERE / "_single_fat.img"
    one_path.write_bytes(one)
    data0 = resv + fatsz
    data_before = bytes(one[data0 * SEC:])

    sim = boot(sym, wmf, one_path)
    lost = sim.u32(sym["v_lost"])
    sim.call(sym["repair_lost"], max_steps=60_000_000)
    recovered = sim.u32(sym["v_recovered"])
    sim.sdf.flush()
    sim.sdf.close()
    after = one_path.read_bytes()
    print(f"  lost={lost} recovered={recovered} data_bytes={len(data_before)}")
    check("lost найден на томе с одной FAT", lost == 1)
    check("кластер освобождён в единственной FAT", recovered == 1 and get_fat(after, resv, fatsz, 0, 200) == 0)
    check("data area после FAT не изменилась ни на байт", after[data0 * SEC:] == data_before)

    for candidate in (path, one_path):
        try:
            candidate.unlink()
        except OSError:
            pass

    print("\nRESULT:", "ALL OK" if ok else "FAILURES")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
