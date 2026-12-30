#!/usr/bin/env python3
"""Детерминированный Z80-харнесс для процедур плагина ChkDsk.

Использует приложенное чистое Python-ядро Z80 от cburbridge (скопировано локально в
_z80_lib_cburbridge). Грузит собранный код CHKDSK.WMF по #8000 и умеет
вызывать/прогонять процедуры с лимитом инструкций, так что зависания (например,
бесконечный цикл из-за затирания B в add32) всплывают как TimeoutError, а не как
круг через Unreal.

Только логические тесты (fmt_dec32, расчёт геометрии). SD-ввод/вывод замокан
минимально; BPB впрыскивается напрямую для теста геометрии.
"""
from __future__ import annotations
import contextlib
import io
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "_z80_lib_cburbridge" / "src"))
from z80 import instructions, registers, util  # noqa: E402

RETURN_MARKER = 0xFFFE


def parse_sym(path: Path) -> dict:
    sym = {}
    for line in path.read_text(encoding="latin-1").splitlines():
        if ": EQU " in line:
            name, val = line.split(": EQU ")
            sym[name.strip()] = int(val.strip(), 16) & 0xFFFF
    return sym


import os
# По умолчанию быстро: маленький синтетический test.img (~2с харнесс vs ~8мин на wc.img).
# Для финальной проверки на реальном диске: CHKDSK_IMG=...\wc.img.
IMG = Path(os.environ.get("CHKDSK_IMG", str(Path(__file__).resolve().parent / "test.img")))


def expected_free(img: Path):
    """Живой эталон свободных кластеров из FAT (меняется при каждом перевнедрении
    плагина, т.к. это переаллоцирует его кластеры)."""
    with open(img, "rb") as f:
        d = f.read(512)
        spc, resv, nfat = d[13], struct.unpack_from("<H", d, 14)[0], d[16]
        fatsz, tot = struct.unpack_from("<I", d, 36)[0], struct.unpack_from("<I", d, 32)[0]
        total = (tot - (resv + nfat * fatsz)) // spc
        f.seek(resv * 512)
        fat = f.read(fatsz * 512)
    free = sum(1 for c in range(2, total + 2)
               if (struct.unpack_from("<I", fat, c * 4)[0] & 0x0FFFFFFF) == 0)
    return free, free * spc // 2          # доступно КБ = free*spc*512/1024 = free*spc/2


def expected_lost(img: Path):
    """Потерянные единицы размещения (allocated - used-по-размеру), как считает дешёвый
    метод плагина (точно, когда файлы корректны)."""
    import importlib.util as iu
    sp = iu.spec_from_file_location("inj", HERE.parent / "inject_chkdsk_to_wc_img.py")
    inj = iu.module_from_spec(sp); sp.loader.exec_module(inj)
    fi = inj.Fat32Image(img)
    cs = fi.spc * 512
    with open(img, "rb") as f:
        d = f.read(512)
        resv = struct.unpack_from("<H", d, 14)[0]; nfat = d[16]
        fatsz = struct.unpack_from("<I", d, 36)[0]; tot = struct.unpack_from("<I", d, 32)[0]
    total = (tot - (resv + nfat * fatsz)) // fi.spc
    free = sum(1 for c in range(2, total + 2) if fi.get_fat(c) == 0)
    allocated = total - free
    exp = dirclus = 0
    q, seen = [fi.root_cluster], set()
    while q:
        dc = q.pop(0)
        if dc in seen:
            continue
        seen.add(dc); dirclus += len(fi.cluster_chain(dc))
        for e in fi.parse_dir(dc):
            a = e["attr"]
            if a == 0x0F or (a & 0x08):
                continue
            if a & 0x10:
                if fi.short_to_name(e["short"]) in (".", ".."):
                    continue
                q.append(e["cluster"])
            else:
                exp += (e["size"] + cs - 1) // cs
    used = exp + dirclus
    return max(0, allocated - used)


def reachable_set(img: Path):
    """Множество всех кластеров, достижимых от корня по цепочкам каталогов и файлов."""
    import importlib.util as iu
    sp = iu.spec_from_file_location("inj", HERE.parent / "inject_chkdsk_to_wc_img.py")
    inj = iu.module_from_spec(sp); sp.loader.exec_module(inj)
    fi = inj.Fat32Image(img)
    reach = set()
    q, seen = [fi.root_cluster], set()
    while q:
        dc = q.pop(0)
        if dc in seen:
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


def expected_walk(img: Path):
    """Живой эталон обхода дерева: (файлы, файлыКБ, каталоги, каталогиКБ).
    Размеры в КБ, как их теперь выводит плагин (filebytes>>10; dirclus*spc/2)."""
    import importlib.util as iu
    sp = iu.spec_from_file_location("inj", HERE.parent / "inject_chkdsk_to_wc_img.py")
    inj = iu.module_from_spec(sp); sp.loader.exec_module(inj)
    fi = inj.Fat32Image(img)
    files = filebytes = dirs = dirclus = 0
    q, seen = [fi.root_cluster], set()
    while q:
        dc = q.pop(0)
        if dc in seen:
            continue
        seen.add(dc)
        dirclus += len(fi.cluster_chain(dc))
        for e in fi.parse_dir(dc):
            a = e["attr"]
            if a == 0x0F or (a & 0x08):
                continue
            if a & 0x10:
                if fi.short_to_name(e["short"]) in (".", ".."):
                    continue
                dirs += 1; q.append(e["cluster"])
            else:
                files += 1; filebytes += e["size"]
    return files, filebytes // 1024, dirs, dirclus * fi.spc // 2   # КБ: filebytes>>10; dirclus*spc/2


