;//////////////////////////////////////////////////////////////
;//  wc_core.inc — адреса драйвера устройства и переменных геометрии текущего
;//  тома внутри ядра Wild Commander (CORE32 / WildDOSFileCore).
;//
;//  НАЗНАЧЕНИЕ. Позволяет ChkDsk работать с ТЕКУЩИМ устройством активной панели
;//  (SD-ZC / SD-NeoGS / IDE-Nemo / IDE-SMUC), а не только с SD напрямую. База
;//  именно смонтированного в панели раздела берётся из ADDTOP персональной
;//  driver-page; самостоятельный MBR-поиск остаётся резервом для несмонтированной
;//  панели.
;//
;//  МЕХАНИЗМ. WC всегда вызывает драйвер активного устройства по фиксированному
;//  адресу #3800 (единый jump-table) в окне #0000-#3FFF. ChkDsk не выполняет эти
;//  вызовы на живой странице панели: он копирует уже смонтированную driver-page
;//  панели в scratch W0 page плагина, и все XPOZI/RDDSE/SDDSE идут через эту
;//  копию. Затем DOS_SWP распаковывает в scratch правильное СЕМЕЙСТВО драйвера
;//  по panel[+29]. Одного SELDEV недостаточно: он выбирает только master/slave
;//  или SD1/SD2 внутри уже загруженного семейства. DEVINI/HDD не вызываются:
;//  устройство уже инициализировано WC, а ChkDsk читает BPB по сохранённому
;//  ADDTOP (и только для несмонтированной панели ищет раздел в MBR сам).
;//  panel[+28] не трогаем.
;//
;//  ВНИМАНИЕ — ХРУПКОСТЬ ПО ВЕРСИИ WC. Адреса jump-table (#3800..) — часть
;//  стабильного контракта ядра. Адреса переменных ниже выведены из раскладки
;//  KERNEL.ASM целевой сборки WC. Из геометрии панели стартовый путь использует
;//  только ADDTOP; остальные поля повторно проверяются и читаются из BPB.
;//////////////////////////////////////////////////////////////

