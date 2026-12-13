; =============================================================================
; SD.SYS - Fast MS-DOS Block Device Driver for nilseuropa/sdpp (16-bit 8086)
; Assemble: nasm -f bin -o SD.SYS SRC\SD.ASM
; Target  : Strictly 8086/8088 (no 186/286/386+ instructions)
; Install : DEVICE=SD.SYS in MS-DOS CONFIG.SYS
; Features:
;   - Auto-detects LPT1 base from BDA 0000:0408 (fallback 0x378)
;   - Supports SDSC/SDHC, MBR Partition 1 or superfloppy, 32-bit LBA (>32 MB)
;   - Fast CMD18+CMD12 multi-block reads with 4-byte unrolled stosw spi_read_512
;   - Discards init code & scratch buffer after CONFIG.SYS (~1.6 KB resident)
; =============================================================================

        cpu     8086
        bits    16
        org     0x0000

PIN_MOSI        equ 0x01                ; DB-25 Pin 2 (Data 0)
PIN_CLK         equ 0x02                ; DB-25 Pin 3 (Data 1)
PIN_CS          equ 0x04                ; DB-25 Pin 4 (Data 2, active low)
PIN_PWR         equ 0xF8                ; DB-25 Pins 5-9 high (SDPP bus power)
PIN_MISO        equ 0x10                ; DB-25 Pin 13 (Status bit 4, SLCT)

; -----------------------------------------------------------------------------
; MS-DOS Block Device Driver Header (18 bytes)
; -----------------------------------------------------------------------------
header:
        dd      -1                      ; Next device driver
        dw      0x0002                  ; Block device + 32-bit LBA (>32 MB)
        dw      strategy
        dw      interrupt
        db      1                       ; 1 drive unit
        db      'SDPP808'               ; 7-byte optional name

; -----------------------------------------------------------------------------
; BPB (25 bytes) + BPB Pointer Table
; -----------------------------------------------------------------------------
bpb_data:
bpb_bps:        dw 512                  ; Bytes per sector
bpb_spc:        db 1                    ; Sectors per cluster
bpb_resvd:      dw 1                    ; Reserved sectors
bpb_nfats:      db 2                    ; Number of FATs
bpb_root:       dw 512                  ; Root directory entries
bpb_tot16:      dw 0                    ; Total sectors (16-bit)
bpb_media:      db 0xF8                 ; Media descriptor
bpb_fatsz:      dw 0                    ; Sectors per FAT
bpb_spt:        dw 63                   ; Sectors per track
bpb_heads:      dw 16                   ; Number of heads
bpb_hidd:       dd 0                    ; Hidden sectors
bpb_tot32:      dd 0                    ; Total sectors (32-bit)

bpb_ptr_tbl:    dw bpb_data

; -----------------------------------------------------------------------------
; Resident State
; -----------------------------------------------------------------------------
rh_off:         dw 0
rh_seg:         dw 0
lpt_data_port:  dw 0x0378
lpt_stat_port:  dw 0x0379
cs_pwr:         db (PIN_CS | PIN_PWR)
sd_v2:          db 0
sd_hc:          db 0
part_lba_lo:    dw 0
part_lba_hi:    dw 0
rw_is_write:    db 0
sd_cmd_pkt:     times 6 db 0

; -----------------------------------------------------------------------------
; Strategy & Interrupt Entry Points
; -----------------------------------------------------------------------------
strategy:
        mov     [cs:rh_off], bx
        mov     [cs:rh_seg], es
        retf

interrupt:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    ds
        push    es

        mov     ax, cs
        mov     ds, ax
        cld

        les     bx, [rh_off]            ; ES:BX = Request Header
        mov     al, [es:bx + 2]         ; Command code

        cmp     al, 0
        je      .do_init
        cmp     al, 1
        je      .do_media_chk
        cmp     al, 2
        je      .do_build_bpb
        cmp     al, 4
        je      .do_read
        cmp     al, 8
        je      .do_write
        cmp     al, 9
        je      .do_write
        jmp     .ret_ok

.do_init:
        jmp     cmd_init

.do_media_chk:
        mov     byte [es:bx + 14], 1    ; 1 = Media unchanged
        jmp     .ret_ok

.do_build_bpb:
        mov     word [es:bx + 18], bpb_data
        mov     [es:bx + 20], cs
        jmp     .ret_ok

.do_read:
        mov     byte [rw_is_write], 0
        jmp     short .do_rw
