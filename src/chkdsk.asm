;//////////////////////////////////////////////////////////////
;//  chkdsk.asm — плагин ChkDsk FAT32 для Wild Commander (TS-Conf).
;//
;//  Основной код: проверка тома (BPB, геометрия, скан свободных кластеров,
;//  сверка копий FAT) и ремонт (потерянные кластеры, зеркало FAT, заголовок,
;//  bad-size, cross-link). Полное описание классов ошибок и алгоритмов — в
;//  учебнике docs/TS-Conf_дисковая_подсистема_и_плагины_WC.md (§5).
;//
;//  ОДНО окно: рамка рисуется один раз (PRWOW, пустой wnd_txt), а всё содержимое
;//  выводится через TXTPR в фиксированную позицию и обновляется на месте (прогресс
;//  во время скана, итоговые числа после). Точка входа (PLUGIN) должна быть ПЕРВЫМ
;//  байтом кода (WC подключает его по адресу #8000).
;//////////////////////////////////////////////////////////////

CONTENT_POS	equ	#0101		; координаты TXTPR (Y,X) для содержимого окна (внутри рамки).
					; Это смещение ОТНОСИТЕЛЬНО wc_win.x_pos/y_pos — TXTPR сам
					; прибавляет их на каждый вызов, так что от положения окна
					; не зависит и трогать не нужно.
WCWIN_X		equ	16		; заглушка — настоящий x_pos патчится в PLUGIN (center_window)
WCWIN_Y		equ	4		; заглушка — настоящий y_pos патчится в PLUGIN (center_window)
SCAN_BAR_D	equ	7		; строка процентного прогресса внутри CONTENT_POS
SCAN_BAR_E	equ	2		; #0E центрирует 41 знак в окне шириной 46: (46-41)/2
					; SCAN_BAR_ADDR раньше был константой времени сборки от
					; WCWIN_X/WCWIN_Y. Раз положение окна теперь считается в
					; рантайме (см. center_window), адрес прогресс-бара тоже
					; пересчитывается в рантайме — см. v_scanbar_addr.

PLUGIN:
	push	ix
	ld	a,#01			; отключить обновление времени на TXT-экране на время плагина
	call	INT_PL
	pop	ix
	call	center_window		; посчитать x_pos/y_pos окна под текущий текстовый режим WC
	call	init_titles		; показать в заголовке устройство активной панели (IX+29)
	di				; защитить дисковую транзакцию от прерываний
	call	sd_init			; запомнить и замапить драйвер текущей панели
	jp	c,.err_read

	; --- основной путь: BPB именно раздела, уже смонтированного активной панелью WC ---
	; ADDTOP снят из персональной driver-page панели до DOS_SWP. Это важно, когда на
	; устройстве несколько FAT32-разделов: повторный поиск «первого FAT32» проверял
	; не тот том, который пользователь видит в панели.
	ld	a,(wc_mount_valid)
	or	a
	jr	z,.scan_mbr
	ld	hl,part_lba : ld de,wc_mount_lba : call copy32
	ld	hl,(part_lba+0)
	ld	de,(part_lba+2)
	ld	ix,sector_buf
	call	sd_read_sector
	jp	c,.err_read
	jr	.bpb_ready

	; --- резервный путь: несмонтированная панель, найти первый FAT32 в MBR ---
.scan_mbr
	ld	hl,0
	ld	de,0
	ld	ix,sector_buf
	call	sd_read_sector
	jp	c,.err_read

	ld	hl,part_lba : call zero32	; по умолчанию superfloppy: BPB/FAT относительно сектора 0
	ld	ix,sector_buf+446
	ld	b,4
.pscan
	ld	a,(ix+4)
	cp	#0B			; тип раздела 0x0B = FAT32 (CHS)
	jr	z,.havepart
	cp	#0C			; тип 0x0C = FAT32 (LBA)
	jr	z,.havepart
	ld	de,16
	add	ix,de
	djnz	.pscan
	jr	.bpb_ready		; разделов нет (superfloppy): сектор 0 и есть BPB

.havepart
	ld	a,(ix+8)  : ld (part_lba+0),a	; начальный LBA раздела (из записи MBR)
	ld	a,(ix+9)  : ld (part_lba+1),a
	ld	a,(ix+10) : ld (part_lba+2),a
	ld	a,(ix+11) : ld (part_lba+3),a
	ld	hl,(part_lba+0)
	ld	de,(part_lba+2)
	ld	ix,sector_buf
	call	sd_read_sector		; прочитать BPB по началу раздела
	jp	c,.err_read

.bpb_ready
	; --- проверить, что это похоже на BPB FAT32 ---
	ld	a,(sector_buf+11) : or a  : jp nz,.err_nofat	; байт/сектор: младший = 0 (512)
	ld	a,(sector_buf+12) : cp 2  : jp nz,.err_nofat	; байт/сектор: старший = 2 -> 512
	ld	a,(sector_buf+22) : or a  : jp nz,.err_nofat	; FATSz16 = 0 (для FAT32)
	ld	a,(sector_buf+23) : or a  : jp nz,.err_nofat
	; Поля, которые ниже участвуют в циклах/делении, обязаны быть ненулевыми.
	ld	a,(sector_buf+13)
	cp	1 : jr z,.spc_ok
	cp	2 : jr z,.spc_ok
	cp	4 : jr z,.spc_ok
	cp	8 : jr z,.spc_ok
	cp	16 : jr z,.spc_ok
	cp	32 : jr z,.spc_ok
	cp	64 : jr z,.spc_ok
	cp	128 : jp nz,.err_nofat			; SecPerClus — степень двойки 1..128
.spc_ok
	ld	a,(sector_buf+14) : ld hl,sector_buf+15 : or (hl) : jp z,.err_nofat	; RsvdSecCnt
	ld	a,(sector_buf+16) : or a : jp z,.err_nofat				; NumFATs
	cp	3 : jp nc,.err_nofat						; ремонт безопасно поддерживает 1 или 2 FAT
	ld	a,(sector_buf+36) : ld hl,sector_buf+37 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jp	z,.err_nofat							; FATSz32
	ld	a,(sector_buf+32) : ld hl,sector_buf+33 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jp	z,.err_nofat							; TotSec32
	ei

	; --- скопировать поля BPB в 32-битные переменные ---
	ld	hl,sector_buf+36 : ld de,v_fatsz    : ld bc,4 : ldir	; размер FAT в секторах (FATSz32)
	ld	hl,sector_buf+32 : ld de,v_totsec   : ld bc,4 : ldir	; всего секторов на томе
	ld	hl,sector_buf+44 : ld de,v_rootclus : ld bc,4 : ldir	; кластер корневого каталога
	ld	a,(sector_buf+13) : ld (v_spc),a			; секторов на кластер (SPC)
	ld	a,(sector_buf+16) : ld (v_numfats),a			; число таблиц FAT
	ld	a,(sector_buf+21) : ld (v_media),a			; media-дескриптор BPB (F0 removable / F8 fixed — см. учебник §2.4)
	ld	hl,v_resv : call zero32
	ld	a,(sector_buf+14) : ld (v_resv+0),a			; зарезервированных секторов (до FAT)
	ld	a,(sector_buf+15) : ld (v_resv+1),a

	; --- ExtFlags: при bit7=1 младший ниббл задаёт единственную активную FAT. ---
	; Игнорирование индекса раньше заставляло читать FAT0 и затем портить активную FAT1.
	xor	a : ld (mirror_on),a : ld (v_activefat),a
	ld	a,(sector_buf+40)
	bit	7,a
	jr	z,.mirror_possible
	and	#0F
	ld	b,a
	ld	a,(v_numfats)
	cp	b : jp c,.err_nofat : jp z,.err_nofat	; active index обязан быть < NumFATs
	ld	a,b : ld (v_activefat),a
	jr	.nomirror
.mirror_possible
	ld	a,(v_numfats) : cp 2 : jr c,.nomirror	; одна FAT: зеркалировать нечего
	ld	a,1 : ld (mirror_on),a
.nomirror

	; --- firstDataSector = numFATs*FATSz32 + reserved ---
	ld	hl,v_firstdata : call zero32
	ld	a,(sector_buf+16) : ld b,a : or a : jr z,.nofats	; число копий FAT
.faloop	ld	hl,v_firstdata : ld de,v_fatsz : call add32		; + размер FAT за каждую копию
	djnz	.faloop
.nofats	ld	hl,v_firstdata : ld de,v_resv : call add32		; + зарезервированные

	; --- dataSectors = totSec - firstData (число секторов области данных) ---
	ld	hl,v_datasec : ld de,v_totsec    : call copy32
	ld	hl,v_datasec : ld de,v_firstdata : call sub32
	jp	c,.err_nofat					; служебные области не помещаются в TotSec32
	ld	a,(v_datasec) : ld hl,v_datasec+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jp	z,.err_nofat

	; --- clusterSize = secPerClus << 9 (размер кластера в байтах) ---
	ld	hl,v_clussize : call zero32
	ld	a,(sector_buf+13) : ld (v_clussize),a
	ld	b,9
.csl	ld	hl,v_clussize : call shl32_1 : djnz .csl		; *512

	; --- totalDiskSpaceKB = dataSectors >> 1 (КБ: dataSectors*512/1024; без переполнения на дисках >4ГБ) ---
	ld	hl,v_totspace : ld de,v_datasec : call copy32
	ld	hl,v_totspace : call shr32_1

	; --- totalAllocUnits = dataSectors >> log2(secPerClus) (всего кластеров) ---
	ld	hl,v_allocunits : ld de,v_datasec : call copy32
	ld	a,(sector_buf+13) : ld c,0			; вычислить log2(SPC)
.l2	cp	2 : jr c,.l2d
	srl	a : inc c : jr .l2
.l2d	ld	a,c
	ld	(v_log2spc),a					; запомнить log2(SPC)
	or	a : jr z,.aud
	ld	b,c
.aul	ld	hl,v_allocunits : call shr32_1 : djnz .aul	; dataSectors >> log2(SPC)
.aud
	; clusterSize - 1 (для округления вверх ceil(размер/кластер) по каждому файлу)
	ld	hl,v_csm1 : ld de,v_clussize : call copy32
	ld	hl,v_csm1 : call dec32

	; --- занести геометрию в отчёт и показать окно ---
	ld	hl,v_totspace   : ld de,txt_space : ld b,11 : call fmt_dec32
	ld	hl,v_clussize   : ld de,txt_unit  : ld b,11 : call fmt_dec32
	ld	hl,v_allocunits : ld de,txt_units : ld b,11 : call fmt_dec32

	; подготовка скана активной FAT. При зеркалировании это FAT0; при ExtFlags.bit7
	; может быть FAT1..FAT15. v_fat0start сохраняется отдельно для зеркального ремонта.
	ld	hl,v_fat0start : ld de,part_lba     : call copy32
	ld	hl,v_fat0start : ld de,v_resv       : call add32
	ld	hl,v_fatstart  : ld de,v_fat0start  : call copy32
	ld	a,(v_activefat) : ld b,a : or a : jr z,.active_ready
.active_add
	ld	hl,v_fatstart : ld de,v_fatsz : call add32
	djnz	.active_add
.active_ready
	ld	hl,fat_base   : ld de,v_fatstart   : call copy32	; обход цепочек читает активную FAT
	ld	hl,v_remain   : ld de,v_allocunits : call copy32	; число записей = totalClusters + 2
	ld	hl,v_remain   : call inc32
	ld	hl,v_remain   : call inc32
	; Не читать за физический размер FAT из BPB: максимум FATSz32*128 записей.
	; На реальном IDE чтение за границей FAT может зависнуть, эмулятор это маскирует.
	ld	hl,v_tmp2 : ld de,v_fatsz : call copy32
	ld	b,7
.capsh	ld	hl,v_tmp2 : call shl32_1 : djnz .capsh
	ld	hl,v_tmp : ld de,v_remain : call copy32
	ld	hl,v_tmp : ld de,v_tmp2 : call sub32
	jr	c,.capok
	ld	hl,v_remain : ld de,v_tmp2 : call copy32
.capok
	ld	hl,v_free     : call zero32
	ld	hl,v_badclus  : call zero32
	ld	hl,v_fatmis   : call zero32
	ld	hl,v_cursec   : ld de,v_fatstart   : call copy32
	; всего FAT-секторов (для прогресса) = (totalClusters+2+127) >> 7
	ld	hl,v_dtotal : ld de,v_remain : call copy32
	ld	hl,v_dtotal : ld de,c127     : call add32	; +127 для округления вверх
	ld	b,7
.ftsh	ld	hl,v_dtotal : call shr32_1 : djnz .ftsh		; >>7 (делим на 128 записей в секторе)
	ld	hl,v_dscan : call zero32
	call	prog_units

	ld	ix,wc_win : call PRWOW		; нарисовать рамку окна один раз
	call	draw_scanning			; "Reading FAT..." и процентный прогресс во время скана
	call	fat_progress			; начальные 0%

	; === скан FAT: подсчёт свободных кластеров (запись == 0) ===
.fat_sec
	ld	a,(v_dscan) : and 15 : call z,fat_progress	; обновлять прогресс без TXTPR каждые 16 секторов
	di
	ld	hl,(v_cursec) : ld de,(v_cursec+2)
	ld	ix,sector_buf
	call	sd_read_sector			; прочитать очередной сектор FAT0
	ei
	ld	hl,v_dscan : call inc32
	; Полную сверку FAT1 в первичном скане не делаем: на реальном IDE зависший
	; сектор резервной FAT не должен блокировать проверку активной FAT0.
.skip_fat1_cmp
	ld	ix,sector_buf
	ld	b,128				; 128 записей FAT по 4 байта в секторе
.fat_ent
	ld	a,(ix+0) : or (ix+1) : or (ix+2) : or (ix+3)
	jr	nz,.notfree
	push	bc : ld hl,v_free : call inc32 : pop bc	; запись == 0 -> кластер свободен
