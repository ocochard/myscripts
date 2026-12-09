/*
 * demo: freestanding FreeBSD/amd64 intro, no libc, no libdrm.
 *
 * Video: picks the first connected connector and its first (preferred)
 * mode, creates two 32 bpp dumb buffers, mmaps them and sets one on the
 * CRTC. Each frame is drawn into the hidden buffer, then shown with a
 * page flip that the kernel performs at the next vertical blank (vsync).
 *
 * Audio: a forked child process synthesizes a chiptune (square-wave
 * arpeggio and bass, sine kick drum) and streams it to OSS /dev/dsp.
 *
 * Timeline, in bars of music (1.875 s): plasma + bouncing orb (0-11),
 * a tunnel opening from the centre (12) then full screen (13-17),
 * rotozoomer (18-21), glenz vectors (22-25), voxel landscape (26-31),
 * 3D fleet (32-37), dot morph (38-43), fire (44-47), ending like an old
 * CRT switched off.
 * Two sine scrollers run on top: greetings first, then a text about the
 * effects.
 *
 * After DURATION_MS the parent kills the child, restores the previous
 * CRTC state and exits.
 *
 * Needs DRM master: run from a text console, not from inside X/Wayland
 * (switching away from the X VT releases master).
 *
 * Exit status: 0 on success, otherwise the number of the failing step
 * (see the `try`/`drm` call sites).
 */
#include <sys/syscall.h>
#include "drmdefs.h"

#define O_WRONLY	1
#define O_RDWR		2
#define O_CREAT		0x200
#define O_TRUNC		0x400
#define CLOCK_MONOTONIC	4
#define SIGKILL		9
#define BAR_MS		1875		/* one bar of music: 16 steps */
#define T_CUT		(12 * BAR_MS)	/* plasma => tunnel */
#define T_IRIS		BAR_MS		/* iris opening time */
#define T_ROTO		(18 * BAR_MS)	/* scene start times */
#define T_GLENZ		(22 * BAR_MS)
#define T_VOXEL		(26 * BAR_MS)
#define T_FLEET		(32 * BAR_MS)
#define T_DOTS		(38 * BAR_MS)
#define T_FIRE		(44 * BAR_MS)
#define DURATION_MS	(48 * BAR_MS)	/* 90 s */
#define T_OFF		(DURATION_MS - 1750)	/* CRT switch-off */
#define NDOTS		2048		/* dot morph points */
#define NSHIP		7		/* 3D fleet */
#define NSTAR		400
#define MAXNZ		512		/* voxel ray steps limit */
#define V_FOG		0xa08cbe	/* voxel fog and horizon colour */
#define V_SKY		0x141e5a	/* voxel sky colour, top */
#define MAXCONN		32
#define MAXMODES	256
#define MAXW		8192
#define MAXR		256		/* orb body radius limit, pixels */
#define ZMAX		(4 * MAXR + 4)	/* depth buffer side limit */
#define NHORN		48		/* spheres per horn */
#define NSPH		(1 + 2 * NHORN)	/* body + 2 horns */
#ifndef DUMP_N
#define DUMP_N		8		/* test build: frames to dump */
#endif
#ifndef DUMP_DT
#define DUMP_DT		117		/* test build: ms between frames */
#endif
#ifndef DUMP_T0
#define DUMP_T0		0		/* test build: time of the first one */
#endif
#ifndef DUMP_W
#define DUMP_W		1280		/* test build: frame size */
#endif
#ifndef DUMP_H
#define DUMP_H		720
#endif
#ifndef DUMP_FILE
#define DUMP_FILE	"demo-frames.raw"	/* test build: output */
#endif

/* From <sys/soundcard.h> (not assembler-safe, so values are copied). */
#define SNDCTL_DSP_SPEED	0xc0045002
#define SNDCTL_DSP_SETFMT	0xc0045005
#define SNDCTL_DSP_CHANNELS	0xc0045006
#define AFMT_S16_LE		0x10

/* Music: 48 kHz mono, one step = a 16th note at 128 BPM = 5625 samples. */
#define RATE		48000
#define STEP_LEN	5625
#define NSTEPS		(DURATION_MS * (RATE / 1000) / STEP_LEN)
#define KICK_INC	16106127	/* 180 Hz, see `chords` */
#define KICK_MIN	4921317		/* 55 Hz: where the kick pitch stops */
#define KICK_AMP	(368 << 16)	/* kick start amplitude, 16.16 fixed point */
#define HAT_LEN		1500		/* hi-hat length in samples (31 ms) */
#define M_KICK		1		/* song[]: instruments of a bar */
#define M_BASS		2
#define M_HAT		4		/* hat on the off-beat */
#define M_HAT16		8		/* hat on every 16th */
#define M_LEAD		16
#define M_CHB		32		/* second chord sequence */
#define MFADE_STEP	(46 * 16)	/* music fade-out: the last 2 bars */
#define MFADE_DEC	((1 << 30) / (2 * 16 * STEP_LEN))	/* per sample */

/* Issue the syscall prepared in rax/args; on error exit with status k. */
.macro try k
	syscall
	movl	$\k, step(%rip)		/* mov leaves the carry flag intact */
	jc	fail
.endm

/* Clamp register r to 0 .. lim. */
.macro clampi r, lim
	test	\r, \r
	jns	8f
	xor	\r, \r
8:	cmp	\lim, \r
	jle	9f
	mov	\lim, \r
9:
.endm

/* rdi = address of framebuffer row r. */
.macro rowptr r
	mov	\r, %eax
	imul	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	mov	dst(%rip), %rdi
	add	%rax, %rdi
.endm

/* ioctl(fd, req, &arg) with error step k. */
.macro drm req, arg, k
	mov	fd(%rip), %edi
	mov	$\req, %esi
	lea	\arg(%rip), %rdx
	mov	$SYS_ioctl, %eax
	try	\k
.endm

	.text
	.globl	_start
_start:
	/* sintab[i] = 128 + 127 * sin(2*pi*i/256), via x87. */
	fldpi
	fidivl	c128(%rip)			/* st0 = pi/128 */
	lea	sintab(%rip), %rsi
	xor	%ebx, %ebx
sinloop:
	mov	%ebx, tmp(%rip)
	fildl	tmp(%rip)
	fmul	%st(1), %st
	fsin
	fimull	c127(%rip)
	fistpl	tmp(%rip)
	mov	tmp(%rip), %eax
	add	$128, %eax
	mov	%al, (%rsi,%rbx)
	inc	%ebx
	cmp	$256, %ebx
	jne	sinloop
	fstp	%st(0)
	call	mkorb				/* 3D model of the FreeBSD orb */
#ifdef DUMP_FRAMES
	/*
	 * Test build: render DUMP_N frames of DUMP_W x DUMP_H into memory,
	 * every DUMP_DT ms (or at DUMP_FPS frames per second when defined),
	 * and write them as raw BGRX pixels to DUMP_FILE, a file or a pipe.
	 */
	movl	$DUMP_W, width(%rip)
	movl	$DUMP_H, height(%rip)
	movl	$(DUMP_W * 4), dumb+drm_mode_create_dumb_pitch(%rip)
	lea	fbuf(%rip), %rax
	mov	%rax, dst(%rip)
	lea	framefile(%rip), %rdi
	mov	$(O_WRONLY | O_CREAT | O_TRUNC), %esi
	mov	$0644, %edx
	mov	$SYS_open, %eax
	try	1
	mov	%eax, fd(%rip)
	call	mktunnel
	call	mkscenes
	xor	%r14d, %r14d
dumploop:
#ifdef DUMP_FPS
	imul	$1000, %r14d, %eax		/* frame i at i * 1000 / fps ms */
	xor	%edx, %edx
	mov	$DUMP_FPS, %ecx
	div	%ecx
#else
	imul	$DUMP_DT, %r14d, %eax
#endif
	add	$DUMP_T0, %eax
	mov	%eax, t(%rip)
	push	%r14
	call	scene
	pop	%r14
	lea	fbuf(%rip), %r12		/* write it all, short writes ok */
	mov	$(DUMP_W * DUMP_H * 4), %ebx
1:	mov	fd(%rip), %edi
	mov	%r12, %rsi
	mov	%rbx, %rdx
	mov	$SYS_write, %eax
	try	2
	add	%rax, %r12
	sub	%rax, %rbx
	jnz	1b
	inc	%r14d
	cmp	$DUMP_N, %r14d
	jne	dumploop
	xor	%edi, %edi
	jmp	quit
#endif
#ifdef DUMP_AUDIO
	jmp	music				/* test build: audio only */
#endif

	/* fd = open("/dev/dri/card0", O_RDWR) */
	lea	card(%rip), %rdi
	mov	$O_RDWR, %esi
	mov	$SYS_open, %eax
	try	1
	mov	%eax, fd(%rip)

	/*
	 * One GETRESOURCES call: with counts preset to the array sizes the
	 * kernel fills the arrays when they are large enough, and always
	 * writes back the real counts.
	 */
	lea	conn_ids(%rip), %rax
	mov	%rax, res+drm_mode_card_res_connector_id_ptr(%rip)
	lea	crtc_ids(%rip), %rax
	mov	%rax, res+drm_mode_card_res_crtc_id_ptr(%rip)
	movl	$MAXCONN, res+drm_mode_card_res_count_connectors(%rip)
	movl	$MAXCONN, res+drm_mode_card_res_count_crtcs(%rip)
	drm	DRM_IOCTL_MODE_GETRESOURCES, res, 2
	movl	$3, step(%rip)
	cmpl	$MAXCONN, res+drm_mode_card_res_count_connectors(%rip)
	ja	fail
	cmpl	$MAXCONN, res+drm_mode_card_res_count_crtcs(%rip)
	ja	fail

	/* First connected connector with at least one mode. */
	lea	conn(%rip), %rbx
	xor	%r13d, %r13d
connloop:
	movl	$4, step(%rip)
	cmp	res+drm_mode_card_res_count_connectors(%rip), %r13d
	jae	fail
	mov	%rbx, %rdi			/* the kernel writes back counts: */
	xor	%eax, %eax			/* start each query from zero */
	mov	$drm_mode_get_connector_sizeof, %ecx
	rep stosb
	lea	conn_ids(%rip), %rax
	mov	(%rax,%r13,4), %eax
	mov	%eax, drm_mode_get_connector_connector_id(%rbx)
	lea	modes(%rip), %rax
	mov	%rax, drm_mode_get_connector_modes_ptr(%rbx)
	movl	$MAXMODES, drm_mode_get_connector_count_modes(%rbx)
	drm	DRM_IOCTL_MODE_GETCONNECTOR, conn, 5
	inc	%r13d
	cmpl	$DRM_MODE_CONNECTED, drm_mode_get_connector_connection(%rbx)
	jne	connloop
	mov	drm_mode_get_connector_count_modes(%rbx), %eax
	test	%eax, %eax
	jz	connloop
	cmp	$MAXMODES, %eax
	ja	connloop

	mov	drm_mode_get_connector_connector_id(%rbx), %eax
	mov	%eax, connid(%rip)

	/* CRTC: the one the current encoder drives, else the first one. */
	mov	crtc_ids(%rip), %eax
	mov	%eax, crtcid(%rip)
	mov	drm_mode_get_connector_encoder_id(%rbx), %eax
	test	%eax, %eax
	jz	1f
	mov	%eax, enc+drm_mode_get_encoder_encoder_id(%rip)
	drm	DRM_IOCTL_MODE_GETENCODER, enc, 6
	mov	enc+drm_mode_get_encoder_crtc_id(%rip), %eax
	test	%eax, %eax
	jz	1f
	mov	%eax, crtcid(%rip)
1:
	/* Save the current CRTC state to restore it on exit. */
	mov	crtcid(%rip), %eax
	mov	%eax, saved+drm_mode_crtc_crtc_id(%rip)
	drm	DRM_IOCTL_MODE_GETCRTC, saved, 7

	movzwl	modes+drm_mode_modeinfo_hdisplay(%rip), %eax
	mov	%eax, width(%rip)
	movzwl	modes+drm_mode_modeinfo_vdisplay(%rip), %ecx
	mov	%ecx, height(%rip)
	movl	$8, step(%rip)
	cmp	$MAXW, %eax
	ja	fail

	/* Two buffers (front/back): dumb buffer, framebuffer, CPU mapping. */
	mov	%eax, dumb+drm_mode_create_dumb_width(%rip)
	mov	%ecx, dumb+drm_mode_create_dumb_height(%rip)
	movl	$32, dumb+drm_mode_create_dumb_bpp(%rip)
	mov	%eax, fbcmd+drm_mode_fb_cmd_width(%rip)
	mov	%ecx, fbcmd+drm_mode_fb_cmd_height(%rip)
	movl	$32, fbcmd+drm_mode_fb_cmd_bpp(%rip)
	movl	$24, fbcmd+drm_mode_fb_cmd_depth(%rip)
	xor	%r14d, %r14d			/* buffer index, kept by syscalls */
bufloop:
	drm	DRM_IOCTL_MODE_CREATE_DUMB, dumb, 9

	mov	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	mov	%eax, fbcmd+drm_mode_fb_cmd_pitch(%rip)
	mov	dumb+drm_mode_create_dumb_handle(%rip), %eax
	mov	%eax, fbcmd+drm_mode_fb_cmd_handle(%rip)
	drm	DRM_IOCTL_MODE_ADDFB, fbcmd, 10
	lea	fbid(%rip), %rax
	mov	fbcmd+drm_mode_fb_cmd_fb_id(%rip), %edx
	mov	%edx, (%rax,%r14,4)

	mov	dumb+drm_mode_create_dumb_handle(%rip), %eax
	mov	%eax, mapd+drm_mode_map_dumb_handle(%rip)
	drm	DRM_IOCTL_MODE_MAP_DUMB, mapd, 11

	xor	%edi, %edi
	mov	dumb+drm_mode_create_dumb_size(%rip), %rsi
	mov	$PROT_RW, %edx
	mov	$MAP_SHARED, %r10d
	mov	fd(%rip), %r8d
	mov	mapd+drm_mode_map_dumb_offset(%rip), %r9
	mov	$SYS_mmap, %eax
	try	12
	lea	fbmem(%rip), %rdx
	mov	%rax, (%rdx,%r14,8)

	inc	%r14d
	cmp	$2, %r14d
	jne	bufloop

	call	mktunnel
	call	mkscenes

	/* Draw frame 0 into buffer 0 so the first thing shown is a plasma. */
	movl	$0, t(%rip)
	mov	fbmem(%rip), %rax
	mov	%rax, dst(%rip)
	call	scene

	/* Modeset: buffer 0 on the chosen CRTC/connector/mode. */
	lea	connid(%rip), %rax
	mov	%rax, crtc+drm_mode_crtc_set_connectors_ptr(%rip)
	movl	$1, crtc+drm_mode_crtc_count_connectors(%rip)
	mov	crtcid(%rip), %eax
	mov	%eax, crtc+drm_mode_crtc_crtc_id(%rip)
	mov	fbid(%rip), %eax
	mov	%eax, crtc+drm_mode_crtc_fb_id(%rip)
	movl	$1, crtc+drm_mode_crtc_mode_valid(%rip)
	lea	modes(%rip), %rsi
	lea	crtc+drm_mode_crtc_mode(%rip), %rdi
	mov	$drm_mode_modeinfo_sizeof, %ecx
	rep movsb
	drm	DRM_IOCTL_MODE_SETCRTC, crtc, 13

	/* Music in a child process: fork returns 0 in the child. */
	mov	$SYS_fork, %eax
	try	14
	test	%eax, %eax
	jz	music
	mov	%eax, child(%rip)

	/* Page flips always ask for a completion event. */
	mov	crtcid(%rip), %eax
	mov	%eax, flip+drm_mode_crtc_page_flip_crtc_id(%rip)
	movl	$DRM_MODE_PAGE_FLIP_EVENT, flip+drm_mode_crtc_page_flip_flags(%rip)

	call	now
	mov	%rax, t0(%rip)
	movl	$1, back(%rip)			/* buffer 0 is on screen */
frame:
	call	now
	sub	t0(%rip), %rax
	cmp	$DURATION_MS, %rax
	jae	done
	mov	%eax, t(%rip)

	mov	back(%rip), %eax		/* draw the hidden buffer */
	lea	fbmem(%rip), %rdx
	mov	(%rdx,%rax,8), %rdx
	mov	%rdx, dst(%rip)
	call	scene

	mov	back(%rip), %eax		/* show it at the next vblank */
	lea	fbid(%rip), %rdx
	mov	(%rdx,%rax,4), %eax
	mov	%eax, flip+drm_mode_crtc_page_flip_fb_id(%rip)
	drm	DRM_IOCTL_MODE_PAGE_FLIP, flip, 15

	/* Block until the flip-complete event: the old front is now free. */
	mov	fd(%rip), %edi
	lea	event(%rip), %rsi
	mov	$64, %edx
	mov	$SYS_read, %eax
	try	16

	xorl	$1, back(%rip)
	jmp	frame

done:
	lea	connid(%rip), %rax
	mov	%rax, saved+drm_mode_crtc_set_connectors_ptr(%rip)
	movl	$1, saved+drm_mode_crtc_count_connectors(%rip)
	drm	DRM_IOCTL_MODE_SETCRTC, saved, 17
	movl	$0, step(%rip)
fail:
	mov	child(%rip), %edi		/* stop the music, if started */
	test	%edi, %edi
	jz	1f
	mov	$SIGKILL, %esi
	mov	$SYS_kill, %eax
	syscall
1:
	mov	step(%rip), %edi
quit:
	mov	$SYS_exit, %eax			/* exit closes fd, frees the FBs */
	syscall

/* rax = CLOCK_MONOTONIC in milliseconds. */
now:
	mov	$CLOCK_MONOTONIC, %edi
	lea	ts(%rip), %rsi
	mov	$SYS_clock_gettime, %eax
	syscall
	imul	$1000, ts(%rip), %rcx
	mov	ts+8(%rip), %rax
	xor	%edx, %edx
	mov	$1000000, %r8d
	div	%r8
	add	%rcx, %rax
	ret

/*
 * One frame of the demo at time t (ms) into the buffer at dst: the scene
 * for that time (plasma and orb, plus the opening tunnel during the iris,
 * then the tunnel alone, and so on), then the scroller on top.
 */
scene:
	movl	$0, mtype(%rip)			/* no transition by default */
	movl	$0, mskip(%rip)
	movl	$63, xlvl(%rip)
	mov	t(%rip), %eax
	cmp	$T_ROTO, %eax
	jae	sc_roto
	cmp	$(T_CUT + T_IRIS), %eax
	jae	2f
	call	render
	call	orb
	cmpl	$T_CUT, t(%rip)
	jb	9f
2:	call	tunnel
	jmp	9f

sc_roto:
	cmpl	$(T_ROTO + BAR_MS), t(%rip)
	jae	sc_glenz
	/*
	 * Tunnel => rotozoomer: the new scene appears at the far end of the
	 * tunnel, a circle around its centre with radius (w + h) 5/8 p^2
	 * (slow first, as if flying toward it).
	 */
	call	tunnel
	mov	$T_ROTO, %eax
	call	xprog
	imul	%r12d, %r12d			/* p^2, 0 .. 65025 */
	mov	width(%rip), %eax
	add	height(%rip), %eax
	imul	$5, %eax
	shr	$3, %eax
	imul	%r12d, %eax
	shr	$16, %eax			/* radius */
	imul	%eax, %eax
	mov	%eax, mr2(%rip)
	mov	tcx(%rip), %eax
	mov	%eax, mcx(%rip)
	mov	tcy(%rip), %eax
	mov	%eax, mcy(%rip)
	movl	$1, mtype(%rip)
	call	roto
	jmp	9f

sc_glenz:
	cmpl	$T_GLENZ, t(%rip)
	jae	1f
	call	roto
	jmp	9f
1:	cmpl	$(T_GLENZ + BAR_MS), t(%rip)
	jae	2f
	/* Rotozoomer => glenz: venetian blinds, 12 bands, opening. */
	call	roto
	mov	$T_GLENZ, %eax
	call	xprog
	mov	height(%rip), %eax
	xor	%edx, %edx
	mov	$12, %ecx
	div	%ecx
	inc	%eax
	mov	%eax, mband(%rip)
	imul	%r12d, %eax
	shr	$8, %eax
	mov	%eax, mlim(%rip)
	movl	$2, mtype(%rip)
2:	cmpl	$T_VOXEL, t(%rip)
	jae	sc_voxel
	call	glenz
	jmp	9f

sc_voxel:
	cmpl	$(T_VOXEL + BAR_MS), t(%rip)
	jae	1f
	/* Glenz => voxel: the landscape wipes up from the bottom, easing
	 * out: the wipe line is at h (1 - p)^2. */
	call	glenz
	mov	$T_VOXEL, %eax
	call	xprog
	mov	$256, %eax
	sub	%r12d, %eax
	imul	%eax, %eax
	imul	height(%rip), %eax
	shr	$16, %eax
	mov	%eax, mlim(%rip)
	movl	$3, mtype(%rip)