.do_write:
        mov     byte [rw_is_write], 1

.do_rw:
        mov     cx, [es:bx + 18]        ; Sector count
        jcxz    .ret_ok

        mov     ax, [es:bx + 20]        ; Start sector (16-bit)
        xor     dx, dx
        cmp     ax, 0xFFFF
        jne     .lba_ready
        mov     ax, [es:bx + 26]        ; 32-bit start sector (DOS 3.31+)
        mov     dx, [es:bx + 28]
.lba_ready:
        add     ax, [part_lba_lo]
        adc     dx, [part_lba_hi]

        mov     di, [es:bx + 14]        ; Transfer offset
        mov     si, [es:bx + 16]        ; Transfer segment
        mov     es, si

        cmp     byte [rw_is_write], 1
        je      .wr_loop

        call    sd_read_multi
        jc      .rw_err
        jmp     short .ret_ok

.wr_loop:
        push    ax
        push    dx
        push    cx
        call    sd_write_block
        pop     cx
        pop     dx
        pop     ax
        jc      .rw_err
        add     di, 512
        jnc     .wr_nw
        mov     si, es
        add     si, 0x1000
        mov     es, si
.wr_nw:
        add     ax, 1
        adc     dx, 0
        loop    .wr_loop

.ret_ok:
        les     bx, [rh_off]
        mov     word [es:bx + 3], 0x0100        ; Done
        jmp     short .done

.rw_err:
        les     bx, [rh_off]
        mov     word [es:bx + 18], 0
        mov     ax, 0x810B                      ; Error + Done + Read fault
        cmp     byte [rw_is_write], 1
        jne     .err_st
        mov     ax, 0x810A                      ; Write fault
.err_st:
        mov     [es:bx + 3], ax

.done:
        pop     es
        pop     ds
        pop     bp
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        retf

; -----------------------------------------------------------------------------
; Bit-Banged SPI over LPT (nilseuropa/sdpp)
; -----------------------------------------------------------------------------
spi_xfer:
        push    bx
        push    dx
        mov     bl, al
        xor     bh, bh
%rep 8
        shl     bl, 1
        mov     al, [cs:cs_pwr]
        adc     al, 0
        mov     dx, [cs:lpt_data_port]
        out     dx, al                  ; CLK=0, MOSI setup
        or      al, PIN_CLK
        out     dx, al                  ; CLK=1
        mov     dx, [cs:lpt_stat_port]
        in      al, dx
        and     al, PIN_MISO
        add     al, 0xFF
        rcl     bh, 1
        mov     al, [cs:cs_pwr]
        mov     dx, [cs:lpt_data_port]
        out     dx, al                  ; CLK=0
%endrep
        mov     al, bh
        pop     dx
        pop     bx
        ret

sd_cs_low:
        push    ax
        push    dx
        mov     al, PIN_PWR
        mov     [cs:cs_pwr], al
        mov     dx, [cs:lpt_data_port]
        out     dx, al
        pop     dx
        pop     ax
        ret

sd_cs_high:
        push    ax
        push    dx
        mov     al, (PIN_CS | PIN_PWR)
        mov     [cs:cs_pwr], al
        mov     dx, [cs:lpt_data_port]
        out     dx, al
        mov     al, 0xFF
        call    spi_xfer
        pop     dx
        pop     ax
        ret

sd_send_cmd:
        push    bx
        push    cx
        push    si
        mov     si, sd_cmd_pkt
        mov     cx, 6
.sc_lp:
        mov     al, [cs:si]
        inc     si
        call    spi_xfer
        loop    .sc_lp
        mov     cx, 64
.sc_r1:
        mov     al, 0xFF
        call    spi_xfer
        test    al, 0x80
        jz      .sc_ok
        loop    .sc_r1
.sc_ok:
        pop     si
        pop     cx
        pop     bx
        ret

; Fast 512-byte SPI read into ES:DI (4-byte unrolled, 128 x 2 stosw)
spi_read_512:
        push    bx
        push    cx
        push    dx
        push    bp
        mov     dx, [cs:lpt_data_port]
        mov     bl, (PIN_PWR | PIN_MOSI)
        mov     bh, (PIN_PWR | PIN_MOSI | PIN_CLK)
        mov     bp, 128
.sr512_quad:
%rep 2
        xor     ch, ch