.notfree
	; bad-кластер (0x?FFFFF7)? занят легально (пометка, не потеря) -> учесть отдельно,
	; иначе размерный метод посчитал бы его lost (проверка байтов как в free_window)
	ld	a,(ix+0) : cp #F7 : jr nz,.notbadc
	ld	a,(ix+1) : cp #FF : jr nz,.notbadc
	ld	a,(ix+2) : cp #FF : jr nz,.notbadc
	push	bc : ld hl,v_badclus : call inc32 : pop bc
.notbadc
	push	bc : ld hl,v_remain : call dec32 : pop bc
	ld	a,(v_remain) : ld hl,v_remain+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.fat_done			; обработали все записи
	ld	de,4 : add ix,de
	djnz	.fat_ent
	ld	hl,v_cursec : call inc32
	jp	.fat_sec
.fat_done
	call	fat_progress			; показать финальные 100%
	; bytesAvailableKB = (freeClusters << log2spc) >> 1  (КБ: free*secPerClus*512/1024; без переполнения)
	ld	hl,v_bytesavail : ld de,v_free : call copy32
	ld	a,(v_log2spc) : or a : jr z,.balr		; log2spc==0 (кластер=1 сектор) -> только >>1
	ld	b,a
.bal	ld	hl,v_bytesavail : call shl32_1 : djnz .bal
.balr	ld	hl,v_bytesavail : call shr32_1

	; === обход дерева каталогов (режим подсчёта) ===
	ld	hl,v_datastart : ld de,part_lba    : call copy32	; dataStart = начало раздела + firstData
	ld	hl,v_datastart : ld de,v_firstdata : call add32
	call	detect_orphan_lfn				; осиротевшие LFN (режим 5) — ДО счётного обхода (он обнулит счётчики)
	xor	a : ld (walk_mode),a				; 0 = только счёт (без пометки в bitmap)
	call	dir_walk
.walk_done
	; dirBytesKB = (dirClusters << log2spc) >> 1  (КБ в каталогах; без переполнения)
	ld	hl,v_dirbytes : ld de,v_dirclus : call copy32
	ld	a,(v_log2spc) : or a : jr z,.dblr		; log2spc==0 -> только >>1
	ld	b,a
.dbl	ld	hl,v_dirbytes : call shl32_1 : djnz .dbl
.dblr	ld	hl,v_dirbytes : call shr32_1

	; --- потерянные кластеры = allocated - expected-used (размерный метод) ---
	ld	hl,v_expused   : ld de,v_dirclus    : call add32	; + кластеры каталогов
	ld	hl,v_expused   : ld de,v_badclus    : call add32	; + bad-кластеры (заняты легально, не lost)
	ld	hl,v_allocated : ld de,v_allocunits : call copy32
	ld	hl,v_allocated : ld de,v_free       : call sub32	; allocated = всего - свободно
	ld	hl,v_lost : ld de,v_allocated : call copy32
	ld	hl,v_lost : ld de,v_expused   : call sub32		; lost = allocated - expused
	ld	a,(v_lost+3) : cp #10 : jr c,.lostok			; недобор (expused>alloc) -> 0
	ld	hl,v_lost : call zero32
.lostok

	; --- занести остальные числа и перерисовать отчёт ---
	ld	hl,v_dirbytes   : ld de,txt_dirbytes  : ld b,11 : call fmt_dec32
	ld	hl,v_dircnt     : ld de,txt_dircnt    : ld b,7  : call fmt_dec32
	; v_filebytes уже в КБ; свернуть в него КБ из накопленного остатка байт (filerem>>10) -> точный итог
	ld	hl,v_tmp : ld de,v_filerem : call copy32
	ld	b,10
.fbkb	ld	hl,v_tmp : call shr32_1 : djnz .fbkb		; v_tmp = filerem >> 10
	ld	hl,v_filebytes : ld de,v_tmp : call add32		; filebytes(КБ) += остаток_КБ (выполняется один раз)
	ld	hl,v_filebytes  : ld de,txt_filebytes : ld b,11 : call fmt_dec32
	ld	hl,v_filecnt    : ld de,txt_filecnt   : ld b,7  : call fmt_dec32
	ld	hl,v_bytesavail : ld de,txt_avail     : ld b,11 : call fmt_dec32
	ld	hl,v_free       : ld de,txt_aunits    : ld b,11 : call fmt_dec32
	ld	hl,v_lost       : ld de,txt_lost      : ld b,11 : call fmt_dec32
	ld	hl,v_fatmis     : ld de,txt_fatmis    : ld b,11 : call fmt_dec32
	ld	hl,v_orphlfn    : ld de,txt_orph      : ld b,11 : call fmt_dec32
	; ПРИМ.: детект cross-link/bad-size здесь НЕ запускается — это медленные
	;        оконные проходы по всем цепочкам (минуты на большом диске), только по SPACE.
	ld	hl,v_recovered  : call zero32
	call	check_fat_headers			; проверить заголовки FAT0/FAT1 -> txt_fathdr (ловит «обе битые»)
	xor	a : ld (deep_done),a			; deep check ещё не запускался -> ENTER = deep check
	call	compose_tail				; подсказка = "ENTER = deep check  ESC = exit"
	ld	ix,wc_win : call PRWOW			; стереть экран «Checking disk» перед полным отчётом
	call	draw_report

.wait	ei : halt				; ждать кадрового прерывания (экономим CPU)
	call	ESC
	jp	nz,.exit				; ESC -> выход
	call	chk_space				; SPACE -> опциональный deep check (cross-link + bad-size)
	jr	z,.noSP
	call	detect_walk				; живой прогресс "Deep check: NN% [бар]"
	ld	hl,v_lost : ld de,txt_lost : ld b,11 : call fmt_dec32	; lost уточнён bitmap-методом
	ld	a,1 : ld (deep_done),a
	call	compose_tail
	call	draw_report
.spw	call	chk_space : jr nz,.spw			; ждать отпускания SPACE
	jp	.wait
.noSP
	call	chk_fixable
	jr	z,.wait					; чинить нечего -> работают только SPACE / ESC
	call	ENKE
	jr	z,.wait					; ENTER не нажат
	; --- ENTER: ремонт. Порядок как в dosfstools: сначала FAT-копии, потом lost,
	;     затем bad-size, затем cross-link (учебник §5.7). ---
	ld	a,(mirror_on) : or a : jr z,.skipmir
	ld	a,(v_fatmis) : ld hl,v_fatmis+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	nz,.domir				; копии различаются -> ремонт
	ld	a,(first_ok) : ld hl,second_ok : and (hl)
	jr	nz,.skipmir				; оба заголовка валидны и расхождений нет -> пропустить
.domir	call	repair_fat_mirror			; скопировать хорошую FAT поверх плохой, либо реконструировать заголовок (если обе битые)
	ld	hl,v_fatmis : call zero32
.skipmir
	; --- освободить потерянные кластеры (уже по согласованной FAT0) ---
	ld	a,(v_lost) : ld hl,v_lost+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.skiplost
	call	repair_lost				; обнуляет осиротевшие записи в FAT0 + FAT1
	ld	a,(repair_aborted) : or a : jr nz,.skiplost	; прерван (переполнение очереди) -> ничего не освобождено
	ld	hl,v_lost : call zero32
	; свободные units += освобождённые;  bytesAvailableKB = (free << log2spc) >> 1
	ld	hl,v_free : ld de,v_recovered : call add32
	ld	hl,v_bytesavail : ld de,v_free : call copy32
	ld	a,(v_log2spc) : or a : jr z,.rabr		; log2spc==0 -> только >>1
	ld	b,a
.rab	ld	hl,v_bytesavail : call shl32_1 : djnz .rab
.rabr	ld	hl,v_bytesavail : call shr32_1
	ld	hl,v_free       : ld de,txt_aunits : ld b,11 : call fmt_dec32
	ld	hl,v_bytesavail : ld de,txt_avail  : ld b,11 : call fmt_dec32
.skiplost
	; --- ремонт bad-size (размер в каталоге = длина цепочки) — только после deep check ---
	ld	a,(v_sizemis) : ld hl,v_sizemis+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.skipsize
	call	repair_size
	ld	hl,v_sizemis : call zero32		; все bad-size приведены к согласию (compose_tail покажет 0)
.skipsize
	; --- ремонт cross-link (обрезать второго претендента) — только после deep check ---
	ld	a,(v_xlink) : ld hl,v_xlink+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.skipxl
	call	repair_xlink
	ld	hl,v_xlink : call zero32			; cross-link сняты (compose_tail покажет 0)