# --- среда Wild Commander, которую теперь требует плагин (драйвер #3800 + core-vars) ---
# Адреса jump-table драйвера и переменных геометрии — копия wc_core.inc (сверено с dbg.sym).
WC_XPOZI  = 0x3809        # штатное позиционирование драйвера: [DE,HL] sector
WC_PROZ   = 0x380C        # задать BLKNUM = HL:DE (LBA)
WC_SELDEV = 0x3800        # повторный выбор master/slave или SD slot
WC_CORE_DEVINI = 0x4003   # core DEVINI: init текущего DRVR (плагин его не зовёт)
WC_HDD    = 0x4009        # core HDD: найти FAT32 и заполнить core-vars
WC_DRVINI = 0x3803        # низкоуровневая инициализация драйвера
WC_RDDSE  = 0x380F        # прочитать A секторов из BLKNUM в (HL)
WC_SDDSE  = 0x3812        # записать A секторов из (HL) в BLKNUM
WC_VALS   = 0x3848        # начало core-vars в целевой раскладке WC
WC_BFATS  = 0x388F        # число копий FAT (1)
WC_BFTSZ  = 0x3890        # размер одной FAT в секторах (4)
WC_BSECPC = 0x3894        # секторов на кластер (2)
WC_BROOTC = 0x3896        # кластер корня (4)
WC_ADDTOP = 0x389E        # база раздела: абс. LBA (4)
WC_SFAT   = 0x38A2        # reserved-секторов = старт FAT0 отн. ADDTOP (2)
WC_SDFAT  = 0x38A4        # старт данных относительно ADDTOP (4)
WC_BLKT   = 0x38D4        # DSDZC local SDHC/SDSC addressing flag after BLKNUM
WC_SDBSF  = 0x6015        # WC global SDBSF/SDBSF2: !=0 block addressing
WC_DEV_SDZC = 1           # WC device id: SD Z-Controller
WC_DEV_SD2ZC = 6          # WC device id: second SD Z-Controller
WC_MNG0   = 0x66FA        # MNG0D в локальной сборке WC: подключить абсолютную страницу A в #0000
WC_DRACT  = 0x66DD        # DRACT: активировать панель IX обычным путём WC
WC_DOS_SWP = 0x401B       # WildDOSFileCore DOS_SWP: выбрать физический драйвер по A
WC_API     = 0x6006        # plugin API dispatcher
WC_PW0    = 0x10AF        # TS-Conf: порт страницы окна #0000
WC_PW3    = 0x13AF        # TS-Conf: порт страницы окна #C000
WC_PG3    = 0x6003        # WC shadow: текущая физическая страница окна #C000
WC_DMA_STATUS = 0x27AF    # bit7=DMA active; модель исполняет WC I/O синхронно
WC_CACHE_CFG = 0x2BAF     # CacheConfig; ChkDsk обязан оставить W0/W2/W3 uncached
WC_PNLPG  = 0xF0          # база драйверных страниц панелей
PANEL_DRVPG = 27          # panel[+27] = смещение драйверной страницы панели
PANEL_INIT  = 28          # panel[+28] = панель уже активирована/смонтирована
PANEL_DEV   = 29          # panel[+29] = номер устройства
PANEL_ADDR  = 0x7000      # синтетическая структура панели в симуляторе