%rep 8
        mov     al, bh
        out     dx, al
        inc     dx
        in      al, dx
        dec     dx
        and     al, PIN_MISO
        neg     al
        rcl     ch, 1
        mov     al, bl
        out     dx, al
%endrep
        xor     ah, ah
%rep 8
        mov     al, bh
        out     dx, al
        inc     dx
        in      al, dx
        dec     dx
        and     al, PIN_MISO
        neg     al
        rcl     ah, 1
        mov     al, bl
        out     dx, al
%endrep
        mov     al, ch
        stosw
%endrep
        dec     bp
        jz      .sr512_done
        jmp     .sr512_quad
.sr512_done:
        pop     bp
        pop     dx
        pop     cx
        pop     bx
        ret

; sd_read_block: Read 1 sector at abs SD LBA DX:AX into ES:DI
sd_read_block:
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        cmp     byte [cs:sd_hc], 1
        je      .srb_addr
        mov     dh, dl
        mov     dl, ah
        mov     ah, al
        xor     al, al
        shl     ah, 1
        rcl     dx, 1
.srb_addr:
        mov     byte [cs:sd_cmd_pkt], 0x51
        mov     [cs:sd_cmd_pkt + 1], dh
        mov     [cs:sd_cmd_pkt + 2], dl
        mov     [cs:sd_cmd_pkt + 3], ah
        mov     [cs:sd_cmd_pkt + 4], al
        mov     byte [cs:sd_cmd_pkt + 5], 0x01
        call    sd_cs_low
        call    sd_send_cmd
        or      al, al
        jnz     .srb_fail
        mov     cx, 4096
.srb_tok:
        mov     al, 0xFF
        call    spi_xfer
        cmp     al, 0xFE
        je      .srb_got
        loop    .srb_tok
        jmp     short .srb_fail
.srb_got:
        mov     cx, 512
.srb_rb:
        mov     al, 0xFF
        call    spi_xfer
        stosb
        loop    .srb_rb
        mov     al, 0xFF
        call    spi_xfer
        mov     al, 0xFF
        call    spi_xfer
        call    sd_cs_high
        clc
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret
.srb_fail:
        call    sd_cs_high
        stc
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; sd_read_multi: Read CX sectors starting at abs SD LBA DX:AX into ES:DI
sd_read_multi:
        cmp     cx, 1
        jne     .srm_go
        jmp     sd_read_block
.srm_go:
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        push    es
        cmp     byte [cs:sd_hc], 1
        je      .srm_addr
        mov     dh, dl
        mov     dl, ah
        mov     ah, al
        xor     al, al
        shl     ah, 1
        rcl     dx, 1
.srm_addr:
        mov     byte [cs:sd_cmd_pkt], 0x52      ; CMD18
        mov     [cs:sd_cmd_pkt + 1], dh
        mov     [cs:sd_cmd_pkt + 2], dl
        mov     [cs:sd_cmd_pkt + 3], ah
        mov     [cs:sd_cmd_pkt + 4], al
        mov     byte [cs:sd_cmd_pkt + 5], 0x01
        call    sd_cs_low
        call    sd_send_cmd
        or      al, al
        jnz     .srm_fail
.srm_blk:
        push    cx
        mov     cx, 4096
.srm_tok:
        mov     al, 0xFF
        call    spi_xfer
        cmp     al, 0xFE
        je      .srm_got
        loop    .srm_tok
        pop     cx
        jmp     short .srm_stop_fail
.srm_got:
        call    spi_read_512
        mov     dx, [cs:lpt_data_port]
        mov     cx, 16
.srm_crc:
        mov     al, (PIN_PWR | PIN_MOSI | PIN_CLK)
        out     dx, al
        mov     al, (PIN_PWR | PIN_MOSI)
        out     dx, al
        loop    .srm_crc
        pop     cx
        or      di, di
        jnz     .srm_nw
        mov     bx, es
        add     bx, 0x1000
        mov     es, bx
.srm_nw:
        loop    .srm_blk

        call    .srm_cmd12
        call    sd_cs_high
        clc
        pop     es
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret
.srm_stop_fail:
        call    .srm_cmd12
.srm_fail:
        call    sd_cs_high
        stc
        pop     es
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret
.srm_cmd12:
        mov     byte [cs:sd_cmd_pkt], 0x4C      ; CMD12
        mov     word [cs:sd_cmd_pkt + 1], 0
        mov     word [cs:sd_cmd_pkt + 3], 0
        mov     byte [cs:sd_cmd_pkt + 5], 0x01
        call    sd_send_cmd
        mov     cx, 4096
