;//////////////////////////////////////////////////////////////
;//  ChkDsk FAT32 — точка входа сборки и упаковка плагина (.WMF).
;//
;//  Этот файл собирает плагин из частей: заголовок, основной код и «переходники» —
;//  короткие процедуры для вызова функций Wild Commander. Готовый плагин пишется в
;//  ..\CHKDSK.WMF (см. SAVEBIN в конце).
;//  Сборка: sjasmplus main.asm  (см. build.bat). Учебник §6.
;//////////////////////////////////////////////////////////////
	DEVICE ZXSPECTRUM128

	INCLUDE "wc_api.inc"		; адреса и номера функций API Wild Commander
	INCLUDE "colors.inc"		; символические имена цветов для атрибутов окон
	INCLUDE "tsconf.inc"		; аппаратные порты TS-Conf
	INCLUDE "wc_core.inc"		; адреса драйвера диска WC и переменных ядра

startCode
	ORG #0000
	INCLUDE "wc_header.inc"		; заголовок плагина (.WMF) лежит в начале файла, по #0000

	ALIGN 512			; заголовок занимает ровно один сектор: код читается со следующего
	DISP #8000			; код будет работать по адресу #8000 (окно 2), а в файле он — сразу
					;   за заголовком
mainStart
	INCLUDE "chkdsk.asm"		; основной код: скан, отчёт, ремонт

;---- Переходники к функциям WC ----
; Все функции вызываются через один адрес _WCAPI (#6006), номер функции — в A. Если сама
; функция ждёт что-то в A, это передаётся в A': EX AF,AF' прячет его туда, и A свободен для
; номера; WC перед вызовом вернёт значение в A (учебник §6.3). JP вместо CALL: функция
; вернётся сразу туда, откуда вызвали переходник.
; IFUSED — собрать, только если переходник кто-то вызывает: лишние не занимают места.
	IFUSED PRWOW
PRWOW:	ld a,_PRWOW			; вывести окно (структура SOW в IX)
	jp _WCAPI
	ENDIF

	IFUSED RRESB
RRESB:	ld a,_RRESB			; стереть окно (восстановить фон под ним)
	jp _WCAPI
	ENDIF

	IFUSED PRSRW
PRSRW:	ld a,_PRSRW			; печать строки в окне (HL=текст: где он может лежать — см. wc_api.inc)
	jp _WCAPI
	ENDIF

	IFUSED TXTPR
TXTPR:	ld a,_TXTPR			; вывод многострочного текста в окне
	jp _WCAPI
	ENDIF

	IFUSED GADRW
GADRW:	ld a,_GADRW			; получить адрес в окне
	jp _WCAPI
	ENDIF

	IFUSED ESC
ESC:	ld a,_ESC			; опрос клавиши ESC
	jp _WCAPI
	ENDIF

	IFUSED ANYK
ANYK:	ld a,_ANYK			; опрос любой клавиши; NZ = нажата
	jp _WCAPI
	ENDIF

	IFUSED ENKE
ENKE:	ld a,_ENKE			; опрос клавиши ENTER
	jp _WCAPI
	ENDIF

	IFUSED LOAD512
LOAD512: ld a,_LOAD512			; читать файл: B блоков по 512 байт в (HL)
	jp _WCAPI
	ENDIF

	IFUSED SAVE512
SAVE512: ld a,_SAVE512			; писать файл: B блоков по 512 байт из (HL)
	jp _WCAPI
	ENDIF

	IFUSED STREAM
STREAM:	ld a,_STREAM			; #39 — поток/устройство (параметры в D/B/C)
	jp _WCAPI
	ENDIF

	IFUSED FENTRY
FENTRY:	ld a,_FENTRY			; #3B — найти запись (HL=флаг,имя,0); вых: Z = не найдено
					;   или не прочитано: см. _FENTRY в wc_api.inc
	jp _WCAPI
	ENDIF

	IFUSED GDIR
GDIR:	ld a,_GDIR			; #3F — сделать найденный каталог активным (после FENTRY). Не в
					;   потоке самой панели: см. _GDIR в wc_api.inc
	jp _WCAPI
	ENDIF

	IFUSED NXTETY2
NXTETY2: ex af,af'			; какие записи нужны: A -> A'
	ld a,_NXTETY2			; #3A — следующая запись каталога
	jp _WCAPI
	ENDIF

	IFUSED NORK
NORK:	ex af,af'			; байт: A -> A'
	ld a,_NORK			; #0A — вывести байт как 2 hex-цифры по адресу HL
	jp _WCAPI
	ENDIF

	IFUSED MNGC_PL
MNGC_PL: ex af,af'			; номер страницы: A -> A'
	xor a				; #00 — подключить страницу плагина в окно #C000
	jp _WCAPI
	ENDIF

	IFUSED MNG0_PL
MNG0_PL: ex af,af'			; номер страницы: A -> A'
	ld a,_MNG0_PL			; #4E — подключить страницу плагина в окно #0000
	jp _WCAPI
	ENDIF

	IFUSED YN
YN:	ex af,af'			; режим: A -> A'
	ld a,_YN			; #08 — диалог OK/Cancel; Z и NZ — ответ, но только при A = #FF
	jp _WCAPI
	ENDIF

	IFUSED INT_PL
INT_PL:	ex af,af'			; режим: A -> A'
	ld a,_INT_PL			; #56 — что делает WC в кадровом прерывании
	jp _WCAPI
	ENDIF

mainEnd
	ASSERT mainEnd <= fat_buf, "код плагина дошёл до буферов секторов"
	ENT

endCode
	SAVEBIN "../CHKDSK.WMF", startCode, endCode-startCode