class Sim:
    def __init__(self, wmf: Path, img: Path = None, writable: bool = False, mount_lba: int = None,
                 panel_mount_lba: int = None, panel_drvpg: int = 0,
                 panel_dev: int = 1, panel_initialized: bool = True,
                 corrupt_core_fatsz: bool = False, device_images: dict = None,
                 initial_hardware_device: int = None):
        self.mount_lba = mount_lba               # форсировать базу потока #F0 (None=авто)
        self.corrupt_core_fatsz = corrupt_core_fatsz
        self.mem = bytearray(0x10000)
        self.reg = registers.Registers()
        with contextlib.redirect_stdout(io.StringIO()):
            self.ins = instructions.InstructionSet(self.reg)
        code = wmf.read_bytes()[512:]            # пропустить 512-байтный заголовок
        self.mem[0x8000:0x8000 + len(code)] = code
        self.mem[0x6006] = 0xC9                  # _WCAPI -> RET (API WC замокан как no-op)
        self.mem[WC_MNG0] = 0xC9                 # RET-фоллбэк; эффект MNG0 перехватывается
        self.reg.SP = 0x5F00
        self.reg.IX = PANEL_ADDR                 # WC вызывает плагин с IX = структура текущей панели
        self.mem[PANEL_ADDR + PANEL_DRVPG] = panel_drvpg & 0xFF
        self.mem[PANEL_ADDR + PANEL_INIT] = 1 if panel_initialized else 0
        self.mem[PANEL_ADDR + PANEL_DEV] = panel_dev & 0xFF
        self.mem[WC_SDBSF] = 1
        self.mem[WC_SDBSF + 1] = 1
        # мок SD (Z-Controller) поверх wc.img (остаётся для совместимости; новый код
        # секторных операций идёт через драйвер #3800 — см. _wc_intercept)
        self.sdf = open(img, "r+b" if writable else "rb") if img else None
        # У разных WC device id должны быть разные физические носители. Старые тесты
        # по-прежнему используют img как общий fallback, а hardware-регрессии могут
        # передать {device_id: Path} и тем самым отличить SD от Nemo/SMUC по данным.
        self.device_files = {}
        self._extra_device_files = []
        for dev, path in (device_images or {}).items():
            fp = open(path, "r+b" if writable else "rb")
            self.device_files[int(dev) & 0xFF] = fp
            self._extra_device_files.append(fp)
        self.cs = False
        self.cmd = []
        self.rq = []
        self.wmode = None          # None | 'token' | 'data'
        self.wbuf = []
        self.wsector = 0
        self.blknum = 0            # BLKNUM драйвера WC (задаётся PROZ)
        self.driver_pages = {}     # page -> addtop; эмуляция драйверных страниц PNLPG+n
        self.active_pg0 = None
        self.active_mount_lba = None
        # mapped W0 page и аппаратно выбранное устройство — НЕ одно и то же.
        # MNG0/OUT #10AF только переключает память; железо меняет SELDEV/DOS_SWP.
        self.hardware_device = (WC_DEV_SDZC if initial_hardware_device is None
                                else initial_hardware_device & 0xFF)
        self.selected_device = self.hardware_device  # старое имя оставлено для тестов/диагностики
        self.current_page_device = 1
        self.scratch_device = 1
        self.scratch_signature = self._driver_signature(1)
        self.plugin_page0 = 0x61
        self.mem[0x6002] = self.plugin_page0      # PG8/W2: исполняемая page0 плагина
        self.w3_pages = {}                        # физические 16-КБ страницы окна #C000
        self.mng0_calls = []
        self.cache_cfg_writes = []
        self.dma_neutral_calls = 0
        self.seldev_calls = []
        self.dract_calls = 0
        self.dos_swp_calls = []
        self.devini_calls = 0
        self.drvini_calls = []                    # DEVINI драйвера (#3803): какие устройства
        self.drvini_fail = False                  # диска нет / геометрия не годится
        self.hdd_calls = 0
        self.driver_devices = {}
        if self.sdf is not None:
            self._setup_wc_env(panel_mount_lba=panel_mount_lba, panel_drvpg=panel_drvpg)

    # --- эмуляция среды WC: «смонтировать» том как ядро (HDD/поиск раздела),
    #     заполнить core-переменные геометрии и поставить заглушки драйвера ---
    def _auto_mount_lba(self):
        media = self._media_for_device(self.hardware_device)
        media.seek(0)
        mbr = media.read(512)
        addtop = 0                               # superfloppy по умолчанию (BPB в секторе 0)
        if mbr[510] == 0x55 and mbr[511] == 0xAA:
            for i in range(4):                   # как HDD: первый FAT32-раздел из MBR
                e = 446 + i * 16
                if mbr[e + 4] in (0x0B, 0x0C):
                    addtop = struct.unpack_from("<I", mbr, e + 8)[0]
                    break
        return addtop

    def _install_driver_page(self, page_offset: int, addtop: int):
        self.driver_pages[(WC_PNLPG + page_offset) & 0xFF] = addtop

    @staticmethod
    def _driver_signature(device: int) -> bytes:
        return {
            0: bytes.fromhex("C3 C8 39 C3 E3 39"),
            1: bytes.fromhex("C3 7A 3C C3 7C 3A"),
            2: bytes.fromhex("C3 F1 38 C3 E4 38"),
            3: bytes.fromhex("C3 C8 39 C3 EA 39"),
            4: bytes.fromhex("C3 C8 39 C3 EA 39"),
            5: bytes.fromhex("C3 C8 39 C3 E3 39"),
            6: bytes.fromhex("C3 7A 3C C3 7C 3A"),
        }.get(device, b"\x00" * 6)

    def _set_driver_page_device(self, page_offset: int, device: int):
        self.driver_devices[(WC_PNLPG + page_offset) & 0xFF] = device

    def _setup_wc_env(self, panel_mount_lba: int = None, panel_drvpg: int = 0):
        for g in (WC_DRVINI, WC_PROZ, WC_RDDSE, WC_SDDSE):
            self.mem[g] = 0xC9                   # RET-фоллбэк, если интерсепт не сработал
        addtop = self.mount_lba if self.mount_lba is not None else self._auto_mount_lba()
        self._install_driver_page(0, addtop)      # страница, оставленная загрузчиком/системой
        self._set_driver_page_device(0, WC_DEV_SDZC)
        if panel_mount_lba is None:
            panel_mount_lba = addtop
        self._install_driver_page(panel_drvpg, panel_mount_lba)
        self._set_driver_page_device(panel_drvpg, self.mem[PANEL_ADDR + PANEL_DEV])
        # Реальный DRACT мапит PNLPG+panel[27] (#F0/#F1) и вызывает
        # DOS_SWP только при panel[28]==0. Здесь моделируем стартовое W0,
        # оставленное загрузчиком на #F0; нужное семейство плагин затем
        # явно распаковывает в scratch.
        self._activate_pg0(WC_PNLPG)              # стартовое окно #0000 до sd_init: поток #F0
        boot_device = self.driver_devices.get(WC_PNLPG, WC_DEV_SDZC)
        self._unpaked_family = boot_device
        self._write_family_on_active_page(WC_PNLPG, boot_device)
        if self.hardware_device not in self.device_files and self.sdf is not None:
            # Совместимость со старыми тестами с единственным образом.
            self.device_files[self.hardware_device] = self.sdf

    def _media_for_device(self, device: int):
        """Физический носитель выбранного железа; mapping W0 здесь не участвует."""
        media = self.device_files.get(device & 0xFF, self.sdf)
        if media is None:
            raise RuntimeError(f"device {device} has no backing media")
        return media

    def _select_hardware_device(self, device: int):
        self.hardware_device = device & 0xFF
        self.selected_device = self.hardware_device

    def _write_family_on_active_page(self, page: int, device: int):
        # Записать в #3800 окна W0 bytes blob-а семейства устройства. Это делает
        # ТОЛЬКО DOS_SWP на железе — простое подключение страницы (MNG0/FRST) НЕ
        # пишет драйвер. Используется _setup_wc_env (boot-монтаж WC) и WC_DOS_SWP.
        if page != (self.active_pg0 & 0xFF):
            return
        self.driver_devices[page & 0xFF] = device & 0xFF
        sig = self._driver_signature(device)
        self.mem[WC_SELDEV:WC_SELDEV + len(sig)] = sig
        # DOS_SWP зовёт SELDEV, который выставляет DRVRE/CS_ON+1 внутри семейства.
        if device in (WC_DEV_SDZC, WC_DEV_SD2ZC):
            self.mem[WC_BLKT] = 0                 # свежий DSDZC = byte-адресация (LBA*512)
            self.mem[0x3B39] = 0x01 if device == WC_DEV_SDZC else 0x0B
        elif device in (0, 3):
            self.mem[WC_BLKT] = 0xE0              # DIDENEMO/DIDESMUC DRVRE master
        elif device in (4, 5):
            self.mem[WC_BLKT] = 0xF0              # slave

    def _activate_pg0(self, page: int):
        page &= 0xFF
        self.active_pg0 = page
        self.mem[0x6000] = page                  # PG0, как в MNG0
        # ВНИМАНИЕ: подключение драйверной страницы НЕ перезаписывает #3800.
        # На реальном железе page #F0 содержит последнее, что DOS_SWP туда
        # распаковал — это может быть stale DSDZC, если текущая панель на Nemo,
        # но до неё активировали SD. Семейство на странице меняет только DOS_SWP.
        # Поэтому здесь НЕ трогаем mem[WC_SELDEV..] и mem[WC_BLKT].
        if page in self.driver_devices:
            self.current_page_device = self.driver_devices[page]
        addtop = self.driver_pages.get(page)
        if addtop is None:
            return
        self.active_mount_lba = addtop
        page_device = self.driver_devices.get(page, self.hardware_device)
        media = self._media_for_device(page_device)
        media.seek(addtop * 512)
        bpb = media.read(512)
        resv = struct.unpack_from("<H", bpb, 14)[0]
        nfat = bpb[16]
        fatsz = struct.unpack_from("<I", bpb, 36)[0]
        spc = bpb[13]
        rootc = struct.unpack_from("<I", bpb, 44)[0]
        self.mem[WC_BFATS] = nfat & 0xFF                       # core-переменные ядра WC
        struct.pack_into("<I", self.mem, WC_BFTSZ, fatsz)
        struct.pack_into("<H", self.mem, WC_BSECPC, spc)
        struct.pack_into("<I", self.mem, WC_BROOTC, rootc)
        struct.pack_into("<I", self.mem, WC_ADDTOP, addtop)
        struct.pack_into("<H", self.mem, WC_SFAT, resv)
        if self.corrupt_core_fatsz:
            self.mem[WC_BFTSZ] ^= 0xFF

    # --- драйвер WC #3800 перехватывается и исполняется над образом
    #     (как реальный драйвер активного устройства). Вых: True если PC попал на гейт. ---
    def _wc_ret(self):
        sp = self.reg.SP
        self.reg.PC = self.mem[sp] | (self.mem[sp + 1] << 8)
        self.reg.SP = (sp + 2) & 0xFFFF

    def _wc_intercept(self):
        pc = self.reg.PC
        if pc == WC_API:
            func = self.reg.A & 0xFF
            if func in (0x00, 0x4E):
                page = self.reg.A_ & 0xFF         # thunk left parameter in AF'
                self.reg.A, self.reg.A_ = self.reg.A_, self.reg.A
                self.reg.F, self.reg.F_ = self.reg.F_, self.reg.F
                physical = (self.plugin_page0 + page) & 0xFF
                if func == 0x00:                  # MNGC_PL -> W3 destination
                    self.mem[WC_PG3] = physical
                else:                             # MNG0_PL -> scratch source/execution
                    self._activate_pg0(physical)
                    self.mng0_calls.append(physical)
                    # ВАЖНО: НЕ перезаписываем mem[#3800] и mem[WC_BLKT] здесь.
                    # На реальном железе MNG0_PL просто мапит физ.страницу в W0 и
                    # ничего не пишет в #3800. Семейство туда кладёт только DOS_SWP.
                    # Это и есть тот случай, который ловил баг на железе: клон
                    # страницы панели мог содержать stale DSDZC.
            self._wc_ret()
            return True
        if pc == WC_MNG0:
            self.mng0_calls.append(self.reg.A & 0xFF)
            self._activate_pg0(self.reg.A)
            self._wc_ret()
            return True
        if pc == WC_DRACT:
            ix = self.reg.IX
            self.dract_calls += 1
            self._activate_pg0((WC_PNLPG + self.mem[ix + PANEL_DRVPG]) & 0xFF)
            if self.mem[ix + PANEL_INIT] == 0:
                dev = self.mem[ix + PANEL_DEV] & 0xFF
                self._select_hardware_device(dev)
                self.dos_swp_calls.append(dev)
                self._wipe_vals_after_dos_swp()
                self._unpaked_family = dev
                self._write_family_on_active_page(self.active_pg0, dev)
                self.mem[ix + PANEL_INIT] = 1
            self._wc_ret()
            return True
        if pc == WC_DOS_SWP:
            dev = self.reg.A & 0xFF
            self._select_hardware_device(dev)
            self.dos_swp_calls.append(dev)
            self._wipe_vals_after_dos_swp()
            # DOS_SWP DEHR-распаковывает blob семейства в #3800 внутри ТЕКУЩЕГО W0.
            # Когда это вызывает плагин, W0 = наш scratch; когда WC (DRACT) — W0 = #F0.
            # В обоих случаях пишется только та страница, что сейчас смаплена.
            self._unpaked_family = dev
            self._write_family_on_active_page(self.active_pg0, dev)
            self._wc_ret()
            return True
        if pc == WC_SELDEV:
            self.seldev_calls.append(self.reg.A & 0xFF)
            selector = self.reg.A & 1
            family = self.driver_devices.get(self.active_pg0, self.current_page_device)
            if family in (0, 5):
                dev = 5 if selector else 0
            elif family in (WC_DEV_SDZC, WC_DEV_SD2ZC):
                dev = WC_DEV_SD2ZC if selector else WC_DEV_SDZC
            elif family in (3, 4):
                dev = 4 if selector else 3
            else:
                dev = 2                         # NeoGS не имеет второго варианта
            self._select_hardware_device(dev)
            if self.hardware_device == 0:
                self.mem[WC_BLKT] = 0xE0          # DIDENEMO DRVRE shares this address
            elif self.hardware_device == 5:
                self.mem[WC_BLKT] = 0xF0
            self._wc_ret()
            return True
        if self.sdf is None:
            return False
        if pc == WC_CORE_DEVINI:
            self.devini_calls += 1
            self.reg.A = 0
            self.reg.condition.Z = 1
            self.reg.condition.C = 0
            self._wc_ret()
            return True
        if pc == WC_DRVINI:                       # DEVINI драйвера на scratch, Z = диск готов
            self.drvini_calls.append(self.hardware_device)
            # Ответ IDENTIFY остаётся в LOBU (#3000): диск с LBA, размер — слова 60 и 61.
            self.mem[0x3000:0x3200] = bytes(512)
            self.mem[0x3000 + 99] = 0x02
            struct.pack_into("<I", self.mem, 0x3000 + 120, 0x0FFFFFFF)
            self.reg.A = 1 if self.drvini_fail else 0
            self.reg.condition.Z = 0 if self.drvini_fail else 1
            self.reg.condition.C = 0
            self._wc_ret()
            return True
        if pc == WC_HDD:
            self.hdd_calls += 1
            self._activate_pg0(self.active_pg0)
            self.reg.A = 0
            self.reg.condition.Z = 1
            self.reg.condition.C = 0
            self._wc_ret()
            return True
        if pc == WC_XPOZI:
            hl = (self.reg.H << 8) | self.reg.L
            de = (self.reg.D << 8) | self.reg.E
            self.blknum = hl | (de << 16)
            self._wc_ret()
            return True
        if pc == WC_PROZ:
            hl = (self.reg.H << 8) | self.reg.L
            de = (self.reg.D << 8) | self.reg.E
            self.blknum = hl | (de << 16)
            self._wc_ret()
            return True
        if pc == WC_RDDSE:
            hl = (self.reg.H << 8) | self.reg.L
            media = self._media_for_device(self.hardware_device)
            for i in range(self.reg.A or 1):
                media.seek(self._physical_sector(self.blknum + i) * 512)
                data = media.read(512)
                if len(data) < 512:              # чтение за EOF -> добить 0xFF (как делал SD-мок),
                    data += b"\xFF" * (512 - len(data))   # иначе срез усёк бы bytearray памяти
                self.mem[hl:hl + 512] = data
                hl = (hl + 512) & 0xFFFF
            self._wc_ret()
            return True
        if pc == WC_SDDSE:
            hl = (self.reg.H << 8) | self.reg.L
            media = self._media_for_device(self.hardware_device)
            for i in range(self.reg.A or 1):
                media.seek(self._physical_sector(self.blknum + i) * 512)
                media.write(bytes(self.mem[hl:hl + 512]))
                hl = (hl + 512) & 0xFFFF
            self._wc_ret()
            return True
        return False

    def _wipe_vals_after_dos_swp(self):
        # Реальный DOS_SWP заново кладёт driver/core area в #3800; переменные
        # смонтированного тома должны быть сохранены/восстановлены вызывающим кодом.
        for addr in range(WC_VALS, WC_SDFAT + 4):
            self.mem[addr] = 0

    def _install_driver_signature(self):
        targets = {
            0: 0x39C8, 5: 0x39C8,              # DIDENEMO
            1: 0x3C7A, 6: 0x3C7A,              # DSDZC
            2: 0x38F1,                          # DSDNGS
            3: 0x39C8, 4: 0x39C8,              # DIDESMUC (same first JP target)
        }
        target = targets.get(self.selected_device, 0)
        self.mem[WC_SELDEV] = 0xC3
        self.mem[WC_SELDEV + 1] = target & 0xFF
        self.mem[WC_SELDEV + 2] = (target >> 8) & 0xFF

    def _physical_sector(self, lba: int) -> int:
        # DSDZC должен знать, SDHC/SDSC адресуется блоками или байтами. Если DOS_SWP
        # сбросил локальный BLKT и плагин не восстановил его из SDBSF, SDHC-образ
        # поедет на lba*512 и тест уйдёт в неверный сектор, как на реальном переходе
        # с другого устройства обратно на SD.
        if self.hardware_device in (WC_DEV_SDZC, WC_DEV_SD2ZC) and self.mem[WC_BLKT] == 0:
            return lba * 512
        return lba

    def close(self):
        """Закрыть все backing media, не закрывая один handle дважды."""
        seen = set()
        for fp in [self.sdf, *self._extra_device_files]:
            if fp is not None and id(fp) not in seen:
                seen.add(id(fp))
                fp.close()

    # --- мок SD: порты #77 (CS) / #57 (данные) ---
    def in_port(self, port):
        if (port & 0xFFFF) == WC_DMA_STATUS:
            return 0                              # все мок-операции DMA синхронны
        if (port & 0xFF) == 0x57:
            return self.rq.pop(0) if self.rq else 0xFF
        if (port & 0xFFFF) in (0x00F0, 0xFFBE):   # состояние диска IDE (Nemo, SMUC): готов, ошибок нет
            return 0x50
        return 0xFF

    def out_port(self, port, val):
        low = port & 0xFF
        if (port & 0xFFFF) == WC_CACHE_CFG:
            self.cache_cfg_writes.append(val & 0x0F)
            return
        if (port & 0xFFFF) == WC_DMA_STATUS and (val & 0xFF) == 0x01:
            self.dma_neutral_calls += 1
            return
        if low == 0x77:                          # chip select
            self.cs = (val & 0x0F) in (0x01, 0x0B)
            self.cmd = []
            self.wmode = None
            return
        if (port & 0xFFFF) == WC_PW0:
            self.mng0_calls.append(val & 0xFF)
            self._activate_pg0(val)
            return
        if (port & 0xFFFF) == WC_PW3:
            self.mem[WC_PG3] = val & 0xFF
            return
        if low != 0x57 or not self.cs:
            return
        if self.wmode == "token":                # ждём токен начала данных
            if val in (0xFE, 0xFC):
                self.wmode = "data"; self.wbuf = []
            return                               # игнор #FF / стоп-токен #FD
        if self.wmode == "data":                 # собираем 512 байт данных
            self.wbuf.append(val)
            if len(self.wbuf) == 512:
                self.sdf.seek(self.wsector * 512)
                self.sdf.write(bytes(self.wbuf))
                self.wsector += 1
                self.wmode = "token"             # готов к следующему блоку (multi-write)
                self.rq = [0x05, 0xFF]           # данные приняты, busy-done
            return
        if val == 0xFF and not self.cmd:
            return                               # ведущий dummy-clock
        self.cmd.append(val)
        if len(self.cmd) == 6:
            self._sd_command(self.cmd)
            self.cmd = []

    def _sd_command(self, c):
        cmd = c[0]
        addr = (c[1] << 24) | (c[2] << 16) | (c[3] << 8) | c[4]
        if cmd == 0x52:                          # CMD18 multi-block read
            sector = addr // 512                 # байтовая адресация (SDBSF=0)
            self.sdf.seek(sector * 512)
            data = self.sdf.read(512)
            self.rq = [0x00, 0xFE] + list(data)  # R1, токен данных, 512 байт
        elif cmd == 0x59:                        # CMD25 multi-block write
            self.wsector = addr // 512
            self.wmode = "token"
            self.rq = [0x00]                     # R1 на CMD25
        elif cmd == 0x4C:                        # CMD12 stop
            self.rq = [0x00]

    # помощники памяти
    def _w3_bank(self):
        page = self.mem[WC_PG3]
        return self.w3_pages.setdefault(page, bytearray(0x4000))

    def plugin_page_bytes(self, page, offset=0, size=0x4000):
        """Снимок plugin-relative W3 page для тестов страничных структур."""
        physical = (self.plugin_page0 + page) & 0xFF
        bank = self.w3_pages.setdefault(physical, bytearray(0x4000))
        return bytes(bank[offset:offset + size])

    def rd(self, a, n): return bytes(self._read_ref((a + i) & 0xFFFF) for i in range(n))
    def wr(self, a, data):
        for i, value in enumerate(data):
            self._write_ref((a + i) & 0xFFFF, value)
    def w16(self, a, v):
        self._write_ref(a, v & 0xFF)
        self._write_ref((a + 1) & 0xFFFF, (v >> 8) & 0xFF)
    def u32(self, a): return struct.unpack("<I", self.rd(a, 4))[0]

    # ссылки / порты
    def _read_ref(self, ref):
        if ref >= 0x10000:
            return self.in_port(ref & 0xFFFF)
        if ref >= 0xC000:
            return self._w3_bank()[ref - 0xC000]
        return self.mem[ref & 0xFFFF]

    def _write_ref(self, ref, value):
        if ref >= 0x10000:
            self.out_port(ref & 0xFFFF, value & 0xFF)
        elif ref >= 0xC000:
            self._w3_bank()[ref - 0xC000] = value & 0xFF
        else:
            self.mem[ref & 0xFFFF] = value & 0xFF

    def step(self):
        if self._wc_intercept():
            return                               # MNG0/секторную операцию исполнила модель WC
        ins, args = False, ()
        while not ins:
            op = self.mem[self.reg.PC]
            ins, args = self.ins << op
            self.reg.PC = util.inc16(self.reg.PC)
        reads = ins.get_read_list(args)
        data = [self._read_ref(r) for r in reads]
        for ref, value in ins.execute(data, args):
            self._write_ref(ref, value)

    def run_until_pc(self, pc, max_steps=300000):
        steps = 0
        while self.reg.PC != pc:
            if steps >= max_steps:
                raise TimeoutError(f"HANG: PC=#{self.reg.PC:04X} target=#{pc:04X} after {steps} steps")
            self.step()
            steps += 1
        return steps

    def call(self, addr, a=0, b=0, c=0, d=0, e=0, h=0, l=0, max_steps=300000):
        self.reg.A, self.reg.B, self.reg.C = a & 0xFF, b & 0xFF, c & 0xFF
        self.reg.D, self.reg.E, self.reg.H, self.reg.L = d & 0xFF, e & 0xFF, h & 0xFF, l & 0xFF
        sp = (self.reg.SP - 2) & 0xFFFF
        self.w16(sp, RETURN_MARKER)
        self.reg.SP = sp
        self.reg.PC = addr & 0xFFFF
        return self.run_until_pc(RETURN_MARKER, max_steps)


