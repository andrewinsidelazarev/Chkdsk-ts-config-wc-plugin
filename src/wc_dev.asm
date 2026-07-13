;//////////////////////////////////////////////////////////////
;//  wc_dev.asm — sector I/O через драйвер устройства активной панели WC.
;//
;//  WC хранит драйверы панелей на физических страницах PNLPG+panel[+27]
;//  (обычно #F0/#F1). DRACT вызывает DOS_SWP(panel[+29]) только при первой
;//  активации панели (panel[+28]==0), поэтому дальнейший код не должен считать
;//  текущее содержимое W0 авторитетным указателем семейства устройства.
;//  Плагин заново устанавливает семейство/вариант в своей scratch-копии, не
;//  изменяя живую страницу панели.
;//
;//  СХЕМА ИЗОЛЯЦИИ:
;//   1. Клонируем page панели READ-ONLY в scratch plugin-page 2 (через W3).
;//   2. Мапим scratch в W0 (MNG0_PL) и зовём DOS_SWP(panel[+29]) — он пишет
;//      blob правильного семейства в #3800 нашего scratch, НЕ трогая #F0.
;//      DOS_SWP сам зовёт SELDEV (master/slave / SD slot).
;//   3. Для SD1/SD2 восстанавливаем BLKT из SDBSF/SDBSF2 (свежий DSDZC = 0).
;//   4. capture_driver проверяет JP-сигнатуры, kind_matches_panel сверяет
;//      семейство с panel[+29] и master/slave/SD-slot. Расхождение -> CF=1.
;//
;//  Симулятору НЕЛЬЗЯ предзаписывать сигнатуру в _activate_pg0 — её пишет
;//  только DOS_SWP (как на железе). Иначе тест проходит, а железо падает.
;//
;//  Перед sector DMA принудительно отключён cache W2 и проверяется DMA idle.
;//////////////////////////////////////////////////////////////

WC_DRV_WORK_PAGE equ 2

WC_KIND_NEMO	equ	0
WC_KIND_SDZC	equ	1
WC_KIND_NGS	equ	2
WC_KIND_SMUC	equ	3
WC_KIND_BAD	equ	#FF

;--- sd_init: изолировать драйвер семейства активной панели в scratch W0.
;//
;//  WC держит страницы драйверов панелей в PNLPG+panel[+27] (#F0/#F1), а DRACT
;//  вызывает DOS_SWP(panel[+29]) только при panel[+28]==0. Здесь DOS_SWP
;//  вызывается явно на изолированном scratch, чтобы получить именно семейство
;//  и вариант panel[+29], не изменяя живую страницу панели.
;//
;//  Схема изоляции: клонируем page панели READ-ONLY в scratch plugin-page 2,
;//  мапим scratch в W0 (MNG0_PL), и только тогда зовём DOS_SWP(device) — он
;//  DEHR-распаковывает blob ПРАВИЛЬНОГО семейства в #3800 внутри нашего scratch,
;//  не трогая живую страницу #F0. После DOS_SWP для SD1/SD2 свежий DSDZC имеет
;//  BLKT=0 (байтовая адресация) — восстанавливаем его из глобалов SDBSF/SDBSF2.
sd_init:
	di
	ld	(wc_panel_ix),ix
	xor	a
	ld	(wc_mount_valid),a	; база раздела появится только из живой driver-page панели
	ld	a,(WC_PG0)
	ld	(wc_saved_pg0),a
	ld	hl,(WC_FEP)
	ld	(wc_saved_fep_xpp),hl
	ld	hl,(WC_FEP2)
	ld	(wc_saved_fep2),hl
	ld	a,(ix+PANEL_DEV)
	ld	(wc_panel_dev),a	; authoritative device number -> DOS_SWP
	call	wc_bus_normalize

	call	wc_clone_panel_driver
	jr	c,.try_saved
	call	wc_capture_mount_lba	; сохранить ADDTOP до DOS_SWP, который обнулит VALS
	jr	c,.try_saved
	call	wc_install_family	; DOS_SWP на scratch W0 + restore SD BLKT
	jr	c,.try_saved
	call	wc_bus_normalize
	call	wc_capture_driver
	jr	c,.try_saved
	call	wc_kind_matches_panel	; теперь подпись гарантированно = panel[+29]
	jr	nc,.ready

.try_saved
	; Fallback: W0-page, активная при входе в plugin (тоже READ-only клонируется).
	call	wc_clone_saved_driver
	jr	c,.driver_error
	call	wc_install_family
	jr	c,.driver_error
	call	wc_bus_normalize
	call	wc_capture_driver
	jr	c,.driver_error
	call	wc_kind_matches_panel
	jr	c,.driver_error

.ready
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

;--- sd_read_sector: HL:DE=LBA, IX=512-byte destination.
sd_read_sector:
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
	call	WC_XPOZI
	call	wc_invalidate_sector_cache
	push	ix
	pop	hl
	ld	a,1
	call	WC_RDDSE
	call	wc_protect_panel
	or	a
	ret