; --- драйверные страницы панелей ---
;     WC держит устройство ПО-ПАНЕЛЬНО: структура панели (приходит в плагин в IX)
;     хранит +27 = смещение драйверной страницы панели, +29 = номер устройства.
;     FRST ядра делает ровно это: страница = PNLPG + панель[+27], маппится в окно
;     #0000-#3FFF. Загрузчик плагина читает .WMF с системного диска и может оставить
;     в окне 0 драйвер ЗАГРУЗОЧНОГО устройства, поэтому ChkDsk копирует страницу
;     текущей панели (PNLPG + panel[+27]) в свою scratch W0 page и работает с копией.
;     Флаг panel[+28] не трогаем.
WC_PNLPG	equ	#F0		; база драйверных страниц панелей (PNLPG ядра)
PANEL_DRVPG	equ	27		; смещение в структуре панели: драйверная страница
PANEL_INIT	equ	28		; смещение в структуре панели: панель активирована
PANEL_DEV	equ	29		; смещение в структуре панели: номер устройства
;     ВНИМАНИЕ: API MNG0_PL (#78) подключает только ПЛАГИННЫЕ страницы (<64), а при
;     A>=64 просто RET (no-op). Драйверные страницы панелей (PNLPG+ = #F0+) этим API
;     подключить НЕЛЬЗЯ. Для scratch page плагина берём физический номер через
;     MNGC_PL в окне #C000, затем временно пишем его в PG0/PW0 для вызова драйвера.
WC_PG0		equ	#6000		; fixed var ядра: текущая страница окна #0000
WC_PW0		equ	#10AF		; TS-Conf port: страница окна #0000
WC_PG2		equ	#6002		; текущая физическая страница окна #8000 (код плагина)
WC_PG3		equ	#6003		; fixed var ядра: текущая страница окна #C000
WC_PW3		equ	#13AF		; TS-Conf port: страница окна #C000
WC_FEP		equ	#600B		; FAT Engine Page: XPO мапит эту страницу в W0
WC_XPP		equ	#600C		; временное сохранение PG0 внутри XPO/XPC
WC_FEP2	equ	#6018		; второй FAT Engine Page context (2 bytes)
; Автор патча: AlexKorochinskiy.
; Патч предоставляет ChkDsk высоту текстового экрана WC для динамического
; центрирования окон в режимах 80x25, 80x30 и 90x36.
WC_HEI		equ	#600E		; высота текстового экрана WC: 25/30/36 строк (plugins/READ_ME.TXT).
					; Отдельной системной переменной под ширину нет — она однозначно
					; следует из HEI: WC знает ровно три текстовых режима, 90x36,
					; 80x25 и 80x30, так что ширина = 90 только при HEI=36, иначе 80.

; --- нормализация аппаратной шины перед/после sector DMA ---
;     TS-DMA пишет RAM в обход CPU cache и НЕ инвалидирует его. Поэтому при
;     закэшированном W2 процессор после чтения нового сектора может продолжить
;     видеть старые 512 байт от предыдущего устройства. Unreal с Cache=0 этот
;     аппаратный эффект не воспроизводит. #02 — штатная маска WC: cache только
;     для W1 (#4000), а W0 с драйвером и W2 с sector_buf/fat_buf некэшируемые.
WC_DMA_STATUS	equ	#27AF		; bit 7: DMA active
WC_DMA_SRC_L	equ	#1AAF		; source address low/high/page
WC_DMA_SRC_H	equ	#1BAF
WC_DMA_SRC_X	equ	#1CAF
WC_DMA_DST_L	equ	#1DAF		; destination address low/high/page
WC_DMA_DST_H	equ	#1EAF
WC_DMA_DST_X	equ	#1FAF
WC_DMA_LEN	equ	#26AF		; 0 = one 16-bit word
WC_DMA_CTRL	equ	#27AF		; write: launch, #01 = RAM -> RAM
WC_DMA_NUM	equ	#28AF		; 0 = one block
WC_CACHE_CFG	equ	#2BAF		; CacheConfig, write-only
WC_CACHE_WC	equ	%00000010	; только W1; W0/W2/W3 без cache
WC_SD_CONF	equ	#0077		; Z-Controller chip-select/config
WC_SD_DATA	equ	#0057		; Z-Controller SPI data
WC_IDE_STATUS	equ	#00C8		; Nemo ATA alternate-status (без IRQ acknowledge)

; --- драйвер активного устройства (стабильный jump-table ядра, окно #0000-#3FFF) ---
WC_CORE		equ	#4000		; WildDOSFileCore START
WC_DOS_SWP	equ	WC_CORE+9*3	; #401B распаковать драйвер семейства по номеру устройства в A

WC_DEV_SDZC	equ	1		; DOS_SWP device 1: SD Z-Controller
WC_DEV_SD2ZC	equ	6		; DOS_SWP device 6: второй слот Z-Controller

WC_DRVR		equ	#3800		; база jump-table драйвера WC
WC_SELDEV	equ	WC_DRVR+0*3	; выбор варианта внутри семейства; DOS_SWP вызывает сам
WC_DRVINI	equ	WC_DRVR+1*3	; низкоуровневая инициализация драйвера
WC_REINI	equ	WC_DRVR+2*3	;
WC_XPOZI	equ	WC_DRVR+3*3	; #3809 seek (альт. путь задания сектора)
WC_PROZ		equ	WC_DRVR+4*3	; #380C задать BLKNUM = HL:DE (LBA), HL=мл16 DE=ст16
WC_RDDSE	equ	WC_DRVR+5*3	; #380F прочитать A секторов из BLKNUM в (HL)
WC_SDDSE	equ	WC_DRVR+6*3	; #3812 записать A секторов из (HL) в BLKNUM
WC_RDD256	equ	WC_DRVR+7*3	; #3815 (не используется)

; --- переменные геометрии СМОНТИРОВАННОГО тома (текущее устройство+раздел панели) ---
;     База VALS = WC_DRVR + 24*3 = #3848; смещения по KERNEL.ASM. См. предупреждение выше.
WC_VALS		equ	WC_DRVR+24*3	; #3848 — начало области переменных ядра
WC_ENTRY	equ	WC_VALS+32	; #3868 — 32-байтный буфер записи каталога ядра
WC_BREZS	equ	WC_ENTRY+33	; #3889 reserved-секторов BPB-копия (2)
WC_FSINF	equ	WC_BREZS+2	; #388B сектор FSInfo (4)
WC_BFATS	equ	WC_FSINF+4	; #388F число копий FAT (1)
WC_BFTSZ	equ	WC_BFATS+1	; #3890 размер одной FAT в секторах (4)
WC_BSECPC	equ	WC_BFTSZ+4	; #3894 секторов на кластер (2, значащий младший)
WC_BROOTC	equ	WC_BSECPC+2	; #3896 кластер корня (4)
WC_FSTFRC	equ	WC_BROOTC+4	; #389A подсказка первого свободного (4)
WC_ADDTOP	equ	WC_FSTFRC+4	; #389E БАЗА РАЗДЕЛА: абс. LBA, добавляемый к отн. секторам (4)
WC_SFAT		equ	WC_ADDTOP+4	; #38A2 старт FAT0 относительно ADDTOP = reserved (2)
WC_SDFAT	equ	WC_SFAT+2	; #38A4 старт данных относительно ADDTOP (4)
WC_BLKNUM	equ	#38D0		; DSDZC/driver BLKNUM, текущий абсолютный сектор (4)
WC_BLKT		equ	#38D4		; DSDZC local SDHC/SDSC addressing flag после BLKNUM
WC_SDBSF	equ	#6015		; WC globals: SDBSF (SD1), SDBSF2 (SD2)
