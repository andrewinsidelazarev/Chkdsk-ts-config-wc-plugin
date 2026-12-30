#!/usr/bin/env python3
"""Проверка поведения ChkDsk: работа с ТЕКУЩИМ устройством активной панели.

МОДЕЛЬ (важно). WC хранит драйверы панелей на PNLPG+panel[+27]
(обычно #F0/#F1). DRACT вызывает DOS_SWP(panel[+29]) только при panel[+28]==0.
Плагин клонирует страницу активной панели read-only в scratch, затем в scratch
вызывает DOS_SWP(panel[+29]), получая нужное семейство/вариант.

Сценарии:
  A. Резервный разбор MBR для ещё не смонтированной панели. Образ с ДВУМЯ
     FAT32-разделами (P1 — первый, P2 — второй, с разным числом файлов).

  B. Текущая панель. Окно #0000 стартует на P1, а структура панели IX указывает
     на driver-page, где WC смонтировал P2, и на не-SD device (SMUC). ChkDsk
     обязан сохранить ADDTOP до DOS_SWP и проверить P2, а не первый раздел MBR.

  C. Несколько устройств подряд. В одном состоянии WC сначала запускаем ChkDsk на
     не-SD устройстве (SMUC), возвращаем панель, потом запускаем на SD. Второй
     запуск обязан заново вызвать DOS_SWP(1) и восстановить SD BLKT из SDBSF.

  D. Независимость от core-vars. На том же образе портим core-переменную геометрии:
     ChkDsk не должен её использовать, должен дойти до отчёта и НЕ записать на диск.

  E. Обе панели и сам плагин — на диске Nemo IDE: SD в этом сеансе нет.

  F. На странице левой панели остался драйвер SD, а панель — уже на Nemo IDE: ChkDsk обязан
     распаковать драйвер заново по номеру устройства.

  G. DEVINI драйвера: один раз для дисков IDE, ни разу для SD на Z-Controller; отказ — окно ошибки.

Запуск: python test_current_device.py
"""
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sim_chkdsk as S

SEC = 512
EOC = 0x0FFFFFFF


def build_fat32_volume(nfiles: int, fbytes: int):
    """Собрать одиночный FAT32-том (superfloppy-раскладка) с nfiles файлами по fbytes
    байт в корне. Возвращает (bytes образа тома, total_clusters)."""
    SPC, RESV, NFAT, FATSZ, DATACLUS = 1, 32, 2, 8, 1000
    TOTSEC = RESV + NFAT * FATSZ + DATACLUS
    DATA0 = RESV + NFAT * FATSZ
    img = bytearray(TOTSEC * SEC)
    img[0:3] = b"\xEB\xFE\x90"
    img[3:11] = b"MSDOS5.0"
    struct.pack_into("<H", img, 11, SEC)
    img[13] = SPC
    struct.pack_into("<H", img, 14, RESV)
    img[16] = NFAT
    struct.pack_into("<I", img, 32, TOTSEC)
    struct.pack_into("<I", img, 36, FATSZ)
    struct.pack_into("<I", img, 44, 2)            # кластер корня
    img[82:90] = b"FAT32   "
    img[510], img[511] = 0x55, 0xAA

    def fat_set(c, v):
        for f in range(NFAT):
            struct.pack_into("<I", img, (RESV + f * FATSZ) * SEC + c * 4, v)

    def clus_off(c):
        return (DATA0 + (c - 2) * SPC) * SEC

    fat_set(0, 0x0FFFFFF8)
    fat_set(1, EOC)
    nxt = [2]

    def alloc(n):
        cl = list(range(nxt[0], nxt[0] + n))
        nxt[0] += n
        for i, c in enumerate(cl):
            fat_set(c, cl[i + 1] if i + 1 < len(cl) else EOC)
        return cl

    root = alloc(1)
    roff = clus_off(root[0])
    nclus = (fbytes + SEC - 1) // SEC or 1
    for k in range(nfiles):
        cl = alloc(nclus)
        for c in cl:
            img[clus_off(c):clus_off(c) + SEC] = bytes([0x40 + k]) * SEC
        name = f"FILE{k:04d}".encode()[:8].ljust(8) + b"BIN"
        off = roff + k * 32
        img[off:off + 11] = name
        img[off + 11] = 0x20
        struct.pack_into("<H", img, off + 20, 0)
        struct.pack_into("<H", img, off + 26, cl[0] & 0xFFFF)
        struct.pack_into("<I", img, off + 28, fbytes)
    return bytes(img), DATACLUS