.driver_error
	pop	ix
	pop	de
	pop	hl
	call	wc_update_driver_diag
	call	wc_protect_panel
	scf
	ret

;--- Инвалидировать все 256 cache-word буфера перед device->RAM DMA.
;    TS-DMA cache не snoop-ит; CPU self-write того же байта сбрасывает valid tag
;    даже при cache_en=0 и не меняет содержимое, которое сейчас всё равно будет
;    полностью заменено новым сектором.
wc_invalidate_sector_cache:
	push	af
	push	bc
	push	hl
	push	ix
	pop	hl
	ld	b,0			; DJNZ: 256 words = 512 bytes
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

;--- Сохранить базу раздела, который WC уже смонтировал для активной панели.
;//
;//  После wc_clone_panel_driver scratch содержит не только код драйвера, но и его
;//  персональную область VALS. В ней ADDTOP — точный LBA раздела панели, включая
;//  второй/extended-раздел, выбранный самим WildDOS. Считать его нужно ДО DOS_SWP:
;//  распаковка семейства заново записывает #3800 и стирает смонтированную геометрию.
;//  Нулевой ADDTOP допустим (superfloppy), поэтому наличие значения отмечается
;//  отдельным флагом, а не проверкой четырёх байтов на ноль.
wc_capture_mount_lba:
	call	wc_select_driver	; подключить клон panel driver-page в W0
	ret	c
	ld	ix,(wc_panel_ix)
	ld	a,(ix+PANEL_INIT)	; только уже смонтированная WC панель имеет достоверный ADDTOP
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

;--- sd_write_sector: HL:DE=LBA, IX=512-byte source.
sd_write_sector:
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
	call	WC_XPOZI
	push	ix
	pop	hl
	ld	a,1
	call	WC_SDDSE
	call	wc_protect_panel
	or	a
	ret
.driver_error
	pop	ix
	pop	de
	pop	hl
	call	wc_update_driver_diag
	call	wc_protect_panel
	scf
	ret

wc_restore_panel:
	di
	call	wc_restore_saved_w0
	ld	ix,(wc_panel_ix)
	ei
	ret

;--- Подключить scratch штатным plugin API, не сырым сохранённым page id.
wc_select_driver:
	ld	a,WC_DRV_WORK_PAGE
	call	MNG0_PL
	ld	a,(WC_PG0)
	ld	(wc_driver_pg),a
	ld	b,a
	ld	a,(WC_PG2)		; plugin page0 сейчас исполняется в W2
	add	a,WC_DRV_WORK_PAGE
	cp	b			; pages плагина обязаны быть contiguous
	jr	nz,.bad
	ld	bc,#21AF
	ld	a,%00001110
	out	(c),a
	or	a
	ret
.bad
	scf
	ret

;--- Установить правильное СЕМЕЙСТВО драйвера на scratch W0.
;//  Вход: scratch уже смаплен в W0 (wc_select_driver/clone + MNG0_PL сделал это),
;//  wc_panel_dev = device number (panel[+29]). DOS_SWP DEHR-распаковывает blob
;//  семейства в #3800 внутри W0 = наш scratch, не трогая живую страницу #F0.
;//  Сам DOS_SWP зовёт SELDEV (выбор master/slave / SD slot). Для SD1/SD2 свежий
;//  DSDZC имеет BLKT=0 (байтовая адресация) — восстанавливаем из SDBSF/SDBSF2.
;//
;//  Ловушка версии: #401B — jump-entry DOS_SWP целевого CORE
;//  в W1 (#4000-#7FFF). Пока scratch смаплен в W0, CORE остаётся доступен,
;//  а DEHR пишет драйвер только в #3800+ scratch.
wc_install_family:
	call	wc_select_driver	; scratch plugin-page2 -> W0 (PG0/PW0/PE0)
	ret	c
	ld	a,(wc_panel_dev)
	call	WC_DOS_SWP		; распаковать семейство -> scratch #3800
	di				; NeoGS SELDEV внутри DOS_SWP делает EI/HALT
	call	wc_restore_sd_blkt
	ret

