;//////////////////////////////////////////////////////////////
;//  wc_dev.asm — чтение и запись секторов драйвером WC для устройства активной панели.
;//
;//  Драйвер дискового устройства WC — код, который распаковывается по адресу #3800, то есть
;//  в окно 0 (#0000-#3FFF). Драйверов четыре (семейства): Nemo IDE, SMUC IDE, SD на
;//  Z-Controller и SD на NeoGS. У каждой панели своя страница с драйвером и данными о
;//  её томе: PNLPG + панель[+27], обычно #F0 или #F1.
;//
;//  Плагин эту страницу не трогает: в ней работает сам WC. Вместо этого:
;//   1. Страница панели копируется в страницу плагина номер 2 (дальше — рабочая страница).
;//      В копии есть начало раздела, открытого панелью (ADDTOP): его надо прочитать сейчас,
;//      на следующем шаге оно пропадёт.
;//   2. Рабочая страница подключается в окно 0, и вызывается DOS_SWP — функция ядра WC,
;//      которая распаковывает по #3800 драйвер устройства с номером панель[+29] и вызывает
;//      его SELDEV: тот выбирает master или slave, первую или вторую карту SD. Полагаться
;//      на драйвер, который уже лежал в странице панели, нельзя: WC распаковывает его
;//      только при первом открытии панели (пока панель[+28]=0).
;//   3. Драйверу SD на Z-Controller возвращается способ адресации карты (BLKT): в только что
;//      распакованном драйвере там 0. Верное значение ядро хранит в SDBSF.
;//   4. Проверяется, что распаковался именно тот драйвер. По адресам первых двух входов видно
;//      семейство: Nemo, SMUC, SD на Z-Controller или NeoGS (wc_capture_driver). У первых трёх
;//      устройств по два, и какое из них выбрано, показывает другой байт драйвера: DRVRE —
;//      master или slave, операнд в CS_ON — первая или вторая карта (wc_kind_matches_panel).
;//      Не то — CF=1, диск не читается.
;//   5. У дисков IDE и у NeoGS вызывается DEVINI: драйвер IDE спрашивает диск, как к нему
;//      обращаться (LBA или CHS), служба NeoGS — какой адрес у карты.
;//
;//  Для тех, кто пишет эмулятор для проверок. Сам эмулятор не должен дописывать драйвер в
;//  рабочую страницу: на настоящей машине это делает DOS_SWP. Но и двух верных JP там
;//  мало: в странице открытой панели драйвер уже есть и вместе с нею копируется в рабочую.
;//  Поэтому эмулятор обязан отдельно помнить, вызвал ли плагин DOS_SWP, и без этого не
;//  давать читать диск. Иначе проверка пройдёт и там, где плагин DOS_SWP не вызвал.
;//
;//  Перед обменом выключается кэш окна 2 и проверяется, что DMA свободен (wc_bus_normalize).
;//////////////////////////////////////////////////////////////

WC_DRV_WORK_PAGE equ 2		; рабочая страница: страница плагина с копией драйвера

; Семейства драйверов (wc_driver_kind)
WC_KIND_NEMO	equ	0
WC_KIND_SDZC	equ	1
WC_KIND_NGS	equ	2
WC_KIND_SMUC	equ	3
WC_KIND_BAD	equ	#FF

;--- sd_init: приготовить драйвер устройства активной панели (шаги 1-5 из начала файла).
;    Вход: IX — структура панели. Вых: CF=1 — драйвера нет или диск не отвечает.
;    Начало раздела — в wc_mount_lba, если wc_mount_valid=1.
sd_init:
	di
	ld	(wc_panel_ix),ix
	xor	a
	ld	(wc_mount_valid),a	; начало раздела пока неизвестно: его даст страница панели
	dec	a : ld (wc_driver_kind),a	; WC_KIND_BAD
	ld	a,(WC_PG0)
	ld	(wc_saved_pg0),a
	ld	hl,(WC_FEP)
	ld	(wc_saved_fep_xpp),hl
	ld	hl,(WC_FEP2)
	ld	(wc_saved_fep2),hl
	ld	a,(ix+PANEL_DEV)
	ld	(wc_panel_dev),a	; номер устройства — для DOS_SWP
	call	wc_bus_normalize

	call	wc_clone_panel_driver
	jr	c,.try_saved
	call	wc_capture_mount_lba	; запомнить ADDTOP: DOS_SWP сотрёт переменные драйвера
	jr	c,.try_saved
	call	wc_install_family	; распаковать драйвер, вернуть BLKT карты SD
	jr	c,.try_saved
	call	wc_bus_normalize
	call	wc_capture_driver
	jr	c,.try_saved
	call	wc_kind_matches_panel	; тот ли это драйвер
	jr	nc,.ready

