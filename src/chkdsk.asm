;//////////////////////////////////////////////////////////////
;//  chkdsk.asm — плагин ChkDsk FAT32 для Wild Commander (TS-Conf).
;//
;//  Основной код: проверка тома (размеры из BPB, свободные кластеры, сверка копий FAT)
;//  и ремонт (потерянные кластеры, копия FAT, её заголовок, неверные размеры файлов —
;//  bad-size, перекрёстные ссылки — cross-link). Какие бывают ошибки и как они
;//  исправляются, описано в учебнике docs/TS-Conf_дисковая_подсистема_и_плагины_WC.md (§5).
;//
;//  Окно одно. Рамка рисуется дважды: перед сканом и перед отчётом (PRWOW
;//  стирает экран скана). Текст внутри выводит TXTPR, всегда с одного места, и новые числа
;//  отчёта ложатся поверх прежних. Мимо TXTPR идёт только полоса первого скана: ради одной
;//  строки fat_progress пишет знаки прямо в память экрана. Первый байт кода — начало
;//  PLUGIN: WC вызывает плагин по адресу #8000.
;//////////////////////////////////////////////////////////////

CONTENT_POS	equ	#0101		; где в окне начинается текст (Y,X). Считается от угла окна:
					;   его место на экране TXTPR прибавит сам
WCWIN_X		equ	16		; место окна: только пока center_window его не пересчитает
WCWIN_Y		equ	4		; то же
SCAN_BAR_D	equ	7		; где полоса первого скана: строка и столбец от угла окна.
					;   Текст начинается со строки 1, полоса — его седьмая строка
SCAN_BAR_E	equ	2		; #0E центрирует 41 знак в окне шириной 46: (46-41)/2.
					;   Адрес на экране — v_scanbar_addr, см. center_window

PLUGIN:
	; Claude - 2026-12-28: WC держит плагин в памяти и вызывает снова, а в прошлый раз он
	; мог кончиться где угодно (io_failed) — переменные с нуля
	ld	hl,vars : ld de,vars + 1 : ld bc,vars_e - vars - 1
	ld	(hl),0 : ldir
	ld	(main_sp),sp		; Claude - 2026-12-27: сюда вернёт io_failed
	push	ix
	ld	a,#01			; отключить обновление времени на TXT-экране на время плагина
	call	INT_PL
	pop	ix
	call	center_window		; посчитать x_pos/y_pos окна под текущий текстовый режим WC
	call	init_titles		; показать в заголовке устройство активной панели (IX+29)
	di				; пока драйвер диска в окне 0, прерываний быть не должно.
					;   Драйверы IDE и NeoGS при запуске разрешают их сами:
					;   ждут кадров. После их запуска — снова DI (wc_dev.asm)
	call	sd_init			; приготовить драйвер устройства активной панели
	jp	c,.err_read

	; --- основной путь: BPB того раздела, который открыт в активной панели WC (или который она
	;     открывала последним: удалось ли, здесь не видно) ---
	; BPB (BIOS Parameter Block) — описание тома в его загрузочном секторе. Начало раздела
	; (ADDTOP) взято со страницы драйвера панели (wc_capture_mount_lba). Искать первый раздел
	; FAT32 самим нельзя: на диске их может быть несколько, а проверить надо тот, который
	; пользователь видит в панели.
	ld	a,(wc_mount_valid)
	or	a
	jr	z,.scan_mbr
	ld	de,wc_mount_lba
.read_bpb
	ld	hl,part_lba : call copy32
	ld	hl,(part_lba+0)
	ld	de,(part_lba+2)
	ld	ix,sector_buf
	call	sd_try_read
	jp	c,.err_read
	jr	.bpb_ready

	; --- запасной путь: драйвер панели ещё не ставился (PANEL_INIT = 0), и начало раздела взять
	;     неоткуда — найти первый FAT32 в MBR (секторе 0) ---
.scan_mbr
	ld	hl,0
	ld	de,0
	ld	ix,sector_buf
	call	sd_try_read
	jp	c,.err_read

	; Claude - 2026-12-28: загрузчик тома от сектора 0 — не таблица
	ld	hl,(sector_buf+11) : ld de,512 : or a : sbc hl,de
	ld	a,0 : call z,no_table		; part_lba пока 0 (его обнулил PLUGIN): том от сектора 0
	or	a : jr nz,.bpb_ready
	ld	ix,sector_buf+446
	ld	b,4
.pscan
	ld	a,(ix+4)
	cp	#0B			; тип раздела 0x0B = FAT32 (CHS)
	jr	z,.haslen
	cp	#0C			; тип 0x0C = FAT32 (LBA)
	jr	nz,.nopart
.haslen	call	part_limit.sized
	jr	nz,.havepart		; запись нулевой длины — пустая
.nopart	ld	de,16
	add	ix,de
	djnz	.pscan
	jr	.bpb_ready		; раздела FAT32 нет. Может быть, том занимает весь диск
					;   (superfloppy) и в секторе 0 — его BPB: сейчас проверим

.havepart
	push	ix : pop hl
	ld	de,8 : add hl,de : ex de,hl	; начальный LBA раздела (из записи MBR)
	jr	.read_bpb		; прочитать BPB по началу раздела

.bpb_ready
	; --- проверить, что это похоже на BPB FAT32 ---
	ld	a,(sector_buf+12) : cp 2  : jp nz,.err_nofat	; байт/сектор: старший = 2 -> 512
	ld	a,(sector_buf+11)				;   и младший = 0
	ld	hl,(sector_buf+17) : or h : or l		; RootEntCnt и
	ld	hl,(sector_buf+22) : or h : or l		;   FATSz16 = 0 (для FAT32)
	jp	nz,.err_nofat
	; Поля, которые ниже участвуют в циклах/делении, обязаны быть ненулевыми.
	ld	a,(sector_buf+13) : or a : jp z,.err_nofat
	ld	b,a : dec a : and b : jp nz,.err_nofat	; SecPerClus — степень двойки 1..128
	ld	a,(sector_buf+14) : ld hl,sector_buf+15 : or (hl) : jp z,.err_nofat	; RsvdSecCnt
	ld	a,(sector_buf+16) : or a : jp z,.err_nofat				; NumFATs
	cp	3 : jp nc,.err_nofat						; ремонт безопасно поддерживает 1 или 2 FAT
	ld	hl,sector_buf+36 : call is_zero32 : jp z,.err_nofat		; FATSz32
	; FATSz32 — меньше 2^24 секторов (8 ГБ): тогда суммы ниже заведомо помещаются в 32 бита.
	; Записям самого большого тома хватает 1 ГБ; области FAT разрешено быть и длиннее. Её
	; лишние секторы при подсчёте кластеров пропускаются (count_fat), а при сверке двух копий
	; и переписывании одной поверх другой читаются вместе со всеми (fat_pass)
	ld	a,(sector_buf+39) : or a : jp nz,.err_nofat
	ld	hl,sector_buf+32 : call is_zero32 : jp z,.err_nofat		; TotSec32
	call	one_size : jp nz,.err_nofat
	ei

	call	boot_keep : jp c,.err_read	; по этому сектору same_disk узнает, что диск не сменили
	; --- скопировать поля BPB в 32-битные переменные (их старшие байты обнулил PLUGIN) ---
	ld	hl,sector_buf+36 : ld de,v_fatsz    : ld bc,4 : ldir	; размер FAT в секторах (FATSz32)
	ld	hl,sector_buf+32 : ld de,v_totsec   : ld bc,4 : ldir	; всего секторов на томе
	ld	hl,sector_buf+44 : ld de,v_rootclus : ld bc,4 : ldir	; кластер корневого каталога
	ld	a,(sector_buf+13) : ld (v_spc),a			; секторов на кластер (SPC)
	ld	a,(sector_buf+16) : ld (v_numfats),a			; число таблиц FAT
	ld	a,(sector_buf+21) : ld (v_media),a			; media-дескриптор BPB: #F0 — сменный
									;   носитель, #F8 — диск (учебник §2.4)
	ld	a,(sector_buf+14) : ld (v_resv+0),a			; зарезервированных секторов (до FAT)
	ld	a,(sector_buf+15) : ld (v_resv+1),a

	; --- ExtFlags: при бите 7 = 1 системы ведут только одну FAT, её номер — в младших 4 битах. ---
	; Читать и чинить тогда можно лишь её: другая копия вправе отличаться.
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
	ld	a,(sector_buf+16) : ld b,a			; число копий FAT: 1 или 2
.faloop	ld	hl,v_firstdata : ld de,v_fatsz : call add32		; + размер FAT за каждую копию
	djnz	.faloop
	ld	hl,v_firstdata : ld de,v_resv : call add32		; + зарезервированные

	; --- dataSectors = totSec - firstData (число секторов области данных) ---
	ld	hl,v_datasec : ld de,v_totsec    : call copy32
	ld	hl,v_datasec : ld de,v_firstdata : call sub32
	jp	c,.err_nofat					; служебные области не помещаются в TotSec32
	call	is_zero32 : jp z,.err_nofat

	; --- clusterSize = secPerClus << 9 (размер кластера в байтах) ---
	ld	a,(sector_buf+13) : ld (v_clussize),a
	ld	b,9
.csl	ld	hl,v_clussize : call shl32_1 : djnz .csl		; *512

	; --- totalAllocUnits = dataSectors >> log2(secPerClus) (всего кластеров) ---
	ld	hl,v_allocunits : ld de,v_datasec : call copy32
	ld	a,(sector_buf+13) : ld c,0			; вычислить log2(SPC)
.l2	cp	2 : jr c,.l2d
	srl	a : inc c : jr .l2
.l2d	ld	a,c
	ld	(v_log2spc),a					; запомнить log2(SPC)
	or	a : jr z,.aud
	ld	b,c
.aul	ld	hl,v_allocunits : call shr32_1 : djnz .aul	; кластеров = секторов данных / SPC (сдвигами)
.aud
	; Claude - 2026-12-27 - begin
	; Номера кластеров от #0FFFFFF7 — служебные: пометки BAD и конца цепочки. Кластеров с
	; ними не бывает, и том, где их столько, — не FAT32
	ld	hl,v_tmp : ld de,c_maxclus : call copy32
	ld	hl,v_tmp : ld de,v_allocunits : call sub32
	jp	c,.err_nofat
	; Кластеров не больше, чем записей в FAT (FATSz32*128 - 2): хвост тома без
	; записей FAT не читается и не считается потерянным. Сразу за FAT лежит вторая FAT или
	; данные: прочесть такой сектор можно, но записей FAT в нём нет, и искать их там нельзя.
	; Помещается ли том на диске — другой вопрос, о нём part_limit и lba_far.
	ld	hl,v_tmp2 : ld de,v_fatsz : call copy32
	ld	b,7
.capsh	ld	hl,v_tmp2 : call shl32_1 : djnz .capsh
	ld	hl,v_tmp2 : ld de,c2 : call sub32
	ld	hl,v_tmp : ld de,v_tmp2 : call copy32
	ld	hl,v_tmp : ld de,v_allocunits : call sub32
	jr	nc,.capok
	ld	hl,v_allocunits : ld de,v_tmp2 : call copy32
	ld	a,4 : ld (fat_short),a			; начало данных посчитано по той же FATSz32
.capok
	; Корень обязан быть кластером тома, у которого есть запись в FAT (кластеры без записей уже
	; отброшены): без корня дерево пусто, и весь диск показался бы потерянным.
	ld	hl,v_tmp : ld de,v_rootclus : call copy32
	call	tmpclus_valid
	jp	c,.err_nofat
	; Claude - 2026-12-27 - end
	; Claude - 2026-12-27 - begin
	ld	hl,v_tmp : ld de,part_lba : call copy32
	ld	hl,v_tmp : ld de,v_totsec : call add32
	jr	nc,.end_ok
	call	is_zero32 : jp nz,.err_nofat	; последний сектор тома — дальше 2^32 - 1
.end_ok
	call	boot_copy
	jp	c,.err_read
	call	part_limit			; том не длиннее своего раздела?
	jp	c,.err_read
	ld	a,(vol_over) : or a : jr nz,.checked
	ld	a,(boot_bad) : or a : jr nz,.over
	ld	a,(fat_short)
.over	ld	(vol_over),a
.checked
	; Claude - 2026-12-27 - end
	; --- занести геометрию в отчёт и показать окно ---
	ld	hl,v_totspace   : ld de,v_allocunits : call clus_kb	; целыми кластерами, как и свободное место
	ld	hl,v_totspace   : ld de,txt_space : ld b,11 : call fmt_dec32
	ld	hl,v_clussize   : ld de,txt_unit  : ld b,11 : call fmt_dec32
	ld	hl,v_allocunits : ld de,txt_units : ld b,11 : call fmt_dec32

	; Начало FAT, которую будем читать. Если обе копии ведутся (mirror_on=1), это FAT0, а при
	; бите 7 в ExtFlags может быть и FAT1. v_fat0start нужен отдельно: от него считается вторая копия.
	ld	hl,v_fat0start : ld de,part_lba     : call copy32
	ld	hl,v_fat0start : ld de,v_resv       : call add32
	ld	hl,v_fatstart  : ld de,v_fat0start  : call copy32
	ld	a,(v_activefat) : or a				; 0 или 1
	ld	hl,v_fatstart : ld de,v_fatsz : call nz,add32

	ld	ix,wc_win : call PRWOW		; нарисовать окно: рамку и пустое поле
	call	draw_scanning			; "Reading FAT..." и процентный прогресс во время скана
	; Claude - 2026-12-27 - begin
	; Заголовок FAT — первые две её записи, FAT[0] и FAT[1]: они не о кластерах. Прочие записи
	; того же сектора — обычные, о них судит deep check. Заголовки читаются до скана: если цел
	; только у FAT1 или ремонт не дописал FAT0, том читается по FAT1, и отчёт с самого начала
	; описывает её.
	; Он предварительный: по которой чинить, решит deep check. Остальные секторы копии, что
	; здесь не выбрана, прочитает он же, когда будет сверять копии (compare_fat): если среди
	; них есть такой, на котором диск зависает, первый отчёт всё равно появится.
	call	check_fat_headers
	ld	a,(marked) : dec a : jr z,.second	; ремонт не дописал FAT0. Не дописал FAT1 — у неё
	ld	a,(mirror_on) : or a : jr z,.source	;   негоден заголовок: отметка — не маркер конца
	ld	a,(first_ok)  : or a : jr nz,.source
	ld	a,(second_ok) : or a : jr z,.source
.second	ld	a,1 : call fat_select
.source
	call	count_fat			; свободные и bad-кластеры
	call	fat_progress			; показать финальные 100%
	; Claude - 2026-12-27 - end

	; === обход дерева каталогов (режим подсчёта) ===
	ld	hl,v_datastart : ld de,part_lba    : call copy32	; dataStart = начало раздела + firstData
	ld	hl,v_datastart : ld de,v_firstdata : call add32
	; Осиротевшие LFN (режим 5) — раньше счётного обхода: и этот обход начинает счётчики файлов и
	; каталогов с нуля, но сам их не заполняет
	call	detect_orphan_lfn
	call	dir_walk			; walk_mode = 0: только счёт, карта кластеров не нужна
	call	fmt_tree			; каталоги и файлы — в отчёт

	; --- потерянные кластеры, пока оценка: занято в FAT минус нужно каталогам и файлам по их
	;     размерам, минус плохие (BAD) ---
	call	guess_lost

	; --- занести остальные числа и перерисовать отчёт ---
	call	fmt_free
	call	fmt_counts
	; Перекрёстные ссылки (cross-link) и неверные размеры (bad-size) здесь не ищутся: для этого
	; надо пройти цепочки всех файлов, на большом диске это минуты. Это делают SPACE и ENTER.
	ld	a,1 : ld (in_report),a			; дальше прогресс — в отчёте
	call	compose_tail
	ld	ix,wc_win : call PRWOW			; стереть экран «Checking disk» перед полным отчётом
	call	draw_report

.wait	ei : halt				; ждать кадрового прерывания (экономим CPU)
	call	ESC
	jp	nz,.exit				; ESC -> выход
	call	chk_space				; SPACE -> опциональный deep check (cross-link + bad-size)
	jr	z,.noSP
	call	deep_check
.spw	call	chk_space : jr z,.wait			; ждать отпускания SPACE
	ei : halt
	jr	.spw
.noSP
	call	chk_fixable
	jr	z,.wait					; чинить нечего или нельзя -> работают только SPACE / ESC
	call	ENKE
	jr	z,.wait					; ENTER не нажат
	; --- ENTER: ремонт. Сначала заголовок FAT, потом lost, cross-link, bad-size, имена, а в
	;     конце — вторая копия FAT. ---
	; Claude - 2026-12-27 - begin
	; SPACE ещё не нажимали — сперва та же проверка: ремонт освободит кластеры, а если ведутся
	; обе копии FAT, запишет одну поверх другой. Конфликт же файла с каталогом виден только по
	; цепочкам. Чего экран до неё показать не мог — различия копий FAT, общие кластеры, файлы и
	; каталоги с неверной цепочкой, — сперва покажет отчёт, а ремонт начнёт следующий ENTER.
	; Дерево оказалось негодным или слишком большим — тоже отчёт, но ENTER в нём уже не
	; действует. Ничего такого нет — чинить сразу.
	ld	a,(deep_done) : or a : jr nz,.repair
	call	deep_check
	ld	hl,v_fatmis  : call is_zero32 : jr nz,.enw
	ld	hl,v_xlink   : call is_zero32 : jr nz,.enw
	ld	hl,v_sizemis : call is_zero32 : jr nz,.enw
	ld	hl,(tree_bad) : ld a,h : or l : jr z,.repair
.enw	call	ENKE : jr z,.wait			; ждать отпускания ENTER
	ei : halt
	jr	.enw
.repair
	; До первой записи — дерево каталогов: каталог, к которому ведут два пути или
	; петля, ремонт прошёл бы не раз и мог бы принять его файлы за перекрёстные ссылки. Сюда
	; доходят только после deep_check: она нашла дерево выбранной копии FAT верным, и
	; repair_aborted здесь 0 (см. chk_fixable). Но с тех пор диск могли изменить, и дерево
	; обходится заново: check_tree, а потом и repair_lost ставят repair_aborted, если что-то не
	; так, и он проверяется сразу после каждой из них. Дальше (общие кластеры, размеры, имена)
	; каталоги обходятся ещё не раз, но дерево там уже не проверяется.
	call	same_disk				; чужое дерево не судить
	xor	a : ld (disk_sure),a			; каталоги читаются долго: перед первой записью сверить ещё раз
	ld	hl,v_recovered : call zero32
	call	check_tree
	ld	a,(repair_aborted) : or a : jp nz,.repaired	; петля, два пути или обойдено не всё: ничего не чинить
	call	repair_headers
	; --- освободить потерянные кластеры ---
	ld	hl,v_lost : call is_zero32 : jr z,.skiplost
	call	repair_lost
	ld	a,(repair_aborted) : or a : jr nz,.skiporph	; прерван: окно, где это случилось, и все следующие не тронуты
	ld	hl,v_lost : call zero32
	ld	hl,v_free : ld de,v_recovered : call add32
	ld	hl,v_allocated : ld de,v_recovered : call sub32
.skiplost
	; --- cross-link: у общего кластера остаётся один владелец, остальные файлы обрезаются (кто
	;     владелец — см. repair_xlink). Только после deep check. Раньше размеров: у файла, к
	;     которому приросла чужая цепочка, размер верен. ---
	ld	hl,v_xlink   : call is_zero32 : jr z,.noxl
	call	repair_xlink
	jr	.size
	; --- bad-size (размер и конец цепочки) — только после deep check ---
.noxl	ld	hl,v_sizemis : call is_zero32 : jr z,.skipsize
.size	call	repair_size
	ld	hl,v_xlink   : call zero32		; compose_tail покажет 0
	ld	hl,v_sizemis : call zero32
	ld	hl,v_free : ld de,v_fixfree : call sub32	; концы цепочек, которые FAT считала свободными
	ld	hl,v_allocated : ld de,v_fixfree : call add32