.srm_busy:
        mov     al, 0xFF
        call    spi_xfer
        cmp     al, 0xFF
        je      .srm_12d
        loop    .srm_busy
.srm_12d:
        ret

; sd_write_block: Write 512 bytes from ES:DI to abs SD LBA DX:AX
sd_write_block:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        cmp     byte [cs:sd_hc], 1
        je      .swb_addr
        mov     dh, dl
        mov     dl, ah
        mov     ah, al
        xor     al, al
        shl     ah, 1
        rcl     dx, 1
.swb_addr:
        mov     byte [cs:sd_cmd_pkt], 0x58      ; CMD24
        mov     [cs:sd_cmd_pkt + 1], dh
        mov     [cs:sd_cmd_pkt + 2], dl
        mov     [cs:sd_cmd_pkt + 3], ah
        mov     [cs:sd_cmd_pkt + 4], al
        mov     byte [cs:sd_cmd_pkt + 5], 0x01
        call    sd_cs_low
        call    sd_send_cmd
        or      al, al
        jnz     .swb_fail
        mov     al, 0xFF
        call    spi_xfer
        mov     al, 0xFE
        call    spi_xfer
        mov     cx, 512
        mov     si, di
.swb_lp:
        mov     al, [es:si]
        inc     si
        call    spi_xfer
        loop    .swb_lp
        mov     al, 0xFF
        call    spi_xfer
        mov     al, 0xFF
        call    spi_xfer
        mov     al, 0xFF
        call    spi_xfer
        and     al, 0x1F
        cmp     al, 0x05
        jne     .swb_fail
        mov     cx, 8192
.swb_busy:
        mov     al, 0xFF
        call    spi_xfer
        cmp     al, 0xFF
        je      .swb_ok
        loop    .swb_busy
        jmp     short .swb_fail
.swb_ok:
        call    sd_cs_high
        clc
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret
.swb_fail:
        call    sd_cs_high
        stc
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; =============================================================================
; End of resident driver - everything below is discarded after CONFIG.SYS
; =============================================================================
init_end:

cmd_init:
        ; Detect LPT1 base from BDA 0000:0408
        push    es
        xor     ax, ax
        mov     es, ax
        mov     ax, [es:0x0408]
        or      ax, ax
        jz      .lpt_ok
        mov     [lpt_data_port], ax
        inc     ax
        mov     [lpt_stat_port], ax
.lpt_ok:
        pop     es

        call    sd_init
        jc      .init_fail

        ; Read LBA 0 into sec_buf
        push    cs
        pop     es
        mov     di, sec_buf
        xor     ax, ax
        xor     dx, dx
        call    sd_read_block
        jc      .init_fail

        ; Check if VBR directly or MBR with Partition 1
        cmp     byte [sec_buf], 0xEB
        je      .vbr_ok
        cmp     byte [sec_buf], 0xE9
        je      .vbr_ok

        mov     ax, [sec_buf + 0x1C6]
        mov     dx, [sec_buf + 0x1C8]
        mov     [part_lba_lo], ax
        mov     [part_lba_hi], dx
        mov     di, sec_buf
        call    sd_read_block
        jc      .init_fail

.vbr_ok:
        cmp     word [sec_buf + 510], 0xAA55
        jne     .init_fail
        cmp     word [sec_buf + 0x0B], 512
        jne     .init_fail

        ; Copy 25-byte BPB from VBR+0x0B -> bpb_data
        mov     si, sec_buf + 0x0B
        mov     di, bpb_data
        mov     cx, 25
        rep     movsb
        ; Clear hidden sectors in driver BPB (driver already adds part_lba)
        mov     word [bpb_hidd], 0
        mov     word [bpb_hidd + 2], 0

        mov     dx, msg_ok
        mov     ah, 0x09
        int     0x21

        les     bx, [rh_off]
        mov     byte [es:bx + 13], 1            ; 1 unit
        mov     word [es:bx + 14], init_end     ; Break offset
        mov     [es:bx + 16], cs                ; Break segment
        mov     word [es:bx + 18], bpb_ptr_tbl  ; BPB pointer table
        mov     [es:bx + 20], cs
        jmp     interrupt.ret_ok