.try_saved
	; Claude - 2026-12-27 - begin
	; Вторая попытка: страница, которая была в окне 0 при запуске плагина. Годится, только если
	; это страница той же панели: в чужой — ADDTOP другого раздела, и ремонт попал бы в него.
	ld	ix,(wc_panel_ix)
	ld	a,WC_PNLPG
	add	a,(ix+PANEL_DRVPG)
	ld	hl,wc_saved_pg0
	cp	(hl)
	jr	nz,.driver_error
	call	wc_clone_saved_driver
	jr	c,.driver_error
	call	wc_capture_mount_lba
	; Claude - 2026-12-27 - end
	jr	c,.driver_error
	call	wc_install_family
	jr	c,.driver_error
	call	wc_bus_normalize
	call	wc_capture_driver
	jr	c,.driver_error
	call	wc_kind_matches_panel
	jr	c,.driver_error

.ready
	; Claude - 2026-12-27 - begin
	call	wc_init_ide		; DEVINI: у IDE — LBA или CHS, у NeoGS — адрес карты
	jr	c,.driver_error
	; Claude - 2026-12-27 - end
	call	wc_update_driver_diag
	call	wc_protect_panel
	ld	ix,(wc_panel_ix)
	ei
	or	a
	ret

.driver_error
	call	wc_update_driver_diag
	call	wc_protect_panel
	ld	ix,(wc_panel_ix)
	ei
	scf
	ret

;--- sd_read_sector: прочитать сектор номер DE:HL (DE — старшие 16 бит, HL — младшие) в буфер
;    IX, 512 байт. Номер — от начала диска. sd_try_read — то же, см. ниже.
;//  Claude - 2026-12-27 - begin
;//  Ошибка чтения обрывает работу плагина (io_failed): разбор прежнего содержимого
;//  буфера вместо каталога или FAT освободил бы живые кластеры. До показа главного
;//  окна зовут sd_try_read: CF=1 — сектор не прочитан.
sd_read_sector:
	call	sd_try_read
	ret	nc
	ld	hl,txt_e_read
	jp	io_failed

write_failed:
	ld	hl,txt_e_write
	jp	io_failed

;--- lba_far: CF=1, если сектора DE:HL (DE — старшие 16 бит) на диске нет. Команду за
;    концом диска IDE драйвер ждал бы вечно, номер от 2^28 потерял бы старшие биты, а
;    номер цилиндра от 65536 — тоже: обмен попал бы в другое место диска.
lba_far:
	push	hl
	push	bc
	ld	b,h
	ld	c,l
	ld	hl,(disk_last)
	or	a
	sbc	hl,bc
	ld	hl,(disk_last+2)
	sbc	hl,de
	pop	bc
	pop	hl
	ret

;--- wc_disk_size: disk_last по ответу IDENTIFY, который DEVINI оставил в буфере
;    драйвера (LOBU). Слово 49, бит 9 — диск с LBA, и размер — слова 60-61; иначе
;    это слова 1, 3 и 6: цилиндры, головки, секторы. Не больше 2^28 секторов.
;    CF=1 — диск без LBA не назвал размера или в геометрии 0.
WC_LOBU		equ	#3000
wc_disk_size:
	ld	hl,WC_LOBU+120
	ld	a,(WC_LOBU+99)
	and	2
	jr	nz,.known
	ld	hl,v_tmp2
	call	zero32
	ld	hl,(WC_LOBU+2)
	ld	(v_tmp2),hl
	ld	a,(WC_LOBU+6)
	call	.times
	ld	a,(WC_LOBU+12)
	call	.times
	ld	hl,v_tmp2
	call	is_zero32
	scf
	ret	z			; куда попадёт сектор, неизвестно
.known
	ld	de,disk_last
	ld	bc,4
	ldir
	ld	hl,disk_last
	call	dec32			; размер 0 у диска с LBA — неизвестен: станет #FFFFFFFF
	ld	a,(disk_last+3)
	cp	#10
	ccf
	ret	nc
	ld	hl,#FFFF
	ld	(disk_last),hl
	ld	h,#0F
	ld	(disk_last+2),hl
	or	a
	ret