def main():
    sym = parse_sym(HERE.parent / "src" / "dbg.sym")
    wmf = HERE.parent / "CHKDSK.WMF"
    ok = True

    # --- Тест 1: fmt_dec32 (десятичное форматирование) ---
    print("=== fmt_dec32 ===")
    SRC, FLD, W = 0x9000, 0x9010, 11
    for v in (0, 10, 99, 512, 201566, 103201792, 4294967295):
        sim = Sim(wmf)
        sim.wr(SRC, struct.pack("<I", v))
        sim.call(sym["fmt_dec32"], h=SRC >> 8, l=SRC & 0xFF, d=FLD >> 8, e=FLD & 0xFF, b=W)
        out = sim.rd(FLD, W).decode("latin1")
        want = f"{v:>{W}}"
        status = "OK" if out == want else "FAIL"
        if out != want:
            ok = False
        print(f"  {v:>11} -> '{out}'  [{status}]")

    # (Тест 2 «геометрия из bpb_ready» пропущен: дублирует Тест 3, а сверка зеркала
    #  FAT удваивает время скана. Полный flow ниже его покрывает.)

    # --- Тест 3: полный flow через мок SD (PC=#8000, читает wc.img) ---
    print("=== full flow via SD mock (PC=#8000 -> .show) ===")
    try:
        sim = Sim(wmf, img=IMG)
        sim.reg.PC = sym["PLUGIN"]
        sim.reg.SP = 0x5F00
        steps = sim.run_until_pc(sym["PLUGIN.wait"], max_steps=20_000_000)
        print(f"  reached .show in {steps} steps (SD read + FAT scan OK)")
        for label in ("txt_space", "txt_unit", "txt_units", "txt_avail", "txt_aunits"):
            if label in sym:
                print(f"  {label}: '{sim.rd(sym[label], 11).decode('latin1')}'")
        free = sim.u32(sym["v_free"])
        avail = sim.u32(sym["v_bytesavail"])
        exp_free, exp_avail = expected_free(IMG)   # считается вживую (внедрения меняют его)
        print(f"  v_free={free} (expect {exp_free})   v_bytesavail(KB)={avail} (expect {exp_avail})")
        if (free, avail) != (exp_free, exp_avail):
            ok = False
            print("  FAIL: FAT free-scan mismatch")
        else:
            print("  OK: FAT free-scan matches live ground truth")
        # результаты обхода дерева
        fc = sim.u32(sym["v_filecnt"]); fb = sim.u32(sym["v_filebytes"])
        dc = sim.u32(sym["v_dircnt"]); db_ = sim.u32(sym["v_dirbytes"])
        ef, efb, ed, edb = expected_walk(IMG)
        print(f"  files={fc} (exp {ef})  fileKB={fb} (exp {efb})")
        print(f"  dirs={dc} (exp {ed})  dirKB={db_} (exp {edb})")
        if (fc, fb, dc, db_) != (ef, efb, ed, edb):
            ok = False
            print("  FAIL: dir-walk mismatch")
        else:
            print("  OK: dir-walk matches live ground truth")
        # потерянные кластеры
        lost = sim.u32(sym["v_lost"]); elost = expected_lost(IMG)
        print(f"  lost={lost} (exp {elost})")
        if lost != elost:
            ok = False
            print("  FAIL: lost-cluster mismatch")
        else:
            print("  OK: lost-cluster count matches")
        # рассинхрон зеркала (резервной FAT)
        fatmis = sim.u32(sym["v_fatmis"])
        print(f"  fatmis={fatmis} (exp 0, FAT0==FAT1 on this image)")
        if fatmis != 0:
            ok = False
            print("  FAIL: unexpected FAT-mirror mismatch")
        else:
            print("  OK: backup FAT matches primary")
    except Exception as e:
        ok = False
        print(f"  {type(e).__name__}: {e}")

    # --- Тест 4: ремонт (освобождение потерянных кластеров) на ЗАПИСЫВАЕМОЙ КОПИИ ---
    print("=== repair: free lost clusters on a writable copy ===")
    try:
        import shutil
        copy = HERE / "test_repair.img"
        shutil.copy(IMG, copy)
        ef0, efb0, ed0, edb0 = expected_walk(copy)     # дерево до
        free0, _ = expected_free(copy)
        reach0 = reachable_set(copy)                    # кластеры, которые обязаны уцелеть

        def read_fat(p):
            with open(p, "rb") as f:
                d = f.read(512)
                resv = struct.unpack_from("<H", d, 14)[0]
                fatsz = struct.unpack_from("<I", d, 36)[0]
                f.seek(resv * 512)
                return f.read(fatsz * 512)
        fatA = read_fat(copy)
        sim = Sim(wmf, img=copy, writable=True)
        sim.reg.PC = sym["PLUGIN"]; sim.reg.SP = 0x5F00
        sim.run_until_pc(sym["PLUGIN.wait"], max_steps=20_000_000)
        lost_before = sim.u32(sym["v_lost"])
        sim.call(sym["repair_lost"], max_steps=20_000_000)
        recovered = sim.u32(sym["v_recovered"])
        sim.sdf.flush()
        ef1, efb1, ed1, edb1 = expected_walk(copy)      # дерево после (перечитываем записанную FAT)
        free1, _ = expected_free(copy)
        lost1 = expected_lost(copy)
        with open(copy, "rb") as f:
            d = f.read(512)
            resv = struct.unpack_from("<H", d, 14)[0]
            fatsz = struct.unpack_from("<I", d, 36)[0]
            f.seek(resv * 512); fat0 = f.read(fatsz * 512); fat1 = f.read(fatsz * 512)
        print(f"  lost_before={lost_before}  recovered={recovered}")
        print(f"  tree before files={ef0} dirs={ed0} fb={efb0}  after files={ef1} dirs={ed1} fb={efb1}")
        print(f"  free before={free0} after={free1} (expect +{lost_before})  lost after={lost1} (expect 0)")
        # строго: запись FAT каждого достижимого кластера обязана быть НЕИЗМЕНЁННОЙ;
        # каждая изменённая запись обязана была стать ненулевая->0 и быть недостижимой.
        fatB = read_fat(copy)
        reach_unchanged = all(
            fatA[c * 4:c * 4 + 4] == fatB[c * 4:c * 4 + 4] for c in reach0)
        changed = [c for c in range(2, len(fatA) // 4)
                   if fatA[c * 4:c * 4 + 4] != fatB[c * 4:c * 4 + 4]]
        only_orphans_zeroed = all(
            c not in reach0
            and struct.unpack_from("<I", fatA, c * 4)[0] != 0
            and struct.unpack_from("<I", fatB, c * 4)[0] == 0
            for c in changed)
        print(f"  reachable clusters={len(reach0)}  changed entries={len(changed)}")
        checks = {
            "recovered==lost": recovered == lost_before,
            "tree intact": (ef1, efb1, ed1, edb1) == (ef0, efb0, ed0, edb0),
            "lost cleared": lost1 == 0,
            "free grew by recovered": free1 == free0 + lost_before,
            "FAT0==FAT1": fat0 == fat1,
            "reachable FAT unchanged": reach_unchanged,
            "only orphans zeroed": only_orphans_zeroed and len(changed) == recovered,
        }
        for name, good in checks.items():
            print(f"    [{'OK' if good else 'FAIL'}] {name}")
            if not good:
                ok = False
        sim.sdf.close()
    except Exception as e:
        ok = False
        import traceback; traceback.print_exc()
    finally:
        try:
            copy.unlink()
        except OSError:
            pass

    print("\nRESULT:", "ALL OK" if ok else "FAILURES")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
