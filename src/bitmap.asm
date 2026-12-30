;//////////////////////////////////////////////////////////////
;//  bitmap.asm — карта занятых кластеров и проход по цепочке FAT.
;//
;//  Карта (bitmap) — по одному биту на кластер: 1 — кластер занят файлом или каталогом. На
;//  большом томе она велика (16 КБ — это лишь 131072 кластера), а в адресное пространство
;//  помещается одна страница. Поэтому том проходится ОКНАМИ: в карте — кластеры от v_winlo,
;//  WINDOW_CLUSTERS штук, и для каждого следующего окна все каталоги и файлы обходятся
;//  заново (учебник §5.1). Отсюда и время: чем больше кластеров, тем больше обходов.
;//////////////////////////////////////////////////////////////

	IFNDEF WINDOW_CLUSTERS
WINDOW_CLUSTERS	equ	131072		; 16 КБ * 8 бит. Для опытов при сборке можно задать меньше
	ENDIF				;   (-DWINDOW_CLUSTERS=256), и несколько окон будет и на
					;   маленьком томе. Число должно делиться на 128: окно
					;   начинается с нового сектора FAT, а в нём 128 записей.
					;   Тесты проверяют готовый плагин, с 131072
BM_BYTES	equ	WINDOW_CLUSTERS / 8	; размер карты в байтах: 131072 / 8 = 16384 — ровно страница
bm_buf		equ	#C000		; адрес карты: страница BM_PAGE в окне 3. В файл плагина она не
					;   входит, очищает её bm_clear
BM_PAGE		equ	1		; номер этой страницы плагина (все страницы — в wc_header.inc, +34)
SCR_PAGE	equ	#FE		; аргумент MNGC_PL, возвращающий текстовый экран WC в окно #C000
; Claude - 2026-12-27 - begin
; Ещё две карты того же окна — кластеры каталогов: их заполняет режим 7 при dbm_on=1.
CONT_PAGE	equ	5		; все, кроме первых: каталог владеет ими по ссылке FAT. А если
					;   его запись стара на вид или путь к ней идёт через свободный
					;   кластер (бит 7 или 6 в dir_loose), то и первый: права на
					;   чужой он не даёт
HEAD_PAGE	equ	6		; остальные первые: на них указывает запись каталога. И ещё все
					;   кластеры каталогов, чья запись лежит там же, где старые, хотя
					;   сама может быть и новой (бит 4 в dir_loose). Они есть в обеих
					;   картах сразу, и dir_hit узнаёт по этому, что спор с файлом
					;   подозрителен (fake)
CLASS_PAGE	equ	7		; бит на файл (номер в обходе - 1): 1 — файл целый. Размер в записи — в
					;   байтах, цепочка — в кластерах, и файл цел, если в ней их
					;   столько, сколько нужно для размера, с округлением вверх
					;   (len_eq). Решается это до обрезок
ERR_PAGE	equ	8		; то же: 1 — его ошибка уже сосчитана (file_wrong)
OLD_PAGE	equ	9		; deep check, две карты по очереди. В обходе 1 — последние кластеры
					;   целых файлов, свободные в обеих копиях FAT (.doubt: не начало ли
					;   это другого файла); в обходах 4 и 2 — кластеры, занятые старыми
					;   на вид записями (dir_solid=0). Между ними её очищает detect_walk
XL_PAGE		equ	ERR_PAGE	; а при ремонте — таблица мест обрезки (xl_note)

;--- bm_clear_all: обнулить HEAD_PAGE, CONT_PAGE и BM_PAGE. OLD_PAGE — отдельно (detect_walk)
bm_clear_all:
	ld	a,HEAD_PAGE : call bm_clear_page
	ld	a,CONT_PAGE : call bm_clear_page
	ld	a,BM_PAGE
bm_clear_page:
	call	MNGC_PL
; Claude - 2026-12-27 - end