;--- Восстановить локальный DSDZC BLKT (#38D4) из глобалов WC после DOS_SWP.
;//  Только для SD1/SD2 (devices 1/6): свежий DSDZC имеет BLKT=0 -> byte-адресация
;//  (LBA*512), что неверно для SDHC. SDBSF/SDBSF2 (#6015/#6016) хранят флаг
;//  блочной адресации WC для SD1/SD2 соответственно. Для не-SD устройств BLKT
;//  не трогаем (DIDENEMO/DIDESMUC держат DRVRE там, но DOS_SWP+SELDEV уже
;//  выставил master/slave).
wc_restore_sd_blkt:
	ld	a,(wc_panel_dev)
	cp	WC_DEV_SDZC
	jr	z,.sd1
	cp	WC_DEV_SD2ZC
	jr	z,.sd2
.not_sd
	or	a			; CF=0: не-SD устройство, BLKT не трогаем
	ret
.sd2
	ld	a,(WC_SDBSF+1)		; SDBSF2 (#6016): SD2 block-addressing flag
	ld	(WC_BLKT),a
	or	a			; CF=0
	ret
.sd1
	ld	a,(WC_SDBSF)		; SDBSF (#6015): SD1 block-addressing flag
	ld	(WC_BLKT),a
	or	a			; CF=0
	ret

;--- Clone primary source: pF0/pF1 page из структуры панели (как FRST WC).
wc_clone_panel_driver:
	ld	ix,(wc_panel_ix)
	ld	a,WC_PNLPG
	add	a,(ix+PANEL_DRVPG)
	jp	wc_clone_page_a

;--- Fallback source: W0 page, которая была активна при входе в plugin.
wc_clone_saved_driver:
	ld	a,(wc_saved_pg0)

;--- A=physical source page. Source read-only, destination=plugin page2/W3.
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

;--- Capture immutable two-JP signature and classify the cloned family.
wc_capture_driver:
	ld	a,WC_KIND_BAD
	ld	(wc_driver_kind),a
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

	; DIDENEMO: C3 C8 39 / C3 E3 39
	ld	hl,(wc_sig1)
	ld	de,#39C8
	or	a
	sbc	hl,de
	jr	nz,.try_zc
	ld	hl,(wc_sig2)
	ld	de,#39E3
	or	a
	sbc	hl,de
	ld	a,WC_KIND_NEMO
	jr	z,.ok
	; DIDESMUC shares first target, second is #39EA.
	ld	hl,(wc_sig2)
	ld	de,#39EA
	or	a
	sbc	hl,de
	ld	a,WC_KIND_SMUC
	jr	z,.ok
	jr	.bad

.try_zc
	ld	hl,(wc_sig1)
	ld	de,#3C7A
	or	a
	sbc	hl,de
	jr	nz,.try_ngs
	ld	hl,(wc_sig2)
	ld	de,#3A7C
	or	a
	sbc	hl,de
	ld	a,WC_KIND_SDZC
	jr	z,.ok
	jr	.bad

.try_ngs
	ld	hl,(wc_sig1)
	ld	de,#38F1
	or	a
	sbc	hl,de
	jr	nz,.bad
	ld	hl,(wc_sig2)
	ld	de,#38E4
	or	a
	sbc	hl,de
	ld	a,WC_KIND_NGS
	jr	nz,.bad
.ok
	ld	(wc_driver_kind),a
	or	a
	ret
.bad
	scf
	ret

;--- IX+29 is used only as an expected-family assertion. It never selects or
;    rewrites a driver. A mismatch tries the saved entry W0 and then fails closed.
wc_kind_matches_panel:
	ld	a,(wc_panel_dev)
	or	a
	jr	z,.nemo
	cp	5
	jr	z,.nemo
	cp	1
	jr	z,.zc
	cp	6
	jr	z,.zc
	cp	2
	jr	z,.ngs
	cp	3
	jr	z,.smuc
	cp	4
	jr	z,.smuc
	scf
	ret
.nemo	ld	a,WC_KIND_NEMO : jr .check
.zc	ld	a,WC_KIND_SDZC : jr .check
.ngs	ld	a,WC_KIND_NGS : jr .check
.smuc	ld	a,WC_KIND_SMUC
.check
	ld	b,a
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
	ld	a,(WC_BLKT)		; #38D4 = DRVRE in Nemo/SMUC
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
	ld	a,(#3B39)		; DSDZC CS_ON immediate for SD1/SD2
	cp	b
	jr	z,.ok
.bad
	scf
	ret
.ok
	or	a
	ret

;--- Verify current scratch still contains the exact captured family.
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

;--- Минимальная подготовка I/O: W2 cache off + дождаться старого DMA.
;    Не трогаем SPI/IDE и не запускаем дополнительный DMA: штатный драйвер
;    полностью владеет своим интерфейсом, а его DMACTRL сам выбирает #42/#43.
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

;--- Header diagnostics: physical scratch page and actual family.
wc_update_driver_diag:
	ld	a,(wc_driver_pg)
	ld	de,txt_hdr_work
	call	store_hex8
	ld	a,(wc_driver_pg)
	ld	de,txt_ehdr_work
	call	store_hex8
	ld	a,'!'
	ld	b,a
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

wc_panel_ix		dw	0
wc_panel_dev		db	0
wc_driver_pg		db	0
wc_driver_kind		db	WC_KIND_BAD
wc_sig1			dw	0
wc_sig2			dw	0
wc_clone_src		db	0
wc_saved_pg0		db	0
wc_saved_fep_xpp	dw	0
wc_saved_fep2		dw	0
wc_prev_pg3		db	0
wc_mount_lba		ds	4	; ADDTOP активной панели, снятый до распаковки scratch-драйвера
wc_mount_valid		db	0	; 1, если панель была смонтирована; LBA=0 при этом допустим