1:	cmpl	$T_FLEET, t(%rip)
	jae	sc_fleet
	call	voxel
	jmp	9f

sc_fleet:
	cmpl	$(T_FLEET + BAR_MS), t(%rip)
	jae	1f
	/* Voxel => fleet: the landscape fades to black (level 32 => 0), the
	 * ships and stars appear over it, as if taking off into space. */
	mov	$T_FLEET, %eax
	call	xprog
	shr	$3, %r12d
	mov	$32, %eax
	sub	%r12d, %eax
	mov	%eax, xlvl(%rip)
	call	voxel
	movl	$63, xlvl(%rip)
	movl	$1, mskip(%rip)
1:	cmpl	$T_DOTS, t(%rip)
	jae	sc_dots
	call	fleet
	jmp	9f

sc_dots:
	cmpl	$(T_DOTS + BAR_MS), t(%rip)
	jae	1f
	/* Fleet => dots: a circle opening from the centre of the screen,
	 * radius (w + h) 5/8 p. */
	call	fleet
	mov	$T_DOTS, %eax
	call	xprog
	mov	width(%rip), %eax
	add	height(%rip), %eax
	imul	$5, %eax
	shr	$3, %eax
	imul	%r12d, %eax
	shr	$8, %eax
	imul	%eax, %eax
	mov	%eax, mr2(%rip)
	mov	width(%rip), %eax
	shr	$1, %eax
	mov	%eax, mcx(%rip)
	mov	height(%rip), %eax
	shr	$1, %eax
	mov	%eax, mcy(%rip)
	movl	$1, mtype(%rip)
1:	cmpl	$T_FIRE, t(%rip)
	jae	sc_fire
	call	dots
	jmp	9f

sc_fire:
	cmpl	$(T_FIRE + BAR_MS), t(%rip)
	jae	1f
	/* Dots => fire: the dots fade out, the flames rise over them. */
	mov	$T_FIRE, %eax
	call	xprog
	shr	$3, %r12d
	mov	$32, %eax
	sub	%r12d, %eax
	mov	%eax, xlvl(%rip)
	call	dots
	movl	$63, xlvl(%rip)
	movl	$1, mskip(%rip)
1:	call	fire
9:	jmp	scroll				/* tail call: scroll returns */

/*
 * One frame at time t (ms) into the buffer at dst. Four sine terms summed
 * into 0..1020, then >> 2 indexes a 256-entry palette that itself cycles
 * with t:
 *   v = S[x/4 + t/16] + S[y/4 + t/32] + S[(x+y)/8 - t/16]
 *     + S[S[x/8 - t/32] + S[y/8 + t/64]]
 */
render:
	lea	sintab(%rip), %rsi

	/* Palette: R, G, B sines at different phases and speeds. */
	lea	pal(%rip), %rdi
	xor	%ecx, %ecx
palloop:
	mov	t(%rip), %eax
	shr	$3, %eax
	add	%ecx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %edx
	shl	$16, %edx
	mov	t(%rip), %eax
	shr	$4, %eax
	lea	85(%rax,%rcx), %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	shl	$8, %eax
	or	%eax, %edx
	mov	t(%rip), %eax
	shr	$5, %eax
	neg	%eax
	lea	170(%rax,%rcx,2), %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	or	%eax, %edx
	mov	%edx, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$256, %ecx
	jne	palloop

	/* Column terms, computed once per frame. */
	lea	xa(%rip), %r8
	lea	xb(%rip), %r9
	mov	width(%rip), %ebx
	xor	%ecx, %ecx
colloop:
	mov	%ecx, %eax
	shr	$2, %eax
	mov	t(%rip), %edx
	shr	$4, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	mov	%al, (%r8,%rcx)
	mov	%ecx, %eax
	shr	$3, %eax
	mov	t(%rip), %edx
	shr	$5, %edx
	sub	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	mov	%al, (%r9,%rcx)
	inc	%ecx
	cmp	%ebx, %ecx
	jb	colloop

	/* Rows. */
	lea	pal(%rip), %r10
	mov	t(%rip), %r11d
	shr	$4, %r11d
	neg	%r11d				/* diagonal phase */
	mov	dst(%rip), %rdi
	xor	%r13d, %r13d			/* y */
rowloop:
	mov	%r13d, %eax			/* ebp = S[y/4 + t/32] */
	shr	$2, %eax
	mov	t(%rip), %edx
	shr	$5, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %ebp
	mov	%r13d, %eax			/* r15 = S[y/8 + t/64] */
	shr	$3, %eax
	mov	t(%rip), %edx
	shr	$6, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %r15d
	xor	%ecx, %ecx			/* x */