.times	; v_tmp2 *= A
	ld	hl,v_tmp
	ld	de,v_tmp2
	call	copy32
	ld	b,a
	ex	de,hl
	call	zero32
	inc	b
	jr	.more
.add	ld	de,v_tmp
	call	add32
.more	djnz	.add
	ret

disk_last	dd	#FFFFFFFF	; номер последнего сектора диска. У карт SD он неизвестен, и предел
					;   здесь — только чтобы адрес не потерял старших битов
					;   (wc_init_ide): за концом карты откажет она сама. О её отказе
					;   драйвер Z-Controller скажет, а служба в NeoGS может и
					;   замолчать, и тогда плагин ждёт её без конца

sd_try_read:
	call	lba_far
	ret	c
;//  Claude - 2026-12-27 - end
	di
	push	hl
	push	de
	push	ix
	call	wc_select_driver
	jr	c,.driver_error
	call	wc_bus_normalize
	call	wc_ensure_driver
	jr	c,.driver_error
	pop	ix
	pop	de
	pop	hl
	xor	a
	ld	(WC_ABT),a
	call	WC_XPOZI
	call	wc_invalidate_sector_cache
	push	ix
	pop	hl
	ld	a,1
	call	WC_RDDSE
	call	wc_disk_error		; Claude - 2026-12-28: NZ — ошибка
	push	af
	call	wc_protect_panel
	pop	af
	ret	z			; CF=0
	scf
	ret
.driver_error
	pop	ix
	pop	de
	pop	hl
	call	wc_update_driver_diag
	call	wc_protect_panel
	scf
	ret

; Claude - 2026-12-28 - begin
;--- wc_disk_error: NZ, если последний обмен не удался. Драйвер SD на Z-Controller отказывает
;    без обмена (карта вынута), и в буфере остаётся прежний сектор: признак — ABT, как у
;    самого WC (SAFE_RDDSE). Драйвер IDE ошибки не видит, а диск при ней может отдать то, что
;    прочиталось: признак — бит ERR или DF в его регистре состояния. Драйвер NeoGS об ошибке
;    обмена не сообщает: нет ответа — он ждёт дальше.
wc_disk_error:
	ld	a,(WC_ABT)
	or	a
	ret	nz
	ld	a,(wc_driver_kind)
	ld	bc,#00F0		; CMD драйвера Nemo
	cp	WC_KIND_NEMO
	jr	z,.ide
	ld	bc,#FFBE		; CMD драйвера SMUC
	cp	WC_KIND_SMUC
	jr	z,.ide
	xor	a
	ret
.ide	; Пока диск занят, остальные биты не верны. После обмена драйвер и сам ждёт, когда он
	; освободится; а после ответа на IDENTIFY — только у диска без LBA (CHS_SETUP в IDE_CHS.INC).
	; Поэтому ждать приходится и здесь, но не без конца: диск мог пропасть
	ld	de,0
.busy	in	a,(c)
	bit	7,a
	jr	z,.ready
	ld	l,0
.pause	dec	l			; весь цикл — 4200 тактов: 65536 раз — 20 с при 14 МГц
	jr	nz,.pause
	dec	de
	ld	a,d
	or	e
	jr	nz,.busy
	inc	a			; NZ
	ret
.ready
	and	#21
	ret
; Claude - 2026-12-28 - end

;--- wc_invalidate_sector_cache: чтобы процессор увидел новый сектор, а не старый из кэша.
;    Вход: IX — буфер, 512 байт. Сохраняет все регистры.
;    DMA пишет в память сам, и кэш процессора об этом не узнаёт: в нём остаются прежние
;    байты. Запись процессором, даже того же самого байта, отмечает его слово в кэше
;    негодным. Кэш хранит память словами по 2 байта, поэтому хватает 256 записей. Байты в
;    буфере прежние: новыми их сделает драйвер, который вызывают следом. SMUC и Nemo без DMA
;    читают сектор процессором, им это не нужно, но и не мешает.
wc_invalidate_sector_cache:
	push	af
	push	bc
	push	hl
	push	ix
	pop	hl
	ld	b,0			; DJNZ с нуля — 256 повторов: 256 слов = 512 байт
.loop
	ld	a,(hl)
	ld	(hl),a
	inc	hl
	inc	hl
	djnz	.loop
	pop	hl
	pop	bc
	pop	af
	ret