.skipxl
	; --- ремонт осиротевших LFN (пометить #E5; трогает только записи каталога, безопасно) ---
	ld	a,(v_orphlfn) : ld hl,v_orphlfn+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.skiporph
	call	repair_orphan_lfn
	ld	hl,v_orphlfn : ld de,v_orphfix : call sub32	; остаток = детект - исправлено (обычно 0)
	ld	a,(v_orphlfn+3) : cp #10 : jr c,.orphok		; ушло в минус -> 0
	ld	hl,v_orphlfn : call zero32
.orphok
.skiporph
	ld	hl,v_lost      : ld de,txt_lost   : ld b,11 : call fmt_dec32
	ld	hl,v_fatmis    : ld de,txt_fatmis : ld b,11 : call fmt_dec32
	ld	hl,v_orphlfn   : ld de,txt_orph   : ld b,11 : call fmt_dec32
	call	check_fat_headers			; перепроверить заголовки после ремонта -> обновить txt_fathdr
	call	compose_tail				; "N recovered", если было; подсказка -> ESC
	call	draw_report
	jp	.wait
.exit
	ld	ix,wc_win : call RRESB			; стереть окно (восстановить фон)
	call	wc_restore_panel			; вернуть IX панели и штатное окно 0 перед RET в WC
	xor	a
	ret

.err_read
	ld	hl,txt_e_read				; ошибка чтения устройства
	jr	.err_show
.err_nofat
	ld	hl,txt_e_nofat				; не FAT32 / BPB не найден
.err_show
	ei
	ld	(wc_err+16),hl
	ld	ix,wc_err
	call	PRWOW
.ewait	ei : halt
	call	ANYK
	jr	z,.ewait				; ждать любую клавишу
	ld	ix,wc_err : call RRESB
	call	wc_restore_panel			; не отдавать WC IX окна ошибки вместо IX панели
	xor	a
	ret

;---------------------------------------------------------------
; Автор патча: AlexKorochinskiy.
; Патч динамически центрирует основное окно и окно ошибки в текущем текстовом
; режиме Wild Commander и пересчитывает прямой экранный адрес прогресс-бара.
;
; center_window — вычислить x_pos/y_pos под текущий текстовый режим WC и
;   записать их в структуры SOW (wc_win, wc_err), вместо фиксированных
;   значений времени сборки, которые были верны только для одного
;   конкретного режима случайно. WC знает три текстовых режима: 90x36,
;   80x25, 80x30 (высота — WC_HEI/#600E; ширина отдельной переменной не
;   имеет, однозначно следует из высоты). Также пересчитывает
;   v_scanbar_addr — прямой (в обход TXTPR) адрес прогресс-бара в
;   fat_progress, который раньше был константой сборки от старых
;   фиксированных координат wc_win.
;---------------------------------------------------------------
center_window:
	push	af : push bc : push de : push hl : push ix

	ld	ix,wc_win
	call	.center_one
	ld	ix,wc_err
	call	.center_one

	ld	a,(wc_win+3) : add a,SCAN_BAR_D : add a,#C0
	ld	h,a
	ld	a,(wc_win+2) : add a,SCAN_BAR_E
	ld	l,a
	ld	(v_scanbar_addr),hl

	pop	ix : pop hl : pop de : pop bc : pop af
	ret

; вход: IX = адрес SOW окна. Патчит (IX+2)/(IX+3) (x_pos/y_pos) по уже
; заданным в структуре (IX+4)/(IX+5) (x_size/y_size). Клэмп в 0 вместо
; переполнения u8, если окно вдруг шире/выше экрана.
.center_one
	ld	a,(WC_HEI)
	cp	36
	jr	c,.w80
	ld	a,90
	jr	.havew
.w80	ld	a,80
.havew	ld	b,a			; B = ширина экрана
	ld	a,(ix+4)		; x_size
	ld	c,a
	ld	a,b : sub c
	jr	c,.x0
	srl	a
	jr	.havex
.x0	xor	a
.havex	ld	(ix+2),a		; x_pos

	ld	a,(WC_HEI)
	ld	b,a			; B = высота экрана (сама HEI)
	ld	a,(ix+5)		; y_size
	ld	c,a
	ld	a,b : sub c
	jr	c,.y0
	srl	a
	jr	.havey
.y0	xor	a
.havey	ld	(ix+3),a		; y_pos
	ret

;---------------------------------------------------------------
; draw_report — отрисовать всё содержимое отчёта в позиции CONTENT_POS
;---------------------------------------------------------------
draw_report:
	push	bc : push de : push hl
	ld	ix,wc_win
	ld	hl,txt_wnd
	ld	de,CONTENT_POS
	call	TXTPR
	pop	hl : pop de : pop bc
	ret

;---------------------------------------------------------------
; draw_scanning — экран ожидания "Reading FAT..." с процентным прогрессом
;---------------------------------------------------------------
draw_scanning:
	push	bc : push de : push hl
	ld	ix,wc_win
	ld	hl,txt_scanning
	ld	de,CONTENT_POS
	call	TXTPR
	pop	hl : pop de : pop bc
	ret

;---------------------------------------------------------------
; fat_progress — собрать процент и полосу, затем обновить строку без вызова TXTPR
;---------------------------------------------------------------
fat_progress:
	push	af : push bc : push de : push hl
	ld	hl,txt_scanbar : ld (hl),' ' : ld de,txt_scanbar+1 : ld bc,40 : ldir
	ld	de,txt_scanbar+5			; центрировать блок "NNN% <25 ячеек>" в 41 знаке
	call	prog_pctbar
	ld	hl,txt_scanbar
	ld	de,(v_scanbar_addr)
	ld	bc,41
	ldir					; прямой вывод строки, WC API в FAT-цикле не трогаем
	pop	hl : pop de : pop bc : pop af
	ret

;---------------------------------------------------------------
; cmp_fat_mirror — сравнить sector_buf (сектор FAT0) с fat_buf (сектор FAT1);
;   при различии увеличить v_fatmis (счётчик различающихся секторов зеркала).
;---------------------------------------------------------------
cmp_fat_mirror:
	ld	hl,sector_buf : ld de,fat_buf
	ld	b,0					; B=0 -> 256 итераций
.c1	ld	a,(de) : cp (hl) : jr nz,.diff
	inc	hl : inc de : djnz .c1			; первые 256 байт
	ld	b,0
.c2	ld	a,(de) : cp (hl) : jr nz,.diff
	inc	hl : inc de : djnz .c2			; вторые 256 байт = 512
	ret
.diff	ld	hl,v_fatmis : call inc32
	ret

;---------------------------------------------------------------
; dir_walk — обход дерева каталогов от корня в ширину (BFS). Всегда считает
;   файлы/каталоги; при walk_mode!=0 ещё и помечает достижимые кластеры в оконном
;   bitmap (кластеры каталогов — здесь, цепочки файлов — в parse_dir_sector).
;   Режимы (walk_mode): 0 счёт, 1 пометка достижимых, 2 детект cross-link+bad-size,
;   3 ремонт bad-size (без bitmap), 4 ремонт cross-link.
;---------------------------------------------------------------
dir_walk:
	ld	hl,v_filecnt   : call zero32
	ld	hl,v_filebytes : call zero32
	ld	hl,v_filerem   : call zero32
	ld	hl,v_dircnt    : call zero32
	ld	hl,v_dirclus   : call zero32
	ld	hl,v_expused   : call zero32
	ld	hl,0 : ld (q_head),hl : ld (q_tail),hl	; очистить 16-битную очередь BFS
	ld	hl,v_rootclus : ld de,v_tmp : ld bc,4 : ldir
	call	enqueue					; поставить в очередь корневой каталог
.bfs
	ld	hl,(q_head) : ld de,(q_tail) : or a : sbc hl,de : ret z	; очередь пуста -> конец обхода
	call	dequeue
	xor	a					; сброс состояния детекта осиротевших LFN на каждый каталог
	ld	(orph_pend),a : ld (orph_cur),a
	ld	(prev_lba),a : ld (prev_lba+1),a : ld (prev_lba+2),a : ld (prev_lba+3),a
	ld	hl,v_curclus : ld de,v_curdir : call copy32
	call	curclus_valid
	jr	c,.bfs				; битый первый кластер каталога -> не превращать в LBA
	ld	hl,v_chainlen : call zero32
.chain
	ld	hl,v_dirclus : call inc32
	ld	a,(v_dirclus+2) : or a : ret nz		; >64K кластеров каталогов -> стоп (защита)
	ld	a,(v_dirclus+3) : or a : ret nz
	ld	hl,v_chainlen : call inc32
	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : ld de,v_chainlen : call sub32
	ld	a,(v_tmp2+3) : cp #10 : ret nc		; петля в цепочке каталога -> стоп
	ld	a,(walk_mode) : or a : jr z,.nm
	ld	a,(walk_mode) : cp 3 : jr z,.dcnt	; режим 3: без bitmap, только счёт прогресса
	cp	5 : jr nc,.dcnt				; режимы 5/6 (orphan LFN): без bitmap, только прогресс
	ld	hl,v_markclus : ld de,v_curclus : call copy32
	ld	hl,v_bmc : ld de,v_markclus : call copy32
	ld	a,(walk_mode) : cp 2 : jr z,.dxl
	call	bm_set					; режим 1: пометить достижимым
	jr	.dcnt
.dxl	call	bm_mark_xlink				; режим 2: детект двойного claim'а
.dcnt	ld	hl,v_dscan : call inc32			; учесть кластер каталога в прогрессе
.nm
	; вычислить LBA первого сектора кластера каталога: dataStart + (clus-2)*SPC
	ld	hl,v_clussec : ld de,v_curclus : call copy32
	ld	hl,v_clussec : ld de,c2 : call sub32
	ld	a,(v_log2spc) : or a : jr z,.noshl
	ld	b,a
.csl2	ld	hl,v_clussec : call shl32_1 : djnz .csl2	; *(SPC)
.noshl	ld	hl,v_clussec : ld de,v_datastart : call add32
	ld	a,(v_spc) : ld (cl_seccnt),a		; секторов в кластере осталось обработать
.clsec
	di
	ld	hl,(v_clussec) : ld de,(v_clussec+2)
	ld	ix,sector_buf
	call	sd_read_sector				; прочитать сектор каталога
	ei
	call	parse_dir_sector		; CF=1 если встретился конец каталога
	push	af
	ld	a,(ds_dirty) : or a : call nz,writeback_dir	; режим 3/4/6 правил запись -> сбросить сектор на диск
	ld	a,(fix_prev_cnt) : or a : call nz,fix_prev_lfn	; добить хвост осиротевшего LFN в предыдущем секторе (режим 6)
	ld	hl,prev_lba : ld de,v_clussec : call copy32	; prev_lba := v_clussec (этот сектор станет «предыдущим»)
	pop	af
	jr	c,.next_dir
	ld	hl,v_clussec : call inc32
	ld	hl,cl_seccnt : dec (hl) : jr nz,.clsec	; следующий сектор того же кластера
	call	read_fat_next				; перейти по цепочке к следующему кластеру каталога
	jr	c,.next_dir
	jp	.chain
.next_dir
	jp	.bfs

;---------------------------------------------------------------
; parse_dir_sector — обработать 16 записей каталога в sector_buf.
;   Считает файлы (+байты) и каталоги (подкаталоги ставит в очередь BFS).
;   В режимах 3/4 чинит запись каталога (размер/первый кластер) и ставит ds_dirty.
;   Вых: CF=1 если встречена запись 0x00 (конец каталога).
;---------------------------------------------------------------
parse_dir_sector:
	xor	a : ld (ds_dirty),a		; на сектор: ставится, если запись была отремонтирована (режимы 3/4/6)
	ld	(fix_prev_cnt),a		; сброс запроса добивки хвоста осиротевшего LFN в предыдущем секторе
	ld	a,(walk_mode) : cp 5 : jp nc,parse_orphan	; режимы 5/6: детект/ремонт осиротевших LFN
	ld	ix,sector_buf
	ld	b,16
.pe	ld	a,(ix+0) : or a : jp z,.enddir		; 0x00 -> конец каталога
	cp	#E5 : jp z,.pnext			; удалённая запись
	ld	a,(ix+11) : cp #0F : jp z,.pnext	; запись длинного имени (LFN)
	bit	3,a : jp nz,.pnext			; метка тома
	bit	4,a : jp nz,.pdir			; каталог
	; --- файл ---
	push	bc
	ld	hl,v_filecnt : call inc32
	ld	a,(ix+28) : ld (v_tmp+0),a		; размер файла из записи (смещение 28..31)
	ld	a,(ix+29) : ld (v_tmp+1),a
	ld	a,(ix+30) : ld (v_tmp+2),a
	ld	a,(ix+31) : ld (v_tmp+3),a
	; filebytes: копим КБ (size>>10) + остаток байт (size & 0x3FF) — без переполнения 32-бит на >4 ГБ контента
	ld	hl,v_tmp2 : ld de,v_tmp : call copy32
	ld	a,(v_tmp2+1) : and 3 : ld (v_tmp2+1),a		; v_tmp2 = size & 0x3FF (младшие 10 бит)
	xor	a : ld (v_tmp2+2),a : ld (v_tmp2+3),a
	ld	hl,v_filerem : ld de,v_tmp2 : call add32		; filerem += остаток (< 1024 на файл)
	ld	hl,v_tmp2 : ld de,v_tmp : call copy32
	ld	b,10
.fbk	ld	hl,v_tmp2 : call shr32_1 : djnz .fbk		; v_tmp2 = size >> 10 (КБ, целая часть)
	ld	hl,v_filebytes : ld de,v_tmp2 : call add32		; filebytes(КБ) += size>>10
	; expused += ceil(size / clusterSize)  (у корректного файла длина цепочки == этому)
	ld	hl,v_tmp2 : ld de,v_tmp  : call copy32
	ld	hl,v_tmp2 : ld de,v_csm1 : call add32	; + (clusterSize-1) для округления вверх
	ld	a,(v_log2spc) : add a,9 : ld b,a
.fcsh	ld	hl,v_tmp2 : call shr32_1 : djnz .fcsh	; >> (9+log2spc) = / clusterSize
	ld	hl,v_expused : ld de,v_tmp2 : call add32
	ld	hl,v_explen  : ld de,v_tmp2 : call copy32	; ожидаемая длина цепочки этого файла
	; пройти цепочку файла (режим 1 = пометить достижимым; 2 = детект cross-link + bad-size)
	ld	a,(walk_mode) : or a : jp z,.nfm		; режим счёта -> цепочку не ходим
	ld	a,(ix+26) : ld (v_markclus+0),a		; первый кластер файла (мл.слово в 26-27, ст.слово в 20-21)
	ld	a,(ix+27) : ld (v_markclus+1),a
	ld	a,(ix+20) : ld (v_markclus+2),a
	ld	a,(ix+21) : ld (v_markclus+3),a
	push	ix : call follow_chain : pop ix
	; --- режим 4: ремонт cross-link (цепочка уже обрезана внутри follow_chain) ---
	ld	a,(walk_mode) : cp 4 : jr nz,.notfix4
	ld	a,(v_xlfound) : or a : jp z,.nfm		; этот файл не cross-linked
	push	ix : ld hl,v_xlinkfixed : call inc32 : pop ix
	ld	a,(v_xlempty) : or a : jr z,.xl4sz
	xor	a					; общий кластер — первый -> опустошить файл
	ld	(ix+20),a : ld (ix+21),a : ld (ix+26),a : ld (ix+27),a	; первый кластер = 0
	ld	(ix+28),a : ld (ix+29),a : ld (ix+30),a : ld (ix+31),a	; размер = 0
	ld	a,1 : ld (ds_dirty),a
	jp	.nfm
.xl4sz	ld	hl,v_tmp2 : ld de,v_chainlen : call copy32	; размер = (оставшаяся) длина цепочки * clusterSize
	ld	a,(v_log2spc) : add a,9 : ld b,a
.x4sh	ld	hl,v_tmp2 : call shl32_1 : djnz .x4sh
	ld	a,(v_tmp2+0) : ld (ix+28),a
	ld	a,(v_tmp2+1) : ld (ix+29),a
	ld	a,(v_tmp2+2) : ld (ix+30),a
	ld	a,(v_tmp2+3) : ld (ix+31),a
	ld	a,1 : ld (ds_dirty),a
	jp	.nfm
.notfix4
	; --- режим 3: ремонт bad-size (размер в каталоге = chainlen * clusterSize) ---
	ld	a,(walk_mode) : cp 3 : jr nz,.notfix3
	ld	hl,v_chainlen : ld de,v_explen : call cmp4
	jp	z,.nfm						; уже согласовано (размер == цепочке)
	ld	hl,v_tmp2 : ld de,v_chainlen : call copy32	; новый размер = chainlen << (9+log2spc)
	ld	a,(v_log2spc) : add a,9 : ld b,a
.fxsh	ld	hl,v_tmp2 : call shl32_1 : djnz .fxsh
	ld	a,(v_tmp2+0) : ld (ix+28),a
	ld	a,(v_tmp2+1) : ld (ix+29),a
	ld	a,(v_tmp2+2) : ld (ix+30),a
	ld	a,(v_tmp2+3) : ld (ix+31),a
	ld	a,1 : ld (ds_dirty),a
	push	ix : ld hl,v_sizefixed : call inc32 : pop ix	; счётчик исправленных размеров
	jp	.nfm
.notfix3
	; длина цепочки != ceil(размер/кластер) ?  (режим детекта, только в первом окне)
	ld	a,(walk_mode) : cp 2 : jp nz,.nfm
	ld	a,(detect_w0) : or a : jp z,.nfm
	ld	hl,v_chainlen : ld de,v_explen : call cmp4
	jp	z,.nfm
	push	ix : ld hl,v_sizemis : call inc32 : pop ix	; счётчик файлов с bad-size
.nfm
	pop	bc
	jp	.pnext
.pdir
	ld	a,(ix+0) : cp '.' : jr z,.pnext		; пропустить "." и ".."
	push	bc
	ld	hl,v_dircnt : call inc32
	ld	a,(ix+26) : ld (v_tmp+0),a		; первый кластер подкаталога (мл. слово)
	ld	a,(ix+27) : ld (v_tmp+1),a
	ld	a,(ix+20) : ld (v_tmp+2),a		; (ст. слово)
	ld	a,(ix+21) : ld (v_tmp+3),a
	call	enqueue					; поставить подкаталог в очередь BFS
	pop	bc
.pnext
	ld	de,32 : add ix,de
	dec	b : jp nz,.pe			; (тело цикла > 128 байт, djnz не достанет)
	or	a					; CF=0, не конец каталога
	ret
.enddir
	scf
	ret

;---------------------------------------------------------------
; parse_orphan — обработать 16 записей каталога для детекта/ремонта осиротевших
;   LFN-записей (режимы 5 детект / 6 ремонт). Осиротевшая запись LFN (#0F) — та, чей
;   непрерывный «прогон» НЕ завершается живой короткой записью с совпадающей
;   контрольной суммой (баг WC удаляет только короткую запись, оставляя #0F — §5.8).
;   Прогон может пересекать границу сектора: межсекторный остаток несёт orph_pend,
;   а хвост в предыдущем секторе добивается через fix_prev_cnt/prev_lba в dir_walk.
;   Подкаталоги ставятся в очередь BFS (обход всего дерева). Файлы/цепочки не трогаем.
;   Вых: CF=1 если встречена запись 0x00 (конец каталога).
;---------------------------------------------------------------
parse_orphan:
	xor	a : ld (orph_cur),a		; записей прогона В ЭТОМ секторе (orph_pend несёт остаток прошлых)
	ld	ix,sector_buf
	ld	b,16
.pe
	ld	a,(ix+0)
	cp	#E5 : jr z,.term		; удалённая -> терминатор прогона
	or	a : jp z,.end0			; 0x00 -> конец каталога
	ld	a,(ix+11) : cp #0F : jr nz,.term	; не LFN -> терминатор
	; --- запись LFN: продлить прогон ---
	ld	hl,orph_pend : inc (hl)
	ld	hl,orph_cur  : inc (hl)
	ld	a,(ix+13) : ld (orph_csum),a	; контрольная сумма (одинакова во всех записях прогона)
	jp	.pnext
.term
	ld	a,(orph_pend) : or a : jr z,.t_after	; нет висящего прогона -> просто обработать терминатор
	ld	a,(ix+0) : cp #E5 : jr z,.orph		; удалён -> не владелец -> прогон осиротел
	ld	a,(ix+11) : and #08 : jr nz,.orph	; метка тома/LFN -> не владелец -> осиротел
	push	bc				; кандидат-владелец: сверить контрольную сумму его имени
	push	ix : pop hl			; HL -> 11-байтовое имя короткой записи
	call	lfn_checksum			; A = сумма
	pop	bc
	ld	hl,orph_csum : cp (hl) : jr z,.valid	; совпала -> прогон валиден (это его владелец)
.orph
	call	orph_resolve			; учесть/занулить прогон (тек.сектор + хвост в prev)
.valid
	xor	a : ld (orph_pend),a : ld (orph_cur),a	; прогон разрешён
.t_after
	ld	a,(ix+0) : cp #E5 : jr z,.pnext		; удалённую -> пропустить
	ld	a,(ix+11) : and #08 : jr nz,.pnext	; метка тома/LFN -> пропустить
	ld	a,(ix+11) : and #10 : jr z,.pnext	; не каталог (файл) -> в orphan-режиме не считаем
	ld	a,(ix+0) : cp '.' : jr z,.pnext		; "." и ".." -> пропустить
	push	bc				; подкаталог -> в очередь BFS
	ld	a,(ix+26) : ld (v_tmp+0),a
	ld	a,(ix+27) : ld (v_tmp+1),a
	ld	a,(ix+20) : ld (v_tmp+2),a
	ld	a,(ix+21) : ld (v_tmp+3),a
	call	enqueue
	pop	bc
.pnext
	ld	de,32 : add ix,de
	dec	b : jp nz,.pe			; (тело > 128 байт -> jp, не djnz)
	or	a				; CF=0; остаток прогона orph_pend переносится в следующий сектор
	ret
.end0
	ld	a,(orph_pend) : or a : jr z,.e_done	; висящий прогон перед 0x00 -> владельца нет -> осиротел
	call	orph_resolve
	xor	a : ld (orph_pend),a : ld (orph_cur),a
.e_done
	scf
	ret

;---------------------------------------------------------------
; orph_resolve — текущий прогон (всего orph_pend записей, из них orph_cur в этом
;   секторе) осиротел.  Режим 5: v_orphlfn += orph_pend (детект). Режим 6: занулить
;   (#E5) orph_cur записей в текущем секторе (перед IX), запросить добивку хвоста в
;   предыдущем секторе (fix_prev_cnt = orph_pend-orph_cur), v_orphfix += orph_pend.
;   Вход: IX -> терминатор, orph_pend>0.  Сохраняет B (счётчик .pe) и IX.
;---------------------------------------------------------------
orph_resolve:
	push	bc : push ix
	ld	a,(orph_pend) : ld b,a		; B = длина прогона
	ld	hl,v_orphlfn			; режим 5 -> детект-счётчик
	ld	a,(walk_mode) : cp 6 : jr nz,.cnt
	ld	hl,v_orphfix			; режим 6 -> счётчик исправленных
.cnt	call	inc32 : djnz .cnt		; счётчик += orph_pend  (inc32 не портит B/HL)
	ld	a,(walk_mode) : cp 6 : jr nz,.done	; режим 5: только подсчёт
	ld	a,(orph_cur) : or a : jr z,.prev	; --- режим 6: занулить записи прогона в этом секторе ---
	ld	b,a
.zc	ld	de,0-32 : add ix,de		; шаг назад на запись
	ld	a,(ix+11) : cp #0F : jr nz,.zcn	; страховка: метим только настоящие LFN-записи
	ld	(ix+0),#E5
.zcn	djnz	.zc
	ld	a,1 : ld (ds_dirty),a		; текущий сектор изменён -> записать
.prev	ld	a,(orph_pend) : ld hl,orph_cur : sub (hl)	; A = orph_pend - orph_cur (хвост в предыдущем секторе)
	jr	z,.done				; весь прогон уместился в этом секторе
	cp	17 : jr c,.pcap
	ld	a,16				; добиваем не больше одного предыдущего сектора (16 записей)
.pcap	ld	(fix_prev_cnt),a
.done	pop	ix : pop bc
	ret

;---------------------------------------------------------------
; lfn_checksum — HL -> 11-байтовое имя короткой записи.  Вых: A = контрольная сумма
;   LFN (стандарт FAT: 11×(rotate-right через RRCA; += байт)). HL продвигается на 11.
;   Идентична LNCRC в CORE32 WC -> валидные прогоны (сумма совпала) не трогаются.
;   Портит B, C.
;---------------------------------------------------------------
lfn_checksum:
	ld	b,11 : ld c,0
.l	ld	a,c : rrca : add a,(hl) : ld c,a : inc hl : djnz .l
	ld	a,c
	ret

;---------------------------------------------------------------
; fix_prev_lfn — занулить (#E5) первый байт последних fix_prev_cnt записей в секторе
;   prev_lba (хвост осиротевшего прогона, начавшегося в предыдущем секторе). Читает
;   prev_lba в sector_buf, правит, пишет назад. Режим 6. prev_lba==0 -> предыдущего
;   сектора нет (пропуск). v_orphfix уже учёл эти записи в orph_resolve.
;---------------------------------------------------------------
fix_prev_lfn:
	ld	a,(prev_lba) : ld hl,prev_lba+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	ret	z				; prev_lba == 0 -> предыдущего сектора нет
	di
	ld	hl,(prev_lba) : ld de,(prev_lba+2)
	ld	ix,sector_buf : call sd_read_sector
	ei
	ld	a,16 : ld hl,fix_prev_cnt : sub (hl)	; A = 16 - cnt = индекс первой добиваемой записи
	ld	l,a : ld h,0
	add	hl,hl : add hl,hl : add hl,hl : add hl,hl : add hl,hl	; <<5 = *32 (размер записи)
	ld	de,sector_buf : add hl,de
	push	hl : pop ix			; IX -> первая добиваемая запись
	ld	a,(fix_prev_cnt) : ld b,a
.z	ld	a,(ix+11) : cp #0F : jr nz,.zn	; страховка: метим только настоящие LFN-записи
	ld	(ix+0),#E5
.zn	ld	de,32 : add ix,de
	djnz	.z
	di
	ld	hl,(prev_lba) : ld de,(prev_lba+2)
	ld	ix,sector_buf : call sd_write_sector
	ei
	ret

;---------------------------------------------------------------
; enqueue — добавить (v_tmp, 4 байта) в очередь BFS (ёмкость MAXDIRS)
; dequeue — извлечь queue[head] в v_curdir
;---------------------------------------------------------------
; Кольцевой буфер с 16-битными индексами. Ёмкость MAXDIRS-1 одновременных
; каталогов. При переполнении ставим q_overflow и
; теряем элемент — тогда repair_lost ОТКАЗЫВАЕТСЯ что-либо освобождать (неполная
; карта достижимости иначе удалила бы живые файлы). В отличие от прежней байтовой
; очереди в W2, две отдельные 16-КБ страницы выдерживают 8191 ожидающий каталог.
	IFNDEF DIRQ_PAGE0
DIRQ_PAGE0	equ	3			; plugin page 3 -> элементы 0..4095 в окне #C000
	ENDIF
	IFNDEF DIRQ_PAGE1
DIRQ_PAGE1	equ	4			; plugin page 4 -> элементы 4096..8191
	ENDIF
	IFNDEF MAXDIRS
MAXDIRS	equ	8192
	ENDIF
	ASSERT MAXDIRS == 8192, "paged BFS queue is exactly two 4096-entry pages"
	ASSERT DIRQ_PAGE1 == DIRQ_PAGE0+1, "BFS queue pages must be consecutive"
enqueue:
	call	tmpclus_valid
	ret	c					; битый каталог в очередь не кладём
	ld	hl,(q_tail) : call queue_next		; HL = следующий хвост с заворотом
	push	hl
	ld	de,(q_head) : or a : sbc hl,de
	pop	hl
	jr	z,.qfull				; следующий == голова -> кольцо заполнено
	push	hl					; сохранить следующий хвост
	ld	hl,(q_tail)
	call	queue_map_slot				; HL = адрес элемента в подключённой странице #C000
	ex	de,hl					; DE = приёмник
	ld	hl,v_tmp : ld bc,4 : ldir
	call	queue_restore_w3
	pop	hl : ld (q_tail),hl
	ret
.qfull	ld	a,1 : ld (q_overflow),a			; дерево шире кольца -> ремонт небезопасен
	ret
dequeue:
	ld	hl,(q_head)
	call	queue_map_slot				; HL = источник в подключённой странице #C000
	ld	de,v_curdir : ld bc,4 : ldir
	call	queue_restore_w3
	ld	hl,(q_head) : call queue_next : ld (q_head),hl
	ret

;--- queue_map_slot: подключить страницу элемента HL и вернуть его адрес в HL.
;    4096 четырёхбайтовых элементов ровно заполняют одну 16-КБ страницу.
;    Исходная физическая W3 сохраняется и затем возвращается queue_restore_w3.
queue_map_slot:
	ld	a,(WC_PG3) : ld (q_saved_pg3),a
	ld	a,DIRQ_PAGE0
	bit	4,h					; индекс >= #1000 -> вторая страница
	jr	z,.page_ready
	ld	a,DIRQ_PAGE1
.page_ready
	res	4,h					; смещение элемента внутри страницы 0..4095
	push	hl
	call	MNGC_PL					; API обновляет WC_PG3 и физически мапит страницу
	pop	hl
	add	hl,hl : add hl,hl			; индекс внутри страницы * 4
	ld	de,#C000 : add hl,de
	ret

;--- Восстановить точную физическую страницу W3, активную до queue_map_slot.
;    Тот же проверенный шаблон используется при клонировании WC-драйвера.
queue_restore_w3:
	ld	a,(q_saved_pg3)
	ld	(WC_PG3),a
	ld	bc,WC_PW3
	out	(c),a
	ret

;--- queue_next: HL = (HL + 1) mod MAXDIRS. Сохраняет DE.
queue_next:
	inc	hl
	push	de
	ld	de,MAXDIRS
	or	a : sbc hl,de
	jr	z,.wrap
	add	hl,de					; восстановить значение < MAXDIRS
	pop	de
	ret
.wrap	ld	hl,0
	pop	de
	ret

;---------------------------------------------------------------
; read_fat_next — v_curclus = FAT[v_curclus] (переход по цепочке каталога)
;   Вых: CF=1 если EOC/невалидно (стоп цепочки), CF=0 если есть следующий кластер
;---------------------------------------------------------------
read_fat_next:
	call	curclus_valid
	ret	c
	ld	hl,v_tmp : ld de,v_curclus : call copy32	; tmp = curclus >> 7  (индекс FAT-сектора)
	ld	b,7
.rf1	ld	hl,v_tmp : call shr32_1 : djnz .rf1
	ld	hl,v_tmp : ld de,fat_base : call add32		; + база активной FAT (FAT0 обычно; FAT1 при проверке здоровья)
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2)
	ld	ix,sector_buf
	call	sd_read_sector
	ei
	ld	a,(v_curclus) : and 127			; смещение записи = (curclus & 127) * 4
	ld	l,a : ld h,0 : add hl,hl : add hl,hl
	ld	de,sector_buf : add hl,de		; HL = &запись
	ld	de,v_curclus : ld bc,4 : ldir		; v_curclus = запись FAT
	ld	a,(v_curclus+3) : and #0F : ld (v_curclus+3),a	; значащие младшие 28 бит
	; EOC ? (>= 0x0FFFFFF8)
	ld	a,(v_curclus+3) : cp #0F : jr nz,.nEOC
	ld	a,(v_curclus+2) : cp #FF : jr nz,.nEOC
	ld	a,(v_curclus+1) : cp #FF : jr nz,.nEOC
	ld	a,(v_curclus+0) : cp #F8 : jr c,.nEOC
	scf : ret					; EOC (конец цепочки)
.nEOC
	; < 2 ? -> невалидно
	ld	a,(v_curclus+1) : or a : jr nz,.ok
	ld	a,(v_curclus+2) : or a : jr nz,.ok
	ld	a,(v_curclus+3) : or a : jr nz,.ok
	ld	a,(v_curclus+0) : cp 2 : jr nc,.ok
	scf : ret					; кластер < 2 (невалидно)
.ok	call	curclus_valid
	ret	c					; кластер за пределами тома -> стоп цепочки
	or	a					; CF=0 (есть следующий кластер)
	ret

;--- curclus_valid: CF=1 если v_curclus вне допустимого диапазона 2..totalClusters+1.
curclus_valid:
	ld	a,(v_curclus+1) : or a : jr nz,.max
	ld	a,(v_curclus+2) : or a : jr nz,.max
	ld	a,(v_curclus+3) : or a : jr nz,.max
	ld	a,(v_curclus+0) : cp 2 : jr c,.bad
.max	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : call inc32		; последний валидный кластер = totalClusters + 1
	ld	hl,v_tmp2 : ld de,v_curclus : call sub32
	ld	a,(v_tmp2+3) : cp #10 : jr nc,.bad
	or	a					; CF=0
	ret
.bad	scf
	ret

;--- tmpclus_valid: CF=1 если v_tmp вне допустимого диапазона 2..totalClusters+1.
;    Используется перед enqueue, чтобы мусор из каталожной записи не попал в BFS
;    и не стал потом дисковым LBA.
tmpclus_valid:
	ld	a,(v_tmp+1) : or a : jr nz,.max
	ld	a,(v_tmp+2) : or a : jr nz,.max
	ld	a,(v_tmp+3) : or a : jr nz,.max
	ld	a,(v_tmp+0) : cp 2 : jr c,.bad
.max	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : call inc32		; последний валидный кластер = totalClusters + 1
	ld	hl,v_tmp2 : ld de,v_tmp : call sub32
	ld	a,(v_tmp2+3) : cp #10 : jr nc,.bad
	or	a					; CF=0
	ret
.bad	scf
	ret

;---------------------------------------------------------------
; detect_walk — только чтение: подсчёт перекрёстно-связанных кластеров (v_xlink)
;   и файлов, у которых длина цепочки != ceil(размер/кластер) (v_sizemis).
;   Оконный, как ремонт (bitmap «владения» ловит двойной claim в пределах окна);
;   сверка длины-vs-размера — только в первом окне. Порт логики dosfstools check.c.
;   Попутно УТОЧНЯЕТ v_lost bitmap-методом (free_window в счётном режиме): размерная
;   оценка скана завышает lost на хвосты bad-size-файлов (цепочка длиннее размера).
;---------------------------------------------------------------
detect_walk:
	ld	hl,s_checking : ld (prog_lbl),hl		; метка прогресса ("Deep check:")
	ld	a,1 : ld (prog_hasm),a
	ld	a,1 : ld (prog_swap),a				; страница bitmap будет в #C000 -> редрав свопает экран
	xor	a : ld (q_overflow),a
	ld	hl,v_xlink   : call zero32
	ld	hl,v_sizemis : call zero32
	ld	hl,v_lostbm  : call zero32
	ld	hl,v_dscan   : call zero32
	; знаменатель прогресса = (достижимые кластеры + FAT-сектора счётного прохода) * число окон
	ld	hl,v_reach  : ld de,v_allocated : call copy32
	ld	hl,v_reach  : ld de,v_lost      : call sub32	; reachable = allocated - lost
	ld	hl,v_reach  : ld de,c_freesec   : call add32	; + FAT-секторов счётного прохода на окно
	ld	hl,v_dtotal : call zero32
	ld	hl,v_winlo  : call zero32
.cntw	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_winlo : call sub32
	ld	a,(v_tmp+3) : cp #10 : jr nc,.cntdone
	ld	hl,v_dtotal : ld de,v_reach : call add32		; += reachable за каждое окно
	ld	hl,v_winlo : ld de,c_window : call add32
	jr	.cntw
.cntdone
	ld	a,1 : ld (detect_w0),a			; в первом окне делаются проверки размера
	ld	hl,v_winlo : call zero32
	call	prog_units				; v_dtotal финализирован -> единицы процента/бара
	ld	a,BM_PAGE : call MNGC_PL			; подключить 16-КБ bitmap в #C000 на время обхода
.win
	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_winlo : call sub32
	ld	a,(v_tmp+3) : cp #10 : jr nc,.done	; winlo за последним кластером -> готово
	ld	hl,v_fatcache : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF
	call	bm_clear
	ld	a,2 : ld (walk_mode),a
	call	dir_walk				; пометка+детект в пределах этого окна
	xor	a : ld (walk_mode),a
	ld	(detect_w0),a				; в последующих окнах — только cross-link
	ld	a,1 : ld (fw_count),a
	call	free_window				; счётный проход (без записи): lost окна -> v_lostbm
	xor	a : ld (fw_count),a
	ld	hl,v_winlo : ld de,c_window : call add32
	jp	.win
.done
	ld	a,SCR_PAGE : call MNGC_PL		; вернуть текстовый экран WC в #C000
	; уточнить v_lost bitmap-методом. При переполнении BFS-очереди карта достижимости
	; неполная (счёт завысил бы lost) -> оставить размерную оценку скана.
	ld	a,(q_overflow) : or a : ret nz
	ld	hl,v_lost : ld de,v_lostbm : call copy32
	ret

;---------------------------------------------------------------
; repair_size — один проход по дереву (walk_mode 3, БЕЗ bitmap): для каждого файла
;   с длиной цепочки != ceil(размер/кластер) выставить размер в каталоге =
;   chainLen * clusterSize (цепочка — авторитет). Трогает ТОЛЬКО записи каталога,
;   FAT не меняет -> кластеры не освобождаются, полностью безопасно.
;   v_sizefixed = число исправленных файлов. Экран остаётся в #C000 (prog_swap=0).
;---------------------------------------------------------------
repair_size:
	ld	hl,s_fixsize : ld (prog_lbl),hl
	ld	a,1 : ld (prog_hasm),a
	xor	a : ld (prog_swap),a			; bitmap НЕ замаплен -> редрав НЕ должен свопать страницы
	ld	hl,v_dscan    : call zero32
	ld	hl,v_sizefixed : call zero32
	; знаменатель прогресса = достижимые кластеры (один проход)
	ld	hl,v_dtotal : ld de,v_allocated : call copy32
	ld	hl,v_dtotal : ld de,v_lost      : call sub32
	ld	a,(v_dtotal+3) : cp #10 : jr c,.dtok	; недобор -> взять всего кластеров
	ld	hl,v_dtotal : ld de,v_allocunits : call copy32
.dtok	call	prog_units
	call	prog_redraw				; 0%
	ld	a,3 : ld (walk_mode),a
	call	dir_walk
	xor	a : ld (walk_mode),a
	call	prog_redraw				; финальные 100%
	ret

;---------------------------------------------------------------
; repair_xlink — оконный проход (walk_mode 4), снимающий cross-link: первая
;   цепочка, занявшая кластер, его сохраняет; любая следующая, наткнувшаяся на
;   него, обрезается в предыдущем кластере (FAT->EOC, размер в каталоге правится;
;   если общий кластер был первым — файл опустошается). Best-effort: второй файл
;   может потерять хвост. Окна/bitmap как у detect_walk (prog_swap=1). v_xlinkfixed = счётчик.
;---------------------------------------------------------------
repair_xlink:
	ld	hl,s_fixxl : ld (prog_lbl),hl
	ld	a,1 : ld (prog_hasm),a
	ld	a,1 : ld (prog_swap),a			; bitmap в #C000 -> редрав свопает экран
	xor	a : ld (q_overflow),a
	ld	hl,v_xlinkfixed : call zero32
	ld	hl,v_dscan : call zero32
	; знаменатель прогресса = достижимые * число окон (как в detect)
	ld	hl,v_reach  : ld de,v_allocated : call copy32
	ld	hl,v_reach  : ld de,v_lost      : call sub32
	ld	hl,v_dtotal : call zero32
	ld	hl,v_winlo  : call zero32
.cntw	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_winlo : call sub32
	ld	a,(v_tmp+3) : cp #10 : jr nc,.cntd
	ld	hl,v_dtotal : ld de,v_reach : call add32
	ld	hl,v_winlo : ld de,c_window : call add32
	jr	.cntw
.cntd	ld	hl,v_winlo : call zero32
	call	prog_units
	ld	a,BM_PAGE : call MNGC_PL			; подключить 16-КБ bitmap владения в #C000
.win	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_winlo : call sub32
	ld	a,(v_tmp+3) : cp #10 : jr nc,.done	; winlo за последним кластером -> готово
	ld	hl,v_fatcache : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF
	call	bm_clear
	ld	a,4 : ld (walk_mode),a
	call	dir_walk				; «присвоить» + обрезать в пределах окна
	xor	a : ld (walk_mode),a
	ld	hl,v_winlo : ld de,c_window : call add32
	jp	.win
.done	ld	a,SCR_PAGE : call MNGC_PL		; вернуть текстовый экран WC в #C000
	ret

;---------------------------------------------------------------
; detect_orphan_lfn — обход дерева (режим 5, без bitmap, только чтение): подсчёт
;   осиротевших LFN-записей в v_orphlfn. Быстрый (только записи каталогов), поэтому
;   считается в фазе скана, а не в deep check. ПРИМ.: dir_walk обнуляет v_filecnt и
;   т.п., поэтому вызывается ДО счётного обхода (режим 0), который их пересчитает.
;---------------------------------------------------------------
detect_orphan_lfn:
	ld	hl,v_orphlfn : call zero32
	ld	a,5 : ld (walk_mode),a
	call	dir_walk
	xor	a : ld (walk_mode),a
	ret

;---------------------------------------------------------------
; repair_orphan_lfn — обход дерева (режим 6): пометить #E5 каждую осиротевшую
;   LFN-запись (в т.ч. хвост, попавший в предыдущий сектор — через fix_prev_lfn).
;   Зануление LFN-записи безопасно (это мусор), FAT не трогается. v_orphfix = сколько
;   помечено. Экран остаётся в #C000 (prog_swap=0), bitmap не используется.
;---------------------------------------------------------------
repair_orphan_lfn:
	ld	hl,s_fixorph : ld (prog_lbl),hl
	ld	a,1 : ld (prog_hasm),a
	xor	a : ld (prog_swap),a			; bitmap не замаплен -> редрав без свопа страниц
	ld	hl,v_orphfix : call zero32
	ld	hl,v_dscan : call zero32
	; знаменатель прогресса = достижимые кластеры (один проход, как repair_size)
	ld	hl,v_dtotal : ld de,v_allocated : call copy32
	ld	hl,v_dtotal : ld de,v_lost      : call sub32
	ld	a,(v_dtotal+3) : cp #10 : jr c,.dtok	; недобор (lost>alloc) -> взять всего кластеров
	ld	hl,v_dtotal : ld de,v_allocunits : call copy32
.dtok	call	prog_units
	call	prog_redraw				; 0%
	ld	a,6 : ld (walk_mode),a
	call	dir_walk
	xor	a : ld (walk_mode),a
	ld	hl,v_dscan : ld de,v_dtotal : call copy32	; финальные 100%
	call	prog_redraw
	ret

;---------------------------------------------------------------
; writeback_dir — сбросить sector_buf обратно в текущий сектор каталога (v_clussec).
;   Вызывается из dir_walk, когда ремонт (режим 3/4/6) изменил запись.
;---------------------------------------------------------------
writeback_dir:
	di
	ld	hl,(v_clussec) : ld de,(v_clussec+2) : ld ix,sector_buf : call sd_write_sector
	ei
	ret

;---------------------------------------------------------------
; repair_lost - освободить каждый потерянный (занятый и недостижимый) кластер.
;   Оконный: в каждом окне пометить достижимые (dir_walk в режиме 1), затем
;   освободить занятые-но-недостижимые, записав обе копии FAT. Счётчик в v_recovered.
;---------------------------------------------------------------
repair_lost:
	ld	hl,s_repairing : ld (prog_lbl),hl		; метка "Repairing: <проц> <бар>"
	ld	a,1 : ld (prog_hasm),a				; показывать процент + бар
	ld	a,1 : ld (prog_swap),a				; страница bitmap будет в #C000 -> редрав свопает экран
	xor	a : ld (q_overflow),a : ld (repair_aborted),a
	ld	(fw_count),a				; ремонт реально освобождает (не счётный режим)
	ld	hl,v_dscan : call zero32
	ld	hl,v_recovered : call zero32
	; знаменатель прогресса M = (достижимые + FAT-секторов-на-окно) * число_окон
	ld	hl,v_reach : ld de,v_allocated : call copy32
	ld	hl,v_reach : ld de,v_lost      : call sub32	; reachable = allocated - lost
	ld	hl,v_reach : ld de,c_freesec   : call add32	; + FAT-секторов скана на окно
	ld	hl,v_dtotal : call zero32
	ld	hl,v_winlo  : call zero32
.mtot	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_winlo : call sub32
	ld	a,(v_tmp+3) : cp #10 : jr nc,.mtotd
	ld	hl,v_dtotal : ld de,v_reach : call add32
	ld	hl,v_winlo : ld de,c_window : call add32
	jr	.mtot
.mtotd	ld	hl,v_winlo : call zero32
	call	prog_units					; v_dtotal финализирован -> единицы процента/бара
	ld	a,BM_PAGE : call MNGC_PL				; подключить 16-КБ bitmap в #C000 на время обхода
.win
	; готово, когда winlo > totalClusters+1
	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32				; totalClusters+1
	ld	hl,v_tmp : ld de,v_winlo : call sub32
	ld	a,(v_tmp+3) : cp #10 : jr nc,.done		; winlo > последнего кластера -> готово
	; сбросить кэш FAT (в прошлом окне free мог его перезаписать)
	ld	hl,v_fatcache : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF
	call	bm_clear
	ld	a,1 : ld (walk_mode),a
	call	dir_walk					; пометить достижимые кластеры этого окна
	xor	a : ld (walk_mode),a
	; БЕЗОПАСНОСТЬ: если очередь каталогов переполнилась, карта достижимости НЕПОЛНАЯ.
	; Освобождение сейчас удалило бы живые файлы -> прерываем без записи.
	ld	a,(q_overflow) : or a : jr nz,.abort
	call	free_window
	ld	hl,v_winlo : ld de,c_window : call add32
	jp	.win
.done
	ld	a,SCR_PAGE : call MNGC_PL			; вернуть текстовый экран WC в #C000
	ret
.abort
	ld	a,1 : ld (repair_aborted),a
	ld	a,SCR_PAGE : call MNGC_PL			; вернуть экран перед возвратом
	ret

;---------------------------------------------------------------
; free_window - в пределах [winlo, winlo+WINDOW): обнулить запись FAT
;   (в FAT0 и FAT1) каждого занятого, валидного, не-bad, недостижимого
;   кластера; v_recovered += количество освобождённых.
;   fw_count=1 (deep check): только подсчёт в v_lostbm, БЕЗ изменения FAT.
;---------------------------------------------------------------
free_window:
	; Относительный первый FAT-сектор = winlo>>7; его первый кластер = sector<<7.
	; Последнее bitmap-окно почти всегда короче полного WINDOW_CLUSTERS: ограничиваем
	; проход остатком FATSz32, чтобы не читать data area после физического конца FAT.
	ld	hl,v_fwsec : ld de,v_winlo : call copy32
	ld	b,7
.s1	ld	hl,v_fwsec : call shr32_1 : djnz .s1
	ld	hl,v_fwclus : ld de,v_fwsec : call copy32
	ld	b,7
.s2	ld	hl,v_fwclus : call shl32_1 : djnz .s2
	ld	hl,v_tmp : ld de,v_fatsz : call copy32
	ld	hl,v_tmp : ld de,v_fwsec : call sub32		; осталось FAT-секторов от начала окна
	ret	c						; окно начинается после конца FAT
	ld	a,(v_tmp+2) : or a : jr nz,.full_window		; остаток > 65535, окно точно полное
	ld	hl,(v_tmp)
	ld	de,WINDOW_CLUSTERS / 128
	or	a : sbc hl,de
	jr	nc,.full_window
	ld	hl,(v_tmp)					; короткое последнее окно
	ld	a,h : or l : ret z
	ld	(fw_seccnt),hl
	jr	.have_count
.full_window
	ld	hl,WINDOW_CLUSTERS / 128
	ld	(fw_seccnt),hl
.have_count
	ld	hl,v_fwsec : ld de,v_fatstart : call add32
.floop
	ld	hl,v_dscan : call inc32				; продвинуть прогресс (счёт FAT-секторов)
	ld	a,(v_dscan) : and 15 : call z,prog_redraw	; редрав каждые 16 FAT-секторов
	di
	ld	hl,(v_fwsec) : ld de,(v_fwsec+2)
	ld	ix,sector_buf
	call	sd_read_sector
	ei
	xor	a : ld (fw_dirty),a
	ld	hl,v_fwc : ld de,v_fwclus : call copy32
	ld	ix,sector_buf
	ld	b,128
.fent
	ld	a,(ix+0) : or (ix+1) : or (ix+2) : or (ix+3) : jp z,.fnext	; уже свободен
	; кластер >= 2 ?
	ld	a,(v_fwc+1) : or a : jr nz,.ge2
	ld	a,(v_fwc+2) : or a : jr nz,.ge2
	ld	a,(v_fwc+3) : or a : jr nz,.ge2
	ld	a,(v_fwc) : cp 2 : jp c,.fnext				; кластеры 0/1 зарезервированы
.ge2
	; кластер <= totalClusters+1 ?
	push	bc
	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_fwc : call sub32
	pop	bc
	ld	a,(v_tmp+3) : cp #10 : jp nc,.fnext			; за последним валидным кластером
	; маркер bad cluster (0x?FFFFFF7) ?
	ld	a,(ix+2) : cp #FF : jr nz,.notbad
	ld	a,(ix+1) : cp #FF : jr nz,.notbad
	ld	a,(ix+0) : cp #F7 : jp z,.fnext
.notbad
	; достижим ?
	push	bc
	ld	hl,v_bmc : ld de,v_fwc : call copy32
	call	bm_test
	pop	bc
	jr	c,.fnext						; вне окна (не должно случаться)
	jr	nz,.fnext						; достижим -> оставить
	; ПОТЕРЯН -> освободить (или только посчитать в счётном режиме deep check)
	ld	a,(fw_count) : or a : jr z,.dofree
	push	bc : ld hl,v_lostbm : call inc32 : pop bc
	jr	.fnext
.dofree	xor	a : ld (ix+0),a : ld (ix+1),a : ld (ix+2),a : ld (ix+3),a
	ld	a,1 : ld (fw_dirty),a
	push	bc : ld hl,v_recovered : call inc32 : pop bc
.fnext
	push	bc : ld hl,v_fwc : call inc32 : pop bc
	ld	de,4 : add ix,de
	dec	b : jp nz,.fent
	; Записать активную FAT. Вторую копию трогаем только при включённом зеркалировании:
	; при NumFATs=1 адрес +FATSz уже относится к data area, а при ExtFlags.bit7=1
	; неактивные таблицы по спецификации могут легально отличаться.
	ld	a,(fw_dirty) : or a : jr z,.nowr
	di
	ld	hl,(v_fwsec) : ld de,(v_fwsec+2)
	ld	ix,sector_buf : call sd_write_sector			; активная FAT
	ld	a,(mirror_on) : or a : jr z,.write_done
	ld	hl,v_fw1 : ld de,v_fwsec : call copy32
	ld	hl,v_fw1 : ld de,v_fatsz : call add32
	ld	hl,(v_fw1) : ld de,(v_fw1+2)
	ld	ix,sector_buf : call sd_write_sector			; зеркальная FAT1
.write_done
	ei
.nowr
	ld	hl,v_fwsec  : call inc32
	ld	hl,v_fwclus : ld de,c128 : call add32
	ld	hl,(fw_seccnt) : dec hl : ld (fw_seccnt),hl
	ld	a,h : or l : jp nz,.floop
	ret

;---------------------------------------------------------------
; compose_tail - собрать две динамические нижние строки отчёта:
;   строка «recovered»: "<N> lost allocation units recovered" только если что-то
;     реально освобождено (v_recovered>0), иначе пусто;
;   подсказка: "ENTER=repair ... ESC=exit" если chk_fixable, иначе только "ESC=exit".
;---------------------------------------------------------------
compose_tail:
	ld	hl,txt_deepln  : ld (hl),' ' : ld de,txt_deepln+1  : ld bc,40 : ldir	; очистить все 3 строки
	ld	hl,txt_recovln : ld (hl),' ' : ld de,txt_recovln+1 : ld bc,40 : ldir
	ld	hl,txt_prompt  : ld (hl),' ' : ld de,txt_prompt+1  : ld bc,40 : ldir
	; строка результата deep check (только если deep check уже запускался)
	ld	a,(deep_done) : or a : jr z,.recov
	ld	hl,s_xlbl    : ld de,txt_deepln    : ld bc,14 : ldir		; "Cross-linked: "
	ld	hl,v_xlink   : ld de,txt_deepln+14 : ld b,6  : call fmt_dec32
	ld	hl,s_slbl    : ld de,txt_deepln+20 : ld bc,12 : ldir		; "  Bad-size: "
	ld	hl,v_sizemis : ld de,txt_deepln+32 : ld b,6  : call fmt_dec32
.recov
	ld	a,(repair_aborted) : or a : jr z,.norab
	ld	hl,s_aborted : ld de,txt_recovln : ld bc,s_aborted_e-s_aborted : ldir	; «ремонт прерван»
	jr	.prompt
.norab
	ld	a,(v_recovered) : ld hl,v_recovered+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.prompt
	ld	hl,v_recovered : ld de,txt_recovln : ld b,11 : call fmt_dec32
	ld	hl,s_recovered : ld de,txt_recovln+11 : ld bc,s_recovered_e-s_recovered : ldir
.prompt
	; собрать подсказку из доступных в данный момент действий
	ld	de,txt_prompt
	call	chk_fixable : jr z,.pnofix
	ld	hl,s_p_enter : ld bc,s_p_enter_e-s_p_enter : ldir	; "ENTER=repair " (lost/mirror/заголовок/bad-size/cross-link)
.pnofix
	ld	hl,s_p_space : ld bc,s_p_space_e-s_p_space : ldir	; "SPACE=deep "  (cross-link/bad-size)
	ld	hl,s_p_esc   : ld bc,s_p_esc_e-s_p_esc     : ldir	; "ESC=exit"
	ret

;---------------------------------------------------------------
; prog_redraw - перерисовать отчёт с живой строкой прогресса "<метка> NN% <бар>"
;   (вызывается периодически из follow_chain/free_window). Сохраняет ВСЕ регистры,
;   поэтому безопасен для вызова изнутри обхода цепочки.
;---------------------------------------------------------------
prog_redraw:
	push	af : push bc : push de : push hl : push ix
	ld	hl,txt_deepln : ld (hl),' ' : ld de,txt_deepln+1 : ld bc,40 : ldir
	ld	hl,(prog_lbl) : ld de,txt_deepln    : ld bc,11 : ldir	; 11-символьная метка
	ld	a,(prog_hasm) : or a : jr z,.justk
	ld	de,txt_deepln+11
	call	prog_pctbar				; "<проц>% <бар>" начиная с +11
	jr	.draw
.justk	ld	hl,v_dscan    : ld de,txt_deepln+11 : ld b,7  : call fmt_dec32	; запасной путь: сырой счётчик
.draw
	; во время оконного обхода страница bitmap живёт в #C000 -> подменить её экраном
	; WC на время отрисовки, затем вернуть bitmap. Синхронизация зеркала FAT идёт с
	; уже замапленным экраном (prog_swap=0) -> рисуем напрямую без подмены.
	ld	a,(prog_swap) : or a : jr z,.nosw
	ld	a,SCR_PAGE : call MNGC_PL		; экран -> #C000
	call	draw_report
	ld	a,BM_PAGE  : call MNGC_PL		; вернуть страницу bitmap -> #C000
	jr	.rdone
.nosw	call	draw_report
.rdone	pop	ix : pop hl : pop de : pop bc : pop af
	ret

;---------------------------------------------------------------
; prog_pctbar - вывести "<проц>% <бар>" по адресу DE:
;   +0..2 процент (ширина 3), +3 '%', +4 пробел, +5..+29 бар (BARW ячеек).
;   Процент и заполнение считаются точным отношением dscan/dtotal. Умножения
;   32-битного счётчика на 100 нет, поэтому большие тома не дают переполнение.
;---------------------------------------------------------------
BARW		equ	25			; ширина полосы в знакоместах
prog_pctbar:
	ld	(prog_dst),de
	ld	a,100 : call prog_ratio			; A = floor(dscan * 100 / dtotal)
	ld	(num),a : xor a : ld (num+1),a : ld (num+2),a : ld (num+3),a
	ld	hl,num : ld de,(prog_dst) : ld b,3 : call fmt_dec32
	ld	hl,(prog_dst) : inc hl : inc hl : inc hl : ld (hl),'%'
	ld	a,BARW : call prog_ratio			; A = floor(dscan * BARW / dtotal)
	ld	c,a					; C = число заполненных ячеек
	ld	hl,(prog_dst) : ld de,5 : add hl,de : ld b,BARW	; бар сразу после "NNN% " (без скобок)
	; псевдографика скролл-бара WC: #DB = сплошной блок (заполнено), #B1 = затенённый трек (пусто)
.cell	ld	a,c : or a : jr z,.empty
	dec	c : ld (hl),#DB : jr .next
.empty	ld	(hl),#B1
.next	inc	hl : djnz .cell
	ret

;--- prog_ratio: A = floor(v_dscan * A / v_dtotal), где входной A = 1..255.
;    Вместо потенциально переполняющего умножения суммирует дробную часть A раз:
;    остаток всегда меньше знаменателя. Возвращаемое значение не больше входного A.
prog_ratio:
	push	af
	ld	hl,rem32 : call zero32
	ld	hl,den32 : ld de,v_dtotal : call copy32
	pop	af
	ld	b,a
	ld	c,0
.step	ld	hl,rem32 : ld de,v_dscan : call add32
	jr	c,.whole				; 32-битный перенос также означает rem >= total
	call	cmp32_rd				; CF=1, если накопленный остаток ещё меньше total
	jr	c,.next
.whole	ld	hl,rem32 : ld de,den32 : call sub32
	inc	c
.next	djnz	.step
	ld	a,c
	ret

;--- prog_units: защитить общий знаменатель прогресса от нуля.
;    Вызывается один раз после окончательного вычисления v_dtotal.
prog_units:
	ld	hl,v_dtotal
	jp	ensure_nonzero

;--- ensure_nonzero: (HL) = max(1, (HL))  [4 байта LE] (защита от деления на 0)
ensure_nonzero:
	push	hl
	ld	a,(hl) : inc hl : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	pop	hl
	ret	nz
	ld	(hl),1
	ret

;---------------------------------------------------------------
; chk_fixable - вых: NZ, если по ENTER есть что чинить (потерянные кластеры,
;   bad-size/cross-link после deep check, либо расхождение/битый заголовок FAT).
;---------------------------------------------------------------
chk_fixable:
	ld	a,(v_orphlfn) : ld hl,v_orphlfn+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	nz,.yes					; осиротевшие LFN-записи -> чинимо
	ld	a,(v_lost) : ld hl,v_lost+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	ret	nz
	ld	a,(v_sizemis) : ld hl,v_sizemis+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	nz,.yes					; bad-size файлы (после deep check) -> чинимо
	ld	a,(v_xlink) : ld hl,v_xlink+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	nz,.yes					; cross-link кластеры (после deep check) -> чинимо
	ld	a,(mirror_on) : or a : ret z		; зеркалирование выкл -> расхождение FAT легально
	ld	a,(first_ok) : ld hl,second_ok : and (hl) : jr z,.yes	; любой заголовок FAT битый -> чинимо
	ld	a,(v_fatmis) : ld hl,v_fatmis+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	ret
.yes	ld	a,1 : or a : ret				; NZ -> чинимо

;---------------------------------------------------------------
; chk_space - вых: NZ, если удерживается SPACE (ряд клавиатуры ZX #7FFE, бит 0)
;---------------------------------------------------------------
chk_space:
	ld	bc,#7FFE
	in	a,(c)
	and	1					; бит0 = SPACE (0 = нажат)
	xor	1					; нажат -> 1 (NZ), отпущен -> 0 (Z)
	ret

;---------------------------------------------------------------
; media_ok - вход: IX -> первый сектор FAT.  Вых: A=1, если заголовок FAT цел:
;   FAT[0] = (0x?FFFFF00 | media-байт BPB): низший байт == v_media, байты 1-2 = 0xFF,
;            младший ниббл байта 3 = 0xF;
;   FAT[1] = EOC-маркер: низшие 28 бит все = 1 (байты 4-6 = 0xFF, ниббл байта 7 = 0xF).
;   Точное сравнение с media-дескриптором BPB (v_media), поэтому F0/removable
;   проходит, а повреждённый заголовок (любой иной низший байт или битый EOC) — нет.
;---------------------------------------------------------------
media_ok:
	ld	a,(v_media) : cp (ix+0) : jr nz,.bad	; низший байт FAT[0] обязан равняться media-дескриптору BPB
	ld	a,(ix+1) : cp #FF : jr nz,.bad
	ld	a,(ix+2) : cp #FF : jr nz,.bad
	ld	a,(ix+3) : and #0F : cp #0F : jr nz,.bad
	ld	a,(ix+4) : cp #FF : jr nz,.bad		; EOC-маркер FAT[1]
	ld	a,(ix+5) : cp #FF : jr nz,.bad
	ld	a,(ix+6) : cp #FF : jr nz,.bad
	ld	a,(ix+7) : and #0F : cp #0F : jr nz,.bad
	ld	a,1 : ret
.bad	xor	a : ret

;---------------------------------------------------------------
; init_titles - подставить номер проверяемого устройства активной панели в
;   заголовки окон. WC хранит номер устройства панели в IX+29 и показывает его
;   пользователю как "0:\", "1:\" и т.д.; используем тот же короткий формат.
;---------------------------------------------------------------
init_titles:
	ld	a,(ix+PANEL_DEV)
	cp	10
	jr	c,.digit
	ld	a,'?'
	jr	.store
.digit	add	a,'0'
.store	ld	(txt_hdr_dev),a
	ld	(txt_ehdr_dev),a
	ld	a,WC_PNLPG
	add	a,(ix+PANEL_DRVPG)
	ld	de,txt_hdr_pg
	call	store_hex8
	ld	a,WC_PNLPG
	add	a,(ix+PANEL_DRVPG)
	ld	de,txt_ehdr_pg
	call	store_hex8
	ret

;--- store_hex8: A -> две hex-цифры по адресу DE. Портит A, DE.
store_hex8:
	push	af
	rrca : rrca : rrca : rrca
	and	#0F
	call	.hexn
	ld	(de),a
	inc	de
	pop	af
	and	#0F
	call	.hexn
	ld	(de),a
	ret
.hexn	add	a,'0'
	cp	'9'+1
	jr	c,.ok
	add	a,7
.ok	ret

;---------------------------------------------------------------
; check_fat_headers - прочитать сектора FAT0[0] и FAT1[0], проверить каждый
;   заголовок (media_ok) -> first_ok / second_ok, и собрать строку отчёта txt_fathdr.
;   Ловит повреждённый заголовок даже когда обе копии идентичны (mismatches=0) —
;   это единственное место, где всплывает состояние «обе FAT битые».
;---------------------------------------------------------------
check_fat_headers:
	di
	ld	hl,(v_fatstart) : ld de,(v_fatstart+2) : ld ix,sector_buf : call sd_read_sector
	ei
	ld	ix,sector_buf : call media_ok : ld (first_ok),a
	ld	a,(mirror_on) : or a : jr nz,.read_second
	ld	a,1 : ld (second_ok),a
	ld	hl,txt_fathdr : ld (hl),' ' : ld de,txt_fathdr+1 : ld bc,40 : ldir	; очистить
	ld	a,(first_ok) : or a : ret nz
	ld	hl,s_hdr_f0solo : ld de,txt_fathdr : ld bc,s_hdr_f0solo_e-s_hdr_f0solo : ldir
	ret
.read_second
	ld	hl,v_fat1sec : ld de,v_fatstart : call copy32
	ld	hl,v_fat1sec : ld de,v_fatsz : call add32
	di
	ld	hl,(v_fat1sec) : ld de,(v_fat1sec+2) : ld ix,fat_buf : call sd_read_sector
	ei
	ld	ix,fat_buf : call media_ok : ld (second_ok),a
	; --- собрать txt_fathdr по first_ok/second_ok ---
	ld	hl,txt_fathdr : ld (hl),' ' : ld de,txt_fathdr+1 : ld bc,40 : ldir	; очистить
	ld	a,(first_ok) : ld hl,second_ok : and (hl)
	ret	nz					; оба заголовка валидны -> пустая строка
	ld	a,(first_ok) : or a : jr z,.f0bad	; FAT0 битый?
	; FAT0 ок, FAT1 битый
	ld	hl,s_hdr_f1 : ld de,txt_fathdr : ld bc,s_hdr_f1_e-s_hdr_f1 : ldir
	ret
.f0bad	ld	a,(second_ok) : or a : jr z,.bothbad
	; FAT0 битый, FAT1 ок
	ld	hl,s_hdr_f0 : ld de,txt_fathdr : ld bc,s_hdr_f0_e-s_hdr_f0 : ldir
	ret
.bothbad
	ld	hl,s_hdr_both : ld de,txt_fathdr : ld bc,s_hdr_both_e-s_hdr_both : ldir
	ret

s_hdr_f0	db	"FAT0 header BAD (will restore from FAT1)"
s_hdr_f0_e
s_hdr_f1	db	"FAT1 header BAD (will restore from FAT0)"
s_hdr_f1_e
s_hdr_both	db	"BOTH FAT headers BAD (rebuild from BPB)"
s_hdr_both_e
s_hdr_f0solo	db	"FAT header BAD (no mirrored FAT active)"
s_hdr_f0solo_e

;---------------------------------------------------------------
; fat_sectors_equal - вых: Z если sector_buf == fat_buf на протяжении 512 байт
;---------------------------------------------------------------
fat_sectors_equal:
	push	bc : push de : push hl
	ld	hl,sector_buf : ld de,fat_buf : ld bc,512
.c	ld	a,(de) : cp (hl) : jr nz,.ne
	inc	hl : inc de : dec bc : ld a,b : or c : jr nz,.c
	pop	hl : pop de : pop bc : xor a : ret	; равны
.ne	pop	hl : pop de : pop bc : or 1 : ret	; различаются

;---------------------------------------------------------------
; repair_fat_mirror - согласовать различающиеся копии FAT (dosfstools read_fat):
;   first_ok = заголовок FAT0[0] цел, second_ok = заголовок FAT1[0] цел.
;     first_ok && !second_ok  -> источник = FAT0
;     !first_ok && second_ok  -> источник = FAT1 (FAT0 повреждена)
;     иначе (обе ок / обе битые)-> источник = FAT0 (дефолт «брать первую»).
;   Копирует каждый различающийся сектор источника поверх приёмника.
;---------------------------------------------------------------
;---------------------------------------------------------------
; rebuild_fat0_header - реконструировать служебные записи FAT0 из BPB:
;   FAT[0] = 0xFFFFFF00 | media-байт,  FAT[1] = 0xFFFFFFFF (EOC).
;   Применяется, когда ОБА заголовка битые (копировать неоткуда). Читает сектор 0
;   FAT0, чтобы сохранить записи данных (кластеры 2..127) в этом секторе.
;---------------------------------------------------------------
; set_fat_eoc - записать FAT[v_truncclus] = EOC (0x0FFFFFFF) в активную FAT и,
;   только при включённом зеркалировании, в FAT1 через
;   read-modify-write FAT-сектора в fat_buf; инвалидирует кэш цепочки.
;   Используется ремонтом cross-link для обрезания цепочки. Регистры не сохраняет.
set_fat_eoc:
	ld	hl,v_tmp : ld de,v_truncclus : call copy32
	ld	b,7
.sh	ld	hl,v_tmp : call shr32_1 : djnz .sh		; v_tmp = truncclus >> 7 (индекс FAT-сектора)
	ld	hl,v_tmp : ld de,v_fatstart : call add32		; сектор активной FAT
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,fat_buf : call sd_read_sector
	ei
	ld	a,(v_truncclus) : and 127 : ld l,a : ld h,0 : add hl,hl : add hl,hl	; (clus&127)*4
	ld	de,fat_buf : add hl,de				; -> запись в fat_buf
	ld	(hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#0F	; EOC
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,fat_buf : call sd_write_sector	; активная FAT
	ei
	ld	a,(mirror_on) : or a : jr z,.cache_reset
	ld	hl,v_tmp : ld de,v_fatsz : call add32
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,fat_buf : call sd_write_sector	; FAT1
	ei
.cache_reset
	ld	hl,v_fatcache : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF
	ret

rebuild_fat0_header:
	di
	ld	hl,(v_fatstart) : ld de,(v_fatstart+2) : ld ix,sector_buf : call sd_read_sector
	ei
	ld	a,(v_media) : ld (sector_buf+0),a			; media-дескриптор FAT[0]
	ld	a,#FF
	ld	(sector_buf+1),a : ld (sector_buf+2),a : ld (sector_buf+3),a	; старшие байты FAT[0]
	ld	(sector_buf+4),a : ld (sector_buf+5),a : ld (sector_buf+6),a : ld (sector_buf+7),a	; EOC FAT[1]
	di
	ld	hl,(v_fatstart) : ld de,(v_fatstart+2) : ld ix,sector_buf : call sd_write_sector
	ei
	ret

repair_fat_mirror:
	di
	ld	hl,(v_fatstart) : ld de,(v_fatstart+2) : ld ix,sector_buf : call sd_read_sector
	ei
	ld	ix,sector_buf : call media_ok : ld (first_ok),a
	ld	hl,v_fm1 : ld de,v_fatstart : call copy32
	ld	hl,v_fm1 : ld de,v_fatsz : call add32
	di
	ld	hl,(v_fm1) : ld de,(v_fm1+2) : ld ix,sector_buf : call sd_read_sector
	ei
	ld	ix,sector_buf : call media_ok : ld (second_ok),a
	; обе копии заголовка битые? восстанавливать неоткуда -> реконструировать заголовок
	; FAT0 из media-байта BPB + константы EOC; тогда FAT0 станет источником-эталоном ниже.
	ld	a,(first_ok) : ld hl,second_ok : or (hl) : jr nz,.choose
	call	rebuild_fat0_header
	ld	a,1 : ld (first_ok),a
.choose
	; выбрать источник: по умолчанию первая; вторая — только если (!first_ok && second_ok)
	xor	a : ld (fm_used_second),a
	ld	a,(first_ok) : or a : jr nz,.src_set
	ld	a,(second_ok) : or a : jr z,.src_set		; обе битые -> по умолчанию первая
	ld	a,1 : ld (fm_used_second),a
.src_set
	ld	hl,fm_srcsec : ld de,v_fatstart : call copy32
	ld	hl,fm_dstsec : ld de,v_fatstart : call copy32
	ld	a,(fm_used_second) : or a : jr z,.dst_fat1
	ld	hl,fm_srcsec : ld de,v_fatsz : call add32	; источник = FAT1
	jr	.cnt
.dst_fat1
	ld	hl,fm_dstsec : ld de,v_fatsz : call add32	; приёмник = FAT1
.cnt
	ld	hl,v_fmcnt : ld de,v_fatsz : call copy32
	; прогресс по всем FAT-секторам (экран уже в #C000 -> prog_swap=0)
	ld	hl,s_syncfat : ld (prog_lbl),hl
	ld	a,1 : ld (prog_hasm),a
	xor	a : ld (prog_swap),a
	ld	hl,v_dscan  : call zero32
	ld	hl,v_dtotal : ld de,v_fatsz : call copy32
	call	prog_units
	call	prog_redraw				; 0%
.cloop
	ld	a,(v_fmcnt) : ld hl,v_fmcnt+1 : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.cdone
	ld	hl,v_dscan : call inc32
	ld	a,(v_dscan) : and 31 : call z,prog_redraw	; редрав каждые 32 сектора
	di
	ld	hl,(fm_srcsec) : ld de,(fm_srcsec+2) : ld ix,sector_buf : call sd_read_sector
	ld	hl,(fm_dstsec) : ld de,(fm_dstsec+2) : ld ix,fat_buf    : call sd_read_sector
	ei
	call	fat_sectors_equal : jr z,.cnext		; секторы равны -> писать не нужно
	di
	ld	hl,(fm_dstsec) : ld de,(fm_dstsec+2) : ld ix,sector_buf : call sd_write_sector
	ei
.cnext
	ld	hl,fm_srcsec : call inc32
	ld	hl,fm_dstsec : call inc32
	ld	hl,v_fmcnt   : call dec32
	jp	.cloop
.cdone	call	prog_redraw				; финальные 100%
	ret

; --- строковые литералы отчёта/подсказок (НЕ переводить: точная ширина и набор глифов WC) ---
s_recovered	db	" allocation units recovered"		; «N единиц размещения восстановлено»
s_recovered_e
s_aborted	db	"Repair aborted - too many dirs"	; «ремонт прерван — слишком много каталогов»
s_aborted_e
s_xlbl		db	"Cross-linked: "			; метка «перекрёстных ссылок»
s_slbl		db	"  Bad-size: "				; метка «несовпадение размера»
s_checking	db	"Deep check:"		; ровно 11 знаков (метка прогресса deep check)
s_checking_e
s_repairing	db	"Repairing: "		; ровно 11 знаков (метка прогресса ремонта lost)
s_syncfat	db	"Sync FAT:  "		; ровно 11 знаков (прогресс синхронизации зеркала FAT)
s_fixsize	db	"Fix sizes: "		; ровно 11 знаков (прогресс ремонта bad-size)
s_fixxl		db	"Fix x-link:"		; ровно 11 знаков (прогресс ремонта cross-link)
s_fixorph	db	"Fix LFN:   "		; ровно 11 знаков (прогресс ремонта осиротевших LFN)
s_slash		db	" / "
s_p_enter	db	"ENTER=repair  "			; подсказка: чинить
s_p_enter_e
s_p_space	db	"SPACE=deep check  "			; подсказка: глубокая проверка
s_p_space_e
s_p_esc		db	"ESC=exit"				; подсказка: выход
s_p_esc_e

;---------------------------------------------------------------
	INCLUDE "wc_dev.asm"		; доступ к диску через WC-драйвер активной панели
	INCLUDE "fmt.asm"		; 32-битная арифметика + форматирование чисел
	INCLUDE "bitmap.asm"		; оконный bitmap достижимости + обход FAT-цепочек

;---------------------------------------------------------------
; Данные (переменные плагина; все v_* — 32-битные LE, если не указано иное)
;---------------------------------------------------------------
part_lba	ds	4		; LBA раздела активной панели WC; MBR fallback / 0 для superfloppy
v_fatsz		ds	4		; размер одной копии FAT в секторах (FATSz32)
v_totsec	ds	4		; всего секторов на томе
v_resv		ds	4		; зарезервированных секторов (до FAT)
v_firstdata	ds	4		; первый сектор области данных
v_datasec	ds	4		; число секторов области данных
v_clussize	ds	4		; размер кластера в байтах
v_totspace	ds	4		; всего байт данных на диске
v_allocunits	ds	4		; всего кластеров (единиц размещения)
v_fat0start	ds	4		; абсолютный сектор начала FAT0 (для зеркального ремонта)
v_fatstart	ds	4		; абсолютный сектор начала активной FAT
v_remain	ds	4		; осталось записей FAT просканировать
v_free		ds	4		; свободных кластеров
v_cursec	ds	4		; текущий сектор скана FAT
v_bytesavail	ds	4		; свободно байт на диске
v_log2spc	db	0		; log2(секторов на кластер)
c127		db	127,0,0,0	; константа 127 (для округления вверх /128)
c2		db	2,0,0,0		; константа 2 (кластеры нумеруются с 2)
v_rootclus	ds	4		; кластер корневого каталога
v_spc		db	0		; секторов на кластер (SPC)
v_numfats	db	0		; число таблиц FAT из BPB
v_activefat	db	0		; индекс активной FAT из ExtFlags (0 при зеркалировании)
v_filecnt	ds	4		; счётчик файлов
v_filebytes	ds	4		; суммарный размер файлов в КБ (целая часть; копится из size>>10)
v_filerem	ds	4		; сумма остатков байт (size & 0x3FF); при выводе добавляется как >>10 КБ
v_dircnt	ds	4		; счётчик каталогов
v_dirclus	ds	4		; счётчик кластеров каталогов
v_dirbytes	ds	4		; байт в каталогах
v_datastart	ds	4		; абсолютный сектор начала области данных
v_curdir	ds	4		; кластер текущего обрабатываемого каталога
v_curclus	ds	4		; текущий кластер при обходе цепочки каталога
v_clussec	ds	4		; абсолютный сектор текущего кластера
v_tmp		ds	4		; временная 32-битная (общая)
v_tmp2		ds	4		; временная 32-битная (вторая)
v_expused	ds	4		; ожидаемо занято кластеров (по размерам файлов + каталоги)
v_allocated	ds	4		; занято кластеров = всего - свободно
v_lost		ds	4		; потерянных кластеров (скан: allocated - expused; после deep check — bitmap-метод)
v_badclus	ds	4		; bad-кластеров (0x?FFFFF7): заняты легально, в lost не входят
v_csm1		ds	4		; clusterSize - 1 (для округления вверх)
v_fatmis	ds	4		; различающихся секторов зеркала FAT (backup-FAT mismatches)
v_fat1sec	ds	4		; абсолютный сектор соответствующего сектора FAT1
; --- ремонт (освобождение lost + зеркало FAT) ---
walk_mode	db	0		; режим dir_walk: 0 счёт / 1 пометка / 2 детект / 3 bad-size / 4 cross-link
mirror_on	db	0			; 1 если зеркалирование FAT активно (ExtFlags бит7 сброшен, numFATs>=2)
fat_base	ds	4			; абс. сектор активной FAT, которую читает обход цепочки
; --- ремонт зеркала FAT (алгоритм dosfstools fsck.fat read_fat()) ---
v_fm1		ds	4			; первый сектор FAT1 (проверка media-байта)
v_fmcnt		ds	4			; осталось FAT-секторов скопировать
fm_srcsec	ds	4			; копия зеркала: абс. сектор источника
fm_dstsec	ds	4			; копия зеркала: абс. сектор приёмника
first_ok	db	0			; заголовок FAT0 валиден? (media_ok: media-байт FAT[0] + EOC FAT[1])
second_ok	db	0			; заголовок FAT1 валиден?
v_media		db	0			; media-дескриптор BPB (sector_buf+21); низший байт FAT[0] обязан совпадать
fm_used_second	db	0			; 1 если источником выбрана FAT1 (FAT0 была повреждена)
; --- детект (cross-link + длина-vs-размер, dosfstools check.c) ---
v_xlink		ds	4			; перекрёстно-связанных (дважды занятых) кластеров
v_sizemis	ds	4			; файлов с длиной цепочки != ceil(размер/кластер)
v_sizefixed	ds	4			; ремонт режима 3: файлов, чей размер выставлен по цепочке
ds_dirty	db	0			; режимы 3/4: текущий сектор каталога правился -> сбросить на диск
v_xlinkfixed	ds	4			; ремонт режима 4: обрезанных cross-link-цепочек
v_prevclus	ds	4			; follow_chain режим 4: предыдущий кластер цепочки (точка обрезки)
v_truncclus	ds	4			; кластер, чья запись FAT ставится в EOC процедурой set_fat_eoc
v_xlfound	db	0			; режим 4: текущая цепочка наткнулась на cross-link-кластер
v_xlempty	db	0			; режим 4: cross-link на первом кластере -> опустошить файл
v_chainlen	ds	4			; follow_chain: пройдено кластеров в текущей цепочке
v_explen	ds	4			; ожидаемая длина цепочки текущего файла
detect_w0	db	0			; 1 в первом окне детекта (где делаются проверки размера)
deep_done	db	0			; 0 = deep check ещё не запускался (ENTER запускает его), 1 = выполнен (ENTER чинит)
repair_aborted	db	0			; 1 если repair_lost прервался (переполнение очереди -> потеря данных)
; --- детект/ремонт осиротевших LFN-записей (баг WC: при удалении помечается только
;     короткая 8.3-запись, LFN-записи #0F остаются «сиротами» — см. учебник §5.8) ---
v_orphlfn	ds	4			; осиротевших LFN-записей (детект, режим 5; отображается)
v_orphfix	ds	4			; занулено осиротевших LFN-записей (ремонт, режим 6)
orph_pend	db	0			; межсекторный остаток текущего LFN-прогона
orph_cur	db	0			; записей текущего прогона в обрабатываемом секторе
orph_csum	db	0			; контрольная сумма прогона (смещение 13 LFN-записи)
prev_lba	ds	4			; LBA предыдущего сектора каталога (для добивки хвоста прогона)
fix_prev_cnt	db	0			; запрос dir_walk: занулить N хвостовых записей в секторе prev_lba
v_dscan		ds	4			; прогресс: просканировано кластеров/секторов
v_reach		ds	4			; достижимых кластеров = allocated - lost
v_dtotal	ds	4			; знаменатель прогресса = достижимые * число окон
prog_lbl	dw	0			; -> 11-символьная метка прогресса (s_checking/s_repairing/s_syncfat/...)
prog_hasm	db	0			; 1 = показывать процент + бар, 0 = только сырой счётчик
prog_swap	db	0			; 1 = страница bitmap в #C000 (обход) -> prog_redraw свопает экран; 0 = экран уже замаплен
prog_dst	dw	0			; адрес начала блока "NNN% <бар>" для общего примитива
v_scanbar_addr	dw	0			; адрес прогресс-бара в fat_progress (#C000+...), считается
						; в рантайме от wc_win.x_pos/y_pos — см. center_window
v_winlo		ds	4			; нижняя граница текущего окна кластеров
v_rel		ds	4			; смещение кластера внутри окна (bm_addr)
v_bmc		ds	4			; кластер для bm_set/bm_test/bm_addr
v_markclus	ds	4			; текущий кластер при follow_chain
v_fatcache	ds	4			; id закэшированного FAT-сектора (fat_next_cached)
v_recovered	ds	4			; освобождено потерянных кластеров
v_fwsec		ds	4			; free_window: текущий FAT-сектор
v_fwclus	ds	4			; free_window: первый кластер текущего FAT-сектора
v_fwc		ds	4			; free_window: текущий рассматриваемый кластер
v_fw1		ds	4			; free_window: соответствующий сектор FAT1 (для записи)
fw_seccnt	dw	0			; FAT-секторов на окно (до 1024 для 131072) — нужно 16 бит
fw_dirty	db	0			; free_window: текущий FAT-сектор менялся -> записать
fw_count	db	0			; 1 = free_window только считает lost (deep check), FAT не трогает
v_lostbm	ds	4			; lost по bitmap-методу (накапливается счётными проходами deep check)
c128		db	128,0,0,0		; константа 128 (записей FAT в секторе)
c_window	db	WINDOW_CLUSTERS & 255, (WINDOW_CLUSTERS >> 8) & 255, (WINDOW_CLUSTERS >> 16) & 255, (WINDOW_CLUSTERS >> 24) & 255	; размер окна в кластерах (32-бит)
c_freesec	db	(WINDOW_CLUSTERS/128) & 255, ((WINDOW_CLUSTERS/128) >> 8) & 255, 0, 0	; FAT-секторов скана на окно
	ALIGN	512
fat_buf		ds	512			; буфер сектора FAT (кэш цепочки / зеркало)
cl_seccnt	db	0			; секторов в кластере осталось обработать (dir_walk)
q_head		dw	0			; 16-битная голова кольцевой очереди BFS
q_tail		dw	0			; 16-битный хвост кольцевой очереди BFS
q_overflow	db	0			; ставится при переполнении очереди -> ремонт НЕ должен освобождать
q_saved_pg3	db	0			; физическая W3 на время доступа к страничной очереди
	ALIGN	512
sector_buf	ds	512			; основной буфер сектора (BPB / каталог / FAT)

;---------------------------------------------------------------
; Окно отчёта (только рамка; содержимое рисуется через TXTPR -> txt_wnd)
;---------------------------------------------------------------
wc_win
	db	#81			; бит7=тень + стиль рамки 1 (младший ниббл 0..2; #84=стиль4 ломал рамку)
	db	0
	db	WCWIN_X,WCWIN_Y		; x_pos, y_pos (опущено на 2 текстовые строки)
	db	46,23			; x_size, y_size
	db	_blue << 4 | _bright_white
	db	0
	dw	0
	db	0
	db	0
	dw	txt_hdr
	dw	0
	dw	0			; wnd_txt пуст -> содержимое через TXTPR
txt_hdr	db	#0E, 9, " ChkDsk FAT32 "
txt_hdr_dev db	"?", ":", #5C, " ", 0	; пробел после метки устройства не даёт рамке визуально обрезать заголовок
; Скрытые диагностические поля оставлены для тестов, но после нуля в заголовок не попадают.
txt_hdr_pg db	"??", " w"		; panel page + фактическая scratch-page
txt_hdr_work db	"??", " "
txt_hdr_sig db	"? H4", 0		; N/Z/G/S = scratch family; H4 = build marker

; Показывается ПОКА сканируется FAT (чтобы ещё не вычисленные поля отчёта не
; мелькали пустыми). Заменяется на txt_wnd по завершении.
txt_scanning db	#0E, "Checking disk", #0D, #0D, #0D
	db	#0E, "Reading FAT...", #0D, #0D, #0D
	db	#0E
txt_scanbar ds	41, ' '
	db	#0D, #0D, #0D, #0D
	db	#0E, "please wait . . .", 0

; Заголовок центрирован (#0E); строки данных слева на колонке TXTPR (без #0E),
; чтобы 11-символьные числа с выравниванием вправо стояли в столбик.
txt_wnd	db	#0E, "Volume report", #0D, #0D
	db	" "
txt_space  db	"           "		; поле 11 знаков
	db	" KB total disk space", #0D
	db	" "
txt_dirbytes db	"           "
	db	" KB in "
txt_dircnt db	"       "		; поле 7 знаков (до 9999999)
	db	" directories", #0D
	db	" "
txt_filebytes db "           "
	db	" KB in "
txt_filecnt db	"       "		; поле 7 знаков (до 9999999)
	db	" user files", #0D
	db	" "
txt_avail  db	"           "
	db	" KB available on disk", #0D, #0D
	db	" "
txt_unit   db	"           "
	db	" bytes in each allocation unit", #0D
	db	" "
txt_units  db	"           "
	db	" total allocation units", #0D
	db	" "
txt_aunits db	"           "
	db	" available allocation units", #0D, #0D
	db	" "
txt_lost   db	"           "
	db	" lost allocation units", #0D
	db	" "
txt_fatmis db	"           "
	db	" backup-FAT mismatches", #0D
	db	" "
txt_orph   db	"           "
	db	" orphaned LFN entries", #0D
	db	" "
txt_fathdr  ds	41, ' '			; в рантайме: предупреждение о валидности заголовка FAT (пусто, если обе ок)
	db	#0D, #0D
	db	" "
txt_deepln  ds	41, ' '			; строка прогресса "<метка> NN% <бар>", потом "Cross-linked: N  Bad-size: M" (<= ширины окна)
	db	#0D
	db	" "
txt_recovln ds	41, ' '			; собирается в рантайме: "<N> allocation units recovered" или пусто
	db	#0D, #0D
	db	" "
txt_prompt  ds	41, ' '			; собирается: "ENTER=repair SPACE=deep ESC=exit" (только активные действия)
	db	0

wc_err					; окно ошибки (красное)
	db	#81+3
	db	0
	db	22,11
	db	36,5
	db	_red << 4 | _bright_white
	db	0
	dw	0
	db	0
	db	0
	dw	txt_ehdr
	dw	0
	dw	0			; wnd_txt патчится в рантайме (+16) под нужный текст ошибки
txt_ehdr db	#0E, 9, " ChkDsk error "
txt_ehdr_dev db "?", ":", #5C, " ", 0	; тот же аккуратный отступ в заголовке ошибки
; Скрытые диагностические поля сохранены для автоматических проверок.
txt_ehdr_pg db "??", " w"
txt_ehdr_work db "??", " "
txt_ehdr_sig db "? H4", 0
txt_e_read  db	#0D, #0E, "Disk read error", 0
txt_e_nofat db	#0D, #0E, "Not a FAT32 volume", 0