pixloop:
	movzbl	(%r8,%rcx), %eax
	add	%ebp, %eax
	lea	(%rcx,%r13), %edx
	shr	$3, %edx
	add	%r11d, %edx
	movzbl	%dl, %edx
	movzbl	(%rsi,%rdx), %edx
	add	%edx, %eax
	movzbl	(%r9,%rcx), %edx
	add	%r15d, %edx
	movzbl	%dl, %edx
	movzbl	(%rsi,%rdx), %edx
	add	%edx, %eax
	shr	$2, %eax
	mov	(%r10,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	%ebx, %ecx
	jb	pixloop
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	add	%rax, %rdi
	inc	%r13d
	cmp	height(%rip), %r13d
	jb	rowloop
	ret

/*
 * The FreeBSD orb, drawn over the plasma at time t into dst.
 *
 * 3D model, in "orb units" (body radius 1, x right, y up, z toward the
 * viewer): the body is one sphere, each horn a chain of NHORN spheres of
 * decreasing radius along a curve (built once by mkorb). Each frame:
 *   - the model is rotated around the vertical axis (it rocks left/right),
 *   - each sphere is projected to the screen (orthographic: x, y scaled
 *     by the radius in pixels) and drawn as an "impostor": for every pixel
 *     of its square, the sphere surface depth and normal are computed
 *     directly from the distance to the centre,
 *   - a depth buffer (zbuf) keeps, per pixel, the nearest surface so far,
 *     so spheres hide each other correctly where horns meet the body,
 *   - the orb bounces with a parabola, landing every 2 beats of the music,
 *     above a dithered shadow on an invisible floor.
 */
orb:
	/* Body radius in pixels: Rpx = min(height / 6, MAXR). */
	mov	height(%rip), %eax
	xor	%edx, %edx
	mov	$6, %ecx
	div	%ecx
	cmp	$MAXR, %eax
	jbe	1f
	mov	$MAXR, %eax
1:	mov	%eax, rpx_i(%rip)
	cvtsi2ss %eax, %xmm0
	movss	%xmm0, rpx(%rip)
	lea	4(,%rax,4), %ecx		/* depth buffer side: 4 Rpx + 4 */
	mov	%ecx, zw(%rip)

	/* Floor at 15/16 of the screen height. */
	mov	height(%rip), %eax
	mov	%eax, %edx
	shr	$4, %edx
	sub	%edx, %eax
	cvtsi2ss %eax, %xmm0
	movss	%xmm0, floory(%rip)

	/*
	 * Bounce: p = phase in the bounce period (0..1), h = 4p(1-p) is a
	 * parabola, 0 on the floor and 1 at the top. The period is 2 beats
	 * = 937.5 ms, so in half-milliseconds: p = (2t mod 1875) / 1875.
	 */
	mov	t(%rip), %eax
	add	%eax, %eax
	xor	%edx, %edx
	mov	$1875, %ecx
	div	%ecx
	cvtsi2ss %edx, %xmm0
	mulss	f_inv1875(%rip), %xmm0		/* p */
	movss	f_one(%rip), %xmm1
	subss	%xmm0, %xmm1
	mulss	%xmm0, %xmm1
	mulss	f_four(%rip), %xmm1		/* h */

	/*
	 * Rubber ball: while h < SQ (around each landing) the orb touches
	 * the floor and is squashed, by s = (SQ - h) / SQ, 1 at the impact.
	 * It gets 30% shorter and 15% wider at most. The flight height uses
	 * hn = (h - SQ) / (1 - SQ), so it reaches the floor when s starts.
	 */
	movss	f_sq(%rip), %xmm4
	subss	%xmm1, %xmm4
	mulss	f_invsq(%rip), %xmm4
	maxss	f_zero(%rip), %xmm4		/* s */
	movss	f_one(%rip), %xmm5
	movss	%xmm4, %xmm6
	mulss	f_0_3(%rip), %xmm6
	subss	%xmm6, %xmm5			/* sy = 1 - 0.3 s */
	mulss	rpx(%rip), %xmm5
	movss	%xmm5, rpxy(%rip)		/* vertical radius scale */
	mulss	f_0_15(%rip), %xmm4
	addss	f_one(%rip), %xmm4		/* sx = 1 + 0.15 s */
	mulss	rpx(%rip), %xmm4
	movss	%xmm4, rpxx(%rip)		/* horizontal radius scale */
	subss	f_sq(%rip), %xmm1
	mulss	f_invsq1(%rip), %xmm1
	maxss	f_zero(%rip), %xmm1		/* hn */
	movss	%xmm1, hb(%rip)

	movss	floory(%rip), %xmm2		/* jump height: floor - 3.2 Rpx */
	movss	rpx(%rip), %xmm3
	mulss	f_3_2(%rip), %xmm3
	subss	%xmm3, %xmm2
	maxss	f_zero(%rip), %xmm2
	mulss	%xmm1, %xmm2
	movss	floory(%rip), %xmm0		/* cy = floor - Rpx sy - hn jump */
	subss	rpxy(%rip), %xmm0
	subss	%xmm2, %xmm0
	movss	%xmm0, cyf(%rip)

	/* cx swings across the screen: w/2 + (w/2 - 2 Rpx) sin(2 pi t / 7 s) */
	fildl	t(%rip)
	fmuls	f_w7000(%rip)
	fsin
	fstps	tmpf(%rip)
	mov	width(%rip), %eax
	shr	$1, %eax
	mov	rpx_i(%rip), %ecx
	add	%ecx, %ecx
	mov	%eax, %edx
	sub	%ecx, %edx
	cvtsi2ss %edx, %xmm0
	mulss	tmpf(%rip), %xmm0
	cvtsi2ss %eax, %xmm1
	addss	%xmm1, %xmm0
	movss	%xmm0, cxf(%rip)

	/* Rotation angle a = -0.35 + 0.6 sin(2 pi t / 4 s), then cos, sin. */
	fildl	t(%rip)
	fmuls	f_w4000(%rip)
	fsin
	fmuls	f_0_6(%rip)
	fadds	f_m0_35(%rip)
	fsincos					/* st0 = cos a, st1 = sin a */
	fstps	caf(%rip)
	fstps	saf(%rip)

	/* Depth buffer: a zw x zw square centred on the orb, cleared to -inf. */
	mov	zw(%rip), %ecx
	shr	$1, %ecx
	cvttss2si cxf(%rip), %eax
	sub	%ecx, %eax
	mov	%eax, zbx0(%rip)
	cvttss2si cyf(%rip), %eax
	sub	%ecx, %eax
	mov	%eax, zby0(%rip)
	lea	zbuf(%rip), %rdi
	mov	zw(%rip), %ecx
	imul	%ecx, %ecx
	mov	$0xff800000, %eax		/* -infinity as a float */
	rep stosl

	/*
	 * Shadow: an ellipse on the floor, smaller when the orb is high.
	 * Drawn by blacking out every other pixel (checkerboard dithering):
	 * it looks 50% darker without reading the framebuffer back, which is
	 * slow because it lives in write-combined graphics memory.
	 */
	movss	hb(%rip), %xmm1
	mulss	f_half(%rip), %xmm1
	movss	f_1_1(%rip), %xmm0
	subss	%xmm1, %xmm0
	mulss	rpxx(%rip), %xmm0		/* half width w */
	movss	%xmm0, %xmm1
	mulss	f_0_2(%rip), %xmm1		/* half height */
	movss	f_one(%rip), %xmm14
	divss	%xmm0, %xmm14
	movss	f_one(%rip), %xmm15
	divss	%xmm1, %xmm15
	movss	cxf(%rip), %xmm2
	subss	%xmm0, %xmm2
	cvttss2si %xmm2, %r11d
	clampi	%r11d, width(%rip)
	movss	cxf(%rip), %xmm2
	addss	%xmm0, %xmm2
	cvttss2si %xmm2, %r8d
	inc	%r8d
	clampi	%r8d, width(%rip)
	movss	floory(%rip), %xmm2
	subss	%xmm1, %xmm2
	cvttss2si %xmm2, %r9d
	clampi	%r9d, height(%rip)
	movss	floory(%rip), %xmm2
	addss	%xmm1, %xmm2
	cvttss2si %xmm2, %r10d
	inc	%r10d
	clampi	%r10d, height(%rip)
	cmp	%r8d, %r11d
	jge	shdone
	cmp	%r10d, %r9d
	jge	shdone
shrow:
	cvtsi2ss %r9d, %xmm2
	subss	floory(%rip), %xmm2
	mulss	%xmm15, %xmm2
	mulss	%xmm2, %xmm2			/* (dy / half height)^2 */
	rowptr	%r9d
	mov	%r11d, %ecx
shpix:
	mov	%ecx, %eax			/* checkerboard: skip odd x + y */
	xor	%r9d, %eax
	test	$1, %eax
	jnz	shnext
	cvtsi2ss %ecx, %xmm3
	subss	cxf(%rip), %xmm3
	mulss	%xmm14, %xmm3
	mulss	%xmm3, %xmm3
	addss	%xmm2, %xmm3
	comiss	f_one(%rip), %xmm3		/* inside the ellipse? */
	jae	shnext
	movl	$0, (%rdi,%rcx,4)
shnext:
	inc	%ecx
	cmp	%r8d, %ecx
	jl	shpix
	inc	%r9d
	cmp	%r10d, %r9d
	jl	shrow
shdone:

	/*
	 * Spheres. Registers while drawing one sphere:
	 *   xmm8 = 1 / y radius in pixels (differs from x when squashed),
	 *   xmm9 = centre y (screen), xmm10 = ny, xmm11 = ny^2,
	 *   xmm12 = radius (orb units), xmm13 = centre depth z,
	 *   xmm14 = centre x (screen), xmm15 = 1 / x radius in pixels,
	 *   r11d..r8d = x range, r9d..r10d = y range, rdi = framebuffer row,
	 *   rbx = depth buffer row (indexed by screen x).
	 */
	lea	sph(%rip), %r12
	mov	$NSPH, %r13d
sphloop:
	movss	(%r12), %xmm0			/* rotate around y: */
	movss	8(%r12), %xmm1
	movss	%xmm0, %xmm2			/* xr = x cos a + z sin a */
	mulss	caf(%rip), %xmm2
	movss	%xmm1, %xmm3
	mulss	saf(%rip), %xmm3
	addss	%xmm3, %xmm2
	mulss	caf(%rip), %xmm1		/* zr = z cos a - x sin a */
	mulss	saf(%rip), %xmm0
	subss	%xmm0, %xmm1
	movss	%xmm1, %xmm13
	movss	12(%r12), %xmm12

	mulss	rpxx(%rip), %xmm2		/* project to the screen */
	addss	cxf(%rip), %xmm2
	movss	%xmm2, %xmm14			/* centre x */
	movss	4(%r12), %xmm3
	mulss	rpxy(%rip), %xmm3
	movss	cyf(%rip), %xmm9
	subss	%xmm3, %xmm9			/* centre y (screen y goes down) */
	movss	%xmm12, %xmm5
	mulss	rpxx(%rip), %xmm5		/* x radius in pixels */
	movss	f_one(%rip), %xmm15
	divss	%xmm5, %xmm15
	movss	%xmm12, %xmm7
	mulss	rpxy(%rip), %xmm7		/* y radius in pixels */
	movss	f_one(%rip), %xmm8
	divss	%xmm7, %xmm8

	movss	%xmm14, %xmm6			/* bounding square, clipped */
	subss	%xmm5, %xmm6
	cvttss2si %xmm6, %r11d
	clampi	%r11d, width(%rip)
	movss	%xmm14, %xmm6
	addss	%xmm5, %xmm6
	cvttss2si %xmm6, %r8d
	inc	%r8d
	clampi	%r8d, width(%rip)
	movss	%xmm9, %xmm6
	subss	%xmm7, %xmm6
	cvttss2si %xmm6, %r9d
	clampi	%r9d, height(%rip)
	movss	%xmm9, %xmm6
	addss	%xmm7, %xmm6
	cvttss2si %xmm6, %r10d
	inc	%r10d
	clampi	%r10d, height(%rip)
	cmp	%r8d, %r11d
	jge	sphnext
	cmp	%r10d, %r9d
	jge	sphnext
	subss	f_half(%rip), %xmm14		/* sample at pixel centres */
	subss	f_half(%rip), %xmm9

sphrow:
	cvtsi2ss %r9d, %xmm0			/* ny = (centre y - y) / ry */
	movss	%xmm9, %xmm10
	subss	%xmm0, %xmm10
	mulss	%xmm8, %xmm10
	movss	%xmm10, %xmm11
	mulss	%xmm11, %xmm11
	comiss	f_one(%rip), %xmm11		/* row misses the circle */
	jae	sphrownext
	rowptr	%r9d
	mov	%r9d, %eax			/* rbx = &zbuf[row][-zbx0] */
	sub	zby0(%rip), %eax
	imul	zw(%rip), %eax
	sub	zbx0(%rip), %eax
	cltq
	lea	zbuf(%rip), %rbx
	lea	(%rbx,%rax,4), %rbx
	mov	%r11d, %ecx
sphpix:
	cvtsi2ss %ecx, %xmm0			/* nx = (x - centre x) / rx */
	subss	%xmm14, %xmm0
	mulss	%xmm15, %xmm0
	movss	%xmm0, %xmm1
	mulss	%xmm1, %xmm1
	addss	%xmm11, %xmm1			/* nx^2 + ny^2 */
	comiss	f_one(%rip), %xmm1		/* outside the circle */
	jae	sphpixnext
	movss	f_one(%rip), %xmm2		/* nz = sqrt(1 - nx^2 - ny^2) */
	subss	%xmm1, %xmm2
	sqrtss	%xmm2, %xmm2
	movss	%xmm2, %xmm3			/* surface depth = z + r nz */
	mulss	%xmm12, %xmm3
	addss	%xmm13, %xmm3
	comiss	(%rbx,%rcx,4), %xmm3		/* behind what is there? */
	jbe	sphpixnext
	movss	%xmm3, (%rbx,%rcx,4)
	call	shade
	mov	%eax, (%rdi,%rcx,4)
sphpixnext:
	inc	%ecx
	cmp	%r8d, %ecx
	jl	sphpix
sphrownext:
	inc	%r9d
	cmp	%r10d, %r9d
	jl	sphrow
sphnext:
	add	$16, %r12
	dec	%r13d
	jnz	sphloop
	ret

/*
 * Colour of a surface point with normal (nx, ny, nz) = (xmm0, xmm10,
 * xmm2), returned as 0x00RRGGBB in eax. Glossy red:
 *   diffuse  = max(0, n . L), L = light from the upper left
 *   specular = max(0, n . H)^32, H = half-way between L and the viewer
 *   rim      = (1 - nz)^2 on the left side: the white glassy edge
 * B, G, R are computed together in one SSE register (4 floats), then
 * converted and packed to bytes with saturation (values > 255 => 255).
 */
shade:
	movss	%xmm0, %xmm3			/* diffuse */
	mulss	f_lx(%rip), %xmm3
	movss	%xmm10, %xmm4
	mulss	f_ly(%rip), %xmm4
	addss	%xmm4, %xmm3
	movss	%xmm2, %xmm4
	mulss	f_lz(%rip), %xmm4
	addss	%xmm4, %xmm3
	maxss	f_zero(%rip), %xmm3

	movss	%xmm0, %xmm4			/* specular */
	mulss	f_hx(%rip), %xmm4
	movss	%xmm10, %xmm5
	mulss	f_hy(%rip), %xmm5
	addss	%xmm5, %xmm4
	movss	%xmm2, %xmm5
	mulss	f_hz(%rip), %xmm5
	addss	%xmm5, %xmm4
	maxss	f_zero(%rip), %xmm4
	mulss	%xmm4, %xmm4			/* ^2 */
	mulss	%xmm4, %xmm4			/* ^4 */
	mulss	%xmm4, %xmm4			/* ^8 */
	mulss	%xmm4, %xmm4			/* ^16 */
	mulss	%xmm4, %xmm4			/* ^32 */
	mulss	f_255(%rip), %xmm4

	movss	f_one(%rip), %xmm5		/* rim */
	subss	%xmm2, %xmm5
	movss	%xmm5, %xmm6
	mulss	%xmm6, %xmm6			/* (1 - nz)^2 */
	movss	%xmm0, %xmm5
	mulss	f_half(%rip), %xmm5
	movss	f_half(%rip), %xmm7
	subss	%xmm5, %xmm7			/* 0.5 - 0.5 nx: 1 left, 0 right */
	mulss	%xmm7, %xmm6
	mulss	f_rim(%rip), %xmm6
	addss	%xmm6, %xmm4			/* white = specular + rim */

	shufps	$0, %xmm4, %xmm4		/* broadcast to B, G, R, X */
	shufps	$0, %xmm3, %xmm3
	mulps	v_diff(%rip), %xmm3		/* diffuse * (20, 20, 178, 0) */
	addps	v_amb(%rip), %xmm3		/* + (0, 0, 77, 0) */
	addps	%xmm4, %xmm3
	cvtps2dq %xmm3, %xmm3			/* floats => int32 */
	packssdw %xmm3, %xmm3			/* => int16 */
	packuswb %xmm3, %xmm3			/* => uint8, clamped to 0..255 */
	movd	%xmm3, %eax
	ret

/*
 * Build the orb model in sph[] (x, y, z, radius per sphere): the body,
 * then for each horn NHORN spheres at u = 0 .. 1 along
 *   P(u) = B + u D + u^2 C,  radius = 0.30 - 0.28 u
 * (B on the upper body, D pointing outward, C curling the tip up/in),
 * with x negated for the left horn. Done with packed SSE: one register
 * holds (x, y, z, radius) and the 4 lanes are computed at once.
 */
mkorb:
	lea	sph(%rip), %rdi
	movaps	v_body(%rip), %xmm0
	movaps	%xmm0, (%rdi)
	add	$16, %rdi
	lea	v_sides(%rip), %rsi
	mov	$2, %r8d
mkside:
	xor	%ecx, %ecx
mkhorn:
	cvtsi2ss %ecx, %xmm0
	mulss	f_invh(%rip), %xmm0		/* u = i / (NHORN - 1) */
	shufps	$0, %xmm0, %xmm0
	movaps	v_hornd(%rip), %xmm1
	mulps	%xmm0, %xmm1
	addps	v_hornb(%rip), %xmm1
	mulps	%xmm0, %xmm0
	mulps	v_hornc(%rip), %xmm0
	addps	%xmm0, %xmm1
	mulps	(%rsi), %xmm1			/* (+-1, 1, 1, 1) */
	movaps	%xmm1, (%rdi)
	add	$16, %rdi
	inc	%ecx
	cmp	$NHORN, %ecx
	jne	mkhorn
	add	$16, %rsi
	dec	%r8d
	jnz	mkside
	ret

/*
 * Sine scroller: the greetings text, drawn with a 16x32 font scaled by
 * scl = height / 360 (3 at 1080p), moving left by t * scl / 6 pixels
 * (about 10 characters per second at any resolution).
 * It is drawn column by column: for each screen column x, find the
 * character and the glyph column under it, then shift the whole column
 * up or down by a sine of x and t, which makes the text wave.
 * Each glyph row has its own colour (rowcol, red to white bands moving
 * down the letters), and every pixel also gets a black shadow 2 scl pixels
 * below-right. Columns are drawn left to right, so the shadow of column x
 * lands on column x + 2 scl before that column's own text: the text wins.
 */
scroll:
	lea	text(%rip), %rax		/* 1: greetings, from t = 0, */
	mov	%rax, sctext(%rip)		/* high, red and white */
	movl	$textlen, sclen(%rip)
	movl	$0, sct0(%rip)
	mov	height(%rip), %eax
	xor	%edx, %edx
	mov	$5, %ecx
	div	%ecx
	mov	%eax, ybase(%rip)		/* top at h / 5 */
	movl	$0, sccol(%rip)
	call	scroller
	cmpl	$T_ROTO, t(%rip)		/* 2: from the rotozoomer on, */
	jb	1f				/* low, yellow and white */
	lea	text2(%rip), %rax
	mov	%rax, sctext(%rip)
	movl	$text2len, sclen(%rip)
	movl	$T_ROTO, sct0(%rip)
	mov	height(%rip), %eax
	imul	$2, %eax
	xor	%edx, %edx
	mov	$3, %ecx
	div	%ecx
	mov	%eax, ybase(%rip)		/* top at 2h / 3 */
	movl	$1, sccol(%rip)
	jmp	scroller
1:	ret

/* One scroller: text sctext (sclen characters) starting at time sct0,
 * top of the wave at ybase, colours sccol. */
scroller:
	mov	height(%rip), %eax		/* scl = max(1, height / 360) */
	xor	%edx, %edx
	mov	$360, %ecx
	div	%ecx
	test	%eax, %eax
	jnz	1f
	inc	%eax
1:	mov	%eax, scl(%rip)

	lea	sintab(%rip), %rsi		/* rowcol[r], with v = */
	lea	rowcol(%rip), %rdi		/* S[8r - t/4]: */
	xor	%ecx, %ecx
2:	mov	t(%rip), %eax
	shr	$2, %eax
	neg	%eax
	lea	(%rax,%rcx,8), %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	cmpl	$0, sccol(%rip)
	jne	3f
	mov	%eax, %edx			/* (255, v, v): red to white */
	shl	$8, %edx
	or	%edx, %eax
	or	$0xff0000, %eax
	jmp	4f
3:	mov	%eax, %edx			/* (255, 192 + v / 4, v): */
	shr	$2, %edx			/* yellow to white */
	add	$192, %edx
	shl	$8, %edx
	or	%edx, %eax
	or	$0xff0000, %eax
4:	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$32, %ecx
	jb	2b

	mov	t(%rip), %eax			/* sxoff = (t - t0) scl / 6 - w: */
	sub	sct0(%rip), %eax		/* the text starts off-screen */
	imul	scl(%rip), %eax			/* on the right */
	xor	%edx, %edx
	mov	$6, %ecx
	div	%ecx
	sub	width(%rip), %eax
	mov	%eax, sxoff(%rip)
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %r8d
	mov	scl(%rip), %r14d
	imul	%r8d, %r14d			/* r14 = one glyph row: scl lines */
	mov	scl(%rip), %eax			/* shadow at (+2 scl, +2 scl): */
	add	%eax, %eax			/* r15 = its offset in bytes */
	mov	%eax, shoffx(%rip)
	lea	4(%r8), %edx			/* off * (pitch + 4) */
	imul	%edx, %eax
	mov	%eax, %r15d

	xor	%ecx, %ecx			/* screen column x */
scol:
	mov	%ecx, %eax			/* X = position in the text */
	add	sxoff(%rip), %eax
	js	snext
	mov	scl(%rip), %ebp			/* char = X / (16 scl) */
	shl	$4, %ebp
	xor	%edx, %edx
	div	%ebp
	cmp	sclen(%rip), %eax
	jae	sdone				/* past the end of the text */
	mov	%eax, %r12d
	mov	%edx, %eax			/* glyph column = rest / scl */
	xor	%edx, %edx
	divl	scl(%rip)
	mov	$15, %r11d			/* its bit: 15 = leftmost */
	sub	%eax, %r11d
	mov	sctext(%rip), %r9		/* r9 = glyph of the character */
	movzbl	(%r9,%r12), %eax
	sub	$32, %eax
	shl	$6, %eax			/* 32 rows of 2 bytes */
	lea	font(%rip), %r9
	add	%rax, %r9

	/* Top of the column: ybase + (S[x / scl + t / 4] - 128) * h / 2048 */
	mov	%ecx, %eax
	xor	%edx, %edx
	divl	scl(%rip)
	mov	t(%rip), %edx
	shr	$2, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	sub	$128, %eax
	mov	height(%rip), %edx
	shr	$4, %edx
	imul	%edx, %eax
	sar	$7, %eax
	add	ybase(%rip), %eax
	imul	%r8d, %eax			/* rdi = &pixel(x, top) */
	mov	dst(%rip), %rdi
	add	%rax, %rdi
	lea	(%rdi,%rcx,4), %rdi

	xor	%r10d, %r10d			/* no shadow past the right edge: */
	mov	%ecx, %eax			/* it then lands on the text pixel */
	add	shoffx(%rip), %eax		/* itself and is overwritten */
	cmp	width(%rip), %eax
	jae	1f
	mov	%r15, %r10
1:
	xor	%r12d, %r12d			/* glyph row */
srow:
	movzwl	(%r9,%r12,2), %eax
	bt	%r11d, %eax
	jnc	sskip
	lea	rowcol(%rip), %rdx
	mov	(%rdx,%r12,4), %ebx
	mov	scl(%rip), %r13d
spx:
	movl	$0, (%rdi,%r10)			/* shadow, then text */
	mov	%ebx, (%rdi)
	add	%r8, %rdi
	dec	%r13d
	jnz	spx
	jmp	srownext
sskip:
	add	%r14, %rdi
srownext:
	inc	%r12d
	cmp	$32, %r12d
	jb	srow
snext:
	inc	%ecx
	cmp	width(%rip), %ecx
	jb	scol
sdone:
	ret

/*
 * Tunnel lookup tables, built once. A tunnel seen from inside: a pixel at
 * distance d from the centre and angle a sees the wall at depth 1/d, so
 * its texture coordinates are
 *   u = a * 512 / pi   (around the tunnel: the texture repeats 4 times)
 *   v = 32 h / (2d)    (along the tunnel)
 * Computing atan2 and a division per pixel per frame would be slow, so
 * the table stores, per pixel, 4 bytes: u, v, shade (brightness 0..32,
 * dark in the distance) and dq = the distance itself (0..255, used for
 * the iris). It is larger than the screen by A = h/8 on each side, so the
 * centre can sway: each frame reads a screen-sized window at an offset.
 * It is allocated with mmap since its size depends on the mode.
 * Also builds the texture (u xor v, the classic) and the 64 shades of
 * its 256 colours: shade 0 black, 32 the colour, 63 nearly white.
 */
mktunnel:
	mov	height(%rip), %eax
	shr	$3, %eax
	mov	%eax, ta(%rip)			/* A */
	lea	(%rax,%rax), %ecx
	mov	width(%rip), %edx
	add	%ecx, %edx
	mov	%edx, tw(%rip)			/* table width: w + 2A */
	add	height(%rip), %ecx
	mov	%ecx, th(%rip)			/* table height: h + 2A */
	imul	%ecx, %edx
	lea	(,%rdx,4), %rsi
	xor	%edi, %edi
	mov	$PROT_RW, %edx
	mov	$MAP_ANON_PRIVATE, %r10d
	mov	$-1, %r8d
	xor	%r9d, %r9d
	mov	$SYS_mmap, %eax
	try	18
	mov	%rax, tun(%rip)
	mov	%rax, %rdi

	cvtsi2sdl height(%rip), %xmm1
	movsd	d_32(%rip), %xmm7
	mulsd	%xmm1, %xmm7			/* 32 h */
	movsd	d_32(%rip), %xmm6
	divsd	%xmm1, %xmm6			/* 32 / h */
	movsd	d_96(%rip), %xmm5
	divsd	%xmm1, %xmm5			/* 96 / h */
	xor	%r12d, %r12d
tyloop:
	/* Doubled coordinates from the centre, odd so never 0: 2y + 1 - th */
	lea	1(%r12,%r12), %eax
	sub	th(%rip), %eax
	mov	%eax, tdy(%rip)
	movslq	%eax, %r14
	imul	%r14, %r14
	xor	%r13d, %r13d
txloop:
	lea	1(%r13,%r13), %eax
	sub	tw(%rip), %eax
	mov	%eax, tdx(%rip)
	movslq	%eax, %rax
	imul	%rax, %rax
	add	%r14, %rax
	cvtsi2sd %rax, %xmm0
	sqrtsd	%xmm0, %xmm0			/* 2d */
	fildl	tdy(%rip)
	fildl	tdx(%rip)
	fpatan					/* atan2(dy, dx), -pi..pi */
	fmuls	f_u(%rip)
	fistpl	tmp(%rip)
	movzbl	tmp(%rip), %ebx			/* u, wrapped to 0..255 */
	movsd	%xmm7, %xmm1
	divsd	%xmm0, %xmm1
	cvttsd2si %xmm1, %eax
	movzbl	%al, %eax			/* v */
	shl	$8, %eax
	or	%eax, %ebx
	movsd	%xmm0, %xmm1
	mulsd	%xmm6, %xmm1
	cvttsd2si %xmm1, %eax			/* shade: 32 at d = h/2 */
	cmp	$32, %eax
	jbe	1f
	mov	$32, %eax
1:	shl	$16, %eax
	or	%eax, %ebx
	movsd	%xmm0, %xmm1
	mulsd	%xmm5, %xmm1
	cvttsd2si %xmm1, %eax			/* dq: 255 at d = 4h/3 */
	cmp	$255, %eax
	jbe	2f
	mov	$255, %eax
2:	shl	$24, %eax
	or	%eax, %ebx
	mov	%ebx, (%rdi)
	add	$4, %rdi
	inc	%r13d
	cmp	tw(%rip), %r13d
	jb	txloop
	inc	%r12d
	cmp	th(%rip), %r12d
	jb	tyloop

	lea	tex(%rip), %rdi			/* tex[v][u] = u xor v */
	xor	%ecx, %ecx
3:	mov	%ecx, %eax
	shr	$8, %eax
	xor	%ecx, %eax
	mov	%al, (%rdi,%rcx)
	inc	%ecx
	cmp	$65536, %ecx
	jne	3b

	/*
	 * spal[s][i]: colour i = (R, G, B) = (i^3/65536, i^2/256, i), dark
	 * blue to white, at shade s (see spch).
	 */
	lea	spal(%rip), %rdi
	xor	%r12d, %r12d
4:	xor	%r13d, %r13d
5:	mov	%r13d, %eax
	call	spch
	mov	%eax, %ebx
	mov	%r13d, %eax
	imul	%eax, %eax
	shr	$8, %eax
	call	spch
	shl	$8, %eax
	or	%eax, %ebx
	mov	%r13d, %eax
	imul	%eax, %eax
	imul	%r13d, %eax
	shr	$16, %eax
	call	spch
	shl	$16, %eax
	or	%eax, %ebx
	mov	%ebx, (%rdi)
	add	$4, %rdi
	inc	%r13d
	cmp	$256, %r13d
	jne	5b
	inc	%r12d
	cmp	$64, %r12d
	jne	4b
	ret

/* eax = channel value eax (0..255) at shade r12d: below 32 it is scaled
 * by s/32 toward black, from 32 up it moves by (s-32)/32 toward 255. */
spch:
	cmp	$32, %r12d
	jae	1f
	imul	%r12d, %eax
	shr	$5, %eax
	ret
1:	mov	$255, %edx
	sub	%eax, %edx
	mov	%r12d, %r8d
	sub	$32, %r8d
	imul	%r8d, %edx
	shr	$5, %edx
	add	%edx, %eax
	ret

/*
 * The tunnel at time t (>= T_CUT) into dst. Per pixel: read the table
 * entry, add the time to u (rotation) and v (flying forward), look up the
 * texture, then the colour at the entry's shade through shmap.
 * shmap[shade] adds the per-frame brightness change: a flash on each
 * bar (to white on the first one).
 * During the iris, pixels farther than rlim are skipped (the plasma stays)
 * and a white ring marks its edge.
 */
tunnel:
	mov	t(%rip), %eax			/* r14d = rlim: 0 => 255 */
	sub	$T_CUT, %eax
	mov	$999, %r14d			/* iris done: every pixel */
	cmp	$T_IRIS, %eax
	jae	1f
	shl	$8, %eax
	xor	%edx, %edx
	mov	$T_IRIS, %ecx
	div	%ecx
	mov	%eax, %r14d
1:
	mov	t(%rip), %eax			/* flash: bar k, phase in the bar */
	sub	$T_CUT, %eax
	xor	%edx, %edx
	mov	$BAR_MS, %ecx
	div	%ecx
	xor	%ebp, %ebp
	test	%eax, %eax			/* none during the iris */
	jz	2f
	mov	$12, %ebp
	cmp	$1, %eax
	jne	3f
	mov	$31, %ebp			/* first bar: nearly white */
3:	shr	$4, %edx			/* -1 shade every 16 ms */
	sub	%edx, %ebp
	jns	2f
	xor	%ebp, %ebp
2:
	lea	shmap(%rip), %rdi		/* shmap[s] = 1024 * */
	xor	%ecx, %ecx			/* clamp(s + ebp, 0, 63) */
5:	lea	(%rcx,%rbp), %eax
	test	%eax, %eax
	jns	6f
	xor	%eax, %eax
6:	cmp	$63, %eax
	jbe	7f
	mov	$63, %eax
7:	shl	$10, %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$33, %ecx
	jb	5b

	/* Window into the table: ox = A + A sin, oy = A + A sin, slower. */
	lea	sintab(%rip), %rsi
	mov	t(%rip), %eax
	shr	$4, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %ebx
	imul	ta(%rip), %ebx
	shr	$7, %ebx			/* ox = S * 2A / 256 */
	mov	t(%rip), %eax
	shr	$5, %eax
	add	$64, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	imul	ta(%rip), %eax
	shr	$7, %eax			/* oy */
	mov	ta(%rip), %ecx			/* centre on screen, for the */
	mov	height(%rip), %edx		/* next transition: */
	shr	$1, %edx			/* (w/2 + A - ox, h/2 + A - oy) */
	add	%ecx, %edx
	sub	%eax, %edx
	mov	%edx, tcy(%rip)
	mov	width(%rip), %edx
	shr	$1, %edx
	add	%ecx, %edx
	sub	%ebx, %edx
	mov	%edx, tcx(%rip)
	imul	tw(%rip), %eax
	add	%ebx, %eax
	mov	tun(%rip), %rsi
	lea	(%rsi,%rax,4), %rsi		/* rsi = table row for y = 0 */
	mov	tw(%rip), %r15d
	shl	$2, %r15d			/* table row size */
	mov	t(%rip), %r11d
	shr	$3, %r11d			/* u offset: rotation */
	mov	t(%rip), %r12d
	shr	$2, %r12d			/* v offset: forward */
	lea	tex(%rip), %r8
	lea	spal(%rip), %r9
	lea	shmap(%rip), %r10
	mov	width(%rip), %ebx
	mov	dst(%rip), %rdi
	mov	height(%rip), %r13d
trow:
	xor	%ecx, %ecx
tpix:
	mov	(%rsi,%rcx,4), %eax		/* dq:shade:v:u */
	mov	%eax, %edx
	shr	$24, %edx
	cmp	%r14d, %edx			/* outside the iris */
	jae	tnext
	mov	%r14d, %ebp
	sub	%edx, %ebp
	cmp	$2, %ebp			/* on its edge */
	jbe	twhite
	movzbl	%ah, %ebp			/* (v + vt) << 8 */
	add	%r12d, %ebp
	shl	$8, %ebp
	movzwl	%bp, %ebp
	movzbl	%al, %edx			/* u + ut */
	add	%r11d, %edx
	movzbl	%dl, %edx
	or	%edx, %ebp
	movzbl	(%r8,%rbp), %edx		/* texel */
	shr	$16, %eax
	movzbl	%al, %eax
	mov	(%r10,%rax,4), %eax		/* shade row offset */
	lea	(%rax,%rdx,4), %eax
	mov	(%r9,%rax), %eax
	mov	%eax, (%rdi,%rcx,4)
tnext:
	inc	%ecx
	cmp	%ebx, %ecx
	jb	tpix
	add	%r15, %rsi
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	add	%rax, %rdi
	dec	%r13d
	jnz	trow
	ret
twhite:
	movl	$0xffffff, (%rdi,%rcx,4)
	jmp	tnext

/*
 * Helpers for the later scenes. They draw through a 256-colour palette,
 * which makes fades cheap: change 256 colours, not 2 million pixels.
 * fadelvl gives the brightness level, lvlpal applies it to a palette,
 * blit8 copies the 8-bit picture ibuf to the screen through it, only
 * inside the reveal mask (mspan) during a transition.
 */

/* r12d = brightness level: 32 is normal, at most xlvl (set by scene to
 * fade out the old scene of a transition). */
fadelvl:
	mov	$32, %r12d
	cmp	xlvl(%rip), %r12d
	jle	2f
	mov	xlvl(%rip), %r12d
2:	ret

/*
 * Reveal mask of a transition: the part of screen row eax where the new
 * scene is drawn, as columns ecx .. edx - 1 (empty when ecx >= edx).
 *   mtype 0: the whole row (no transition)
 *   mtype 1: inside a circle, centre (mcx, mcy), radius^2 mr2
 *   mtype 2: venetian blinds: the first mlim rows of every band of mband
 *   mtype 3: wipe up: rows from mlim down
 * Clobbers only eax, ecx, edx and xmm0.
 */
mspan:
	xor	%ecx, %ecx
	mov	width(%rip), %edx
	cmpl	$1, mtype(%rip)
	jb	7f
	je	1f
	cmpl	$2, mtype(%rip)
	je	2f
	cmp	mlim(%rip), %eax		/* 3: wipe */
	jae	7f
	jmp	6f
2:	xor	%edx, %edx			/* 2: blinds */
	divl	mband(%rip)
	cmp	mlim(%rip), %edx
	mov	width(%rip), %edx		/* mov keeps the flags */
	jb	7f
	jmp	6f
1:	sub	mcy(%rip), %eax			/* 1: circle, half width */
	imul	%eax, %eax			/* sqrt(r^2 - dy^2) */
	neg	%eax
	add	mr2(%rip), %eax
	jle	6f
	cvtsi2ss %eax, %xmm0
	sqrtss	%xmm0, %xmm0
	cvttss2si %xmm0, %eax
	mov	mcx(%rip), %ecx
	sub	%eax, %ecx
	add	mcx(%rip), %eax
	mov	%eax, %edx
	clampi	%ecx, width(%rip)
	clampi	%edx, width(%rip)
	ret
6:	xor	%ecx, %ecx			/* empty row */
	xor	%edx, %edx
7:	ret

/* eax = colour ebx (0x00RRGGBB) at level r12d, see spch. */
lvlcol:
	movzbl	%bl, %eax
	call	spch
	mov	%eax, %r9d
	movzbl	%bh, %eax
	call	spch
	shl	$8, %eax
	or	%eax, %r9d
	mov	%ebx, %eax
	shr	$16, %eax
	movzbl	%al, %eax
	call	spch
	shl	$16, %eax
	or	%r9d, %eax
	ret

/* curpal = the 256 colours at rsi, at level r12d. */
lvlpal:
	lea	curpal(%rip), %rdi
	xor	%r13d, %r13d
1:	mov	(%rsi,%r13,4), %ebx
	call	lvlcol
	mov	%eax, (%rdi,%r13,4)
	inc	%r13d
	cmp	$256, %r13d
	jne	1b
	ret

/*
 * Screen = curpal[ibuf]: one byte per pixel in ibuf, row after row, only
 * inside the reveal mask, and skipping colour 0 when mskip is set (the
 * scene then appears over the old one, which shows through its black).
 */
blit8:
	mov	ibuf(%rip), %rsi
	mov	dst(%rip), %rdi
	lea	curpal(%rip), %r8
	xor	%r11d, %r11d			/* row */
	mov	width(%rip), %ebx
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %r10d
1:	mov	%r11d, %eax
	call	mspan
	cmp	%edx, %ecx
	jae	4f
	cmpl	$0, mskip(%rip)
	jne	3f
2:	movzbl	(%rsi,%rcx), %eax
	mov	(%r8,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	%edx, %ecx
	jb	2b
	jmp	4f
3:	movzbl	(%rsi,%rcx), %eax
	test	%eax, %eax
	jz	5f
	mov	(%r8,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
5:	inc	%ecx
	cmp	%edx, %ecx
	jb	3b
4:	add	%rbx, %rsi
	add	%r10, %rdi
	inc	%r11d
	cmp	height(%rip), %r11d
	jb	1b
	ret

/* r12d = progress 0 .. 255 of the transition that started at eax ms. */
xprog:
	mov	t(%rip), %ecx
	sub	%eax, %ecx
	shl	$8, %ecx
	mov	%ecx, %eax
	xor	%edx, %edx
	mov	$BAR_MS, %ecx
	div	%ecx
	mov	%eax, %r12d
	ret

/* st0 = angle => cos and sin stored at \m and \m + 4, st0 popped. */
.macro fsc m
	fsincos
	fstps	\m(%rip)
	fstps	\m+4(%rip)
.endm

/*
 * Rotate the point (xmm0, xmm1, xmm2) around the x axis, then the y axis.
 * rsi points to (cos ax, sin ax, cos ay, sin ay). Clobbers xmm3-xmm5.
 */
rotp:
	movss	%xmm1, %xmm3
	mulss	(%rsi), %xmm3
	movss	%xmm2, %xmm4
	mulss	4(%rsi), %xmm4
	subss	%xmm4, %xmm3			/* y' = y cos - z sin */
	mulss	4(%rsi), %xmm1
	mulss	(%rsi), %xmm2
	addss	%xmm1, %xmm2			/* z' = y sin + z cos */
	movss	%xmm3, %xmm1
	movss	%xmm0, %xmm4
	mulss	8(%rsi), %xmm4
	movss	%xmm2, %xmm5
	mulss	12(%rsi), %xmm5
	addss	%xmm5, %xmm4			/* x'' = x cos + z' sin */
	mulss	8(%rsi), %xmm2
	mulss	12(%rsi), %xmm0
	subss	%xmm0, %xmm2			/* z'' = z' cos - x sin */
	movss	%xmm4, %xmm0
	ret

/*
 * Rotozoomer. A 256x256 tile (checkerboard + a bouncing orb, drawn by the
 * same orb routine as the first scene, pointed at the tile) covers the
 * screen, repeated, rotated and zoomed. Walking along a screen row moves
 * through the tile by a constant step (du, dv) = zoom (cos a, sin a), and
 * going down one row by (-dv, du): two additions per pixel, in 16.16
 * fixed point (16 bits of integer, 16 of fraction). The integer parts
 * wrap at 256, which is what repeats the tile.
 */
roto:
	lea	tile(%rip), %rdi		/* checkerboard of 32 px squares */
	lea	v_check(%rip), %rsi
	xor	%ecx, %ecx
1:	mov	%ecx, %eax
	shr	$8, %eax
	xor	%ecx, %eax
	shr	$5, %eax
	and	$1, %eax
	mov	(%rsi,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$(256 * 256), %ecx
	jne	1b

	pushq	dst(%rip)			/* point the orb at the tile */
	pushq	width(%rip)			/* (saves width and height) */
	pushq	dumb+drm_mode_create_dumb_pitch(%rip)
	movl	$256, width(%rip)
	movl	$256, height(%rip)
	movl	$1024, dumb+drm_mode_create_dumb_pitch(%rip)
	lea	tile(%rip), %rax
	mov	%rax, dst(%rip)
	call	orb
	popq	dumb+drm_mode_create_dumb_pitch(%rip)
	popq	width(%rip)
	popq	dst(%rip)

	call	fadelvl				/* fade: recolour the tile */
	cmp	$32, %r12d
	je	2f
	lea	tile(%rip), %rdi
	xor	%r13d, %r13d
3:	mov	(%rdi,%r13,4), %ebx
	call	lvlcol
	mov	%eax, (%rdi,%r13,4)
	inc	%r13d
	cmp	$(256 * 256), %r13d
	jne	3b
2:
	/* angle a = t / 2500 rad; zoom = (0.55 + 0.4 sin) * 1080 / h */
	fildl	t(%rip)
	fmuls	f_rw(%rip)
	fsc	rcs
	fildl	t(%rip)
	fmuls	f_zw(%rip)
	fsin
	fmuls	f_0_4(%rip)
	fadds	f_0_55(%rip)
	fmuls	f_rz(%rip)			/* * 1080 * 65536 */
	fidivl	height(%rip)
	mov	t(%rip), %eax			/* coming out of the tunnel: */
	sub	$T_ROTO, %eax			/* far away (5x smaller) first, */
	cmp	$BAR_MS, %eax			/* zoom * (1 + 4 (1 - p)^2) */
	jae	4f
	cvtsi2ss %eax, %xmm0
	mulss	f_inv1875(%rip), %xmm0
	movss	f_one(%rip), %xmm1
	subss	%xmm0, %xmm1
	mulss	%xmm1, %xmm1
	mulss	f_four(%rip), %xmm1
	addss	f_one(%rip), %xmm1
	movss	%xmm1, tmpf(%rip)
	fmuls	tmpf(%rip)
4:
	fld	%st(0)
	fmuls	rcs(%rip)
	fistpl	tmp(%rip)
	mov	tmp(%rip), %r10d		/* du per pixel */
	fmuls	rcs+4(%rip)
	fistpl	tmp(%rip)
	mov	tmp(%rip), %r11d		/* dv per pixel */

	/*
	 * Tile point under the screen centre pans with t: (U0, V0) =
	 * (0.05 t, 0.03 t) texels. Row 0 starts at
	 * U0 - (w/2) du + (h/2) dv, V0 - (w/2) dv - (h/2) du.
	 */
	imul	$3277, t(%rip), %r12d
	imul	$1966, t(%rip), %r13d
	mov	width(%rip), %eax
	shr	$1, %eax
	mov	%eax, %ecx
	imul	%r10d, %ecx
	sub	%ecx, %r12d
	mov	%eax, %ecx
	imul	%r11d, %ecx
	sub	%ecx, %r13d
	mov	height(%rip), %eax
	shr	$1, %eax
	mov	%eax, %ecx
	imul	%r11d, %ecx
	add	%ecx, %r12d
	imul	%r10d, %eax
	sub	%eax, %r13d

	lea	tile(%rip), %rsi
	mov	dst(%rip), %rdi
	mov	height(%rip), %r14d
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %r15d
rzrow:
	mov	height(%rip), %eax		/* only inside the reveal mask */
	sub	%r14d, %eax
	call	mspan
	mov	%edx, %ebx
	cmp	%edx, %ecx
	jae	rznext
	mov	%ecx, %eax			/* u, v at the first column */
	imul	%r10d, %eax
	mov	%r12d, %ebp
	add	%eax, %ebp
	mov	%ecx, %eax
	imul	%r11d, %eax
	mov	%r13d, %edx
	add	%eax, %edx
rzpix:
	mov	%edx, %eax			/* texel (v >> 16) * 256 + (u >> 16) */
	shr	$8, %eax
	and	$0xff00, %eax
	mov	%ebp, %r8d
	shr	$16, %r8d
	movzbl	%r8b, %r8d
	or	%r8d, %eax
	mov	(%rsi,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
	add	%r10d, %ebp
	add	%r11d, %edx
	inc	%ecx
	cmp	%ebx, %ecx
	jb	rzpix
rznext:
	sub	%r11d, %r12d			/* next row: (-dv, du) */
	add	%r10d, %r13d
	add	%r15, %rdi
	dec	%r14d
	jnz	rzrow
	ret

/*
 * Glenz vectors: a see-through faceted cube (each face is a low pyramid
 * cut into 4 triangles, coloured white and red alternately). Seen through
 * the glass, every pixel of the object shows one back face and one front
 * face, so the 8-bit picture stores both in one byte:
 *   bits 0-1: back face colour (1 or 2), written first (store)
 *   bits 2-6: front face colour (bit 6) and its lighting 0-15 (bits 2-5),
 *             added on top with OR
 * The palette gpal gives each combination its mixed colour; values from
 * 128 up are the background gradient.
 */
glenz:
	mov	ibuf(%rip), %rdi		/* background: 128 + 127 y / h */
	xor	%r12d, %r12d
1:	mov	%r12d, %eax
	imul	$127, %eax
	xor	%edx, %edx
	divl	height(%rip)
	add	$128, %eax
	mov	width(%rip), %ecx
	rep stosb
	inc	%r12d
	cmp	height(%rip), %r12d
	jb	1b

	fildl	t(%rip)				/* rotation angles */
	fmuls	f_gax(%rip)
	fsc	gm
	fildl	t(%rip)
	fmuls	f_gay(%rip)
	fsc	gm+8
	fildl	t(%rip)				/* sideways swing */
	fmuls	f_gox(%rip)
	fsin
	fstps	gox(%rip)

	cvtsi2ssl height(%rip), %xmm15		/* focal length 1.1 h */
	mulss	f_1_1(%rip), %xmm15
	cvtsi2ssl width(%rip), %xmm14
	mulss	f_half(%rip), %xmm14		/* screen centre */
	cvtsi2ssl height(%rip), %xmm13
	mulss	f_half(%rip), %xmm13

	/* Vertices: rotate, move 5 units in front of the eye, project. */
	xor	%r12d, %r12d
2:	mov	%r12, %r13
	shl	$4, %r13
	lea	gvtx(%rip), %rax
	movss	(%rax,%r13), %xmm0
	movss	4(%rax,%r13), %xmm1
	movss	8(%rax,%r13), %xmm2
	lea	gm(%rip), %rsi
	call	rotp
	addss	gox(%rip), %xmm0
	addss	f_gd(%rip), %xmm2
	lea	gv(%rip), %rax
	movss	%xmm0, (%rax,%r13)
	movss	%xmm1, 4(%rax,%r13)
	movss	%xmm2, 8(%rax,%r13)
	movl	$0, 12(%rax,%r13)
	movss	%xmm15, %xmm3			/* x = cx + X f / Z */
	divss	%xmm2, %xmm3
	mulss	%xmm3, %xmm0
	addss	%xmm14, %xmm0
	mulss	%xmm3, %xmm1			/* y = cy - Y f / Z */
	movss	%xmm13, %xmm4
	subss	%xmm1, %xmm4
	lea	gp(%rip), %rax
	movss	%xmm0, (%rax,%r13)
	movss	%xmm4, 4(%rax,%r13)
	inc	%r12d
	cmp	$14, %r12d
	jb	2b

	/*
	 * Triangles, in 2 passes: back faces (stored), then front faces
	 * (OR-ed). A face is in front when its outward normal n points to
	 * the eye (at the origin): n . A < 0 for any of its points A.
	 */
	xor	%r14d, %r14d
gpass:
	movl	$0, gk(%rip)
gtri:
	mov	gk(%rip), %eax			/* face gk / 4, triangle gk % 4 */
	mov	%eax, %ecx
	shr	$2, %ecx
	and	$3, %eax
	mov	%eax, %r11d
	lea	(%rcx,%rcx,4), %ecx
	lea	gface(%rip), %rdx
	add	%rcx, %rdx
	movzbl	4(%rdx), %r8d			/* apex */
	movzbl	(%rdx,%rax), %r9d		/* corner j */
	lea	1(%rax), %r10d
	and	$3, %r10d
	movzbl	(%rdx,%r10), %r10d		/* corner j + 1 */
	shl	$4, %r8
	shl	$4, %r9
	shl	$4, %r10
	lea	gv(%rip), %rdx
	movups	(%rdx,%r8), %xmm0		/* A */
	movups	(%rdx,%r9), %xmm1
	movups	(%rdx,%r10), %xmm2
	subps	%xmm0, %xmm1			/* B - A */
	subps	%xmm0, %xmm2			/* C - A */
	movaps	%xmm1, %xmm3			/* n = (B - A) x (C - A) */
	shufps	$0xc9, %xmm3, %xmm3		/* (y, z, x) */
	movaps	%xmm2, %xmm4
	shufps	$0xd2, %xmm4, %xmm4		/* (z, x, y) */
	mulps	%xmm4, %xmm3
	movaps	%xmm1, %xmm5
	shufps	$0xd2, %xmm5, %xmm5
	movaps	%xmm2, %xmm6
	shufps	$0xc9, %xmm6, %xmm6
	mulps	%xmm6, %xmm5
	subps	%xmm5, %xmm3
	movaps	%xmm3, %xmm4
	dpps	$0x71, %xmm0, %xmm4		/* n . A */
	xorps	%xmm5, %xmm5
	test	%r14d, %r14d
	jnz	gfront
	comiss	%xmm5, %xmm4			/* pass 1: back faces only */
	jb	gnext
	mov	%r11d, %r15d			/* colour 1 or 2 */
	and	$1, %r15d
	inc	%r15d
	jmp	gdraw
gfront:
	comiss	%xmm5, %xmm4			/* pass 2: front faces only */
	jae	gnext
	movaps	%xmm3, %xmm6			/* light = 15 max(0, n.L / |n|) */
	dpps	$0x71, %xmm3, %xmm6
	sqrtss	%xmm6, %xmm6
	movaps	%xmm3, %xmm7
	dpps	$0x71, v_gl(%rip), %xmm7
	divss	%xmm6, %xmm7
	maxss	%xmm5, %xmm7
	mulss	f_15(%rip), %xmm7
	cvttss2si %xmm7, %eax
	mov	%r11d, %r15d
	and	$1, %r15d
	shl	$4, %r15d
	or	%eax, %r15d
	shl	$2, %r15d
gdraw:
	lea	gp(%rip), %rdx
	movss	(%rdx,%r8), %xmm0
	movss	4(%rdx,%r8), %xmm1
	movss	(%rdx,%r9), %xmm2
	movss	4(%rdx,%r9), %xmm3
	movss	(%rdx,%r10), %xmm4
	movss	4(%rdx,%r10), %xmm5
	call	tri
gnext:
	incl	gk(%rip)
	cmpl	$24, gk(%rip)
	jb	gtri
	inc	%r14d
	cmp	$2, %r14d
	jb	gpass

	call	fadelvl
	lea	gpal(%rip), %rsi
	call	lvlpal
	jmp	blit8

/* Swap vertices (xa, ya) and (xb, yb) if yb < ya. */
.macro tswap xa, ya, xb, yb
	comiss	\ya, \yb
	jae	.Ltsw\@
	movaps	\xa, %xmm6
	movaps	\xb, \xa
	movaps	%xmm6, \xb
	movaps	\ya, %xmm6
	movaps	\yb, \ya
	movaps	%xmm6, \yb
.Ltsw\@:
.endm

/*
 * Fill the triangle (xmm0, xmm1), (xmm2, xmm3), (xmm4, xmm5) in ibuf with
 * byte r15b, stored (r14d = 0) or OR-ed (r14d = 1). Classic scanline
 * filling: sort the vertices by y, then each row from the top vertex to
 * the bottom one is a horizontal span between the long edge (v0-v2) and
 * one of the two short ones (v0-v1 above v1, v1-v2 below). A pixel is
 * inside when its centre (x + 0.5, y + 0.5) is: neighbour triangles then
 * never overlap nor leave gaps. Clobbers xmm0-xmm12, rax-rdx, rdi, r9, r10.
 */
tri:
	tswap	%xmm0, %xmm1, %xmm2, %xmm3
	tswap	%xmm2, %xmm3, %xmm4, %xmm5
	tswap	%xmm0, %xmm1, %xmm2, %xmm3
	movss	%xmm5, %xmm6			/* slopes dx/dy, 0 if flat */
	subss	%xmm1, %xmm6
	comiss	f_zero(%rip), %xmm6
	jbe	tdone
	movss	%xmm4, %xmm7
	subss	%xmm0, %xmm7
	divss	%xmm6, %xmm7			/* long edge v0-v2 */
	xorps	%xmm8, %xmm8
	movss	%xmm3, %xmm6
	subss	%xmm1, %xmm6
	comiss	f_zero(%rip), %xmm6
	jbe	1f
	movss	%xmm2, %xmm8
	subss	%xmm0, %xmm8
	divss	%xmm6, %xmm8			/* v0-v1 */
1:	xorps	%xmm9, %xmm9
	movss	%xmm5, %xmm6
	subss	%xmm3, %xmm6
	comiss	f_zero(%rip), %xmm6
	jbe	2f
	movss	%xmm4, %xmm9
	subss	%xmm2, %xmm9
	divss	%xmm6, %xmm9			/* v1-v2 */
2:	movss	%xmm1, %xmm6			/* rows ceil(y0 - 0.5) .. */
	subss	f_half(%rip), %xmm6
	roundss	$2, %xmm6, %xmm6
	cvtss2si %xmm6, %r9d
	movss	%xmm5, %xmm6			/* .. ceil(y2 - 0.5) - 1 */
	subss	f_half(%rip), %xmm6
	roundss	$2, %xmm6, %xmm6
	cvtss2si %xmm6, %r10d
	clampi	%r9d, height(%rip)
	clampi	%r10d, height(%rip)
	cmp	%r10d, %r9d
	jge	tdone
trrow:
	cvtsi2ss %r9d, %xmm10			/* row centre */
	addss	f_half(%rip), %xmm10
	movss	%xmm10, %xmm11			/* xa on the long edge */
	subss	%xmm1, %xmm11
	mulss	%xmm7, %xmm11
	addss	%xmm0, %xmm11
	comiss	%xmm3, %xmm10
	jae	3f
	movss	%xmm10, %xmm12			/* xb on v0-v1 */
	subss	%xmm1, %xmm12
	mulss	%xmm8, %xmm12
	addss	%xmm0, %xmm12
	jmp	4f
3:	movss	%xmm10, %xmm12			/* xb on v1-v2 */
	subss	%xmm3, %xmm12
	mulss	%xmm9, %xmm12
	addss	%xmm2, %xmm12
4:	movss	%xmm11, %xmm6
	minss	%xmm12, %xmm6
	maxss	%xmm12, %xmm11
	subss	f_half(%rip), %xmm6
	roundss	$2, %xmm6, %xmm6
	cvtss2si %xmm6, %ecx
	subss	f_half(%rip), %xmm11
	roundss	$2, %xmm11, %xmm11
	cvtss2si %xmm11, %edx
	clampi	%ecx, width(%rip)
	clampi	%edx, width(%rip)
	cmp	%edx, %ecx
	jge	7f
	mov	%r9d, %eax
	imul	width(%rip), %eax
	mov	ibuf(%rip), %rdi
	add	%rax, %rdi
	test	%r14d, %r14d
	jnz	6f
5:	mov	%r15b, (%rdi,%rcx)
	inc	%ecx
	cmp	%edx, %ecx
	jb	5b
	jmp	7f
6:	or	%r15b, (%rdi,%rcx)
	inc	%ecx
	cmp	%edx, %ecx
	jb	6b
7:	inc	%r9d
	cmp	%r10d, %r9d
	jb	trrow
tdone:
	ret

/*
 * Voxel landscape, as in early-90s flight games. The terrain is two
 * 256x256 maps built at startup: hmap (height of each point) and cmap
 * (its colour). For each screen column, a ray goes from the camera over
 * the map; at each step at depth z the terrain point under the ray is
 * projected: y = horizon + (camera height - height) * ky / z. Steps go
 * from near to far, and a column only draws the part that sticks out
 * above what nearer steps already drew (ybuf, the top of what is drawn),
 * so there is no need for a depth buffer. Far steps fade into the sky
 * colour: the byte drawn is fog band (0-6) * 32 + colour (0-31); band 7
 * is the sky gradient.
 */
voxel:
	mov	height(%rip), %eax		/* horizon at 0.3 h */
	imul	$3, %eax
	xor	%edx, %edx
	mov	$10, %ecx
	div	%ecx
	mov	%eax, vhor(%rip)
	mov	ibuf(%rip), %rdi		/* sky: 224 + 31 y / horizon */
	xor	%r12d, %r12d
1:	mov	%r12d, %eax
	imul	$31, %eax
	xor	%edx, %edx
	divl	vhor(%rip)
	cmp	$31, %eax
	jbe	2f
	mov	$31, %eax
2:	add	$224, %eax
	mov	width(%rip), %ecx
	rep stosb
	inc	%r12d
	cmp	height(%rip), %r12d
	jb	1b

	/*
	 * Camera: x = 0.03 t texels, y = 128 + 40 sin(t / 2000), so it
	 * flies along x and weaves; the heading follows the path:
	 * atan2(dy/dt, dx/dt) = atan2(0.02 cos(t / 2000), 0.03).
	 */
	imul	$1966, t(%rip), %eax
	mov	%eax, vpx(%rip)
	fildl	t(%rip)
	fmuls	f_vw(%rip)
	fsin
	fmuls	f_v40(%rip)
	fistpl	vpy(%rip)
	addl	$(128 << 16), vpy(%rip)
	fildl	t(%rip)
	fmuls	f_vw(%rip)
	fcos
	fmuls	f_v02(%rip)
	flds	f_v03(%rip)
	fpatan
	fsc	vcs
	fildl	t(%rip)				/* altitude 250 + 15 sin */
	fmuls	f_vh(%rip)
	fsin
	fmuls	f_v15(%rip)
	fistpl	tmp(%rip)
	mov	tmp(%rip), %eax
	add	$250, %eax
	mov	%eax, vcamh(%rip)
	mov	height(%rip), %eax		/* ky = 0.6 h */
	imul	$3, %eax
	xor	%edx, %edx
	mov	$5, %ecx
	div	%ecx
	mov	%eax, vky(%rip)
	cvtsi2ssl width(%rip), %xmm0
	movss	f_two(%rip), %xmm1
	divss	%xmm0, %xmm1
	movss	%xmm1, vinvw(%rip)		/* 2 / w */

	movl	$0, vcol(%rip)
vcolumn:
	/* Ray direction: forward + k * 0.75 * right, k = -1 .. 1. */
	cvtsi2ssl vcol(%rip), %xmm0
	addss	f_half(%rip), %xmm0
	mulss	vinvw(%rip), %xmm0
	subss	f_one(%rip), %xmm0
	mulss	f_0_75(%rip), %xmm0		/* k * 0.75 */
	movss	vcs(%rip), %xmm1		/* dx = cos - sin k */
	movss	vcs+4(%rip), %xmm2
	mulss	%xmm0, %xmm2
	subss	%xmm2, %xmm1
	mulss	f_65536(%rip), %xmm1
	cvtss2si %xmm1, %r8d
	movss	vcs+4(%rip), %xmm1		/* dy = sin + cos k */
	movss	vcs(%rip), %xmm2
	mulss	%xmm0, %xmm2
	addss	%xmm2, %xmm1
	mulss	f_65536(%rip), %xmm1
	cvtss2si %xmm1, %r9d

	mov	height(%rip), %r10d		/* ybuf: nothing drawn yet */
	mov	ibuf(%rip), %r11
	mov	vcol(%rip), %eax
	add	%rax, %r11			/* top of this column */
	mov	vpx(%rip), %r12d
	mov	vpy(%rip), %r13d
	mov	vcamh(%rip), %r14d
	mov	vky(%rip), %r15d
	mov	width(%rip), %ebx
	lea	hmap(%rip), %rsi
	lea	vzt(%rip), %rbp
	mov	nz(%rip), %ecx
vstep:
	mov	(%rbp), %eax			/* z, 16.16 */
	movslq	%r8d, %rdx			/* map x = (px + dx z) >> 16 */
	imul	%rax, %rdx
	sar	$16, %rdx
	add	%r12d, %edx
	shr	$16, %edx
	movzbl	%dl, %edx
	movslq	%r9d, %rdi			/* map y */
	imul	%rax, %rdi
	sar	$16, %rdi
	add	%r13d, %edi
	shr	$8, %edi
	and	$0xff00, %edi
	or	%edx, %edi			/* map offset */
	movzbl	(%rsi,%rdi), %eax		/* height */
	mov	%r14d, %edx			/* y = hor + (camh - h) ky / z */
	sub	%eax, %edx
	imul	%r15d, %edx
	movslq	%edx, %rdx
	mov	4(%rbp), %eax			/* 65536 / z */
	imul	%rax, %rdx
	sar	$16, %rdx
	add	vhor(%rip), %edx
	cmp	%r10d, %edx			/* hidden by nearer terrain */
	jge	vnext
	test	%edx, %edx
	jns	3f
	xor	%edx, %edx
3:	movzbl	65536(%rsi,%rdi), %eax		/* cmap follows hmap */
	or	8(%rbp), %al			/* fog band */
	sub	%edx, %r10d			/* rows y .. ybuf - 1 */
	movslq	%edx, %rdi
	imul	%rbx, %rdi
	add	%r11, %rdi
4:	mov	%al, (%rdi)
	add	%rbx, %rdi
	dec	%r10d
	jnz	4b
	mov	%edx, %r10d
	test	%r10d, %r10d			/* column full */
	jz	vcoldone
vnext:
	add	$16, %rbp
	dec	%ecx
	jnz	vstep
vcoldone:
	incl	vcol(%rip)
	mov	vcol(%rip), %eax
	cmp	width(%rip), %eax
	jb	vcolumn

	call	fadelvl
	lea	vpal(%rip), %rsi
	call	lvlpal
	jmp	blit8

/*
 * Value noise at (r12d, r13d), cells of 2^r14d texels, repeating every
 * 256, seed r15d: a random value at each cell corner (from a hash of its
 * coordinates), blended across the cell with a smooth curve.
 * Returns eax = 0..255. Keeps rdi and r12-r15.
 */
.macro vhash ri, rj, out
	imul	$374761393, \ri, \out
	imul	$668265263, \rj, %eax
	add	%eax, \out
	add	%r15d, \out
	mov	\out, %eax
	shr	$13, %eax
	xor	%eax, \out
	imul	$1274126177, \out, \out
	shr	$24, \out
.endm

/* w (0..255) => w^2 (3 - 2w) smoothstep, still 0..255 */
.macro smooth r
	mov	\r, %eax
	imul	\r, %eax
	mov	$768, %edx
	sub	\r, %edx
	sub	\r, %edx
	imul	%edx, %eax
	shr	$16, %eax
	mov	%eax, \r
.endm

vnoise:
	mov	%r14d, %ecx
	mov	$256, %r8d
	shr	%cl, %r8d
	dec	%r8d				/* corner index mask */
	mov	%r12d, %r9d
	shr	%cl, %r9d			/* i0 */
	mov	%r13d, %r10d
	shr	%cl, %r10d			/* j0 */
	mov	$1, %eax
	shl	%cl, %eax
	dec	%eax
	mov	%r12d, %r11d			/* position in the cell */
	and	%eax, %r11d
	mov	%r13d, %ebx
	and	%eax, %ebx
	mov	$8, %ecx			/* scaled to 0..255 */
	sub	%r14d, %ecx
	shl	%cl, %r11d
	shl	%cl, %ebx
	smooth	%r11d
	smooth	%ebx
	lea	1(%r9), %esi			/* i1, j1 */
	and	%r8d, %esi
	lea	1(%r10), %ebp
	and	%r8d, %ebp
	vhash	%r9d, %r10d, %ecx		/* top: a + (b - a) wx */
	vhash	%esi, %r10d, %edx
	sub	%ecx, %edx
	imul	%r11d, %edx
	sar	$8, %edx
	add	%edx, %ecx
	vhash	%r9d, %ebp, %edx		/* bottom: c + (d - c) wx */
	vhash	%esi, %ebp, %r8d
	sub	%edx, %r8d
	imul	%r11d, %r8d
	sar	$8, %r8d
	add	%r8d, %edx
	sub	%ecx, %edx			/* top + (bottom - top) wy */
	imul	%ebx, %edx
	sar	$8, %edx
	lea	(%rcx,%rdx), %eax
	ret

/*
 * Build the voxel maps (once):
 *   hmap = 4 octaves of value noise, cells 64, 32, 16, 8 texels with
 *          amplitudes 120, 60, 30, 15: big hills with smaller bumps on
 *          them (a "fractal" terrain); below 80 it is flat water.
 *   cmap = band (water, grass, rock, snow by height) * 8 + light 0..7
 *          from the slope (height minus the next point's height).
 *   vpal = the 32 colours x 7 fog bands, then 32 sky colours.
 *   vzt  = the ray steps: z, 65536 / z and fog band, z from 1 to 600
 *          with steps growing with z (far away, details are smaller
 *          than a pixel anyway).
 */
mkvoxel:
	lea	hmap(%rip), %rdi
	xor	%r13d, %r13d
1:	xor	%r12d, %r12d
2:	movl	$0, vsum(%rip)
	movl	$120, vamp(%rip)
	mov	$6, %r14d
3:	imul	$-1640531527, %r14d, %r15d	/* seed per octave */
	call	vnoise
	imul	vamp(%rip), %eax
	shr	$8, %eax
	add	%eax, vsum(%rip)
	shrl	vamp(%rip)
	dec	%r14d
	cmp	$3, %r14d
	jae	3b
	mov	vsum(%rip), %eax
	cmp	$80, %eax
	jae	4f
	mov	$80, %eax
4:	mov	%al, (%rdi)
	inc	%rdi
	inc	%r12d
	cmp	$256, %r12d
	jb	2b
	inc	%r13d
	cmp	$256, %r13d
	jb	1b

	lea	hmap(%rip), %rsi		/* cmap */
	xor	%ecx, %ecx
5:	movzbl	(%rsi,%rcx), %eax
	lea	257(%rcx), %edx			/* next point: x + 1, y + 1 */
	movzwl	%dx, %edx
	movzbl	(%rsi,%rdx), %edx
	mov	%eax, %r8d
	sub	%edx, %r8d
	add	$4, %r8d			/* light = 4 + slope */
	clampi	%r8d, $7
	xor	%edx, %edx			/* band */
	cmp	$80, %eax
	je	6f				/* water: flat light */
	inc	%edx
	cmp	$115, %eax
	jb	6f
	inc	%edx
	cmp	$165, %eax
	jb	6f
	inc	%edx
6:	cmp	$80, %eax
	jne	7f
	mov	$4, %r8d
7:	lea	(%r8,%rdx,8), %eax
	mov	%al, 65536(%rsi,%rcx)
	inc	%ecx
	cmp	$65536, %ecx
	jne	5b

	/* vpal: terrain colour * (45 + 10 light)%, blended to fog by f/7 */
	lea	vpal(%rip), %rdi
	xor	%r12d, %r12d			/* fog band */
8:	xor	%r13d, %r13d			/* colour */
9:	mov	%r13d, %eax
	shr	$3, %eax
	lea	v_terr(%rip), %rdx
	mov	(%rdx,%rax,4), %r9d
	mov	%r13d, %r10d
	and	$7, %r10d
	imul	$10, %r10d
	add	$45, %r10d
	xor	%ebx, %ebx
	mov	$16, %ecx
10:	mov	%r9d, %eax			/* each channel, from R down */
	shr	%cl, %eax
	movzbl	%al, %eax
	imul	%r10d, %eax
	imul	$41, %eax			/* / 100 ~ * 41 / 4096 */
	shr	$12, %eax
	cmp	$255, %eax
	jbe	11f
	mov	$255, %eax
11:	mov	$V_FOG, %edx
	shr	%cl, %edx
	movzbl	%dl, %edx
	sub	%eax, %edx
	imul	%r12d, %edx
	imul	$37, %edx			/* / 7 ~ * 37 / 256 */
	sar	$8, %edx
	add	%edx, %eax
	shl	%cl, %eax
	or	%eax, %ebx
	sub	$8, %ecx
	jns	10b
	mov	%ebx, (%rdi)
	add	$4, %rdi
	inc	%r13d
	cmp	$32, %r13d
	jb	9b
	inc	%r12d
	cmp	$7, %r12d
	jb	8b
	xor	%r13d, %r13d			/* sky: top colour to fog */
12:	xor	%ebx, %ebx
	mov	$16, %ecx
13:	mov	$V_SKY, %eax
	shr	%cl, %eax
	movzbl	%al, %eax
	mov	$V_FOG, %edx
	shr	%cl, %edx
	movzbl	%dl, %edx
	sub	%eax, %edx
	imul	%r13d, %edx
	imul	$33, %edx			/* / 31 ~ * 33 / 1024 */
	sar	$10, %edx
	add	%edx, %eax
	shl	%cl, %eax
	or	%eax, %ebx
	sub	$8, %ecx
	jns	13b
	mov	%ebx, (%rdi)
	add	$4, %rdi
	inc	%r13d
	cmp	$32, %r13d
	jb	12b

	lea	vzt(%rip), %rdi			/* ray steps */
	xor	%ecx, %ecx
	movss	f_one(%rip), %xmm0		/* z */
14:	movss	%xmm0, %xmm1
	mulss	f_65536(%rip), %xmm1
	cvtss2si %xmm1, %eax
	mov	%eax, (%rdi)
	movss	f_65536(%rip), %xmm1
	divss	%xmm0, %xmm1
	cvtss2si %xmm1, %eax
	mov	%eax, 4(%rdi)
	movss	%xmm0, %xmm1			/* fog band = 7 z / 600 */
	mulss	f_vfog(%rip), %xmm1
	cvttss2si %xmm1, %eax
	cmp	$6, %eax
	jbe	15f
	mov	$6, %eax
15:	shl	$5, %eax
	mov	%eax, 8(%rdi)
	add	$16, %rdi
	inc	%ecx
	movss	%xmm0, %xmm1			/* z += 0.5 + z / 50 */
	mulss	f_0_02(%rip), %xmm1
	addss	f_half(%rip), %xmm1
	addss	%xmm1, %xmm0
	comiss	f_600(%rip), %xmm0
	jb	14b
	mov	%ecx, nz(%rip)
	ret

/*
 * Dot morph: NDOTS points, as a sphere, then a torus, then the word
 * FREEBSD (3 layers of the font's pixels). All three shapes are built at
 * startup with the same number of points, so point i of one shape can
 * slide to point i of the next: p = a + (b - a) s, with s going 0 => 1
 * along a smooth curve. The sphere and torus spin; the word only sways.
 * Each point is projected with perspective and drawn as a small square,
 * brighter when nearer, keeping the brightest where points overlap.
 */
dots:
	mov	ibuf(%rip), %rdi		/* black */
	mov	width(%rip), %eax
	imul	height(%rip), %eax
	mov	%eax, %ecx
	xor	%eax, %eax
	rep stosb

	fildl	t(%rip)				/* spin: around x and y */
	fmuls	f_d1x(%rip)
	fsc	dm1
	fildl	t(%rip)
	fmuls	f_d1y(%rip)
	fsc	dm1+8
	fldz					/* sway: y only, 0.35 sin */
	fsc	dm2
	fildl	t(%rip)
	fmuls	f_d2(%rip)
	fsin
	fmuls	f_0_35(%rip)
	fsc	dm2+8

	/*
	 * Morphs: sphere => torus at 2.0-3.5 s, torus => word at 5.5-7.0 s
	 * into the scene.
	 */
	mov	t(%rip), %eax
	sub	$T_DOTS, %eax
	lea	dsph(%rip), %r13		/* from */
	lea	dtor(%rip), %r14		/* to */
	lea	dm1(%rip), %rbp			/* rotation of "to" */
	sub	$2000, %eax
	cmp	$1750, %eax
	jl	1f
	lea	dtor(%rip), %r13
	lea	dtxt(%rip), %r14
	lea	dm2(%rip), %rbp
	sub	$3500, %eax
1:	cvtsi2ss %eax, %xmm8			/* s = clamp(ms / 1500, 0, 1) */
	mulss	f_inv1500(%rip), %xmm8
	maxss	f_zero(%rip), %xmm8
	minss	f_one(%rip), %xmm8
	movss	%xmm8, %xmm0			/* smoothstep: s^2 (3 - 2 s) */
	mulss	f_two(%rip), %xmm0
	movss	f_three(%rip), %xmm1
	subss	%xmm0, %xmm1
	mulss	%xmm8, %xmm1
	mulss	%xmm1, %xmm8

	cvtsi2ssl height(%rip), %xmm15		/* focal length 0.9 h */
	mulss	f_0_9(%rip), %xmm15
	cvtsi2ssl width(%rip), %xmm14
	mulss	f_half(%rip), %xmm14
	cvtsi2ssl height(%rip), %xmm13
	mulss	f_half(%rip), %xmm13
	mov	height(%rip), %eax		/* dot size: h / 240, at least 2 */
	xor	%edx, %edx
	mov	$240, %ecx
	div	%ecx
	cmp	$2, %eax
	jae	2f
	mov	$2, %eax
2:	mov	%eax, dsz(%rip)

	xor	%r12d, %r12d
dpoint:
	mov	%r12, %rax
	shl	$4, %rax
	movss	(%r14,%rax), %xmm0		/* b = rotated "to" point */
	movss	4(%r14,%rax), %xmm1
	movss	8(%r14,%rax), %xmm2
	mov	%rbp, %rsi
	call	rotp
	movss	%xmm0, %xmm9
	movss	%xmm1, %xmm10
	movss	%xmm2, %xmm11
	mov	%r12, %rax
	shl	$4, %rax
	movss	(%r13,%rax), %xmm0		/* a = spun "from" point */
	movss	4(%r13,%rax), %xmm1
	movss	8(%r13,%rax), %xmm2
	lea	dm1(%rip), %rsi
	call	rotp
	subss	%xmm0, %xmm9			/* p = a + (b - a) s */
	mulss	%xmm8, %xmm9
	addss	%xmm9, %xmm0
	subss	%xmm1, %xmm10
	mulss	%xmm8, %xmm10
	addss	%xmm10, %xmm1
	subss	%xmm2, %xmm11
	mulss	%xmm8, %xmm11
	addss	%xmm11, %xmm2
	addss	f_3_4(%rip), %xmm2		/* 3.4 units in front of the eye */
	movss	%xmm15, %xmm3
	divss	%xmm2, %xmm3
	mulss	%xmm3, %xmm0
	addss	%xmm14, %xmm0
	mulss	%xmm3, %xmm1
	movss	%xmm13, %xmm4
	subss	%xmm1, %xmm4
	movss	f_5_2(%rip), %xmm5		/* brightness (5.2 - z) * 110 */
	subss	%xmm2, %xmm5
	mulss	f_110(%rip), %xmm5
	cvttss2si %xmm5, %ebx
	clampi	%ebx, $255
	cvtss2si %xmm0, %ecx			/* top-left of the square */
	cvtss2si %xmm4, %edx
	mov	dsz(%rip), %eax
	shr	$1, %eax
	sub	%eax, %ecx
	sub	%eax, %edx
	call	plot
	inc	%r12d
	cmp	$NDOTS, %r12d
	jb	dpoint

	call	fadelvl
	lea	dpal(%rip), %rsi
	call	lvlpal
	jmp	blit8

/*
 * Square of dsz x dsz pixels at (ecx, edx) in ibuf with colour bl,
 * clipped, keeping the brighter colour where something is already there.
 * Clobbers eax, edx, rdi, r9-r11.
 */
plot:
	mov	dsz(%rip), %r9d			/* rows */
3:	cmp	height(%rip), %edx		/* unsigned: also rejects < 0 */
	jae	6f
	mov	%edx, %edi
	imul	width(%rip), %edi
	add	ibuf(%rip), %rdi
	mov	dsz(%rip), %r10d		/* columns */
	mov	%ecx, %r11d
4:	cmp	width(%rip), %r11d
	jae	5f
	cmp	%bl, (%rdi,%r11)		/* keep the brightest */
	jae	5f
	mov	%bl, (%rdi,%r11)
5:	inc	%r11d
	dec	%r10d
	jnz	4b
6:	inc	%edx
	dec	%r9d
	jnz	3b
	ret

/*
 * 3D fleet: NSHIP delta-wing fighters in a V formation, flying through a
 * field of stars while the camera turns around them. They arrive from
 * behind during the first 3 s and jump away during the last bar.
 *
 * Each ship is 7 points and 10 triangles (kmodel, kface), drawn with flat
 * shading: one colour per triangle, brighter when it faces the light.
 * Hidden surfaces: triangles facing away from the eye are skipped (as
 * for the glenz object), and the others are sorted from far to near and
 * drawn in that order, so nearer ones cover farther ones: the "painter's
 * algorithm", simple and good enough for small separate objects.
 * Colours: kpal, 32 shades for each of 4 materials (hull, red fin, dark
 * underside, orange engine) plus a grey ramp for the stars.
 */
fleet:
	mov	ibuf(%rip), %rdi		/* black */
	mov	width(%rip), %eax
	imul	height(%rip), %eax
	mov	%eax, %ecx
	xor	%eax, %eax
	rep stosb

	mov	t(%rip), %eax			/* time in the scene */
	sub	$T_FLEET, %eax
	mov	%eax, kps(%rip)

	/*
	 * Camera, from a little above: pitch -0.3 - 0.2 sin(s / 3100);
	 * yaw 2.5 + 0.0003 s + 0.4 sin(s / 4000), s the time in the scene:
	 * from a front three-quarter view, sweeping around the fleet.
	 */
	fildl	kps(%rip)
	fmuls	f_kpw(%rip)
	fsin
	fmuls	f_m0_2(%rip)
	fsubs	f_0_3(%rip)
	fsc	km
	fildl	kps(%rip)
	fmuls	f_kyw2(%rip)
	fsin
	fmuls	f_0_4(%rip)
	fildl	kps(%rip)
	fmuls	f_kyw(%rip)
	faddp
	fadds	f_2_5(%rip)
	fsc	km+8

	/*
	 * Formation position along its flight axis (z): from -45 to 0 over
	 * the first 3 s (slowing down: -45 (1 - p)^2), then forward by
	 * 80 q^2 during the last bar (accelerating away).
	 */
	mov	kps(%rip), %eax
	cvtsi2ss %eax, %xmm0
	mulss	f_inv3000(%rip), %xmm0
	minss	f_one(%rip), %xmm0
	movss	f_one(%rip), %xmm1
	subss	%xmm0, %xmm1
	mulss	%xmm1, %xmm1
	mulss	f_m45(%rip), %xmm1
	mov	kps(%rip), %eax
	sub	$(5 * BAR_MS), %eax
	cvtsi2ss %eax, %xmm0
	mulss	f_inv1875(%rip), %xmm0
	maxss	f_zero(%rip), %xmm0
	mulss	%xmm0, %xmm0
	mulss	f_80(%rip), %xmm0
	addss	%xmm0, %xmm1
	movss	%xmm1, koff(%rip)

	cvtsi2ssl height(%rip), %xmm15		/* focal length h */
	cvtsi2ssl width(%rip), %xmm14
	mulss	f_half(%rip), %xmm14
	cvtsi2ssl height(%rip), %xmm13
	mulss	f_half(%rip), %xmm13

	/*
	 * Stars: fixed x, y in the formation's frame, z moving back at 30
	 * units per second (the fleet flies forward), wrapping every 80.
	 */
	mov	height(%rip), %eax		/* star size: h / 360, at least 1 */
	xor	%edx, %edx
	mov	$360, %ecx
	div	%ecx
	test	%eax, %eax
	jnz	1f
	inc	%eax
1:	mov	%eax, dsz(%rip)
	xor	%r12d, %r12d
kstarl:
	mov	%r12, %r13
	shl	$4, %r13
	lea	kstar(%rip), %rax
	add	%rax, %r13
	imul	$30, kps(%rip), %ecx		/* z = (z0 - 30 t) mod 80 - 40 */
	mov	8(%r13), %eax
	add	$400000, %eax
	sub	%ecx, %eax
	xor	%edx, %edx
	mov	$80000, %ecx
	div	%ecx
	sub	$40000, %edx
	cvtsi2ss %edx, %xmm2
	mulss	f_0_001(%rip), %xmm2
	movss	(%r13), %xmm0
	movss	4(%r13), %xmm1
	lea	km(%rip), %rsi
	call	rotp
	addss	f_kd(%rip), %xmm2
	comiss	f_half(%rip), %xmm2		/* behind the eye */
	jb	2f
	movss	%xmm15, %xmm3
	divss	%xmm2, %xmm3
	mulss	%xmm3, %xmm0
	addss	%xmm14, %xmm0
	mulss	%xmm3, %xmm1
	movss	%xmm13, %xmm4
	subss	%xmm1, %xmm4
	mulss	f_half(%rip), %xmm2		/* brightness 36 - z / 2 */
	movss	f_36(%rip), %xmm5
	subss	%xmm2, %xmm5
	cvttss2si %xmm5, %ebx
	clampi	%ebx, $31
	cmp	$2, %ebx
	jae	3f
	mov	$2, %ebx
3:	cvtss2si %xmm0, %ecx
	cvtss2si %xmm4, %edx
	call	plot
2:	inc	%r12d
	cmp	$NSTAR, %r12d
	jb	kstarl

	/* Ships: transform the 7 points, then queue the visible triangles. */
	movl	$0, ktn(%rip)
	xor	%r12d, %r12d
kship:
	mov	%r12, %rax
	shl	$4, %rax
	lea	kform(%rip), %rdx
	add	%rax, %rdx
	movss	(%rdx), %xmm9			/* formation place */
	movss	4(%rdx), %xmm10
	movss	8(%rdx), %xmm11
	addss	koff(%rip), %xmm11
	movss	12(%rdx), %xmm12		/* phase */
	movss	%xmm12, tmpf(%rip)		/* bob: 0.4 sin(t / 500 + phase) */
	fildl	t(%rip)
	fmuls	f_kbw(%rip)
	fadds	tmpf(%rip)
	fsin
	fmuls	f_0_4(%rip)
	fstps	tmpf(%rip)
	addss	tmpf(%rip), %xmm10
	movss	%xmm12, tmpf(%rip)		/* bank: 0.35 sin(t / 667 + phase) */
	fildl	t(%rip)
	fmuls	f_krw(%rip)
	fadds	tmpf(%rip)
	fsin
	fmuls	f_0_35(%rip)
	fsc	kroll

	xor	%r13d, %r13d
kvert:
	mov	%r13, %rax
	shl	$4, %rax
	lea	kmodel(%rip), %rdx
	movss	(%rdx,%rax), %xmm6		/* x, y, z of the model */
	movss	4(%rdx,%rax), %xmm7
	movss	8(%rdx,%rax), %xmm2
	movss	%xmm6, %xmm0			/* bank (roll around z): */
	mulss	kroll(%rip), %xmm0		/* x' = x cos - y sin */
	movss	%xmm7, %xmm1
	mulss	kroll+4(%rip), %xmm1
	subss	%xmm1, %xmm0
	mulss	kroll+4(%rip), %xmm6		/* y' = x sin + y cos */
	mulss	kroll(%rip), %xmm7
	addss	%xmm6, %xmm7
	movss	%xmm7, %xmm1
	addss	%xmm9, %xmm0			/* to its place */
	addss	%xmm10, %xmm1
	addss	%xmm11, %xmm2
	lea	km(%rip), %rsi			/* camera */
	call	rotp
	addss	f_kd(%rip), %xmm2
	mov	%r13, %rax
	shl	$4, %rax
	lea	kv(%rip), %rdx
	movss	%xmm0, (%rdx,%rax)
	movss	%xmm1, 4(%rdx,%rax)
	movss	%xmm2, 8(%rdx,%rax)
	movl	$0, 12(%rdx,%rax)
	movss	%xmm2, %xmm3			/* project (z checked later) */
	maxss	f_half(%rip), %xmm3
	movss	%xmm15, %xmm4
	divss	%xmm3, %xmm4
	mulss	%xmm4, %xmm0
	addss	%xmm14, %xmm0
	mulss	%xmm4, %xmm1
	movss	%xmm13, %xmm5
	subss	%xmm1, %xmm5
	lea	kp(%rip), %rdx
	movss	%xmm0, (%rdx,%rax)
	movss	%xmm5, 4(%rdx,%rax)
	inc	%r13d
	cmp	$7, %r13d
	jb	kvert

	xor	%r13d, %r13d
kface1:
	lea	kface(%rip), %rdx
	movzbl	(%rdx,%r13,4), %r8d
	movzbl	1(%rdx,%r13,4), %r9d
	movzbl	2(%rdx,%r13,4), %r10d
	movzbl	3(%rdx,%r13,4), %r11d		/* material */
	shl	$4, %r8
	shl	$4, %r9
	shl	$4, %r10
	lea	kv(%rip), %rdx
	movups	(%rdx,%r8), %xmm0		/* A */
	movups	(%rdx,%r9), %xmm1
	movups	(%rdx,%r10), %xmm2
	movss	f_half(%rip), %xmm3		/* any point behind the eye: */
	comiss	8(%rdx,%r8), %xmm3		/* skip the triangle */
	jae	knext
	comiss	8(%rdx,%r9), %xmm3
	jae	knext
	comiss	8(%rdx,%r10), %xmm3
	jae	knext
	movss	8(%rdx,%r8), %xmm8		/* depth: sum of the 3 z */
	addss	8(%rdx,%r9), %xmm8
	addss	8(%rdx,%r10), %xmm8
	subps	%xmm0, %xmm1			/* n = (B - A) x (C - A) */
	subps	%xmm0, %xmm2
	movaps	%xmm1, %xmm3
	shufps	$0xc9, %xmm3, %xmm3
	movaps	%xmm2, %xmm4
	shufps	$0xd2, %xmm4, %xmm4
	mulps	%xmm4, %xmm3
	movaps	%xmm1, %xmm5
	shufps	$0xd2, %xmm5, %xmm5
	movaps	%xmm2, %xmm6
	shufps	$0xc9, %xmm6, %xmm6
	mulps	%xmm6, %xmm5
	subps	%xmm5, %xmm3
	movaps	%xmm3, %xmm4
	dpps	$0x71, %xmm0, %xmm4		/* facing away: n . A >= 0 */
	xorps	%xmm5, %xmm5
	comiss	%xmm5, %xmm4
	jae	knext
	movaps	%xmm3, %xmm6			/* light 3 + 28 max(0, n.L / |n|) */
	dpps	$0x71, %xmm3, %xmm6
	sqrtss	%xmm6, %xmm6
	movaps	%xmm3, %xmm7
	dpps	$0x71, v_gl(%rip), %xmm7
	divss	%xmm6, %xmm7
	maxss	%xmm5, %xmm7
	mulss	f_28(%rip), %xmm7
	cvttss2si %xmm7, %eax
	add	$3, %eax
	shl	$5, %r11d			/* colour = material * 32 + light */
	or	%r11d, %eax
	mov	ktn(%rip), %ecx			/* queue: depth, 3 points, colour */
	shl	$5, %rcx
	lea	ktri(%rip), %rdi
	add	%rcx, %rdi
	movss	%xmm8, (%rdi)
	lea	kp(%rip), %rdx
	mov	(%rdx,%r8), %rcx
	mov	%rcx, 4(%rdi)
	mov	(%rdx,%r9), %rcx
	mov	%rcx, 12(%rdi)
	mov	(%rdx,%r10), %rcx
	mov	%rcx, 20(%rdi)
	mov	%eax, 28(%rdi)
	incl	ktn(%rip)
knext:
	inc	%r13d
	cmp	$10, %r13d
	jb	kface1
	inc	%r12d
	cmp	$NSHIP, %r12d
	jb	kship

	/* Sort far to near (insertion sort, the list is short). */
	lea	ktri(%rip), %rsi
	mov	$1, %ecx
1:	cmp	ktn(%rip), %ecx
	jae	4f
	mov	%rcx, %rax
	shl	$5, %rax
	movups	(%rsi,%rax), %xmm0		/* key */
	movups	16(%rsi,%rax), %xmm1
	mov	%ecx, %edx			/* j + 1 */
2:	test	%edx, %edx
	jz	3f
	mov	%rdx, %rax
	shl	$5, %rax
	movss	-32(%rsi,%rax), %xmm2		/* depth of j */
	comiss	%xmm0, %xmm2			/* farther than the key: stop */
	jae	3f
	movups	-32(%rsi,%rax), %xmm2		/* move j up one place */
	movups	-16(%rsi,%rax), %xmm3
	movups	%xmm2, (%rsi,%rax)
	movups	%xmm3, 16(%rsi,%rax)
	dec	%edx
	jmp	2b
3:	mov	%rdx, %rax
	shl	$5, %rax
	movups	%xmm0, (%rsi,%rax)
	movups	%xmm1, 16(%rsi,%rax)
	inc	%ecx
	jmp	1b
4:
	xor	%r14d, %r14d			/* draw them, stored */
	xor	%r12d, %r12d
5:	cmp	ktn(%rip), %r12d
	jae	6f
	mov	%r12, %rax
	shl	$5, %rax
	lea	ktri(%rip), %rdx
	add	%rax, %rdx
	movss	4(%rdx), %xmm0
	movss	8(%rdx), %xmm1
	movss	12(%rdx), %xmm2
	movss	16(%rdx), %xmm3
	movss	20(%rdx), %xmm4
	movss	24(%rdx), %xmm5
	mov	28(%rdx), %r15d
	call	tri
	inc	%r12d
	jmp	5b
6:
	call	fadelvl
	lea	kpal(%rip), %rsi
	call	lvlpal
	jmp	blit8

/* Fleet startup: random stars and the palette kpal. */
mkfleet:
	lea	kstar(%rip), %rdi
	mov	$12345, %r8d
	xor	%ecx, %ecx
1:	imul	$1103515245, %r8d, %r8d		/* x, y: -30 .. 30 */
	add	$12345, %r8d
	mov	%r8d, %eax
	shr	$8, %eax
	cvtsi2ss %eax, %xmm0
	mulss	f_star(%rip), %xmm0
	subss	f_30(%rip), %xmm0
	movss	%xmm0, (%rdi)
	imul	$1103515245, %r8d, %r8d
	add	$12345, %r8d
	mov	%r8d, %eax
	shr	$8, %eax
	cvtsi2ss %eax, %xmm0
	mulss	f_star(%rip), %xmm0
	subss	f_30(%rip), %xmm0
	movss	%xmm0, 4(%rdi)
	imul	$1103515245, %r8d, %r8d		/* z0: 0 .. 79999 thousandths */
	add	$12345, %r8d
	mov	%r8d, %eax
	shr	$8, %eax
	xor	%edx, %edx
	mov	$80000, %r9d
	div	%r9d
	mov	%edx, 8(%rdi)
	add	$16, %rdi
	inc	%ecx
	cmp	$NSTAR, %ecx
	jb	1b

	lea	kpal(%rip), %rdi		/* 0-31: grey ramp for the stars */
	xor	%ecx, %ecx
2:	mov	%ecx, %eax
	shl	$3, %eax
	imul	$0x010101, %eax, %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$32, %ecx
	jb	2b
3:	mov	%ecx, %eax			/* 32-159: material m = i / 32, */
	shr	$5, %eax			/* light l = i % 32: */
	lea	v_kmat(%rip), %rdx		/* colour * (l + 4) / 35 */
	mov	-4(%rdx,%rax,4), %r8d
	mov	%ecx, %r9d
	and	$31, %r9d
	add	$4, %r9d
	xor	%ebx, %ebx
	push	%rcx
	mov	$16, %ecx
4:	mov	%r8d, %eax
	shr	%cl, %eax
	movzbl	%al, %eax
	imul	%r9d, %eax
	imul	$1872, %eax			/* / 35 ~ * 1872 / 65536 */
	shr	$16, %eax
	shl	%cl, %eax
	or	%eax, %ebx
	sub	$8, %ecx
	jns	4b
	pop	%rcx
	mov	%ebx, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$160, %ecx
	jb	3b
	ret

/*
 * Build the 3 dot shapes (x, y, z, 0 per point):
 *   sphere: a "Fibonacci" sphere, points on a spiral at equal height
 *           steps, turning by the golden angle (2.39996 rad) each time,
 *           which spreads them evenly
 *   torus:  64 rings around the main circle, 32 points around each ring
 *   word:   the set pixels of "FREEBSD" in the scroller font, repeated in
 *           3 layers 0.07 apart in depth
 */
mkdots:
	lea	dsph(%rip), %rdi
	xor	%ecx, %ecx
1:	mov	%ecx, tmp(%rip)
	lea	1(%rcx,%rcx), %eax		/* y = 1 - (2i + 1) / N */
	cvtsi2ss %eax, %xmm1
	mulss	f_invnd(%rip), %xmm1
	movss	f_one(%rip), %xmm0
	subss	%xmm1, %xmm0
	movss	%xmm0, %xmm2			/* r = sqrt(1 - y^2) */
	mulss	%xmm2, %xmm2
	movss	f_one(%rip), %xmm3
	subss	%xmm2, %xmm3
	sqrtss	%xmm3, %xmm3
	fildl	tmp(%rip)
	fmuls	f_gold(%rip)
	fsc	dtmp
	movss	dtmp(%rip), %xmm4		/* x = r cos, z = r sin */
	mulss	%xmm3, %xmm4
	movss	dtmp+4(%rip), %xmm5
	mulss	%xmm3, %xmm5
	mulss	f_1_2(%rip), %xmm4
	mulss	f_1_2(%rip), %xmm0
	mulss	f_1_2(%rip), %xmm5
	movss	%xmm4, (%rdi)
	movss	%xmm0, 4(%rdi)
	movss	%xmm5, 8(%rdi)
	add	$16, %rdi
	inc	%ecx
	cmp	$NDOTS, %ecx
	jb	1b

	lea	dtor(%rip), %rdi		/* torus: R = 1, r = 0.4 */
	xor	%ecx, %ecx
2:	mov	%ecx, %eax
	and	$63, %eax
	mov	%eax, tmp(%rip)
	fildl	tmp(%rip)
	fmuls	f_2pi64(%rip)
	fsc	dtmp				/* around the main circle */
	mov	%ecx, %eax
	shr	$6, %eax
	mov	%eax, tmp(%rip)
	fildl	tmp(%rip)
	fmuls	f_2pi32(%rip)
	fsc	dtmp+8				/* around the ring */
	movss	dtmp+8(%rip), %xmm0		/* d = 1 + 0.4 cos v */
	mulss	f_0_4(%rip), %xmm0
	addss	f_one(%rip), %xmm0
	movss	dtmp(%rip), %xmm1
	mulss	%xmm0, %xmm1
	movss	%xmm1, (%rdi)			/* x = d cos u */
	movss	dtmp+12(%rip), %xmm1
	mulss	f_0_4(%rip), %xmm1
	movss	%xmm1, 4(%rdi)			/* y = 0.4 sin v */
	mulss	dtmp+4(%rip), %xmm0
	movss	%xmm0, 8(%rdi)			/* z = d sin u */
	add	$16, %rdi
	inc	%ecx
	cmp	$NDOTS, %ecx
	jb	2b

	/* Word: list the set pixels (column, row) of the 7 letters. */
	lea	wpix(%rip), %rdi
	xor	%r8d, %r8d			/* letter */
3:	lea	s_free(%rip), %rax
	movzbl	(%rax,%r8), %eax
	sub	$32, %eax
	shl	$6, %eax
	lea	font(%rip), %rsi
	add	%rax, %rsi
	xor	%r9d, %r9d			/* row */
4:	movzwl	(%rsi,%r9,2), %eax
	xor	%r10d, %r10d			/* column */
5:	mov	$15, %ecx
	sub	%r10d, %ecx
	bt	%ecx, %eax
	jnc	6f
	mov	%r8d, %edx			/* x = letter * 16 + column */
	shl	$4, %edx
	add	%r10d, %edx
	mov	%dx, (%rdi)
	mov	%r9w, 2(%rdi)
	add	$4, %rdi
6:	inc	%r10d
	cmp	$16, %r10d
	jb	5b
	inc	%r9d
	cmp	$32, %r9d
	jb	4b
	inc	%r8d
	cmp	$7, %r8d
	jb	3b
	lea	wpix(%rip), %rax
	sub	%rax, %rdi
	shr	$2, %rdi
	mov	%edi, %r8d			/* number of pixels */

	lea	dtxt(%rip), %rdi
	xor	%ecx, %ecx
7:	mov	%ecx, %eax			/* pixel i mod n, layer i / n */
	xor	%edx, %edx
	div	%r8d
	lea	wpix(%rip), %rsi
	movswl	(%rsi,%rdx,4), %r9d
	movswl	2(%rsi,%rdx,4), %r10d
	sub	$56, %r9d			/* centre: 7 letters * 16 / 2 */
	cvtsi2ss %r9d, %xmm0
	addss	f_half(%rip), %xmm0
	mulss	f_inv38(%rip), %xmm0
	mov	$16, %edx			/* rows 0-31, y up */
	sub	%r10d, %edx
	cvtsi2ss %edx, %xmm1
	subss	f_half(%rip), %xmm1
	mulss	f_inv38(%rip), %xmm1
	cvtsi2ss %eax, %xmm2
	subss	f_one(%rip), %xmm2
	mulss	f_0_07(%rip), %xmm2
	movss	%xmm0, (%rdi)
	movss	%xmm1, 4(%rdi)
	movss	%xmm2, 8(%rdi)
	add	$16, %rdi
	inc	%ecx
	cmp	$NDOTS, %ecx
	jb	7b

	lea	dpal(%rip), %rdi		/* dpal: blue to white */
	xor	%ecx, %ecx
8:	mov	%ecx, %eax			/* R = b^2 / 256 */
	imul	%ecx, %eax
	shr	$8, %eax
	shl	$16, %eax
	lea	255(%rcx), %edx			/* G = b (b + 255) / 512 */
	imul	%ecx, %edx
	shr	$9, %edx
	shl	$8, %edx
	or	%edx, %eax
	or	%ecx, %eax			/* B = b */
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$256, %ecx
	jb	8b
	ret

/*
 * Fire. A grid of heat values, one per k x k block of pixels (k = h / 270)
 * with 2 hidden rows at the bottom. At each step, every cell takes the
 * average of 4 cells below it, minus a random 0 to 7: heat rises and
 * cools down unevenly, which makes the flames flicker. The
 * hidden rows get random hot spots (the fuel) and the cells under the
 * letters of the message are kept at full heat, so the letters burn.
 * The fuel stops after 2 bars: only the letters keep burning.
 * Steps run at 62.5 per second whatever the frame rate: each frame runs
 * the steps needed to catch up with t, from a fixed random seed, so a
 * given t always gives the same picture.
 */
fire:
	mov	height(%rip), %eax		/* k = max(1, h / 270) */
	xor	%edx, %edx
	mov	$270, %ecx
	div	%ecx
	test	%eax, %eax
	jnz	1f
	inc	%eax
1:	mov	%eax, fk(%rip)
	mov	%eax, %ecx
	mov	width(%rip), %eax
	xor	%edx, %edx
	div	%ecx
	mov	%eax, fw(%rip)
	mov	height(%rip), %eax
	xor	%edx, %edx
	div	%ecx
	add	$2, %eax
	mov	%eax, fh(%rip)

	mov	t(%rip), %eax			/* steps due: (t - T_FIRE) / 16 */
	sub	$T_FIRE, %eax
	shr	$4, %eax
	inc	%eax
	mov	%eax, ftarget(%rip)
	cmpl	$0, finit(%rip)			/* first frame, or t went back */
	je	2f
	cmp	fsteps(%rip), %eax
	jae	3f
2:	movl	$1, finit(%rip)
	movl	$0, fsteps(%rip)
	movl	$12345, fseed(%rip)
	mov	fbufp(%rip), %rdi
	mov	fw(%rip), %ecx
	imul	fh(%rip), %ecx
	xor	%eax, %eax
	rep stosb
3:	mov	fsteps(%rip), %eax
	cmp	ftarget(%rip), %eax
	jae	4f
	call	firestep
	incl	fsteps(%rip)
	jmp	3b
4:
	/*
	 * Picture rectangle and palette: normally the whole screen and fpal.
	 * At the end, like an old CRT television switched off:
	 *   T_OFF + 0 .. 500 ms: the picture is squeezed into a horizontal
	 *     line, height h (1 - p)^2, while it turns white (level 32 => 63)
	 *   500 .. 900 ms: the white line shrinks to a dot, width w (1 - p)^2
	 *   900 ms .. the end: the dot fades from white to black
	 */
	mov	width(%rip), %eax
	mov	%eax, fbw(%rip)
	mov	height(%rip), %eax
	mov	%eax, fbh(%rip)
	xor	%edx, %edx			/* line thickness: h / 216, */
	mov	$216, %ecx			/* at least 2 */
	div	%ecx
	cmp	$2, %eax
	jae	1f
	mov	$2, %eax
1:	mov	%eax, fth(%rip)
	mov	t(%rip), %eax
	sub	$T_OFF, %eax
	jl	fnormal
	cmp	$500, %eax
	jae	fline
	mov	%eax, %r12d			/* level 32 + 31 p */
	imul	$31, %r12d, %eax
	xor	%edx, %edx
	mov	$500, %ecx
	div	%ecx
	mov	$500, %ecx			/* height h (500 - ms)^2 / 500^2 */
	sub	%r12d, %ecx
	lea	32(%rax), %r12d
	imul	%rcx, %rcx
	mov	height(%rip), %eax
	imul	%rcx, %rax
	xor	%edx, %edx
	mov	$250000, %ecx
	div	%rcx
	cmp	fth(%rip), %eax
	jae	2f
	mov	fth(%rip), %eax
2:	mov	%eax, fbh(%rip)
	lea	fpal(%rip), %rsi
	call	lvlpal
	jmp	fdraw
fline:
	cmp	$900, %eax
	jae	fdot
	mov	$900, %ecx			/* width w (900 - ms)^2 / 400^2 */
	sub	%eax, %ecx
	imul	%rcx, %rcx
	mov	width(%rip), %eax
	imul	%rcx, %rax
	xor	%edx, %edx
	mov	$160000, %ecx
	div	%rcx
	cmp	fth(%rip), %eax
	jae	3f
	mov	fth(%rip), %eax
3:	mov	%eax, fbw(%rip)
	mov	fth(%rip), %eax
	mov	%eax, fbh(%rip)
	mov	$255, %eax			/* all white */
	jmp	fgrey
fdot:
	mov	fth(%rip), %ecx			/* a dot of 3 x 3 line widths */
	lea	(%rcx,%rcx,2), %ecx
	mov	%ecx, fbw(%rip)
	mov	%ecx, fbh(%rip)
	mov	$(DURATION_MS - T_OFF), %ecx	/* grey 255 => 0 */
	sub	%eax, %ecx
	jns	4f
	xor	%ecx, %ecx
4:	imul	$255, %ecx, %eax
	xor	%edx, %edx
	mov	$(DURATION_MS - T_OFF - 900), %ecx
	div	%ecx
	cmp	$255, %eax
	jbe	fgrey
	mov	$255, %eax
fgrey:
	imul	$0x010101, %eax, %eax		/* every colour = that grey */
	lea	curpal(%rip), %rdi
	mov	$256, %ecx
	rep stosl
	jmp	fdraw
fnormal:
	call	fadelvl
	lea	fpal(%rip), %rsi
	call	lvlpal

	/*
	 * Draw: the fire grid (fw x (fh - 2) cells) scaled to the
	 * rectangle fbw x fbh centred on the screen, black around it. The
	 * cell under a pixel is found with 16.16 fixed-point steps, du and
	 * dv cells per pixel (1 / k when the rectangle is the screen).
	 */
fdraw:
	mov	width(%rip), %r10d		/* r10d .. r11d: columns */
	sub	fbw(%rip), %r10d
	shr	$1, %r10d
	mov	%r10d, %r11d
	add	fbw(%rip), %r11d
	mov	height(%rip), %r15d		/* r15d: first row */
	sub	fbh(%rip), %r15d
	shr	$1, %r15d
	mov	fw(%rip), %eax			/* r13d = du */
	shl	$16, %eax
	xor	%edx, %edx
	divl	fbw(%rip)
	mov	%eax, %r13d
	mov	fh(%rip), %eax			/* r14d = dv */
	sub	$2, %eax
	shl	$16, %eax
	xor	%edx, %edx
	divl	fbh(%rip)
	mov	%eax, %r14d
	lea	curpal(%rip), %r8
	mov	dst(%rip), %rdi
	mov	width(%rip), %ebx
	xor	%r12d, %r12d			/* screen row */
frow:
	xor	%ecx, %ecx
	mov	%r12d, %eax
	sub	%r15d, %eax
	cmp	fbh(%rip), %eax			/* unsigned: also above it */
	jae	3f
	imul	%r14d, %eax			/* fire row */
	shr	$16, %eax
	imul	fw(%rip), %eax
	mov	fbufp(%rip), %rsi
	add	%rax, %rsi
	jmp	2f
1:	movl	$0, (%rdi,%rcx,4)		/* black left of the picture */
	inc	%ecx
2:	cmp	%r10d, %ecx
	jb	1b
	xor	%r9d, %r9d			/* u */
5:	cmp	%r11d, %ecx
	jae	3f
	mov	%r9d, %eax
	shr	$16, %eax
	movzbl	(%rsi,%rax), %eax
	test	%eax, %eax			/* no heat: let the old scene */
	jnz	6f				/* show during the transition */
	cmpl	$0, mskip(%rip)
	jne	7f
6:	mov	(%r8,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
7:	add	%r13d, %r9d
	inc	%ecx
	jmp	5b
4:	movl	$0, (%rdi,%rcx,4)		/* black right of it */
	inc	%ecx
3:	cmp	%ebx, %ecx
	jb	4b
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	add	%rax, %rdi
	inc	%r12d
	cmp	height(%rip), %r12d
	jb	frow
	ret

/* One fire step, see fire. */
firestep:
	mov	fseed(%rip), %r11d
	mov	fbufp(%rip), %rdi
	mov	fw(%rip), %ebx
	mov	fh(%rip), %r12d
	sub	$2, %r12d			/* rows that rise */
1:	lea	(%rdi,%rbx), %rsi		/* the row below */
	lea	(%rsi,%rbx), %r8		/* two rows below */
	mov	$1, %ecx
2:	movzbl	-1(%rsi,%rcx), %eax		/* (3 below + 1 further) / 4 */
	movzbl	(%rsi,%rcx), %edx
	add	%edx, %eax
	movzbl	1(%rsi,%rcx), %edx
	add	%edx, %eax
	movzbl	(%r8,%rcx), %edx
	add	%edx, %eax
	shr	$2, %eax
	imul	$1103515245, %r11d, %r11d	/* cooling: random 0 .. 7 */
	add	$12345, %r11d
	mov	%r11d, %edx
	shr	$29, %edx
	sub	%edx, %eax
	jns	3f
	xor	%eax, %eax
3:	mov	%al, (%rdi,%rcx)
	inc	%ecx
	lea	-1(%rbx), %edx
	cmp	%edx, %ecx
	jb	2b
	add	%rbx, %rdi
	dec	%r12d
	jnz	1b
	mov	%r11d, fseed(%rip)

	/* rdi = the 2 hidden rows: random 0 or 255 for the first 2 bars */
	xor	%r9d, %r9d
	mov	fsteps(%rip), %eax
	shl	$4, %eax
	cmp	$(2 * BAR_MS), %eax
	jae	4f
	mov	$255, %r9d
4:	lea	(%rbx,%rbx), %ecx
5:	imul	$1103515245, fseed(%rip), %eax	/* same generator as the hat */
	add	$12345, %eax
	mov	%eax, fseed(%rip)
	sar	$31, %eax			/* top bit: 0 or -1 */
	and	%r9d, %eax
	mov	%al, (%rdi)
	inc	%rdi
	dec	%ecx
	jnz	5b

	mov	fh(%rip), %edx			/* burning letters */
	shr	$1, %edx
	sub	$72, %edx
	lea	s_pow(%rip), %rsi
	mov	$9, %ecx
	call	fireline
	mov	fh(%rip), %edx
	shr	$1, %edx
	add	$4, %edx
	lea	s_srv(%rip), %rsi
	mov	$8, %ecx
	jmp	fireline

/*
 * Set to full heat the cells under the ecx letters at rsi, centred, top
 * cell row edx, each font pixel covering 2 x 2 cells.
 */
fireline:
	mov	fw(%rip), %ebx
	mov	%ecx, %eax
	shl	$5, %eax
	mov	%ebx, %r8d
	sub	%eax, %r8d
	shr	$1, %r8d			/* first cell column */
	imul	%ebx, %edx
	mov	fbufp(%rip), %rdi
	add	%rdx, %rdi
	add	%r8, %rdi
1:	movzbl	(%rsi), %eax
	sub	$32, %eax
	shl	$6, %eax
	lea	font(%rip), %r9
	add	%rax, %r9
	mov	%rdi, %r10
	xor	%r11d, %r11d			/* font row */
2:	movzwl	(%r9,%r11,2), %eax
	xor	%edx, %edx			/* font column */
3:	test	$0x8000, %eax
	jz	4f
	lea	(%r10,%rdx,2), %r12
	movw	$0xffff, (%r12)
	movw	$0xffff, (%r12,%rbx)
4:	shl	$1, %eax
	inc	%edx
	cmp	$16, %edx
	jb	3b
	lea	(%r10,%rbx,2), %r10
	inc	%r11d
	cmp	$32, %r11d
	jb	2b
	add	$32, %rdi
	inc	%rsi
	dec	%ecx
	jnz	1b
	ret

/* Startup for the later scenes: buffers, maps, shapes and palettes. */
mkscenes:
	mov	width(%rip), %esi		/* ibuf, then the fire grid: */
	mov	height(%rip), %eax		/* w x (h + 4) bytes each */
	add	$4, %eax
	imul	%eax, %esi
	mov	%esi, tmp(%rip)
	add	%esi, %esi
	xor	%edi, %edi
	mov	$PROT_RW, %edx
	mov	$MAP_ANON_PRIVATE, %r10d
	mov	$-1, %r8d
	xor	%r9d, %r9d
	mov	$SYS_mmap, %eax
	try	19
	mov	%rax, ibuf(%rip)
	mov	tmp(%rip), %edx
	add	%rdx, %rax
	mov	%rax, fbufp(%rip)
	call	mkvoxel
	call	mkdots
	call	mkfleet

	/* gpal 0-127: front colour * light, mixed 5/8 front + 3/8 back */
	lea	gpal(%rip), %rdi
	xor	%r12d, %r12d
1:	mov	%r12d, %eax
	and	$3, %eax
	lea	v_gback(%rip), %rdx
	mov	(%rdx,%rax,4), %r8d
	mov	%r12d, %eax
	shr	$6, %eax
	lea	v_gfront(%rip), %rdx
	mov	(%rdx,%rax,4), %r9d
	mov	%r12d, %r10d			/* light 6 .. 21 of 21 */
	shr	$2, %r10d
	and	$15, %r10d
	add	$6, %r10d
	xor	%ebx, %ebx
	mov	$16, %ecx
2:	mov	%r9d, %eax
	shr	%cl, %eax
	movzbl	%al, %eax
	imul	%r10d, %eax
	imul	$3121, %eax			/* / 21 ~ * 3121 / 65536 */
	shr	$16, %eax
	imul	$5, %eax
	mov	%r8d, %edx
	shr	%cl, %edx
	movzbl	%dl, %edx
	imul	$3, %edx
	add	%edx, %eax
	shr	$3, %eax
	shl	%cl, %eax
	or	%eax, %ebx
	sub	$8, %ecx
	jns	2b
	mov	%ebx, (%rdi,%r12,4)
	inc	%r12d
	cmp	$128, %r12d
	jb	1b
3:	lea	-128(%r12), %eax		/* 128-255: background, purple */
	mov	%eax, %edx			/* (g / 4, g / 8, 30 + g / 2) */
	shr	$2, %edx
	shl	$16, %edx
	mov	%eax, %ecx
	shr	$3, %ecx
	shl	$8, %ecx
	or	%ecx, %edx
	shr	$1, %eax
	add	$30, %eax
	or	%eax, %edx
	mov	%edx, (%rdi,%r12,4)
	inc	%r12d
	cmp	$256, %r12d
	jb	3b

	lea	fpal(%rip), %rdi		/* fpal: black, red, yellow, white */
	xor	%ecx, %ecx
4:	lea	(%rcx,%rcx,2), %eax		/* R = 3i */
	clampi	%eax, $255
	shl	$16, %eax
	lea	-85(%rcx), %edx			/* G = 3 (i - 85) */
	imul	$3, %edx
	clampi	%edx, $255
	shl	$8, %edx
	or	%edx, %eax
	lea	-232(%rcx), %edx		/* B = 11 (i - 232): white only */
	imul	$11, %edx			/* for the letters (255) */
	clampi	%edx, $255
	or	%edx, %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$256, %ecx
	jb	4b
	ret

/*
 * Child process: techno synthesizer. Never returns.
 *
 * The song is a 4-bar loop of 16 steps per bar at 128 BPM, over Am F C G
 * or Dm Bb F C. The song table gives, per bar, the chord sequence and
 * which instruments play, so the music changes with the scenes. A beat
 * is 4 steps; the position in the beat (step % 4) picks the instruments:
 *   0: kick  = sine starting at 180 Hz, pitch falls to 55 Hz, then rings
 *              with an exponential decay through position 1 (~200 ms)
 *   2-3: bass = saw + sine sub, two octaves below the chord root,
 *              plucked envelope, octave up on position 3 (off-beat bass)
 *   2: hat   = short burst of noise on the off-beat
 *   all: lead = quiet square arpeggio, one octave above the chord
 * Kick + bass go through a soft clipper (saturation), which adds the
 * harmonics that make low notes audible, then the hat and lead are added.
 * Oscillators are 32-bit phase accumulators: phase += inc each sample,
 * the top bit gives the square wave, the top 8 bits index sintab, and the
 * phase itself read as a signed number is a sawtooth.
 * The kick state lives in memory (kinc, kphase, kamp) because it spans
 * several steps and syscalls zero r8-r10 on return.
 * If /dev/dsp cannot be opened the child just exits and the demo is silent.
 */
music:
#ifdef DUMP_AUDIO
	/* Test build: write raw samples to a file instead of /dev/dsp. */
	lea	dumpfile(%rip), %rdi
	mov	$(O_WRONLY | O_CREAT | O_TRUNC), %esi
	mov	$0644, %edx
	mov	$SYS_open, %eax
	try	20
	mov	%eax, fd(%rip)
#else
	lea	dsp(%rip), %rdi
	mov	$O_WRONLY, %esi
	mov	$SYS_open, %eax
	try	20
	mov	%eax, fd(%rip)			/* child's own copy of fd */
	drm	SNDCTL_DSP_SETFMT, fmt, 21
	drm	SNDCTL_DSP_CHANNELS, chans, 22
	drm	SNDCTL_DSP_SPEED, rate, 23
#endif

	movl	$(1 << 30), mgain(%rip)	/* fade-out gain: 1.0 */
	xor	%r13d, %r13d			/* step number */
	xor	%r14d, %r14d			/* lead phase */
	xor	%r15d, %r15d			/* bass phase */
mstep:
	cmp	$NSTEPS, %r13d
	jae	mdone
	lea	sintab(%rip), %rsi		/* write() below reuses rsi */
	mov	%r13d, %eax			/* this bar's instruments */
	shr	$4, %eax
	lea	song(%rip), %rdx
	movzbl	(%rdx,%rax), %edx
	mov	%edx, mflags(%rip)
	and	$3, %eax			/* rbx = chords[bar % 4] */
	shl	$4, %eax
	lea	chords(%rip), %rbx
	test	$M_CHB, %edx
	jz	1f
	lea	chordsb(%rip), %rbx
1:	add	%rax, %rbx
	mov	%r13d, %eax
	and	$3, %eax
	mov	(%rbx,%rax,4), %r8d		/* lead inc, one octave up */
	shl	$1, %r8d
	mov	(%rbx), %r9d			/* bass inc, two octaves down */
	shr	$2, %r9d
	mov	%r13d, %ebp			/* ebp = position in the beat */
	and	$3, %ebp
	cmp	$3, %ebp
	jne	1f
	shl	$1, %r9d			/* last 16th: bass octave jump */
1:
	test	%ebp, %ebp			/* on the beat: restart the kick */
	jnz	2f
	testb	$M_KICK, mflags(%rip)
	jz	2f
	movl	$KICK_INC, kinc(%rip)
	movl	$0, kphase(%rip)
	movl	$KICK_AMP, kamp(%rip)
2:
	mov	kinc(%rip), %r10d
	mov	kphase(%rip), %r11d
	mov	kamp(%rip), %r12d

	lea	abuf(%rip), %rdi
	mov	$STEP_LEN, %ecx			/* countdown, also the envelope */
msample:
	/* Kick, every sample: its tail spans the following step. */
	add	%r10d, %r11d
	mov	%r11d, %edx
	shr	$24, %edx
	movzbl	(%rsi,%rdx), %edx
	sub	$128, %edx			/* sine, -127..127 */
	mov	%r12d, %eax
	shr	$16, %eax			/* amplitude, 368 => 0 */
	imul	%edx, %eax			/* peak about +/- 46700 */
	mov	%eax, %ebx			/* ebx = low end (kick + bass) */
	mov	%r12d, %eax			/* amp *= 1 - 1/4096: -12 dB/step */
	shr	$12, %eax
	sub	%eax, %r12d
	cmp	$KICK_MIN, %r10d
	jbe	1f
	mov	%r10d, %eax			/* pitch *= 1 - 1/1024 */
	shr	$10, %eax
	sub	%eax, %r10d
1:
	testb	$M_BASS, mflags(%rip)
	jz	msat
	cmp	$2, %ebp			/* bass: positions 2 and 3 */
	jb	msat
	add	%r9d, %r15d
	mov	%r15d, %eax			/* saw: phase as signed, +/- 4096 */
	sar	$19, %eax
	mov	%r15d, %edx			/* sub: sine, +/- 4064 */
	shr	$24, %edx
	movzbl	(%rsi,%rdx), %edx
	sub	$128, %edx
	shl	$5, %edx
	add	%edx, %eax
	imul	%ecx, %eax			/* envelope: ecx = STEP_LEN => 0 */
	sar	$11, %eax			/* peak about +/- 22400 */
	add	%eax, %ebx

msat:
	/*
	 * Soft clip x = ebx: clamp to +/-32767, then
	 * y = (3x - x^3 / 2^30) / 2, a smooth curve that bends loud samples
	 * toward +/-32768 instead of cutting them flat. Then scale by 3/4 to
	 * leave room for the hat and lead.
	 */
	cmp	$32767, %ebx
	jle	1f
	mov	$32767, %ebx
1:	cmp	$-32767, %ebx
	jge	2f
	mov	$-32767, %ebx
2:	movslq	%ebx, %rax
	mov	%rax, %rdx
	imul	%rdx, %rdx			/* x^2 */
	imul	%rax, %rdx			/* x^3, fits in 64 bits */
	sar	$30, %rdx
	lea	(%rax,%rax,2), %rax		/* 3x */
	sub	%rdx, %rax
	sar	$1, %rax			/* +/- 32768 */
	lea	(%rax,%rax,2), %rax
	sar	$2, %rax			/* * 3/4: +/- 24576 */
	mov	%eax, %ebx

	testb	$M_LEAD, mflags(%rip)
	jz	mhat
	add	%r8d, %r14d			/* lead: +/- ecx/4 */
	mov	%r14d, %edx
	sar	$31, %edx			/* 0 or -1 from the top bit */
	mov	%ecx, %eax
	shr	$2, %eax
	xor	%edx, %eax
	sub	%edx, %eax			/* negate when edx = -1 */
	add	%eax, %ebx

mhat:
	testb	$M_HAT16, mflags(%rip)		/* hat: every 16th, */
	jnz	3f
	testb	$M_HAT, mflags(%rip)		/* or off-beat only */
	jz	mmix
	cmp	$2, %ebp
	jne	mmix
3:	mov	%ecx, %eax
	sub	$(STEP_LEN - HAT_LEN), %eax	/* amplitude HAT_LEN => 0 */
	jle	mmix
	imul	$1103515245, noise(%rip), %edx	/* noise: linear congruential */
	add	$12345, %edx			/* generator, as in C rand() */
	mov	%edx, noise(%rip)
	sar	$21, %edx			/* +/- 1024 */
	imul	%edx, %eax
	sar	$9, %eax			/* peak about +/- 3000 */
	add	%eax, %ebx
mmix:
	cmp	$MFADE_STEP, %r13d		/* fade out over the last 2 bars: */
	jb	1f				/* gain g goes 1 => 0, and the */
	mov	mgain(%rip), %eax		/* sample is scaled by g^2, */
	shr	$15, %eax			/* which sounds more even */
	imul	%eax, %eax			/* g^2, 1.0 = 32768 */
	shr	$15, %eax
	imul	%eax, %ebx
	sar	$15, %ebx
	mov	mgain(%rip), %eax		/* g, 1.0 = 2^30 */
	sub	$MFADE_DEC, %eax
	jns	2f
	xor	%eax, %eax
2:	mov	%eax, mgain(%rip)
1:	mov	%bx, (%rdi)
	add	$2, %rdi
	dec	%ecx
	jnz	msample

	mov	%r10d, kinc(%rip)		/* save the kick for next step */
	mov	%r11d, kphase(%rip)
	mov	%r12d, kamp(%rip)

	lea	abuf(%rip), %r12		/* write the step, short writes ok */
	mov	$(STEP_LEN * 2), %ebx
mwrite:
	mov	fd(%rip), %edi
	mov	%r12, %rsi
	mov	%rbx, %rdx
	mov	$SYS_write, %eax
	try	24
	add	%rax, %r12
	sub	%rax, %rbx
	jnz	mwrite
	inc	%r13d
	jmp	mstep
mdone:
	xor	%edi, %edi
	jmp	quit

	.section .rodata
card:	.asciz	"/dev/dri/card0"
dsp:	.asciz	"/dev/dsp"
#ifdef DUMP_AUDIO
dumpfile: .asciz "demo-audio.raw"
#endif
#ifdef DUMP_FRAMES
framefile: .asciz DUMP_FILE
#endif
	.p2align 2
c128:	.long	128
c127:	.long	127
fmt:	.long	AFMT_S16_LE
chans:	.long	1
rate:	.long	RATE
/*
 * Phase increments: inc = round(freq * 2^32 / 48000).
 * Each chord: root, third, fifth, octave.
 */
chords:
	.long	19685267, 23410256, 29494793, 39370534	/* Am: A3 C4 E4 A4 */
	.long	15623838, 19685267, 23410256, 31248571	/* F:  F3 A3 C4 F4 */
	.long	23410256, 29494793, 35075566, 46819617	/* C:  C4 E4 G4 C5 */
	.long	17537783, 22095817, 26276252, 35075566	/* G:  G3 B3 D4 G4 */
chordsb:
	.long	26276252, 31248571, 39370534, 52553399	/* Dm: D4 F4 A4 D5 */
	.long	20855645, 26276252, 31248571, 41711291	/* Bb: Bb3 D4 F4 Bb4 */
	.long	15623838, 19685267, 23410256, 31248571	/* F:  F3 A3 C4 F4 */
	.long	23410256, 29494793, 35075566, 46819617	/* C:  C4 E4 G4 C5 */

/* Instruments per bar, one byte per bar (see M_*), following the scenes. */
#define M_ALL	(M_KICK | M_BASS | M_HAT | M_LEAD)
#define M_DRIVE	(M_KICK | M_BASS | M_HAT16 | M_LEAD)
song:
	.fill	18, 1, M_ALL			/* 0-17: plasma, tunnel */
	.fill	4, 1, M_DRIVE			/* 18-21: rotozoomer */
	.fill	4, 1, M_BASS | M_LEAD | M_CHB	/* 22-25: glenz, breakdown */
	.fill	6, 1, M_DRIVE | M_CHB		/* 26-31: voxel */
	.fill	6, 1, M_DRIVE			/* 32-37: fleet */
	.fill	6, 1, M_ALL			/* 38-43: dots */
	.fill	4, 1, M_KICK | M_BASS | M_LEAD	/* 44-47: fire, fading out */

	.p2align 4
v_body:	.float	0, 0, 0, 1			/* body: centre 0, radius 1 */
v_hornb: .float	0.5614, 0.4411, 0.3609, 0.30	/* B, base radius */
v_hornd: .float	0.60, 0.22, 0.05, -0.28		/* D, radius change */
v_hornc: .float	-0.12, 0.38, 0, 0		/* C */
v_sides: .float	-1, 1, 1, 1			/* left horn: mirror x */
	.float	1, 1, 1, 1			/* right horn */
v_diff:	.float	20, 20, 178, 0			/* B, G, R per unit diffuse */
v_amb:	.float	0, 0, 77, 0			/* ambient red */
f_zero:	.float	0
f_half:	.float	0.5
f_one:	.float	1
f_four:	.float	4
f_0_2:	.float	0.2
f_0_6:	.float	0.6
f_m0_35: .float	-0.35
f_1_1:	.float	1.1
f_3_2:	.float	3.2
f_0_3:	.float	0.3
f_0_15:	.float	0.15
f_sq:	.float	0.15				/* SQ: squash while h < SQ */
f_invsq: .float	6.666667			/* 1 / SQ */
f_invsq1: .float 1.176471			/* 1 / (1 - SQ) */
f_255:	.float	255
f_rim:	.float	255
f_inv1875: .float 0.000533333			/* 1 / 1875 */
f_invh:	.float	0.0212766			/* 1 / (NHORN - 1) */
f_w7000: .float	0.000897598			/* 2 pi / 7000 ms */
f_w4000: .float	0.00157080			/* 2 pi / 4000 ms */
f_lx:	.float	-0.5015				/* light direction L */
f_ly:	.float	0.6018
f_lz:	.float	0.6219
f_hx:	.float	-0.2784				/* half vector H */
f_hy:	.float	0.3341
f_hz:	.float	0.9005
f_u:	.float	162.97466			/* 512 / pi */
f_rw:	.float	0.0004				/* rotozoomer: rad per ms */
f_zw:	.float	0.0006				/* zoom wave */
f_0_4:	.float	0.4
f_0_55:	.float	0.55
f_rz:	.float	70778880			/* 1080 * 65536 */
f_gax:	.float	0.00071				/* glenz spin, rad per ms */
f_gay:	.float	0.00113
f_gox:	.float	0.0005
f_gd:	.float	5				/* glenz distance */
f_15:	.float	15
f_vw:	.float	0.0005				/* voxel path */
f_v02:	.float	0.02
f_v03:	.float	0.03
f_v40:	.float	2621440				/* 40 * 65536 */
f_vh:	.float	0.0009
f_v15:	.float	15
f_0_75:	.float	0.75
f_65536: .float	65536
f_vfog:	.float	0.0116667			/* 7 / 600 */
f_0_02:	.float	0.02
f_600:	.float	600
f_two:	.float	2
f_three: .float	3
f_d1x:	.float	0.0008				/* dots spin */
f_d1y:	.float	0.0013
f_d2:	.float	0.0011
f_0_35:	.float	0.35
f_inv1500: .float 0.000666667
f_0_9:	.float	0.9
f_3_4:	.float	3.4
f_5_2:	.float	5.2
f_110:	.float	110
f_invnd: .float	0.00048828125			/* 1 / NDOTS */
f_gold:	.float	2.3999632			/* golden angle */
f_1_2:	.float	1.2
f_2pi64: .float	0.09817477
f_2pi32: .float	0.19634954
f_inv38: .float	0.0263158
f_kpw:	.float	0.00032				/* fleet camera */
f_kyw:	.float	0.0003
f_kyw2:	.float	0.00025
f_0_25:	.float	0.25
f_inv3000: .float 0.000333333
f_m45:	.float	-45
f_m0_2:	.float	-0.2
f_2_5:	.float	2.5
f_80:	.float	80
f_0_001: .float	0.001
f_kd:	.float	18				/* camera distance */
f_36:	.float	36
f_kbw:	.float	0.002
f_krw:	.float	0.0015
f_28:	.float	28
f_star:	.float	3.5762787e-06			/* 60 / 2^24 */
f_30:	.float	30
f_0_07:	.float	0.07
	.p2align 4
v_gl:	.float	-0.4, 0.5, -0.77, 0		/* glenz light direction */
v_check: .long	0x182850, 0x3050a0		/* rotozoomer tile squares */
v_gback: .long	0, 0x401060, 0x102050, 0	/* glenz back faces */
v_gfront: .long	0xffffff, 0xff2030		/* glenz front faces */
v_terr:	.long	0x1e3c8c, 0x2a7a2a, 0x7a6650, 0xe6e6f0	/* water .. snow */
v_kmat:	.long	0xc8cdd7, 0xd21e28, 0x3c465f, 0xa0582a	/* hull, fin, under, engine */
/* Fleet ship: nose, wing tips, top, bottom, tail, fin top (x, y, z, 0). */
kmodel:	.float	0, 0, 2, 0,  -1.4, -0.1, -1, 0,  1.4, -0.1, -1, 0
	.float	0, 0.45, -0.6, 0,  0, -0.3, -0.6, 0,  0, 0.05, -1.1, 0
	.float	0, 0.9, -1.25, 0
/* Triangles: 3 points counterclockwise seen from outside, material 1-4. */
kface:	.byte	0, 3, 1, 1,  0, 2, 3, 1,  0, 1, 4, 3,  0, 4, 2, 3
	.byte	3, 5, 1, 4,  3, 2, 5, 4,  4, 1, 5, 4,  4, 5, 2, 4
	.byte	3, 6, 5, 2,  3, 5, 6, 2		/* the fin, both sides */
/* V formation, centred: place (x, y, z) and a phase for bob and bank. */
kform:	.float	0, -0.6, 4.5, 0,  -3, -0.2, 1.5, 0.9,  3, -0.2, 1.5, 1.8
	.float	-6, 0.2, -1.5, 2.7,  6, 0.2, -1.5, 3.6,  -9, 0.6, -4.5, 4.5
	.float	9, 0.6, -4.5, 5.4
/* Glenz object: cube corners (bit 0: x, 1: y, 2: z), then face apexes. */
gvtx:	.float	-1, -1, -1, 0,  1, -1, -1, 0, -1,  1, -1, 0,  1,  1, -1, 0
	.float	-1, -1,  1, 0,  1, -1,  1, 0, -1,  1,  1, 0,  1,  1,  1, 0
	.float	1.4, 0, 0, 0,  -1.4, 0, 0, 0,  0, 1.4, 0, 0,  0, -1.4, 0, 0
	.float	0, 0, 1.4, 0,  0, 0, -1.4, 0
/* Faces: 4 corners counterclockwise seen from outside, then the apex. */
gface:	.byte	1, 3, 7, 5, 8,  0, 4, 6, 2, 9,  2, 6, 7, 3, 10
	.byte	0, 1, 5, 4, 11,  4, 5, 7, 6, 12,  0, 2, 3, 1, 13
s_free:	.ascii	"FREEBSD"
s_pow:	.ascii	"THE POWER"
s_srv:	.ascii	"TO SERVE"
	.p2align 3
d_32:	.double	32
d_96:	.double	96

/* Scroller text: ASCII 32..95 only (upper case), see font. */
text:	.ascii	"GREETINGS FROM FREEBSD!    100% X86-64 ASSEMBLY, NO LIBC, "
	.ascii	"NO LIBDRM, JUST SYSCALLS...    HELLO TO ALL "
	.ascii	"SRC, PORTS AND DOC COMMITTERS, THE FREEBSD FOUNDATION "
	.ascii	"AND BEASTIE...    THE POWER TO SERVE!"
	.set	textlen, . - text
text2:	.ascii	"STILL HERE? THIS PART IS A ROTOZOOMER, GLENZ VECTORS, A VOXEL "
	.ascii	"LANDSCAPE, A 3D FLEET, A DOT MORPH AND A FIRE...    EVERY PIXEL IS "
	.ascii	"COMPUTED BY THE CPU INTO DRM DUMB BUFFERS AND FLIPPED ON "
	.ascii	"VSYNC, WHILE A FORKED CHILD SYNTHESIZES THE MUSIC FOR "
	.ascii	"/DEV/DSP...    READ THE SOURCE, CHANGE A NUMBER, BREAK IT, "
	.ascii	"LEARN!"
	.set	text2len, . - text2

/* 16x32 glyphs of ASCII 32..95, 32 rows of 16 bits (bit 15 = left). */
	.p2align 1
font:
#include "font.h"

	.bss
	.p2align 4
sph:	.space	16 * NSPH
	.p2align 3
t0:	.space	8
dst:	.space	8
fbmem:	.space	8 * 2
ts:	.space	16
res:	.space	drm_mode_card_res_sizeof
conn:	.space	drm_mode_get_connector_sizeof
	.p2align 3
crtc:	.space	drm_mode_crtc_sizeof
saved:	.space	drm_mode_crtc_sizeof
dumb:	.space	drm_mode_create_dumb_sizeof
mapd:	.space	drm_mode_map_dumb_sizeof
flip:	.space	drm_mode_crtc_page_flip_sizeof
event:	.space	64
	.p2align 2
enc:	.space	drm_mode_get_encoder_sizeof
fbcmd:	.space	drm_mode_fb_cmd_sizeof
fbid:	.space	4 * 2
step:	.space	4
fd:	.space	4
child:	.space	4
back:	.space	4
width:	.space	4
height:	.space	4
crtcid:	.space	4
connid:	.space	4
t:	.space	4
tmp:	.space	4
noise:	.space	4
kinc:	.space	4
kphase:	.space	4
kamp:	.space	4
mgain:	.space	4
conn_ids: .space 4 * MAXCONN
crtc_ids: .space 4 * MAXCONN
pal:	.space	4 * 256
modes:	.space	drm_mode_modeinfo_sizeof * MAXMODES
sintab:	.space	256
xa:	.space	MAXW
xb:	.space	MAXW
abuf:	.space	STEP_LEN * 2
	.p2align 2
rpx_i:	.space	4
zw:	.space	4
zbx0:	.space	4
zby0:	.space	4
rpx:	.space	4
floory:	.space	4
hb:	.space	4
cxf:	.space	4
cyf:	.space	4
caf:	.space	4
saf:	.space	4
tmpf:	.space	4
rpxx:	.space	4
rpxy:	.space	4
zbuf:	.space	4 * ZMAX * ZMAX
scl:	.space	4
sxoff:	.space	4
ybase:	.space	4
sclen:	.space	4
sct0:	.space	4
sccol:	.space	4
	.p2align 3
sctext:	.space	8
shoffx:	.space	4
ta:	.space	4
tw:	.space	4
th:	.space	4
tdx:	.space	4
tdy:	.space	4
rowcol:	.space	4 * 32
shmap:	.space	4 * 33
	.p2align 3
tun:	.space	8
tex:	.space	256 * 256
spal:	.space	4 * 256 * 64
ibuf:	.space	8
tile:	.space	4 * 256 * 256
hmap:	.space	256 * 256
cmap:	.space	256 * 256			/* must follow hmap */
dsph:	.space	16 * NDOTS
dtor:	.space	16 * NDOTS
dtxt:	.space	16 * NDOTS
vzt:	.space	16 * MAXNZ
gv:	.space	16 * 14
gp:	.space	16 * 14
gm:	.space	16
dm1:	.space	16
dm2:	.space	16
rcs:	.space	8
vcs:	.space	8
dtmp:	.space	16
curpal:	.space	4 * 256
gpal:	.space	4 * 256
vpal:	.space	4 * 256
dpal:	.space	4 * 256
fpal:	.space	4 * 256
wpix:	.space	4 * 7 * 16 * 32
mflags:	.space	4
gk:	.space	4
gox:	.space	4
nz:	.space	4
vsum:	.space	4
vamp:	.space	4
vhor:	.space	4
vpx:	.space	4
vpy:	.space	4
vcamh:	.space	4
vky:	.space	4
vinvw:	.space	4
vcol:	.space	4
dsz:	.space	4
fk:	.space	4
fw:	.space	4
fh:	.space	4
fsteps:	.space	4
ftarget: .space	4
fseed:	.space	4
finit:	.space	4
fbw:	.space	4
ktn:	.space	4
kps:	.space	4
koff:	.space	4
	.p2align 4
km:	.space	16
kroll:	.space	8
kstar:	.space	16 * NSTAR
kv:	.space	16 * 7
kp:	.space	16 * 7
ktri:	.space	32 * NSHIP * 10
kpal:	.space	4 * 256
fbh:	.space	4
fth:	.space	4
mtype:	.space	4
mskip:	.space	4
xlvl:	.space	4
mlim:	.space	4
mband:	.space	4
mcx:	.space	4
mcy:	.space	4
mr2:	.space	4
tcx:	.space	4
tcy:	.space	4
	.p2align 3
fbufp:	.space	8
#ifdef DUMP_FRAMES
fbuf:	.space	DUMP_W * DUMP_H * 4
#endif