;--- wc_capture_mount_lba: запомнить начало раздела, который WC открыл в этой панели.
;    В рабочей странице после копирования лежит не только код драйвера, но и его переменные.
;    Среди них ADDTOP — номер первого сектора раздела: любого из четырёх в MBR (разделы
;    внутри расширенного WC не открывает). Прочитать его нужно до DOS_SWP: тот распаковывает
;    драйвер заново и стирает переменные. ADDTOP=0 — тоже верное значение (superfloppy: том
;    без таблицы разделов), поэтому «известно» отмечает отдельный флаг wc_mount_valid.
;    Судить приходится по байту PANEL_INIT, а он говорит только, что драйвер панели выбран:
;    открылся ли раздел, по нему не узнать. Если нет, в ADDTOP — то, что было там сразу после
;    распаковки, или начало последнего раздела, который WC пробовал. Вреда от этого не
;    будет: загрузочный сектор и таблицу разделов плагин проверяет сам. А что драйвер и его
;    переменные на странице — от диска именно этой панели, следит WC: меняя номер устройства, он
;    обнуляет PANEL_INIT, а 1 ставит только перед самой распаковкой нового драйвера (DRACT в
;    MD20.ASM).
wc_capture_mount_lba:
	call	wc_select_driver	; рабочую страницу — в окно 0
	ret	c
	ld	ix,(wc_panel_ix)
	ld	a,(ix+PANEL_INIT)	; 0 — у панели ещё нет драйвера, ADDTOP неверен
	or	a
	jr	z,.not_mounted
	ld	hl,(WC_ADDTOP)
	ld	(wc_mount_lba),hl
	ld	hl,(WC_ADDTOP+2)
	ld	(wc_mount_lba+2),hl
	ld	a,1
	ld	(wc_mount_valid),a
.not_mounted
	call	wc_protect_panel
	or	a
	ret

;--- sd_write_sector: записать сектор номер DE:HL из буфера IX (не verify_buf: туда сектор
;    читается обратно)
;//  Claude - 2026-12-27 - begin
;//  Удалась ли запись, узнаётся двумя путями. Сначала — что говорят сами драйвер и диск
;//  (wc_disk_error): драйвер SD на Z-Controller отказывает явно, у диска IDE есть регистр
;//  состояния, а драйвер NeoGS молчит. Но сектор
;//  может и молча не записаться, поэтому потом он читается обратно и сверяется. Неудача на
;//  любом из этих шагов (или пропал драйвер) — переход на write_failed, «Disk write error»:
;//  ремонт обрывается, остальное на диск не пишется. А перед самой первой записью ремонта
;//  same_disk проверяет, тот ли это диск. Не тот или не читается — «Disk read error»
;//  (io_failed): на диск ещё ничего не записано.
sd_write_sector:
	; Первая запись ремонта: тот ли ещё диск в приводе? Каталоги перед ней читались долго
	ld	a,(disk_sure)
	or	a
	jr	nz,.sure
	inc	a
	ld	(disk_sure),a
	push	hl
	push	de
	push	ix
	call	same_disk
	pop	ix
	pop	de
	pop	hl
.sure	call	lba_far
	jp	c,write_failed
	di
	push	hl
	push	de
	push	ix
	call	wc_select_driver
	jp	c,write_failed
	call	wc_bus_normalize
	call	wc_ensure_driver
	jp	c,write_failed
	pop	ix
	pop	de
	pop	hl
	push	hl
	push	de
	push	ix
	xor	a
	ld	(WC_ABT),a
	call	WC_XPOZI
	ld	a,3			; Claude - 2026-12-29: теперь WC при выходе перечитает панели. Удалась ли
	ld	(exit_code),a		;   запись, неважно: и после отказа сектор мог измениться
	push	ix
	pop	hl
	ld	a,1
	call	WC_SDDSE
	call	wc_disk_error
	push	af
	call	wc_protect_panel
	pop	af
	jp	nz,write_failed
	pop	ix
	pop	de
	pop	hl
	push	ix
	ld	ix,verify_buf
	call	sd_try_read
	pop	ix
	jp	c,write_failed
	push	ix
	pop	de
	ld	hl,verify_buf
	call	same512
	jp	nz,write_failed
	ret				; CF=0
;//  Claude - 2026-12-27 - end

; Claude - 2026-12-28 - begin
;--- same512: Z, если секторы HL и DE одинаковы. CF сбрасывает.
same512:
	ld	bc,512
	or	a
.next	ld	a,(de)
	inc	de
	cpi
	ret	nz
	jp	pe,.next
	ret