.init_fail:
        mov     dx, msg_fail
        mov     ah, 0x09
        int     0x21

        les     bx, [rh_off]
        mov     byte [es:bx + 13], 0            ; 0 units
        mov     word [es:bx + 14], 0            ; Unload driver
        mov     [es:bx + 16], cs
        jmp     interrupt.ret_ok

sd_init:
        push    bx
        push    cx
        push    dx
        call    sd_cs_high
        mov     cx, 12
.clk80:
        mov     al, 0xFF
        call    spi_xfer
        loop    .clk80

        mov     byte [sd_cmd_pkt], 0x40         ; CMD0
        mov     word [sd_cmd_pkt + 1], 0
        mov     word [sd_cmd_pkt + 3], 0
        mov     byte [sd_cmd_pkt + 5], 0x95
        call    sd_cs_low
        call    sd_send_cmd
        call    sd_cs_high
        cmp     al, 0x01
        jne     .si_fail

        ; CMD8
        mov     byte [sd_cmd_pkt], 0x48
        mov     word [sd_cmd_pkt + 1], 0
        mov     byte [sd_cmd_pkt + 3], 0x01
        mov     byte [sd_cmd_pkt + 4], 0xAA
        mov     byte [sd_cmd_pkt + 5], 0x87
        call    sd_cs_low
        call    sd_send_cmd
        cmp     al, 0x01
        jne     .v1_init
        mov     cx, 4
.r7_lp:
        mov     al, 0xFF
        call    spi_xfer
        loop    .r7_lp
        call    sd_cs_high
        mov     byte [sd_v2], 1
        jmp     short .acmd41
.v1_init:
        call    sd_cs_high
        mov     byte [sd_v2], 0

.acmd41:
        mov     bx, 500
.ac_lp:
        mov     byte [sd_cmd_pkt], 0x77         ; CMD55
        mov     word [sd_cmd_pkt + 1], 0
        mov     word [sd_cmd_pkt + 3], 0
        mov     byte [sd_cmd_pkt + 5], 0x65
        call    sd_cs_low
        call    sd_send_cmd
        call    sd_cs_high

        mov     byte [sd_cmd_pkt], 0x69         ; ACMD41
        mov     byte [sd_cmd_pkt + 1], 0x00
        cmp     byte [sd_v2], 1
        jne     .no_hcs
        mov     byte [sd_cmd_pkt + 1], 0x40
.no_hcs:
        mov     byte [sd_cmd_pkt + 2], 0
        mov     word [sd_cmd_pkt + 3], 0
        mov     byte [sd_cmd_pkt + 5], 0x01
        call    sd_cs_low
        call    sd_send_cmd
        call    sd_cs_high
        or      al, al
        jz      .ac_ok
        dec     bx
        jnz     .ac_lp
        jmp     short .si_fail

.ac_ok:
        cmp     byte [sd_v2], 1
        jne     .chk_512
        mov     byte [sd_cmd_pkt], 0x7A         ; CMD58
        mov     word [sd_cmd_pkt + 1], 0
        mov     word [sd_cmd_pkt + 3], 0
        mov     byte [sd_cmd_pkt + 5], 0x01
        call    sd_cs_low
        call    sd_send_cmd
        or      al, al
        jnz     .ocr_d
        mov     al, 0xFF
        call    spi_xfer
        test    al, 0x40
        jz      .ocr_r
        mov     byte [sd_hc], 1
.ocr_r:
        mov     cx, 3
.ocr_lp:
        mov     al, 0xFF
        call    spi_xfer
        loop    .ocr_lp
.ocr_d:
        call    sd_cs_high

.chk_512:
        mov     byte [sd_cmd_pkt], 0x50         ; CMD16 (512 bytes)
        mov     word [sd_cmd_pkt + 1], 0
        mov     byte [sd_cmd_pkt + 3], 0x02
        mov     byte [sd_cmd_pkt + 4], 0x00
        mov     byte [sd_cmd_pkt + 5], 0x01
        call    sd_cs_low
        call    sd_send_cmd
        call    sd_cs_high
        clc
        pop     dx
        pop     cx
        pop     bx
        ret
.si_fail:
        stc
        pop     dx
        pop     cx
        pop     bx
        ret

msg_ok:         db 'SD.SYS: Fast SDPP LPT SD driver loaded.', 0x0D, 0x0A, '$'
msg_fail:       db 'SD.SYS: SD card init/mount failed.', 0x0D, 0x0A, '$'

sec_buf:        times 512 db 0