def build_two_partition_image(dst: Path):
    """MBR + два FAT32-раздела: P1 (3 файла) и P2 (7 файлов). Возвращает базу P2 (LBA)."""
    vol1, _ = build_fat32_volume(nfiles=3, fbytes=1100)
    vol2, _ = build_fat32_volume(nfiles=7, fbytes=2200)
    GAP = 2048                                    # выравнивание разделов
    p1_lba = GAP
    p2_lba = GAP + len(vol1) // SEC + GAP
    total = (p2_lba + len(vol2) // SEC + GAP)
    img = bytearray(total * SEC)
    # MBR с двумя записями FAT32(LBA)=0x0C
    for i, (lba, vol) in enumerate(((p1_lba, vol1), (p2_lba, vol2))):
        e = 446 + i * 16
        img[e + 4] = 0x0C
        struct.pack_into("<I", img, e + 8, lba)
        struct.pack_into("<I", img, e + 12, len(vol) // SEC)
        img[lba * SEC:lba * SEC + len(vol)] = vol
    img[510], img[511] = 0x55, 0xAA
    dst.write_bytes(img)
    return p1_lba, p2_lba


def main():
    sym = S.parse_sym(HERE.parent / "src" / "dbg.sym")
    wmf = HERE.parent / "CHKDSK.WMF"
    img = HERE / "_twopart.img"
    ok = True

    def check(name, good):
        nonlocal ok
        print(f"    [{'OK' if good else 'FAIL'}] {name}")
        if not good:
            ok = False

    p1_lba, p2_lba = build_two_partition_image(img)
    print(f"image: P1 base={p1_lba} (3 files)  P2 base={p2_lba} (7 files)")

    # --- A. Fallback: у несмонтированной панели нет достоверного ADDTOP ---
    print("=== A. MBR fallback for unmounted panel (first FAT32 P1) ===")
    sim = S.Sim(wmf, img=img, mount_lba=p2_lba, panel_initialized=False)
    sim.reg.PC = sym["PLUGIN"]; sim.reg.SP = 0x5F00
    sim.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    files = sim.u32(sym["v_filecnt"])
    part = sim.u32(sym["part_lba"])
    panel_init = sim.mem[S.PANEL_ADDR + S.PANEL_INIT]
    blkt = sim.mem[S.WC_BLKT]
    print(f"  part_lba={part} (expect first FAT32 {p1_lba})   files={files} (P1=3, P2=7)   hdd={sim.hdd_calls}   dos_swp={sim.dos_swp_calls}   blkt={blkt}   panel_init={panel_init}")
    check("SD/ZC путь не вызывает WC_HDD на старте", sim.hdd_calls == 0)
    check("семейство драйвера распаковывается на scratch через DOS_SWP(panel_dev)",
          1 in sim.dos_swp_calls)
    check("перед DMA аппаратный cache нормализован в штатный режим WC #02",
          sim.cache_cfg_writes and set(sim.cache_cfg_writes) == {2})
    check("SD BLKT восстановлен из SDBSF после DOS_SWP", blkt == sim.mem[S.WC_SDBSF])
    check("fallback не выдаёт несмонтированную панель за смонтированную", panel_init == 0)
    check("fallback выбрал первый FAT32-раздел P1 из MBR", part == p1_lba)
    check("fallback прошёл дерево P1 (3 файла)", files == 3)
    sim.sdf.close()

    # контроль: авто-режим (как старая логика) взял бы первый FAT32 = P1 (3 файла)
    sim2 = S.Sim(wmf, img=img)                     # mount_lba=None -> авто (первый FAT32)
    sim2.reg.PC = sym["PLUGIN"]; sim2.reg.SP = 0x5F00
    sim2.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    files1 = sim2.u32(sym["v_filecnt"])
    print(f"  control auto-mount first-FAT32 -> files={files1} (P1=3)")
    check("разделы различимы: первый FAT32 (P1) даёт 3 файла", files1 == 3)
    sim2.sdf.close()

    # --- B. Текущая панель: #0000 стартует на P1, panel driver-page смонтирована на P2 ---
    print("=== B. active panel driver-page remap (IX -> P2, initial #0000 -> P1) ===")
    sim_panel = S.Sim(wmf, img=img, mount_lba=p1_lba, panel_mount_lba=p2_lba, panel_drvpg=1, panel_dev=3)
    sim_panel.reg.PC = sym["PLUGIN"]; sim_panel.reg.SP = 0x5F00
    sim_panel.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    files_panel = sim_panel.u32(sym["v_filecnt"])
    part_panel = sim_panel.u32(sym["part_lba"])
    title_dev = chr(sim_panel.mem[sym["txt_hdr_dev"]])
    title_pg = bytes(sim_panel.mem[sym["txt_hdr_pg"]:sym["txt_hdr_pg"] + 2]).decode("ascii")
    target_pg = (S.WC_PNLPG + 1) & 0xFF
    panel_init = sim_panel.mem[S.PANEL_ADDR + S.PANEL_INIT]
    scratch_pg = sim_panel.mem[sym["wc_driver_pg"]]
    panel_maps = [pg for pg in sim_panel.mng0_calls if pg == target_pg]
    scratch_maps = [pg for pg in sim_panel.mng0_calls if pg == scratch_pg]
    print(f"  active_pg0=#{sim_panel.active_pg0:02X}   scratch=#{scratch_pg:02X}   mng0={len(sim_panel.mng0_calls)}   dract={sim_panel.dract_calls}   dos_swp={sim_panel.dos_swp_calls}   devini={sim_panel.devini_calls}   hdd={sim_panel.hdd_calls}   panel_init={panel_init}   title_dev={title_dev}   title_pg={title_pg}   part_lba={part_panel}   files={files_panel}")
    check("код не зависит от DRACT и выбирает страницу панели напрямую", sim_panel.dract_calls == 0)
    check("sd_init читал драйверную страницу активной панели read-only", len(panel_maps) >= 1)
    check("каждая WC-дисковая операция заново мапила scratch-драйвер", len(scratch_maps) > 1)
    check("инициализация и WC-дисковые операции повторяют cache/DMA bus barrier",
          len(sim_panel.cache_cfg_writes) >= 3 and set(sim_panel.cache_cfg_writes) == {2})
    check("DOS_SWP не вызывает SELDEV повторно (он встроен в DOS_SWP)",
          sim_panel.seldev_calls == [])
    check("после операций окно 0 закрыто", sim_panel.active_pg0 == 0)
    check("sd_init распаковывает правильное семейство через DOS_SWP(3)", 3 in sim_panel.dos_swp_calls)
    check("sd_init не вызывает DEVINI ядра (#4003): диск уже выбран панелью", sim_panel.devini_calls == 0)
    check("заголовок показывает номер устройства активной панели", title_dev == "3")
    check("отладочные байты за заголовком: driver-page активной панели (на экран не выводятся)", title_pg == f"{target_pg:02X}")
    check("ChkDsk не вызывает WC_HDD при ремапе панели", sim_panel.hdd_calls == 0)
    check("ChkDsk не сбрасывает panel[+28] после проверки", panel_init == 1)
    check("ChkDsk использует ADDTOP активной панели и проверяет P2", part_panel == p2_lba and files_panel == 7)
    sim_panel.sdf.close()

    # --- C. Несколько устройств подряд: SMUC -> restore -> SD ---
    print("=== C. sequential devices in one WC session (SMUC -> SD) ===")
    sim_seq = S.Sim(wmf, img=img, mount_lba=p1_lba, panel_mount_lba=p2_lba, panel_drvpg=1, panel_dev=3)
    sim_seq.reg.PC = sym["PLUGIN"]; sim_seq.reg.SP = 0x5F00
    sim_seq.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    first_files = sim_seq.u32(sym["v_filecnt"])
    sim_seq.call(sym["wc_restore_panel"], max_steps=2_000_000)

    sim_seq.mem[S.PANEL_ADDR + S.PANEL_DRVPG] = 0
    sim_seq.mem[S.PANEL_ADDR + S.PANEL_DEV] = S.WC_DEV_SDZC
    sim_seq.mem[S.WC_BLKT] = 0x5A
    sim_seq.reg.IX = S.PANEL_ADDR
    sim_seq.reg.PC = sym["PLUGIN"]; sim_seq.reg.SP = 0x5F00
    sim_seq.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    second_files = sim_seq.u32(sym["v_filecnt"])
    second_blkt = sim_seq.mem[S.WC_BLKT]
    second_dev = chr(sim_seq.mem[sym["txt_hdr_dev"]])
    print(f"  first_files={first_files}   second_files={second_files}   dos_swp={sim_seq.dos_swp_calls}   second_blkt={second_blkt}   second_title_dev={second_dev}   active_pg0=#{sim_seq.active_pg0:02X}")
    check("оба запуска распаковывают семейство через DOS_SWP", 3 in sim_seq.dos_swp_calls and 1 in sim_seq.dos_swp_calls)
    check("SMUC -> SD не наследует cache state предыдущего DMA",
          sim_seq.cache_cfg_writes and set(sim_seq.cache_cfg_writes) == {2})
    check("после DOS_SWP SD-запуска BLKT восстановлен из SDBSF", second_blkt == sim_seq.mem[S.WC_SDBSF])
    check("первый запуск проверил P2 активной SMUC-панели", first_files == 7)
    check("второй запуск после не-SD проверил P1 и не уехал на lba*512", second_files == 3)
    check("заголовок второго запуска показывает SD-устройство", second_dev == "1")
    check("после второго отчёта окно 0 закрыто между WC-дисковыми операциями", sim_seq.active_pg0 == 0)
    sim_seq.sdf.close()

    # --- D. Core-vars не используются: BFTSZ можно испортить, отчёт строится по BPB ---
    print("=== D. corrupted core-vars ignored, no writes ===")
    before = img.read_bytes()
    sim3 = S.Sim(wmf, img=img, writable=True, mount_lba=p2_lba, corrupt_core_fatsz=True)
    sim3.reg.PC = sym["PLUGIN"]; sim3.reg.SP = 0x5F00
    try:
        sim3.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
        reached_report = True
    except TimeoutError:
        reached_report = False
    sim3.sdf.flush(); sim3.sdf.close()
    check("дошёл до отчёта, а не до окна ошибки", reached_report)
    check("WC core-vars не используются, отчёт строится по BPB без WC_HDD", sim3.hdd_calls == 0)
    check("на диск НЕ записано ни байта", img.read_bytes() == before)

    # --- E. Реальный пользовательский сценарий: обе панели и loader уже Nemo. ---
    print("=== E. both panels + plugin source are Nemo IDE (no SD transition) ===")
    sim_nemo = S.Sim(wmf, img=img, mount_lba=p1_lba, panel_mount_lba=p1_lba,
                     panel_drvpg=0, panel_dev=0)
    sim_nemo._install_driver_page(1, p1_lba)
    sim_nemo._set_driver_page_device(1, 0)
    sim_nemo.reg.PC = sym["PLUGIN"]; sim_nemo.reg.SP = 0x5F00
    sim_nemo.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    nemo_sig = chr(sim_nemo.mem[sym["txt_hdr_sig"]])
    nemo_files = sim_nemo.u32(sym["v_filecnt"])
    print(f"  family={nemo_sig} selected_device={sim_nemo.selected_device} dos_swp={sim_nemo.dos_swp_calls} files={nemo_files}")
    check("DOS_SWP(0) распаковал Nemo-семейство на scratch", nemo_sig == "N" and 0 in sim_nemo.dos_swp_calls)
    check("Nemo-only запуск дошёл до отчёта", nemo_files == 3)
    check("отладочные байты за заголовком: метка сборки H4 (на экран не выводится)",
          bytes(sim_nemo.mem[sym["txt_hdr_sig"] + 2:sym["txt_hdr_sig"] + 4]) == b"H4")
    sim_nemo.sdf.close()

    # --- F. РЕГРЕССИЯ: страница левой панели #F0 содержит stale DSDZC ---
    #    (boot смонтировал SD-ZC по умолчанию), а текущая панель реально на Nemo IDE.
    #    Клонирование «как есть» дало бы семейство Z, но panel_dev=0 (Nemo). Плагин
    #    обязан переупаковать семейство через DOS_SWP(0), иначе capture/kind assert
    #    падает и на железе видно окно ошибки.
    print("=== F. stale DSDZC on panel page #F0, panel is Nemo (HW regression) ===")
    sim_stale = S.Sim(wmf, img=img, mount_lba=p1_lba, panel_mount_lba=p1_lba,
                      panel_drvpg=0, panel_dev=0)
    # Имитируем реальный boot: WC при старте активировал SD-панель -> DOS_SWP(1)
    # оставил на странице левой панели #F0 семейство DSDZC. Теперь user переключил панель
    # на Nemo (panel_dev=0), но страницу #F0 никто не перепаковал.
    sim_stale._unpaked_family = S.WC_DEV_SDZC
    sim_stale._write_family_on_active_page(S.WC_PNLPG, S.WC_DEV_SDZC)
    stale_sig_before = bytes(sim_stale.mem[S.WC_SELDEV:S.WC_SELDEV + 6]).hex()
    print(f"  panel #F0 family before plugin: {stale_sig_before} (DSDZC, stale)")
    sim_stale.reg.PC = sym["PLUGIN"]; sim_stale.reg.SP = 0x5F00
    sim_stale.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
    stale_sig = chr(sim_stale.mem[sym["txt_hdr_sig"]])
    stale_files = sim_stale.u32(sym["v_filecnt"])
    print(f"  family_after={stale_sig} dos_swp={sim_stale.dos_swp_calls} files={stale_files}")
    check("stale DSDZC на #F0 при panel=Nemo: dos_swp содержит 0 (Nemo)", 0 in sim_stale.dos_swp_calls)
    check("stale-DSDZC сценарий распаковал Nemo (N), не остался на Z", stale_sig == "N")
    check("stale-DSDZC сценарий дошёл до отчёта (3 файла)", stale_files == 3)
    sim_stale.sdf.close()

    # --- G. DEVINI драйвера (#3803): дискам IDE обязателен (LBA или CHS решает он), SD на Z-Controller не нужен.
    #    У SD в NeoGS свой вызов (wc_dev.asm), здесь его не проверяют ---
    print("=== G. driver DEVINI on scratch: IDE, not Z-Controller SD, failure -> error window ===")
    shifted = {0: "C3 CF 39 C3 EA 39", 3: "C3 CF 39 C3 F1 39"}   # WC Improved 2026-11-18..12-13
    for dev, name, sig in ((0, "N", None), (3, "S", None), (1, "Z", None),
                           (0, "N", shifted[0]), (3, "S", shifted[3])):
        sim_ini = S.Sim(wmf, img=img, mount_lba=p1_lba, panel_mount_lba=p1_lba, panel_dev=dev)
        if sig:
            sim_ini._driver_signature = lambda device, s=sig: bytes.fromhex(s)
        sim_ini.reg.PC = sym["PLUGIN"]; sim_ini.reg.SP = 0x5F00
        sim_ini.run_until_pc(sym["PLUGIN.wait"], max_steps=30_000_000)
        kind, files_ini = chr(sim_ini.mem[sym["txt_hdr_sig"]]), sim_ini.u32(sym["v_filecnt"])
        check(f"устройство {dev}, входы {sig or 'штатные'}: семейство {name}, 3 файла",
              kind == name and files_ini == 3)
        check(f"устройство {dev}: DEVINI драйвера {'один раз' if dev != 1 else 'не вызван'}",
              sim_ini.drvini_calls == ([dev] if dev != 1 else []))
        sim_ini.sdf.close()
    sim_bad = S.Sim(wmf, img=img, mount_lba=p1_lba, panel_mount_lba=p1_lba, panel_dev=0)
    sim_bad.drvini_fail = True
    sim_bad.reg.PC = sym["PLUGIN"]; sim_bad.reg.SP = 0x5F00
    sim_bad.run_until_pc(sym["PLUGIN.err_read"], max_steps=1_000_000)
    check("отказ DEVINI: окно ошибки", True)
    check("отказ DEVINI: повторной инициализации нет", sim_bad.drvini_calls == [0])
    sim_bad.sdf.close()

    try:
        img.unlink()
    except OSError:
        pass

    print("\nRESULT:", "ALL OK" if ok else "FAILURES")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