;--- bm_clear: обнулить карту, которая сейчас в окне 3 (16 КБ с адреса #C000)
bm_clear:
	ld	hl,bm_buf
	ld	de,bm_buf + 1
	ld	bc,#3FFF
	ld	(hl),0
	ldir
	ret

;--- bm_addr: где в карте бит кластера v_bmc. Вых: CF=1 — кластер вне окна; иначе CF=0,
;    HL — адрес байта, C — маска: в ней стоит один бит, этого кластера.
;    Байт — номер внутри окна (rel) / 8, бит в нём — остаток, rel & 7.
bm_addr:
	ld	hl,v_rel : ld de,v_bmc   : call copy32
	ld	hl,v_rel : ld de,v_winlo : call sub32	; rel = кластер - v_winlo: номер внутри окна
	ld	de,BM_BYTES				; DE — сколько байт в карте
.rel	ld	a,(v_rel+3) : or a : scf : ret nz	; rel от 2^24 или меньше 0 -> вне окна
	; rel внутри окна — до 17 бит, в HL не помещается: сдвигаем на 3 бита вправо C:H:L
	ld	a,(v_rel+2) : ld c,a			; биты 16-23
	ld	a,(v_rel+1) : ld h,a			; биты 8-15
	ld	a,(v_rel+0) : ld l,a			; биты 0-7
	srl	c : rr h : rr l
	srl	c : rr h : rr l
	srl	c : rr h : rr l				; C:H:L = rel / 8 — номер байта
	ld	a,c : or a : scf : ret nz		; байт номер 65536 и дальше -> вне окна
	push	hl : or a : sbc hl,de : pop hl		; номер байта минус размер карты
	jr	c,.inwin				; меньше -> внутри окна
	scf : ret					; вне окна
.inwin
	ld	de,bm_buf : add hl,de			; адрес байта (#C000..#FFFF)
	ld	a,(v_rel) : and 7 : ld b,a		; маска = 1 << (rel & 7)
	ld	a,1
	inc	b
.sh	dec	b : jr z,.done
	add	a,a : jr .sh
.done	ld	c,a
	or	a					; CF=0 (внутри окна)
	ret

;--- bm_set: отметить в карте кластер v_bmc; вне окна — ничего не делает
bm_set:
	call	bm_addr
	ret	c
	ld	a,(hl) : or c : ld (hl),a
	ret

;--- bm_test: вых: CF=1 — вне окна (Z тогда не значит ничего); иначе NZ — бит установлен
bm_test:
	call	bm_addr
	ret	c
	ld	a,(hl) : and c
	ret

; Claude - 2026-12-27 - begin
;--- page_test, page_set: bm_test и bm_set в карте со страницы A; page_clear — снять бит.
;    В окне 3 после них снова BM_PAGE.
page_test:
	call	MNGC_PL
	call	bm_test
.back	push	af
	ld	a,BM_PAGE : call MNGC_PL
	pop	af
	ret
page_set:
	call	MNGC_PL
	call	bm_set
	jr	page_test.back
page_clear:
	call	MNGC_PL
	call	bm_addr
	jr	class_clear.drop

;--- class_set, class_clear: файл v_filecnt — целый или нет. class_test: NZ, если целый.
;    Для файлов с номером больше 131072 бита нет, и class_test отвечает Z, «не целый». Ремонту
;    это не вредит: если на таком томе есть общие кластеры, его не будет (конец detect_walk).
class_set:
	call	class_addr
	jr	c,page_test.back
	ld	a,(hl) : or c : ld (hl),a
	jr	page_test.back
class_clear:
	call	class_addr
.drop	jr	c,page_test.back
	ld	a,c : cpl : and (hl) : ld (hl),a
	jr	page_test.back
class_test:
	call	class_addr
	ld	a,0
	jr	c,.none
	ld	a,(hl) : and c
.none	or	a
	jr	page_test.back
class_addr:
	ld	a,CLASS_PAGE
;--- file_bit: HL и C — байт и маска бита файла v_filecnt в странице A, которая остаётся в
;    #C000; CF=1 — номер файла больше числа бит
file_bit:
	call	MNGC_PL
	ld	hl,v_rel : ld de,v_filecnt : call copy32
	call	dec32					; файлы нумеруются с 1
	ld	de,#4000 : jp bm_addr.rel

;--- dir_mark: отметить кластер каталога v_curclus (он же v_bmc) в картах каталогов: первый —
;    в HEAD_PAGE, остальные — в CONT_PAGE. Если в dir_loose есть бит 7 или 6, в CONT_PAGE идёт и
;    первый, а если есть и бит 4 — каждый кластер отмечается в обеих
dir_mark:
	ld	a,(dir_loose) : and #10
	ld	a,HEAD_PAGE : call nz,page_set			; запись о каталоге — там же, где старые
	ld	hl,v_curclus : ld de,v_curdir : call cmp4
	ld	a,CONT_PAGE : jr nz,.set
	; Запись о каталоге старая или лежит в кластере, который свободен во всех копиях FAT (см.
	; dir_loose)? Прав на чужой файл у такого каталога нет: спор — ошибка дерева
	ld	a,(dir_loose) : and #C0
	ld	a,CONT_PAGE : jr nz,.set
	ld	a,HEAD_PAGE
.set	jr	page_set

;--- dir_hit: кластер файла v_bmc уже занят. Если каталогом — отметить, на что попал файл.
;    «Продолжение каталога» здесь — любой кластер из CONT_PAGE. Есть в ней и первые кластеры
;    каталогов, чьим записям верить нельзя (dir_mark): прав на чужой файл они не дают. А
;    «кластер первый у каталога» — тот, что есть только в HEAD_PAGE.
;    dh_bad  — файл начинается на продолжении каталога;
;    dh_head — кластер первый у каталога и нужен файлу по размеру;
;    dh_need — кластер последний из нужных.
;    Цепочки, сойдясь, не расходятся: файл, вошедший в каталог, идёт по нему до конца.
;    Поэтому если начало каталога нужно файлу по размеру, а цепочка не короче размера, у него
;    есть и dh_head, и dh_need (пусть в разных окнах). Вошёл на продолжении — только dh_need,
;    а начинается прямо на нём — dh_bad; dh_need тогда ставится, только если нужных кластеров
;    больше одного, но это уже неважно: ремонта не будет и так.
;    Цепочка короче размера — последнего нужного кластера в ней нет, и dh_head остаётся
;    один: такой файл повреждён сам, и .detect в chkdsk.asm его не считает. См. dir_conflict.
dir_hit:
	ld	a,CONT_PAGE : call page_test : jr nz,.cont
	ld	a,HEAD_PAGE : call page_test : ret z	; занят другим файлом
	call	len_less : ret nc			; лишний хвост: по размеру не нужен
	ld	a,1 : ld (dh_head),a
	jr	.need
.cont	ld	a,HEAD_PAGE : call page_test		; A = 0 — запись о каталоге лежит не там, где старые
	ld	hl,fake : or (hl) : ld (hl),a			; иначе и сама, может быть, старая
	ld	hl,v_chainlen : call is_zero32 : jr nz,.need
	inc	a : ld (dh_bad),a
	ret
.need	call	last_needed : ret nz
	ld	a,1 : ld (dh_need),a
	ret

;--- last_needed: Z, если кластер цепочки номер v_chainlen (с нуля) — последний из
;    нужных файлу по размеру
last_needed:
	ld	hl,v_tmp2 : ld de,v_chainlen : call copy32
	call	inc32
	ld	de,v_explen : jp cmp4
; Claude - 2026-12-27 - end

;--- fat_next_cached: следующий кластер цепочки: v_markclus = FAT[v_markclus]. Прочитанный
;    сектор FAT остаётся в fat_buf (его номер — v_fatcache), и пока записи в нём, диск не
;    читается. Вых: CF=1 — цепочка кончилась, а fat_end — почему. Номер на входе вне тома —
;    тоже CF=1, но FAT не читается и fat_end прежний (вызывающие проверяют номер сами).
fat_next_cached:
	call	markclus_valid
	ret	c
	; Запись FAT — 4 байта, в секторе их 128: нужный сектор = v_fatstart + v_markclus / 128
	ld	hl,v_tmp : ld de,v_markclus : call copy32
	ld	b,7
.sh	ld	hl,v_tmp : call shr32_1 : djnz .sh
	ld	hl,v_tmp : ld de,v_fatstart : call add32		; читаемая FAT
	; тот же сектор, что лежит в fat_buf?
	ld	hl,v_tmp : ld de,v_fatcache : call cmp4
	jr	z,.have
	ld	hl,v_fatcache : ld de,v_tmp : call copy32	; нет: запомнить, какой будет
	di
	ld	hl,(v_tmp) : ld de,(v_tmp+2)
	ld	ix,fat_buf
	call	sd_read_sector
	ei
.have
	ld	a,(v_markclus) : and 127			; смещение записи = (markclus & 127) * 4
	ld	l,a : ld h,0 : add hl,hl : add hl,hl
	ld	de,fat_buf : add hl,de
	ld	de,v_markclus : ld bc,4 : ldir
	ld	a,(v_markclus+3) : and #0F : ld (v_markclus+3),a	; FAT32: значащие только младшие 28 бит
	; Маркер конца или негодный номер?  Claude - 2026-12-27: fat_end — чем кончилась цепочка:
	; 0 = EOC, 1 = плохой или чужой номер, 2 = кластер помечен свободным
	xor	a : ld (fat_end),a
	ld	a,(v_markclus+3) : cp #0F : jr nz,.nE
	ld	a,(v_markclus+2) : cp #FF : jr nz,.nE
	ld	a,(v_markclus+1) : cp #FF : jr nz,.nE
	ld	a,(v_markclus+0) : cp #F8 : jr c,.nE
	scf : ret					; >= 0x?FFFFFF8 -> EOC (конец цепочки)
.nE	ld	hl,v_markclus : ld a,(hl) : inc hl : or (hl) : inc hl : or (hl) : inc hl : or (hl)
	ld	a,2 : jr z,.broken			; 0 -> кластер свободен
	call	markclus_valid
	ret	nc
	ld	a,1					; 1, «плохой» (BAD) или за пределами тома -> стоп
.broken	ld	(fat_end),a
	scf : ret

;--- markclus_valid: CF=1, если такого кластера на томе нет: номера идут от 2 до
;    v_allocunits+1. v_markclus не меняется, v_tmp2 портится.
markclus_valid:
	ld	a,(v_markclus+1) : or a : jr nz,.max
	ld	a,(v_markclus+2) : or a : jr nz,.max
	ld	a,(v_markclus+3) : or a : jr nz,.max
	ld	a,(v_markclus+0) : cp 2 : ret c
.max	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : call inc32
	ld	hl,v_tmp2 : ld de,v_markclus : call sub32
	ret						; CF=1 — номер больше последнего кластера

;--- bm_mark_xlink: как bm_set, но если бит уже стоял — кластер принадлежит и другой цепочке
;    (перекрёстная ссылка) или эта цепочка замкнута: v_xlink растёт на 1 (режим 2), но не
;    дальше #FFFFFFFF. У замкнутой цепочки это ещё не итог, его уточнит .loop.
;    Вых: xl_last = 0 — кластер вне окна, 1 — был занят, 2 — был свободен.
bm_mark_xlink:
	xor	a : ld (xl_last),a			; Claude - 2026-12-27
	call	bm_addr
	ret	c					; вне окна -> сосчитается в своём окне
	ld	a,(hl) : and c : jr z,.set
	ld	a,1 : ld (xl_last),a
	ld	hl,v_xlink : jp inc_max			; уже занят: перекрёстная ссылка
.set	ld	a,(hl) : or c : ld (hl),a
	ld	a,2 : ld (xl_last),a
	ld	hl,xl_new : jp inc32

; Claude - 2026-12-28 - begin
;--- clus_mix: v_tmp2 = перемешанный номер кластера (DE); DE = v_tmp2. Номера у разных наборов
;    кластеров нередко дают равную сумму (3 + 6 = 4 + 5), а перемешанные — только случайно, и
;    чтобы сразу совпали обе суммы, почти не бывает. Способ — сеть Фейстеля, четыре круга:
;    номер делится пополам, к одной половине прибавляется перемешанная другая, и они меняются
;    местами.
clus_mix:
	ex	de,hl
	ld	e,(hl) : inc hl : ld d,(hl) : inc hl	; DE — младшая половина, HL — старшая
	ld	a,(hl) : inc hl : ld h,(hl) : ld l,a
	ld	b,4
.round	push	de : push hl
	ld	hl,#9E37 : add hl,de
	; Три строки вместе: HL = HL xor HL<<7, потом xor HL>>9 и xor HL<<8. Первая меняет только
	; H; бит 7 в L, который меняет тот же сдвиг, — во второй, вместе с HL>>9
	ld	a,h : rra : ld a,l : rra : xor h : ld h,a
	ld	a,l : rra : ld a,h : rra : xor l : ld l,a
	xor	h : ld h,a
	pop	de
	add	hl,de : ex de,hl
	pop	hl
	djnz	.round
	ld	(v_tmp2),de : ld (v_tmp2+2),hl
	ld	de,v_tmp2
	ret
; Claude - 2026-12-28 - end

;--- follow_chain: пройти цепочку кластеров от v_markclus, считая длину в v_chainlen.
;    walk_mode 1 — отметить каждый кластер в карте;
;    walk_mode 2 — отметить и найти уже занятые (bm_mark_xlink);
;    walk_mode 3, 9 — только счёт длины;
;    walk_mode 4 — снять перекрёстные ссылки (см. .xl4 ниже);
;    walk_mode 10 — только счёт длины и без прогресса (длина каталога);
;    walk_mode 11 — есть ли все кластеры в карте, построенной по другой копии FAT.
; Claude - 2026-12-27 - begin
;    Вых: ch_loop=1 — цепочка замкнута; v_chainlen — её длина, а у замкнутой — сколько в ней
;    разных кластеров, и только в режиме 2 (в режимах 9 и 10 это сосчитает open_chain);
;    ch_broken — конец не EOC (значения fat_end); v_prevclus — последний кластер, но не у
;    пустой цепочки (v_chainlen=0: там осталось от прежней). А у замкнутой это последний
;    из разных кластеров — тот, после которого её размыкают, — только в режиме 2 и после
;    open_chain. В прочих режимах — кластер, пройденный перед самой остановкой: у
;    3 -> 4 -> 5 -> 3 режим 1 запоминает 5 и на втором круге останавливается, придя
;    к нему из 4: в v_prevclus — 4. Режим 4 на чужом кластере
;    останавливается: v_xlempty=1, если он первый; если обрезано сразу (.xl4tr), последним
;    стал v_truncclus; если место только записано в таблицу (xl_note), FAT пока прежняя.
;    Проход обрезки по таблице (.apply) тоже кончается на v_truncclus, а в v_prevclus там
;    кластер перед ним: самый последний шаг, на котором ставится EOC, его уже не меняет.
;    Обрезан за первым же кластером — в v_prevclus осталось от прежней цепочки.
;    Петля ищется алгоритмом Брента: кластер сравнивается с запомненным, а запоминаются
;    1-й, 3-й, 7-й и так далее (2^n - 1) до 65535-го, потом 196607-й, 393215-й... Почему после
;    65535-го шаг другой — см. ниже у .new. Повтор виден, только когда запомнен кластер самого
;    круга, поэтому короткий круг за длинным началом проходится не раз: в цепочке
;    3 -> 4 -> 5 -> 6 -> 6 запоминаются 3, 5 и 6, и остановка — на восьмом шаге.
;    Цепочка длиннее тома — тоже петля.
follow_chain:
	ld	hl,v_chainlen : call zero32
	ld	hl,v_fcmark   : call zero32
	xor	a : ld (v_xlempty),a			; выходной флаг режима 4
	ld	(ch_loop),a : ld (ch_broken),a : ld (ch_none),a
	ld	(dh_head),a : ld (dh_need),a : ld (xl_last),a
	ld	(xl_need),a : ld (xl_extra),a : ld (xl_hit),a
	ld	hl,xl_new     : call zero32
	ld	hl,fc_lim     : call zero32 : inc (hl)
	ld	hl,fc_left    : call zero32 : inc (hl)
	ld	hl,v_xlwas : ld de,v_xlink : call copy32
	ld	hl,v_headclus : ld de,v_markclus : call copy32
	call	markclus_valid : ret c			; первого кластера нет на томе -> пустая цепочка
.go
	ld	a,(v_markclus) : ld hl,v_fcmark : cp (hl) : jr nz,.new
	ld	de,v_markclus : call cmp4 : jp z,.loop
.new	ld	hl,(fc_left) : dec hl : ld (fc_left),hl
	ld	a,h : or l : jr nz,.step
	ld	hl,(fc_left+2) : ld a,h : or l : jr z,.mark
	; Младшие 16 бит счётчика стали нулём: вычесть 1 из старших. Когда в fc_lim младшие
	; 16 бит — нули (от 65536), первый же dec даёт в них #FFFF без вычитания из старших, и
	; до следующей отметки проходит на 65536 кластеров больше. Алгоритму это всё равно
	dec	hl : ld (fc_left+2),hl : jr .step
.mark	ld	hl,fc_lim : call shl32_1
	ld	hl,fc_left : ld de,fc_lim : call copy32
	ld	hl,v_fcmark : ld de,v_markclus : call copy32
	ld	hl,v_tmp2 : ld de,v_allocunits : call copy32
	ld	hl,v_tmp2 : ld de,v_chainlen : call sub32
	jp	c,.loop
.step	ld	a,(walk_mode) : cp 4 : jp z,.xl4	; режим 4: снять перекрёстную ссылку
	cp	3 : jp z,.cnt				; режим 3: только счёт длины
	cp	11 : jr z,.outer			; режим 11: есть ли кластер в карте другой копии
	cp	9 : jp nc,.cnt				; режим 9: то же, для класса файла; 10 — для dir_walk
	ld	hl,v_bmc : ld de,v_markclus : call copy32
	ld	a,(walk_mode) : cp 2 : jr z,.det
	call	bm_set					; режим 1: кластер занят
	jp	.cnt
.det	call	bm_mark_xlink				; режим 2: а не был ли он уже занят?
	ld	a,(xl_last) : or a : jp z,.cnt		; вне окна
	dec	a : jr nz,.mine
	call	dir_hit
	ld	hl,xl_hit : ld a,(hl) : or a : jr nz,.owner
	inc	(hl)
	ld	hl,xl_at : ld de,v_chainlen : call copy32	; первый занятый кластер цепочки
.owner	; Заняла его запись на вид старая, а эта настоящая? Спор — тот же, что наоборот
	ld	a,(xl_pass) : dec a : jr z,.wanted	; в проходе 1 таких ещё нет, OLD_PAGE — о другом
	ld	a,(dir_solid) : or a : jr z,.wanted
	ld	a,OLD_PAGE : call page_test : jr z,.wanted
	ld	a,1 : ld (fake),a
.wanted
	; Чужой кластер: нужен файлу по размеру или первый лишний? Ссылка на лишний — одна
	; ошибка в конце цепочки, данные от неё не страдают
	call	len_eq : jr z,.extra
	call	len_less : jr nc,.cnt
	ld	a,1 : ld (xl_need),a
	jr	.cnt
.extra	ld	a,(rec_ok) : ld (xl_extra),a		; у старой записи не в счёт, как и в v_long
	jr	.cnt
.outer	ld	hl,v_bmc : ld de,v_markclus : call copy32
	call	bm_test : jr c,.cnt
	jr	nz,.cnt
	inc	a : ld (xl_last),a			; было 0
	jr	.cnt
.mine	; Кластер достался этому файлу. Если он нужен по размеру, это данные: засчитать их копии
	; FAT. При ремонте он может достаться и другому целому файлу, который с него
	; начинается, но сумма по тому от этого не меняется (см. detect_walk). Исключение —
	; кластер, свободный в обеих копиях: чьё-то начало — не данные, и .none вычтет его обратно
	ld	a,(xl_pass) : cp 3 : jr z,.cnt		; нужно только для сравнения копий FAT
	ld	a,(dir_solid) : or a : ld a,OLD_PAGE : call z,page_set
	ld	a,(rec_ok) : or a : jr z,.cnt		; старая запись — не данные
	call	len_less : jr nc,.cnt			; лишний хвост
	ld	de,v_markclus
	ld	a,(dir_solid) : or a
	ld	hl,v_data : jr nz,.known
	ld	hl,v_fresh				; новый файл из записи, на вид старой
.known	call	inc32
	call	.after : call add32			; сумма номеров
	call	.after : push hl
	call	clus_mix : pop hl
	call	add32					; и перемешанных
	ld	a,3 : ld (xl_last),a
.cnt	ld	hl,v_chainlen : call inc32
	; прогресс: кластер файла — 1 балл, от него читается только запись FAT
	ld	a,(walk_mode) : cp 10 : jr z,.quiet
	ld	hl,v_dscan : call inc_max
	ld	a,1 : call prog_tick
.quiet	ld	hl,v_prevclus : ld de,v_markclus : call copy32
	call	fat_next_cached
	jp	nc,.go
	ld	a,(fat_end) : ld (ch_broken),a
	cp	2 : ret nz
	; Последний кластер файла свободен. Если и в другой копии FAT, ссылка на него может
	; быть неверной; а если он первый, это не данные файла.
	ld	a,(walk_mode) : cp 2 : ret nz
	ld	a,(xl_pass) : cp 3 : ret z
	ld	hl,v_markclus : ld de,v_prevclus : call copy32
	call	other_free : ret nz
	ld	hl,v_tmp2 : ld de,v_chainlen : call copy32
	call	dec32
	call	is_zero32 : jr z,.none
	ld	a,(xl_last) : cp 2 : ret c			; не в этом окне или занят раньше
	jr	nz,.needed
.spare	ld	a,(rec_ok) : or a : ret z			; старая запись не в счёт
	ld	hl,v_junk : jp inc32
.needed	ld	hl,v_doubt : ld a,(dir_solid) : or a : jr nz,.doubt
	ld	hl,v_fdoubt				; его данные — в v_fresh
.doubt	call	inc32
	ld	a,(xl_pass) : dec a : ret nz
	ld	a,OLD_PAGE : jp page_set		; не начало ли это другого целого файла?
.none	inc	a : ld (ch_none),a			; было 0
	ld	a,(xl_last) : cp 3 : jr z,.dead
	cp	2 : jr z,.spare				; достался пустому файлу
	; Занят раньше — целым файлом, кончающимся здесь? Ремонт оставит кластер тому, чьё это
	; начало (ступень 0 в repair_xlink), и счёт не должен зависеть от порядка записей
	ld	a,(xl_pass) : dec a : ret nz
	ld	a,OLD_PAGE : call page_test : ret c
	ret	z
	ld	a,OLD_PAGE : call page_clear
	ld	hl,v_doubt : call dec32
.dead	ld	hl,v_data : call dec32
	ld	hl,v_sum  : ld de,v_prevclus : call sub32
	call	clus_mix
	ld	hl,v_mix  : jp sub32
.after	ld	bc,4 : add hl,bc
	ret
.loop	ld	a,1 : ld (ch_loop),a
	ld	a,(walk_mode) : cp 2 : ret nz
	; Петля — одна перекрёстная ссылка (на саму себя), а не все кластеры второго круга.
	; Общие с другими цепочками считаются отдельно: разных кластеров цепочки в этом
	; окне минус те, что заняла она сама.
	call	loop_end
	ld	hl,v_xlink    : call zero32
	ld	hl,v_markclus : ld de,v_headclus : call copy32
.seen	ld	hl,v_bmc : ld de,v_markclus : call copy32
	call	bm_addr
	ld	hl,v_xlink : call nc,inc32
	ld	hl,v_chainlen : call inc32			; loop_end оставил 0
	ld	hl,v_markclus : ld de,v_truncclus : call cmp4 : jr z,.counted
	call	fat_next_cached
	jr	.seen
.counted
	; Первый занятый кластер — уже второй круг? Тогда чужих в цепочке нет
	ld	hl,v_tmp2 : ld de,xl_at : call copy32
	ld	de,v_chainlen : call sub32 : jr c,.foreign
	xor	a : ld (xl_hit),a			; без него xl_need и xl_extra никто не смотрит
.foreign
	ld	hl,v_xlink : ld de,xl_new : call sub32
	ld	a,(detect_w0) : or a : call nz,inc32
	ld	de,v_xlwas : call add32 : ret nc
	ld	hl,#FFFF : ld (v_xlink),hl : ld (v_xlink+2),hl	; дальше счёт стоит, как в inc_max
	ret

;--- режим 4: снять перекрёстные ссылки. На этапе 1 каждый кластер цепочки в этом окне
;    занимается в карте (bm_set). На этапе 0 (xl_pass=0) — нет: там в карте заранее отмечены
;    каталоги и начала целых файлов, и цепочки только сверяются с ними. Кластер уже занят
;    другой цепочкой или каталогом — эта обрезается: в FAT её предыдущий кластер
;    получает EOC, а если занят первый, v_xlempty=1 — файл станет пустым.
;    Кластер остаётся тому, кто занял его раньше; очерёдность — в repair_xlink.
;    Предыдущий кластер в другом окне мог и сам быть общим — тогда обрезать за ним
;    нельзя, EOC достался бы и владельцу. Место записывается в таблицу (xl_note):
;    сошедшиеся цепочки дальше не расходятся, поэтому ближайшее к началу файла
;    место из всех окон — настоящее, и обрезает по нему отдельный проход (xl_apply).
.xl4	ld	a,(xl_apply) : or a : jr nz,.apply
	ld	hl,v_bmc : ld de,v_markclus : call copy32
	call	bm_test					; CF=1 — вне окна; иначе NZ — уже занят
	jp	c,.cnt					; вне окна -> обработается в своём окне
	jr	nz,.xl4hit				; занят: перекрёстная ссылка
	ld	a,(xl_pass) : or a			; проход 0 кластеров не занимает
	call	nz,bm_set
	jp	.cnt
.xl4hit	ld	hl,v_chainlen : call is_zero32 : jr nz,.xl4prev	; есть предыдущий кластер для обрезки
	ld	a,(xl_pass) : or a : jr nz,.xl4empty
	; Этап 0: первый кластер отмечен в карте. Z — в HEAD_PAGE его нет: это начало самого файла
	; или другого целого, идти дальше. NZ — это начало каталога: файл станет пустым. На
	; продолжении каталога начаться он не мог: ремонта такого дерева нет (dir_conflict)
	ld	a,HEAD_PAGE : call page_test : jp z,.cnt
.xl4empty
	ld	a,1 : ld (v_xlempty),a			; общий кластер — первый -> вызывающий опустошит файл
	ld	a,XL_PAGE : call MNGC_PL
	call	xl_drop					; тогда и обрезать его в другом окне незачем
	jp	page_test.back
.xl4prev
	ld	hl,v_bmc : ld de,v_prevclus : call copy32
	call	bm_addr
	jr	c,xl_note				; предыдущий вне окна
	ld	a,XL_PAGE : call MNGC_PL
	call	xl_drop
	call	page_test.back
	ret	nc					; место из другого окна ближе к началу
	ld	hl,v_truncclus : ld de,v_prevclus
.xl4tr	call	copy32
	jp	set_fat_eoc				; FAT[truncclus] = EOC (вторая копия — сейчас или в finish_fats)
.apply	; обрезать за кластером, записанным в таблице для этого файла
	ld	hl,(xl_ptr) : ld de,8 : add hl,de : ex de,hl
	ld	hl,v_markclus : call cmp4 : jp nz,.cnt
	ld	hl,v_chainlen : call inc32
	ld	hl,v_truncclus : ld de,v_markclus
	jr	.xl4tr

;--- Таблица мест обрезки в XL_PAGE, по 12 байт: номер файла в обходе (v_filecnt), номер
;    занятого кластера в цепочке (v_chainlen) и кластер перед ним (v_prevclus). xl_note
;    подключает страницу и возвращает BM_PAGE; остальным она нужна в #C000.
XL_MAX		equ	255			; файлов больше -> остальные следующим проходом
xl_table	equ	#C000
xl_note:
	ld	a,XL_PAGE : call MNGC_PL
	call	.note
	jp	page_test.back
.note	call	xl_find : jr z,.have
	ld	a,(xl_count) : cp XL_MAX : jr c,.add
	ld	a,1 : ld (xl_over),a
	ret
.add	ld	hl,xl_live : inc (hl)
	ld	l,a : inc a : ld (xl_count),a
	ld	h,0 : ld d,h : ld e,l
	add	hl,hl : add hl,de : add hl,hl : add hl,hl	; *12
	ld	de,xl_table : add hl,de
	push	hl
	ld	de,v_filecnt : call copy32
	pop	hl
	jr	.store
.have	call	xl_near : ret nc
.store	ld	de,4 : add hl,de : ex de,hl
	ld	hl,v_chainlen : ld bc,4 : ldir
	ld	hl,v_prevclus : ld bc,4 : ldir
	ret

;--- xl_drop: место обрезки файла — здесь, а не в таблице: вычеркнуть его оттуда. CF=0 — нет,
;    место в таблице ближе к началу. XL_PAGE уже в #C000. У файла, который станет пустым,
;    v_chainlen = 0: ближе места не бывает
xl_drop:
	call	xl_find : scf : ret nz
	call	xl_near : ret nc
	call	zero32					; файлы нумеруются с 1
	ld	hl,xl_live : dec (hl)
	scf : ret

;--- xl_find: Z — в таблице есть файл v_filecnt, HL = его запись
xl_find:
	ld	a,(xl_count) : or a : jr z,.none
	ld	b,a
	ld	hl,xl_table
.next	ld	de,v_filecnt : call cmp4 : ret z
	ld	de,12 : add hl,de
	djnz	.next
.none	or	1
	ret

;--- xl_near: CF=1, если v_chainlen меньше номера кластера в записи HL. Сохраняет HL.
xl_near:
	push	hl
	ld	de,4 : add hl,de : ex de,hl
	ld	hl,v_tmp2 : push de : ld de,v_chainlen : call copy32 : pop de
	call	sub32
	pop	hl
	ret

;--- dir_conflict: после всех окон: бит 0 tree_bad, если какой-то файл начинается на
;    продолжении каталога или входит на него кластером, нужным по размеру, а сама
;    цепочка не короче размера. Неверна ссылка каталога или файла — по тому не понять.
dir_conflict:
	ld	hl,v_dhneed : ld de,v_dhhead : call cmp4
	ld	a,(dh_bad) : jr nz,.bad
	or	a : ret z
.bad	ld	hl,tree_bad : set 0,(hl)
	ret

;--- open_chain: follow_chain для режимов 9 и 10, где о замкнутой цепочке надо знать, сколько в ней
;    разных кластеров (v_chainlen). При ремонте (режим 9) она ещё и размыкается на диске.
;    При xl_pass=3 диск не меняется: так классы файлов узнаёт проверка, а dir_walk (режим
;    10) — длину каталога; кольцо каталога остаётся, о нём скажет tree_bad (.more).
open_chain:
	call	follow_chain
	ld	a,(ch_loop) : or a : ret z
	call	loop_end
	ld	a,(xl_pass) : cp 3 : call nz,set_fat_eoc
	xor	a : ld (ch_loop),a
	ld	hl,v_chainlen : call zero32
	ld	hl,v_markclus : ld de,v_headclus : call copy32
.next	ld	hl,v_chainlen  : call inc32
	ld	hl,v_prevclus  : ld de,v_markclus : call copy32
	ld	de,v_truncclus : call cmp4 : ret z
	call	fat_next_cached
	jr	.next

;--- loop_end: после follow_chain с ch_loop=1: v_headclus — первый кластер цепочки,
;    v_markclus — какой-то кластер круга. Вых: v_truncclus — последний из
;    неповторяющихся кластеров; v_chainlen=0 — здесь она счётчик, и разные кластеры
;    вызывающий считает сам. Прогресс при этом стоит: это повторный проход по тем же
;    кластерам, и засчитать их второй раз нельзя. Длина круга — обходом круга; указатель, ушедший от
;    начала на эту длину, и второй, идущий от начала, сходятся на входе в круг.
loop_end:
	ld	hl,v_loopmark : ld de,v_markclus : call copy32
	ld	hl,v_chainlen : call zero32
.len	ld	hl,v_chainlen : call inc32
	call	fat_next_cached
	ld	hl,v_markclus : ld de,v_loopmark : call cmp4 : jr nz,.len
	ld	hl,v_markclus : ld de,v_headclus : call copy32
.lead	call	.next
	ld	hl,v_chainlen : call dec32
	call	is_zero32 : jr nz,.lead
	ld	hl,v_loopmark : ld de,v_headclus : call copy32
.both	ld	hl,v_markclus : ld de,v_loopmark : call cmp4 : jr z,.cut
	call	.next
	ld	hl,v_bmc      : ld de,v_markclus : call copy32
	ld	hl,v_markclus : ld de,v_loopmark : call copy32
	call	fat_next_cached
	ld	hl,v_loopmark : ld de,v_markclus : call copy32
	ld	hl,v_markclus : ld de,v_bmc      : call copy32
	jr	.both
.next	ld	hl,v_prevclus : ld de,v_markclus : call copy32
	jp	fat_next_cached
.cut	ld	hl,v_truncclus : ld de,v_prevclus : jp copy32

; Claude - 2026-12-27 - end

;--- cmp4: вых: Z если (HL)==(DE) на протяжении 4 байт
cmp4:
	push	hl : push de : push bc
	ld	b,4
.l	ld	a,(de) : cp (hl) : jr nz,.ne
	inc	hl : inc de : djnz .l
	pop	bc : pop de : pop hl
	xor	a : ret					; Z (равны)
.ne	pop	bc : pop de : pop hl
	or	1 : ret					; NZ (различаются)