.skipsize
	; --- осиротевшие LFN: пометить удалёнными (#E5). Меняются только записи каталогов ---
	ld	hl,v_orphlfn : call is_zero32 : jr z,.skiporph
	call	repair_orphan_lfn
	ld	hl,v_orphlfn : ld de,v_orphfix : call sub32	; осталось: найдено минус исправлено, то есть 0:
	jr	nc,.skiporph				;   поиск и ремонт обходят одно и то же дерево
	ld	hl,v_orphlfn : call zero32		; исправить больше найденного нельзя: это защита
.skiporph
	call	finish_fats
	; Размеры файлов могли измениться — пересчитать дерево (walk_mode = 0). Само число файлов
	; ремонт не меняет, но v_filecnt начинает с нуля каждый обход, а режимы 5-7 файлов не
	; считают: после repair_orphan_lfn там 0
	xor	a : call dirs_pass
	call	fmt_tree
	call	fmt_free
.repaired
	call	fmt_counts
	call	check_fat_headers			; перепроверить заголовки после ремонта -> обновить txt_fathdr
	call	compose_tail				; "N recovered", если было; ENTER из подсказки уходит,
							;   остаются SPACE и ESC
	call	draw_report
	jp	.wait
	; Claude - 2026-12-27 - end
.exit
	ld	ix,wc_win : call RRESB			; стереть окно (восстановить фон)
	call	wc_restore_panel			; вернуть IX панели и штатное окно 0 перед RET в WC
	ld	a,(exit_code)				; Claude - 2026-12-29: 3, если на диск хоть раз писали, пусть
							;   и неудачно: WC перечитает обе панели. Иначе 0
	ret

.err_read
	ld	hl,txt_e_read				; ошибка чтения устройства
	jr	.err_show
.err_nofat
	ld	hl,txt_e_nofat				; не FAT32 / BPB не найден
.err_show
	call	show_error
	call	wc_restore_panel			; не отдавать WC IX окна ошибки вместо IX панели
	xor	a
	ret

;---------------------------------------------------------------
; show_error — HL = текст: показать окно ошибки, дождаться клавиши, убрать окно
;---------------------------------------------------------------
show_error:
	ei
	ld	(wc_err+16),hl				; wnd_txt
	ld	ix,wc_err
	call	PRWOW
.ewait	ei : halt
	call	ANYK
	jr	z,.ewait				; ждать любую клавишу
	ld	ix,wc_err : jp RRESB

; Claude - 2026-12-27 - begin
;---------------------------------------------------------------
; same_disk — носитель могли сменить, пока ждали клавишу: загрузочный сектор — тот же?
;   Другой — окно ошибки и выход из плагина (io_failed). Портит регистры и verify_buf, но не
;   sector_buf и fat_buf: перед первой записью ремонта (sd_write_sector) в одном из них уже
;   лежит сектор для неё.
;---------------------------------------------------------------
same_disk:
	ld	hl,(part_lba) : ld de,(part_lba+2) : ld ix,verify_buf
	di
	call	sd_read_sector
	call	boot_same : ret z
	ld	hl,txt_e_read
;---------------------------------------------------------------
; io_failed — сектор не прочитан или не записался (переход с любой глубины), HL =
;   текст: оборвать работу, показать ошибку и выйти из плагина.
;---------------------------------------------------------------
io_failed:
	ld	sp,(main_sp)
	push	hl
	call	wc_protect_panel
	call	screen_back				; во время обхода в #C000 могла быть карта кластеров
	pop	hl
	call	show_error
	jp	PLUGIN.exit

;---------------------------------------------------------------
; is_zero32 — вых: Z, если (HL) == 0. Сохраняет HL.
;---------------------------------------------------------------
is_zero32:
	push	hl
	ld	a,(hl) : inc hl : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	pop	hl
	ret

;---------------------------------------------------------------
; fmt_free, fmt_tree — v_free и итоги обхода дерева (dir_walk) в поля отчёта
;---------------------------------------------------------------
fmt_free:
	; bytesAvailableKB = (freeClusters << log2spc) >> 1  (КБ: free*secPerClus*512/1024; без переполнения)
	ld	hl,v_bytesavail : ld de,v_free : call clus_kb
	ld	hl,v_bytesavail : ld de,txt_avail     : ld b,11 : call fmt_dec32
	ld	hl,v_free       : ld de,txt_aunits    : ld b,11 : jp fmt_dec32
fmt_tree:
	ld	hl,v_dirbytes   : ld de,v_dirclus : call clus_kb
	ld	hl,v_dirbytes   : ld de,txt_dirbytes  : ld b,11 : call fmt_dec32
	ld	hl,v_dircnt     : ld de,txt_dircnt    : ld b,7  : call fmt_dec32
	ld	hl,v_filebytes  : ld de,txt_filebytes : ld b,11 : call fmt_dec32
	ld	a,(sat_over) : or a : jr z,.fits
	ld	a,'>' : ld (txt_filebytes),a		; сумма размеров не помещается в 32 бита: 2^32 КБ (4 ТБ) или больше
.fits
	ld	hl,v_filecnt    : ld de,txt_filecnt   : ld b,7  : jp fmt_dec32
;--- fmt_counts: ошибки — в отчёт. Копии FAT сверяет только deep check: до него числа нет, и
;    строка подсказывает, чем его получить: «- backup-FAT: SPACE to check».
;    «?» — о том, чего не сосчитать. Если к кластеру каталога ведут два пути, файлы из него
;    могли попасть в счёт больше одного раза, а обойдено не всё, как и когда каталогов слишком
;    много (no_numbers): вместо чисел о файлах и каталогах — «?»
fmt_counts:
	ld	hl,v_lost    : ld de,txt_lost   : ld b,11 : call fmt_dec32
	ld	hl,v_fatmis  : ld de,txt_fatmis : ld b,11 : call fmt_dec32
	ld	hl,v_orphlfn : ld de,txt_orph   : ld b,11 : call fmt_dec32
	; Claude - 2026-12-30 - begin
	ld	a,(deep_done) : ld hl,mirror_on : cp (hl)	; CF=1: 0 и 1 — копий две, и они ещё не сверены
	ld	hl,s_fatmis				; LD флагов не меняет: JR проверяет результат CP
	jr	nc,.tail
	ld	hl,txt_fatmis : ld b,11 - 1 : call .unknown
	ld	(hl),'-'				; после .unknown HL — на «?»: вместо него прочерк, числа ещё нет
	ld	hl,s_fatask
	; Конец подписи пишется каждый раз: WC держит плагин в памяти между запусками, и там мог
	; остаться конец от прошлого отчёта
.tail	ld	de,txt_fattail : ld bc,FATTAIL : ldir
	; Claude - 2026-12-30 - end
	call	no_numbers : ret z
	ld	hl,txt_dirbytes  : ld b,11 - 1 : call .unknown
	ld	hl,txt_dircnt    : ld b,7 - 1  : call .unknown
	ld	hl,txt_filebytes : ld b,11 - 1 : call .unknown
	ld	hl,txt_filecnt   : ld b,7 - 1  : call .unknown
	ld	hl,txt_lost      : ld b,11 - 1 : call .unknown
	ld	hl,txt_orph      : ld b,11 - 1
.unknown
	ld	(hl),' ' : inc hl
	djnz	.unknown
	ld	(hl),'?'
	ret
;--- no_numbers: NZ, если дерево обойдено не всё или дважды
no_numbers:
	ld	a,(tree_bad) : and 2 : ret nz
	ld	a,(q_overflow) : and 1
	ret
;--- add_max: (HL) += (DE). Сумма не поместилась в 32 бита — вместо неё #FFFFFFFF и CF=1 (ровно
;    #FFFFFFFF помещается, и CF=0). add_sat при CF=1 ещё и ставит sat_over
add_sat:
	call	add_max : ret nc
	ld	a,1 : ld (sat_over),a
	ret
add_max:
	call	add32 : ret nc
	push	hl
	ld	a,#FF
	ld	(hl),a : inc hl : ld (hl),a : inc hl : ld (hl),a : inc hl : ld (hl),a
	pop	hl
	ret
clus_kb:						; (HL) = (DE) кластеров в КБ
	call	copy32
	ld	a,(v_log2spc) : or a : jr z,.half	; log2spc==0 (кластер=1 сектор) -> только >>1
	ld	b,a
.shl	call	shl32_1 : djnz .shl
.half	jp	shr32_1

;---------------------------------------------------------------
; fat_select — A = 0 или 1: какую из двух копий FAT читать (mirror_on=1)
;---------------------------------------------------------------
fat_select:
	ld	(src_fat),a
	ld	hl,v_fatstart : ld de,v_fat0start : call copy32
	ld	a,(src_fat) : or a : ret z
	ld	hl,v_fatstart : ld de,v_fatsz : jp add32

;---------------------------------------------------------------
; guess_lost — оценить v_lost после dir_walk: сколько кластеров занято в FAT, но не нужно ни
;   каталогам, ни файлам по их размерам и не помечено плохими (BAD)
;---------------------------------------------------------------
guess_lost:
	ld	hl,v_expused   : ld de,v_dirclus    : call add_max	; + кластеры каталогов
	ld	hl,v_expused   : ld de,v_badclus    : call add_max	; + плохие (BAD): они заняты, но не потеряны
	ld	hl,v_lost : ld de,v_allocated : call copy32
	ld	de,v_expused : call sub32				; потеряно = занято - нужно
	ret	nc
	jp	zero32							; занято меньше, чем нужно -> 0

;---------------------------------------------------------------
; count_fat — v_free и v_badclus по читаемой копии FAT. Первые две записи —
;   служебные: кластеры нумеруются с 2.
;---------------------------------------------------------------
count_fat:
	ld	hl,v_free     : call zero32
	ld	hl,v_badclus  : call zero32
	ld	hl,v_dscan    : call zero32
	ld	hl,v_cursec   : ld de,v_fatstart   : call copy32
	; всего FAT-секторов (для прогресса) = (totalClusters+2+127) >> 7
	ld	hl,v_dtotal : ld de,v_allocunits : call copy32
	ld	hl,v_dtotal : ld de,c127         : call add32	; +127 для округления вверх
	ld	hl,v_dtotal : call inc32
	ld	hl,v_dtotal : call inc32
	ld	b,7
.ftsh	ld	hl,v_dtotal : call shr32_1 : djnz .ftsh		; >>7 (делим на 128 записей в секторе)
	call	prog_units
	ld	hl,s_cmpfat : ld (prog_lbl),hl
	ld	hl,v_remain   : ld de,v_allocunits : call copy32
	ld	hl,sector_buf + 2*4 : ld (cnt_ptr),hl
	ld	a,128 - 2 : ld (cnt_num),a
.sector
	ld	a,(v_dscan) : and 15 : jr nz,.read	; прогресс каждые 16 секторов
	ld	a,(in_report) : or a
	call	z,fat_progress				; при скане — без TXTPR
	ld	a,(in_report) : or a
	call	nz,prog_redraw
.read
	di
	ld	hl,(v_cursec) : ld de,(v_cursec+2)
	ld	ix,sector_buf
	call	sd_read_sector
	ei
	ld	hl,v_dscan : call inc32
	ld	ix,(cnt_ptr)
	ld	a,(cnt_num) : ld b,a
.entry
	ld	a,(ix+3) : and #0F			; старшие 4 бита записи — не номер
	or	(ix+0) : or (ix+1) : or (ix+2)
	jr	nz,.used
	ld	hl,v_free : call inc32			; запись == 0 -> кластер свободен
	jr	.next
.used	; bad-кластер (0x?FFFFFF7) занят легально (пометка, не потеря) -> учесть отдельно,
	; иначе размерный метод посчитал бы его lost
	call	is_bad : jr nz,.next
	ld	hl,v_badclus : call inc32
.next
	ld	hl,v_remain : call dec32
	call	is_zero32 : jr z,.done			; обработали все записи
	ld	de,4 : add ix,de
	djnz	.entry
	ld	hl,sector_buf : ld (cnt_ptr),hl
	ld	a,128 : ld (cnt_num),a
	ld	hl,v_cursec : call inc32
	jr	.sector
.done	ld	a,(in_report) : or a : call nz,prog_full
	ld	hl,v_allocated : ld de,v_allocunits : call copy32
	ld	hl,v_allocated : ld de,v_free       : jp sub32	; allocated = всего - свободно

;--- is_bad: Z, если запись FAT по IX — метка bad-кластера (28 бит)
is_bad:
	ld	a,(ix+0) : cp #F7 : ret nz
	ld	a,(ix+1) : cp #FF : ret nz
	ld	a,(ix+2) : cp #FF : ret nz
	ld	a,(ix+3) : and #0F : cp #0F
	ret

;---------------------------------------------------------------
; deep_check — SPACE: сверка копий FAT, обход всех цепочек (detect_walk) и отчёт.
;   Одна из копий отмечена (marked) — прошлый ремонт прервался, не дописав её. Выбирать не из
;   чего: том читается и чинится по другой, с неё же отмеченная и переписывается. Отмечены обе —
;   ремонт такого не оставляет, отметки ничего не говорят (marked=0), и копии сравниваются.
;   Иначе, если копии различаются, обход повторяется по второй, и дальше том читается (и
;   чинится) по лучшей из них:
;   1) копия без единой ошибки (v_state = 8; негодный заголовок FAT и неверная длина файла из
;      старой на вид записи сюда не входят, у них свои ступени, 8 и 9, а лишние биты в номере
;      первого кластера, high_bits, ни в какую не входят) лучше копии, где
;      потеряны кластеры или неверна цепочка файла (2, 1, 0), если кластеров в ней занято не
;      меньше. Меньше — она может быть просто старой: вторую FAT обновляют не все системы;
;   2) больше кластеров, нужных файлам по размеру и доставшихся им (v_data). Файл, чей
;      первый кластер свободен в обеих копиях, не считается. Потом — меньше среди них таких,
;      что свободны в обеих копиях (v_doubt): на них кончаются цепочки, и файл мог попасть
;      туда по неверной ссылке. Кластер, общий для нескольких файлов, и там, и там — один;
;   3) если это разные кластеры (v_sum, v_mix) — меньше файлов и каталогов, за которыми
;      числится ошибка (v_wrong): неверна цепочка или взят чужой кластер. Из двух файлов с
;      общим кластером ошибка числится за одним: за тем, чью цепочку обход прошёл вторым. А
;      потом — меньше всех ошибок (v_errors): с
;      потерянными цепочками, у которых есть маркер конца (одна такая — одна ошибка), и
;      прогонами LFN без владельца;
;   4) копия, где нужные файлам кластеры не заняты другими и лишних никто не получит
;      (v_state не 0; одно исключение — см. .totals), против копии, где это не так; а копия
;      без ошибок — и против
;      v_state = 1;
;   5) больше имён, о которых по цепочкам не судить: пустых файлов и любых подкаталогов
;      (v_empty; проверить можно только сами имена). Пустой — тот, у кого и размер, и номер
;      первого кластера 0. Файл размером 0, но с номером кластера (например, его запись
;      оборвалась) сюда не входит, и в v_data тоже: по размеру ему ничего не нужно. Поэтому
;      взята может быть и та копия, где его имени или части цепочки нет;
;   6) целые файлы, чьи записи на вид старые: копия, где больше кластеров в таких файлах
;      (v_held; замкнутые цепочки и файлы из одного свободного кластера не в счёт), если до
;      какого-то из этих кластеров в другой копии не добраться
;      (lone_files): другого пути к этим данным нет;
;   7) по очереди таблица .wrong: меньше ошибок (v_wrong, v_errors), каталогов без маркера
;      конца, записей LFN без владельца (v_orphlfn; в v_errors входит число имён, а имя
;      занимает несколько записей), потерянных кластеров; 8) цел заголовок; 9) меньше файлов,
;      которым достанется лишний кластер, свободный в обеих копиях (v_junk), затем
;      старых записей, чья длина не сходится с FAT; 10) больше записей файлов;
;   иначе — по той, что читалась. Если в какой-то файлов больше 131072 и есть общие кластеры,
;   после ступени 1 берётся она, и ремонта нет. Копия с негодным деревом каталогов уступает той,
;   где дерево цело; негодны оба — отчёт о той, что читалась, и ремонта нет. Если хоть одна
;   обойдена не вся, не сравнивается ничего: ремонта тоже нет.
;   Каталог может продолжаться кластером, который свободен в обеих копиях: записи там,
;   скорее всего, старые, от удалённых файлов (dir_solid=0). Они, и каталоги, на которые
;   они указывают, в счёт не идут, кроме ступеней 6, 9 и 10, имён без владельца и общих
;   кластеров. Но если первый кластер файла или каталога занят только в этой копии, запись
;   новая (rec_real): другая не обновлялась. Данные таких файлов идут в счёт, пока записи,
;   на вид старые, не спорят за кластеры с другими (fake). Но в самом споре за кластер они всё
;   равно после прочих целых файлов: там решает dir_solid (repair_xlink).
;   Отчёт — о выбранной копии.
;---------------------------------------------------------------
deep_check:
	call	same_disk				; по чужому тому копию FAT не выбрать
	call	compare_fat
	call	detect_walk				; живой прогресс "Deep check: NN% [бар]"
	; Ремонт прервался, не дописав одну из копий: судить по ней нельзя, а читается другая
	ld	a,(marked) : or a : jp nz,.done
	ld	hl,v_fatmis : call is_zero32 : jp z,.done
	call	.totals
	ld	hl,st_vars : ld de,st_save : ld bc,ST_SIZE : ldir
	call	.turn
	call	.totals
	ld	a,(q_overflow) : ld hl,st_save + (q_overflow - st_vars) : or (hl)
	and	1 : jp nz,.partial
	ld	a,(tree_bad) : or a : jp nz,.back
	ld	a,(st_save + (tree_bad - st_vars)) : or a : jp nz,.other
	; Ступень 1. A = v_state этой копии минус v_state первой. 6..8: эта — без ошибок (8), а у
	; первой 2, 1 или 0; -8..-6 — наоборот; остальные разности ступени 1 не касаются
	ld	a,(v_state) : ld hl,st_save + (v_state - st_vars) : sub (hl)
	cp	6 : jr c,.compare
	cp	9 : jr nc,.first_clean			; разность меньше нуля: лучше может быть первая
	ld	hl,v_allocated : ld de,st_save + (v_allocated - st_vars) : call .less : jp nc,.other
	jr	.compare
.first_clean
	cp	-5 : jr nc,.compare
	ld	hl,st_save + (v_allocated - st_vars) : ld de,v_allocated : call .less : jp nc,.back
.compare
	; Файлов больше, чем помнят карты, и есть общие кластеры: счёт ошибок и нужных файлам
	; кластеров там неточен. Другая копия не безупречна — ремонта нет (q_overflow, бит 1)
	ld	a,(st_save + (q_overflow - st_vars)) : or a : jp nz,.back
	ld	a,(q_overflow) : or a : jp nz,.other
	ld	hl,.data : ld b,2 : call .ranks : jp c,.other : jp nz,.back
	ld	hl,v_sum : ld de,st_save + (v_sum - st_vars) : call cmp4 : jr nz,.differ
	ld	hl,v_mix : ld de,st_save + (v_mix - st_vars) : call cmp4 : jr z,.same
.differ	ld	hl,.wrong : ld b,2 : call .ranks : jp c,.other : jp nz,.back
.same	ld	a,(st_save + (v_state - st_vars)) : ld b,a
	ld	a,(v_state) : ld c,a : call .rate : ld d,a
	ld	a,b : ld b,c : call .rate
	or	a : ld a,d : jr nz,.first_ok
	or	a : jr nz,.other			; после .rate ноль — только у первой: эта лучше
	jr	.names					; или у обеих
.first_ok
	or	a : jr z,.back
.names	ld	hl,.empty : ld b,1 : call .ranks : jr c,.other : jr nz,.back
	ld	hl,.held  : ld b,1 : call .ranks
	ld	a,(src_fat) : jr c,.lone		; сперва CF: при CF=1 Z не значит ничего
	jr	z,.ranked
	xor	1
.lone	push	af					; A — копия, где v_held больше
	call	lone_files
	pop	bc : jr z,.ranked
	ld	a,(src_fat) : cp b : jr z,.other
	jr	.back
.ranked	ld	hl,.wrong : ld b,(.rest_e - .wrong) / 3 : call .ranks : jr c,.other : jr nz,.back
	ld	a,(first_ok) : ld hl,second_ok : cp (hl) : jr z,.seen
	ld	a,(src_fat) : cp (hl) : jr z,.other	; читается FAT1 и цела она, или то же с FAT0
	jr	.back
.seen	ld	hl,.last : ld b,3 : call .ranks : jr c,.other
.back	call	.first
	jr	.done
.partial
	call	.first
	ld	hl,q_overflow : bit 0,(hl) : jr nz,.done	; обойдена не вся эта копия
	ld	(hl),5					; или другая: биты 0 и 2
	jr	.done
.other	; цепочки каталогов в этой копии могут быть другими: файлы — заново
	xor	a : call dirs_pass
	call	fmt_tree
.done
	call	fmt_free
	ld	a,1 : ld (deep_done),a
	call	fmt_counts			; число потерянных теперь точное, по карте. Если же каталоги
						;   обойдены не все (no_numbers), вместо него будет «?»
	call	compose_tail
	jp	draw_report

.turn	; обойти другую копию
	ld	a,(src_fat) : xor 1 : call fat_select
	call	count_fat
	; Для знаменателя прогресса: каталоги сосчитает обход (walk_mode=0), а потерянные —
	; оценка, как и при скане
	ld	hl,0 : ld (tree_bad),hl			; и q_overflow: они о прежней копии
	ASSERT q_overflow == tree_bad + 1
	xor	a : call dirs_pass
	call	guess_lost
	jp	detect_walk

.first	; вернуться к копии, которая читалась. Числа файлов и каталогов (v_filecnt и другие) и
	; v_badclus не восстанавливаются, в них то, что оставил последний обход. Отчёту это не
	; мешает: о файлах и каталогах первой копии он уже составлен (fmt_tree), а v_badclus нужен
	; только оценке guess_lost
	ld	a,(src_fat) : xor 1 : call fat_select
	ld	hl,st_save : ld de,st_vars : ld bc,ST_SIZE : ldir
	ret

;--- .ranks: сравнить B строк таблицы HL: CF=1 — лучше эта копия (Z тогда не значит ничего),
;    NZ — первая, Z — поровну
.ranks	ld	e,(hl) : inc hl : ld d,(hl) : inc hl
	ld	a,(hl) : inc hl
	push	hl : push bc
	ld	hl,st_save - st_vars : add hl,de	; HL — у первой копии, DE — у этой
	or	a : jr nz,.more
	ex	de,hl
.more	call	.less
	pop	bc : pop hl
	ret	c
	ret	nz
	djnz	.ranks
	ret

;--- .rate: A — v_state копии, B — v_state другой. Вых: A — то же, но 1 рядом с копией без ошибок
;    (v_state = 8) становится 0: рядом с ней и лишняя ссылка — ошибка
.rate
	cp	2 : ret nc
	bit	3,b : ret z
	xor	a
	ret

; Таблицы для .ranks: переменная копии; 1 — лучше та, где она больше, 0 — где меньше
.data	dw	v_data    : db 1
	dw	v_doubt   : db 0
.empty	dw	v_empty   : db 1
.held	dw	v_held    : db 1
.wrong	dw	v_wrong   : db 0
	dw	v_errors  : db 0
	dw	v_dirbad  : db 0
	dw	v_orphlfn : db 0
	dw	v_lost    : db 0
.rest_e
.last	dw	v_junk    : db 0
	dw	v_oldbad  : db 0
	dw	v_seen    : db 1

;--- .totals: остальные итоги копии для сравнения — после detect_walk
.totals
	call	no_numbers : ret nz			; копия негодна: к каталогу ведут два пути или их
							;   слишком много. Считать дальше незачем, а обход по
							;   кругу каталогов тянулся бы до предела
	ld	hl,v_seen : ld de,v_filecnt : call copy32
	call	detect_orphan_lfn
	; v_state, худшее из найденного: 8 — ошибок нет (заголовок FAT и файлы из старых на вид
	; записей сравниваются отдельно, ступени 8 и 9, а лишние биты в номере первого кластера в
	; сравнение не входят: это ошибка записи каталога, и верна ли цепочка в этой копии, она не
	; говорит), 3 — есть каталог без маркера конца или
	; имя без файла, 2 — потерянные кластеры, 1 — файл короче размера, без маркера, замкнутый на
	; себя или с лишней ссылкой на чужой кластер, 0 — нужный файлу кластер занят другим или файл
	; получит лишние. Одно исключение: файл размером 0, в чьей записи есть номер первого кластера,
	; а сам кластер свободен в обеих копиях (ch_none). Если запись видна в обеих, она ни против
	; одной из них не говорит. Файл получит этот кластер (тогда он сосчитан в v_junk) или уступит
	; его каталогу, который с него начинается, или другому файлу, чья цепочка сюда ведёт, и
	; останется пустым; такую цепочку сравнение
	; учитывает само. А если запись видна только в одной копии, то другая не довела каталог до
	; неё, и отказаться от имён хуже, чем отдать файлу свободный кластер. Поэтому сам по себе
	; такой файл даёт v_state = 1, а не 0
	ld	hl,v_long : ld de,v_extra : call cmp4	; за концом цепочки чужие кластеры у всех?
	ld	hl,hurt : or (hl) : ld b,0 : jr nz,.state
	inc	b
	ld	a,(misfit)   : or a : jr nz,.state
	inc	b
	ld	hl,v_lost    : call is_zero32 : jr nz,.state
	inc	b
	ld	hl,v_dirbad  : call is_zero32 : jr nz,.state
	ld	hl,v_orphlfn : call is_zero32 : jr nz,.state
	ld	b,8
.state	ld	a,b : ld (v_state),a
	; Старые записи спорят за кластеры с другими: продолжение каталога ненастоящее, и
	; файлы, что нашлись только там, — не данные. Иначе — данные, как и прочие
	ld	a,(fake) : or a : jr nz,.no_fresh
	ld	hl,v_data   : ld de,v_fresh : ld b,4
.fresh	call	add32
	push	bc
	ld	bc,4 : add hl,bc : ex de,hl : add hl,bc : ex de,hl
	pop	bc
	djnz	.fresh
.no_fresh
	ld	hl,v_wrong  : ld de,v_errors   : call copy32
	ld	hl,v_errors : ld de,v_lostend  : call add32
	ld	hl,v_errors : ld de,v_orphrun  : jp add32

;--- .less: CF=1, если (HL) < (DE) (Z тогда не значит ничего); иначе Z — равны. HL и DE
;    прежние. Портит v_tmp2 (числа должны лежать не в нём) и BC: в copy32 работает LDIR, и
;    BC становится нулём
.less
	push	hl : push de
	ld	d,h : ld e,l
	ld	hl,v_tmp2 : call copy32			; copy32 и sub32 оставляют HL и DE прежними
	pop	de
	call	sub32
	pop	hl
	ret	c
	jp	cmp4					; поровну — Z, больше — NZ; CF=0 в обоих случаях