;--- boot_keep: запомнить загрузочный сектор тома из sector_buf в рабочей странице драйвера,
;    в LOBU2: это буфер ядра WC, драйвер им не пользуется. CF=1 — страница не подключилась.
;    boot_same: NZ, если в verify_buf другой сектор (или не подключилась страница).
WC_LOBU2	equ	#3400
boot_keep:
	di
	call	wc_select_driver
	jr	c,boot_same.back
	ld	hl,sector_buf
	ld	de,WC_LOBU2
	ld	bc,512
	ldir
	jr	boot_same.back
boot_same:
	di
	call	wc_select_driver
	jr	c,.back			; там NZ
	ld	hl,verify_buf
	ld	de,WC_LOBU2
	call	same512
.back	push	af
	call	wc_protect_panel
	pop	af
	ei
	ret
; Claude - 2026-12-28 - end

;--- wc_restore_panel: перед выходом из плагина вернуть в окно 0 страницу, которая была там при
;    запуске, и обычный для WC режим окна: ОЗУ, запись разрешена
wc_restore_panel:
	di
	call	wc_restore_saved_w0
	ld	ix,(wc_panel_ix)
	ei
	ret

;--- wc_select_driver: подключить рабочую страницу в окно 0, с разрешённой записью.
;    Вых: CF=1 — подключилась не та страница. Вызывать после DI.
wc_select_driver:
	ld	a,WC_DRV_WORK_PAGE
	call	MNG0_PL
	ld	a,(WC_PG0)
	ld	(wc_driver_pg),a
	ld	b,a
	ld	a,(WC_PG2)		; в окне 2 — страница 0 плагина, этот код
	add	a,WC_DRV_WORK_PAGE
	cp	b			; страницы плагина идут подряд: та ли подключилась?
	jr	nz,.bad
	ld	bc,#21AF		; порт MemConfig: что стоит в окне 0
	ld	a,%00001110		; ОЗУ, страница из порта #10AF, запись разрешена
	out	(c),a
	or	a
	ret
.bad
	scf
	ret

;--- wc_install_family: распаковать в рабочую страницу драйвер устройства wc_panel_dev.
;    DOS_SWP (#401B) — функция ядра WC из окна 1 (#4000-#7FFF): распаковывает драйвер по
;    адресу #3800, то есть в то, что сейчас в окне 0, и вызывает его SELDEV. Поэтому сперва
;    туда ставится рабочая страница: страница панели остаётся как была.
;    Вых: CF=1 — рабочая страница не подключилась.
wc_install_family:
	call	wc_select_driver
	ret	c
	ld	a,(wc_panel_dev)
	call	WC_DOS_SWP
	di				; SELDEV драйвера NeoGS разрешает прерывания: ждёт кадра
	call	wc_restore_sd_blkt
	ret

;--- wc_restore_sd_blkt: вернуть драйверу SD на Z-Controller способ адресации карты.
;    BLKT (#38D4) не 0 — карте передаётся номер сектора (SDHC, SDXC), 0 — номер байта, то
;    есть сектор * 512 (старые карты до 2 ГБ). В только что распакованном драйвере там 0.
;    Способ WC узнал при инициализации карты и хранит в SDBSF (первая карта) и в следующем
;    байте (вторая). У драйверов IDE по адресу #38D4 другая переменная — DRVRE, выбор
;    master или slave: её уже записал SELDEV, поэтому остальные устройства не трогаем.
;    Вых: CF=0.
wc_restore_sd_blkt:
	ld	a,(wc_panel_dev)
	cp	WC_DEV_SDZC
	jr	z,.sd1
	cp	WC_DEV_SD2ZC
	jr	z,.sd2
.not_sd
	or	a			; CF=0
	ret
.sd2
	ld	a,(WC_SDBSF+1)		; вторая карта, #6016
	ld	(WC_BLKT),a
	or	a			; CF=0
	ret
.sd1
	ld	a,(WC_SDBSF)		; первая карта, #6015
	ld	(WC_BLKT),a
	or	a			; CF=0
	ret

;--- wc_init_ide: начать работу с устройством (DEVINI драйвера, #3803) и узнать размер диска.
;//  Claude - 2026-12-27 - begin
;//  DOS_SWP распаковал драйвер заново, и о диске тот ещё ничего не знает. К старым дискам
;//  IDE обращаются не по номеру сектора (LBA), а по цилиндру, головке и сектору (CHS).
;//  Драйвер WC Improved узнаёт такой диск только в DEVINI: читает его описание (команда
;//  IDENTIFY), задаёт диску геометрию и запоминает её у себя, в рабочей странице. Без
;//  этого вызова он читал бы такой диск по LBA: не те секторы или вечное ожидание
;//  готовности данных (DRQ). Драйвер без CHS в DEVINI лишь проверяет, есть ли диск,
;//  драйвер NeoGS — отвечает ли карта.
;//  Вызывать после wc_kind_matches_panel: у диска без LBA DEVINI снимает бит 6 в DRVRE
;//  (#38D4), и сверка с #E0/#F0 больше не сошлась бы.
;//  Вход: рабочая страница в окне 0. Вых: CF=1 — диска нет или его геометрия не годится.
wc_init_ide:
	ld	hl,#FFFF		; Claude - 2026-12-28: с прошлого запуска остался
	ld	(disk_last),hl		;   предел другого диска
	ld	(disk_last+2),hl
	ld	a,(wc_driver_kind)
	cp	WC_KIND_NEMO
	jr	z,.init
	cp	WC_KIND_SMUC
	jr	z,.init
	; SD на Z-Controller: карту инициализировал WC, её режим — уже в BLKT
	xor	WC_KIND_SDZC
	jr	nz,.ngs
	ld	a,(WC_BLKT)
	or	a
	ret	nz
	ld	hl,#007F		; Claude - 2026-12-28: карте нужен адрес в байтах, а в
	ld	(disk_last+2),hl	;   32 бита помещаются только первые 4 ГБ
	ret
.init
	xor	a
	ld	(WC_ABT),a		; признак мог остаться от прежнего обмена
	call	WC_DRVINI		; Z — диск готов
	di				; DEVINI разрешает прерывания: ждёт диска по кадрам
	jr	nz,.bad
	call	wc_disk_error
	jr	nz,.bad
	jp	wc_disk_size		; пока в буфере драйвера ответ IDENTIFY
; Claude - 2026-12-28 - begin
.ngs	; DOS_SWP загрузил в NeoGS новую службу SD: какой у карты адрес, в секторах или в
	; байтах, та узнаёт только по этой команде. NZ — служба не запустилась или ответила, что
	; карты нет: читать нельзя, обмен ждал бы вечно. Если же запущенная служба не примет и
	; саму команду, вечно ждать будет драйвер: предела у него нет
	call	WC_DRVINI
	di
	ret	z
; Claude - 2026-12-28 - end
.bad
	scf
	ret
;//  Claude - 2026-12-27 - end

;--- wc_clone_panel_driver: скопировать в рабочую страницу страницу драйвера активной панели.
;    Её номер — PNLPG + панель[+27], так же считает его и сам WC. Вых: CF=1 — не вышло.
wc_clone_panel_driver:
	ld	ix,(wc_panel_ix)
	ld	a,WC_PNLPG
	add	a,(ix+PANEL_DRVPG)
	jr	wc_clone_page_a

;--- wc_clone_saved_driver: то же, но страницу, которая была в окне 0 при запуске плагина
wc_clone_saved_driver:
	ld	a,(wc_saved_pg0)

;--- wc_clone_page_a: скопировать физическую страницу A (через окно 0, она только читается) в
;    рабочую (через окно 3). Вых: CF=1 — рабочая страница не подключилась.
wc_clone_page_a:
	ld	(wc_clone_src),a
	ld	a,(WC_PG3)
	ld	(wc_prev_pg3),a
	ld	a,(wc_clone_src)
	ld	(WC_PG0),a
	ld	bc,WC_PW0
	out	(c),a
	ld	bc,#21AF
	ld	a,%00001110
	out	(c),a

	ld	a,WC_DRV_WORK_PAGE
	call	MNGC_PL
	ld	a,(WC_PG3)
	ld	(wc_driver_pg),a
	ld	b,a
	ld	a,(WC_PG2)
	add	a,WC_DRV_WORK_PAGE
	cp	b
	jr	nz,.bad

	ld	hl,#0000
	ld	de,#C000
	ld	bc,#4000
	ldir
	xor	a
	jr	.finish
.bad
	scf
.finish
	push	af
	ld	a,(wc_prev_pg3)
	ld	(WC_PG3),a
	ld	bc,WC_PW3
	out	(c),a
	call	wc_protect_panel
	pop	af
	ret

;--- wc_capture_driver: узнать по первым двум входам драйвера, какой это драйвер.
;    Драйвер начинается с таблицы переходов: JP SELDEV, JP DEVINI... Адреса в них у каждого
;    драйвера свои — по ним (wc_sig1, wc_sig2) его и узнаём. Вых: wc_driver_kind — семейство;
;    CF=1 — переходов там нет или такого драйвера нет в таблице.
wc_capture_driver:
	ld	a,(WC_DRVR)
	cp	#C3
	jr	nz,.bad
	ld	a,(WC_DRVR+3)
	cp	#C3
	jr	nz,.bad
	ld	hl,(WC_DRVR+1)
	ld	(wc_sig1),hl
	ld	hl,(WC_DRVR+4)
	ld	(wc_sig2),hl

	; Claude - 2026-12-27 - begin
	ld	hl,wc_sig_table
.next
	ld	a,(hl)			; семейство строки таблицы
	cp	WC_KIND_BAD
	jr	z,.bad
	ld	c,a
	inc	hl
	ld	de,wc_sig1		; четыре байта: wc_sig1, wc_sig2
	ld	b,4
.compare
	ld	a,(de)
	cp	(hl)
	jr	nz,.skip
	inc	de
	inc	hl
	djnz	.compare
	ld	a,c
	ld	(wc_driver_kind),a
	or	a
	ret
.skip
	inc	hl			; к следующей строке: B — сколько байт осталось
	djnz	.skip
	jr	.next
.bad
	scf
	ret

;--- Семейство драйвера и адреса, куда ведут его первые два перехода (SELDEV, DEVINI)
wc_sig_table:
	db	WC_KIND_NEMO : dw #39C8,#39E3
	db	WC_KIND_SMUC : dw #39C8,#39EA
	db	WC_KIND_SDZC : dw #3C7A,#3A7C
	db	WC_KIND_NGS  : dw #38F1,#38E4
	; WC Improved с v1.11i-2026-11-18 по v1.11i-2026-12-13: в драйверах IDE с CHS эти
	; процедуры были на 7 байт дальше
	db	WC_KIND_NEMO : dw #39CF,#39EA
	db	WC_KIND_SMUC : dw #39CF,#39F1
	db	WC_KIND_BAD
	; Claude - 2026-12-27 - end

;--- wc_kind_matches_panel: тот ли драйвер распакован, что нужен устройству панели, и то ли
;    устройство он выбрал: master или slave, первую карту или вторую. Вых: CF=1 — нет:
;    читать и тем более писать таким драйвером нельзя.
wc_kind_matches_panel:
	ld	a,(wc_panel_dev)
	cp	7
	ccf
	ret	c			; такого устройства нет
	ld	e,a
	ld	d,0
	ld	hl,.kinds
	add	hl,de
	ld	b,(hl)			; семейство устройства панели
	ld	a,(wc_driver_kind)
	cp	b
	jr	nz,.bad
	cp	WC_KIND_NEMO
	jr	z,.ide_state
	cp	WC_KIND_SMUC
	jr	z,.ide_state
	cp	WC_KIND_SDZC
	jr	z,.zc_state
	or	a
	ret
.kinds	db	WC_KIND_NEMO,WC_KIND_SDZC,WC_KIND_NGS,WC_KIND_SMUC,WC_KIND_SMUC,WC_KIND_NEMO,WC_KIND_SDZC

.ide_state
	ld	a,(wc_panel_dev)
	cp	4
	jr	z,.ide_second
	cp	5
	ld	b,#E0
	jr	nz,.ide_check
.ide_second
	ld	b,#F0
.ide_check
	ld	a,(WC_BLKT)		; #38D4: у Nemo и SMUC это DRVRE: #E0 — master, #F0 — slave
	cp	b
	jr	z,.ok
	jr	.bad

.zc_state
	ld	a,(wc_panel_dev)
	cp	6
	ld	b,%00000001
	jr	nz,.zc_check
	ld	b,%00001011
.zc_check
	ld	a,(#3B39)		; операнд команды LD A,n в CS_ON драйвера SD: какую карту выбрать
	cp	b
	jr	z,.ok
.bad
	scf
	ret
.ok
	or	a
	ret

;--- wc_ensure_driver: в рабочей странице всё ещё тот драйвер, что узнал wc_capture_driver?
;    Проверяется перед каждым обменом. Вых: CF=1 — нет.
wc_ensure_driver:
	ld	a,(WC_DRVR)
	cp	#C3
	jr	nz,.bad
	ld	a,(WC_DRVR+3)
	cp	#C3
	jr	nz,.bad
	ld	hl,(wc_sig1)
	ld	de,(WC_DRVR+1)
	or	a
	sbc	hl,de
	jr	nz,.bad
	ld	hl,(wc_sig2)
	ld	de,(WC_DRVR+4)
	or	a
	sbc	hl,de
	jr	nz,.bad
	or	a
	ret
.bad
	scf
	ret

;--- wc_bus_normalize: перед обменом выключить кэш окна 2 (в нём наши буферы секторов) и
;    дождаться конца прежней передачи DMA. Порты диска здесь не трогаются: ими владеет
;    драйвер. Сохраняет все регистры.
wc_bus_normalize:
	push	af
	push	bc
	ld	bc,WC_CACHE_CFG
	ld	a,WC_CACHE_WC
	out	(c),a
	ld	bc,WC_DMA_STATUS
.dma_wait
	in	a,(c)
	bit	7,a
	jr	nz,.dma_wait
	ld	b,8
.dma_tail
	djnz	.dma_tail
	pop	bc
	pop	af
	ret

;--- wc_update_driver_diag: для отладки записать номер рабочей страницы и букву семейства
;    в поля txt_hdr_work, txt_ehdr_work и txt_hdr_sig, txt_ehdr_sig. Они лежат за нулём, которым
;    кончается заголовок окна, поэтому на экран не попадают
wc_update_driver_diag:
	ld	a,(wc_driver_pg)
	ld	de,txt_hdr_work
	call	store_hex8
	ld	a,(wc_driver_pg)
	ld	de,txt_ehdr_work
	call	store_hex8
	ld	a,(wc_driver_kind)
	cp	WC_KIND_NEMO
	ld	b,'N'
	jr	z,.store
	cp	WC_KIND_SDZC
	ld	b,'Z'
	jr	z,.store
	cp	WC_KIND_NGS
	ld	b,'G'
	jr	z,.store
	cp	WC_KIND_SMUC
	ld	b,'S'
	jr	z,.store
	ld	b,'!'
.store
	ld	a,b
	ld	(txt_hdr_sig),a
	ld	(txt_ehdr_sig),a
	ret

;--- wc_protect_panel: между обменами держать в окне 0 ПЗУ: случайная запись туда не попортит
;    ни рабочую страницу, ни страницу панели. Для WC в WC_PG0 остаётся прежний номер.
;    Портит A, BC и флаги.
wc_protect_panel:
	ld	bc,#21AF
	ld	a,%00000001
	out	(c),a
	ld	a,(wc_saved_pg0)
	ld	(WC_PG0),a
	ld	bc,WC_PW0
	xor	a
	out	(c),a
	ret

;--- wc_restore_saved_w0: вернуть страницу, бывшую в окне 0 при запуске, и переменные ядра WC
;    о страницах: их могли сменить вызовы ядра. Порт MemConfig (#21AF) прочитать нельзя,
;    поэтому в него пишется то, что держит там WC: #0E
wc_restore_saved_w0:
	ld	hl,(wc_saved_fep_xpp)
	ld	(WC_FEP),hl
	ld	hl,(wc_saved_fep2)
	ld	(WC_FEP2),hl
	ld	a,(wc_saved_pg0)
	ld	(WC_PG0),a
	ld	bc,WC_PW0
	out	(c),a
	ld	bc,#21AF
	ld	a,%00001110
	out	(c),a
	ret

wc_panel_ix		dw	0	; структура активной панели
wc_panel_dev		db	0	; номер устройства панели (0-6)
wc_driver_pg		db	0	; физический номер рабочей страницы
wc_driver_kind		db	WC_KIND_BAD	; какой драйвер в ней: WC_KIND_...
wc_sig1			dw	0	; wc_sig1 и wc_sig2 — подряд: wc_capture_driver сверяет их вместе
wc_sig2			dw	0
wc_clone_src		db	0	; wc_clone_page_a: откуда копируем
wc_saved_pg0		db	0	; страница окна 0 при запуске плагина
wc_saved_fep_xpp	dw	0	; WC_FEP и WC_XPP при запуске
wc_saved_fep2		dw	0	; WC_FEP2 при запуске
wc_prev_pg3		db	0	; wc_clone_page_a: страница окна 3 до копирования
wc_mount_lba		ds	4	; первый сектор раздела, открытого в панели (ADDTOP)
wc_mount_valid		db	0	; 1 — у панели есть драйвер, wc_mount_lba — из него (может быть и 0)