; Claude - 2026-12-28 - begin
;--- no_table: NZ, если в sector_buf не таблица разделов: признак активности какой-то записи — не
;    0 и не #80. Пустые записи (тип или длина 0) не проверяются: что в них осталось, неважно. А
;    запись со ссылкой на следующую таблицу (типы #05, #0F, #85) не пуста и при длине 0. A=0 при Z.
no_table:
	ld	ix,sector_buf+446 : ld de,16 : ld b,4
.flag	ld	a,(ix+4) : or a : jr z,.vacant
	call	part_limit.linked : jr z,.active
	call	part_limit.sized : jr z,.vacant
.active	ld	a,(ix+0) : and #7F : ret nz
.vacant	add	ix,de
	djnz	.flag
	xor	a
	ret

;--- boot_copy: boot_bad=3, если в резервной копии загрузочного сектора другая разметка тома:
;    какая верна, не узнать, а от неверной ремонт попал бы в чужие секторы. Копии может и не
;    быть. Вход — BPB в sector_buf. CF=1 — копия не прочитана. Портит sector_buf и verify_buf.
boot_copy:
	ld	hl,(sector_buf+50) : ld a,h : or l : ret z
	ld	de,(v_resv) : sbc hl,de : jr c,.look
	ld	hl,6 : sbc hl,de					; номер негоден: копия обычно в секторе 6
.look	sbc	a,a : ld (bk_in),a					; 0 — не в служебной области
	add	hl,de
	ld	(v_tmp),hl : ld hl,0 : ld (v_tmp+2),hl
	ld	hl,v_tmp2 : ld de,v_tmp    : call copy32
	ld	hl,v_tmp2 : ld de,v_totsec : call sub32 : ret nc	; сектора 6 на томе нет
	ld	hl,sector_buf : ld de,verify_buf : ld bc,512 : ldir
	ld	hl,v_tmp : ld de,part_lba : call add32
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,sector_buf : call sd_try_read
	ei
	ret	c
	ld	hl,(sector_buf+510) : ld de,#AA55 : or a : sbc hl,de : ld a,h : or l : ret nz
	ld	hl,(sector_buf+11)  : ld de,512   : sbc hl,de : ld a,h : or l : ret nz
	ld	hl,(sector_buf+17)  : ld a,h : or l : ret nz	; RootEntCnt и FATSz16 не 0: не FAT32
	ld	hl,(sector_buf+22)  : ld a,h : or l : ret nz
	ld	hl,.fields
.next	ld	a,(hl) : or a : jr z,.flags
	ld	e,a : ld d,0 : inc hl
	push	hl
	ld	hl,sector_buf : add hl,de : ld a,(hl)
	ld	hl,verify_buf : add hl,de : cp (hl)
	pop	hl
	jr	z,.next
	; За концом служебной области это копия, только если поля разметки (.fields, размер тома,
	; ExtFlags) в ней те же и отличается одно число служебных секторов: испорчено оно. Иначе
	; там FAT или файл. Прочие байты, например серийный номер тома, не сравниваются
.unlike	ld	a,(bk_in) : or a : ret z
.differ	ld	a,3 : ld (boot_bad),a
	or	a
	ret
.flags	call	one_size : jr nz,.unlike
	ld	a,(sector_buf+40) : call .active : ld c,a
	ld	a,(verify_buf+40) : call .active
	cp	c : jr nz,.unlike
	ld	hl,(sector_buf+14) : ld de,(verify_buf+14) : sbc hl,de : jr nz,.differ
	ret
.active	bit	7,a : jr z,.mirror				; номер активной FAT значим только при бите 7
	and	#8F
	ret
.mirror	xor	a
	ret
.fields	db	13, 16, 21, 32,33,34,35, 36,37,38,39, 44,45,46,47, 0

;--- one_size: NZ, если в BPB в sector_buf два разных размера тома (TotSec16 у FAT32 — 0): какой
;    из них верен, не узнать
one_size:
	ld	hl,(sector_buf+19) : ld a,h : or l : ret z
	ld	de,(sector_buf+32) : sbc hl,de : ret nz
	ld	hl,(sector_buf+34) : ld a,h : or l
	ret

;--- lone_files: NZ, если какой-то из файлов, сосчитанных в v_held копии FAT номер A, занимает
;    кластер, до которого в другой копии не добраться. src_fat не меняет, v_dirclus и
;    счётчики dir_walk — портит.
lone_files:
	ld	(lone_fat),a
	ld	a,(src_fat) : push af
	xor	a : ld (lone),a
	ld	hl,s_chkold : ld (prog_lbl),hl
	ld	hl,v_dscan : call zero32
	; Сколько работы (для процентов): занятые, но не потерянные кластеры обеих копий. Это только
	; оценка. Обычно она велика: режим 11 проходит лишь цепочки файлов со старыми на вид
	; записями, а остальные пропускает, и шкала перескакивает сразу к 100%. Бывает и мала:
	; общий хвост нескольких файлов пройден несколько раз, а сосчитан здесь один, и кластер
	; каталога, помеченный в FAT свободным, пройден, а в занятых его нет. Тогда шкала дойдёт
	; до 99% раньше времени
	ld	hl,v_reach : ld de,v_allocated : call copy32
	ld	de,v_lost : call sub32
	ld	de,st_save + (v_allocated - st_vars) : call add32
	ld	de,st_save + (v_lost - st_vars) : call sub32
	xor	a : call window_total
.win	call	window_left : jr c,.done
	ld	a,(lone_fat) : xor 1 : call fat_select
	ld	a,BM_PAGE : call bm_clear_page
	ld	a,1 : call walk				; кластеры, достижимые в другой копии
	ld	a,(lone_fat) : call fat_select
	ld	a,11 : call walk
	call	window_next
	ld	a,(lone) : or a : jr z,.win
.done	call	pass_done
	pop	af : call fat_select
	ld	a,(lone) : or a
	ret
; Claude - 2026-12-28 - end

;---------------------------------------------------------------
; part_limit — vol_over: 1, если том по BPB длиннее своего раздела, раздел не найден в
;   таблицах (основной или логический) или на том налезает другой раздел либо таблица.
;   Раздел может быть длиннее тома: на его остаток, где ремонт не пишет, соседям налезать
;   не запрещено. 2, если том кончается за концом диска. Ремонт такого тома мог бы записать в
;   чужие секторы, поэтому запрещён. Том в логическом разделе обязан лежать внутри
;   расширенного, и цепочка таблиц читается до конца: сосед может быть и дальше. Том в
;   основном разделе сверяется с цепочками всех расширенных записей MBR, но если какая-то
;   обрывается (не таблица, петля, адрес за диском), ремонту это не мешает. Две ссылки в
;   одной таблице цепочки — отказ: сосед может быть в любой ветви.
;   Подпись MBR не обязательна, как и у WC. Том от сектора 0 раздела не имеет, но
;   таблица в его секторе проверяется, если похожа на неё: запись о разделе от сектора 0
;   должна покрывать весь том, остальные — лежать вне его.
;   Вых: CF=1 — таблица не прочитана. Портит sector_buf.
;---------------------------------------------------------------
part_limit:
	ld	a,2 : ld (vol_over),a
	ld	hl,v_tmp3 : ld de,part_lba : call copy32
	ld	de,v_totsec : call add32
	call	dec32
	ld	hl,(v_tmp3) : ld de,(v_tmp3+2) : call lba_far
	ccf : ret nc					; том не помещается на диск (CF=0)
	ld	a,1 : ld (vol_over),a			; пока раздел не найден
.again
	xor	a : ld (pl_here),a : ld (pl_bad),a
	ld	hl,1 : ld (pl_lim),hl : ld (pl_left),hl
	ld	hl,pl_cur  : call zero32
	ld	hl,pl_ext  : call zero32
	ld	hl,pl_mark : call zero32
.table
	ld	hl,(pl_cur) : ld de,(pl_cur+2)
	call	lba_far : jp c,.untrust			; ссылка за конец диска
	di
	ld	ix,sector_buf : call sd_try_read
	ei
	ret	c
	ld	hl,pl_cur : call is_zero32 : jr z,.signed
	ld	hl,(sector_buf+510) : ld de,#AA55 : or a : sbc hl,de
	jp	nz,.untrust				; не таблица
	; сама таблица — внутри тома?
	ld	hl,v_tmp3 : ld de,pl_cur : call copy32
	ld	de,part_lba : call sub32 : jr c,.signed
	ld	de,v_totsec : call sub32 : ccf : ret nc
.signed
	xor	a : ld (pl_links),a
	ld	hl,part_lba : call is_zero32 : jr nz,.own
	ld	hl,pl_cur   : call is_zero32 : jr nz,.own
	ld	a,2 : ld (pl_here),a
	call	no_table : jp nz,.alone			; это не таблица
	jr	.scan
.own	; В секторе 0 — загрузочный сектор тома? Байты загрузчика или файл могли сойти за раздел,
	; а его том — образ в файле. Если раздел назвала панель WC, верим ей: число 512 бывает и в
	; коде MBR. Но не тогда, когда это и на таблицу не похоже
	ld	hl,pl_cur : call is_zero32 : jr nz,.linked_table
	ld	hl,(sector_buf+11) : ld de,512 : sbc hl,de : jr nz,.scan
	ld	a,(wc_mount_valid) : or a : ret z	; CF=0
	call	no_table : ret nz			; CF=0
	jr	.scan
.linked_table
	; Две ссылки в таблице цепочки — развилка: все ветви не обойти. Считаются и те,
	; адрес которых не помещается в 32 бита.
	ld	ix,sector_buf+446 : ld de,16
	ld	bc,#0400
.fork	ld	a,(ix+4) : call .linked : jr nz,.single
	inc	c
.single	add	ix,de
	djnz	.fork
	ld	a,c : cp 2 : ret nc			; CF=0
.scan	; свой раздел и следующая таблица
	ld	ix,sector_buf+446
	ld	b,4
.entry
	push	bc
	call	.start : jr z,.next : jr c,.extended
	ld	hl,v_tmp : ld de,part_lba : call cmp4 : jr nz,.next
	call	is_zero32 : jr z,.next			; том от сектора 0: его запись — в .plain
	call	.length
	ld	hl,v_tmp2
	ld	a,(pl_here) : or a : jr nz,.refuse	; два раздела с одним началом
	ld	de,v_totsec : call sub32 : jr c,.refuse	; том длиннее раздела
	ld	hl,pl_cur : call is_zero32 : ld a,1 : jr nz,.found
	inc	a
.found	ld	(pl_here),a
	call	.inside : jr c,.refuse
	jr	.next
.refuse	pop	bc
	or	a : ret					; CF=0
.extended
	ld	hl,pl_links : ld c,(hl) : inc (hl)
	ld	a,c : or a : jr z,.link1
	ld	a,1 : ld (pl_bad),a			; две цепочки MBR: какая из них — наша?
.link1	ld	hl,pl_cur : call is_zero32 : ld a,0 : jr nz,.which
	ld	a,(pl_skip)				; цепочки MBR — по очереди
.which	cp	c : jr nz,.next
	ld	hl,pl_next : ld de,v_tmp : call copy32
	ld	hl,pl_cur : call is_zero32 : jr nz,.next
	call	.length
	ld	hl,pl_len : ld de,v_tmp2 : call copy32
.next
	pop	bc
	ld	de,16 : add ix,de
	dec	b : jp nz,.entry
.neighbours
	ld	ix,sector_buf+446
	ld	b,4
.other
	push	bc
	call	.start : jr z,.apart : jr nc,.plain
	ld	hl,pl_cur : call is_zero32 : jr nz,.apart	; ссылка на следующую таблицу
	ld	a,(pl_here) : cp 2 : jr nz,.apart	; свой раздел — внутри расширенного
	jr	.neighbour
.plain	ld	hl,v_tmp : ld de,part_lba : call cmp4 : jr nz,.neighbour
	call	is_zero32 : jr nz,.apart
	; Том от сектора 0: запись может быть его собственной (так пишет mkfs.fat --mbr)
	call	.length
	ld	hl,v_tmp2
	ld	de,v_totsec : call sub32 : jr nc,.apart
	jp	.refuse					; короче тома: чья она, не узнать
.neighbour
	call	.length
	ld	hl,v_tmp2 : call is_zero32 : jr z,.apart		; ссылка без длины
	ld	hl,v_tmp2 : ld de,v_tmp : call add32 : jr c,.ends	; кончается у 2^32 или дальше: не раньше тома
	ld	hl,v_tmp3 : ld de,part_lba : call copy32
	ld	hl,v_tmp3 : ld de,v_tmp2   : call sub32 : jr nc,.apart	; сосед раньше тома
.ends	ld	hl,v_tmp3 : ld de,part_lba : call copy32
	ld	hl,v_tmp3 : ld de,v_totsec : call add32
	call	dec32					; последний сектор тома
	ld	de,v_tmp : call sub32 : jp nc,.refuse	; сосед начинается не дальше последнего сектора тома, а
							;   кончается, как проверено выше, не раньше его начала:
							;   есть общие секторы
.apart
	pop	bc
	ld	de,16 : add ix,de
	dec	b : jp nz,.other
	ld	a,(pl_bad) : or a : jr z,.sure
	ld	a,(pl_here) : cp 2 : jr nz,.untrust	; основному тому обе цепочки — соседи
.sure	ld	hl,pl_cur : call is_zero32 : ld a,(pl_links) : jr nz,.links
	ld	(pl_mbr),a
.links	or	a : jr z,.last
	ld	hl,pl_ext  : call is_zero32 : jr nz,.chain
	ld	de,pl_next : call copy32
.chain
	; Петля ищется алгоритмом Брента: каждая новая таблица сравнивается с запомненной.
	; Вначале запомнен MBR (pl_mark=0), потом 1-я, 3-я, 7-я... таблица цепочки: MBR в этом
	; счёте не участвует
	ld	hl,pl_cur : ld de,pl_next : call copy32
	ld	de,pl_mark : call cmp4 : jr z,.untrust	; петля: её таблицы уже прочитаны, сперва — MBR
	ld	hl,(pl_left) : dec hl : ld (pl_left),hl
	ld	a,h : or l : jp nz,.table
	ld	hl,(pl_lim) : add hl,hl : ccf : ret nc	; в этой цепочке 65535 таблиц, и это не конец: ремонта нет
	ld	(pl_lim),hl : ld (pl_left),hl
	ld	hl,pl_mark : ld de,pl_cur : call copy32
	jp	.table
.untrust					; дальше таблиц не узнать
	ld	a,(pl_here) : cp 2 : jr z,.rest
	or	a : ret					; ремонта нет (CF=0)
.last	ld	a,(pl_here) : or a : ret z
	dec	a : jr z,.alone
.rest	ld	hl,pl_skip : inc (hl) : ld a,(hl)	; следующая цепочка MBR
	ld	hl,pl_mbr : cp (hl) : jp c,.again
.alone	xor	a : ld (vol_over),a
	ret

;--- .inside: CF=1, если том в логическом разделе выходит за расширенный. Портит v_tmp и v_tmp3.
.inside
	ld	hl,pl_cur : call is_zero32 : ret z
	ld	hl,v_tmp3 : ld de,part_lba : call copy32
	ld	de,pl_ext   : call sub32			; заёма нет: раздел лежит после своей таблицы, а та — не
							;   раньше начала расширенного
	ld	de,v_totsec : call add32			; и переноса нет: том кончается не дальше 2^32
	ld	hl,v_tmp : ld de,pl_len : call copy32	; v_tmp3 — конец тома от начала расширенного раздела,
	ld	de,v_tmp3 : jp sub32			;   v_tmp — длина этого раздела. Заём здесь и есть ответ:
							;   том кончается дальше, чем расширенный раздел

;--- .start: v_tmp = начало раздела записи IX. Z — записи нет (тип 0, метка GPT #EE, обычный
;    раздел без длины или адрес не поместился в 32 бита — тогда pl_bad=1). Метка #EE — не раздел:
;    обычно она накрывает весь диск, чтобы старые программы не сочли его пустым. Сами разделы
;    GPT записаны в других секторах, их плагин не читает, а WC не открывает. CF=1 — раздел
;    расширенный: в v_tmp адрес следующей таблицы. Идти по ссылке можно и при нулевой длине,
;    поэтому здесь длина не проверяется; место, занятое расширенным разделом, по ней судят
;    вызывающие (.length).
.start
	ld	a,(ix+4) : or a : ret z
	cp	#EE : ret z
	push	ix : pop hl
	ld	de,8 : add hl,de
	ld	de,v_tmp : ld bc,4 : ldir
	ld	a,(ix+4) : call .linked : jr z,.link
	call	.sized : ret z
	ld	hl,v_tmp : ld de,pl_cur : call add32	; раздел — от своей таблицы
	jr	c,.wrap
	or	1 : ret
.link	ld	hl,v_tmp : ld de,pl_ext : call add32	; таблица — от первой расширенной
	jr	c,.wrap
	or	1 : scf : ret
.wrap	ld	a,1 : ld (pl_bad),a
	xor	a : ret

;--- .sized: Z, если длина раздела в записи IX — 0
.sized
	ld	a,(ix+12) : or (ix+13) : or (ix+14) : or (ix+15)
	ret

;--- .linked: Z, если тип раздела A — расширенный
.linked
	cp	#05 : ret z
	cp	#0F : ret z
	cp	#85 : ret

;--- .length: v_tmp2 = длина раздела записи IX
.length
	push	ix : pop hl
	ld	de,12 : add hl,de
	ld	de,v_tmp2 : ld bc,4 : ldir
	ret
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; Автор патча: AlexKorochinskiy.
; Патч динамически центрирует основное окно и окно ошибки в текущем текстовом
; режиме Wild Commander и пересчитывает прямой экранный адрес прогресс-бара.
;
; center_window — поставить оба окна (wc_win, wc_err) по центру экрана: записать x_pos и
;   y_pos в их структуры. У WC три текстовых экрана: 90x36, 80x25 и 80x30 знаков. Высота —
;   в WC_HEI (#600E), а ширина из неё следует: 90 — только при высоте 36.
;   Заодно считает v_scanbar_addr — адрес полосы прогресса на экране: её fat_progress
;   рисует сам, без TXTPR.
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
; заданным в структуре (IX+4)/(IX+5) (x_size/y_size): отступ слева и сверху —
; половина от «размер экрана минус размер окна». Окно больше экрана — вычитание
; даёт заём (флаг C), и отступ берётся нулевым. Сейчас оба окна меньше любого экрана WC, и
; до этого не доходит: ветви .x0 и .y0 — запас на случай, если окно сделают больше.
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
	call	clear_bar				; там полоса прошлого запуска
	ld	ix,wc_win
	ld	hl,txt_scanning
	ld	de,CONTENT_POS
	call	TXTPR
	; Claude - 2026-12-29: дальше fat_progress пишет полосу сама, минуя WC, — экран нужен в
	; #C000. В нынешнем WC он там и после TXTPR, но в описании API этого нет
	call	screen_back
	pop	hl : pop de : pop bc
	ret

clear_bar:
	ld	hl,txt_scanbar : call blank41
	ret

;---------------------------------------------------------------
; fat_progress — собрать процент и полосу, затем обновить строку без вызова TXTPR. Так идёт
;   первое чтение FAT, пока отчёта на экране нет. Когда он уже есть (in_report), count_fat
;   вместо неё вызывает prog_redraw
;---------------------------------------------------------------
fat_progress:
	push	af : push bc : push de : push hl
	call	clear_bar
	ld	de,txt_scanbar+5			; центрировать блок "NNN% <25 ячеек>" в 41 знаке
	call	prog_pctbar
	ld	hl,txt_scanbar
	ld	de,(v_scanbar_addr)
	ld	bc,41
	ldir					; прямо на экран: функция WC здесь не нужна
	pop	hl : pop de : pop bc : pop af
	ret

;---------------------------------------------------------------
; dir_walk — обход дерева каталогов от корня в ширину (BFS: сперва все каталоги одного
;   уровня, потом вложенные в них; очередь — enqueue и dequeue). Считает кластеры
;   каталогов, а в режимах 0-4, 8, 9 и 11 ещё файлы и каталоги. Кластеры файлов отмечает в
;   карте parse_dir_sector, кластеры каталогов — сама эта процедура (режимы 1 и 7).
;   Что ещё делать, говорит режим walk_mode:
;     0 — только сосчитать;
;     1 — отметить в карте всё, до чего можно дойти;
;     2 — найти перекрёстные ссылки (cross-link) и неверные размеры (bad-size);
;     3 — исправить размеры;
;     4 — снять перекрёстные ссылки;
;     5 — сосчитать осиротевшие LFN, на диск ничего не пишется;
;     6 — найти их и пометить удалёнными;
;     7 — отметить только кластеры каталогов; второй раз тот же кластер -> бит 1 tree_bad;
;     8 — отметить только первые кластеры целых файлов, чьим записям можно верить (dir_solid);
;     9 — узнать, какие файлы целые, и разомкнуть замкнутые цепочки (при xl_pass=3 — только
;       узнать, на диск ничего не пишется);
;     11 — есть ли у целых файлов со старыми записями кластеры, которых нет в карте
;       (lone_files).
;   На время измерения каталога здесь же ставится режим 10 (follow_chain).
;   Вых: tree_bad, бит 0 — цепочка каталога в FAT замкнута: все её разные кластеры пройдены,
;        а ссылка есть и дальше (.more; видно в любом режиме), или номер первого кластера в
;        записи о каталоге — вне тома (enqueue). Такой номер дальше, в FAT, — это неверный
;        конец цепочки (.broken): его ремонт исправит;
;        tree_bad, бит 1 — к одному кластеру ведут два пути. Точно это узнаёт режим 7, по карте
;        и только в текущем окне; прочие — лишь когда кластеров каталогов набралось больше,
;        чем есть на томе. Так бывает, если запись каталога указывает на него же или на
;        каталог выше: в FAT тогда круга нет;
;        q_overflow — обход неполный: ждущих каталогов больше, чем мест в очереди (8191),
;        или во всех каталогах вместе больше 65535 кластеров.
;---------------------------------------------------------------
dir_walk:
	call	fat_cache_drop				; fat_buf мог быть занят другим сектором
	ld	hl,v_filecnt   : call zero32
	ld	hl,v_filebytes : call zero32
	xor	a : ld (sat_over),a
	ld	(dir_loose),a
	ld	hl,v_dircnt    : call zero32
	ld	hl,v_dirclus   : call zero32
	ld	hl,v_expused   : call zero32
	ld	hl,0 : ld (v_filerem),hl
	ld	(q_head),hl : ld (q_tail),hl		; очередь каталогов пуста
	ld	hl,v_tmp : ld de,v_rootclus : call copy32
	ld	a,1 : ld (rec_ok),a : ld (dir_solid),a
	ld	ix,v_rootclus+3-21			; записи о корне нет: IX+21 — старший байт его номера, а
							;   в нём лишних битов нет, иначе том не был бы принят
	call	enqueue					; поставить в очередь корневой каталог
.bfs
	ld	hl,(q_head) : ld de,(q_tail) : or a : sbc hl,de : ret z	; очередь пуста -> конец обхода
	call	dequeue
	; Claude - 2026-12-27 - begin
	ld	hl,v_curdir+3 : ld a,(hl)
	and	#F0 : ld (dir_loose),a			; какая запись о нём: признаки от enqueue
	xor	(hl) : ld (hl),a			; а сам номер — без них
	xor	a : ld (dir_ended),a			; на каждый каталог: маркера конца ещё не было
	ld	hl,run_len    : call zero32		; прогона LFN нет
	ld	hl,v_curclus : ld de,v_curdir : call copy32	; номер верен: проверил enqueue
	; Сколько в цепочке разных кластеров: по кольцу обход пройдёт один раз
	ld	a,(walk_mode) : push af
	ld	a,(xl_pass)   : push af
	ld	a,3  : ld (xl_pass),a			; ничего не писать
	ld	a,10 : ld (walk_mode),a
	ld	hl,v_markclus : ld de,v_curclus : call copy32
	call	open_chain
	pop	af : ld (xl_pass),a
	pop	af : ld (walk_mode),a
	ld	hl,v_dirleft : ld de,v_chainlen : call copy32
	ld	a,(ch_broken) : xor 2 : ld (dir_brk),a
	call	z,free_twice
.chain
	ld	hl,v_dirclus : call inc32
	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : ld de,v_dirclus : call sub32
	jp	c,.twice				; больше, чем кластеров на томе -> каталоги повторяются
	ld	a,(v_dirclus+2) : or a : jr z,.count
	ld	(q_overflow),a				; 1: 65536-й кластер каталогов -> стоп, обход неполный
	ret
.count
	ld	hl,v_bmc : ld de,v_curclus : call copy32
	ld	a,(walk_mode)
	cp	1 : jr z,.mark				; режим 1: отметить в карте
	cp	7 : jr nz,.nm				; прочие кластеры каталогов не отмечают. Карту при
							;   этом они могут читать и дополнять: перед режимами 2,
							;   4 и 8 каталоги в ней отметил режим 7, а перед режимом 11
							;   — режим 1 по другой копии FAT
	call	bm_test					; режим 7: CF=1 вне окна; NZ=кластер уже был
	jr	c,.nm
	jp	nz,.twice
	ld	a,(dbm_on) : or a : call nz,dir_mark
.mark	call	bm_set
.nm
	xor	a : ld (dir_solid),a
	ld	a,(dir_loose) : rla : jr c,.loose
	ld	a,(v_dirleft) : dec a : ld hl,(v_dirleft+1) : or h : or l
	ld	hl,v_dirleft+3 : or (hl)
	ld	hl,dir_brk : or (hl)
	ld	(dir_solid),a : jr nz,.placed
	; Кластер помечен свободным, и другая копия FAT не говорит обратного: свободен и в ней, или
	; её ещё не сверяли (до SPACE), или её нет. Если он первый, его назвала сама запись о каталоге
	; (старая сюда не доходит: её отсеяла проверка бита 7 выше): записи в нём в счёт идут, но
	; права отнять кластер у файла их каталогам не дают
	ld	hl,v_curclus : ld de,v_curdir : call cmp4 : jr nz,.loose
	ld	a,1 : ld (dir_solid),a
.loose	ld	hl,dir_loose : set 6,(hl)		; для каталогов из этих записей
.placed
	ld	a,(dir_ended) : or a : jr nz,.tail	; после маркера конца записей нет, кластеры — каталога
	ld	hl,v_clussec : ld de,v_curclus : call clus_lba
	ld	a,(v_spc) : ld (cl_seccnt),a		; секторов в кластере осталось обработать
.clsec
	di
	ld	hl,(v_clussec) : ld de,(v_clussec+2)
	ld	ix,sector_buf
	call	sd_read_sector				; прочитать сектор каталога
	ei
	call	parse_dir_sector		; CF=1 если встретился конец каталога
	push	af
	ld	a,(ds_dirty) : or a : call nz,writeback_dir	; режим 3/4 правил запись -> сбросить сектор на диск
	pop	af
	jr	c,.ended
	ld	hl,v_clussec : call inc32
	ld	hl,cl_seccnt : dec (hl) : jr nz,.clsec	; следующий сектор того же кластера
.tail	; Кластер обработан: учесть его в прогрессе. У каталога читаются сами секторы, а у файла —
	; только записи FAT, поэтому кластер каталога стоит дороже: 2 балла за каждый его сектор, но не
	; меньше 8. Баллы — за весь кластер, хотя после маркера конца его остаток не читается. Так экран
	; обновляется не реже, чем каждые 32 кластера каталогов и каждые 128 их секторов.
	; А при первом скане, пока отчёта на экране нет, ещё не известно, сколько в каталогах
	; кластеров, и процентов нет
	ld	a,(in_report) : or a : jr z,.step
	ld	hl,v_dscan : call inc_max
	ld	a,(v_spc) : add a,a : jr nc,.part
	call	prog_redraw				; 128 секторов — уже 256 баллов: сразу
	jr	.step
.part	cp	8 : jr nc,.weigh
	ld	a,8
.weigh	call	prog_tick
.step	call	read_fat_next				; перейти по цепочке к следующему кластеру каталога
	jr	nc,.more
	ld	a,(fat_end) : or a : jr z,.next_dir
	call	.broken
.next_dir
	ld	a,(run_len) : or a
	call	nz,orph_resolve				; каталог кончился без маркера посреди прогона LFN
	jp	.bfs
.ended
	ld	a,1 : ld (dir_ended),a
	jr	.tail
.broken	; цепочка каталога кончилась не EOC: сосчитать, как у файла, или дописать EOC
	ld	(ch_broken),a
	ld	a,(walk_mode) : cp 2 : jr z,.bcount
	cp	3 : ret nz
	ld	hl,v_prevclus : ld de,v_curclus : call copy32
	jp	fix_end
.bcount	ld	a,(detect_w0) : or a : ret z		; каталог считается один раз: в первом окне
	ld	a,(xl_pass) : rra : ret nc		;   и в первом его обходе (там xl_pass 1 или 3)
	ld	a,(dir_loose) : bit 5,a			; лишние биты в номере? Тогда он уже сосчитан (dir_name)
	ld	hl,v_sizemis : call z,inc32
	rla : ret c
	ld	hl,v_dirbad  : call inc32
	ld	hl,v_errors  : jp inc32
.more	ld	hl,v_dirleft : call dec32
	call	is_zero32 : jp nz,.chain
	ld	hl,tree_bad : set 0,(hl)		; кольцо: все его кластеры уже пройдены
	jr	.next_dir
.twice
	ld	hl,tree_bad : set 1,(hl)		; дальше обход может не кончиться
	ret

;--- clus_lba: (HL) = LBA первого сектора кластера (DE): dataStart + (clus-2)*SPC
clus_lba:
	call	copy32
	ld	de,c2 : call sub32
	ld	a,(v_log2spc) : or a : jr z,.add
	ld	b,a
.shl	call	shl32_1 : djnz .shl
.add	ld	de,v_datastart : jp add32

;--- fat_cache_drop: в fat_buf нет сектора FAT, известного fat_next_cached
fat_cache_drop:
	ld	hl,#FFFF : ld (v_fatcache),hl : ld (v_fatcache+2),hl
	ret
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; parse_dir_sector — обработать 16 записей каталога в sector_buf.
;   Считает файлы, их размеры и каталоги (подкаталоги ставит в очередь). В режимах 5-7 их не
;   считает: сразу уходит в parse_orphan, а та подкаталоги только ставит в очередь. В режиме 5
;   она считает записи и группы длинных имён без владельца, а в режиме 6 — исправленные записи.
;   В режиме 3 исправляет размер файла и обнуляет лишние биты в номере первого кластера, и у
;   файлов, и у подкаталогов (clean_bits). В режиме 4 файлу, который потерял начало цепочки,
;   ставит размер и номер кластера 0. Изменила запись — ставит ds_dirty.
;   Вых: CF=1 — встретилась запись, где первый байт 0: каталог кончился.
;---------------------------------------------------------------
parse_dir_sector:
	xor	a : ld (ds_dirty),a		; станет 1, если запись в этом секторе исправлена (режимы 3/4)
	ld	a,(walk_mode) : cp 8 : jr nc,.files
	cp	5 : jp nc,parse_orphan		; режимы 5 и 6: осиротевшие LFN, 7: только каталоги
.files
	ld	ix,sector_buf
	ld	b,16
.pe	ld	a,(ix+0) : or a : jp z,.enddir		; 0x00 -> конец каталога
	cp	#E5 : jp z,.pnext			; удалённая запись
	ld	a,(ix+11) : cp #0F : jp z,.pnext	; запись длинного имени (LFN)
	bit	3,a : jp nz,.pnext			; метка тома
	bit	4,a : jp nz,.pdir			; каталог
	; --- файл ---
	push	bc
	; Номер файла — его порядковый номер в обходе (v_filecnt). По нему ремонт узнаёт файл в
	; каждом новом обходе, поэтому считать надо все записи о файлах, и решать это можно только по
	; тому, чего сам ремонт не меняет: по первому байту имени и атрибутам, но не по размеру
	ld	hl,v_filecnt : call inc32
	; Claude - 2026-12-29 - begin
	; "." и "..": размер у них 0. Если испорчен атрибут и записано, что это файлы, они остались
	; собой: иначе ремонт принял бы их за пустые файлы и стёр верный номер кластера
	ld	a,(ix+28) : or (ix+29) : or (ix+30) : or (ix+31) : jr nz,.sized
	call	is_dot : jp z,.nfm
.sized
	; Claude - 2026-12-29 - end
	ld	a,(ix+28) : ld (v_tmp+0),a		; размер файла из записи (смещение 28..31)
	ld	a,(ix+29) : ld (v_tmp+1),a
	ld	a,(ix+30) : ld (v_tmp+2),a
	ld	a,(ix+31) : ld (v_tmp+3),a
	; Сумма размеров — в КБ (v_filebytes), а v_filerem — остаток в байтах, меньше 1024
	ld	hl,v_tmp2 : ld de,v_tmp : call copy32
	ld	b,10
.fbk	ld	hl,v_tmp2 : call shr32_1 : djnz .fbk		; v_tmp2 = размер / 1024
	ld	hl,(v_tmp) : ld a,h : and 3 : ld h,a		; остаток от деления на 1024
	ld	de,(v_filerem) : add hl,de
	ld	a,h : sub 4 : jr c,.frem
	ld	h,a						; набрался ещё 1 КБ
	push	hl : ld hl,v_tmp2 : call inc32 : pop hl
.frem	ld	(v_filerem),hl
	ld	hl,v_filebytes : ld de,v_tmp2 : call add_sat
	; Сколько кластеров нужно файлу: размер / размер кластера, с округлением вверх. У целого
	; файла такой длины и цепочка. Claude - 2026-12-27: считается как (размер-1) / кластер + 1:
	; прибавить к размеру кластер нельзя — у файла почти в 4 ГБ сумма не поместится в 32 бита
	ld	hl,v_tmp2 : ld de,v_tmp  : call copy32
	ld	a,(hl) : inc hl : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	jr	z,.fcz						; пустой файл -> 0 кластеров
	ld	hl,v_tmp2 : call dec32
	ld	a,(v_log2spc) : add a,9 : ld b,a
.fcsh	ld	hl,v_tmp2 : call shr32_1 : djnz .fcsh	; деление на размер кластера сдвигами: он 2^(9+log2 SPC)
	ld	hl,v_tmp2 : call inc32
.fcz
	ld	hl,v_expused : ld de,v_tmp2 : call add_max
	ld	a,(walk_mode) : or a : jp z,.nfm		; режим счёта: размера довольно
	ld	hl,v_explen  : ld de,v_tmp2 : call copy32	; ожидаемая длина цепочки этого файла
	call	first_clus
	; пройти цепочку файла: что делать с её кластерами, решает follow_chain по walk_mode
	ld	a,(walk_mode)
	; Claude - 2026-12-27 - begin
	cp	8 : jr nz,.chain
	ld	hl,v_explen : call is_zero32 : jp z,.nfm
	ld	a,(dir_solid) : or a : jp z,.nfm		; старая запись хорошему файлу не помеха
	call	class_test : jp z,.nfm
	ld	hl,v_bmc : ld de,v_markclus : call copy32
	call	bm_set
	jp	.nfm
.chain
	push	ix
	cp	1 : jr z,.follow
	cp	3 : jr z,.follow				; замкнутых цепочек уже нет: их разомкнул repair_xlink
	cp	4 : jr nz,.which
	ld	a,(xl_apply) : or a : jr z,.which
	call	xl_find : jr nz,.skip				; обрезаются файлы из таблицы
	ld	(xl_ptr),hl
	jr	.follow
.which	ld	a,(walk_mode) : cp 11 : jr nz,.turn
	call	rec_real
	ld	a,(rec_ok) : or a : jr z,.follow
	jr	.skip
.turn	ld	a,(xl_pass) : cp 3 : jr z,.follow		; проходы 0 и 1 — целые файлы, 4 — целые, но чьи записи
	ld	a,(walk_mode) : cp 2			;   на вид старые, 2 — остальные, 3 — все
	call	z,rec_real				; из режимов 2, 4 и 9 rec_ok нужен первому
	call	class_test : ld a,2 : jr z,.rank
	ld	a,(dir_solid) : or a : ld a,1 : jr nz,.rank
	ld	(old_found),a : ld a,4
.rank	ld	hl,xl_pass : cp (hl) : jr z,.follow
	dec	a : or (hl) : jr z,.follow		; в проходе 0 — те же файлы, что и в 1
.skip	pop	ix
	jp	.nfm
.follow	ld	a,(walk_mode) : cp 9 : jr z,.open
	call	follow_chain
	jr	.walked
.open	call	open_chain
.walked	pop	ix
	ld	a,(walk_mode) : cp 2 : jr z,.detect
	cp	3 : jr z,.fix3
	cp	9 : jr z,.class
	cp	11 : jr z,.outer
	cp	4 : jp nz,.nfm
	; --- режим 4: ремонт cross-link. follow_chain уже обрезал цепочку или записал место обрезки
	;     в таблицу (xl_note), а если она полна — отложил файл до следующего круга (xl_over).
	;     Остался файл, у которого чужой — первый же кластер ---
	ld	a,(v_xlempty) : or a : jp z,.nfm		; обрезанному размер выставит repair_size
	jr	.newsize					; длина цепочки — 0: файл станет пустым
.outer	; --- режим 11: файл цел, а в другой копии FAT его кластеров не достать? ---
	ld	a,(xl_last) : or a : jp z,.nfm
	ld	a,(ch_loop) : or a : jp nz,.nfm
	call	len_eq : jp nz,.nfm
	call	head_free : jp z,.nfm
	ld	a,1 : ld (lone),a
	jp	.nfm
.class	; --- режим 9: файл цел, если кластеров в цепочке — ровно на его размер (маркера конца
	;     может не быть).
	;     В проходе 2 — уже нет: этот файл не был целым, а подошла длина оттого, что его кольцо
	;     разомкнули. Целым его не считать, иначе он отнял бы кластер у того, кто цел ---
	call	len_eq : jr nz,.spoilt
	ld	a,(xl_pass) : cp 2 : call nz,class_set
	jp	.nfm
.spoilt	call	class_clear					; длина не та. Так бывает и у файла, что был целым: его
							;   кольцо разомкнул раньше другой файл
	jp	.nfm
.fix3	; --- режим 3: ремонт bad-size. Сперва конец цепочки: он должен быть EOC. Размер в записи
	;     меняется, только если он и после этого не подходит к длине цепочки: тогда это весь
	;     её объём (v_chainlen * размер кластера, но не больше 4 ГБ - 1) ---
	call	clean_bits
	call	size_bad : jp z,.nfm				; уже согласовано
	push	ix
	ld	a,(ch_broken) : or a : call nz,fix_end		; FAT последнего кластера = EOC
	pop	ix
	xor	a : ld (ch_broken),a				; конец цепочки верен. А размер?
	call	size_bad : jp z,.nfm
.newsize
	call	set_chain_size
	jp	.nfm
.detect	; --- режим 2: размер, конец цепочки или первый кластер неверны? Считаются в первом
	;     окне, общие кластеры — в своих. ---
	ld	a,(dh_need) : or a				; кластеры, нужные файлу, — на каталоге (dir_conflict)
	ld	hl,v_dhneed : call nz,inc32
	ld	a,(dh_head) : or a : jr z,.owned
	call	len_less					; цепочка короче размера — повреждён файл
	ld	hl,v_dhhead : call nc,inc32
.owned
	ld	a,(xl_hit) : or a : jr z,.single		; чужих кластеров в этом окне нет (круг сосчитан в v_xlink)
	ld	a,(xl_need) : ld hl,hurt : or (hl) : ld (hl),a	; без нужного кластера файл не цел
	ld	a,(ch_none) : or a : jr nz,.rated	; первый кластер файла свободен в обеих копиях: такой
							;   файл и в v_long не входит
	ld	a,(xl_extra) : or a : ld hl,v_extra : call nz,inc32
.rated
	ld	a,(dir_solid) : or a : jr nz,.solid
	inc	a : ld (fake),a
.solid	call	file_wrong
.single	ld	a,(detect_w0) : or a : jp z,.nfm
	ld	a,(ch_loop) : or a : ld hl,v_loops : call nz,inc32	; замкнутая цепочка: перекрёстная ссылка
	call	size_bad
	ld	hl,v_sizemis : jr nz,.count			; счётчик файлов с bad-size
	call	high_bits : call nz,inc32			; только для отчёта: это ошибка самой записи, а
							;   она у обеих копий FAT одна и та же. Какая копия верна,
							;   по ней не узнать (см. high_bits)
	ld	a,(ch_loop) : or a : jr nz,.judge
	ld	hl,v_chainlen : call is_zero32 : jr z,.vacant
	call	len_eq : jr nz,.judge			; за 4 ГБ: чинить нечего, но цепочка неверна
	ld	a,(rec_ok) : or a : jr nz,.nfm		; при xl_pass=3 rec_ok чужой, но v_held и не сравнивают
.held	ld	hl,v_held : ld de,v_chainlen : call add32	; запись на вид старая, а файл цел
	jr	.nfm
.vacant	ld	a,(dir_solid) : or a : jr z,.nfm		; пустой файл: и размер, и номер кластера — 0
	call	good_name
	ld	hl,v_empty : call z,inc32
	jr	.nfm
.count	call	inc32
.judge	ld	a,(rec_ok) : or a : jr z,.old
	ld	(misfit),a
	call	file_wrong
	call	len_eq : jr z,.nfm				; лишних кластеров нет: неверен конец цепочки или, у
							;   файла нулевого размера, номер первого кластера
	ld	a,(ch_none) : or a : jr nz,.nfm
	call	len_less : jr c,.nfm				; короче размера: данных меньше, это в v_data
	ld	hl,v_long : call inc32				; лишние кластеры: чужие — сосчитаны в v_extra
	jr	.nfm
.old	call	len_eq : jr nz,.unfit
	ld	a,(ch_loop) : or a : jr nz,.nfm
	call	head_free : jr nz,.held				; длина верна, и данные файла целы
	jr	.nfm
.unfit	ld	hl,v_oldbad : call inc32			; запись на вид старая и с FAT не сходится
	; Claude - 2026-12-27 - end
.nfm
	pop	bc
	jr	.pnext
.pdir
	call	is_dot : jr z,.pnext			; пропустить "." и ".."
	push	bc
	ld	hl,v_dircnt : call inc32
	call	queue_dir				; поставить подкаталог в очередь BFS
	ld	a,(walk_mode) : cp 2 : call z,dir_name
	ld	a,(walk_mode) : cp 3 : call z,clean_bits
	pop	bc
.pnext
	ld	de,32 : add ix,de
	dec	b : jp nz,.pe			; (тело цикла > 128 байт, djnz не достанет)
	or	a					; CF=0, не конец каталога
	ret
.enddir
	scf
	ret

; Claude - 2026-12-27 - begin
;--- free_twice: последний кластер каталога помечен свободным. В другой копии FAT занят —
;    значит, испорчена эта, и записи в нём настоящие: dir_brk не 0. Свободен и там — записи
;    могли остаться от удалённых файлов.
free_twice:
	ld	hl,v_fatmis : call is_zero32 : ret z	; о различиях копий ничего не известно: копия одна, они
							;   одинаковы или ещё не сверены (compare_fat — в SPACE)
	ld	hl,v_markclus : ld de,v_prevclus : call copy32
	call	other_free : ret z
	ld	hl,dir_brk : inc (hl)
	ret

;--- other_free: Z, если кластер v_markclus свободен в другой копии FAT. Портит v_markclus.
other_free:
	ld	a,(src_fat) : xor 1 : call fat_select
	call	fat_next_cached
	ld	a,(src_fat) : xor 1 : call fat_select
	ld	a,(fat_end) : cp 2
	ret

;--- rec_real: rec_ok не 0, если запись с первым кластером v_markclus — настоящая: записям
;    этого кластера каталога можно верить (dir_solid) или её первый кластер занят здесь и
;    свободен в другой копии FAT: та не обновлялась, и о новом файле в ней не известно.
;    Портит v_tmp и v_tmp2, сохраняет v_markclus и IX.
rec_real:
	ld	a,(dir_solid) : ld (rec_ok),a
	or	a : ret nz
	ld	hl,v_fatmis : call is_zero32 : ret z	; сравнить не с чем или копии ещё не сверены
	call	markclus_valid : ret c
	push	ix
	ld	hl,(v_markclus) : push hl : ld hl,(v_markclus+2) : push hl
	call	fat_next_cached
	pop	de : pop hl : push hl : push de
	ld	(v_markclus),hl : ld (v_markclus+2),de
	ld	a,(fat_end) : cp 2 : jr z,.old
	call	other_free : jr nz,.old
	ld	a,1 : ld (rec_ok),a
.old	pop	hl : ld (v_markclus+2),hl : pop hl : ld (v_markclus),hl
	pop	ix
	ret

;--- dir_name: режим 2 — имя подкаталога IX в v_empty, а лишние биты в номере его первого
;    кластера — в v_sizemis. Один раз: в первом окне и в первом его обходе (там xl_pass 1 или 3)
dir_name:
	ld	a,(xl_pass) : rra : ret nc
	ld	a,(detect_w0) : or a : ret z
	call	high_bits
	ld	hl,v_sizemis : call nz,inc32
	ld	a,(rec_ok) : or a : ret z			; решил queue_dir
	call	good_name : ret nz
	ld	hl,v_empty : jp inc32

;--- file_wrong: файл v_filecnt — с ошибкой: v_errors++, но в скольких бы окнах её ни нашли —
;    один раз. Файлы сверх 131072-го не помнятся: с общими кластерами такая копия по числу
;    ошибок не сравнивается (deep_check), а без них об ошибке файла сообщает одно окно.
file_wrong:
	ld	a,ERR_PAGE : call file_bit
	jr	c,.new
	ld	a,(hl) : and c : jr nz,.done
	ld	a,(hl) : or c : ld (hl),a
.new	ld	hl,v_errors : call inc32
.done	jp	page_test.back

; Claude - 2026-12-29 - begin
;--- first_clus: v_markclus = первый кластер файла или каталога из записи IX. Младшее слово
;    номера — в байтах 26-27, старшее — в 20-21. Номер кластера в FAT32 — 28 бит, а 4 старших
;    бита поля должны быть нулями. WC на них не смотрит: файл с номером #10000003 он читает
;    с кластера 3. Поэтому и здесь они отброшены: иначе цепочка такого файла показалась бы
;    ничьей, и ремонт освободил бы его данные. Портит AF.
first_clus:
	ld	a,(ix+26) : ld (v_markclus+0),a
	ld	a,(ix+27) : ld (v_markclus+1),a
	ld	a,(ix+20) : ld (v_markclus+2),a
	ld	a,(ix+21) : and #0F : ld (v_markclus+3),a
	ret

;--- high_bits: NZ, если в записи IX эти 4 бита — не нули. В режиме 2 это ошибка записи
;    (v_sizemis), как и неверный размер: другие системы такой файл могут не открыть. Копии FAT
;    по ней не сравниваются: сектор каталога у них общий, и ошибка в нём ни об одной копии не
;    говорит. Но само число v_sizemis у копий бывает разным: если каталог в одной из них
;    обрывается раньше, до записи с ошибкой по ней не дойти
high_bits:
	ld	a,(ix+21) : and #F0
	ret

;--- clean_bits: режим 3 — обнулить их. Больше в записи ничего не меняется. Портит AF
clean_bits:
	call	high_bits : ret z
	xor	(ix+21) : ld (ix+21),a			; остались младшие 4 бита
	ld	a,1 : ld (ds_dirty),a
	ret
; Claude - 2026-12-29 - end

;--- queue_dir: подкаталог, на который указывает запись IX, — в очередь
queue_dir:
	call	first_clus
	call	rec_real
	ld	hl,v_tmp : ld de,v_markclus : call copy32
	jp	enqueue

;--- is_dot: Z, если запись IX — "." или "..". Имя, начатое точкой, — ещё не они:
;    каталог с испорченной первой буквой не должен пропасть из обхода. Сами "." и ".." плагин
;    пропускает: они указывают на каталоги, которые он обходит и без них, и номера кластеров в
;    них не проверяет — ни на верность, ни на лишние старшие биты. Пропускает он и такую запись
;    размером 0 без признака каталога, но в числе файлов она есть. Сохраняет BC, портит HL.
is_dot:
	ld	a,(ix+0) : cp '.' : ret nz
	push	bc
	push	ix : pop hl
	inc	hl
	ld	a,(hl) : cp '.' : jr nz,.blank
	ld	a,' '
.blank	ld	b,10
.next	cp	' ' : jr nz,.done
	inc	hl : ld a,(hl)
	djnz	.next
	xor	a
.done	pop	bc
	ret

;--- good_name: Z, если запись IX похожа на запись файла: в имени только разрешённые знаки,
;    неиспользуемые биты — нули. Размер 0 бывает и у чужих данных.
good_name:
	ld	a,(ix+0) : cp ' ' : jr z,.bad
	ld	a,(ix+11) : and #C0 : ret nz
	ld	a,(ix+12) : and #E7 : ret nz
	push	ix : pop de
	ld	b,11
	ld	a,(de) : cp #05 : jr nz,.next		; первая буква #05 — это #E5
	inc	de : dec b
.next	ld	a,(de) : inc de
	cp	' ' : jr c,.bad
	cp	'a' : jr c,.sign
	cp	'z' + 1 : jr c,.bad
.sign	ld	hl,.signs : push bc
	ld	bc,.signs_e - .signs : cpir
	pop	bc
	jr	z,.bad
	djnz	.next
	xor	a : ret
.bad	or	1 : ret
.signs	db	#22,"*+,./:;<=>?[",#5C,"]|"
.signs_e

;--- size_bad: NZ, если у файла IX после follow_chain размер не равен цепочке, она оборвалась
;    на свободной, плохой или несуществующей записи (ch_broken) или при пустой цепочке записан
;    первый кластер. Замкнутая цепочка сама по себе — не эта ошибка, а перекрёстная ссылка
;    (ch_loop): здесь длина такой цепочки — число её разных кластеров. Если цепочка длиннее
;    4 ГБ, верен размер в 4 ГБ - 1: больший в запись каталога не поместится. Портит v_tmp2.
size_bad:
	ld	a,(ch_broken) : or a : ret nz
	call	len_eq : jr nz,.longest
	call	is_zero32 : jr nz,.good
	ld	hl,v_headclus : jp is_zero32			; уже без лишних битов (first_clus)
.longest
	ld	a,(ix+28) : and (ix+29) : and (ix+30) : and (ix+31)
	inc	a : ret nz				; размер — не 4 ГБ - 1
	ld	hl,v_explen : ld de,v_chainlen : call deep_check.less : ret nc
.good	xor	a
	ret

;--- len_eq: Z (и A=0), если в цепочке столько кластеров, сколько нужно по размеру. HL = v_chainlen
;    len_less: CF=1, если меньше; а во время обхода — если кластер номер v_chainlen (с нуля)
;    по размеру нужен. Портит v_tmp2.
len_eq:
	ld	hl,v_chainlen : ld de,v_explen : jp cmp4
len_less:
	ld	hl,v_chainlen : ld de,v_explen : jp deep_check.less

;--- head_free: Z, если вся цепочка — один кластер, и он помечен свободным: файл, верно, удалён
head_free:
	ld	a,(ch_broken) : cp 2 : ret nz
	ld	hl,v_prevclus : ld de,v_headclus : jp cmp4

;--- fix_end: цепочка кончается не EOC: записать EOC её последнему кластеру
;    (v_prevclus). Был помечен свободным -> v_fixfree++. Портит IX.
fix_end:
	ld	hl,v_truncclus : ld de,v_prevclus : call copy32
	call	set_fat_eoc
	ld	a,(ch_broken) : cp 2 : ret nz
	ld	hl,v_fixfree : jp inc32

;--- set_chain_size: в запись файла IX — размер v_chainlen кластеров (не больше
;    4 ГБ - 1), а без цепочки ещё и первый кластер 0. Ставит ds_dirty.
set_chain_size:
	ld	hl,v_tmp2 : ld de,v_chainlen : call copy32
	ld	a,(v_log2spc) : add a,9 : ld b,a
.shl	call	shl32_1 : jr c,.max : djnz .shl
	jr	.put
.max	ld	hl,#FFFF : ld (v_tmp2),hl : ld (v_tmp2+2),hl
.put	ld	a,(v_tmp2+0) : ld (ix+28),a
	ld	a,(v_tmp2+1) : ld (ix+29),a
	ld	a,(v_tmp2+2) : ld (ix+30),a
	ld	a,(v_tmp2+3) : ld (ix+31),a
	ld	a,1 : ld (ds_dirty),a
	ld	hl,v_chainlen : call is_zero32 : ret nz
	ld	(ix+20),a : ld (ix+21),a : ld (ix+26),a : ld (ix+27),a
	ret
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; parse_orphan — обработать 16 записей каталога в режимах 5 (сосчитать осиротевшие LFN),
;   6 (пометить их удалёнными) и 7 (только поставить подкаталоги в очередь).
;   Длинное имя файла (LFN) лежит в нескольких записях подряд («прогон», атрибуты #0F), а за
;   ними — обычная запись с коротким именем, и в LFN есть его контрольная сумма. Если такой
;   записи дальше нет или сумма другая, длинное имя осиротело: прежние версии WC при
;   удалении файла помечали только короткую запись (§5.8). Прогон может занимать несколько секторов и
;   кластеров: run_* помнят, где он начался. Новое имя (бит 6 номера) или номер не по
;   порядку начинают новый прогон, прежний остался без владельца.
;   Цепочки файлов здесь не проходятся.
;   Вых: CF=1 — каталог кончился, как у parse_dir_sector.
;---------------------------------------------------------------
; Claude - 2026-12-27 - begin
parse_orphan:
	ld	ix,sector_buf
	ld	b,16
.pe
	ld	a,(ix+0)
	cp	#E5 : jr z,.term		; удалённая -> терминатор прогона
	or	a : jp z,.end0			; 0x00 -> конец каталога
	ld	a,(ix+11) : cp #0F : jr nz,.term	; не LFN -> терминатор
	ld	a,(walk_mode) : cp 7 : jp z,.pnext	; здесь нужны только каталоги; прогонов тогда не будет
	; --- запись LFN: продлить прогон или начать новый ---
	ld	a,(run_len) : or a : jr z,.start
	bit	6,(ix+0) : jr nz,.split
	ld	a,(run_ord) : dec a : cp (ix+0) : jr z,.add	; номера частей идут подряд вниз
.split	call	orph_here
.start	push	bc
	ld	hl,run_clus : ld de,v_curclus : call copy32
	pop	bc
	ld	a,(cl_seccnt) : ld (run_sec),a
	ld	a,16 : sub b : ld (run_slot),a
.add	ld	a,(ix+13) : ld (run_csum),a		; контрольная сумма: сверяется у последней части, как в WC
	ld	a,(ix+0) : and #BF : ld (run_ord),a	; с битом 7 номер негоден: до 1 счёт не дойдёт
	ld	hl,run_len : inc (hl)			; не больше 64 записей
	jr	.pnext
.term
	ld	a,(run_len) : or a : jr z,.t_after	; нет висящего прогона -> просто обработать терминатор
	ld	a,(ix+0) : cp #E5 : jr z,.orph		; удалён -> не владелец -> прогон осиротел
	ld	a,(ix+11) : and #08 : jr nz,.orph	; метка тома -> не владелец -> осиротел
	push	bc				; кандидат-владелец: сверить контрольную сумму его имени
	push	ix : pop hl			; HL -> 11-байтовое имя короткой записи
	call	lfn_checksum			; A = сумма
	pop	bc
	ld	hl,run_csum : cp (hl) : jr nz,.orph
	ld	a,(run_ord) : dec a : jr z,.valid	; сумма верна, рядом часть 1 -> это владелец
.orph
	call	orph_here			; сосчитать прогон, а в режиме 6 — пометить удалённым
.valid
	ld	hl,0 : ld (run_len),hl		; прогон разрешён
.t_after
	ld	a,(ix+0) : cp #E5 : jr z,.pnext		; удалённую -> пропустить
	ld	a,(ix+11) : and #08 : jr nz,.pnext	; метка тома -> пропустить (LFN сюда не доходят)
	ld	a,(ix+11) : and #10 : jr z,.pnext	; не каталог (файл) -> в orphan-режиме не считаем
	call	is_dot : jr z,.pnext			; "." и ".." -> пропустить
	push	bc				; подкаталог -> в очередь BFS
	call	queue_dir
	pop	bc
.pnext
	ld	de,32 : add ix,de
	dec	b : jp nz,.pe			; (тело > 128 байт -> jp, не djnz)
	or	a				; CF=0; прогон переносится в следующий сектор
	ret
.end0
	ld	a,(run_len) : or a
	call	nz,orph_resolve			; висящий прогон перед 0x00 -> владельца нет -> осиротел
	scf
	ret

;--- orph_here: orph_resolve посреди разбора сектора — ремонт занимает sector_buf,
;    поэтому текущий сектор каталога читается заново. Сохраняет BC и IX.
orph_here:
	call	orph_resolve
	ld	a,(walk_mode) : cp 6 : ret nz
	push	bc : push ix
	di
	ld	hl,(v_clussec) : ld de,(v_clussec+2)
	ld	ix,sector_buf : call sd_read_sector
	ei
	pop	ix : pop bc
	ret

;---------------------------------------------------------------
; orph_resolve — прогон из run_len записей осиротел.  Режим 5: v_orphrun++, v_orphlfn += run_len.
;   Режим 6: пометить его записи #E5 на диске (портит sector_buf), v_orphfix += run_len.
;   Вых: run_len=0.  Сохраняет BC и IX.
;---------------------------------------------------------------
orph_resolve:
	push	bc : push ix
	ld	a,(walk_mode)
	cp	6 : ld hl,v_orphfix : jr z,.cnt	; режим 6 -> счётчик исправленных
	ld	hl,v_orphrun : call inc32
	ld	hl,v_orphlfn			; режим 5 -> счётчик найденных
.cnt	ld	de,run_len : call add32
	ld	a,(walk_mode) : cp 6 : call z,erase_run
	ld	hl,0 : ld (run_len),hl
	pop	ix : pop bc
	ret

;--- erase_run: пометить удалёнными run_len записей LFN, начиная с кластера run_clus,
;    сектора run_sec (сколько их осталось в кластере, считая этот) и записи run_slot.
erase_run:
	ld	hl,v_markclus : ld de,run_clus : call copy32
	ld	hl,(run_len) : ld (er_left),hl
.sector
	ld	hl,v_tmp : call zero32
	ld	a,(run_sec) : ld b,a : ld a,(v_spc) : sub b : ld (v_tmp),a	; номер сектора в кластере
	ld	hl,er_lba : ld de,v_markclus : call clus_lba
	ld	de,v_tmp : call add32
	di
	ld	hl,(er_lba) : ld de,(er_lba+2)
	ld	ix,sector_buf : call sd_read_sector
	ei
	ld	a,(run_slot) : ld c,a
	ld	l,a : ld h,0
	add	hl,hl : add hl,hl : add hl,hl : add hl,hl : add hl,hl	; <<5 = *32 (размер записи)
	ld	de,sector_buf : add hl,de
	push	hl : pop ix			; IX -> первая запись прогона в секторе
	ld	a,16 : sub c : ld b,a		; B = записей до конца сектора
	xor	a : ld (run_slot),a		; следующие секторы — с начала
	ld	hl,(er_left) : ld de,32
.entry	ld	a,(ix+11) : cp #0F : jr nz,.next	; страховка: метим только настоящие LFN-записи
	ld	(ix+0),#E5
.next	add	ix,de
	dec	hl : ld a,h : or l : jr z,.write
	djnz	.entry
.write	ld	(er_left),hl
	di
	ld	hl,(er_lba) : ld de,(er_lba+2)
	ld	ix,sector_buf : call sd_write_sector
	ei
	ld	hl,(er_left) : ld a,h : or l : ret z
	ld	hl,run_sec : dec (hl) : jp nz,.sector
	ld	a,(v_spc) : ld (hl),a
	call	fat_next_cached
	jp	nc,.sector
	ret						; страховка: конца цепочки здесь быть не может, все записи
							;   прогона только что прочитала parse_orphan
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; lfn_checksum — HL -> 11-байтовое имя короткой записи.  Вых: A = контрольная сумма
;   LFN (стандарт FAT: 11×(rotate-right через RRCA; += байт)). HL продвигается на 11.
;   Считается так же, как LNCRC в ядре WC (CORE32). Одной верной суммы мало: рядом с короткой
;   записью должна лежать часть 1 длинного имени — это проверяет parse_orphan.
;   Портит B, C.
;---------------------------------------------------------------
lfn_checksum:
	ld	b,11 : ld c,0
.l	ld	a,c : rrca : add a,(hl) : ld c,a : inc hl : djnz .l
	ret

;---------------------------------------------------------------
; enqueue — поставить в очередь каталог, чей первый кластер — в v_tmp. Номер не с этого тома
;   в очередь не идёт: бит 0 в tree_bad. Вместе с номером хранится, какая о нём запись (IX).
; dequeue — взять из начала очереди номер кластера в v_curdir
;---------------------------------------------------------------
; Очередь — кольцо: q_head — первый занятый элемент, q_tail — первый свободный, за последним
; элементом идёт нулевой. Равные q_head и q_tail — очередь пуста, поэтому один элемент всегда
; свободен: ждать могут MAXDIRS-1 = 8191 каталогов. Элемент — 4 байта, и 8192 элемента
; занимают две страницы по 16 КБ. Больше не помещается: ставится q_overflow, каталог
; пропущен, и ремонт отказывается что-либо освобождать — в пропущенном могли быть живые файлы.
	IFNDEF DIRQ_PAGE0
DIRQ_PAGE0	equ	3			; страница плагина 3: элементы 0..4095, окно #C000
	ENDIF
	IFNDEF DIRQ_PAGE1
DIRQ_PAGE1	equ	4			; страница плагина 4: элементы 4096..8191
	ENDIF
	IFNDEF MAXDIRS
MAXDIRS	equ	8192
	ENDIF
	ASSERT MAXDIRS == 8192, "очередь каталогов — ровно две страницы по 4096 элементов"
	ASSERT DIRQ_PAGE1 == DIRQ_PAGE0+1, "страницы очереди каталогов обязаны идти подряд"
enqueue:
	call	tmpclus_valid
	jr	nc,.valid
	; Claude - 2026-12-27: содержимое каталога недостижимо и показалось бы потерянным
	ld	hl,tree_bad : set 0,(hl)
	ret
.valid
	ld	hl,(q_tail) : call queue_next		; HL = следующий хвост с заворотом
	push	hl
	ld	de,(q_head) : or a : sbc hl,de
	pop	hl
	jr	z,.qfull				; следующий == голова -> кольцо заполнено
	push	hl					; сохранить следующий хвост
	ld	hl,(q_tail)
	call	queue_map_slot				; HL = адрес элемента, его страница — в окне #C000
	ex	de,hl					; DE = приёмник
	ld	hl,v_tmp : ld bc,4 : ldir
	; Claude - 2026-12-28: номер кластера — 28-битный, и в старшем из его четырёх байт есть
	; место для признаков. Бит 7 этого байта — запись о каталоге старая (rec_real); бит 6 —
	; она в кластере, который помечен свободным, а другая копия FAT, если она есть и уже
	; сверена, не говорит обратного (free_twice), или путь к ней идёт через такую; бит 5 —
	; у номера в ней были лишние биты (high_bits); бит 4 — она лежит там же, где старые
	; (dir_solid=0), пусть сама и новая. Снимет их dir_walk
	ld	a,(rec_ok) : sub 1 : sbc a,a : and #80 : ld b,a
	call	high_bits : jr z,.clean
	set	5,b
.clean	ld	a,(dir_solid) : or a : jr nz,.solid
	set	4,b
.solid	ld	a,(dir_loose) : and #40 : or b
	ex	de,hl : dec hl : or (hl) : ld (hl),a
	call	queue_restore_w3
	pop	hl : ld (q_tail),hl
	ret
.qfull	ld	a,1 : ld (q_overflow),a			; дерево шире кольца -> ремонт небезопасен
	ret
dequeue:
	ld	hl,(q_head)
	call	queue_map_slot				; HL = адрес элемента, его страница — в окне #C000
	ld	de,v_curdir : ld bc,4 : ldir
	call	queue_restore_w3
	ld	hl,(q_head) : call queue_next : ld (q_head),hl
	ret

;--- queue_map_slot: подключить страницу элемента HL и вернуть его адрес в HL.
;    4096 четырёхбайтовых элементов ровно заполняют одну 16-КБ страницу.
;    Номер страницы, которая была в окне 3 (#C000), запоминается: её вернёт queue_restore_w3.
queue_map_slot:
	ld	a,(WC_PG3) : ld (q_saved_pg3),a
	ld	a,DIRQ_PAGE0
	bit	4,h					; индекс >= #1000 -> вторая страница
	jr	z,.page_ready
	ld	a,DIRQ_PAGE1
.page_ready
	res	4,h					; смещение элемента внутри страницы 0..4095
	push	hl
	call	MNGC_PL					; API подключает страницу и пишет её номер в WC_PG3
	pop	hl
	add	hl,hl : add hl,hl			; индекс внутри страницы * 4
	ld	de,#C000 : add hl,de
	ret

;--- queue_restore_w3: вернуть в окно 3 (#C000) страницу, которая была там до queue_map_slot
;    (или до prog_redraw). MNGC_PL понимает номера страниц плагина, #FE (экран) и #FF (шрифт),
;    а q_saved_pg3 — номер физической страницы, любой, поэтому порт и копия его значения для
;    WC пишутся напрямую.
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
;   Вых: CF=1 если EOC/невалидно (стоп цепочки): v_curclus прежний, он нужен fix_end;
;        CF=0 если есть следующий кластер
;---------------------------------------------------------------
read_fat_next:
	; Claude - 2026-12-27: через кэш сектора FAT — цепочка читается до конца и после
	; маркера 0x00, без лишнего чтения FAT на каждый каталог
	ld	hl,v_markclus : ld de,v_curclus : call copy32
	call	fat_next_cached
	ret	c
	ld	hl,v_curclus : ld de,v_markclus : call copy32
	or	a					; CF=0 (есть следующий кластер)
	ret

;--- tmpclus_valid: CF=1 если v_tmp вне допустимого диапазона 2..totalClusters+1.
;    Её вызывает сама enqueue, раньше чем займёт место в очереди: мусор из записи каталога не
;    попадёт в обход и не станет адресом на диске. Проверяется ею и корень из BPB.
tmpclus_valid:
	ld	a,(v_tmp+1) : or a : jr nz,.max
	ld	a,(v_tmp+2) : or a : jr nz,.max
	ld	a,(v_tmp+3) : or a : jr nz,.max
	ld	a,(v_tmp+0) : cp 2 : ret c
.max	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : call inc32		; последний валидный кластер = totalClusters + 1
	ld	hl,v_tmp2 : ld de,v_tmp : call sub32
	ret						; CF=1 — номер больше последнего кластера

;---------------------------------------------------------------
; detect_walk — только чтение: сколько у кластеров лишних владельцев (v_xlink: общий у трёх
;   файлов даёт 2, замкнутая цепочка — ещё 1), и у скольких файлов и каталогов цепочка не
;   годится (v_sizemis): оборвалась на записи, которая не ссылка и не EOC, или, у файла, её
;   длина не равна размеру, делённому на размер кластера с округлением вверх. Длина замкнутой
;   цепочки — число её разных кластеров. Особые случаи — у size_bad. Туда же идут записи
;   с лишними битами в номере первого кластера (high_bits), даже если цепочка верна.
;   Идёт окнами, как и ремонт: карта (bitmap) помнит, какие кластеры окна уже заняты, и
;   второй владелец виден сразу. Длина цепочки от окна не зависит, она сверяется в первом.
;   Сама идея — как в check.c из dosfstools.
;   Попутно уточняет v_lost по карте (free_window в счётном режиме): оценка по размерам,
;   сделанная при скане, считает потерянными и лишние кластеры файлов, чья цепочка длиннее
;   размера.
;---------------------------------------------------------------
detect_walk:
	ld	hl,s_checking : ld (prog_lbl),hl		; метка прогресса ("Deep check:")
	ld	hl,q_overflow : bit 2,(hl) : jr z,.mine
	ld	(hl),0						; SPACE нажали снова: отказ был из-за другой копии
.mine	call	no_numbers : push af				; счётный обход до конца не дошёл
	; Claude - 2026-12-27 - begin
	ld	a,1
	ld	(dbm_on),a
	ld	(detect_w0),a				; в первом окне делаются проверки размера
	xor	a : ld (repair_aborted),a : ld (dh_bad),a
	ld	hl,dw_vars : ld de,dw_vars + 1 : ld bc,dw_vars_e - dw_vars - 1
	ld	(hl),a : ldir				; итоги копии — с нуля
	ld	hl,v_dhneed  : call zero32
	ld	hl,v_dhhead  : call zero32
	ld	hl,v_lostend : call zero32
	ld	hl,v_lostbm  : call zero32
	ld	hl,v_dscan   : call zero32
	ld	a,ERR_PAGE   : call bm_clear_page
	call	screen_back
	; 100% прогресса — сколько кластеров предстоит пройти. Пусть R — занятые без потерянных
	; (каталоги в них уже есть), D — кластеры каталогов, W — число окон, F — секторы FAT, которые
	; прочитает счётный проход. Каталоги читаются и для карты, и ради файлов, поэтому
	; обычно это (R + D) * W + F. Копии FAT различаются — файлы идут тремя обходами (1, 4 и 2), и
	; ещё один обход заранее делит их на целые и прочие (classify): (R + 3D) * W + F + R
	ld	hl,v_reach  : ld de,v_allocated : call copy32
	ld	hl,v_reach  : ld de,v_lost      : call sub32	; занятые без потерянных. При первом
							;   SPACE v_lost — лишь оценка по размерам файлов
							;   (guess_lost): неверны они — неточны и проценты
	ld	hl,v_fatmis : call is_zero32
	ld	a,3 : ld (xl_pass),a			; все файлы одним проходом
	jr	z,.total
	; Копии FAT различаются: сравнить их можно, только зная, кому ремонт оставит
	; общие кластеры, — сперва целые файлы, потом остальные (repair_xlink). Ступени 0
	; ремонта здесь нет: когда целый файл вошёл в начало другого целого, ошибка пишется на
	; счёт того из двух, кто в каталоге позже, а обрезан будет вошедший в чужое начало.
	ld	hl,v_xlwas : ld de,v_reach : call copy32
	ld	hl,v_reach : ld de,v_dirclus : call add32 : call add32	; и для обхода 4 (pass_four)
.total	ld	hl,v_reach  : ld de,v_dirclus   : call add32
	ld	a,1 : call window_total			; + секторы FAT счётного прохода
	pop	af : jr z,.whole
	; Счётный обход неполон. Или в каталогах больше 65535 кластеров, и он встал, или в очередь
	; поместились не все каталоги, и лишние пропущены; так бывает, когда каталоги идут по
	; кругу или их слишком много. То же ждёт и этот обход, а повтор он заметит только в том
	; окне, где лежит повторный кластер. Начать надо с окна, где счётный был последним
	; (v_curclus): если каталоги идут по кругу, он проходил там уже не раз.
	; Остальные окна не просматриваются: на большом томе это часы. Поэтому, когда круга нет, а к
	; каталогу просто ведут два пути, и каталогов при этом слишком много, повтор может лежать
	; в другом окне. Тогда вместо «дерево повреждено» ответ — «слишком большое»
	ld	hl,v_bmc : ld de,v_curclus : call copy32
.seek	call	bm_addr : jr nc,.plain
	call	window_next : jr .seek
.whole	ld	hl,v_fatmis : call is_zero32 : jr z,.plain
	ld	hl,v_dtotal : ld de,v_xlwas : call add_sat
	call	classify
	ld	a,1 : ld (xl_pass),a
.plain	ld	a,BM_PAGE : call MNGC_PL			; карту — в окно 3 на время обхода
.win
	call	window_left : jr c,.done		; том кончился
	; Каталоги занимают кластеры раньше файлов, как при ремонте: счёт не зависит от
	; порядка записей. Если к каталогу ведут два пути, этот обход прерван: ни чисел в
	; отчёте (no_numbers), ни ремонта не будет.
	call	bm_clear_all
	ld	a,7 : call walk
	call	no_numbers : jr nz,.done
	call	.no_old
	xor	a : ld (old_found),a
	ld	a,2 : call walk				; отметить кластеры этого окна и найти общие
	ld	a,(xl_pass) : dec a : jr nz,.counted
	call	.no_old					; в проходе 1 там были не старые записи (.none)
	call	pass_four : jr z,.nold
	ld	(xl_pass),a
	ld	a,2 : call walk
.nold	ld	a,2 : ld (xl_pass),a
	call	walk
	ld	a,1 : ld (xl_pass),a
.counted
	; Claude - 2026-12-27 - end
	xor	a : ld (detect_w0),a			; размер, конец цепочки и имя проверены: дальше — только
							;   то, что у каждого окна своё, то есть общие и
							;   потерянные кластеры и данные файлов
	ld	a,1 : ld (fw_count),a
	call	free_window				; счётный проход (без записи): lost окна -> v_lostbm
	xor	a : ld (fw_count),a
	call	window_next
	jr	.win
.no_old	ld	a,OLD_PAGE : call bm_clear_page
	ld	a,BM_PAGE : jp MNGC_PL
.done
	call	pass_done
	call	dir_conflict
	; уточнить v_lost bitmap-методом. При переполнении BFS-очереди карта достижимости
	; неполная (счёт завысил бы lost) -> оставить размерную оценку скана.
	ld	a,(q_overflow) : or a : ret nz
	ld	hl,v_lost  : ld de,v_lostbm : call copy32
	; Кому оставить общий кластер, решает класс файла, а помнится он для первых 131072
	ld	a,(tree_bad) : or a : ret nz
	ld	hl,v_xlink : call is_zero32 : ret z
	ld	hl,v_tmp   : ld de,v_filecnt : call copy32
	call	dec32
	ld	a,(v_tmp+2) : and #FE : ld hl,v_tmp+3 : or (hl) : ret z
	ld	a,2 : ld (q_overflow),a
	ret

;---------------------------------------------------------------
; repair_size — один проход по дереву (walk_mode 3, карта не нужна): если длина цепочки файла
;   не подходит к его размеру (size_bad), в каталог пишется размер по цепочке: число её
;   кластеров, умноженное на размер кластера, но не больше 4 ГБ - 1 (set_chain_size).
;   Верной считается цепочка: где в последнем кластере кончались данные, уже не узнать.
;   Цепочке файла или каталога, которая кончилась не EOC, он дописывается (fix_end). Лишние
;   биты в номере первого кластера стираются (clean_bits), даже если остальное верно.
;   Кластеры не освобождаются.
;---------------------------------------------------------------
repair_size:
	ld	hl,s_fixsize : ld (prog_lbl),hl
	ld	hl,v_fixfree : call zero32
	call	one_pass
	ld	a,3 : call walk
	jp	prog_full				; финальные 100%

; Claude - 2026-12-27 - begin
;--- one_pass: прогресс одного прохода по дереву без карты: 100% — это все занятые кластеры, на
;    экране 0%. Зовётся только при ремонте: потерянные кластеры к этому времени освобождены
one_pass:
	ld	hl,v_dscan  : call zero32
	ld	hl,v_dtotal : ld de,v_allocated : call copy32
	jp	window_total.units

;--- classify: отметить в CLASS_PAGE целые файлы. Подключает BM_PAGE. Диск не меняет;
;    замкнутая цепочка у каждого файла считается разомкнутой перед первым повтором.
classify:
	ld	a,CLASS_PAGE : call bm_clear_page
	ld	a,BM_PAGE : call MNGC_PL
	ld	a,3 : ld (xl_pass),a
	ld	a,9
;--- walk: dir_walk в режиме A
walk:
	ld	(walk_mode),a
	call	dir_walk
	xor	a : ld (walk_mode),a
	ret
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; repair_xlink — проход окнами (walk_mode 4), снимающий перекрёстные ссылки (cross-link):
;   первая цепочка, занявшая кластер, его сохраняет; следующая, дойдя до него, обрезается:
;   предыдущий её кластер получает EOC; если общий кластер у неё первый, файл становится
;   пустым. Размеры правит repair_size после него. Данные общего кластера верны не больше
;   чем у одного файла, поэтому второй теряет хвост. Окна и карта — как у detect_walk.
;   Claude - 2026-12-27 - begin
;   Цел файл, у которого в цепочке ровно столько кластеров, сколько нужно для его размера
;   (байты делятся на размер кластера с округлением вверх); это решается один раз, до обрезок.
;   Файлы идут тремя группами: целые, затем целые, чьи записи на вид старые (dir_solid=0),
;   затем остальные. В этом порядке размыкаются замкнутые цепочки: место разрыва зависит от
;   того, с какого кластера в круг войти. Кто после чужого разрыва стал короче размера,
;   больше не цел. Кластеры каталогов заняты всегда. Ступень 0: цепочка целого файла не
;   должна проходить через каталог и через начало другого целого файла — запись каталога
;   надёжнее ссылки FAT. Файлов со старыми на вид записями она не касается, и начала их не
;   защищены. Ступень 1: общий кластер — тому, кто раньше, в порядке тех же трёх групп.
;   Старая на вид запись здесь — та, у которой dir_solid=0 (какие это кластеры каталогов,
;   сказано у самой переменной): обычно она лежит в продолжении каталога, которое свободно.
;   Пусть даже она новая по rec_real (rec_ok=1). Тот признак отвечает на другой вопрос: идут
;   ли данные файла в счёт, когда сравниваются копии FAT. А спор за кластеры решает dir_solid.
;---------------------------------------------------------------
repair_xlink:
	ld	hl,s_fixxl : ld (prog_lbl),hl
	ld	hl,'0' * 256 + ' ' : ld (s_fixxl_n - 1),hl
	call	.begin
	call	classify
	ld	hl,v_loops : call is_zero32 : jr z,.opened
	call	prog_full
	call	.begin
	ld	hl,v_dtotal : ld de,v_dirclus : call add_sat	; их пройдут три обхода: 1, 4
	call	add_sat						;   (если он нужен, pass_four) и 2
	xor	a : ld (old_found),a
	inc	a : call .open
	call	pass_four : call nz,.open
	ld	a,2 : call .open
.opened	call	prog_full
	xor	a : call .stage
	ld	a,1
.stage	ld	(xl_stage),a
.round	; повторяется, если в таблицу мест обрезки поместились не все файлы (bitmap.asm)
	call	.shown
	xor	a : ld (xl_count),a : ld (xl_live),a : ld (xl_over),a : ld (dbm_on),a
	ld	hl,v_dscan : call zero32
	; 100% прогресса = число окон * (занятые кластеры и ещё дважды каталоги, а на этапе 1 —
	; трижды: там есть место и обходу 4)
	ld	hl,v_reach  : ld de,v_allocated : call copy32	; потерянные уже освобождены
	ld	de,v_dirclus : call add32 : call add32
	ld	a,(xl_stage) : or a : call nz,add32
	xor	a : call window_total
	ld	a,BM_PAGE : call MNGC_PL		; карту — в окно 3
.win	call	window_left : jr c,.done		; том кончился
	ld	a,(xl_stage) : or a : jr nz,.claim
	inc	a : ld (dbm_on),a			; каталоги — и в HEAD_PAGE, CONT_PAGE
	call	bm_clear_all
	call	.dirs
	ld	a,8 : call walk
	xor	a
	jr	.last
.claim	call	bm_clear
	call	.dirs
	ld	(old_found),a				; 0
	inc	a : call .pass
	call	pass_four : call nz,.pass
	ld	a,2
.last	call	.pass
	call	window_next
	jr	.win
.dirs	ld	a,7 : call walk
	ld	(dbm_on),a				; 0
	ret
.open	ld	(xl_pass),a
	ld	a,9 : jp walk
.pass	ld	(xl_pass),a
	ld	a,4 : jp walk
.done	call	pass_done
	ld	a,(xl_live) : or a : jr z,.cut
	; проход обрезки: только файлы из таблицы, карта уже не нужна
	call	.begin
	ld	a,XL_PAGE : call MNGC_PL		; на весь проход
	ld	a,1 : ld (xl_apply),a
	ld	a,4 : call walk
	ld	(xl_apply),a				; 0
	call	pass_done
.cut	ld	a,(xl_over) : or a : ret z
	jp	.round

.begin	call	.shown
	jp	one_pass
;--- .shown: проценты пойдут сначала — следующий номер в метке
.shown	ld	hl,s_fixxl_n : ld a,(hl)
	cp	'9' : jr nz,.digit
	dec	hl : ld a,(hl)
	cp	'9' : ret z				; больше 99 не поместится
	or	'0' : inc a : ld (hl),a			; десятки: из пробела — 1
	inc	hl : ld a,'0' - 1
.digit	inc	a : ld (hl),a
	ret
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; detect_orphan_lfn — обход дерева (режим 5, карта не нужна, только чтение): подсчёт
;   осиротевших LFN-записей в v_orphlfn. Быстрый (только записи каталогов), поэтому идёт
;   ещё при скане; deep_check повторяет его, когда выбирает из двух разных копий FAT (если
;   ремонт прервался и копия отмечена, выбирать не из чего, и число остаётся прежним).
;   dir_walk обнуляет v_filecnt и другие счётчики, поэтому при скане вызывается раньше
;   счётного обхода (режим 0), который заполнит их заново.
;---------------------------------------------------------------
detect_orphan_lfn:
	ld	hl,v_orphlfn : call zero32
	ld	hl,v_orphrun : call zero32
	ld	a,5

; Claude - 2026-12-29 - begin
;--- dirs_pass: обход одних каталогов в режиме A = 0, 5 или 6 (цепочек файлов эти режимы не
;    проходят). Если на экране уже отчёт — со своей строкой прогресса; 100% — столько кластеров
;    каталогов, сколько насчитал прошлый обход. По другой копии FAT их может оказаться больше,
;    и тогда до конца обхода стоит 99%. .label: то же с меткой HL
dirs_pass:
	ld	hl,s_chktree
.label	ld	(prog_lbl),hl
	push	af
	ld	hl,v_dscan  : call zero32
	ld	hl,v_dtotal : ld de,v_dirclus : call copy32
	ld	a,(in_report) : or a : call nz,window_total.units
	pop	af
	call	walk
	ld	a,(in_report) : or a : ret z
	jp	prog_full				; финальные 100%
; Claude - 2026-12-29 - end

;---------------------------------------------------------------
; repair_orphan_lfn — обход дерева (режим 6): пометить удалённой (первый байт #E5) каждую
;   осиротевшую LFN-запись, в каком бы секторе её прогон ни начался: секторы пишет
;   erase_run. Она занимает sector_buf, и если разбор текущего сектора ещё не кончен, его
;   заново читает orph_here. Остальные байты записи не меняются, FAT не трогается.
;   Вых: v_orphfix — сколько помечено.
;---------------------------------------------------------------
repair_orphan_lfn:
	ld	hl,v_orphfix : call zero32
	ld	hl,s_fixorph
	ld	a,6 : jr dirs_pass.label

;---------------------------------------------------------------
; writeback_dir — сбросить sector_buf обратно в текущий сектор каталога (v_clussec).
;   Вызывается из dir_walk, когда ремонт (режим 3 или 4) изменил запись.
;---------------------------------------------------------------
writeback_dir:
	di
	ld	hl,(v_clussec) : ld de,(v_clussec+2) : ld ix,sector_buf : call sd_write_sector
	ei
	ret

; Claude - 2026-12-27 - begin
;---------------------------------------------------------------
; check_tree — до ремонта пройти все каталоги (режим 7), только чтение.
;   Вых: tree_bad не 0 — к какому-то каталогу ведут два пути или петля, или первый его кластер
;          вне тома; q_overflow не 0 — обойдено не всё (почему — см. dir_walk);
;        repair_aborted=1 — и в том, и в другом случае: ремонта не будет.
;---------------------------------------------------------------
check_tree:
	ld	hl,s_chktree : ld (prog_lbl),hl
	xor	a : ld (tree_bad),a : ld (q_overflow),a : ld (dbm_on),a
	ld	hl,v_reach  : ld de,v_dirclus : call copy32
	ld	hl,v_dscan  : call zero32
	call	window_total				; A=0: free_window, которая читает FAT подряд, здесь нет
	ld	a,BM_PAGE : call MNGC_PL
.win	call	window_left : jr c,.done
	call	bm_clear
	ld	a,7 : ld (walk_mode),a
	call	dir_walk
	xor	a : ld (walk_mode),a
	ld	hl,(tree_bad) : ld a,h : or l : jr nz,.done
	call	window_next : jr .win
.done	call	pass_done
	ld	hl,(tree_bad) : ld a,h : or l : ret z
	ld	a,1 : ld (repair_aborted),a
	ret

;--- window_left: CF=1, если окно bitmap (v_winlo) начинается за последним кластером
window_left:
	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_winlo : jp sub32

;--- window_next: к следующему окну bitmap
window_next:
	ld	hl,v_winlo : ld de,c_window : jp add32

;--- window_total: знаменатель прогресса v_dtotal = v_reach * число окон, при A=1 ещё и
;    секторы FAT, которые прочитает free_window во всех окнах. Показывает начало шкалы с меткой
;    prog_lbl: это 0%, потому что v_dscan вызывающий обнулил. Вых: v_winlo=0, проход
;    начинается с первого окна. Это оценка: сумма больше #FFFFFFFF остаётся равной
;    #FFFFFFFF (add_sat), и тогда шкала дойдёт до 99% раньше конца, а нулевую prog_units
;    заменит единицей. На сам ремонт знаменатель не влияет.
window_total:
	push	af
	ld	hl,v_dtotal : call zero32
	ld	hl,v_winlo  : call zero32
	ld	hl,v_tmp2   : call zero32
.next	call	window_left : jr c,.sum
	ld	hl,v_dtotal : ld de,v_reach   : call add_sat
	ld	hl,v_tmp2   : ld de,c_freesec : call add32
	call	window_next : jr .next
.sum	ld	hl,v_winlo  : call zero32
	pop	af : or a : jr z,.units
	ld	hl,v_fatsz  : call copy_min
	ld	hl,v_dtotal : ld de,v_tmp2 : call add_sat
.units	call	prog_units
	jp	prog_redraw				; метка нового прохода видна сразу

;--- copy_min: v_tmp2 = меньшее из двух чисел: того, на которое указывает HL, и v_tmp2. Портит v_tmp
copy_min:
	push	hl
	ex	de,hl
	ld	hl,v_tmp : call copy32
	ld	de,v_tmp2 : call sub32			; v_tmp = (HL) - v_tmp2
	pop	de
	ret	nc
	ld	hl,v_tmp2 : jp copy32

;--- prog_full: показать 100%
prog_full:
	ld	hl,v_dscan : ld de,v_dtotal : call copy32
	ld	hl,prog_end : inc (hl)
	call	prog_redraw
	dec	(hl)
	ret
;--- pass_done: проход закончен — показать 100% и вернуть экран WC в окно #C000
;    Команды ret здесь нет нарочно: за call идёт следующая процедура, она и возвращается
pass_done:
	call	prog_full
;--- screen_back: подключить в окно #C000 текстовый экран WC: там могла быть карта кластеров
screen_back:
	ld	a,SCR_PAGE : jp MNGC_PL
prog_end	db	0				; 1 = проход закончен: prog_redraw можно показать 100%.
							;   Стоит, только пока prog_full её вызывает
; Claude - 2026-12-27 - end

;---------------------------------------------------------------
; repair_lost — освободить каждый потерянный кластер: в FAT он занят (и это не BAD), а дойти до
;   него ни от одной записи каталога нельзя. Идёт окнами: отметить в карте всё, до чего можно дойти
;   (dir_walk в режиме 1), и освободить занятые, но не отмеченные (free_window).
;   Вых: к v_recovered прибавлено, сколько освобождено (обнуляет её вызывающий).
;---------------------------------------------------------------
repair_lost:
	ld	hl,s_repairing : ld (prog_lbl),hl		; надпись перед процентами
	xor	a : ld (q_overflow),a
	ld	(fw_count),a				; free_window будет освобождать, а не только считать
	ld	hl,v_dscan : call zero32
	; 100% прогресса = кластеры, до которых можно дойти * число окон + секторы FAT. Сколько
	; таких кластеров, известно лишь примерно: занятые без потерянных (и BAD тут же)
	ld	hl,v_reach : ld de,v_allocated : call copy32
	ld	hl,v_reach : ld de,v_lost      : call sub32
	ld	a,1 : call window_total
	ld	a,BM_PAGE : call MNGC_PL				; карту — в окно 3 на время обхода
.win
	call	window_left : jr c,.done			; том кончился
	call	bm_clear
	ld	a,1 : call walk					; пометить достижимые кластеры этого окна
	; БЕЗОПАСНОСТЬ: если очередь каталогов переполнилась, карта достижимости НЕПОЛНАЯ.
	; Освобождение сейчас удалило бы живые файлы -> прерываем, это окно не записано.
	; Это страховка: check_tree только что обошла те же каталоги в том же порядке, и на
	; неизменном диске очередь переполнилась бы уже там.
	ld	a,(q_overflow) : or a : jr nz,.abort
	call	free_window
	call	window_next
	jr	.win
.done
	jr	pass_done
.abort
	ld	a,1 : ld (repair_aborted),a
	jr	screen_back

;---------------------------------------------------------------
; free_window - в пределах [winlo, winlo+WINDOW): обнулить запись FAT (младшие 28 бит, а старшие
;   4 бита оставить) каждого занятого, валидного, не-bad, недостижимого кластера; v_recovered +=
;   количество освобождённых. Пишется читаемая FAT, а вторая — только при зеркалировании и
;   не при fat_defer (тогда её перепишет finish_fats).
;   fw_count=1 (deep check): FAT НЕ меняется, только подсчёт: таких кластеров — в v_lostbm, а
;   тех из них, что кончают цепочку (EOC), — ещё и в v_lostend.
;---------------------------------------------------------------
free_window:
	; Окно начинается с кластера v_winlo, кратного 128, то есть с начала сектора FAT: номер этого
	; сектора (от начала FAT) = v_winlo / 128.
	; Последнее bitmap-окно почти всегда короче полного WINDOW_CLUSTERS: ограничиваем
	; проход остатком FATSz32, чтобы не читать за концом FAT область данных.
	ld	hl,v_fwsec : ld de,v_winlo : call copy32
	ld	b,7
.s1	ld	hl,v_fwsec : call shr32_1 : djnz .s1
	ld	hl,v_fwclus : ld de,v_winlo : call copy32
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
	ld	hl,v_dscan : call inc_max			; прогресс: ещё один сектор FAT
	ld	a,(v_dscan) : and 15 : call z,prog_redraw	; на экран — каждый 16-й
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
	ld	a,(ix+3) : and #0F : or (ix+0) : or (ix+1) : or (ix+2) : jp z,.fnext	; уже свободен (28 бит)
	; кластер >= 2 ?
	ld	a,(v_fwc+1) : or a : jr nz,.ge2
	ld	a,(v_fwc+2) : or a : jr nz,.ge2
	ld	a,(v_fwc+3) : or a : jr nz,.ge2
	ld	a,(v_fwc) : cp 2 : jr c,.fnext				; кластеры 0/1 зарезервированы
.ge2
	; кластер <= totalClusters+1 ?
	push	bc
	ld	hl,v_tmp : ld de,v_allocunits : call copy32
	ld	hl,v_tmp : call inc32
	ld	hl,v_tmp : ld de,v_fwc : call sub32
	pop	bc
	jr	c,.fnext						; за последним валидным кластером
	call	is_bad : jr z,.fnext					; маркер bad cluster (0x?FFFFFF7)
	; достижим ?
	push	bc
	ld	hl,v_bmc : ld de,v_fwc : call copy32
	call	bm_test
	pop	bc
	jr	c,.fnext						; вне окна (не должно случаться)
	jr	nz,.fnext						; достижим -> оставить
	; ПОТЕРЯН -> освободить (или только посчитать в счётном режиме deep check)
	ld	a,(fw_count) : or a : jr z,.dofree
	ld	hl,v_lostbm : call inc32
	; Claude - 2026-12-28: маркер конца — ещё одна потерянная цепочка
	ld	a,(ix+3) : and #0F : cp #0F : jr nz,.fnext
	ld	a,(ix+2) : and (ix+1) : inc a : jr nz,.fnext
	ld	a,(ix+0) : cp #F8
	ld	hl,v_lostend : call nc,inc32
	jr	.fnext
.dofree	xor	a : ld (ix+0),a : ld (ix+1),a : ld (ix+2),a
	ld	a,(ix+3) : and #F0 : ld (ix+3),a			; старшие 4 бита — не номер, сохранить
	ld	a,1 : ld (fw_dirty),a
	ld	hl,v_recovered : call inc32
.fnext
	ld	hl,v_fwc : call inc32
	ld	de,4 : add ix,de
	dec	b : jp nz,.fent
	; Записать сектор в ту FAT, по которой читается том. В другую копию — только при
	; включённом зеркалировании (mirror_on): при NumFATs=1 её нет, на расстоянии FATSz32 лежит
	; уже область данных, а при бите 7 в ExtFlags работает одна активная FAT, и остальные, хоть
	; бы и FAT0, вправе отличаться. Копии различались (fat_defer) — другую целиком
	; перепишет finish_fats
	ld	a,(fw_dirty) : or a : jr z,.nowr
	di
	ld	hl,(v_fwsec) : ld de,(v_fwsec+2)
	ld	ix,sector_buf : call sd_write_sector			; активная FAT
	ld	a,(mirror_on) : ld hl,fat_defer : cp (hl) : jr z,.write_done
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
; compose_tail - собрать три динамические нижние строки отчёта:
;   строка «recovered»: "<N> allocation units recovered" только если что-то реально
;     освобождено (v_recovered>0), или почему ремонта не будет; иначе пусто;
;   подсказка: "SPACE=deep check  ESC=exit", а если chk_fixable — ещё и "ENTER=repair" впереди;
;   строка «Cross-linked/Bad-size» — после deep check.
;---------------------------------------------------------------
compose_tail:
	ld	hl,txt_deepln : call blank41	; очистить все 3 строки
	ld	hl,txt_recovln : call blank41
	ld	hl,txt_prompt : call blank41
	; строка результата deep check (только если deep check уже запускался)
	ld	a,(deep_done) : or a : jr z,.recov
	ld	hl,s_xlbl    : ld de,txt_deepln    : ld bc,14 : ldir		; "Cross-linked: "
	ld	hl,v_xlink   : ld de,txt_deepln+14 : ld b,6  : call fmt_dec32
	ld	hl,s_slbl    : ld de,txt_deepln+20 : ld bc,12 : ldir		; "  Bad-size: "
	ld	hl,v_sizemis : ld de,txt_deepln+32 : ld b,6  : call fmt_dec32
	call	no_numbers : jr z,.recov
	ld	hl,txt_deepln+14 : ld b,6 - 1 : call fmt_counts.unknown
	ld	hl,txt_deepln+32 : ld b,6 - 1 : call fmt_counts.unknown
.recov
	; Запрет по разделу не снять ничем — о нём прежде остального
	ld	a,(vol_over) : or a : jr z,.ours
	ld	hl,s_volover  : ld bc,s_volover_e-s_volover
	dec	a : jr z,.warn
	ld	hl,s_voldisk  : ld bc,s_voldisk_e-s_voldisk
	dec	a : jr z,.warn
	ld	hl,s_volboot  : ld bc,s_volboot_e-s_volboot
	dec	a : jr z,.warn
	ld	hl,s_volfat   : ld bc,s_volfat_e-s_volfat
	jr	.warn
.ours	ld	a,(repair_aborted) : or a : jr z,.norab
	ld	hl,s_aborted : ld bc,s_aborted_e-s_aborted	; «ремонт прерван»
	ld	a,(tree_bad) : or a : jr z,.warn
	ld	hl,s_abtree : ld bc,s_abtree_e-s_abtree
.warn	ld	de,txt_recovln : ldir
	jr	.prompt
.norab
	ld	hl,s_badtree : ld bc,s_badtree_e-s_badtree	; круг в самой цепочке виден уже при скане
	ld	a,(tree_bad) : or a : jr nz,.warn
	ld	hl,s_partial : ld bc,s_partial_e-s_partial
	ld	a,(q_overflow) : or a : jr z,.fixed
	rra	: jr c,.warn				; у копий FAT причины бывают разные: эта важнее
	ld	hl,s_files : ld bc,s_files_e-s_files
	jr	.warn
.fixed
	ld	hl,v_recovered : call is_zero32
	jr	z,.prompt
	ld	hl,v_recovered : ld de,txt_recovln : ld b,11 : call fmt_dec32
	ld	hl,s_recovered : ld de,txt_recovln+11 : ld bc,s_recovered_e-s_recovered : ldir
.prompt
	; собрать подсказку из доступных в данный момент действий
	ld	de,txt_prompt
	call	chk_fixable : jr z,.pnofix
	ld	hl,s_p_enter : ld bc,s_p_enter_e-s_p_enter : ldir	; "ENTER=repair  "
.pnofix
	ld	hl,s_p_space : ld bc,s_p_space_e-s_p_space : ldir	; "SPACE=deep check  "
	ld	hl,s_p_esc   : ld bc,s_p_esc_e-s_p_esc     : ldir	; "ESC=exit"
	ret

; Claude - 2026-12-30 - begin
;--- blank41: стереть строку отчёта — 41 пробел с адреса HL. LDIR копирует каждый байт в
;    следующий, поэтому первый пробел расходится по всей строке. Портит HL, DE и BC
blank41:
	ld	d,h : ld e,l : inc de			; DE = HL + 1
	ld	(hl),' '
	ld	bc,41 - 1
	ldir
	ret
; Claude - 2026-12-30 - end

;---------------------------------------------------------------
; prog_redraw — перерисовать отчёт, где вместо строки результатов — прогресс: метка,
;   проценты и полоса. Зовут её циклы обхода, раз в сколько-то кластеров или секторов.
;   Сохраняет все регистры, кроме теневых: их портит API WC. Кластеры, общие для нескольких
;   файлов, проходятся не раз, и доля доходит до 100% раньше конца: до prog_full показывается
;   99.
;---------------------------------------------------------------
prog_redraw:
	push	af : push bc : push de : push hl : push ix
	ld	hl,txt_deepln : call blank41
	ld	hl,(prog_lbl) : ld de,txt_deepln    : ld bc,11 : ldir	; метка, 11 знаков
	ld	de,txt_deepln+11
	call	prog_pctbar				; проценты и полоса — сразу за меткой
	ld	hl,txt_deepln+11
	ld	a,(prog_end) : dec a : jr z,.draw
	ld	a,(hl) : cp '1' : jr nz,.draw
	ld	(hl),' ' : inc hl : ld (hl),'9' : inc hl : ld (hl),'9'
	ld	a,#B1 : ld (txt_deepln+11+5+BARW-1),a	; и последняя ячейка — в конце
.draw
	; Claude - 2026-12-28: в #C000 может быть карта или таблица — потом вернуть их
	ld	a,(WC_PG3) : ld (q_saved_pg3),a
	call	screen_back				; экран -> #C000. В нынешнем WC его подключает и сама
							;   TXTPR, но в описании API этого нет
	call	draw_report
	call	queue_restore_w3
	pop	ix : pop hl : pop de : pop bc : pop af
	ret

;---------------------------------------------------------------
; prog_pctbar — вывести по адресу DE проценты и полосу:
;   +0..2 — число процентов, +3 — '%', +5..+29 — полоса (BARW знаков). Пробел в +4 —
;   за вызывающим. И проценты, и длина полосы — это v_dscan / v_dtotal, см. prog_ratio.
;---------------------------------------------------------------
BARW		equ	25			; ширина полосы в знакоместах
prog_pctbar:
	ld	(prog_dst),de
	ld	a,100 : call prog_ratio			; A = v_dscan * 100 / v_dtotal, но не больше 100
	ld	(num),a : xor a : ld (num+1),a : ld (num+2),a : ld (num+3),a
	ld	hl,num : ld de,(prog_dst) : ld b,3 : call fmt_dec32
	ld	hl,(prog_dst) : inc hl : inc hl : inc hl : ld (hl),'%'
	ld	a,BARW : call prog_ratio			; A = v_dscan * BARW / v_dtotal, но не больше BARW
	ld	c,a					; C = число заполненных ячеек
	ld	hl,(prog_dst) : ld de,5 : add hl,de : ld b,BARW	; полоса — сразу после "NNN% "
	; Знаки шрифта WC: #DB — сплошной (пройдено), #B1 — точки (осталось)
.cell	ld	a,c : or a : jr z,.empty
	dec	c : ld (hl),#DB : jr .next
.empty	ld	(hl),#B1
.next	inc	hl : djnz .cell
	ret

;--- prog_ratio: A = v_dscan * A / v_dtotal, дробная часть отброшена, но не больше входного A;
;    входной A = 1..255.
;    Умножать нельзя: произведение могло бы не поместиться в 32 бита. Поэтому v_dscan
;    прибавляется к остатку A раз, и каждый раз, когда остаток дорос до v_dtotal, тот
;    вычитается, а частное растёт на 1. Больше входного A частное не бывает и тогда, когда
;    пройдено больше, чем ожидалось.
prog_ratio:
	push	af
	ld	hl,rem32 : call zero32
	ld	hl,den32 : ld de,v_dtotal : call copy32
	pop	af
	ld	b,a
	ld	c,0
.step	ld	hl,rem32 : ld de,v_dscan : call add32
	jr	c,.whole				; сумма не поместилась в 32 бита: она больше v_dtotal
	call	cmp32_rd				; CF=1, если остаток ещё меньше v_dtotal
	jr	c,.next
.whole	ld	hl,rem32 : ld de,den32 : call sub32
	inc	c
.next	djnz	.step
	ld	a,c
	ret

;--- prog_tick: прибавить A баллов к prog_sum; набралось 256 — обновить проценты на экране.
;    Счёт общий у файлов и каталогов. Смотреть вместо него на v_dscan («каждый 32-й»)
;    нельзя: её увеличивают и те и другие, и нужное число может всё время доставаться не
;    тому, кто его ждёт. Портит AF и HL, а при перерисовке — ещё и теневые регистры, как
;    prog_redraw.
prog_tick:
	ld	hl,prog_sum
	add	a,(hl) : ld (hl),a
	ret	nc					; сумма поместилась в байт: 256 ещё нет
	jp	prog_redraw

;--- pass_four: нужен ли обход 4 (целые файлы, чьи записи на вид старые)? NZ и A=4 — да. Z — нет:
;    место для него в прогрессе уже оставлено, и его каталоги засчитываются сразу, без
;    чтения. Узнать заранее нельзя: old_found перед обходом 1 обнуляют, а ставит её он сам,
;    когда встречает такой файл и пропускает его.
pass_four:
	ld	a,(old_found) : or a : ld a,4 : ret nz
	push	af
	ld	hl,v_dscan : ld de,v_dirclus : call add_max
	pop	af : ret

;--- prog_units: начало прохода, v_dtotal посчитан. Ноль заменить единицей — на него будут
;    делить; баллы прошлого прохода забыть. Портит AF и HL.
prog_units:
	xor	a : ld (prog_sum),a
	ld	hl,v_dtotal

;--- ensure_nonzero: (HL) = max(1, (HL))  [4 байта LE] (защита от деления на 0). prog_units
;    кончается здесь же
ensure_nonzero:
	push	hl
	ld	a,(hl) : inc hl : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	pop	hl
	ret	nz
	ld	(hl),1
	ret

;---------------------------------------------------------------
; chk_fixable — вых: NZ, если ENTER сейчас разрешён и ему есть что чинить: потерянные
;   кластеры, имена без владельца, неверные размеры и общие кластеры (о них известно только
;   после deep check), различие копий FAT или её негодный заголовок. Не разрешён ENTER,
;   когда том не сходится с разделом, диском, копией загрузочного сектора или своей FAT
;   (vol_over), ремонт уже отказал (repair_aborted), дерево каталогов повреждено (tree_bad),
;   обойдено не всё, или есть хоть один общий кластер, а файлов на томе больше 131072 (биты
;   q_overflow): столько помнит карта целых файлов. Дерево и q_overflow мешают, только если
;   выбирать другую копию FAT поздно (deep_done) или не из чего (mirror_on=0). До deep check
;   число потерянных кластеров — оценка (guess_lost). Поэтому ENTER может предлагаться и тогда,
;   когда полная проверка ошибок не найдёт: ремонт в этом случае ничего не пишет.
;---------------------------------------------------------------
chk_fixable:
	; Claude - 2026-12-27 - begin
	ld	a,(vol_over) : ld hl,repair_aborted
	or	(hl) : jr nz,.no			; том не там, где должен быть, или ремонт уже отказал
	; Дерево каталогов не чинится. До deep check цела может быть другая копия FAT.
	ld	hl,(tree_bad) : ld a,h : or l : jr z,.look	; L = tree_bad, H = q_overflow: она в следующем байте
	ld	a,(deep_done) : or a : jr nz,.no
	ld	a,(mirror_on) : or a : jr z,.no
.look
	; Claude - 2026-12-27 - end
	ld	a,(first_ok) : or a : jr z,.yes		; заголовок читаемой или первой FAT битый -> чинимо
	ld	hl,v_orphlfn : call is_zero32
	jr	nz,.yes					; осиротевшие LFN-записи -> чинимо
	ld	hl,v_lost : call is_zero32
	ret	nz
	ld	hl,v_sizemis : call is_zero32
	jr	nz,.yes					; bad-size файлы (после deep check) -> чинимо
	ld	hl,v_xlink : call is_zero32
	jr	nz,.yes					; cross-link кластеры (после deep check) -> чинимо
	ld	a,(mirror_on) : or a : ret z		; зеркалирование выкл -> расхождение FAT легально
	ld	a,(second_ok) : or a : jr z,.yes	; заголовок второй FAT битый -> чинимо
	ld	hl,v_fatmis : call is_zero32
	ret
.yes	ld	a,1 : or a : ret				; NZ -> чинимо
.no	xor	a : ret

;---------------------------------------------------------------
; chk_space — вых: NZ, если нажат SPACE (порт клавиатуры ZX #7FFE, бит 0: нажат — 0)
;---------------------------------------------------------------
chk_space:
	ld	bc,#7FFE
	in	a,(c)
	and	1					; бит0 = SPACE (0 = нажат)
	xor	1					; нажат -> 1 (NZ), отпущен -> 0 (Z)
	ret

;---------------------------------------------------------------
; media_ok - вход: IX -> первый сектор FAT.  Вых: A=1, если цел заголовок FAT — две её
;   первые записи:
;   FAT[0] = 0x?FFFFF00 | media-байт BPB: низший байт == v_media, байты 1-2 = 0xFF,
;            младший ниббл байта 3 = 0xF;
;   FAT[1] = EOC-маркер (0x?FFFFFF8..0x?FFFFFFF) без учёта битов 27 и 26: системы
;            сбрасывают их, пока том смонтирован или на диске были ошибки.
;   Точное сравнение с media-дескриптором BPB (v_media), поэтому F0/removable
;   проходит, а повреждённый заголовок (любой иной низший байт или битый EOC) — нет.
;---------------------------------------------------------------
media_ok:
	ld	a,(v_media) : cp (ix+0) : jr nz,.bad	; низший байт FAT[0] обязан равняться media-дескриптору BPB
	ld	a,(ix+1) : cp #FF : jr nz,.bad
	ld	a,(ix+2) : cp #FF : jr nz,.bad
	ld	a,(ix+3) : and #0F : cp #0F : jr nz,.bad
.fat1	ld	a,(ix+4) : cp #F8 : jr c,.bad		; EOC-маркер FAT[1]
	ld	a,(ix+5) : cp #FF : jr nz,.bad
	ld	a,(ix+6) : cp #FF : jr nz,.bad
	ld	a,(ix+7) : and #03 : cp #03 : jr nz,.bad	; биты 27 и 26 — «размонтирован» и «ошибок не было»
	ld	a,1 : or a : ret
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

;--- store_hex8: A -> две hex-цифры по адресу DE. Портит AF; DE — на второй цифре.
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
; check_fat_headers — прочитать первый сектор каждой копии FAT, проверить её заголовок, то есть
;   первые 8 байт (media_ok) -> first_ok / second_ok, и собрать строку отчёта txt_fathdr. Без
;   зеркалирования читается только та FAT, которую ведут: first_ok — о ней, а second_ok = 1.
;   Ловит повреждённый заголовок даже когда обе копии идентичны (mismatches=0) —
;   это единственное место, где всплывает состояние «обе FAT битые».
;---------------------------------------------------------------
check_fat_headers:
	ld	hl,v_fatstart				; активная FAT, при зеркалировании — первая копия
	ld	a,(mirror_on) : or a : jr z,.first
	ld	hl,v_fat0start
.first	ld	de,v_tmp : ex de,hl : call copy32
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,sector_buf : call sd_read_sector
	ei
	ld	ix,sector_buf : call media_ok : ld (first_ok),a
	ld	a,(mirror_on) : or a : jr nz,.read_second
	ld	a,1 : ld (second_ok),a
	ld	hl,txt_fathdr : call blank41	; очистить
	ld	a,(first_ok) : or a : ret nz
	ld	hl,s_hdr_f0solo : ld de,txt_fathdr : ld bc,s_hdr_f0solo_e-s_hdr_f0solo : ldir
	ret
.read_second
	ld	hl,v_fat1sec : ld de,v_fat0start : call copy32
	ld	hl,v_fat1sec : ld de,v_fatsz : call add32
	di
	ld	hl,(v_fat1sec) : ld de,(v_fat1sec+2) : ld ix,fat_buf : call sd_read_sector
	ei
	ld	ix,fat_buf : call media_ok : ld (second_ok),a
	ld	hl,fat_buf+4    : call .marked : add a,a : ld b,a
	ld	hl,sector_buf+4 : call .marked : add a,b
	cp	3 : jr nz,.mark
	xor	a
.mark	ld	(marked),a
	; --- собрать txt_fathdr по first_ok/second_ok ---
	ld	hl,txt_fathdr : call blank41	; очистить
	ld	a,(first_ok) : ld hl,second_ok : and (hl)
	ret	nz					; оба заголовка валидны -> пустая строка
	ld	a,(first_ok) : or a : jr z,.f0bad	; FAT0 битый?
	; FAT0 ок, FAT1 битый
	ld	hl,s_hdr_f1 : ld de,txt_fathdr : ld bc,s_hdr_f1_e-s_hdr_f1 : ldir
	ret
.marked	; A=1, если по адресу HL отметка sync_mark, иначе 0
	ld	de,sync_mark : call cmp4
	ld	a,1 : ret z
	dec	a : ret
.f0bad	ld	a,(second_ok) : or a : jr z,.bothbad
	; FAT0 битый, FAT1 ок
	ld	hl,s_hdr_f0 : ld de,txt_fathdr : ld bc,s_hdr_f0_e-s_hdr_f0 : ldir
	ret
.bothbad
	ld	hl,s_hdr_both : ld de,txt_fathdr : ld bc,s_hdr_both_e-s_hdr_both : ldir
	ret

s_hdr_f0	db	"FAT0 header BAD"
s_hdr_f0_e
s_hdr_f1	db	"FAT1 header BAD"
s_hdr_f1_e
s_hdr_both	db	"BOTH FAT headers BAD"
s_hdr_both_e
s_hdr_f0solo	db	"FAT header BAD"
s_hdr_f0solo_e

;---------------------------------------------------------------
; set_fat_eoc — кончить цепочку на кластере v_truncclus: записать в FAT[v_truncclus] маркер
;   конца (EOC, #0FFFFFFF). Сектор FAT читается в fat_buf, в нём меняется одна запись, и он
;   пишется обратно; если копии FAT ведутся обе и сейчас не ремонт одной (fat_defer=0) — и
;   во вторую. Если там уже именно #0FFFFFFF (старшие 4 бита не в счёт), записи нет; другие
;   маркеры конца, #0FFFFFF8..#0FFFFFFE, она заменит на этот. fat_buf занимает и кэш
;   fat_next_cached, поэтому кэш сбрасывается. Зовут его обрезка общих и замкнутых цепочек
;   (xl4tr, open_chain) и fix_end. Регистры не сохраняет.
;---------------------------------------------------------------
set_fat_eoc:
	ld	hl,v_tmp : ld de,v_truncclus : call copy32
	ld	b,7
.sh	ld	hl,v_tmp : call shr32_1 : djnz .sh		; в секторе 128 записей: v_tmp = номер сектора FAT
	ld	hl,v_tmp : ld de,v_fatstart : call add32		; сектор активной FAT
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,fat_buf : call sd_read_sector
	ei
	ld	a,(v_truncclus) : and 127 : ld l,a : ld h,0 : add hl,hl : add hl,hl	; номер записи * 4 байта
	ld	de,fat_buf : add hl,de				; -> запись в fat_buf
	; Там уже #?FFFFFFF? Так бывает, когда два файла сошлись раньше места обрезки: в таблице
	; xl_table (её заполняет xl_note) этот кластер стоит у обоих. Второй раз тот же сектор не пишется
	push	hl
	ld	a,(hl) : inc hl : and (hl) : inc hl : and (hl) : ld b,a
	inc	hl : ld a,(hl) : or #F0 : and b
	pop	hl
	inc	a : jr z,.cache_reset
	ld	(hl),#FF : inc hl : ld (hl),#FF : inc hl : ld (hl),#FF
	inc	hl : ld a,(hl) : or #0F : ld (hl),a		; EOC, старшие 4 бита — прежние
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,fat_buf : call sd_write_sector	; активная FAT
	ei
	ld	a,(mirror_on) : ld hl,fat_defer : cp (hl) : jr z,.cache_reset
	ld	hl,v_tmp : ld de,v_fatsz : call add32
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2) : ld ix,fat_buf : call sd_write_sector	; вторая копия
	ei
.cache_reset
	jp	fat_cache_drop

;---------------------------------------------------------------
; rebuild_header — восстановить по BPB две служебные записи читаемой FAT:
;   FAT[0] = #?FFFFF00 + media-дескриптор, FAT[1] = #?FFFFFFF (EOC), если там не EOC (media_ok).
;   «?» — старшие 4 бита: они не часть номера и остаются прежними. Нужно, когда заголовок
;   выбранной копии испорчен (у другой он может быть цел: копия выбирается по данным
;   файлов). Сектор сперва читается: в нём же лежат записи кластеров 2..127.
;---------------------------------------------------------------
rebuild_header:
	di
	ld	hl,(v_fatstart) : ld de,(v_fatstart+2) : ld ix,sector_buf : call sd_read_sector
	ei
	ld	a,(v_media) : ld (sector_buf+0),a			; media-дескриптор FAT[0]
	ld	a,#FF
	ld	(sector_buf+1),a : ld (sector_buf+2),a			; старшие байты FAT[0]
	ld	hl,sector_buf+3 : ld a,(hl) : or #0F : ld (hl),a	; старшие 4 бита — прежние
	ld	ix,sector_buf : call media_ok.fat1 : jr nz,.write	; FAT[1] цела: её биты 27 и 26 нужны системам
	ld	a,#FF
	ld	(sector_buf+4),a : ld (sector_buf+5),a : ld (sector_buf+6),a	; FAT[1] = EOC
	ld	hl,sector_buf+7 : ld a,(hl) : or #0F : ld (hl),a
.write
	di
	ld	hl,(v_fatstart) : ld de,(v_fatstart+2) : ld ix,sector_buf : call sd_write_sector
	ei
	ret

; Claude - 2026-12-27 - begin
;--- repair_headers: заголовок FAT, по которой прочитан том. При зеркалировании это src_fat: выбрана
;    по заголовку при скане, а потом сравнением копий в deep_check. Без него — активная FAT из
;    ExtFlags (v_activefat), и src_fat остаётся 0. Копии различаются или у этой негоден
;    заголовок — исправления пишутся только в неё (fat_defer): по второй видно, какие записи
;    каталогов настоящие (free_twice, rec_real), и решать об этом надо так же, как при
;    проверке. Во второй пока меняется одна FAT[1] — самой первой записью ремонта в ней
;    ставится отметка (sync_mark), а всё остальное перепишет finish_fats.
repair_headers:
	ld	a,(mirror_on) : or a : jr nz,.mirror
	ld	a,(first_ok) : or a : ret nz				; одна активная FAT, заголовок цел
	jr	rebuild_header
.mirror
	ld	a,(src_fat) : or a : ld a,(first_ok) : jr z,.src
	ld	a,(second_ok)
.src	or	a : jr z,.defer					; битый -> по BPB
	ld	hl,v_fatmis : call is_zero32 : ret z			; копии совпадают: цел и второй заголовок
.defer	push	af
	ld	a,1 : ld (fat_defer),a
	call	fat_pair
	ld	hl,(fm_dstsec) : ld de,(fm_dstsec+2) : call .read
	call	.mark
	pop	af : ret nz
	jp	rebuild_header
;--- .mark: сектор из sector_buf — в сектор fm_dstsec, но с отметкой вместо FAT[1]
.mark	ld	hl,sync_mark : ld de,sector_buf+4 : ld bc,4 : ldir
	jr	write_other
.read	di
	ld	ix,sector_buf : call sd_read_sector
	ei
	ret
;--- sync_mark: FAT[1] копии, которую ремонт перепишет. Прервали его — в ней старая FAT или
;    половина новой, и deep_check возьмёт другую. Биты 27 и 26 сброшены: и другим системам
;    том покажется неисправным. Отметка занимает все 32 бита FAT[1], и прежние старшие 4 бита
;    этой копии нигде не хранятся. Последняя запись finish_fats снимает отметку: в FAT[1]
;    попадает всё, что стоит там в выбранной копии, вместе с её старшими битами. Последний байт
;    отметки — 0: оборвись эта запись на трёх первых байтах FAT[1], в нём будет число от
;    #00FFFFF8 до #00FFFFFF. Отметкой оно уже не считается, но и верным заголовком тоже:
;    media_ok его не примет.
sync_mark	db	"CKD",0

;--- finish_fats: после ремонта переписать выбранную копию FAT поверх другой. Дальше том
;    читается по первой: обе одинаковы.
finish_fats:
	ld	a,(fat_defer) : or a : ret z
	call	repair_fat_mirror
	call	prog_full
	ld	hl,v_fatmis : call zero32
	xor	a : ld (fat_defer),a : jp fat_select

;--- repair_fat_mirror: копию FAT, по которой прочитан том (src_fat), — поверх другой: каждый
;    сектор, который у них различается. Первый сектор — последним и двумя записями: сперва все
;    его ссылки, а отметка sync_mark ещё стоит, потом один FAT[1] без отметки. Она снимается
;    только тогда, когда вся копия уже на месте, даже если сектор записался не целиком.
repair_fat_mirror:
	call	fat_pair
	ld	hl,fm_srcsec : call inc32
	ld	hl,fm_dstsec : call inc32
	ld	hl,s_syncfat : ld a,1 : call fat_pass			; кроме первого сектора: в нём отметка
	call	fat_pair
	ld	hl,(fm_srcsec) : ld de,(fm_srcsec+2) : call repair_headers.read
	ld	hl,(sector_buf+4) : push hl
	ld	hl,(sector_buf+6) : push hl
	call	repair_headers.mark
	pop	hl : ld (sector_buf+6),hl
	pop	hl : ld (sector_buf+4),hl
;--- write_other: sector_buf — в сектор fm_dstsec
write_other:
	di
	ld	hl,(fm_dstsec) : ld de,(fm_dstsec+2) : ld ix,sector_buf : call sd_write_sector
	ei
	ret

;--- fat_pair: fm_srcsec — начало читаемой копии FAT, fm_dstsec — другой
fat_pair:
	ld	hl,fm_srcsec : ld de,v_fatstart  : call copy32
	ld	hl,fm_dstsec : ld de,v_fat0start : call copy32
	ld	a,(src_fat) : or a : ret nz				; источник = FAT1
	ld	de,v_fatsz : jp add32					; приёмник = FAT1
; Claude - 2026-12-27 - end

; Claude - 2026-12-27 - begin
;--- compare_fat: v_fatmis = сколько секторов у двух копий FAT различаются. Одна копия — 0
compare_fat:
	ld	hl,v_fatmis : call zero32
	ld	a,(mirror_on) : or a : ret z		; без зеркалирования копии вправе отличаться
	ld	hl,fm_srcsec : ld de,v_fat0start : call copy32
	ld	hl,fm_dstsec : ld de,v_fat0start : call copy32
	ld	hl,fm_dstsec : ld de,v_fatsz    : call add32
	ld	hl,s_cmpfat : xor a

;--- fat_pass: пройти обе копии FAT от fm_srcsec и fm_dstsec. HL = метка прогресса.
;    A=1: каждый отличающийся сектор источника записать поверх приёмника, кроме первого: оба
;    адреса вызывающий уже сдвинул на сектор, здесь меньше на один только счёт;
;    A=0: только сосчитать такие секторы в v_fatmis.
fat_pass:
	ld	(fm_write),a
	ld	(prog_lbl),hl
	; Claude - 2026-12-27 - end
	ld	hl,v_fmcnt : ld de,v_fatsz : call copy32
	ld	a,(fm_write) : or a : call nz,dec32		; без первого сектора
	; прогресс по всем FAT-секторам
	ld	hl,v_dscan  : call zero32
	ld	hl,v_dtotal : ld de,v_fatsz : call copy32
	call	window_total.units				; метка и 0% — сразу
.cloop
	ld	hl,v_fmcnt : call is_zero32 : jr z,.cdone
	di
	ld	hl,(fm_srcsec) : ld de,(fm_srcsec+2) : ld ix,sector_buf : call sd_read_sector
	ld	hl,(fm_dstsec) : ld de,(fm_dstsec+2) : ld ix,fat_buf    : call sd_read_sector
	ei
	ld	hl,sector_buf : ld de,fat_buf
	call	same512 : jr z,.cnext			; секторы равны -> писать не нужно
	ld	a,(fm_write) : or a : jr nz,.copy
	ld	hl,v_fatmis : call inc32
	jr	.cnext
.copy	call	write_other
.cnext
	ld	hl,v_dscan   : call inc32
	ld	a,(v_dscan) : and 31 : call z,prog_redraw	; на экран — каждый 32-й сектор
	ld	hl,fm_srcsec : call inc32
	ld	hl,fm_dstsec : call inc32
	ld	hl,v_fmcnt   : call dec32
	jr	.cloop
.cdone	ld	a,(fm_write) : or a : ret nz		; первый сектор ещё впереди: finish_fats
	jp	prog_full				; финальные 100%

; --- строки отчёта и подсказок. Не переводить: места на экране — ровно под эти, а русских
;     букв в шрифте WC может не быть ---
s_recovered	db	" allocation units recovered"		; «N единиц размещения восстановлено»
s_recovered_e
s_aborted	db	"Repair aborted - dir tree too large"	; «ремонт прерван — дерево слишком велико»
s_aborted_e
s_abtree	db	"Repair aborted - bad directory tree"	; «ремонт прерван — дерево каталогов повреждено»
s_abtree_e
s_badtree	db	"Directory tree is damaged"		; «дерево каталогов повреждено»
s_badtree_e
; Причины, по которым ремонт запрещён (vol_over)
s_volover	db	"Partition table mismatch - no repair"	; «том не соответствует таблице разделов»
s_volover_e
s_voldisk	db	"Disk is smaller than volume - no repair"	; «диск меньше тома»
s_voldisk_e
s_volboot	db	"Boot sector copies differ - no repair"	; «копии загрузочного сектора различаются»
s_volboot_e
s_volfat	db	"FAT is smaller than volume - no repair"	; «FAT меньше, чем нужно тому»
s_volfat_e
s_partial	db	"Dir tree too large - check is incomplete"	; «дерево слишком велико — проверено не всё»
s_partial_e
s_files		db	"Too many files - no repair"		; «слишком много файлов», ремонт запрещён
s_files_e
s_xlbl		db	"Cross-linked: "			; метка «перекрёстных ссылок»
s_slbl		db	"  Bad-size: "				; метка «несовпадение размера»
s_checking	db	"Deep check:"		; ровно 11 знаков (метка прогресса deep check)
s_repairing	db	"Repairing: "		; ровно 11 знаков (метка прогресса ремонта lost)
s_syncfat	db	"Sync FAT:  "		; ровно 11 знаков (прогресс синхронизации зеркала FAT)
s_cmpfat	db	"Check FATs:"		; ровно 11 знаков (прогресс сверки копий FAT)
s_chkold	db	"Old files: "		; ровно 11 знаков (целые файлы из старых записей: lone_files)
s_chktree	db	"Check dirs:"		; ровно 11 знаков (прогресс проверки дерева и прочих
							;   обходов одних каталогов: check_tree, dirs_pass)
s_fixsize	db	"Fix sizes: "		; ровно 11 знаков (прогресс ремонта bad-size)
s_fixxl		db	"X-links  "		; ровно 11 знаков вместе со следующей строкой (прогресс
						;   ремонта cross-link)
s_fixxl_n	db	"1:"			;   номер прохода, перед ним — место десяткам
s_fixorph	db	"Fix LFN:   "		; ровно 11 знаков (прогресс ремонта осиротевших LFN)
s_p_enter	db	"ENTER=repair  "			; подсказка: чинить
s_p_enter_e
; Два конца одной подписи отчёта, «backup-FAT…». Длина одинакова: короткий дополнен пробелами,
; чтобы стереть с экрана хвост длинного
s_fatmis	db	" mismatches     "			; перед ней число: «секторов у копий FAT различаются»
FATTAIL		equ	$ - s_fatmis
s_fatask	db	": SPACE to check"			; «нажмите SPACE, чтобы проверить»: числа ещё нет
	ASSERT $ - s_fatask == FATTAIL, "концы подписи о копиях FAT — одной длины"
s_p_space	db	"SPACE=deep check  "			; подсказка: глубокая проверка
s_p_space_e
s_p_esc		db	"ESC=exit"				; подсказка: выход
s_p_esc_e

;---------------------------------------------------------------
	INCLUDE "wc_dev.asm"		; чтение и запись секторов драйвером WC
	INCLUDE "fmt.asm"		; 32-битные числа: действия и вывод
	INCLUDE "bitmap.asm"		; карта занятых кластеров и проход по цепочке FAT

;---------------------------------------------------------------
; Данные. ds 4 — 32-битное число, младший байт первым
;---------------------------------------------------------------
c127		db	127,0,0,0	; константа 127 (для округления вверх /128)
c_maxclus	dd	#0FFFFFF5		; больше кластеров на томе FAT32 не бывает
c2		db	2,0,0,0		; константа 2 (кластеры нумеруются с 2)
c128		db	128,0,0,0		; константа 128 (записей FAT в секторе)
c_window	dd	WINDOW_CLUSTERS		; размер окна в кластерах
c_freesec	dd	WINDOW_CLUSTERS / 128	; столько секторов FAT читает на полное окно free_window. В
					;   последнем окне их обычно меньше: сколько осталось до конца FAT
; От vars до vars_e — нули при каждом запуске (PLUGIN)
vars
part_lba	ds	4		; первый сектор тома: раздел активной панели WC или найденный в MBR;
					;   0 — том начинается с сектора 0. Таблицы разделов тогда обычно
					;   нет, но в этом же секторе может лежать и она (part_limit)
v_fatsz		ds	4		; размер одной копии FAT в секторах (FATSz32)
v_totsec	ds	4		; всего секторов на томе
v_resv		ds	4		; зарезервированных секторов (до FAT)
v_firstdata	ds	4		; первый сектор области данных, считая от начала тома
v_datasec	ds	4		; число секторов области данных
v_clussize	ds	4		; размер кластера в байтах
v_totspace	ds	4		; объём всех кластеров v_allocunits, занятых и свободных, в целых КБ.
					;   Раздел немного больше: в нём ещё служебные секторы и сами FAT
v_allocunits	ds	4		; всего кластеров (единиц размещения), для которых в FAT есть записи:
					;   неполный кластер в конце тома не в счёт, а если FAT коротка
					;   (fat_short) — и те, на которые записей не хватило
v_fat0start	ds	4		; первый сектор FAT0, считая от начала диска
v_fatstart	ds	4		; первый сектор той FAT, которую сейчас читаем (fat_select)
v_remain	ds	4		; осталось записей FAT просканировать
v_cursec	ds	4		; текущий сектор скана FAT
v_bytesavail	ds	4		; свободно на диске, КБ
v_log2spc	db	0		; log2(секторов на кластер)
v_rootclus	ds	4		; кластер корневого каталога
v_spc		db	0		; секторов на кластер (SPC)
v_numfats	db	0		; число таблиц FAT из BPB
v_activefat	db	0		; индекс активной FAT из ExtFlags (0 при зеркалировании)
v_filecnt	ds	4		; счётчик файлов
v_filebytes	ds	4		; суммарный размер файлов в КБ. Остатки меньше 1 КБ копятся в v_filerem:
					;   набралось 1024 байта — здесь прибавляется 1
v_filerem	dw	0		;   остаток, байт (меньше 1024)
v_dircnt	ds	4		; счётчик каталогов
v_dirbytes	ds	4		; в каталогах, КБ
v_datastart	ds	4		; первый сектор области данных, считая от начала диска
v_curdir	ds	4		; первый кластер каталога, который сейчас обходится; кластер, до которого
					;   дошёл обход, — в v_curclus
v_clussec	ds	4		; dir_walk: читаемый сектор каталога, считая от начала диска
v_tmp		ds	4		; временная 32-битная (общая): её портят многие процедуры
v_tmp2		ds	4		; временная 32-битная (вторая), то же
v_tmp3		ds	4		; part_limit: временная — конец тома, адрес таблицы внутри него и т. п.
v_expused	ds	4		; сколько кластеров нужно файлам по их размерам (guess_lost прибавит к
					;   ним кластеры каталогов и плохие, BAD)
v_badclus	ds	4		; кластеров с пометкой BAD (#?FFFFFF7, сбойный): они заняты, но не потеряны,
					;   и ремонт их не освобождает. Кончается таким цепочка файла —
					;   это неверный конец: пометку сменит EOC (fix_end). Число — на время
					;   последнего count_fat: оно нужно только guess_lost, и ни после fix_end,
					;   ни после возврата к первой копии FAT его не поправляют
v_fatmis	ds	4		; секторов, различающихся у копий FAT (backup-FAT mismatches)
v_fat1sec	ds	4		; check_fat_headers: первый сектор FAT1
; --- режим обхода и копии FAT ---
walk_mode	db	0		; что делает обход: режимы описаны у dir_walk
mirror_on	db	0			; 1 — системы ведут обе копии FAT (копий две, бит 7 в ExtFlags — 0)
; --- fat_pass: сверка копий FAT или запись одной поверх другой ---
v_fmcnt		ds	4			; секторов осталось пройти
fm_srcsec	ds	4			; сектор копии, с которой сверяем или пишем,
fm_dstsec	ds	4			;   и такой же сектор другой
first_ok	db	0			; 1 — заголовок FAT0 цел (media_ok), а если ведётся одна FAT — то её
marked		db	0			; отметка sync_mark: 1 — в FAT0, 2 — в FAT1, 0 — нет или в обеих
second_ok	db	0			; 1 — цел заголовок FAT1; если ведётся одна FAT — всегда 1
v_media		db	0			; media-дескриптор из BPB; таким же должен быть младший байт FAT[0]
; --- проход по цепочке файла (follow_chain) ---
ds_dirty	db	0			; режимы 3/4: запись в sector_buf исправлена -> записать сектор на диск
v_prevclus	ds	4			; follow_chain: кластер перед текущим, а в конце — последний в цепочке;
					;   у пустой цепочки — от прежней (см. follow_chain). Цепочка обрезана
					;   по таблице (.apply) — кластер перед последним (сам последний — в
					;   v_truncclus), а если остался один — от прежней. Цепочка замкнута —
					;   кластер перед первым повтором, но это только в режиме 2 и в
					;   open_chain (loop_end): в прочих — какой-то кластер круга, и сам
					;   круг, если он короткий, к этому времени пройден не раз
v_truncclus	ds	4			; кластер, чья запись FAT ставится в EOC процедурой set_fat_eoc
v_xlempty	db	0			; режим 4: 1 — чужим оказался первый кластер: файл станет пустым
v_chainlen	ds	4			; follow_chain: пройдено кластеров в текущей цепочке. У замкнутой — вместе с
					;   повторами. Сколько в ней разных, считают заново режим 2 (.seen) и
					;   open_chain (.next): loop_end для этого оставляет здесь 0
v_explen	ds	4			; ожидаемая длина цепочки текущего файла
detect_w0	db	0			; detect_walk: 1 — идёт первое окно, в нём сверяются размеры
deep_done	db	0			; 1 — полная проверка (deep check) уже была. Пока 0, ENTER (если отчёт
					;   его предлагает) сперва проверяет
repair_aborted	db	0			; 1 — ремонт отказал: дерево каталогов негодно или обойдено не всё (check_tree,
					;   repair_lost). Обычно отказ виден раньше, по tree_bad и q_overflow, и
					;   ENTER просто не предлагается; сюда доходит, если диск изменился
; --- осиротевшие LFN-записи: длинные имена без файла (parse_orphan, учебник §5.8) ---
v_orphfix	ds	4			; сколько их помечено удалёнными при ремонте (режим 6)
; Claude - 2026-12-27 - begin
run_len		ds	4			; записей в текущем прогоне LFN, 0 = прогона нет. Их не больше 64, и
						;   меняется только младший байт. Остальные три — нули: к итогам
						;   это число прибавляет add32, а она складывает 4 байта
run_clus	ds	4			; где прогон начался: кластер каталога,
run_sec		db	0			;   сколько секторов кластера осталось, считая этот,
run_slot	db	0			;   номер записи в секторе
run_csum	db	0			; контрольная сумма последней его части (смещение 13 LFN-записи)
run_ord		db	0			; номер последней его записи, без бита 6 (признака начала имени)
er_left		dw	0			; erase_run: записей осталось пометить
er_lba		ds	4			; erase_run: текущий сектор
dir_ended	db	0			; dir_walk: маркер конца каталога (0x00) уже был
; Итоги проверки одной копии FAT — подряд: deep_check сравнивает по ним копии.
st_vars
v_curclus	ds	4			; dir_walk: текущий кластер каталога. После обхода — последний, а если цепочка
						;   этого каталога замкнута — первый повторный
v_free		ds	4			; свободных кластеров в читаемой копии FAT. Считает их count_fat при
						;   запуске и при переходе к другой копии, а ремонт потом только
						;   поправляет число. SPACE его не пересчитывает: пока плагин
						;   открыт, том должен меняться только им самим (см. README)
v_lost		ds	4			; потерянных кластеров (при скане — оценка guess_lost; после deep check —
						;   точно, по карте; после ремонта — 0). Если каталоги обойдены не все
						;   (no_numbers), число неверно, и в отчёте вместо него «?»
v_dirclus	ds	4			; кластеров каталогов
dw_vars							; от сих до dw_vars_e detect_walk обнуляет
v_sizemis	ds	4			; Bad-size в отчёте: файлов с неверным размером; файлов и каталогов
						;   с неверным концом цепочки или с лишними битами в номере первого
						;   кластера; файлов размером 0, у которых этот номер не 0, а такого
						;   кластера на томе нет. Поле размера в записи каталога должно
						;   быть 0, но его плагин не проверяет
v_loops		ds	4			; файлов с замкнутой цепочкой
v_data		ds	4			; для сравнения копий FAT: кластеров с данными файлов
v_sum		ds	4			;   сумма их номеров
v_mix		ds	4			;   и сумма перемешанных номеров (clus_mix)
v_doubt		ds	4			;   сколько из этих кластеров (каждый — один раз) свободны в
						;   обеих копиях: такой кластер бывает только последним
v_held		ds	4			;   кластеров целых файлов, чьи записи на вид старые. Не в счёт
						;   замкнутые цепочки, даже верной длины, и файлы из одного
						;   кластера, который в FAT свободен: такой, верно, удалён
v_empty		ds	4			;   имён пустых файлов (размер и номер кластера — 0) и
						;   любых подкаталогов: только годных (good_name) и не из
						;   старых на вид записей. Подкаталог, о котором такая
						;   запись, идёт в счёт, если он новый (rec_real)
v_wrong		ds	4			;   файлов и каталогов с ошибкой: неверна цепочка, размер файла
						;   к ней не подходит или кластер — общий с другим (тогда
						;   ошибка — за тем, чью цепочку обход прошёл вторым). Лишние
						;   биты в номере первого кластера (high_bits) — не в счёт, а
						;   неверная длина у записи, на вид старой, идёт в v_oldbad
v_seen		ds	4			;   всех записей файлов, и старых
v_fresh		ds	4			;   то же, что v_data, v_sum, v_mix и v_doubt, но по записям новых
v_fsum		ds	4			;   файлов, на вид старым (rec_real): .totals прибавит их к тем,
						;   если fake=0
v_fmix		ds	4
v_fdoubt	ds	4
v_junk		ds	4			;   файлов, которым достанется лишний кластер, свободный в обеих
						;   копиях. Ведут к нему несколько файлов — в счёт идёт первый.
						;   Записи, на вид старые (rec_ok=0), не в счёт: лишний кластер
						;   достанется и такому файлу, но судить по нему о копии нельзя
v_oldbad	ds	4			;   записей, на вид старых, чья длина не сходится с FAT
v_long		ds	4			;   файлов, чья цепочка длиннее размера,
v_extra		ds	4			;   и файлов, где первый лишний её кластер — чужой. В обоих —
						;   без старых на вид записей (rec_ok=0) и файлов, чей первый
						;   кластер свободен в обеих копиях (ch_none). У замкнутой цепочки
						;   с чужим кластером «первый лишний» может быть и своим, уже на
						;   втором круге. Но тогда hurt не 0, и v_extra ни на что не влияет
fake		db	0			;   не 0 — записи, на вид старые, спорят за кластеры с другими:
						;   и записи файлов, и записи каталогов
hurt		db	0			;   не 0 — нужный по размеру кластер файла занят другим
misfit		db	0			;   не 0 — есть файл с неверной цепочкой, и запись о нём не старая
v_state		db	0			;   8 — ошибок нет, 3, 2, 1 и 0 — есть (.totals). Не в счёт
						;   то, что не говорит о самой копии: заголовок FAT (он
						;   сравнивается отдельно), лишние биты в номере первого
						;   кластера и длина файлов из старых на вид записей. Поэтому и
						;   при 8 v_sizemis бывает не 0. Копии не сравнивали —
						;   .totals не работала, и 0 ничего не значит
v_errors	ds	4			;   ошибок. Сюда их считает detect_walk, а .totals копирует
						;   сумму в v_wrong и прибавляет здесь концы потерянных цепочек
						;   и прогоны LFN без владельца. Копии не сравнивали —
						;   .totals не работала, и v_wrong и v_seen остались нулями
v_dirbad	ds	4			;   каталогов, чья цепочка кончается не маркером. Если сама
						;   запись о каталоге стара, он только в v_sizemis
v_xlink		ds	4			; лишних владельцев кластеров: общий у N файлов даёт N - 1 (а если он
					;   ещё и у каталога — N), петля в цепочке — 1
tree_bad	db	0			; бит 0 — каталог замкнут, его первый кластер вне тома или на каталоге
						;   файл, и чья ссылка неверна, не понять (dir_conflict);
						;   бит 1 — к кластеру каталога ведут два пути: файлы из него могли
						;   попасть в счёт больше одного раза. Могли, но не обязаны: если
						;   маркер конца записей стоит раньше, этот кластер лишь отмечен
q_overflow	db	0			; бит 0 — дерево обойдено не всё: в очереди нет места (8191 каталог) или
						;   в каталогах больше 65535 кластеров. Ремонт НЕ должен освобождать;
						;   бит 1 — есть общие кластеры, а файлов больше, чем бит в CLASS_PAGE;
						;   бит 2 (вместе с битом 0) — не вся обойдена другая копия FAT, а
						;   эта — вся (deep_check)
dw_vars_e
v_orphlfn	ds	4			; осиротевших LFN-записей (режим 5)
v_allocated	ds	4			; занятых кластеров (allocunits - free)
ST_SIZE		equ	$ - st_vars
src_fat		db	0			; какая из двух копий FAT читается (0 или 1). Без зеркалирования
						;   не нужна и равна 0: читаемую FAT тогда задаёт v_fatstart
in_report	db	0			; 1 = отчёт уже на экране: count_fat и dirs_pass рисуют прогресс в нём
cnt_ptr		dw	0			; count_fat: адрес первой записи сектора, которую надо считать
cnt_num		db	0			;   и сколько записей от неё до конца сектора: в первом секторе
						;   FAT — 126 (без FAT[0] и FAT[1]), в других — 128. Если кластеры
						;   тома кончаются раньше, счёт остановит v_remain
v_fixfree	ds	4			; ремонт режима 3: сколько последних кластеров файлов и каталогов
						;   были в FAT помечены свободными (fix_end)
v_fcmark	ds	4			; follow_chain: запомненный кластер для поиска петли
fc_lim		ds	4			;   через сколько кластеров запомнить следующий
fc_left		ds	4			;   сколько из них осталось. Когда fc_lim от 65536, проходит
						;   на 65536 больше: почему — сказано в follow_chain у .new
v_headclus	ds	4			;   первый кластер цепочки
v_loopmark	ds	4			; loop_end: второй указатель
v_xlwas		ds	4			;   v_xlink до этой цепочки. Пока цепочки не обходят, здесь же
						;   detect_walk держит число для процентов
ch_loop		db	0			; follow_chain: цепочка замкнута
ch_none		db	0			;   1 — её первый кластер свободен в обеих копиях FAT (узнаёт
						;   только режим 2, и не при xl_pass=3)
ch_broken	db	0			;   чем кончилась (значения fat_end)
fat_end		db	0			; fat_next_cached: чем кончилась цепочка — 0 EOC, 1 негодный номер,
						;   2 кластер свободен. Смотреть, только если она вернула CF=1:
						;   когда следующий кластер есть, здесь тоже 0
xl_last		db	0			; bm_mark_xlink о последнем кластере: 0 — вне окна, 1 — занят раньше, 2 — был
						;   свободен; follow_chain меняет 2 на 3, если это данные файла. В
						;   режиме 11: 1 — кластера нет в карте другой копии FAT
						;   Дальше — только о кластерах из нынешнего окна карты:
xl_hit		db	0			;   в цепочке есть чужой кластер. Без него три поля ниже ничего
						;   не значат: на втором круге по своему же кольцу follow_chain
						;   заполняет и их, а потом снимает один xl_hit
xl_at		ds	4			;   первый из чужих — такой по счёту (с нуля)
xl_need		db	0			;   не 0 — чужой кластер нужен этому файлу по размеру
xl_extra	db	0			;   не 0 — чужой — первый кластер за его размером (у записи, на вид
						;   старой, rec_ok=0, — всегда 0)
xl_new		ds	4			;   сколько кластеров окна заняла эта цепочка первой
sat_over	db	0			; add_sat: сумма не поместилась (dir_walk — размеры файлов)
dbm_on		db	0			; режим 7: 1 = помечать и в HEAD_PAGE, CONT_PAGE
dh_head		db	0			; dir_hit: файл дошёл до начала каталога, и этот кластер нужен ему по размеру,
dh_need		db	0			;   последний из нужных — на каталоге (кроме случая dh_bad: если
						;   такому файлу нужен один кластер, dh_need не ставится),
dh_bad		db	0			;   какой-то файл начинается на продолжении каталога (dir_hit)
v_dhhead	ds	4			; dir_conflict: сколько файлов с dh_head, чья цепочка не короче размера,
v_dhneed	ds	4			;   и с dh_need
v_lostend	ds	4			; потерянных цепочек с маркером конца
v_orphrun	ds	4			; прогонов LFN без владельца
v_dirleft	ds	4			; dir_walk: кластеров каталога осталось, считая текущий
dir_brk		db	0			;   0 = последний из них помечен свободным, и другая копия FAT
						;   не говорит обратного (free_twice)
dir_loose	db	0			;   бит 7 = сама запись о каталоге старая, бит 6 = она или
						;   одна из записей на пути к ней — в кластере, который помечен
						;   свободным, и другая копия FAT не говорит обратного (free_twice).
						;   До SPACE копии ещё не сверены, и о другой ничего не известно.
						;   Бит 5 — у номера кластера в записи были лишние биты
						;   (high_bits). Бит 4 — запись лежит там, где dir_solid=0, то
						;   есть среди старых: спор файла с таким каталогом — подозрительный
						;   (fake), даже если сама запись новая
rec_ok		db	0			;   0 = старая запись о файле или каталоге (rec_real)
lone_fat	db	0			; lone_files: чьи файлы проверяются,
lone		db	0			;   не 0 = нашёлся
old_found	db	0			; не 0 = есть целый файл (class_test), чья запись, возможно, старая
						;   (dir_solid=0): нужен проход 4. К lone_files отношения не имеет
dir_solid	db	0			; 0 = записи текущего кластера каталога, возможно, старые: стара сама
						;   запись об этом каталоге (бит 7 в dir_loose) или кластер свободен,
						;   другая FAT не говорит обратного (free_twice) и он не первый. Не 0 —
						;   записям можно верить. Первый назвала запись о каталоге, и, если
						;   она сама не старая (бит 7), в счёт записи этого кластера идут;
						;   бит 6 в dir_loose ставится и для него, но уже после dir_mark:
						;   он — для вложенных каталогов, а не для этого
xl_stage	db	0			; ступень repair_xlink
xl_pass		db	0			; чьи цепочки обходят режимы 2, 4 и 9: 0 и 1 = целых файлов, 2 = прочих, 3 = всех,
						;   4 = целых, но чьи записи на вид старые (dir_solid=0): после прохода 1;
						;   при 0 кластеров они не занимают, при 3 режим 9 не пишет на диск.
						;   При xl_apply=1 не действует
xl_apply	db	0			; ремонт cross-link: 1 = проход обрезки по таблице. Файлы тогда
						;   выбирает таблица (xl_find), и в окне 3 — она, а не карта
xl_count	db	0			;   занято строк в таблице, вместе с вычеркнутыми,
xl_live		db	0			;   и без них: столько файлов ещё надо обрезать
xl_over		db	0			;   1 = поместились не все
xl_ptr		dw	0			;   запись текущего файла
vol_over	db	0			; не 0 = том не соответствует разделу (1), диску (2), копии
						;   своего загрузочного сектора (3) или своей FAT (4)
disk_sure	db	0			; 1 — первая запись ремонта уже началась. Ставится до сверки диска
						;   (same_disk), а не после: если диск не тот, ремонт на этом
						;   и кончается, ещё ничего не записав
exit_code	db	0			; A при возврате в WC: 0 — просто выйти, 3 — перечитать обе панели.
						;   3 — если ремонт хоть раз писал на диск: в панелях прежние
						;   размеры файлов и номера их первых кластеров
boot_bad	db	0			; boot_copy: 3 — копия другая
bk_in		db	0			;   0 — номер её сектора — за концом служебной области
fat_short	db	0			; 4 — на все кластеры тома записей в FAT не хватает
pl_cur		ds	4			; part_limit: читаемая таблица разделов,
pl_next		ds	4			;   следующая
pl_ext		ds	4			;   и первая расширенная
pl_mark		ds	4			;   запомненная для поиска петли,
pl_lim		dw	0			;   через сколько таблиц запомнить следующую,
pl_left		dw	0			;   сколько из них осталось
pl_len		ds	4			;   длина первой расширенной
pl_links	db	0			;   ссылок на следующую в этой таблице
pl_mbr		db	0			;   и в MBR,
pl_skip		db	0			;   номер той из них, по которой идём сейчас (с нуля). После
						;   выхода ничего не значит: .rest прибавляет 1, даже если
						;   ссылок в MBR нет
pl_here		db	0			;   раздел тома найден: 2 = основной (или том от сектора 0), 1 = логический
pl_bad		db	0			;   1 = адрес не помещается в 32 бита или в MBR две ссылки. Две
						;   ссылки в таблице цепочки — отказ сразу (.fork), без pl_bad
main_sp		dw	0			; стек плагина (io_failed)
fat_defer	db	0			; 1 = идёт ремонт одной копии FAT, вторую запишет finish_fats
fm_write	db	0			; fat_pass: 1 копировать отличия, 0 только считать

; Claude - 2026-12-27 - end
v_dscan		ds	4			; прогресс: сколько пройдено (кластеров или секторов — зависит от прохода)
v_reach		ds	4			; сколько кластеров пройдёт одно окно, примерно (вместе с BAD): по этой
						;   оценке window_total считает v_dtotal
v_dtotal	ds	4			; прогресс: сколько всего, 100%
prog_sum	db	0			; сумма баллов, младший байт: переполнился — обновить проценты, а остаток
						;   идёт в следующую сумму (prog_tick). В начале прохода — 0
prog_lbl	dw	0			; адрес метки прогресса, 11 знаков (s_checking, s_repairing...)
prog_dst	dw	0			; prog_pctbar: куда выводить "NNN% <полоса>"
v_scanbar_addr	dw	0			; fat_progress: адрес полосы на экране (#C000 и дальше); считает
						;   center_window от wc_win.x_pos и y_pos
v_winlo		ds	4			; нижняя граница текущего окна кластеров
v_rel		ds	4			; смещение кластера внутри окна (bm_addr)
v_bmc		ds	4			; кластер для bm_set/bm_test/bm_addr
v_markclus	ds	4			; текущий кластер при follow_chain
v_fatcache	ds	4			; fat_next_cached: какой сектор FAT лежит в fat_buf (#FFFFFFFF — никакой);
						;   верно только во время dir_walk: потом fat_buf занимают другие
v_recovered	ds	4			; освобождено потерянных кластеров
v_fwsec		ds	4			; free_window: текущий FAT-сектор
v_fwclus	ds	4			; free_window: первый кластер текущего FAT-сектора
v_fwc		ds	4			; free_window: текущий рассматриваемый кластер
v_fw1		ds	4			; free_window: соответствующий сектор FAT1 (для записи)
fw_seccnt	dw	0			; FAT-секторов на окно (до 1024 для 131072) — нужно 16 бит
fw_dirty	db	0			; free_window: текущий FAT-сектор менялся -> записать
fw_count	db	0			; 1 = free_window только считает lost (deep check), FAT не трогает
v_lostbm	ds	4			; потерянных кластеров по карте: копится по окнам deep check
cl_seccnt	db	0			; секторов в кластере осталось обработать (dir_walk)
q_head		dw	0			; очередь каталогов: номер первого занятого элемента
q_tail		dw	0			;   и первого свободного
q_saved_pg3	db	0			; какая страница была в окне 3 (#C000) до queue_map_slot и prog_redraw
vars_e

; Claude - 2026-12-27: буферы — в конце страницы, в файл плагина не входят
fat_buf		equ	#BA00			; буфер сектора FAT (кэш fat_next_cached; сверка копий FAT)
sector_buf	equ	#BC00			; основной буфер сектора (BPB / каталог / FAT)
verify_buf	equ	#BE00			; sd_write_sector: сектор, прочитанный после записи
st_save		equ	verify_buf		; deep_check: итоги (st_vars) по первой из сравниваемых копий;
						;   на диск проверка не пишет, и буфер свободен

;---------------------------------------------------------------
; Окно отчёта (только рамка; содержимое рисуется через TXTPR -> txt_wnd)
;---------------------------------------------------------------
wc_win
	db	#81			; бит 7 — тень, младшие 4 бита — вид рамки (1)
	db	0
	db	WCWIN_X,WCWIN_Y		; x_pos, y_pos — их пересчитает center_window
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
txt_hdr_dev db	"?", ":", #5C, " ", 0	; пробел — чтобы рамка не касалась имени
; Дальше — после нуля, на экран не попадает: это для отладки, видно в дампе памяти.
txt_hdr_pg db	"??", " w"		; страница драйвера панели
txt_hdr_work db	"??", " "		; рабочая страница с его копией
txt_hdr_sig db	"? H4", 0		; семейство драйвера: N — Nemo, Z — SD, G — NeoGS, S — SMUC, ! — не узнан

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
	db	" backup-FAT"
txt_fattail ds	FATTAIL, ' '		; конец подписи пишет fmt_counts: s_fatmis или s_fatask
	db	#0D
	db	" "
txt_orph   db	"           "
	db	" orphaned LFN entries", #0D
	db	" "
txt_fathdr  ds	41, ' '			; check_fat_headers: у какой FAT испорчен заголовок; пусто, если целы
	db	#0D, #0D
	db	" "
txt_deepln  ds	41, ' '			; строка прогресса "<метка> NN% <полоса>", потом
						;   "Cross-linked: N  Bad-size: M"
	db	#0D
	db	" "
txt_recovln ds	41, ' '			; compose_tail: "<N> allocation units recovered", почему нет ремонта или пусто
	db	#0D, #0D
	db	" "
txt_prompt  ds	41, ' '			; compose_tail: подсказка; "ENTER=repair" — только если разрешает chk_fixable
	db	0

wc_err					; окно ошибки (красное)
	db	#81+3
	db	0
	db	22,11			; x_pos, y_pos — их пересчитает center_window
	db	36,5			; x_size, y_size
	db	_red << 4 | _bright_white
	db	0
	dw	0
	db	0
	db	0
	dw	txt_ehdr
	dw	0
	dw	0			; wnd_txt (+16): адрес текста пишет сюда show_error
txt_ehdr db	#0E, 9, " ChkDsk error "
txt_ehdr_dev db "?", ":", #5C, " ", 0	; пробел в конце — как в заголовке отчёта
; Для отладки, на экран не попадает (как после txt_hdr_dev)
txt_ehdr_pg db "??", " w"
txt_ehdr_work db "??", " "
txt_ehdr_sig db "? H4", 0
txt_e_read  db	#0D, #0E, "Disk read error", 0
txt_e_nofat db	#0D, #0E, "Not a FAT32 volume", 0
txt_e_write db	#0D, #0E, "Disk write error", 0
